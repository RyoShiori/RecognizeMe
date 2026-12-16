// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenUnlockAgent.swift
//  RecognizeMe
//
//  Resident macOS LSUIElement lock-screen unlock agent coordinating:
//    1. Lock-screen / screensaver state sensor (`LockScreenSessionMonitor` + display sleep/wake)
//    2. Lock-screen Notch Island presentation (`LockScreenIslandController`)
//    3. Recognition pipeline (`RecognitionPipelineRuntime` -> `AuthenticationSession` + `DualVerdictCoordinator`)
//    4. Keychain escrow redemption & per-character Unicode CGEvent injection (`LockScreenPasswordInjector`)
//
//  State machine (strict fail-closed):
//    Lock detected -> Preflight (AX + Camera + Adjudicator.ready)
//      -> Island expands (left lock, right face) -> Open camera -> Start AuthenticationSession
//      -> Dual-Verdict agreed -> Verify focus on password box -> Keychain Escrow -> Per-char CGEvent + Return
//         -> Success animation -> Unlock confirmed -> Island retracts, session ends
//      -> Failure (real non-matching face) -> Silent horizontal shake -> 5.5 s Face<->Fingerprint carousel
//         while camera stays warm & continuously scans in the background until unlocked, display sleeps,
//         or Adjudicator lockout / max mismatch limit is reached (no-face absence never triggers a failure
//         shake or turns off scanning prematurely).
//

import AppKit
import CoreGraphics
import Foundation
import Observation
import os
import QuartzCore

// MARK: - Agent Configuration & Policy Defaults

nonisolated struct LockScreenUnlockAgentConfiguration: Equatable, Sendable {
    /// CGS space absolute level (`401` default, strictly above level-400 overlays).
    var spaceAbsoluteLevel: Int32 = LockScreenSpaceManager.defaultAbsoluteLevel
    /// Owner tag in the on-disk CGS space reclaim ledger.
    var spaceOwnerTag: String = "ryo.RecognizeMe.lockScreenIsland"
    /// Whether the island panel attaches to a real CGS space (`true` in production; `false` in headless tests).
    var attachToCGSSpace: Bool = true
    /// Whether `start()`/`stop()` lifecycle starts `LockScreenIslandController` (`true` in production; `false` in headless CLI tests).
    var startIslandController: Bool = true
    /// Whether status snapshots are written to `agent-status.json` (`true` in production; `false` in isolated tests).
    var publishSystemStatusSnapshots: Bool = true
    /// Optional diagnostic badge shown on the island (`nil` in production).
    var diagnosticBadgeText: String? = nil
    /// Mute audio feedback (for automated tests).
    var muteAudio: Bool? = nil

    /// Max failed face-mismatch attempts per lock-screen wake before yielding to password box
    /// (aligned with `UnlockAdjudicator.maxConsecutiveFailures = 5`).
    var maxFailedAttempts: Int = 5
    /// Safety idle ceiling (seconds) if the lock screen stays awake unattended with no face detected
    /// (normally macOS display sleep turns the camera off much earlier).
    var attemptTimeoutSeconds: TimeInterval = 120.0
    /// Optional reauthentication timeout in seconds since the last manual Touch ID / password unlock (`0` = disabled).
    var reauthTimeoutSeconds: TimeInterval = 0.0
    /// Horizontal shake settling wait (~1.11 s) matching `LAUIShakeAnimationBuilder.analyticalSettlingDuration()`.
    var failureShakeDurationSeconds: TimeInterval = LAUIShakeParameters.springBeginTime + LAUIShakeAnimationBuilder.analyticalSettlingDuration()
    /// Post-injection watchdog waiting for macOS unlock confirmation (never retries).
    var postInjectionUnlockWatchdogSeconds: TimeInterval = 4.0
    /// Brief delay after lock notification before starting camera/focus checks so loginwindow finishes mounting its password box.
    var lockAppearSettleSeconds: TimeInterval = 0.12
    /// Continuous face-free duration required after manual lock before a returning face unlocks (Trigger A).
    var absenceThresholdSeconds: TimeInterval = LockScreenUnlockGateDefaults.absenceThresholdSeconds
    /// Enables Ambient Light Sensor (ALS CIE XYZ) presence sensing to keep the camera OFF when nobody
    /// is in front of the Mac and replace continuous-camera idle timeouts with continuous ALS availability.
    var enableALSPresenceSensing: Bool = true
    /// Polling cadence for read-only hardware ALS presence checks (default `0.10 s` = 10 Hz).
    var alsPollIntervalSeconds: TimeInterval = 0.10
    /// Bounded camera verification window (seconds) without seeing an in-range face before parking the
    /// camera back into continuous ALS standby (never yields permanently to passcode while ALS is active).
    var alsNoFaceCameraParkSeconds: TimeInterval = 4.0
    /// Physics thresholds & dwell durations for the deterministic ALS presence state machine.
    var alsPresenceConfiguration: ALSPresenceConfiguration = ALSPresenceConfiguration()
    /// Path for safe non-secret JSONL telemetry logs.
    var eventLogURL: URL = LockScreenUnlockAgentConfiguration.defaultEventLogURL()

    static func defaultEventLogURL() -> URL {
        RecognizeMeSharedPaths.agentEventLogFileURL
    }
}

// MARK: - Observable Runtime Phase & Safe Telemetry Event

nonisolated enum AgentUnlockPhase: String, Codable, Equatable, Sendable {
    case stopped
    case standbyUnlocked
    case preflightRejected
    case observingUnlockGate
    case sensingPresence
    case authenticating
    case injectingPassword
    case unlockedRetracting
    case failureShakingAndCarousel
    case yieldedToPasscode
}

/// Explicit startup policy-readiness state for `LockScreenUnlockAgent`.
/// Never shares a sentinel numeric value (such as `0.0`) with a valid configured policy.
nonisolated enum AgentRuntimePolicyState: Equatable, Sendable {
    case uninitialized
    case migrationFailed(failedItemCount: Int)
    case ready(reauthPolicy: ReauthTimeoutPolicy)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var statusName: String {
        switch self {
        case .uninitialized: "uninitialized"
        case .migrationFailed: "migrationFailed"
        case .ready: "ready"
        }
    }

    var isReauthTimeoutEnabled: Bool {
        if case .ready(let policy) = self {
            return policy.isEnabled
        }
        return false
    }
}

/// Strictly non-secret structured audit event persisted to `agent-events.jsonl` and shown on Status UI.
/// Contains ZERO passwords, ZERO embeddings, and ZERO calibrated floating-point probabilities.
nonisolated struct AgentTelemetryEvent: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let timestampISO8601: String
    let epochSeconds: TimeInterval
    let pid: Int32
    let phase: AgentUnlockPhase
    let event: String
    let detail: String
    let elapsedSinceLockMs: Double?
    let startupToListenersMs: Double?

    init(
        phase: AgentUnlockPhase,
        event: String,
        detail: String,
        elapsedSinceLockMs: Double? = nil,
        startupToListenersMs: Double? = nil
    ) {
        let now = Date()
        self.id = UUID()
        self.timestampISO8601 = RecognizeMeDateFormatting.iso8601String(from: now)
        self.epochSeconds = now.timeIntervalSince1970
        self.pid = getpid()
        self.phase = phase
        self.event = event
        self.detail = detail
        self.elapsedSinceLockMs = elapsedSinceLockMs
        self.startupToListenersMs = startupToListenersMs
    }
}

// MARK: - Testable Authentication Session Seam

nonisolated protocol LockScreenAuthenticationSessionRunning: AnyObject, Sendable {
    func updateMinFaceSpanRatio(_ ratio: Double)
    @discardableResult
    func start(
        operationID: UUID,
        onResult: @escaping @Sendable (IdentityMatchingResult) -> Void
    ) async -> Bool
    @discardableResult
    func submitLiveFrame(
        _ image: CGImage,
        timestamp: TimeInterval,
        cameraSource: CameraSourceKind
    ) async -> DualVerdictResult?
    func cancel() async
}

nonisolated extension AuthenticationSession: LockScreenAuthenticationSessionRunning {
    func submitLiveFrame(
        _ image: CGImage,
        timestamp: TimeInterval,
        cameraSource: CameraSourceKind
    ) async -> DualVerdictResult? {
        await submitFrame(image, timestamp: timestamp, cameraSource: cameraSource)
    }
}

// MARK: - Resident Agent Orchestrator

@MainActor
@Observable
final class LockScreenUnlockAgent {
    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "UnlockAgent")
    private static let statusIOQueue = DispatchQueue(label: "ryo.RecognizeMe.agentStatusIO", qos: .utility)
    private static let cachedAppVersion = RecognizeMeSettingsStore.currentBundleVersionString()
    private static let cachedBundlePath = Bundle.main.bundleURL.path
    private static let cachedPID = getpid()

    // MARK: - Observable State (Shared with First-Launch Onboarding & Status Publisher)

    private(set) var isRunning: Bool = false
    private(set) var startupPolicyState: AgentRuntimePolicyState = .uninitialized
    private(set) var hasInstalledWorkspaceObservers: Bool = false
    private(set) var currentSettings: RecognizeMeSettings
    private(set) var phase: AgentUnlockPhase = .stopped
    private(set) var isScreenLocked: Bool = false
    private(set) var isConsoleSessionActive: Bool = true
    private(set) var readinessState: AdjudicatorReadinessState = .noEnrolledTemplate {
        didSet {
            if readinessState != oldValue, case .lockedOut(let reason) = readinessState {
                recordEvent(event: "lockout_engaged", detail: "reason=\(reason.rawValue) startup=\(startupPolicyState.statusName)")
            }
        }
    }
    private(set) var vaultLoadFailure: VaultLoadFailure?
    private(set) var escrowReadError: String?
    private(set) var lastIslandPresentationError: String?
    private(set) var enrolledUserCount: Int = 0
    private(set) var hasEscrowedSecret: Bool = false
    private(set) var adjudicatorCounters: AdjudicatorCounters = AdjudicatorCounters()
    private(set) var templateEvolutionStatuses: [TemplateEvolutionStatus] = []
    private(set) var activeSpaceID: UInt64? = nil
    private(set) var isEdgeLightActive: Bool = false
    private(set) var lastSpaceAudit: SpaceLifecycleAuditReport? = nil
    private(set) var lastUnlockTotalDurationMs: Double? = nil
    private(set) var externalCameraApprovalRecord: ExternalCameraApprovalRecord?

    var primaryTemplateEvolutionStatus: TemplateEvolutionStatus? {
        templateEvolutionStatuses.first(where: { $0.faceRole == .primary }) ?? templateEvolutionStatuses.first
    }

    var alternateTemplateEvolutionStatus: TemplateEvolutionStatus? {
        templateEvolutionStatuses.first(where: { $0.faceRole == .alternate })
            ?? (templateEvolutionStatuses.count >= 2 ? templateEvolutionStatuses[1] : nil)
    }

    /// Invoked whenever `sessionMonitor` observes a locked -> unlocked desktop transition
    /// (shared with `SparkleUpdateController` to avoid duplicate DNC unlock observers).
    @ObservationIgnored var onScreenUnlocked: (@MainActor () -> Void)?

    // MARK: - Owned Subsystems (Four Core Responsibilities)

    @ObservationIgnored var configuration: LockScreenUnlockAgentConfiguration
    @ObservationIgnored let pipelineRuntime: RecognitionPipelineRuntime
    @ObservationIgnored private let externalCameraApprovalStore: ExternalCameraApprovalStore
    @ObservationIgnored let permissions: AgentSystemPermissions
    @ObservationIgnored let islandController: LockScreenIslandController
    @ObservationIgnored let sessionMonitor: LockScreenSessionMonitor
    @ObservationIgnored private let cameraFeed: any LockScreenCameraFeeding
    @ObservationIgnored private let passwordInjector: LockScreenPasswordInjector
    @ObservationIgnored private let facePresenceDetector: any LockScreenFacePresenceDetecting
    @ObservationIgnored private let hidInputReader: any LockScreenHIDInputReading
    @ObservationIgnored private var ambientLightSensor: (any AmbientLightSensorProviding)?
    @ObservationIgnored private let systemEdgeLightProvider: any SystemEdgeLightActiveProviding
    @ObservationIgnored private let legacyKeychainMigrationHandler: @Sendable () -> KeychainLegacyMigrationOutcome
    @ObservationIgnored private let confirmResetPassword: @MainActor () async -> Bool
    @ObservationIgnored private let authenticationSessionFactory: (@Sendable (Double) throws -> any LockScreenAuthenticationSessionRunning)?

    // MARK: - Lock-Session Runtime Bookkeeping

    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    @ObservationIgnored private var policyReadyTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var lockCycleID = UUID()
    @ObservationIgnored private var lockSessionStartMediaTime: CFTimeInterval?
    @ObservationIgnored private var lockUIShownMediaTime: CFTimeInterval?
    @ObservationIgnored private var unlockGate: LockScreenUnlockGate
    @ObservationIgnored private var edgeLightStateMachine: LockScreenEdgeLightStateMachine
    @ObservationIgnored private var passwordTypingDetector = LockScreenPasswordTypingDetector()
    @ObservationIgnored private var edgeLightMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var cancelSystemEdgeLightObservation: (@MainActor () -> Void)?
    @ObservationIgnored private var intentInputDetector = LockScreenHIDIntentDetector()
    @ObservationIgnored private var intentInputMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var alsPresenceStateMachine = ALSPresenceStateMachine()
    @ObservationIgnored private var alsPresenceMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var noFaceCameraParkTask: Task<Void, Never>?
    @ObservationIgnored private var isSensingALSPresence: Bool = false
    @ObservationIgnored private var isUsingALSPresenceForCurrentCycle: Bool = false
    @ObservationIgnored private var currentAttemptStartMediaTime: CFTimeInterval = -.infinity
    @ObservationIgnored private var emittedAuthFramesInCurrentAttempt: Int = 0
    @ObservationIgnored private var lastCloseFaceSeenMediaTime: CFTimeInterval = -.infinity
    @ObservationIgnored private var isObservingUnlockGate: Bool = false
    @ObservationIgnored private var observationGeneration: UInt64 = 0
    @ObservationIgnored private var isDisplayAsleep: Bool = false
    @ObservationIgnored private var lastSleepWakeMediaTime: CFTimeInterval? = nil
    @ObservationIgnored private var authSession: (any LockScreenAuthenticationSessionRunning)?
    @ObservationIgnored private var activeAttemptTask: Task<Void, Never>?
    @ObservationIgnored private var attemptTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var reauthTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var postInjectionWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var failedAttemptsInCurrentLock: Int = 0
    @ObservationIgnored private var didInjectInCurrentLock: Bool = false
    @ObservationIgnored private var pendingEvolutionMatchInfo: IdentityMatchInfo? = nil
    @ObservationIgnored private var perceptionSyncTask: Task<Void, Never>?
    @ObservationIgnored private var dailyDynamicCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var modelPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var modelEvictionTask: Task<Void, Never>?
    @ObservationIgnored private var displayPausedForSleep: Bool = false
    @ObservationIgnored private var pausedForScreenSaver: Bool = false
    @ObservationIgnored private var isScanningActive: Bool = false
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var isHandlingAttemptOutcome: Bool = false
    @ObservationIgnored private var isFrameInFlight: Bool = false
    @ObservationIgnored private var pendingCameraSourceAuditAttempt: Int?
    @ObservationIgnored private var pendingAuthAttemptStartAudit: (attemptNumber: Int, preserveCarouselVisual: Bool, operationID: UUID)?
    @ObservationIgnored private var previousLockPresented: Bool = false
    @ObservationIgnored private var previousOnConsole: Bool = true
    @ObservationIgnored private var sawLockBeforeOrDuringOffConsole: Bool = false
    @ObservationIgnored private var activeCycleAllowsTransientRecovery: Bool = false
    @ObservationIgnored private var transientCameraRetryCount: Int = 0
    @ObservationIgnored private var cameraRetryTask: Task<Void, Never>? = nil
    @ObservationIgnored private var consoleSpaceSettleTask: Task<Void, Never>? = nil
    @ObservationIgnored private var readinessRefreshTask: Task<Void, Never>? = nil
    @ObservationIgnored private var pendingReadinessFollowUp: Bool = false
    @ObservationIgnored private var pendingForcePublish: Bool = false
    @ObservationIgnored private var pendingStorageRetry = false
    @ObservationIgnored private var isResettingLockout = false
    @ObservationIgnored private var settingsReloadTask: Task<Void, Never>? = nil
    @ObservationIgnored private var pendingSettingsReload: Bool = false
    @ObservationIgnored private var lastPublishedSnapshot: RecognizeMeAgentStatusSnapshot? = nil
    @ObservationIgnored private var lastTooFarAuditMediaTime: CFTimeInterval = -.infinity

    init(
        configuration: LockScreenUnlockAgentConfiguration = LockScreenUnlockAgentConfiguration(),
        initialSettings: RecognizeMeSettings? = nil,
        preserveConfigurationLimits: Bool = false,
        pipelineRuntime: RecognitionPipelineRuntime = RecognitionPipelineRuntime(),
        externalCameraApprovalStore: ExternalCameraApprovalStore = ExternalCameraApprovalStore(),
        permissions: AgentSystemPermissions? = nil,
        passwordInjector: LockScreenPasswordInjector = LockScreenPasswordInjector(),
        cameraFeed: any LockScreenCameraFeeding = LockScreenCameraFeed(),
        facePresenceDetector: any LockScreenFacePresenceDetecting = VisionLockScreenFacePresenceDetector(),
        hidInputReader: any LockScreenHIDInputReading = SystemLockScreenHIDInputReader(),
        ambientLightSensor: (any AmbientLightSensorProviding)? = nil,
        systemEdgeLightProvider: any SystemEdgeLightActiveProviding = AVFoundationSystemEdgeLightActiveProvider(),
        sessionMonitor: LockScreenSessionMonitor? = nil,
        legacyKeychainMigrationHandler: (@Sendable () -> KeychainLegacyMigrationOutcome)? = nil,
        confirmResetPassword: @escaping @MainActor () async -> Bool = LockoutPasswordConfirmation.confirm,
        authenticationSessionFactory: (@Sendable (Double) throws -> any LockScreenAuthenticationSessionRunning)? = nil
    ) {
        self.configuration = configuration
        var loadedSettings = initialSettings ?? RecognizeMeSettingsStore.loadSettings()
        loadedSettings.sanitize()
        self.currentSettings = loadedSettings
        if !preserveConfigurationLimits {
            self.configuration.maxFailedAttempts = loadedSettings.maxFailedAttempts
            self.configuration.attemptTimeoutSeconds = loadedSettings.idleTimeoutSeconds
            self.configuration.reauthTimeoutSeconds = loadedSettings.reauthTimeoutSeconds
        }
        self.pipelineRuntime = pipelineRuntime
        self.externalCameraApprovalStore = externalCameraApprovalStore
        self.permissions = permissions ?? AgentSystemPermissions()
        self.passwordInjector = passwordInjector
        self.cameraFeed = cameraFeed
        self.facePresenceDetector = facePresenceDetector
        self.hidInputReader = hidInputReader
        self.ambientLightSensor = ambientLightSensor
        self.systemEdgeLightProvider = systemEdgeLightProvider
        self.confirmResetPassword = confirmResetPassword
        self.authenticationSessionFactory = authenticationSessionFactory
        self.legacyKeychainMigrationHandler = legacyKeychainMigrationHandler ?? {
            RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                markerFileURL: RecognizeMeSharedPaths.keychainLegacyMigrationMarkerFileURL
            )
        }
        self.unlockGate = LockScreenUnlockGate(absenceThresholdSeconds: configuration.absenceThresholdSeconds)
        self.facePresenceDetector.updateUnlockDistancePreset(loadedSettings.unlockDistance)
        self.edgeLightStateMachine = LockScreenEdgeLightStateMachine(isSettingEnabled: loadedSettings.edgeLightEnabled)

        // Agent explicitly owns `LockScreenSessionMonitor` and drives `LockScreenIslandController`
        // (`followSystemLockState: false`) to prevent lock notification storms from resetting active
        // failure/carousel/yield states.
        let islandConfig = LockScreenIslandConfiguration(
            spaceAbsoluteLevel: configuration.spaceAbsoluteLevel,
            spaceOwnerTag: configuration.spaceOwnerTag,
            attachToCGSSpace: configuration.attachToCGSSpace,
            followSystemLockState: false,
            muteAudio: configuration.muteAudio,
            diagnosticBadgeText: configuration.diagnosticBadgeText,
            manageEdgeLightDisplayBrightness: true
        )
        self.islandController = LockScreenIslandController(configuration: islandConfig)
        self.sessionMonitor = sessionMonitor ?? LockScreenSessionMonitor()
        self.isConsoleSessionActive = self.sessionMonitor.snapshot.isOnConsole
        self.previousOnConsole = self.sessionMonitor.snapshot.isOnConsole
        self.isScreenLocked = self.sessionMonitor.snapshot.shouldPresentLockIsland
        self.sessionMonitor.onChange = { [weak self] snapshot in
            self?.handleLockSessionSnapshotChanged(snapshot)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        let startedAt = CACurrentMediaTime()
        isRunning = true
        lifecycleGeneration &+= 1
        startupPolicyState = .uninitialized
        hasInstalledWorkspaceObservers = false
        phase = .standbyUnlocked

        // 1. Start island controller -> runs stale CGS space reclaim & allocates single idempotent space
        //    (does NOT register lock/wake listeners because `followSystemLockState == false`).
        if configuration.startIslandController {
            islandController.start()
            lastSpaceAudit = islandController.lastSpaceAudit
            activeSpaceID = islandController.spaceManager.activeSpaceID
        }

        let staleCount = lastSpaceAudit?.staleLedgerEntriesFound.count ?? 0
        let reclaimed = lastSpaceAudit?.reclaimedLiveSpaceIDs ?? []
        recordEvent(
            event: "agent_started",
            detail: "spaceLevel=\(configuration.spaceAbsoluteLevel) activeSpace=\(activeSpaceID.map(String.init) ?? "nil") staleFound=\(staleCount) reclaimed=\(reclaimed) maxFailures=\(configuration.maxFailedAttempts) reauthTimeout=\(Int(configuration.reauthTimeoutSeconds))s"
        )

        startPolicyInitialization(startedAt: startedAt)
    }

    private func startPolicyInitialization(startedAt: CFTimeInterval = CACurrentMediaTime()) {
        let generation = lifecycleGeneration
        // Apply runtime policy BEFORE enabling lock-screen / sleep-wake listeners so no unlock
        //    judgment can ever race against an uninitialized policy window. Explicit one-time
        //    legacy Keychain migration executes strictly here (never inside read-only `load()`/`--status`).
        let migrationHandler = legacyKeychainMigrationHandler
        let readyTask = Task { @MainActor [weak self] in
            guard let self, self.lifecycleGeneration == generation, !Task.isCancelled else { return }
            defer {
                if self.lifecycleGeneration == generation {
                    self.policyReadyTask = nil
                }
            }
            await self.pipelineRuntime.adjudicator.suspendRuntimePolicy()
            guard self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else { return }
            let migrationOutcome = await Task.detached(priority: .utility) {
                migrationHandler()
            }.value
            guard self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else { return }
            if case .completed(let migrated, let cleaned) = migrationOutcome, (migrated > 0 || cleaned > 0) {
                self.recordEvent(
                    event: "keychain_legacy_migration_completed",
                    detail: "migrated=\(migrated) cleanedStaleLegacy=\(cleaned)"
                )
            } else if case .failed(let failedCount) = migrationOutcome {
                // Fail closed even when reauthentication timeout is disabled (0 s): never transition to
                // `.ready` or activate unlock listeners if legacy lockout/escrow migration failed.
                self.startupPolicyState = .migrationFailed(failedItemCount: failedCount)
                self.readinessState = .lockedOut(reason: .system)
                self.publishStatusSnapshot(force: true)
                self.recordEvent(
                    event: "keychain_legacy_migration_failed",
                    detail: "failedItems=\(failedCount) -> fail_closed"
                )
                return
            }

            await self.pipelineRuntime.adjudicator.setAuditEventSink { [weak self] event, detail in
                Task { @MainActor [weak self] in
                    self?.recordEvent(event: event, detail: detail)
                }
            }
            guard self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else { return }

            let configuredReauth = self.configuration.reauthTimeoutSeconds
            await self.pipelineRuntime.adjudicator.updateRuntimePolicy(
                maxConsecutiveFailures: self.configuration.maxFailedAttempts,
                templateEvolutionEnabled: self.currentSettings.templateEvolutionEnabled,
                reauthTimeoutSeconds: configuredReauth
            )
            guard self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else { return }
            self.startupPolicyState = .ready(
                reauthPolicy: ReauthTimeoutPolicy.fromConfiguredSeconds(configuredReauth)
            )
        }
        policyReadyTask = readyTask

        // Pre-load external camera approval concurrently with policy initialization so an immediate lock
        // never observes a cold `nil` cache without adding serial Keychain IPC before listeners start.
        let startupApprovalStore = externalCameraApprovalStore
        let approvalLoadTask = Task.detached(priority: .utility) { () -> Result<ExternalCameraApprovalRecord?, Error> in
            do {
                return .success(try startupApprovalStore.load())
            } catch {
                return .failure(error)
            }
        }

        // 3. Only AFTER policy initialization completes, install sleep/wake & lock-screen listeners.
        startupTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.lifecycleGeneration == generation {
                    self.startupTask = nil
                }
            }
            await readyTask.value
            guard let self, self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else {
                approvalLoadTask.cancel()
                return
            }
            guard self.startupPolicyState.isReady else {
                approvalLoadTask.cancel()
                await self.refreshReadinessState(forcePublish: true)
                return
            }

            self.installWorkspaceObservers()

            // Observe public read-only system Edge Light active state (macOS 26.2+).
            _ = self.edgeLightStateMachine.setSystemEdgeLightActive(self.systemEdgeLightProvider.isSystemEdgeLightActive)
            self.cancelSystemEdgeLightObservation = self.systemEdgeLightProvider.observeActiveChanges { [weak self] active in
                self?.handleSystemEdgeLightActiveChanged(active)
            }

            switch await approvalLoadTask.value {
            case .success(let record):
                self.externalCameraApprovalRecord = record
            case .failure(let error):
                self.externalCameraApprovalRecord = nil
                NSLog("RecognizeMe: failed to load external camera approval during startup: \(error)")
            }
            guard self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else { return }

            // Start three-channel lock-screen / screensaver monitor strictly after policy is ready.
            self.previousLockPresented = false
            self.sessionMonitor.start()
            let initialSnap = self.sessionMonitor.snapshot
            self.isConsoleSessionActive = initialSnap.isOnConsole
            self.previousOnConsole = initialSnap.isOnConsole
            if !initialSnap.isOnConsole {
                self.isScreenLocked = false
                self.previousLockPresented = false
                self.sawLockBeforeOrDuringOffConsole = self.sessionMonitor.rawSessionLockState.rawScreenIsLocked
            }
            self.recordEvent(event: "listeners_ready", detail: "policy_ready",
                             startupToListenersMs: (CACurrentMediaTime() - startedAt) * 1000)

            // Startup TTL cleaner pass (plus daily periodic sweep below).
            _ = await self.pipelineRuntime.adjudicator.purgeExpiredDynamicObservations()
            self.startDailyDynamicCleanupSchedule()
            await self.refreshReadinessState(reloadExternalCameraApproval: false)
            guard self.lifecycleGeneration == generation, self.isRunning, !Task.isCancelled else { return }

            if self.currentSettings.agentEnabled && self.sessionMonitor.snapshot.shouldPresentLockIsland && !self.previousLockPresented {
                self.previousLockPresented = true
                self.isScreenLocked = true
                self.beginLockScreenUnlockCycle(
                    trigger: "startup_already_locked",
                    lockUIShownInitially: self.sessionMonitor.snapshot.isLockUIShown,
                    alreadyLockedOnWake: true,
                    gateEntryMode: .strictObservation
                )
            }
        }
    }

    /// Awaits completion of startup policy application (`updateRuntimePolicy`), without deadlocking `refreshReadinessState()`.
    func waitForPolicyReady() async {
        await policyReadyTask?.value
    }

    /// Awaits completion of the entire startup sequence (policy ready + listeners installed + initial readiness refresh).
    func waitForStartupReady() async {
        await startupTask?.value
    }

    private func startDailyDynamicCleanupSchedule() {
        dailyDynamicCleanupTask?.cancel()
        dailyDynamicCleanupTask = Task { @MainActor [weak self] in
            let oneDaySeconds: TimeInterval = 86_400.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(oneDaySeconds))
                guard !Task.isCancelled, let self, self.isRunning else { return }
                let purged = await self.pipelineRuntime.adjudicator.purgeExpiredDynamicObservations()
                if purged > 0 {
                    await self.refreshReadinessState(forcePublish: true)
                }
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        lifecycleGeneration &+= 1
        policyReadyTask?.cancel()
        policyReadyTask = nil
        startupTask?.cancel()
        startupTask = nil
        startupPolicyState = .uninitialized
        perceptionSyncTask?.cancel()
        perceptionSyncTask = nil
        dailyDynamicCleanupTask?.cancel()
        dailyDynamicCleanupTask = nil
        modelPrewarmTask?.cancel()
        modelPrewarmTask = nil
        modelEvictionTask?.cancel()
        modelEvictionTask = nil
        consoleSpaceSettleTask?.cancel()
        consoleSpaceSettleTask = nil
        isDisplayAsleep = false
        displayPausedForSleep = false
        lastSleepWakeMediaTime = nil
        cancelActiveLockCycle(dismissIsland: false)
        cancelSystemEdgeLightObservation?()
        cancelSystemEdgeLightObservation = nil
        stopEdgeLightForSessionEnd(immediate: true)
        let adjudicator = pipelineRuntime.adjudicator
        Task {
            await adjudicator.discardPendingConfirmationWindow(reason: "agent_stopped")
            await adjudicator.flushPendingDynamicRenewals()
            await adjudicator.setAuditEventSink(nil)
        }
        pipelineRuntime.evictModels()
        sessionMonitor.stop()
        removeWorkspaceObservers()
        if configuration.startIslandController {
            islandController.stop()
        }
        activeSpaceID = nil
        phase = .stopped
        recordEvent(event: "agent_stopped", detail: "clean_shutdown")
        publishStatusSnapshot(force: true, synchronous: true)
    }

    /// Reloads `settings.json` (written by `RecognizeMe.prefPane`) off `@MainActor` and applies changes immediately.
    /// Coalesces concurrent change notifications so rapid prefPane edits are applied strictly in order without races.
    func reloadAndApplySettings() async {
        if let running = settingsReloadTask {
            pendingSettingsReload = true
            await running.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.settingsReloadTask = nil }
            repeat {
                self.pendingSettingsReload = false
                let latest = await Task.detached(priority: .utility) {
                    RecognizeMeSettingsStore.loadSettings()
                }.value
                await self.applySettings(latest)
            } while self.pendingSettingsReload
        }
        settingsReloadTask = task
        await task.value
    }

    func applySettings(_ newSettings: RecognizeMeSettings) async {
        var clean = newSettings
        clean.sanitize()
        let wasEnabled = currentSettings.agentEnabled
        let previousEdgeLightEnabled = currentSettings.edgeLightEnabled
        let previousUnlockDistance = currentSettings.unlockDistance
        currentSettings = clean
        configuration.maxFailedAttempts = clean.maxFailedAttempts
        configuration.attemptTimeoutSeconds = clean.idleTimeoutSeconds
        configuration.reauthTimeoutSeconds = clean.reauthTimeoutSeconds

        facePresenceDetector.updateUnlockDistancePreset(clean.unlockDistance)
        authSession?.updateMinFaceSpanRatio(clean.unlockDistance.minFaceSpanRatio)
        if previousUnlockDistance != clean.unlockDistance {
            recordEvent(
                event: "unlock_distance_setting_updated",
                detail: String(
                    format: "preset=%@ minSpan=%.2f",
                    clean.unlockDistance.rawValue,
                    clean.unlockDistance.minFaceSpanRatio
                )
            )
        }

        let edgeTransition = edgeLightStateMachine.setSettingEnabled(clean.edgeLightEnabled)
        applyEdgeLightTransition(edgeTransition)
        if previousEdgeLightEnabled != clean.edgeLightEnabled {
            recordEvent(
                event: "edge_light_setting_updated",
                detail: "enabled=\(clean.edgeLightEnabled)"
            )
        }

        let generation = lifecycleGeneration
        await waitForPolicyReady()
        guard startupPolicyState.isReady else {
            readinessState = .lockedOut(reason: .system)
            publishStatusSnapshot(force: true)
            return
        }
        await pipelineRuntime.adjudicator.updateRuntimePolicy(
            maxConsecutiveFailures: clean.maxFailedAttempts,
            templateEvolutionEnabled: clean.templateEvolutionEnabled,
            reauthTimeoutSeconds: clean.reauthTimeoutSeconds
        )
        guard generation == lifecycleGeneration, startupPolicyState.isReady else { return }
        startupPolicyState = .ready(
            reauthPolicy: ReauthTimeoutPolicy.fromConfiguredSeconds(clean.reauthTimeoutSeconds)
        )

        if !clean.agentEnabled {
            cancelActiveLockCycle(dismissIsland: false)
            islandController.hideSilently()
            phase = .standbyUnlocked
            if wasEnabled {
                recordEvent(event: "agent_disabled_by_settings", detail: "lock_monitoring_paused")
            }
        } else if !wasEnabled {
            recordEvent(event: "agent_enabled_by_settings", detail: "lock_monitoring_resumed")
        }

        if clean.agentEnabled && isScreenLocked && (isObservingUnlockGate || isScanningActive || isSensingALSPresence) && !isHandlingAttemptOutcome {
            let activeCycleID = lockCycleID
            if let remaining = await pipelineRuntime.adjudicator.reauthWindowRemainingSeconds() {
                if isCycleActive(activeCycleID) {
                    if remaining <= 0 {
                        readinessState = .lockedOut(reason: .reauthTimeout)
                        publishStatusSnapshot()
                        failClosedYield(
                            cycleID: activeCycleID,
                            phase: .yieldedToPasscode,
                            event: "reauth_timeout_reached_yield",
                            detail: "timeoutSeconds=\(Int(configuration.reauthTimeoutSeconds))s(settings_updated)"
                        )
                    } else {
                        scheduleReauthTimeoutWatchdog(cycleID: activeCycleID, remainingSeconds: remaining)
                    }
                }
            } else {
                reauthTimeoutTask?.cancel()
                reauthTimeoutTask = nil
            }
        }

        if clean.agentEnabled && !clean.delayUnlockAfterLock && unlockGate.isObserving {
            if case .opened(let trigger) = unlockGate.openBecauseDisabledInSettings() {
                if isSensingALSPresence {
                    wakeCameraFromALSStandby(
                        cycleID: lockCycleID,
                        triggerSummary: trigger.telemetrySummary
                    )
                } else if isObservingUnlockGate {
                    openUnlockGateAndStartAuthentication(
                        cycleID: lockCycleID,
                        trigger: trigger,
                        initialFrame: nil
                    )
                }
            }
        }

        await refreshReadinessState()
    }

    /// Ordered pre-uninstall cleanup executed inside `RecognizeMe.app` before elevated bundle removal:
    ///   Step 1: Stop lock-screen agent & unregister `SMAppService.mainApp` Login Item.
    ///   Step 4 (app-owned Keychain items): Clear Keychain escrow + template vault keys cleanly
    ///           while `RecognizeMe.app` still holds Keychain ACL ownership.
    func prepareForUninstall() async -> Bool {
        stop()
        return await Self.prepareForUninstall(permissions: permissions, adjudicator: pipelineRuntime.adjudicator)
    }

    static func prepareForUninstall(permissions: AgentSystemPermissions, adjudicator: UnlockAdjudicator) async -> Bool {
        let loginItemState = await Task.detached { AgentSystemPermissions.currentLoginItemState() }.value
        if loginItemState == .enabled || loginItemState == .requiresApproval {
            guard permissions.setLoginItemEnabled(false) else { return false }
        }
        for id in await adjudicator.enrolledUserIDs() {
            guard await adjudicator.removeEnrolledTemplate(userID: id) else { return false }
        }
        guard await adjudicator.clearEscrowedSecret(), await adjudicator.clearPersistedLockoutState() else { return false }
        do {
            try RecognizeMeKeychainItemStore.purgeAllRecognizeMeServices()
            do {
                try FileManager.default.removeItem(at: RecognizeMeSharedPaths.keychainLegacyMigrationMarkerFileURL)
            } catch CocoaError.fileNoSuchFile {}
            return true
        } catch {
            Self.logger.error("Uninstall preparation failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Records the finalized bundle version in-memory after one-shot install/upgrade finalization persists it.
    func recordFinalizedAppVersion(_ version: String) {
        currentSettings.lastSeenAppVersion = version
    }

    /// Refreshes Adjudicator readiness, enrolled templates count, Keychain escrow presence, and permissions.
    /// Executes Keychain & ServiceManagement IPC strictly off `@MainActor` via a single actor hop so the UI never blocks.
    /// Concurrent callers coalesce onto the in-flight pass and schedule at most one follow-up pass, preserving `forcePublish: true`.
    func refreshReadinessState(
        forcePublish: Bool = false,
        retryUnavailable: Bool = false,
        reloadExternalCameraApproval: Bool = true
    ) async {
        if retryUnavailable { pendingStorageRetry = true }
        if forcePublish {
            pendingForcePublish = true
        }
        if let running = readinessRefreshTask {
            pendingReadinessFollowUp = true
            await running.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.readinessRefreshTask = nil
                self.pendingReadinessFollowUp = false
                self.pendingForcePublish = false
            }

            var shouldReloadApproval = reloadExternalCameraApproval
            repeat {
                self.pendingReadinessFollowUp = false
                let shouldForcePublish = self.pendingForcePublish
                self.pendingForcePublish = false
                let retryStorage = self.pendingStorageRetry
                self.pendingStorageRetry = false

                await self.waitForPolicyReady()
                await self.permissions.refreshAsync()
                if shouldReloadApproval {
                    let approvalStore = self.externalCameraApprovalStore
                    do {
                        self.externalCameraApprovalRecord = try await Task.detached(priority: .utility) {
                            try approvalStore.load()
                        }.value
                    } catch {
                        self.externalCameraApprovalRecord = nil
                        NSLog("RecognizeMe: failed to load external camera approval: \(error)")
                    }
                }
                shouldReloadApproval = true
                guard self.startupPolicyState.isReady else {
                    self.readinessState = .lockedOut(reason: .system)
                    self.publishStatusSnapshot(force: shouldForcePublish)
                    continue
                }
                let summary = await self.pipelineRuntime.adjudicator.readinessSummary(retryUnavailable: retryStorage)
                guard self.startupPolicyState.isReady else { continue }
                self.vaultLoadFailure = summary.vaultLoadFailure
                self.islandController.viewModel.vaultUnavailable = summary.vaultLoadFailure != nil

                if self.readinessState != summary.readinessState {
                    self.readinessState = summary.readinessState
                }
                if self.enrolledUserCount != summary.enrolledUserCount {
                    self.enrolledUserCount = summary.enrolledUserCount
                }
                if self.hasEscrowedSecret != summary.hasEscrowedSecret {
                    self.hasEscrowedSecret = summary.hasEscrowedSecret
                }
                if self.adjudicatorCounters != summary.counters {
                    self.adjudicatorCounters = summary.counters
                }
                if self.templateEvolutionStatuses != summary.evolutionStatuses {
                    self.templateEvolutionStatuses = summary.evolutionStatuses
                }
                let currentSpaceID = self.islandController.spaceManager.activeSpaceID
                if self.activeSpaceID != currentSpaceID {
                    self.activeSpaceID = currentSpaceID
                }
                self.publishStatusSnapshot(force: shouldForcePublish)
            } while self.pendingReadinessFollowUp
        }
        readinessRefreshTask = task
        await task.value
    }

    /// Writes a strictly secret-free runtime status snapshot to `agent-status.json` for `RecognizeMe.prefPane`.
    /// Deduplicates unchanged snapshots and performs JSON encoding + disk write asynchronously off `@MainActor`.
    func publishStatusSnapshot(force: Bool = false, synchronous: Bool = false) {
        guard configuration.publishSystemStatusSnapshots else { return }
        let faceSnapshots: [EnrolledFaceSlotSnapshot] = templateEvolutionStatuses.map { evo in
            EnrolledFaceSlotSnapshot(
                userID: evo.userID,
                role: evo.faceRole,
                createdAtISO8601: evo.createdAt.map { RecognizeMeDateFormatting.iso8601String(from: $0) },
                confirmedDynamicCount: evo.confirmedDynamicCount,
                inferredDynamicCount: evo.inferredDynamicCount,
                maxDynamicObservations: evo.maxDynamicObservations
            )
        }
        let summaryConfirmedCount = faceSnapshots.reduce(0) { $0 + $1.confirmedDynamicCount }
        let summaryInferredCount = faceSnapshots.reduce(0) { $0 + $1.inferredDynamicCount }
        let summaryMaxDynamic = faceSnapshots.first?.maxDynamicObservations ?? TemplateEvolutionPolicy.defaultMaxDynamicObservationsPerUser

        let readinessString: String
        switch readinessState {
        case .ready: readinessString = "ready"
        case .noEnrolledTemplate: readinessString = "noEnrolledTemplate"
        case .vaultUnavailable: readinessString = "vaultUnavailable"
        case .noEscrowedSecret: readinessString = "noEscrowedSecret"
        case .lockedOut(let reason): readinessString = "lockedOut:\(reason.rawValue)"
        case .disabled: readinessString = "disabled"
        }

        let snapshot = RecognizeMeAgentStatusSnapshot(
            updatedAtISO8601: RecognizeMeDateFormatting.iso8601String(),
            appVersion: Self.cachedAppVersion,
            appBundlePath: Self.cachedBundlePath,
            agentPID: Self.cachedPID,
            isAgentRunning: isRunning,
            agentEnabled: currentSettings.agentEnabled,
            phase: phase.rawValue,
            cameraState: permissions.cameraState.rawValue,
            cameraAuthorized: permissions.cameraState.isGranted,
            accessibilityTrusted: permissions.controlAccess.permitsLockScreenControl,
            protectionOverride: permissions.controlAccess,
            loginItemState: permissions.loginItemState.rawValue,
            approvedExternalCamera: externalCameraApprovalRecord?.summary,
            enrolledUserCount: enrolledUserCount,
            enrolledFaces: faceSnapshots,
            hasEscrowedSecret: hasEscrowedSecret,
            readinessState: readinessString,
            startupPolicyState: startupPolicyState.statusName,
            vaultLoadError: vaultLoadFailure?.diagnostic,
            escrowReadError: escrowReadError,
            lastIslandPresentationError: lastIslandPresentationError,
            hasDynamicObservations: faceSnapshots.contains(where: \.hasDynamicObservations),
            confirmedDynamicCount: summaryConfirmedCount,
            inferredDynamicCount: summaryInferredCount,
            maxDynamicObservations: summaryMaxDynamic,
            totalUnlocked: adjudicatorCounters.totalUnlocked,
            totalNoMatch: adjudicatorCounters.totalNoMatch,
            lastUnlockTotalDurationMs: lastUnlockTotalDurationMs,
            activeSpaceID: activeSpaceID,
            spaceAbsoluteLevel: configuration.spaceAbsoluteLevel
        )

        if !force, let previous = lastPublishedSnapshot, snapshot.isContentEquivalent(to: previous) {
            return
        }
        lastPublishedSnapshot = snapshot

        let currentPID = Self.cachedPID
        if synchronous {
            Self.statusIOQueue.sync {
                if !snapshot.isAgentRunning,
                   RecognizeMeSettingsStore.isStatusSnapshotOwnedByDifferentLivePID(currentPID: currentPID) {
                    return
                }
                _ = RecognizeMeSettingsStore.saveStatusSnapshot(snapshot, notify: true)
            }
        } else {
            Self.statusIOQueue.async {
                if !snapshot.isAgentRunning,
                   RecognizeMeSettingsStore.isStatusSnapshotOwnedByDifferentLivePID(currentPID: currentPID) {
                    return
                }
                RecognizeMeSettingsStore.saveStatusSnapshot(snapshot, notify: true)
            }
        }
    }

    // MARK: - Escrow Secret & Lockout Actions (Called Strictly from Minimal Status UI)

    func saveEscrowedPasscode(_ rawPasscode: String) async throws {
        var bytes = Data(rawPasscode.utf8)
        defer { RecognizeMeSecureMemory.zeroOut(&bytes) }
        guard !bytes.isEmpty else {
            throw EscrowVaultError.secretNotConfigured
        }
        try await pipelineRuntime.adjudicator.storeEscrowedSecret(bytes)
        escrowReadError = nil
        guard await pipelineRuntime.adjudicator.recordManualAuthWatermark() else {
            await refreshReadinessState(forcePublish: true)
            throw AdjudicatorError.lockoutStateUnavailable
        }
        recordEvent(event: "escrow_secret_updated", detail: "keychain_stored")
        await refreshReadinessState()
    }

    @discardableResult
    func clearEscrowedPasscode() async -> Bool {
        guard await pipelineRuntime.adjudicator.clearEscrowedSecret() else {
            await refreshReadinessState(forcePublish: true)
            return false
        }
        escrowReadError = nil
        recordEvent(event: "escrow_secret_cleared", detail: "keychain_deleted")
        await refreshReadinessState()
        return true
    }

    func removeEnrolledTemplate(userID: UUID) async -> Bool {
        guard startupPolicyState.isReady else { return false }
        guard await pipelineRuntime.adjudicator.removeEnrolledTemplate(userID: userID) else {
            await refreshReadinessState(forcePublish: true)
            return false
        }
        recordEvent(event: "template_removed", detail: "userID=\(userID.uuidString.prefix(8))")
        let remaining = await pipelineRuntime.adjudicator.readinessSummary()
        var removed = remaining.vaultLoadFailure == nil
        if removed && remaining.enrolledUserCount == 0 {
            removed = await revokeExternalCameraApprovalAfterTemplateRemoval()
        }
        await refreshReadinessState(forcePublish: true)
        return removed
    }

    private func performExternalCameraApprovalRevocation() async -> (revokedDetail: String, error: Error?) {
        let approvalStore = externalCameraApprovalStore
        let cachedRecord = externalCameraApprovalRecord
        let outcome: (revokedRecord: ExternalCameraApprovalRecord?, error: Error?) = await Task.detached(priority: .utility) {
            let prior = cachedRecord ?? (try? approvalStore.load())
            do {
                try approvalStore.revoke()
                return (prior, nil)
            } catch {
                return (prior, error)
            }
        }.value
        let revokedDetail = outcome.revokedRecord.map {
            "revokedModelID=\($0.sanitizedModelID) revokedUidHash=\($0.uniqueIDAuditHash)"
        } ?? "revoked=none"
        return (revokedDetail, outcome.error)
    }

    func revokeExternalCameraApproval() async -> Bool {
        let (revokedDetail, revocationError) = await performExternalCameraApprovalRevocation()
        let activeIdentity = cameraFeed.activeCameraIdentity
        let activeDetail = activeIdentity.map {
            "activeSource=\($0.source.rawValue) activeModelID=\($0.sanitizedModelID) activeUidHash=\($0.uniqueIDAuditHash)"
        } ?? "activeSource=none"
        let stateLabel = isScreenLocked ? "locked" : "unlocked"

        if let error = revocationError {
            recordEvent(
                event: "external_camera_approval_revoke_failed",
                detail: "state=\(stateLabel) error=\(error) \(activeDetail) \(revokedDetail)"
            )
            return false
        }

        externalCameraApprovalRecord = nil
        if isScreenLocked && (isObservingUnlockGate || isScanningActive || isSensingALSPresence) {
            if activeIdentity?.source == .external {
                failClosedYield(
                    cycleID: lockCycleID,
                    phase: .yieldedToPasscode,
                    event: "external_camera_approval_revoked",
                    detail: "state=locked yielded=true \(activeDetail) \(revokedDetail)"
                )
            } else {
                // Built-in or Apple external display camera is active (not approval-gated), or async startup
                // has not selected hardware yet (caught by `handleLockCameraSelected` if `.external` resolves):
                // record the actual active camera source without interrupting non-external sessions.
                recordEvent(
                    event: "external_camera_approval_revoked",
                    detail: "state=locked yielded=false \(activeDetail) \(revokedDetail)",
                    includeLockElapsed: true
                )
            }
        } else {
            cameraFeed.stop()
            recordEvent(
                event: "external_camera_approval_revoked",
                detail: "state=\(stateLabel) yielded=false \(activeDetail) \(revokedDetail)",
                includeLockElapsed: isScreenLocked
            )
        }
        await refreshReadinessState(forcePublish: true)
        return true
    }

    @discardableResult
    private func revokeExternalCameraApprovalAfterTemplateRemoval() async -> Bool {
        let (revokedDetail, revocationError) = await performExternalCameraApprovalRevocation()
        if let error = revocationError {
            recordEvent(
                event: "external_camera_approval_clear_failed",
                detail: "error=\(error) \(revokedDetail)"
            )
        } else {
            externalCameraApprovalRecord = nil
            recordEvent(
                event: "external_camera_approval_cleared",
                detail: "reason=no_enrolled_templates \(revokedDetail)"
            )
        }
        if isScreenLocked && (isObservingUnlockGate || isScanningActive || isSensingALSPresence) {
            failClosedYield(
                cycleID: lockCycleID,
                phase: .yieldedToPasscode,
                event: "template_removal_yield",
                detail: "reason=no_enrolled_templates"
            )
        } else {
            cameraFeed.stop()
        }
        return revocationError == nil
    }

    func resetLockout() async -> RecognizeMeIPCServerReply {
        recordEvent(event: "reset_attempted", detail: "startup=\(startupPolicyState.statusName)")
        func finish(_ reply: RecognizeMeIPCServerReply) -> RecognizeMeIPCServerReply {
            recordEvent(event: "reset_result", detail: "result=\(reply.wireLine.trimmingCharacters(in: .newlines)) startup=\(startupPolicyState.statusName)")
            return reply
        }
        guard !isResettingLockout else { return finish(.busy) }
        isResettingLockout = true
        defer { isResettingLockout = false }

        let generation = lifecycleGeneration
        func canReset() -> Bool {
            isRunning && lifecycleGeneration == generation
                && (!sessionMonitor.isMonitoring || (!isScreenLocked && isConsoleSessionActive && sessionMonitor.isCurrentlyOnConsole))
                && !Task.isCancelled && !sessionMonitor.isCurrentlyLocked
        }
        guard canReset(), await confirmResetPassword() else { return finish(.resetFailed(.password)) }
        await waitForStartupReady()
        guard canReset() else { return finish(.resetFailed(.notReady)) }
        if !startupPolicyState.isReady {
            startPolicyInitialization()
            await waitForStartupReady()
        }
        guard startupPolicyState.isReady, sessionMonitor.isMonitoring, hasInstalledWorkspaceObservers else {
            return finish(.resetFailed(.startup))
        }
        guard canReset() else { return finish(.resetFailed(.notReady)) }
        let saved = await pipelineRuntime.adjudicator.resetLockoutAfterPasscodeAuth()
        if saved { escrowReadError = nil }
        await refreshReadinessState(forcePublish: true, retryUnavailable: true)
        guard saved else { return finish(.resetFailed(.keychain)) }
        guard vaultLoadFailure == nil else { return finish(.resetFailed(.vault)) }
        guard canReset(), case .ready = readinessState else { return finish(.resetFailed(.notReady)) }
        return finish(.ok)
    }

    func resetDynamicObservations(for userID: UUID?) async -> Bool {
        guard startupPolicyState.isReady else { return false }
        let summary = await pipelineRuntime.adjudicator.readinessSummary()
        guard summary.vaultLoadFailure == nil else { return false }
        let ids = userID.map { [$0] } ?? summary.evolutionStatuses.map(\.userID)
        do {
            for id in ids {
                _ = try await pipelineRuntime.adjudicator.resetDynamicObservations(userID: id)
            }
        } catch {
            recordEvent(event: "dynamic_reset_failed", detail: String(describing: error))
            await refreshReadinessState(forcePublish: true)
            return false
        }
        await refreshReadinessState(forcePublish: true)
        return true
    }

    // MARK: - Lock-Screen / Screensaver Transition Handling

    private func handleLockSessionSnapshotChanged(_ snapshot: LockScreenSessionSnapshot) {
        guard isRunning, startupPolicyState.isReady else { return }
        let wasOnConsole = previousOnConsole
        let isNowOnConsole = snapshot.isOnConsole
        previousOnConsole = isNowOnConsole
        isConsoleSessionActive = isNowOnConsole

        // 1. Off-console (Fast User Switching away to another macOS profile):
        //    Pause cleanly without invoking `handleScreenUnlocked()` (never play unlock sound,
        //    never commit confirmation frames, and never reset failure/reauth lockout).
        if !isNowOnConsole {
            if sessionMonitor.rawSessionLockState.rawScreenIsLocked || isScreenLocked || previousLockPresented {
                sawLockBeforeOrDuringOffConsole = true
            }
            if wasOnConsole || isScreenLocked || previousLockPresented || cameraFeed.isRunning || isScanningActive || isObservingUnlockGate || isSensingALSPresence {
                handleSessionResignedConsole()
            }
            return
        }

        // 2. Returned on-console (Fast User Switching back to this profile):
        if !wasOnConsole {
            handleSessionBecameActiveOnConsole(snapshot: snapshot)
            return
        }

        let wasScreenLocked = isScreenLocked
        let shouldPresent = snapshot.shouldPresentLockIsland
        isScreenLocked = shouldPresent

        if wasScreenLocked && !shouldPresent && !snapshot.isSessionLocked {
            onScreenUnlocked?()
        }

        if shouldPresent && !previousLockPresented {
            if isDisplayAsleep {
                if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
                    // Display is already asleep as the session locks (e.g. Apple Menu -> Sleep / Hot Corner Display Sleep).
                    // Defer camera startup until `screensDidWakeNotification` arrives with wake-passthrough.
                    previousLockPresented = true
                    pausedForScreenSaver = false
                    displayPausedForSleep = true
                    recordEvent(
                        event: "lock_detected_while_display_asleep",
                        detail: "deferred_until_wake(locked=\(snapshot.isSessionLocked),ui=\(snapshot.isLockUIShown))"
                    )
                    return
                }
                isDisplayAsleep = false
            }

            previousLockPresented = true
            pausedForScreenSaver = false

            let now = CACurrentMediaTime()
            let manualLockShortcutHeld = CGEventSource.flagsState(.hidSystemState)
                .contains([.maskControl, .maskCommand])
            let isRecentSleepWake: Bool
            if !manualLockShortcutHeld,
               let wakeAt = lastSleepWakeMediaTime,
               (now - wakeAt) <= LockScreenUnlockGateDefaults.sleepWakePassthroughWindowSeconds {
                isRecentSleepWake = true
                lastSleepWakeMediaTime = nil
            } else {
                isRecentSleepWake = false
            }

            beginLockScreenUnlockCycle(
                trigger: isRecentSleepWake
                    ? "lock_detected_after_sleep_wake(locked=\(snapshot.isSessionLocked),ui=\(snapshot.isLockUIShown),saver=\(snapshot.isScreenSaverActive))"
                    : "lock_detected(locked=\(snapshot.isSessionLocked),ui=\(snapshot.isLockUIShown),saver=\(snapshot.isScreenSaverActive))",
                lockUIShownInitially: snapshot.isLockUIShown,
                alreadyLockedOnWake: isRecentSleepWake,
                gateEntryMode: isRecentSleepWake ? .wakePassthrough : .strictObservation
            )
        } else if !shouldPresent && previousLockPresented {
            previousLockPresented = false
            pausedForScreenSaver = false
            handleScreenUnlocked()
        } else if shouldPresent && snapshot.isScreenSaverActive && (cameraFeed.isRunning || isScanningActive || isObservingUnlockGate || isSensingALSPresence) {
            // If screensaver takes over while observing or scanning, pause camera until screensaver ends / wakes
            // while keeping the Notch lock visible.
            pausedForScreenSaver = true
            cancelActiveLockCycle(dismissIsland: false)
            if islandController.isVisibleOnLockScreen && islandController.state != .yielded {
                islandController.transition(to: .idle)
            }
            recordEvent(event: "screensaver_paused_camera", detail: "screensaver_active")
        } else if shouldPresent && !snapshot.isScreenSaverActive && pausedForScreenSaver {
            pausedForScreenSaver = false
            beginLockScreenUnlockCycle(
                trigger: "screensaver_ended_while_locked",
                lockUIShownInitially: snapshot.isLockUIShown,
                alreadyLockedOnWake: true,
                gateEntryMode: .wakePassthrough
            )
        } else if shouldPresent {
            if !snapshot.isSessionLocked {
                // `CGSSessionScreenIsLocked` just became `false` while `loginwindow` is still dismissing
                // the Lock UI to enter the desktop: shut off the camera, Edge Light, ALS monitor, & watchdogs immediately
                // while keeping the Notch lock visible until the desktop actually appears (`!shouldPresent`).
                handleEdgeLightUnlockSucceeded()
                attemptTimeoutTask?.cancel()
                attemptTimeoutTask = nil
                alsPresenceMonitorTask?.cancel()
                alsPresenceMonitorTask = nil
                noFaceCameraParkTask?.cancel()
                noFaceCameraParkTask = nil
                reauthTimeoutTask?.cancel()
                reauthTimeoutTask = nil
                postInjectionWatchdogTask?.cancel()
                postInjectionWatchdogTask = nil
                isScanningActive = false
                isObservingUnlockGate = false
                isSensingALSPresence = false
                cameraFeed.stop()
            }
            if snapshot.isLockUIShown {
                if lockUIShownMediaTime == nil {
                    lockUIShownMediaTime = CACurrentMediaTime()
                }
                if (isObservingUnlockGate || isSensingALSPresence), !intentInputDetector.armed, let lockStart = lockSessionStartMediaTime {
                    armIntentInputDetectorNow(
                        lockMediaTime: lockStart,
                        enablePointerWakeAfterStillness: isSensingALSPresence
                    )
                }
            } else {
                lockUIShownMediaTime = nil
            }
        }
    }

    private func handleSessionResignedConsole() {
        let hadActiveCycle = previousLockPresented || isScreenLocked || cameraFeed.isRunning || isScanningActive || isObservingUnlockGate || isSensingALSPresence
        isScreenLocked = false
        previousLockPresented = false
        pausedForScreenSaver = false
        displayPausedForSleep = false
        lastSleepWakeMediaTime = nil
        didInjectInCurrentLock = false
        pendingEvolutionMatchInfo = nil

        // Finish any in-flight brightness restore synchronously before physical display ownership moves.
        islandController.edgeLightController.finishPendingBrightnessRestoreSynchronously()
        consoleSpaceSettleTask?.cancel()
        consoleSpaceSettleTask = nil
        cancelActiveLockCycle(dismissIsland: false)
        modelPrewarmTask?.cancel()
        modelPrewarmTask = nil
        scheduleIdleModelEviction()
        islandController.hideSilently()
        phase = .standbyUnlocked

        let adjudicator = pipelineRuntime.adjudicator
        Task {
            await adjudicator.discardPendingConfirmationWindow(reason: "console_session_resigned")
        }

        recordEvent(
            event: "console_session_resigned",
            detail: "hadActiveCycle=\(hadActiveCycle)"
        )
        publishStatusSnapshot()
    }

    private func handleSessionBecameActiveOnConsole(snapshot: LockScreenSessionSnapshot) {
        isDisplayAsleep = false
        displayPausedForSleep = false
        pausedForScreenSaver = false
        lastSleepWakeMediaTime = nil

        if configuration.startIslandController {
            islandController.refreshForConsoleActivation()
            activeSpaceID = islandController.spaceManager.activeSpaceID
            scheduleConsoleSpaceSettleRefresh()
        }

        let shouldPresent = snapshot.shouldPresentLockIsland
        isScreenLocked = shouldPresent

        if shouldPresent {
            sawLockBeforeOrDuringOffConsole = false
            previousLockPresented = true
            beginLockScreenUnlockCycle(
                trigger: "console_session_became_active_locked(locked=\(snapshot.isSessionLocked),ui=\(snapshot.isLockUIShown),saver=\(snapshot.isScreenSaverActive))",
                lockUIShownInitially: snapshot.isLockUIShown,
                alreadyLockedOnWake: true,
                gateEntryMode: .wakePassthrough,
                isConsoleReactivation: true
            )
        } else {
            previousLockPresented = false
            phase = .standbyUnlocked
            let shouldResetManualAuth = sawLockBeforeOrDuringOffConsole
            sawLockBeforeOrDuringOffConsole = false
            recordEvent(
                event: "console_session_became_active_unlocked",
                detail: "manualAuthReset=\(shouldResetManualAuth)"
            )
            onScreenUnlocked?()
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                if shouldResetManualAuth {
                    _ = await self.pipelineRuntime.adjudicator.resetLockoutAfterPasscodeAuth()
                }
                await self.refreshReadinessState(forcePublish: true, retryUnavailable: true)
            }
        }
    }

    private func beginLockScreenUnlockCycle(
        trigger: String,
        lockUIShownInitially: Bool,
        alreadyLockedOnWake: Bool = false,
        gateEntryMode: LockScreenUnlockGateEntryMode = .strictObservation,
        isConsoleReactivation: Bool = false
    ) {
        guard currentSettings.agentEnabled else {
            recordEvent(event: "lock_cycle_skipped_disabled", detail: trigger)
            return
        }
        guard startupPolicyState.isReady else {
            readinessState = .lockedOut(reason: .system)
            publishStatusSnapshot()
            recordEvent(
                event: "lock_cycle_blocked_policy_uninitialized",
                detail: "\(trigger) -> fail-closed(manual_unlock_required)"
            )
            return
        }
        cancelActiveLockCycle(dismissIsland: false)

        let effectiveGateEntryMode: LockScreenUnlockGateEntryMode =
            (gateEntryMode == .strictObservation && !currentSettings.delayUnlockAfterLock)
            ? .gateDisabled
            : gateEntryMode

        let cycleID = UUID()
        let now = CACurrentMediaTime()
        lockCycleID = cycleID
        lockSessionStartMediaTime = now
        lockUIShownMediaTime = lockUIShownInitially ? now : nil
        unlockGate = LockScreenUnlockGate(absenceThresholdSeconds: configuration.absenceThresholdSeconds)
        _ = unlockGate.beginCycle(lockTime: now, entryMode: effectiveGateEntryMode)
        facePresenceDetector.updateUnlockDistancePreset(currentSettings.unlockDistance)
        facePresenceDetector.resetPresenceTracking()
        lastTooFarAuditMediaTime = -.infinity
        prepareEdgeLightForNewLockCycle()
        failedAttemptsInCurrentLock = 0
        didInjectInCurrentLock = false
        pendingEvolutionMatchInfo = nil
        displayPausedForSleep = false
        pausedForScreenSaver = false
        isObservingUnlockGate = false
        isSensingALSPresence = false
        isUsingALSPresenceForCurrentCycle = false
        currentAttemptStartMediaTime = -.infinity
        emittedAuthFramesInCurrentAttempt = 0
        lastCloseFaceSeenMediaTime = -.infinity
        isScanningActive = false
        isHandlingAttemptOutcome = false
        isFrameInFlight = false
        activeCycleAllowsTransientRecovery = alreadyLockedOnWake || isConsoleReactivation
        transientCameraRetryCount = 0

        recordEvent(
            event: "lock_cycle_begin",
            detail: String(
                format: "%@ gateMode=%@ unlockDistance=%@(minSpan=%.2f)",
                trigger,
                effectiveGateEntryMode.rawValue,
                currentSettings.unlockDistance.rawValue,
                currentSettings.unlockDistance.minFaceSpanRatio
            ),
            includeLockElapsed: true
        )

        // Cancel any pending unlocked CoreML eviction and prewarm ANE models + Vision detector
        // in parallel with lock settle + camera ISP warm-up (~750 ms).
        modelEvictionTask?.cancel()
        modelEvictionTask = nil
        if enrolledUserCount > 0 && permissions.controlAccess.permitsLockScreenControl {
            modelPrewarmTask?.cancel()
            let runtime = pipelineRuntime
            let presenceDetector = facePresenceDetector
            modelPrewarmTask = Task.detached(priority: .userInitiated) {
                await runtime.preloadModels()
                presenceDetector.warmUpIfNeeded()
            }
        }

        let isFreshLockSession = (trigger != "display_wake_while_locked" && trigger != "system_wake_while_locked")

        activeAttemptTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // If a readiness refresh is currently in flight (e.g., right after enrollment), wait for it
            // so `externalCameraApprovalRecord` reflects the latest Keychain state before camera startup.
            if let pendingRefresh = self.readinessRefreshTask {
                await pendingRefresh.value
                guard self.isCycleActive(cycleID) else { return }
            }

            if isFreshLockSession {
                await self.pipelineRuntime.adjudicator.beginLockSession(sessionID: cycleID)
                guard self.isCycleActive(cycleID) else { return }
            }

            // 1. Strict fail-closed preflight (zero prompts, zero camera activation on failure).
            //    If a prior startup/post-update storage fault left Vault or Keychain unavailable,
            //    retry once on lock onset so transient faults self-heal without requiring a manual cycle.
            //    On Fast User Switching console reactivation, give WindowServer a brief bounded window
            //    to finish transferring console post-event access before failing preflight.
            var cameraAuth = self.permissions.refreshCameraAuthorization()
            var controlAccess = self.permissions.refreshControlAccess()
            if isConsoleReactivation && (!controlAccess.permitsLockScreenControl || !cameraAuth.isGranted) {
                for _ in 0..<4 {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard self.isCycleActive(cycleID), self.sessionMonitor.isCurrentlyOnConsole else { return }
                    cameraAuth = self.permissions.refreshCameraAuthorization()
                    controlAccess = self.permissions.refreshControlAccess()
                    if controlAccess.permitsLockScreenControl && cameraAuth.isGranted {
                        break
                    }
                }
            }
            let needsStorageRetry = self.vaultLoadFailure != nil
                || self.readinessState == .noEscrowedSecret
                || self.readinessState == .lockedOut(reason: .system)
            if needsStorageRetry {
                let summary = await self.pipelineRuntime.adjudicator.readinessSummary(retryUnavailable: true)
                guard self.isCycleActive(cycleID) else { return }
                self.vaultLoadFailure = summary.vaultLoadFailure
                self.enrolledUserCount = summary.enrolledUserCount
                self.hasEscrowedSecret = summary.hasEscrowedSecret
                self.templateEvolutionStatuses = summary.evolutionStatuses
            }
            let readiness = await self.pipelineRuntime.adjudicator.syncState()
            guard self.isCycleActive(cycleID) else { return }

            self.readinessState = readiness
            self.islandController.viewModel.vaultUnavailable = (readiness == .vaultUnavailable || self.vaultLoadFailure != nil)

            let readyUserCount: Int?
            if case .ready(let count) = readiness {
                readyUserCount = count
            } else {
                readyUserCount = nil
            }
            let canRunFaceAuth = controlAccess.permitsLockScreenControl && cameraAuth.isGranted && (readyUserCount != nil)
            self.publishStatusSnapshot()
            let initialIslandState: LockScreenIslandState = canRunFaceAuth ? .idle : .yielded

            // 2. Always keep the lock visible on the Notch while the Mac is locked (showing fingerprint-only
            //    immediately if Face ID is locked out or unavailable).
            let presented: Bool
            if alreadyLockedOnWake {
                presented = await self.islandController.presentAlreadyLockedForWakeAwaitingGeometry(
                    targetState: initialIslandState,
                    maxWaitFrames: isConsoleReactivation ? 60 : 15
                )
            } else {
                presented = await self.islandController.presentForLockScreenAwaitingGeometry(
                    targetState: initialIslandState,
                    eventMediaTime: now
                )
            }
            guard self.isCycleActive(cycleID) else { return }
            guard presented, self.islandController.isVisibleOnLockScreen else {
                let failureSummary = self.islandController.lastPresentationFailure?.logSummary
                    ?? "category=panel code=\(IslandPresentationFailureCode.panelNotVisibleAfterShow.rawValue) presented=\(presented) visible=\(self.islandController.isVisibleOnLockScreen)"
                self.lastIslandPresentationError = failureSummary
                self.publishStatusSnapshot()
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "island_presentation_failed",
                    detail: "\(failureSummary) -> fail-closed"
                )
                return
            }
            if self.lastIslandPresentationError != nil {
                self.lastIslandPresentationError = nil
                self.publishStatusSnapshot()
            }
            self.activeSpaceID = self.islandController.spaceManager.activeSpaceID

            if isConsoleReactivation && (!controlAccess.permitsLockScreenControl || !cameraAuth.isGranted) {
                cameraAuth = self.permissions.refreshCameraAuthorization()
                controlAccess = self.permissions.refreshControlAccess()
                self.publishStatusSnapshot()
                if controlAccess.permitsLockScreenControl && cameraAuth.isGranted && readyUserCount != nil && initialIslandState == .yielded {
                    self.islandController.transition(to: .idle)
                }
            }

            guard controlAccess.permitsLockScreenControl else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "preflight_failed_control_permission",
                    detail: "scope=\(controlAccess.scope.rawValue) postEventAccess=\(controlAccess.postEventAccess.map(String.init) ?? "unknown") startup=\(self.startupPolicyState.statusName)"
                )
                return
            }
            guard cameraAuth.isGranted else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "preflight_failed_no_camera",
                    detail: "cameraAuth=\(cameraAuth.rawValue) -> fingerprint-only on notch"
                )
                return
            }
            guard let userCount = readyUserCount else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "preflight_failed_adjudicator_not_ready",
                    detail: "readiness=\(String(describing: readiness)) -> fingerprint-only on notch"
                )
                return
            }

            self.recordEvent(
                event: alreadyLockedOnWake ? "island_wake_terminal_ready" : "island_expanded",
                detail: "users=\(userCount) space=\(self.activeSpaceID.map(String.init) ?? "nil")@\(self.configuration.spaceAbsoluteLevel)",
                includeLockElapsed: true
            )

            // Allow macOS loginwindow the remainder of `lockAppearSettleSeconds` (if any) before starting camera/focus checks.
            let elapsedSinceLock = CACurrentMediaTime() - now
            let remainingSettle = self.configuration.lockAppearSettleSeconds - elapsedSinceLock
            if !alreadyLockedOnWake && remainingSettle > 0.005 {
                try? await Task.sleep(for: .seconds(remainingSettle))
                guard self.isCycleActive(cycleID) else { return }
            }

            // Arm live reauthentication-timeout deadline watchdog if enabled so a lock screen that
            // stays awake across the timeout boundary yields quietly to fingerprint-only without shaking.
            if let remainingReauth = await self.pipelineRuntime.adjudicator.reauthWindowRemainingSeconds() {
                guard self.isCycleActive(cycleID) else { return }
                if remainingReauth <= 0 {
                    self.readinessState = .lockedOut(reason: .reauthTimeout)
                    self.publishStatusSnapshot()
                    self.failClosedYield(
                        cycleID: cycleID,
                        phase: .yieldedToPasscode,
                        event: "reauth_timeout_reached_yield",
                        detail: "timeoutSeconds=\(Int(self.configuration.reauthTimeoutSeconds))s"
                    )
                    return
                }
                self.scheduleReauthTimeoutWatchdog(cycleID: cycleID, remainingSeconds: remainingReauth)
            }

            // 3. Enforce unlock release gate & ALS human presence sensing:
            //    - When ALS CIE XYZ hardware is available & enabled:
            //        * Strict manual lock enters zero-camera ALS presence standby + HID wake (no idle timeout!).
            //        * Wake passthrough / gateDisabled starts verification immediately with ALS departure
            //          shutoff & bounded no-face park back to continuous ALS standby (no idle timeout!).
            //    - When ALS is unavailable or disabled: falls back cleanly to camera observation + legacy timeout.
            let initialALSReading = self.configuration.enableALSPresenceSensing ? self.pollHardwareALSReading() : nil
            if let initialALSReading {
                var alsConfig = self.configuration.alsPresenceConfiguration
                alsConfig.absenceThresholdSeconds = self.configuration.absenceThresholdSeconds
                self.alsPresenceStateMachine = ALSPresenceStateMachine(configuration: alsConfig)
                let hidAtLock = self.hidInputReader.readSnapshot()
                let userPresentAtLock = (trigger != "startup_already_locked")
                    && (hidAtLock.minInteractionAgeSeconds < 5.0)
                self.alsPresenceStateMachine.beginCycle(
                    timestamp: now,
                    initialReading: initialALSReading,
                    entryMode: effectiveGateEntryMode,
                    userPresentAtLockOnset: userPresentAtLock
                )
                self.isUsingALSPresenceForCurrentCycle = self.alsPresenceStateMachine.isConfidentMode
            } else {
                self.isUsingALSPresenceForCurrentCycle = false
                if self.configuration.enableALSPresenceSensing {
                    let reason = self.resolvedAmbientLightSensor().unavailableReason?.rawValue ?? "unavailable"
                    self.recordEvent(
                        event: "als_presence_unavailable_fallback",
                        detail: "reason=\(reason) -> camera_and_idle_timeout_fallback",
                        includeLockElapsed: true
                    )
                }
            }

            if let openTrigger = self.unlockGate.activeTrigger {
                self.recordEvent(
                    event: "unlock_gate_opened",
                    detail: openTrigger.telemetrySummary,
                    includeLockElapsed: true
                )
                await self.startAuthenticationAttempt(cycleID: cycleID, attemptNumber: 1, preserveCarouselVisual: false)
            } else if self.isUsingALSPresenceForCurrentCycle {
                self.startALSPresenceStandby(
                    cycleID: cycleID,
                    lockMediaTime: now,
                    isInitialPostLockGate: true
                )
            } else {
                self.startUnlockGateObservation(cycleID: cycleID, lockMediaTime: now)
            }
        }
    }

    // MARK: - ALS Continuous Human Presence Standby & Departure Shutoff

    private func startALSPresenceStandby(
        cycleID: UUID,
        lockMediaTime: CFTimeInterval,
        isInitialPostLockGate: Bool
    ) {
        guard isCycleActive(cycleID), isUsingALSPresenceForCurrentCycle else { return }

        alsPresenceMonitorTask?.cancel()
        alsPresenceMonitorTask = nil
        noFaceCameraParkTask?.cancel()
        noFaceCameraParkTask = nil
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil
        intentInputMonitorTask?.cancel()
        intentInputMonitorTask = nil

        isScanningActive = false
        isHandlingAttemptOutcome = false
        isFrameInFlight = false
        isObservingUnlockGate = isInitialPostLockGate
        isSensingALSPresence = true
        phase = .sensingPresence

        // Presence monitoring NEVER opens the camera.
        if cameraFeed.isRunning {
            cameraFeed.stop()
        }
        if islandController.isVisibleOnLockScreen && islandController.state != .idle && islandController.state != .yielded {
            islandController.transition(to: .idle)
        }

        let currentLux = alsPresenceStateMachine.lastSample?.lux
        let luxSummary = currentLux.map { String(format: "%.2f", $0) } ?? "nil"
        recordEvent(
            event: "als_presence_standby_entered",
            detail: "initialGate=\(isInitialPostLockGate) baselineLux=\(luxSummary) continuousAvailable=true cameraOff=true",
            includeLockElapsed: true
        )

        intentInputDetector.reset()
        let pointerAlreadyStill = !isInitialPostLockGate
        if lockUIShownMediaTime != nil || LockScreenSessionMonitor.queryLockUIIsShowing() || !isInitialPostLockGate {
            armIntentInputDetectorNow(
                lockMediaTime: lockMediaTime,
                enablePointerWakeAfterStillness: true,
                pointerAlreadyStill: pointerAlreadyStill
            )
        }

        let hidTickInterval = LockScreenUnlockGateDefaults.inputPollIntervalSeconds // 50 ms
        let alsInterval = max(0.05, configuration.alsPollIntervalSeconds)
        let alsEveryNTicks = max(1, Int((alsInterval / hidTickInterval).rounded()))

        alsPresenceMonitorTask = Task { @MainActor [weak self] in
            var tickCount: UInt64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(hidTickInterval))
                guard let self,
                      !Task.isCancelled,
                      self.isCycleActive(cycleID),
                      self.isSensingALSPresence else {
                    return
                }
                tickCount &+= 1

                // 1. Device interaction wake (keyboard, clicks, settled trackpad/mouse movement & scroll).
                if !self.intentInputDetector.armed {
                    let crossProfileFallbackReady = (CACurrentMediaTime() - lockMediaTime) >= 0.40
                        && !self.sessionMonitor.snapshot.isScreenSaverActive
                        && !LockScreenSessionMonitor.isSystemScreenSaverRunning()
                        && self.sessionMonitor.isCurrentlyOnConsole
                    if self.lockUIShownMediaTime != nil || LockScreenSessionMonitor.queryLockUIIsShowing() || crossProfileFallbackReady {
                        self.armIntentInputDetectorNow(
                            lockMediaTime: lockMediaTime,
                            enablePointerWakeAfterStillness: true,
                            pointerAlreadyStill: pointerAlreadyStill
                        )
                    }
                } else {
                    let hidSnap = self.hidInputReader.readSnapshot()
                    if let detected = self.intentInputDetector.poll(snapshot: hidSnap) {
                        _ = self.unlockGate.recordWakeIntentInput(
                            kind: detected.kind,
                            eventMediaTime: detected.eventMediaTime
                        )
                        let now = CACurrentMediaTime()
                        self.alsPresenceStateMachine.markPresentFromHIDWake(
                            reading: self.pollHardwareALSReading(),
                            timestamp: now
                        )
                        self.recordEvent(
                            event: "als_presence_hid_wake",
                            detail: "kind=\(detected.kind.rawValue)",
                            includeLockElapsed: true
                        )
                        self.wakeCameraFromALSStandby(
                            cycleID: cycleID,
                            triggerSummary: "user_intent_input(kind=\(detected.kind.rawValue))"
                        )
                        return
                    }
                }

                // 2. Read-only 10 Hz ALS CIE XYZ human presence state machine.
                if tickCount % UInt64(alsEveryNTicks) == 0 {
                    let now = CACurrentMediaTime()
                    let hidSnap = self.hidInputReader.readSnapshot()
                    let recentHID = hidSnap.minInteractionAgeSeconds < 1.5
                    let event: ALSPresenceEvent
                    if let reading = self.pollHardwareALSReading() {
                        event = self.alsPresenceStateMachine.ingest(
                            reading: reading,
                            timestamp: now,
                            recentHIDActivity: recentHID
                        )
                    } else {
                        let reason = self.resolvedAmbientLightSensor().unavailableReason?.rawValue ?? "event_read_failed"
                        event = self.alsPresenceStateMachine.ingestReadFailure(reason: reason, timestamp: now)
                    }

                    switch event {
                    case .none, .sustainedPresence, .departureConfirmed:
                        break

                    case .postLockDepartureConfirmed(let emptyLux, let elapsedAbsence):
                        self.recordEvent(
                            event: "als_presence_post_lock_absent",
                            detail: String(format: "emptyBaselineLux=%.2f absenceSec=%.2f cameraOff=true", emptyLux, elapsedAbsence),
                            includeLockElapsed: true
                        )

                    case .passByRejected(let durationSec, let peakRelDelta):
                        self.recordEvent(
                            event: "als_presence_pass_by_ignored",
                            detail: String(format: "durationSec=%.2f peakRelDeltaY=%.3f cameraOff=true", durationSec, peakRelDelta),
                            includeLockElapsed: true
                        )

                    case .ambientLightingReanchored(let kind, let prevLux, let newLux):
                        self.recordEvent(
                            event: "als_presence_ambient_reanchored",
                            detail: String(format: "kind=%@ prevLux=%.2f newLux=%.2f cameraOff=true", kind.rawValue, prevLux, newLux),
                            includeLockElapsed: true
                        )

                    case .sitDownConfirmed(let baseLux, let curLux, let relDelta, let chrShift, let interruptedSec):
                        _ = self.unlockGate.openForALSPresence(resumedAfterInterruptionSeconds: interruptedSec)
                        let interruptText = interruptedSec.map { String(format: "%.2f", $0) } ?? "none"
                        self.recordEvent(
                            event: "als_presence_sit_down_wake",
                            detail: String(
                                format: "baseLux=%.2f curLux=%.2f relDeltaY=%.3f chrShift=%.4f interruptedSec=%@",
                                baseLux,
                                curLux,
                                relDelta,
                                chrShift,
                                interruptText
                            ),
                            includeLockElapsed: true
                        )
                        self.wakeCameraFromALSStandby(
                            cycleID: cycleID,
                            triggerSummary: self.unlockGate.activeTrigger?.telemetrySummary ?? "als_presence"
                        )
                        return

                    case .degradedToUncertain(let reason), .degradedToUnavailable(let reason):
                        self.fallbackFromALSPresenceToLegacy(cycleID: cycleID, reason: reason)
                        return
                    }
                }
            }
        }
    }

    private func wakeCameraFromALSStandby(
        cycleID: UUID,
        triggerSummary: String
    ) {
        guard isCycleActive(cycleID), isSensingALSPresence else { return }

        isSensingALSPresence = false
        isObservingUnlockGate = false
        observationGeneration &+= 1
        alsPresenceMonitorTask?.cancel()
        alsPresenceMonitorTask = nil
        intentInputMonitorTask?.cancel()
        intentInputMonitorTask = nil
        intentInputDetector.reset()
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil

        recordEvent(
            event: "unlock_gate_opened",
            detail: triggerSummary,
            includeLockElapsed: true
        )

        let nextAttempt = failedAttemptsInCurrentLock + 1
        activeAttemptTask?.cancel()
        activeAttemptTask = Task { @MainActor [weak self] in
            await self?.startAuthenticationAttempt(
                cycleID: cycleID,
                attemptNumber: nextAttempt,
                preserveCarouselVisual: false,
                initialFrame: nil
            )
        }
    }

    private func parkCameraToALSStandby(cycleID: UUID, reason: String) {
        guard isCycleActive(cycleID), isUsingALSPresenceForCurrentCycle, !isHandlingAttemptOutcome else { return }
        guard let lockStart = lockSessionStartMediaTime else { return }

        alsPresenceMonitorTask?.cancel()
        alsPresenceMonitorTask = nil
        noFaceCameraParkTask?.cancel()
        noFaceCameraParkTask = nil
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil
        cameraRetryTask?.cancel()
        cameraRetryTask = nil
        activeAttemptTask?.cancel()
        activeAttemptTask = nil

        isScanningActive = false
        isFrameInFlight = false
        pendingCameraSourceAuditAttempt = nil
        pendingAuthAttemptStartAudit = nil
        stopEdgeLightForSessionEnd(immediate: false)
        cameraFeed.stop()

        let activeSession = authSession
        authSession = nil
        if let activeSession {
            Task { await activeSession.cancel() }
        }

        recordEvent(
            event: "als_camera_parked_to_standby",
            detail: "reason=\(reason) failedAttemptsPreserved=\(failedAttemptsInCurrentLock)/\(configuration.maxFailedAttempts)",
            includeLockElapsed: true
        )

        startALSPresenceStandby(
            cycleID: cycleID,
            lockMediaTime: lockStart,
            isInitialPostLockGate: false
        )
    }

    private func startActiveScanALSPresenceMonitor(cycleID: UUID) {
        guard isCycleActive(cycleID), isUsingALSPresenceForCurrentCycle else { return }

        alsPresenceMonitorTask?.cancel()
        let pollInterval = max(0.05, configuration.alsPollIntervalSeconds)
        alsPresenceMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pollInterval))
                guard let self,
                      !Task.isCancelled,
                      self.isCycleActive(cycleID),
                      self.isScanningActive,
                      self.isUsingALSPresenceForCurrentCycle,
                      !self.isHandlingAttemptOutcome else {
                    return
                }

                let now = CACurrentMediaTime()
                let hidSnap = self.hidInputReader.readSnapshot()
                let recentHID = hidSnap.minInteractionAgeSeconds < 1.5
                let event: ALSPresenceEvent
                if let reading = self.pollHardwareALSReading() {
                    event = self.alsPresenceStateMachine.ingest(
                        reading: reading,
                        timestamp: now,
                        recentHIDActivity: recentHID
                    )
                } else {
                    let reason = self.resolvedAmbientLightSensor().unavailableReason?.rawValue ?? "event_read_failed"
                    event = self.alsPresenceStateMachine.ingestReadFailure(reason: reason, timestamp: now)
                }

                switch event {
                case .departureConfirmed(let occupiedLux, let restoredLux, let dwell):
                    let sinceLastFace = now - self.lastCloseFaceSeenMediaTime
                    if !self.isEdgeLightActive && sinceLastFace >= 0.90 {
                        let summary = String(
                            format: "als_departure(occupiedLux=%.2f,restoredLux=%.2f,dwellSec=%.2f)",
                            occupiedLux,
                            restoredLux,
                            dwell
                        )
                        self.parkCameraToALSStandby(cycleID: cycleID, reason: summary)
                        return
                    }

                case .degradedToUncertain(let reason), .degradedToUnavailable(let reason):
                    self.isUsingALSPresenceForCurrentCycle = false
                    self.recordEvent(
                        event: "als_presence_fallback_engaged",
                        detail: "phase=scanning reason=\(reason) -> legacy_idle_timeout",
                        includeLockElapsed: true
                    )
                    self.noFaceCameraParkTask?.cancel()
                    self.noFaceCameraParkTask = nil
                    self.scheduleUnattendedIdleWatchdog(cycleID: cycleID)
                    return

                default:
                    break
                }
            }
        }
    }

    private func scheduleNoFaceCameraParkWatchdog(cycleID: UUID) {
        noFaceCameraParkTask?.cancel()
        guard isUsingALSPresenceForCurrentCycle else { return }

        let parkWindow = max(0.25, configuration.alsNoFaceCameraParkSeconds)
        noFaceCameraParkTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self,
                      self.isCycleActive(cycleID),
                      self.isScanningActive,
                      self.isUsingALSPresenceForCurrentCycle,
                      !self.isHandlingAttemptOutcome else {
                    return
                }

                let now = CACurrentMediaTime()
                let anchor = max(self.currentAttemptStartMediaTime, self.lastCloseFaceSeenMediaTime)
                let remaining = (anchor + parkWindow) - now
                if remaining > 0.02 {
                    try? await Task.sleep(for: .seconds(remaining))
                    continue
                }

                // Wait briefly if ISP warmup has not delivered any frame yet and total elapsed < 2.5 s.
                let totalElapsed = now - self.currentAttemptStartMediaTime
                if self.emittedAuthFramesInCurrentAttempt == 0 && totalElapsed < max(parkWindow, 2.5) {
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }

                // No in-range face observed across the verification window -> re-anchor ALS empty baseline & turn camera OFF.
                self.alsPresenceStateMachine.reanchorAbsentAfterNoFaceCameraCheck(
                    reading: self.pollHardwareALSReading(),
                    timestamp: CACurrentMediaTime()
                )
                self.parkCameraToALSStandby(
                    cycleID: cycleID,
                    reason: String(format: "no_face_verification_window(%.2fs)", parkWindow)
                )
                return
            }
        }
    }

    private func fallbackFromALSPresenceToLegacy(cycleID: UUID, reason: String) {
        guard isCycleActive(cycleID) else { return }

        isUsingALSPresenceForCurrentCycle = false
        isSensingALSPresence = false
        alsPresenceMonitorTask?.cancel()
        alsPresenceMonitorTask = nil
        noFaceCameraParkTask?.cancel()
        noFaceCameraParkTask = nil

        recordEvent(
            event: "als_presence_fallback_engaged",
            detail: "reason=\(reason) -> legacy_camera_and_idle_timeout",
            includeLockElapsed: true
        )

        let lockStart = lockSessionStartMediaTime ?? CACurrentMediaTime()
        if unlockGate.isObserving {
            startUnlockGateObservation(cycleID: cycleID, lockMediaTime: lockStart)
        } else {
            let nextAttempt = failedAttemptsInCurrentLock + 1
            activeAttemptTask?.cancel()
            activeAttemptTask = Task { @MainActor [weak self] in
                await self?.startAuthenticationAttempt(
                    cycleID: cycleID,
                    attemptNumber: nextAttempt,
                    preserveCarouselVisual: false
                )
            }
        }
    }

    // MARK: - Post-Lock Unlock Gate Observation (Trigger A: Absence->Arrival, Trigger B: Key/Click)

    private func startUnlockGateObservation(cycleID: UUID, lockMediaTime: CFTimeInterval) {
        guard isCycleActive(cycleID), unlockGate.isObserving else { return }

        isObservingUnlockGate = true
        observationGeneration &+= 1
        isScanningActive = false
        isHandlingAttemptOutcome = false
        isFrameInFlight = false
        phase = .observingUnlockGate

        recordEvent(
            event: "unlock_gate_observing",
            detail: String(format: "absenceThreshold=%.2fs", unlockGate.absenceThresholdSeconds),
            includeLockElapsed: true
        )

        startIntentInputMonitor(cycleID: cycleID, lockMediaTime: lockMediaTime)
        scheduleUnattendedIdleWatchdog(cycleID: cycleID)

        // Start camera feed freshly in zero-copy CVPixelBuffer mode for post-lock absence/presence observation.
        cameraFeed.setRasterizeCGImage(false)
        if !cameraFeed.isRunning {
            startCameraFeedForLockCycle(cycleID: cycleID)
        } else {
            cameraFeed.setConsumerBusy(false)
        }
    }

    private func startCameraFeedForLockCycle(cycleID: UUID) {
        let detector = facePresenceDetector
        cameraFeed.start(
            approvedExternalCamera: externalCameraApprovalRecord?.matchIdentity,
            onFrame: { [weak self] frame in
                self?.handleCameraFeedFrameOnVideoQueue(frame, cycleID: cycleID, detector: detector)
            },
            onCameraSelected: { [weak self] identity in
                Task { @MainActor [weak self] in
                    self?.handleLockCameraSelected(identity, cycleID: cycleID)
                }
            },
            onError: { [weak self] camError in
                Task { @MainActor [weak self] in
                    self?.handleCameraFeedError(camError, cycleID: cycleID)
                }
            }
        )
    }

    private func armIntentInputDetectorNow(
        lockMediaTime: CFTimeInterval,
        enablePointerWakeAfterStillness: Bool = false,
        pointerAlreadyStill: Bool = false
    ) {
        guard !intentInputDetector.armed else { return }
        if lockUIShownMediaTime == nil {
            lockUIShownMediaTime = CACurrentMediaTime()
        }
        let baseline = hidInputReader.readSnapshot()
        let minimumEventTime = max(
            baseline.mediaTime,
            lockMediaTime + LockScreenUnlockGateDefaults.postLockInputGraceSeconds
        )
        let minimumPointerTime = max(
            minimumEventTime,
            lockMediaTime + 0.80
        )
        intentInputDetector.arm(
            baseline: baseline,
            minimumEventMediaTime: minimumEventTime,
            enablePointerWakeAfterStillness: enablePointerWakeAfterStillness,
            minimumPointerEventMediaTime: minimumPointerTime,
            pointerAlreadyStill: pointerAlreadyStill
        )
    }

    private func startIntentInputMonitor(cycleID: UUID, lockMediaTime: CFTimeInterval) {
        intentInputMonitorTask?.cancel()
        intentInputMonitorTask = nil
        intentInputDetector.reset()

        if lockUIShownMediaTime != nil || LockScreenSessionMonitor.queryLockUIIsShowing() {
            armIntentInputDetectorNow(lockMediaTime: lockMediaTime)
        }

        let activePollInterval = LockScreenUnlockGateDefaults.inputPollIntervalSeconds
        let relaxedPollInterval: TimeInterval = 0.12
        intentInputMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = (self?.unlockGate.isAbsenceSatisfied == true) ? relaxedPollInterval : activePollInterval
                try? await Task.sleep(for: .seconds(interval))
                guard let self,
                      self.isCycleActive(cycleID),
                      self.isObservingUnlockGate,
                      !Task.isCancelled else {
                    return
                }

                if !self.intentInputDetector.armed {
                    let crossProfileFallbackReady = (CACurrentMediaTime() - lockMediaTime) >= 0.40
                        && !self.sessionMonitor.snapshot.isScreenSaverActive
                        && !LockScreenSessionMonitor.isSystemScreenSaverRunning()
                        && self.sessionMonitor.isCurrentlyOnConsole
                    if self.lockUIShownMediaTime != nil || LockScreenSessionMonitor.queryLockUIIsShowing() || crossProfileFallbackReady {
                        self.armIntentInputDetectorNow(lockMediaTime: lockMediaTime)
                    }
                    continue
                }

                let snapshot = self.hidInputReader.readSnapshot()
                if let detected = self.intentInputDetector.poll(snapshot: snapshot) {
                    let transition = self.unlockGate.recordUserIntentInput(
                        kind: detected.kind,
                        eventMediaTime: detected.eventMediaTime
                    )
                    if case .opened(let trigger) = transition {
                        self.openUnlockGateAndStartAuthentication(
                            cycleID: cycleID,
                            trigger: trigger,
                            initialFrame: nil
                        )
                        return
                    }
                }
            }
        }
    }

    private func openUnlockGateAndStartAuthentication(
        cycleID: UUID,
        trigger: LockScreenUnlockGateTrigger,
        initialFrame: LockScreenCameraFrame?
    ) {
        guard isCycleActive(cycleID), isObservingUnlockGate else { return }

        isObservingUnlockGate = false
        observationGeneration &+= 1
        intentInputMonitorTask?.cancel()
        intentInputMonitorTask = nil
        intentInputDetector.reset()
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil
        isFrameInFlight = true
        cameraFeed.setConsumerBusy(true)

        recordEvent(
            event: "unlock_gate_opened",
            detail: trigger.telemetrySummary,
            includeLockElapsed: true
        )

        activeAttemptTask?.cancel()
        activeAttemptTask = Task { @MainActor [weak self] in
            await self?.startAuthenticationAttempt(
                cycleID: cycleID,
                attemptNumber: 1,
                preserveCarouselVisual: false,
                initialFrame: initialFrame
            )
        }
    }

    private func startAuthenticationAttempt(
        cycleID: UUID,
        attemptNumber: Int,
        preserveCarouselVisual: Bool,
        initialFrame: LockScreenCameraFrame? = nil
    ) async {
        guard isCycleActive(cycleID) else { return }

        isHandlingAttemptOutcome = false
        isFrameInFlight = false
        isScanningActive = true
        currentAttemptStartMediaTime = CACurrentMediaTime()
        emittedAuthFramesInCurrentAttempt = 0
        lastCloseFaceSeenMediaTime = -.infinity
        if !preserveCarouselVisual {
            phase = .authenticating
            islandController.transition(to: .authenticating)
        }

        // Construct fresh AuthenticationSession off `@MainActor` so cold CoreML model loading never stalls lock UI.
        let runtime = pipelineRuntime
        let customSessionFactory = authenticationSessionFactory
        let configuredMinFaceSpanRatio = currentSettings.unlockDistance.minFaceSpanRatio
        let session: any LockScreenAuthenticationSessionRunning
        do {
            session = try await Task.detached(priority: .userInitiated) {
                if let customSessionFactory {
                    return try customSessionFactory(configuredMinFaceSpanRatio)
                }
                return try runtime.makeAuthenticationSession(
                    minFaceSpanRatio: configuredMinFaceSpanRatio,
                    minDetectionConfidence: FaceProximityGeometry.defaultMinDetectionConfidence,
                    maxQuorumInterFrameGapSeconds: 1.5,
                    enableApproachSettleFrame: true
                )
            }.value
        } catch {
            failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "auth_session_create_failed",
                detail: "provider_error=\(error.localizedDescription)"
            )
            return
        }
        guard isCycleActive(cycleID) else { return }

        let operationID = UUID()
        let started = await session.start(operationID: operationID) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.handleAuthenticationResult(result, cycleID: cycleID, attemptNumber: attemptNumber)
            }
        }
        guard isCycleActive(cycleID) else {
            await session.cancel()
            return
        }
        guard started else {
            // `onResult(.precheckFailure)` already fired -> fail closed.
            return
        }

        self.authSession = session
        // Re-sync live setting in case `applySettings` ran while CoreML/session startup awaited off-main.
        session.updateMinFaceSpanRatio(currentSettings.unlockDistance.minFaceSpanRatio)
        beginEdgeLightMonitoringForActiveAuth(cycleID: cycleID)
        if let knownIdentity = initialFrame?.cameraIdentity ?? cameraFeed.activeCameraIdentity {
            pendingAuthAttemptStartAudit = nil
            pendingCameraSourceAuditAttempt = nil
            recordAuthAttemptStartedAudit(
                attemptNumber: attemptNumber,
                preserveCarouselVisual: preserveCarouselVisual,
                operationID: operationID,
                identity: knownIdentity
            )
            recordEvent(
                event: "auth_camera_source",
                detail: "attempt=\(attemptNumber) \(knownIdentity.auditSummary)",
                includeLockElapsed: true
            )
        } else {
            // Wake-passthrough path starts authentication before `cameraFeed` selects hardware on `sessionQueue`.
            // Defer `auth_attempt_started` and `auth_camera_source` until `onCameraSelected` fires so the
            // first attempt audit line records the real camera source + sanitized device metadata instead of `unknown`.
            pendingAuthAttemptStartAudit = (attemptNumber, preserveCarouselVisual, operationID)
            pendingCameraSourceAuditAttempt = attemptNumber
        }

        if isUsingALSPresenceForCurrentCycle {
            // ALS continuous availability mode: never schedule terminal `unattended_idle_yield`;
            // instead, monitor ALS departure (~1.1 s) and bounded no-face verification window
            // so the camera parks cleanly back into zero-camera ALS standby when nobody is present.
            attemptTimeoutTask?.cancel()
            attemptTimeoutTask = nil
            startActiveScanALSPresenceMonitor(cycleID: cycleID)
            scheduleNoFaceCameraParkWatchdog(cycleID: cycleID)
        } else {
            // Non-ALS / uncertain-ALS fallback: generous unattended-screen idle ceiling
            // (resets whenever a face is seen; NEVER shakes or interrupts normal scanning).
            scheduleUnattendedIdleWatchdog(cycleID: cycleID)
        }

        // Keep lock-screen camera feed continuously open across retries (zero stop/start flicker).
        cameraFeed.setRasterizeCGImage(true)
        if !cameraFeed.isRunning {
            startCameraFeedForLockCycle(cycleID: cycleID)
        } else if let initialFrame {
            handleCameraFrame(initialFrame, cycleID: cycleID)
        } else {
            // Brief post-arrival settle so a user stepping/leaning back into view finishes moving
            // before the 3-frame neural PAD quorum window starts (prevents arrival-frame motion blur).
            try? await Task.sleep(for: .milliseconds(180))
            guard isCycleActive(cycleID), self.authSession === session else { return }
            cameraFeed.setConsumerBusy(false)
        }
    }

    private func recordAuthAttemptStartedAudit(
        attemptNumber: Int,
        preserveCarouselVisual: Bool,
        operationID: UUID,
        identity: CameraDeviceIdentity?
    ) {
        let cameraDetail: String
        if let identity {
            cameraDetail = "cameraSource=\(identity.source.rawValue) modelID=\(identity.sanitizedModelID) uidHash=\(identity.uniqueIDAuditHash)"
        } else {
            cameraDetail = "cameraSource=unknown"
        }
        recordEvent(
            event: "auth_attempt_started",
            detail: "attempt=\(attemptNumber)/\(configuration.maxFailedAttempts) \(cameraDetail) unlockDistance=\(currentSettings.unlockDistance.rawValue) continuous=true carouselBg=\(preserveCarouselVisual) op=\(operationID.uuidString.prefix(8))",
            includeLockElapsed: true
        )
    }

    /// Defense-in-depth guard ensuring `.external` callbacks and frames fail closed if
    /// approval was revoked concurrently with asynchronous `sessionQueue` / `videoQueue` delivery.
    private func ensureExternalCameraApprovedIfNeeded(
        source: CameraSourceKind,
        identity: CameraDeviceIdentity?,
        cycleID: UUID,
        reason: String
    ) -> Bool {
        guard source == .external else { return true }
        let effectiveIdentity = identity ?? cameraFeed.activeCameraIdentity
        guard let approved = externalCameraApprovalRecord?.matchIdentity,
              let effectiveIdentity,
              approved.matches(effectiveIdentity.matchIdentity) else {
            let activeDetail = effectiveIdentity.map {
                "activeSource=\($0.source.rawValue) activeModelID=\($0.sanitizedModelID) activeUidHash=\($0.uniqueIDAuditHash)"
            } ?? "activeSource=\(source.rawValue)"
            failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "external_camera_approval_revoked",
                detail: "state=locked yielded=true \(activeDetail) reason=\(reason)"
            )
            return false
        }
        return true
    }

    private func handleLockCameraSelected(_ identity: CameraDeviceIdentity, cycleID: UUID) {
        guard isCycleActive(cycleID) else { return }

        guard ensureExternalCameraApprovedIfNeeded(
            source: identity.source,
            identity: identity,
            cycleID: cycleID,
            reason: "revoked_during_startup"
        ) else {
            return
        }

        recordEvent(
            event: "lock_camera_source_selected",
            detail: identity.auditSummary,
            includeLockElapsed: true
        )

        if let pendingStart = pendingAuthAttemptStartAudit {
            pendingAuthAttemptStartAudit = nil
            recordAuthAttemptStartedAudit(
                attemptNumber: pendingStart.attemptNumber,
                preserveCarouselVisual: pendingStart.preserveCarouselVisual,
                operationID: pendingStart.operationID,
                identity: identity
            )
        }
        if let attemptNumber = pendingCameraSourceAuditAttempt {
            pendingCameraSourceAuditAttempt = nil
            recordEvent(
                event: "auth_camera_source",
                detail: "attempt=\(attemptNumber) \(identity.auditSummary)",
                includeLockElapsed: true
            )
        }
    }

    private func scheduleUnattendedIdleWatchdog(cycleID: UUID) {
        attemptTimeoutTask?.cancel()
        let idleLimitSec = max(0.5, configuration.attemptTimeoutSeconds)
        attemptTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(idleLimitSec))
            guard let self, self.isCycleActive(cycleID), !Task.isCancelled else { return }
            self.handleUnattendedIdleCeiling(cycleID: cycleID, idleSeconds: idleLimitSec)
        }
    }

    private func scheduleReauthTimeoutWatchdog(cycleID: UUID, remainingSeconds: TimeInterval) {
        reauthTimeoutTask?.cancel()
        let delaySec = max(0.05, remainingSeconds)
        reauthTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard let self, self.isCycleActive(cycleID), !Task.isCancelled else { return }
            let latestReadiness = await self.pipelineRuntime.adjudicator.syncState()
            guard self.isCycleActive(cycleID), !Task.isCancelled else { return }
            guard case .lockedOut(let reason) = latestReadiness, reason == .reauthTimeout else {
                if let updatedRemaining = await self.pipelineRuntime.adjudicator.reauthWindowRemainingSeconds(),
                   updatedRemaining > 0,
                   self.isCycleActive(cycleID) {
                    self.scheduleReauthTimeoutWatchdog(cycleID: cycleID, remainingSeconds: updatedRemaining)
                }
                return
            }
            guard (self.isScanningActive || self.isObservingUnlockGate || self.isSensingALSPresence), !self.isHandlingAttemptOutcome else { return }
            self.readinessState = latestReadiness
            self.publishStatusSnapshot()
            self.failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "reauth_timeout_reached_yield",
                detail: "timeoutSeconds=\(Int(self.configuration.reauthTimeoutSeconds))s"
            )
        }
    }

    private nonisolated func handleCameraFeedFrameOnVideoQueue(
        _ frame: LockScreenCameraFrame,
        cycleID: UUID,
        detector: any LockScreenFacePresenceDetecting
    ) {
        // Zero-copy observation fast path: run Vision face-rect directly on `videoQueue` from `CVPixelBuffer`,
        // skipping 3.68 MB CGImage rasterization and eliminating two redundant actor hops.
        if frame.image == nil, let pixelBuffer = frame.pixelBuffer {
            let facePresent = detector.detectFacePresent(in: pixelBuffer, orientation: .upMirrored)
            let mediaTimestamp = frame.mediaTimestamp
            let cameraSource = frame.cameraSource
            let cameraIdentity = frame.cameraIdentity
            Task { @MainActor [weak self] in
                self?.handleUnlockGateObservationResult(
                    facePresent: facePresent,
                    mediaTimestamp: mediaTimestamp,
                    cameraSource: cameraSource,
                    cameraIdentity: cameraIdentity,
                    cycleID: cycleID
                )
            }
            return
        }
        Task { @MainActor [weak self] in
            self?.handleCameraFrame(frame, cycleID: cycleID)
        }
    }

    private func handleUnlockGateObservationResult(
        facePresent: Bool,
        mediaTimestamp: CFTimeInterval,
        cameraSource: CameraSourceKind,
        cameraIdentity: CameraDeviceIdentity?,
        cycleID: UUID
    ) {
        guard isCycleActive(cycleID),
              isObservingUnlockGate,
              unlockGate.isObserving,
              !isHandlingAttemptOutcome else {
            return
        }

        guard ensureExternalCameraApprovedIfNeeded(
            source: cameraSource,
            identity: cameraIdentity,
            cycleID: cycleID,
            reason: "revoked_before_observation"
        ) else {
            return
        }

        // Strictly reject any frame captured prior to the current lock moment.
        guard let lockStart = lockSessionStartMediaTime,
              mediaTimestamp >= lockStart else {
            isFrameInFlight = false
            cameraFeed.setConsumerBusy(false)
            return
        }

        let transition = unlockGate.ingestObservationFrame(
            facePresent: facePresent,
            timestamp: mediaTimestamp
        )
        switch transition {
        case .absenceWindowSatisfied(let observedAbsenceSec):
            recordEvent(
                event: "unlock_gate_absence_satisfied",
                detail: String(
                    format: "observedAbsenceSec=%.2f threshold=%.2fs",
                    observedAbsenceSec,
                    unlockGate.absenceThresholdSeconds
                ),
                includeLockElapsed: true
            )
            // Nobody is present -> arm unattended idle watchdog so camera shuts off cleanly
            // if the user never returns and display sleep is disabled.
            scheduleUnattendedIdleWatchdog(cycleID: cycleID)
            isFrameInFlight = false
            cameraFeed.setConsumerBusy(false)

        case .opened(let trigger):
            // Discard the initial arrival-transition frame (typically motion-blurred as the user
            // leans/walks back into view) so neural PAD evaluates settled subsequent frames.
            openUnlockGateAndStartAuthentication(
                cycleID: cycleID,
                trigger: trigger,
                initialFrame: nil
            )

        case .unchanged, .ignoredPreLockFrame, .ignoredAlreadyAllowed:
            isFrameInFlight = false
            cameraFeed.setConsumerBusy(false)
        }
    }

    private func handleCameraFrame(_ frame: LockScreenCameraFrame, cycleID: UUID) {
        guard isCycleActive(cycleID),
              !isHandlingAttemptOutcome,
              !isFrameInFlight else {
            return
        }
        guard ensureExternalCameraApprovedIfNeeded(
            source: frame.cameraSource,
            identity: frame.cameraIdentity,
            cycleID: cycleID,
            reason: "revoked_before_frame"
        ) else {
            return
        }
        if let pendingStart = pendingAuthAttemptStartAudit {
            pendingAuthAttemptStartAudit = nil
            recordAuthAttemptStartedAudit(
                attemptNumber: pendingStart.attemptNumber,
                preserveCarouselVisual: pendingStart.preserveCarouselVisual,
                operationID: pendingStart.operationID,
                identity: frame.cameraIdentity ?? cameraFeed.activeCameraIdentity
            )
        }
        if let attemptNumber = pendingCameraSourceAuditAttempt {
            pendingCameraSourceAuditAttempt = nil
            let detail = (frame.cameraIdentity ?? cameraFeed.activeCameraIdentity)?.auditSummary
                ?? "source=\(frame.cameraSource.rawValue)"
            recordEvent(
                event: "auth_camera_source",
                detail: "attempt=\(attemptNumber) \(detail)",
                includeLockElapsed: true
            )
        }

        // Strictly reject any frame captured prior to the current lock moment.
        guard let lockStart = lockSessionStartMediaTime,
              frame.mediaTimestamp >= lockStart else {
            cameraFeed.setConsumerBusy(false)
            return
        }

        // Phase A fallback (when a CGImage frame arrives while observing): evaluate face presence off MainActor.
        if isObservingUnlockGate && unlockGate.isObserving {
            guard let image = frame.image else {
                cameraFeed.setConsumerBusy(false)
                return
            }
            isFrameInFlight = true
            cameraFeed.setConsumerBusy(true)
            let expectedObsGen = observationGeneration
            let detector = facePresenceDetector

            let frameCameraSource = frame.cameraSource
            let frameCameraIdentity = frame.cameraIdentity
            Task.detached(priority: .userInitiated) { [weak self] in
                let facePresent = detector.detectFacePresent(in: image)
                await MainActor.run { [weak self] in
                    guard let self, self.observationGeneration == expectedObsGen else { return }
                    self.handleUnlockGateObservationResult(
                        facePresent: facePresent,
                        mediaTimestamp: frame.mediaTimestamp,
                        cameraSource: frameCameraSource,
                        cameraIdentity: frameCameraIdentity,
                        cycleID: cycleID
                    )
                }
            }
            return
        }

        // Phase B: Gate open -> feed frames directly into the unmodified Dual-Verdict recognition session.
        guard isScanningActive,
              unlockGate.isAllowed,
              let session = authSession,
              let image = frame.image else {
            cameraFeed.setConsumerBusy(false)
            return
        }

        // Non-ALS fallback ONLY: when hardware ALS is unavailable, sample frame Y-plane mean luminance
        // for Edge Light low-light detection without modifying the CGImage or any recognition/PAD threshold.
        if currentSettings.edgeLightEnabled,
           edgeLightStateMachine.isAuthSessionActive,
           edgeLightStateMachine.lightingSource != .alsHID,
           let pixelBuffer = frame.pixelBuffer,
           pollHardwareALSLux() == nil,
           let meanLuma = LockScreenCameraFeed.sampleMeanLuminance(from: pixelBuffer) {
            let transition = edgeLightStateMachine.ingestFallbackMeanLuminance(meanLuma)
            applyEdgeLightTransition(transition)
        }

        let frameCameraSource = frame.cameraSource
        emittedAuthFramesInCurrentAttempt += 1
        isFrameInFlight = true
        cameraFeed.setConsumerBusy(true)
        Task.detached(priority: .userInitiated) { [weak self] in
            let verdict = await session.submitLiveFrame(
                image,
                timestamp: frame.mediaTimestamp,
                cameraSource: frameCameraSource
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.isCycleActive(cycleID),
                      self.isScanningActive,
                      !self.isHandlingAttemptOutcome,
                      self.authSession === session else {
                    return
                }
                if verdict == nil {
                    self.isFrameInFlight = false
                    self.cameraFeed.setConsumerBusy(false)
                }
            }
        }
    }

    private func handleCameraFeedError(_ error: LockScreenCameraFeedError, cycleID: UUID) {
        guard isCycleActive(cycleID) else { return }
        // During Fast User Switching / wake handover, `cameracaptured` can briefly report the camera
        // suspended or interrupted while transferring console UID ownership. Retry boundedly while on-console.
        let isTransientHandoverError = (error == .cameraUnavailable || error == .sessionInterrupted)
        if isTransientHandoverError,
           activeCycleAllowsTransientRecovery,
           transientCameraRetryCount < 4,
           (elapsedMillisecondsSinceLock() ?? .infinity) < 3_000.0,
           sessionMonitor.isCurrentlyOnConsole {
            transientCameraRetryCount += 1
            let attempt = transientCameraRetryCount
            recordEvent(
                event: "camera_transient_retry_scheduled",
                detail: "attempt=\(attempt)/4 error=\(String(describing: error))",
                includeLockElapsed: true
            )
            cameraRetryTask?.cancel()
            cameraRetryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self,
                      !Task.isCancelled,
                      self.isCycleActive(cycleID),
                      self.sessionMonitor.isCurrentlyOnConsole,
                      (self.isObservingUnlockGate || self.isScanningActive),
                      !self.isHandlingAttemptOutcome else {
                    return
                }
                self.cameraRetryTask = nil
                self.cameraFeed.setRasterizeCGImage(!self.isObservingUnlockGate)
                self.startCameraFeedForLockCycle(cycleID: cycleID)
            }
            return
        }
        failClosedYield(
            cycleID: cycleID,
            phase: .yieldedToPasscode,
            event: "camera_error_fail_closed",
            detail: "error=\(String(describing: error)) retries=\(transientCameraRetryCount)"
        )
    }

    // MARK: - Dual-Verdict Outcome Routing

    private func handleAuthenticationResult(
        _ result: IdentityMatchingResult,
        cycleID: UUID,
        attemptNumber: Int
    ) {
        guard isCycleActive(cycleID) else { return }

        switch result {
        case .progress(.firstFaceDetected):
            lastCloseFaceSeenMediaTime = CACurrentMediaTime()
            if !isUsingALSPresenceForCurrentCycle {
                scheduleUnattendedIdleWatchdog(cycleID: cycleID)
            }
            // Face is in view and authentication is actively processing:
            // Respect Reticles (`view 1`) `0.75 s` minimum. Only enter Spinner (`view 2`)
            // in parallel if matching is still waiting past `0.75 s` (fast matches skip Spinner).
            if islandController.state == .authenticating {
                islandController.scheduleSpinnerIfStillWaiting(after: LAUIGlyphStateMinimumDuration.state1Seconds)
            }
            recordEvent(
                event: "first_face_detected",
                detail: "attempt=\(attemptNumber)",
                includeLockElapsed: true
            )

        case .progress(.faceTooFar(let spanRatio, let minSpanRatio, let faceWidthPx, let faceHeightPx)):
            // Distant faces are silently ignored (never reset idle watchdog, never enter Spinner, never burn attempts).
            // Emit a throttled zero-image audit line (<= 1 per 5 s) so Diagnostic Export explains why a frame was skipped.
            let now = CACurrentMediaTime()
            if (now - lastTooFarAuditMediaTime) >= 5.0 {
                lastTooFarAuditMediaTime = now
                recordEvent(
                    event: "face_ignored_too_far",
                    detail: String(
                        format: "attempt=%d span=%.3f minSpan=%.2f facePx=%dx%d preset=%@",
                        attemptNumber,
                        spanRatio,
                        minSpanRatio,
                        faceWidthPx,
                        faceHeightPx,
                        currentSettings.unlockDistance.rawValue
                    ),
                    includeLockElapsed: true
                )
            }

        case .progress(.quorumReset):
            // A stale partial quorum was silently recycled after prolonged absence/out-of-range;
            // return any waiting Spinner calmly to `.authenticating` reticles without disturbing carousel.
            if islandController.state == .spinner || islandController.hasPendingSpinnerSchedule {
                islandController.transition(to: .authenticating)
            }

        case .precheckFailure(let readiness):
            guard !isHandlingAttemptOutcome else { return }
            isHandlingAttemptOutcome = true
            isScanningActive = false
            readinessState = readiness
            publishStatusSnapshot()
            failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "auth_precheck_failed",
                detail: "readiness=\(String(describing: readiness))"
            )

        case .success(let matchInfo):
            guard !isHandlingAttemptOutcome else { return }
            isHandlingAttemptOutcome = true
            isScanningActive = false
            handleEdgeLightUnlockSucceeded()
            attemptTimeoutTask?.cancel()
            attemptTimeoutTask = nil
            alsPresenceMonitorTask?.cancel()
            alsPresenceMonitorTask = nil
            noFaceCameraParkTask?.cancel()
            noFaceCameraParkTask = nil
            reauthTimeoutTask?.cancel()
            reauthTimeoutTask = nil
            cameraFeed.stop()
            authSession = nil

            recordEvent(
                event: "dual_verdict_unlocked",
                detail: "attempt=\(attemptNumber) tier=\(matchInfo.discreteConfidence.rawValue) antiSpoof=\(matchInfo.antiSpoofingVerified)",
                includeLockElapsed: true
            )

            activeAttemptTask = Task { @MainActor [weak self] in
                await self?.executeAuthorizedPasswordInjection(matchInfo: matchInfo, cycleID: cycleID)
            }

        case .failure(_, let reason):
            guard !isHandlingAttemptOutcome else { return }
            isHandlingAttemptOutcome = true
            isScanningActive = false
            attemptTimeoutTask?.cancel()
            attemptTimeoutTask = nil
            alsPresenceMonitorTask?.cancel()
            alsPresenceMonitorTask = nil
            noFaceCameraParkTask?.cancel()
            noFaceCameraParkTask = nil
            authSession = nil
            cameraFeed.setConsumerBusy(true)

            let isTerminalLockout: Bool
            let mayBeReauthExpiry: Bool
            switch reason {
            case .adjudicatorBlocked(.lockedOut):
                isTerminalLockout = true
                mayBeReauthExpiry = startupPolicyState.isReauthTimeoutEnabled
            case .adjudicatorBlocked(.noSecret):
                isTerminalLockout = true
                mayBeReauthExpiry = false
            case .adjudicatorSpoofSuspected(.engaged), .adjudicatorSpoofSuspected(.alreadyEngaged):
                isTerminalLockout = true
                mayBeReauthExpiry = false
            case .adjudicatorNoMatch(.engaged), .adjudicatorNoMatch(.alreadyEngaged):
                isTerminalLockout = true
                mayBeReauthExpiry = false
            case .verdictDisagreement:
                isTerminalLockout = false
                mayBeReauthExpiry = startupPolicyState.isReauthTimeoutEnabled
            default:
                isTerminalLockout = false
                mayBeReauthExpiry = false
            }

            if mayBeReauthExpiry || isTerminalLockout {
                let reasonSummary = Self.safeRejectionSummary(reason)
                activeAttemptTask?.cancel()
                activeAttemptTask = Task { @MainActor [weak self] in
                    guard let self, self.isCycleActive(cycleID) else { return }
                    let latestReadiness = await self.pipelineRuntime.adjudicator.syncState()
                    guard self.isCycleActive(cycleID) else { return }
                    if case .lockedOut = latestReadiness {
                        self.readinessState = latestReadiness
                        self.publishStatusSnapshot()
                    }
                    if case .lockedOut(.reauthTimeout) = latestReadiness {
                        self.failClosedYield(
                            cycleID: cycleID,
                            phase: .yieldedToPasscode,
                            event: "reauth_timeout_reached_yield",
                            detail: "timeoutSeconds=\(Int(self.configuration.reauthTimeoutSeconds))s"
                        )
                        return
                    }
                    self.handleFailedAttempt(
                        cycleID: cycleID,
                        attemptNumber: attemptNumber,
                        reasonSummary: reasonSummary,
                        forceYieldAfterCarousel: isTerminalLockout
                    )
                }
                return
            }

            handleFailedAttempt(
                cycleID: cycleID,
                attemptNumber: attemptNumber,
                reasonSummary: Self.safeRejectionSummary(reason),
                forceYieldAfterCarousel: isTerminalLockout
            )
        }
    }

    private func handleUnattendedIdleCeiling(cycleID: UUID, idleSeconds: TimeInterval) {
        guard isCycleActive(cycleID), (isScanningActive || isObservingUnlockGate), !isHandlingAttemptOutcome else { return }
        // Quietly yield if the lock screen stays awake completely unattended for the full idle ceiling
        // (no shake, no sound, turns off camera cleanly).
        failClosedYield(
            cycleID: cycleID,
            phase: .yieldedToPasscode,
            event: "unattended_idle_yield",
            detail: "idleSeconds=\(String(format: "%.0f", idleSeconds))s"
        )
    }

    // MARK: - Authorized Keychain Escrow Redemption & CGEvent Injection

    private func executeAuthorizedPasswordInjection(
        matchInfo: IdentityMatchInfo,
        cycleID: UUID
    ) async {
        guard isCycleActive(cycleID) else { return }

        // 1. Pre-check Accessibility & password-box focus off `@MainActor` BEFORE playing success animation or touching Keychain.
        //    When an idle ScreenSaver is active (`screenLockUIIsShowing == 0`), allow pending Lock UI so `redeemAndInject`
        //    can wake the ScreenSaver first and then strictly verify `AXSecureTextField` focus before reading Keychain.
        let intentKeyDownAt = unlockGate.intentTriggerKeyDownMediaTime
        let isWakePassthrough = (unlockGate.activeTrigger == .wakeFromSleep)
        let maxExistingChars = (intentKeyDownAt != nil || isWakePassthrough) ? 1 : 0
        let injector = passwordInjector
        let focusCheck = await Task.detached(priority: .userInitiated) {
            injector.preflightFocusCheck(
                allowPendingLockUI: true,
                maxAllowedExistingCharacters: maxExistingChars
            )
        }.value
        guard isCycleActive(cycleID) else { return }
        guard focusCheck.isReadyForInjection else {
            let reasonStr: String
            if case .notFocused(let reason, let detail) = focusCheck {
                reasonStr = detail.isEmpty ? reason.rawValue : "\(reason.rawValue)(\(detail))"
                if reason == .accessibilityNotTrusted {
                    permissions.refreshControlAccess()
                    publishStatusSnapshot()
                }
            } else {
                reasonStr = "unknown"
            }
            failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "injection_aborted_preflight",
                detail: "reason=\(reasonStr) (zero retries, zero chars typed)"
            )
            return
        }

        #if DEBUG
        // Optional artificial delay hook (default 0 ms) for testing delayed recognition Spinner entry
        // and exact-frame exit when the result arrives.
        if let rawDelay = ProcessInfo.processInfo.environment["RECOGNIZEME_ARTIFICIAL_AUTH_DELAY_MS"],
           let delayMs = Int(rawDelay), delayMs > 0 {
            if islandController.state != .spinner && !islandController.hasPendingSpinnerSchedule {
                islandController.scheduleSpinnerIfStillWaiting(after: LAUIGlyphStateMinimumDuration.state1Seconds)
            }
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard isCycleActive(cycleID) else { return }
        }
        #endif

        // 2. Focus confirmed -> redeem from Keychain EscrowSecretVault and inject character-by-character.
        //    Only enter Spinner in parallel if Keychain/injection waits > 250 ms; on normal fast unlocks,
        //    transition directly from `1 Reticles` -> `3 Matched` (success color + checkmark + `unlock.caf`) -> `6 Finishing` -> retract.
        phase = .injectingPassword
        let deferredSpinnerTask: Task<Void, Never>? = (islandController.state == .authenticating)
            ? Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, self.isCycleActive(cycleID), self.phase == .injectingPassword else { return }
                if self.islandController.state == .authenticating {
                    self.islandController.transition(to: .spinner)
                }
            }
            : nil

        let outcome = await passwordInjector.redeemAndInject(
            receipt: matchInfo.receipt,
            adjudicator: pipelineRuntime.adjudicator,
            lockUIShownAt: lockUIShownMediaTime,
            intentTriggerKeyDownAt: intentKeyDownAt,
            isWakePassthrough: isWakePassthrough
        )
        deferredSpinnerTask?.cancel()
        guard isCycleActive(cycleID) else { return }

        switch outcome {
        case .injected(let diag):
            didInjectInCurrentLock = true
            if escrowReadError != nil {
                escrowReadError = nil
                publishStatusSnapshot()
            }
            pendingEvolutionMatchInfo = matchInfo
            phase = .unlockedRetracting
            // Keep the lock closed on the Notch until macOS actually unlocks and enters the desktop
            // (`handleScreenUnlocked()`). Only spin if `loginwindow` takes >200 ms to verify credentials.
            if islandController.state == .authenticating {
                islandController.scheduleSpinnerIfStillWaiting(after: 0.20)
            }
            recordEvent(
                event: "password_injected_ok",
                detail: "unicode_per_char_plus_return \(diag.summary)",
                includeLockElapsed: true
            )

            // Fail-closed watchdog: if loginwindow stays locked (e.g., outdated escrowed password),
            // NEVER retry — switch right wing to fingerprint-only while keeping the Notch lock visible!
            postInjectionWatchdogTask?.cancel()
            let watchdogSec = configuration.postInjectionUnlockWatchdogSeconds
            postInjectionWatchdogTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(watchdogSec))
                guard let self, self.isCycleActive(cycleID), !Task.isCancelled else { return }
                if LockScreenSessionMonitor.queryCGSessionIsLocked() {
                    self.failClosedYield(
                        cycleID: cycleID,
                        phase: .yieldedToPasscode,
                        event: "post_injection_still_locked_fail_closed",
                        detail: "screen_still_locked_after_\(String(format: "%.1f", watchdogSec))s -> yield_no_retry"
                    )
                }
            }

        case .aborted(let abortReason):
            if abortReason == .accessibilityNotTrusted {
                permissions.refreshControlAccess()
                publishStatusSnapshot()
            } else if abortReason == .escrowSecretUnavailable {
                escrowReadError = abortReason.rawValue
                publishStatusSnapshot(force: true)
            }
            failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "injection_aborted",
                detail: "reason=\(abortReason.rawValue) (zero retries)"
            )
        }
    }

    // MARK: - Failure Flow (Silent Shake -> Carousel + Continuous Scan Until Limit/Timeout -> Fingerprint Only)

    private func handleFailedAttempt(
        cycleID: UUID,
        attemptNumber: Int,
        reasonSummary: String,
        forceYieldAfterCarousel: Bool
    ) {
        failedAttemptsInCurrentLock += 1
        let reachedLimit = forceYieldAfterCarousel || (failedAttemptsInCurrentLock >= configuration.maxFailedAttempts)

        phase = .failureShakingAndCarousel

        if reachedLimit {
            // Terminal failure limit / lockout reached -> stop camera & Edge Light immediately.
            stopEdgeLightForSessionEnd(immediate: false)
            cameraFeed.stop()
        } else {
            // Keep camera continuously warm & running (no LED flicker / cold-start stall);
            // only pause frame intake briefly during the ~1.11 s shake before seamlessly resuming scan.
            cameraFeed.setConsumerBusy(true)
        }

        // Trigger silent horizontal shake:
        // - Below limit: enters Face<->Fingerprint alternating carousel while continuous face scan resumes.
        // - At limit   : transitions directly from shake to fingerprint-only (lock remains visible on Notch).
        islandController.triggerFailure(autoEnterCarousel: !reachedLimit, terminalFingerprintOnly: reachedLimit)

        recordEvent(
            event: "auth_attempt_failed",
            detail: "attempt=\(attemptNumber)/\(configuration.maxFailedAttempts) reason=\(reasonSummary) willYield=\(reachedLimit)",
            includeLockElapsed: true
        )

        let shakeWait = configuration.failureShakeDurationSeconds

        activeAttemptTask?.cancel()
        activeAttemptTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Wait for silent horizontal shake (~1.11 s) to settle.
            try? await Task.sleep(for: .seconds(shakeWait))
            guard self.isCycleActive(cycleID), !Task.isCancelled else { return }

            if reachedLimit {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .yieldedToPasscode,
                    event: "failure_limit_reached_yield",
                    detail: "failedAttempts=\(self.failedAttemptsInCurrentLock)/\(self.configuration.maxFailedAttempts)"
                )
            } else {
                self.recordEvent(
                    event: "carousel_entered",
                    detail: "continuousBackgroundScan=true",
                    includeLockElapsed: true
                )
                // Resume continuous face scanning immediately while the Face<->Fingerprint carousel runs.
                // Any subsequent face match unlocks right away without waiting for a 5.5 s timer.
                await self.startAuthenticationAttempt(
                    cycleID: cycleID,
                    attemptNumber: self.failedAttemptsInCurrentLock + 1,
                    preserveCarouselVisual: true
                )
            }
        }
    }

    // MARK: - Unlock Completion & Fail-Closed Yield

    private func handleScreenUnlocked() {
        let elapsedMs = elapsedMillisecondsSinceLock()
        let wasFaceUnlock = didInjectInCurrentLock
        let matchInfoForEvolution = pendingEvolutionMatchInfo
        pendingEvolutionMatchInfo = nil
        isDisplayAsleep = false
        displayPausedForSleep = false
        lastSleepWakeMediaTime = nil

        handleEdgeLightUnlockSucceeded()
        cancelActiveLockCycle(dismissIsland: false)
        modelPrewarmTask?.cancel()
        modelPrewarmTask = nil
        scheduleIdleModelEviction()
        islandController.completeUnlockIntoDesktop(showFaceSuccess: wasFaceUnlock)
        phase = .standbyUnlocked

        if wasFaceUnlock, let elapsedMs {
            lastUnlockTotalDurationMs = elapsedMs
            recordEvent(
                event: "unlock_loop_succeeded",
                detail: String(format: "totalDurationMs=%.1f", elapsedMs),
                elapsedOverrideMs: elapsedMs
            )

            // Asynchronous post-unlock template evolution inside the 15 s update window:
            // runs off `@MainActor` after unlock confirmation so it never blocks unlock or
            // interferes with the 0.55 s horizontal island retract.
            if let matchInfo = matchInfoForEvolution {
                scheduleAsyncTemplateEvolution(matchInfo: matchInfo)
            }
            Task { @MainActor [weak self] in
                await self?.refreshReadinessState(retryUnavailable: true)
            }
        } else {
            recordEvent(
                event: "unlocked_manually",
                detail: "passcode_or_touchid_takeover",
                elapsedOverrideMs: elapsedMs
            )
            // Authenticated manual unlock (password / Touch ID):
            //   1. Commit <= 3 down-selected near-miss frames from the 30 s confirmation RAM buffer
            //      into `confirmedDynamic` (if evolution enabled and buffer is non-empty & unexpired).
            //   2. Reset Adjudicator lockout counters & refresh manual-auth watermark.
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.pipelineRuntime.adjudicator.confirmPendingUpdateWindow()
                await self.pipelineRuntime.adjudicator.resetLockoutAfterPasscodeAuth()
                await self.refreshReadinessState(forcePublish: true, retryUnavailable: true)
            }
        }
    }

    /// Commits post-unlock `.certain` success donation (`inferredDynamic`, `<= 1` per unlock session)
    /// asynchronously so it never blocks desktop unlock or Notch island retraction.
    private func scheduleAsyncTemplateEvolution(matchInfo: IdentityMatchInfo) {
        guard currentSettings.templateEvolutionEnabled,
              matchInfo.cameraSource.allowsInferredDynamicEvolution else {
            return
        }
        let adjudicator = pipelineRuntime.adjudicator
        let syncDelaySec = 5.0

        Task.detached(priority: .utility) { [weak self] in
            _ = await adjudicator.commitTemplateEvolutionUpdate(
                operationID: matchInfo.operationID,
                receipt: matchInfo.receipt,
                dualVerdictAgreed: true,
                discreteConfidence: matchInfo.discreteConfidence,
                antiSpoofingVerified: matchInfo.antiSpoofingVerified
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                Task { await self.refreshReadinessState(forcePublish: true) }
            }
        }

        // Background status sync after template evolution.
        perceptionSyncTask?.cancel()
        perceptionSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(syncDelaySec))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            await self.refreshReadinessState()
        }
    }

    private func scheduleIdleModelEviction(delaySeconds: TimeInterval = 45.0) {
        modelEvictionTask?.cancel()
        modelEvictionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self, self.isRunning, !self.isScreenLocked else { return }
            self.pipelineRuntime.evictModels()
        }
    }

    private func teardownLockCycleTasksAndCapture(immediateEdgeLightStop: Bool) {
        lockCycleID = UUID()
        isObservingUnlockGate = false
        isSensingALSPresence = false
        isUsingALSPresenceForCurrentCycle = false
        observationGeneration &+= 1
        intentInputMonitorTask?.cancel()
        intentInputMonitorTask = nil
        intentInputDetector.reset()
        alsPresenceMonitorTask?.cancel()
        alsPresenceMonitorTask = nil
        noFaceCameraParkTask?.cancel()
        noFaceCameraParkTask = nil
        alsPresenceStateMachine.reset()
        currentAttemptStartMediaTime = -.infinity
        emittedAuthFramesInCurrentAttempt = 0
        lastCloseFaceSeenMediaTime = -.infinity
        unlockGate.reset()
        isScanningActive = false
        isFrameInFlight = false
        pendingCameraSourceAuditAttempt = nil
        pendingAuthAttemptStartAudit = nil
        activeAttemptTask?.cancel()
        activeAttemptTask = nil
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil
        reauthTimeoutTask?.cancel()
        reauthTimeoutTask = nil
        postInjectionWatchdogTask?.cancel()
        postInjectionWatchdogTask = nil
        cameraRetryTask?.cancel()
        cameraRetryTask = nil
        stopEdgeLightForSessionEnd(immediate: immediateEdgeLightStop)
        cameraFeed.stop()

        let activeSession = authSession
        authSession = nil
        if let activeSession {
            Task { await activeSession.cancel() }
        }
    }

    private func failClosedYield(
        cycleID: UUID,
        phase targetPhase: AgentUnlockPhase,
        event: String,
        detail: String
    ) {
        guard isCycleActive(cycleID) else { return }
        didInjectInCurrentLock = false
        teardownLockCycleTasksAndCapture(immediateEdgeLightStop: false)

        phase = targetPhase
        if islandController.isVisibleOnLockScreen {
            islandController.yieldToPasscode()
        }
        recordEvent(event: event, detail: detail, includeLockElapsed: true)
    }

    private func cancelActiveLockCycle(dismissIsland: Bool) {
        teardownLockCycleTasksAndCapture(immediateEdgeLightStop: true)

        if dismissIsland {
            islandController.dismissForUnlock()
        }
        lockSessionStartMediaTime = nil
        lockUIShownMediaTime = nil
        lastTooFarAuditMediaTime = -.infinity
        facePresenceDetector.resetPresenceTracking()
    }

    // MARK: - Display & System Sleep / Wake Handling

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let displaySleepObs = nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSleepNotification(isDisplaySleep: true)
            }
        }

        let systemSleepObs = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSleepNotification(isDisplaySleep: false)
            }
        }

        let displayWakeObs = nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWakeNotification(isDisplayWake: true)
            }
        }

        let systemWakeObs = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWakeNotification(isDisplayWake: false)
            }
        }

        let sessionResignObs = nc.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWorkspaceSessionResignedActive()
            }
        }

        let sessionBecomeActiveObs = nc.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWorkspaceSessionBecameActive()
            }
        }

        workspaceObservers = [
            displaySleepObs,
            systemSleepObs,
            displayWakeObs,
            systemWakeObs,
            sessionResignObs,
            sessionBecomeActiveObs,
        ]
        hasInstalledWorkspaceObservers = true
    }

    private func scheduleConsoleSpaceSettleRefresh() {
        consoleSpaceSettleTask?.cancel()
        consoleSpaceSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled,
                  let self,
                  self.isRunning,
                  self.sessionMonitor.isCurrentlyOnConsole,
                  self.configuration.startIslandController else {
                return
            }
            self.consoleSpaceSettleTask = nil
            self.islandController.refreshForConsoleActivation()
            self.activeSpaceID = self.islandController.spaceManager.activeSpaceID
        }
    }

    func handleWorkspaceSessionResignedActive() {
        guard isRunning, startupPolicyState.isReady else { return }
        sessionMonitor.recalibrateNow()
        if !sessionMonitor.isCurrentlyOnConsole {
            if sessionMonitor.rawSessionLockState.rawScreenIsLocked || isScreenLocked || previousLockPresented {
                sawLockBeforeOrDuringOffConsole = true
            }
            if previousOnConsole || isScreenLocked || previousLockPresented || cameraFeed.isRunning || isScanningActive || isObservingUnlockGate || isSensingALSPresence {
                previousOnConsole = false
                isConsoleSessionActive = false
                handleSessionResignedConsole()
            }
        }
    }

    func handleWorkspaceSessionBecameActive() {
        guard isRunning, startupPolicyState.isReady else { return }
        sessionMonitor.recalibrateForWake()
        guard sessionMonitor.snapshot.isOnConsole, sessionMonitor.isCurrentlyOnConsole else { return }

        if !sessionMonitor.snapshot.shouldPresentLockIsland {
            // Returning directly to an unlocked desktop (e.g., Menu Bar Fast User Switching authenticated
            // before console handover, including coalesced resign+becomeActive transitions): re-validate
            // the CGS lock-screen space for the next lock, clear stale display-sleep state, reset any
            // lockout accumulated prior to off-console manual unlock, and retry transient storage misses.
            isDisplayAsleep = false
            displayPausedForSleep = false
            pausedForScreenSaver = false
            lastSleepWakeMediaTime = nil
            if configuration.startIslandController {
                islandController.refreshForConsoleActivation()
                activeSpaceID = islandController.spaceManager.activeSpaceID
                scheduleConsoleSpaceSettleRefresh()
            }
            previousOnConsole = true
            isConsoleSessionActive = true
            previousLockPresented = false
            isScreenLocked = false
            let shouldResetManualAuth = sawLockBeforeOrDuringOffConsole
            sawLockBeforeOrDuringOffConsole = false
            let needsReadinessRefresh = shouldResetManualAuth
                || vaultLoadFailure != nil
                || readinessState == .noEscrowedSecret
                || readinessState == .lockedOut(reason: .system)
            if needsReadinessRefresh {
                recordEvent(
                    event: "workspace_session_became_active_unlocked_recovery",
                    detail: "manualAuthReset=\(shouldResetManualAuth) readiness=\(readinessState)"
                )
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    if shouldResetManualAuth {
                        _ = await self.pipelineRuntime.adjudicator.resetLockoutAfterPasscodeAuth()
                    }
                    await self.refreshReadinessState(forcePublish: true, retryUnavailable: true)
                }
            }
            return
        }

        // Belt-and-suspenders recovery: if a rapid profile switch coalesced resign+becomeActive so
        // `sessionMonitor.snapshot` remained locked without emitting a change, restart Face Unlock.
        let hasActiveCycle = isObservingUnlockGate
            || isSensingALSPresence
            || isScanningActive
            || activeAttemptTask != nil
            || phase == .injectingPassword
            || phase == .unlockedRetracting
        guard !hasActiveCycle else { return }

        if configuration.startIslandController {
            islandController.refreshForConsoleActivation()
            activeSpaceID = islandController.spaceManager.activeSpaceID
            scheduleConsoleSpaceSettleRefresh()
        }
        sawLockBeforeOrDuringOffConsole = false
        previousLockPresented = true
        isScreenLocked = true
        previousOnConsole = true
        isConsoleSessionActive = true
        beginLockScreenUnlockCycle(
            trigger: "workspace_session_became_active_recovery(locked=\(sessionMonitor.snapshot.isSessionLocked),ui=\(sessionMonitor.snapshot.isLockUIShown),saver=\(sessionMonitor.snapshot.isScreenSaverActive))",
            lockUIShownInitially: sessionMonitor.snapshot.isLockUIShown,
            alreadyLockedOnWake: true,
            gateEntryMode: .wakePassthrough,
            isConsoleReactivation: true
        )
    }

    private func handleSleepNotification(isDisplaySleep: Bool) {
        guard isRunning else { return }
        // Always finish any in-flight smooth brightness restore before sleep (even right after unlock).
        islandController.edgeLightController.finishPendingBrightnessRestoreSynchronously()
        if !sessionMonitor.isCurrentlyOnConsole {
            if sessionMonitor.snapshot.isOnConsole {
                sessionMonitor.recalibrateNow()
            }
            return
        }
        if isDisplaySleep {
            isDisplayAsleep = true
        }
        lastSleepWakeMediaTime = nil

        guard isScreenLocked else { return }
        let alreadyPaused = displayPausedForSleep
        displayPausedForSleep = true
        cancelActiveLockCycle(dismissIsland: false)
        if islandController.isVisibleOnLockScreen && islandController.state != .yielded {
            islandController.transition(to: .idle)
        }
        if !alreadyPaused {
            recordEvent(
                event: isDisplaySleep ? "display_slept_camera_stopped" : "system_slept_camera_stopped",
                detail: "paused_while_locked"
            )
        }
    }

    private func handleWakeNotification(isDisplayWake: Bool) {
        guard isRunning, startupPolicyState.isReady else { return }

        if !sessionMonitor.isCurrentlyOnConsole {
            if sessionMonitor.snapshot.isOnConsole {
                sessionMonitor.recalibrateNow()
            }
            return
        }

        if isDisplayWake {
            isDisplayAsleep = false
        } else if isDisplayAsleep && CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            // System woke while display is still powered off; wait for `screensDidWakeNotification`.
            return
        } else {
            isDisplayAsleep = false
        }

        lastSleepWakeMediaTime = CACurrentMediaTime()
        if vaultLoadFailure != nil || readinessState == .noEscrowedSecret || readinessState == .lockedOut(reason: .system) {
            Task { await refreshReadinessState(retryUnavailable: true) }
        }
        sessionMonitor.recalibrateForWake()
        guard sessionMonitor.snapshot.isOnConsole, sessionMonitor.isCurrentlyOnConsole else {
            lastSleepWakeMediaTime = nil
            return
        }
        guard sessionMonitor.snapshot.isSessionLocked else { return }

        if displayPausedForSleep {
            displayPausedForSleep = false
            previousLockPresented = true
            isScreenLocked = true
            lastSleepWakeMediaTime = nil
            beginLockScreenUnlockCycle(
                trigger: isDisplayWake ? "display_wake_while_locked" : "system_wake_while_locked",
                lockUIShownInitially: sessionMonitor.snapshot.isLockUIShown,
                alreadyLockedOnWake: true,
                gateEntryMode: .wakePassthrough
            )
        } else if !previousLockPresented {
            previousLockPresented = true
            isScreenLocked = true
            pausedForScreenSaver = false
            lastSleepWakeMediaTime = nil
            beginLockScreenUnlockCycle(
                trigger: isDisplayWake ? "display_wake_into_lock" : "system_wake_into_lock",
                lockUIShownInitially: sessionMonitor.snapshot.isLockUIShown,
                alreadyLockedOnWake: true,
                gateEntryMode: .wakePassthrough
            )
        } else if unlockGate.isObserving || isSensingALSPresence {
            // Wake notification arrived slightly after lock or while parked in ALS standby: promote immediately.
            lastSleepWakeMediaTime = nil
            if isSensingALSPresence {
                _ = unlockGate.refreshForWakeFromSleep()
                alsPresenceStateMachine.markPresentFromHIDWake(
                    reading: pollHardwareALSReading(),
                    timestamp: CACurrentMediaTime()
                )
                wakeCameraFromALSStandby(
                    cycleID: lockCycleID,
                    triggerSummary: LockScreenUnlockGateTrigger.wakeFromSleep.telemetrySummary
                )
            } else if case .opened(let trigger) = unlockGate.promoteForWakeFromSleep() {
                if isObservingUnlockGate {
                    openUnlockGateAndStartAuthentication(
                        cycleID: lockCycleID,
                        trigger: trigger,
                        initialFrame: nil
                    )
                }
            }
        }
    }

    private func removeWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        hasInstalledWorkspaceObservers = false
    }

    // MARK: - Self-Drawn Lock-Screen Edge Light Orchestration (Shared CGS Space 401)

    private func resolvedAmbientLightSensor() -> any AmbientLightSensorProviding {
        if let existing = ambientLightSensor {
            return existing
        }
        let created = IOHIDAmbientLightSensorReader.makeDefault(enabled: true)
        ambientLightSensor = created
        return created
    }

    private func pollHardwareALSReading() -> ALSReading? {
        #if DEBUG
        if let rawForced = ProcessInfo.processInfo.environment["RECOGNIZEME_FORCE_LOW_LIGHT_LUX"],
           let forced = Double(rawForced),
           forced.isFinite,
           forced >= 0.0 {
            return ALSReading(
                lux: forced,
                levelLux: Int64(forced.rounded()),
                cieYLux: forced,
                timestampTicks: 0,
                serviceClass: "ForcedDebugALS",
                clientTypeName: "DebugEnv",
                isBuiltIn: true,
                cieX: forced * 0.95047,
                cieZ: forced * 1.08883
            )
        }
        #endif
        return resolvedAmbientLightSensor().readCurrentLux()
    }

    private func pollHardwareALSLux() -> Double? {
        pollHardwareALSReading()?.lux
    }

    private func prepareEdgeLightForNewLockCycle() {
        edgeLightMonitorTask?.cancel()
        edgeLightMonitorTask = nil
        passwordTypingDetector.reset()
        let resetTransition = edgeLightStateMachine.resetForNewLockCycle()
        applyEdgeLightTransition(resetTransition)
        let sysTransition = edgeLightStateMachine.setSystemEdgeLightActive(systemEdgeLightProvider.isSystemEdgeLightActive)
        applyEdgeLightTransition(sysTransition)
    }

    private func beginEdgeLightMonitoringForActiveAuth(cycleID: UUID) {
        guard isCycleActive(cycleID) else { return }

        // Arm privacy-safe HID password-typing edge detector once per lock cycle (absorbing Trigger-B's single keyDown).
        if !passwordTypingDetector.armed {
            let baseline = hidInputReader.readSnapshot()
            passwordTypingDetector.arm(
                baseline: LockScreenKeyDownTimingSample(
                    mediaTime: baseline.mediaTime,
                    secondsSinceKeyDown: baseline.secondsSinceKeyDown
                ),
                intentTriggerKeyDownAt: unlockGate.intentTriggerKeyDownMediaTime
            )
        }

        let sysTransition = edgeLightStateMachine.setSystemEdgeLightActive(systemEdgeLightProvider.isSystemEdgeLightActive)
        applyEdgeLightTransition(sysTransition)

        let sessionTransition = edgeLightStateMachine.setAuthSessionActive(true)
        applyEdgeLightTransition(sessionTransition)

        if let lux = pollHardwareALSLux() {
            let luxTransition = edgeLightStateMachine.ingestALSLux(lux)
            applyEdgeLightTransition(luxTransition)
        }

        edgeLightMonitorTask?.cancel()
        edgeLightMonitorTask = Task { @MainActor [weak self] in
            var tickCount: UInt64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self,
                      !Task.isCancelled,
                      self.isCycleActive(cycleID),
                      self.edgeLightStateMachine.isAuthSessionActive else {
                    return
                }
                tickCount &+= 1

                // 1. Sub-50 ms privacy-safe check for user starting to type password (Turn-Off Condition 4).
                if !self.edgeLightStateMachine.isUserTypingPassword {
                    let hidSnap = self.hidInputReader.readSnapshot()
                    let keySample = LockScreenKeyDownTimingSample(
                        mediaTime: hidSnap.mediaTime,
                        secondsSinceKeyDown: hidSnap.secondsSinceKeyDown
                    )
                    if self.passwordTypingDetector.hasUserStartedTyping(sample: keySample) {
                        let typingTransition = self.edgeLightStateMachine.markUserStartedTypingPassword()
                        self.applyEdgeLightTransition(typingTransition)
                        continue
                    }
                }

                // 2. 100 ms poll of system Edge Light active state (Condition 1) & hardware ALS lux (Condition 5).
                if tickCount % 2 == 0 {
                    let sysActive = self.systemEdgeLightProvider.isSystemEdgeLightActive
                    if sysActive != self.edgeLightStateMachine.isSystemEdgeLightActive {
                        let sysT = self.edgeLightStateMachine.setSystemEdgeLightActive(sysActive)
                        self.applyEdgeLightTransition(sysT)
                    }
                    if let lux = self.pollHardwareALSLux() {
                        let luxT = self.edgeLightStateMachine.ingestALSLux(lux)
                        self.applyEdgeLightTransition(luxT)
                    }
                }
            }
        }
    }

    private func handleSystemEdgeLightActiveChanged(_ active: Bool) {
        let transition = edgeLightStateMachine.setSystemEdgeLightActive(active)
        applyEdgeLightTransition(transition)
    }

    private func handleEdgeLightUnlockSucceeded() {
        edgeLightMonitorTask?.cancel()
        edgeLightMonitorTask = nil
        passwordTypingDetector.reset()
        let transition = edgeLightStateMachine.markUnlockSucceeded()
        applyEdgeLightTransition(transition)
        if isEdgeLightActive || islandController.edgeLightController.isVisible {
            islandController.dismissEdgeLight(animated: false)
            isEdgeLightActive = false
            alsPresenceStateMachine.setSelfIlluminationActive(false, timestamp: CACurrentMediaTime())
        }
    }

    private func stopEdgeLightForSessionEnd(immediate: Bool) {
        edgeLightMonitorTask?.cancel()
        edgeLightMonitorTask = nil
        passwordTypingDetector.reset()
        let transition = edgeLightStateMachine.setAuthSessionActive(false)
        if immediate {
            if case .turnOff(let reason, _) = transition {
                islandController.dismissEdgeLight(animated: false)
                isEdgeLightActive = false
                alsPresenceStateMachine.setSelfIlluminationActive(false, timestamp: CACurrentMediaTime())
                recordEvent(
                    event: "edge_light_extinguished",
                    detail: "reason=\(reason.rawValue) immediate=true",
                    includeLockElapsed: true
                )
            } else if isEdgeLightActive || islandController.edgeLightController.isVisible {
                islandController.dismissEdgeLight(animated: false)
                isEdgeLightActive = false
                alsPresenceStateMachine.setSelfIlluminationActive(false, timestamp: CACurrentMediaTime())
            }
        } else {
            applyEdgeLightTransition(transition)
        }
    }

    private func applyEdgeLightTransition(_ transition: EdgeLightTransition) {
        switch transition {
        case .unchanged:
            return

        case .turnOn(let strength, let width, let tint, let source, let filteredLux):
            let diag = islandController.presentEdgeLight(
                strength: strength,
                tint: tint,
                animated: true
            )
            isEdgeLightActive = (diag != nil)
            alsPresenceStateMachine.setSelfIlluminationActive(isEdgeLightActive, timestamp: CACurrentMediaTime())
            let luxText = filteredLux.map { String(format: "%.2f", $0) } ?? "nil"
            let savedBrightText = diag?.savedPreBoostBrightness.map { String(format: "%.2f", $0) } ?? "nil"
            recordEvent(
                event: "edge_light_lit",
                detail: String(
                    format: "source=%@ lux=%@ strength=%.3f width=%.3f tint=%.2f level=%d space=%@ win=%d brightnessBoost=%@ savedBrightness=%@",
                    source.rawValue,
                    luxText,
                    strength,
                    width,
                    tint,
                    diag?.windowLevel ?? LockScreenEdgeLightSpec.edgeLightShieldingLevel,
                    diag?.spaceID.map(String.init) ?? "nil",
                    diag?.windowNumber ?? -1,
                    (diag?.isBrightnessBoosted ?? false) ? "true" : "false",
                    savedBrightText
                ),
                includeLockElapsed: true
            )

        case .updateIntensity(let strength, _, let tint, _, _):
            guard isEdgeLightActive else { return }
            islandController.updateEdgeLight(strength: strength, tint: tint)

        case .turnOff(let reason, let immediate):
            islandController.dismissEdgeLight(animated: !immediate)
            isEdgeLightActive = false
            alsPresenceStateMachine.setSelfIlluminationActive(false, timestamp: CACurrentMediaTime())
            recordEvent(
                event: "edge_light_extinguished",
                detail: "reason=\(reason.rawValue) immediate=\(immediate)",
                includeLockElapsed: true
            )
        }
    }

    // MARK: - Safe Helpers & Telemetry Archiving (Zero Secrets)

    private func isCycleActive(_ cycleID: UUID) -> Bool {
        isRunning && lockCycleID == cycleID
    }

    private func elapsedMillisecondsSinceLock() -> Double? {
        guard let start = lockSessionStartMediaTime else { return nil }
        return max(0.0, (CACurrentMediaTime() - start) * 1000.0)
    }

    private static func safeRejectionSummary(_ reason: DualVerdictRejectionReason) -> String {
        switch reason {
        case .matcherRejected(let detail):
            return "matcher_rejected(\(detail))"
        case .adjudicatorNoMatch(let change):
            return "adjudicator_no_match(\(change.rawValue))"
        case .adjudicatorBlocked(let block):
            return "adjudicator_blocked(\(block.rawValue))"
        case .adjudicatorSpoofSuspected(let change):
            return "adjudicator_spoof_suspected(\(change.rawValue))"
        case .adjudicatorUnavailable:
            return "adjudicator_unavailable"
        case .verdictDisagreement(let m, let a, _):
            return "verdict_disagreement(matcher=\(m),adjudicator=\(a))"
        }
    }

    /// Appends a non-secret external subsystem audit event (e.g. Sparkle update verification failure)
    /// into `agent-events.jsonl` without altering lock-screen or recognition state.
    func recordExternalAuditEvent(event: String, detail: String) {
        recordEvent(event: event, detail: detail)
    }

    private func recordEvent(
        event: String,
        detail: String,
        includeLockElapsed: Bool = false,
        elapsedOverrideMs: Double? = nil,
        startupToListenersMs: Double? = nil
    ) {
        let elapsed = elapsedOverrideMs ?? (includeLockElapsed ? elapsedMillisecondsSinceLock() : nil)
        let entry = AgentTelemetryEvent(
            phase: phase,
            event: event,
            detail: detail,
            elapsedSinceLockMs: elapsed,
            startupToListenersMs: startupToListenersMs
        )

        let elapsedText = elapsed.map { String(format: " elapsedMs=%.1f", $0) } ?? ""
        Self.logger.info("[\(entry.phase.rawValue, privacy: .public)] \(event, privacy: .public): \(detail, privacy: .public)\(elapsedText, privacy: .public)")
        appendEventToJSONLLog(entry)
    }

    private func appendEventToJSONLLog(_ entry: AgentTelemetryEvent) {
        RecognizeMeJSONLLogger.appendAsync(entry, to: configuration.eventLogURL)
    }
}
