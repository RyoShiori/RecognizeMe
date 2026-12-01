//
//  LockScreenUnlockAgent.swift
//  RecognizeMe
//
//  Resident macOS LSUIElement lock-screen unlock agent coordinating:
//    1. Lock-screen / screensaver state sensor (`LockScreenSessionMonitor` + display sleep/wake)
//    2. Lock-screen Notch Island presentation (`LockScreenIslandController` via `LockScreenIslandPresenting`)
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
    /// Horizontal shake settling wait (~1.11 s) matching `LAUIShakeAnimationBuilder.analyticalSettlingDuration()`.
    var failureShakeDurationSeconds: TimeInterval = LAUIShakeParameters.springBeginTime + LAUIShakeAnimationBuilder.analyticalSettlingDuration()
    /// `5.50 s` Face <-> Fingerprint carousel dwell duration before yielding once failure limit is reached.
    var carouselCycleDurationSeconds: TimeInterval = BiometricCarouselTiming.totalCycleDuration
    /// Post-injection watchdog waiting for macOS unlock confirmation (never retries).
    var postInjectionUnlockWatchdogSeconds: TimeInterval = 4.0
    /// Brief delay after lock notification before starting camera/focus checks so loginwindow finishes mounting its password box.
    var lockAppearSettleSeconds: TimeInterval = 0.12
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
    case authenticating
    case injectingPassword
    case unlockedRetracting
    case failureShakingAndCarousel
    case yieldedToPasscode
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

    init(
        phase: AgentUnlockPhase,
        event: String,
        detail: String,
        elapsedSinceLockMs: Double? = nil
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
    private(set) var currentSettings: RecognizeMeSettings
    private(set) var phase: AgentUnlockPhase = .stopped
    private(set) var isScreenLocked: Bool = false
    private(set) var readinessState: AdjudicatorReadinessState = .noEnrolledTemplate
    private(set) var enrolledUserCount: Int = 0
    private(set) var hasEscrowedSecret: Bool = false
    private(set) var adjudicatorCounters: AdjudicatorCounters = AdjudicatorCounters()
    private(set) var templateEvolutionStatuses: [TemplateEvolutionStatus] = []
    private(set) var activeSpaceID: UInt64? = nil
    private(set) var lastSpaceAudit: SpaceLifecycleAuditReport? = nil
    private(set) var lastUnlockTotalDurationMs: Double? = nil
    private(set) var lastStatusNote: String = "Agent idle"
    private(set) var recentEvents: [AgentTelemetryEvent] = []

    var primaryTemplateEvolutionStatus: TemplateEvolutionStatus? {
        templateEvolutionStatuses.first(where: { $0.faceRole == .primary }) ?? templateEvolutionStatuses.first
    }

    var alternateTemplateEvolutionStatus: TemplateEvolutionStatus? {
        templateEvolutionStatuses.first(where: { $0.faceRole == .alternate })
            ?? (templateEvolutionStatuses.count >= 2 ? templateEvolutionStatuses[1] : nil)
    }

    var canEnrollAlternateFace: Bool {
        enrolledUserCount > 0 && enrolledUserCount < RecognizeMeSharedPaths.maxEnrolledFaces
    }

    var hasAnyEvolvedTemplate: Bool {
        templateEvolutionStatuses.contains(where: \.hasEvolvedTemplate)
    }

    var hasAnyDriftFloorWarning: Bool {
        templateEvolutionStatuses.contains(where: \.driftFloorReached)
    }

    // MARK: - Owned Subsystems (Four Core Responsibilities)

    @ObservationIgnored var configuration: LockScreenUnlockAgentConfiguration
    @ObservationIgnored let pipelineRuntime: RecognitionPipelineRuntime
    @ObservationIgnored let permissions: AgentSystemPermissions
    @ObservationIgnored let islandController: LockScreenIslandController
    @ObservationIgnored let sessionMonitor: LockScreenSessionMonitor
    @ObservationIgnored private let cameraFeed: LockScreenCameraFeed
    @ObservationIgnored private let passwordInjector: LockScreenPasswordInjector

    // MARK: - Lock-Session Runtime Bookkeeping

    @ObservationIgnored private var lockCycleID = UUID()
    @ObservationIgnored private var lockSessionStartMediaTime: CFTimeInterval?
    @ObservationIgnored private var lockUIShownMediaTime: CFTimeInterval?
    @ObservationIgnored private var authSession: AuthenticationSession?
    @ObservationIgnored private var activeAttemptTask: Task<Void, Never>?
    @ObservationIgnored private var attemptTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var postInjectionWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var failedAttemptsInCurrentLock: Int = 0
    @ObservationIgnored private var didInjectInCurrentLock: Bool = false
    @ObservationIgnored private var pendingEvolutionMatchInfo: IdentityMatchInfo? = nil
    @ObservationIgnored private var perceptionSyncTask: Task<Void, Never>?
    @ObservationIgnored private var displayPausedForSleep: Bool = false
    @ObservationIgnored private var pausedForScreenSaver: Bool = false
    @ObservationIgnored private var isScanningActive: Bool = false
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var isHandlingAttemptOutcome: Bool = false
    @ObservationIgnored private var isFrameInFlight: Bool = false
    @ObservationIgnored private var previousLockPresented: Bool = false
    @ObservationIgnored private var isRefreshingReadiness: Bool = false
    @ObservationIgnored private var lastPublishedSnapshot: RecognizeMeAgentStatusSnapshot? = nil

    init(
        configuration: LockScreenUnlockAgentConfiguration = LockScreenUnlockAgentConfiguration(),
        initialSettings: RecognizeMeSettings? = nil,
        preserveConfigurationLimits: Bool = false,
        pipelineRuntime: RecognitionPipelineRuntime = RecognitionPipelineRuntime(),
        permissions: AgentSystemPermissions? = nil,
        passwordInjector: LockScreenPasswordInjector = LockScreenPasswordInjector(),
        cameraFeed: LockScreenCameraFeed = LockScreenCameraFeed()
    ) {
        self.configuration = configuration
        var loadedSettings = initialSettings ?? RecognizeMeSettingsStore.loadSettings()
        loadedSettings.sanitize()
        self.currentSettings = loadedSettings
        if !preserveConfigurationLimits {
            self.configuration.maxFailedAttempts = loadedSettings.maxFailedAttempts
            self.configuration.attemptTimeoutSeconds = loadedSettings.idleTimeoutSeconds
        }
        self.pipelineRuntime = pipelineRuntime
        self.permissions = permissions ?? AgentSystemPermissions()
        self.passwordInjector = passwordInjector
        self.cameraFeed = cameraFeed

        // Agent explicitly owns `LockScreenSessionMonitor` and drives `LockScreenIslandController`
        // (`followSystemLockState: false`) to prevent lock notification storms from resetting active
        // failure/carousel/yield states.
        let islandConfig = LockScreenIslandConfiguration(
            spaceAbsoluteLevel: configuration.spaceAbsoluteLevel,
            spaceOwnerTag: configuration.spaceOwnerTag,
            attachToCGSSpace: true,
            followSystemLockState: false,
            muteAudio: configuration.muteAudio,
            diagnosticBadgeText: configuration.diagnosticBadgeText
        )
        self.islandController = LockScreenIslandController(configuration: islandConfig)
        self.sessionMonitor = LockScreenSessionMonitor()
        self.sessionMonitor.onChange = { [weak self] snapshot in
            self?.handleLockSessionSnapshotChanged(snapshot)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true
        phase = .standbyUnlocked

        // 1. Start island controller -> runs stale CGS space reclaim & allocates single idempotent space.
        islandController.start()
        lastSpaceAudit = islandController.lastSpaceAudit
        activeSpaceID = islandController.spaceManager.activeSpaceID

        let staleCount = lastSpaceAudit?.staleLedgerEntriesFound.count ?? 0
        let reclaimed = lastSpaceAudit?.reclaimedLiveSpaceIDs ?? []
        recordEvent(
            event: "agent_started",
            detail: "spaceLevel=\(configuration.spaceAbsoluteLevel) activeSpace=\(activeSpaceID.map(String.init) ?? "nil") staleFound=\(staleCount) reclaimed=\(reclaimed) maxFailures=\(configuration.maxFailedAttempts)"
        )

        // 2. Observe display sleep/wake so camera turns off immediately on display sleep.
        installWorkspaceObservers()

        // 3. Start three-channel lock-screen / screensaver monitor.
        previousLockPresented = false
        sessionMonitor.start()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.pipelineRuntime.adjudicator.updateRuntimePolicy(
                maxConsecutiveFailures: self.configuration.maxFailedAttempts,
                driftCosineFloor: self.currentSettings.templateEvolutionDriftFloor
            )
            await self.refreshReadinessState()
            guard self.isRunning else { return }

            // Background warm-up of CoreML FacePrint ANE weights when an enrolled template exists,
            // eliminating cold model-load latency on the first lock screen.
            if self.enrolledUserCount > 0 {
                let runtime = self.pipelineRuntime
                Task.detached(priority: .utility) {
                    if let provider = try? runtime.resolveProvider() {
                        let dummy = GrayscaleFaceCrop(
                            sideLength: provider.inputSideLength,
                            pixels: [UInt8](repeating: 128, count: provider.inputSideLength * provider.inputSideLength),
                            usedFivePointAlignment: false
                        )
                        _ = try? provider.extractFacePrint(from: dummy)
                    }
                }
            }

            if self.currentSettings.agentEnabled && self.sessionMonitor.snapshot.shouldPresentLockIsland && !self.previousLockPresented {
                self.handleLockSessionSnapshotChanged(self.sessionMonitor.snapshot)
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        perceptionSyncTask?.cancel()
        perceptionSyncTask = nil
        cancelActiveLockCycle(dismissIsland: false)
        sessionMonitor.stop()
        removeWorkspaceObservers()
        islandController.stop()
        activeSpaceID = nil
        phase = .stopped
        recordEvent(event: "agent_stopped", detail: "clean_shutdown")
        publishStatusSnapshot(force: true, synchronous: true)
    }

    /// Reloads `settings.json` (written by `RecognizeMe.prefPane`) off `@MainActor` and applies changes immediately.
    func reloadAndApplySettings() async {
        let latest = await Task.detached(priority: .utility) {
            RecognizeMeSettingsStore.loadSettings()
        }.value
        await applySettings(latest)
    }

    func applySettings(_ newSettings: RecognizeMeSettings) async {
        var clean = newSettings
        clean.sanitize()
        let wasEnabled = currentSettings.agentEnabled
        currentSettings = clean
        configuration.maxFailedAttempts = clean.maxFailedAttempts
        configuration.attemptTimeoutSeconds = clean.idleTimeoutSeconds

        await pipelineRuntime.adjudicator.updateRuntimePolicy(
            maxConsecutiveFailures: clean.maxFailedAttempts,
            driftCosineFloor: clean.templateEvolutionDriftFloor
        )

        if !clean.agentEnabled {
            cancelActiveLockCycle(dismissIsland: true)
            phase = .standbyUnlocked
            lastStatusNote = "Disabled in System Settings"
            if wasEnabled {
                recordEvent(event: "agent_disabled_by_settings", detail: "lock_monitoring_paused")
            }
        } else if !wasEnabled {
            lastStatusNote = "Re-enabled in System Settings"
            recordEvent(event: "agent_enabled_by_settings", detail: "lock_monitoring_resumed")
        }

        await refreshReadinessState()
    }

    /// Ordered pre-uninstall cleanup executed inside `RecognizeMe.app` before elevated bundle removal:
    ///   Step 1: Stop lock-screen agent & unregister `SMAppService.mainApp` Login Item.
    ///   Step 4 (app-owned Keychain items): Clear Keychain escrow + template vault keys cleanly
    ///           while `RecognizeMe.app` still holds Keychain ACL ownership.
    func prepareForUninstall() async {
        cancelActiveLockCycle(dismissIsland: true)
        permissions.setLoginItemEnabled(false)
        await clearAllEnrolledTemplates()
        await clearEscrowedPasscode()
        await pipelineRuntime.adjudicator.clearPersistedLockoutState()
        stop()
    }

    /// Refreshes Adjudicator readiness, enrolled templates count, Keychain escrow presence, and permissions.
    /// Executes Keychain & ServiceManagement IPC strictly off `@MainActor` via a single actor hop so the UI never blocks.
    func refreshReadinessState(forcePublish: Bool = false) async {
        guard !isRefreshingReadiness else { return }
        isRefreshingReadiness = true
        defer { isRefreshingReadiness = false }

        await permissions.refreshAsync()
        let summary = await pipelineRuntime.adjudicator.readinessSummary()

        if readinessState != summary.readinessState {
            readinessState = summary.readinessState
        }
        if enrolledUserCount != summary.enrolledUserCount {
            enrolledUserCount = summary.enrolledUserCount
        }
        if hasEscrowedSecret != summary.hasEscrowedSecret {
            hasEscrowedSecret = summary.hasEscrowedSecret
        }
        if adjudicatorCounters != summary.counters {
            adjudicatorCounters = summary.counters
        }
        if templateEvolutionStatuses != summary.evolutionStatuses {
            templateEvolutionStatuses = summary.evolutionStatuses
        }
        let currentSpaceID = islandController.spaceManager.activeSpaceID
        if activeSpaceID != currentSpaceID {
            activeSpaceID = currentSpaceID
        }
        publishStatusSnapshot(force: forcePublish)
    }

    /// Writes a strictly secret-free runtime status snapshot to `agent-status.json` for `RecognizeMe.prefPane`.
    /// Deduplicates unchanged snapshots and performs JSON encoding + disk write asynchronously off `@MainActor`.
    func publishStatusSnapshot(force: Bool = false, synchronous: Bool = false) {
        let faceSnapshots: [EnrolledFaceSlotSnapshot] = templateEvolutionStatuses.map { evo in
            EnrolledFaceSlotSnapshot(
                userID: evo.userID,
                role: evo.faceRole,
                createdAtISO8601: evo.createdAt.map { RecognizeMeDateFormatting.iso8601String(from: $0) },
                hasEvolvedTemplate: evo.hasEvolvedTemplate,
                evolutionVersion: evo.evolutionVersion,
                globalCosineToOriginal: evo.globalCosineToOriginal,
                minBucketCosineToOriginal: evo.minBucketCosineToOriginal,
                driftFloorReached: evo.driftFloorReached,
                driftCosineFloor: evo.driftCosineFloor
            )
        }
        let evolvedFaces = faceSnapshots.filter(\.hasEvolvedTemplate)
        let summaryEvolutionVersion = evolvedFaces.map(\.evolutionVersion).max() ?? 0
        let summaryGlobalCosine = evolvedFaces.map(\.globalCosineToOriginal).min() ?? 1.0
        let summaryMinBucketCosine = evolvedFaces.map(\.minBucketCosineToOriginal).min() ?? 1.0
        let summaryDriftFloorReached = faceSnapshots.contains(where: \.driftFloorReached)
        let summaryDriftCosineFloor = faceSnapshots.first?.driftCosineFloor ?? currentSettings.templateEvolutionDriftFloor

        let readinessString: String
        switch readinessState {
        case .ready: readinessString = "ready"
        case .noEnrolledTemplate: readinessString = "noEnrolledTemplate"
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
            accessibilityTrusted: permissions.isAccessibilityTrusted,
            loginItemState: permissions.loginItemState.rawValue,
            enrolledUserCount: enrolledUserCount,
            enrolledFaces: faceSnapshots,
            hasEscrowedSecret: hasEscrowedSecret,
            readinessState: readinessString,
            hasEvolvedTemplate: !evolvedFaces.isEmpty,
            evolutionVersion: summaryEvolutionVersion,
            globalCosineToOriginal: summaryGlobalCosine,
            minBucketCosineToOriginal: summaryMinBucketCosine,
            driftFloorReached: summaryDriftFloorReached,
            driftCosineFloor: summaryDriftCosineFloor,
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

        if synchronous {
            RecognizeMeSettingsStore.saveStatusSnapshot(snapshot, notify: true)
        } else {
            Self.statusIOQueue.async {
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
        recordEvent(event: "escrow_secret_updated", detail: "keychain_stored")
        await refreshReadinessState()
    }

    func clearEscrowedPasscode() async {
        await pipelineRuntime.adjudicator.clearEscrowedSecret()
        recordEvent(event: "escrow_secret_cleared", detail: "keychain_deleted")
        await refreshReadinessState()
    }

    func removeEnrolledTemplate(userID: UUID) async {
        await pipelineRuntime.adjudicator.removeEnrolledTemplate(userID: userID)
        recordEvent(event: "template_removed", detail: "userID=\(userID.uuidString.prefix(8))")
        await refreshReadinessState(forcePublish: true)
    }

    func clearAllEnrolledTemplates() async {
        let ids = await pipelineRuntime.adjudicator.enrolledUserIDs()
        for id in ids {
            await pipelineRuntime.adjudicator.removeEnrolledTemplate(userID: id)
        }
        recordEvent(event: "templates_cleared", detail: "removedCount=\(ids.count)")
        await refreshReadinessState(forcePublish: true)
    }

    func resetLockout() async {
        await pipelineRuntime.adjudicator.resetLockoutAfterPasscodeAuth()
        recordEvent(event: "lockout_reset", detail: "manual_reset")
        await refreshReadinessState()
    }

    /// One-click rollback restoring a specific evolved template to its immutable original baseline bit-for-bit.
    func rollbackEvolvedTemplateToOriginal(userID: UUID) async {
        let rolledBack = (try? await pipelineRuntime.adjudicator.rollbackTemplateToOriginal(userID: userID)) != nil
        recordEvent(event: "template_rolled_back", detail: "userID=\(userID.uuidString.prefix(8)) ok=\(rolledBack)")
        await refreshReadinessState(forcePublish: true)
    }

    /// One-click rollback restoring every evolved template to its immutable original baseline bit-for-bit.
    func rollbackAllEvolvedTemplatesToOriginal() async {
        let userIDs = await pipelineRuntime.adjudicator.enrolledUserIDs()
        var rolledBackCount = 0
        for uid in userIDs {
            if (try? await pipelineRuntime.adjudicator.rollbackTemplateToOriginal(userID: uid)) != nil {
                rolledBackCount += 1
            }
        }
        recordEvent(event: "template_rolled_back", detail: "restoredCount=\(rolledBackCount)")
        await refreshReadinessState(forcePublish: true)
    }

    /// Runs a read-only live `CGSCopySpaces` audit and refreshes the Space ID display.
    func auditLiveSpaces() -> [CGSSpaceInfo] {
        let spaces = islandController.spaceManager.enumerateLiveSpaces()
        activeSpaceID = islandController.spaceManager.activeSpaceID
        let ownCount = spaces.filter { $0.absoluteLevel == configuration.spaceAbsoluteLevel }.count
        recordEvent(
            event: "space_audit",
            detail: "totalSpaces=\(spaces.count) level\(configuration.spaceAbsoluteLevel)Count=\(ownCount) activeSpace=\(activeSpaceID.map(String.init) ?? "nil")"
        )
        return spaces
    }

    // MARK: - Lock-Screen / Screensaver Transition Handling

    private func handleLockSessionSnapshotChanged(_ snapshot: LockScreenSessionSnapshot) {
        let shouldPresent = snapshot.shouldPresentLockIsland
        isScreenLocked = shouldPresent

        if shouldPresent && !previousLockPresented {
            previousLockPresented = true
            pausedForScreenSaver = false
            beginLockScreenUnlockCycle(
                trigger: "lock_detected(locked=\(snapshot.isSessionLocked),ui=\(snapshot.isLockUIShown),saver=\(snapshot.isScreenSaverActive))",
                lockUIShownInitially: snapshot.isLockUIShown
            )
        } else if !shouldPresent && previousLockPresented {
            previousLockPresented = false
            pausedForScreenSaver = false
            handleScreenUnlocked()
        } else if shouldPresent && snapshot.isScreenSaverActive && (cameraFeed.isRunning || isScanningActive) {
            // If screensaver takes over while scanning, pause camera until screensaver ends / wakes.
            pausedForScreenSaver = true
            cancelActiveLockCycle(dismissIsland: false)
            recordEvent(event: "screensaver_paused_camera", detail: "screensaver_active")
        } else if shouldPresent && !snapshot.isScreenSaverActive && pausedForScreenSaver {
            pausedForScreenSaver = false
            beginLockScreenUnlockCycle(
                trigger: "screensaver_ended_while_locked",
                lockUIShownInitially: snapshot.isLockUIShown
            )
        } else if shouldPresent {
            if snapshot.isLockUIShown {
                if lockUIShownMediaTime == nil {
                    lockUIShownMediaTime = CACurrentMediaTime()
                }
            } else {
                lockUIShownMediaTime = nil
            }
        }
    }

    private func beginLockScreenUnlockCycle(
        trigger: String,
        lockUIShownInitially: Bool
    ) {
        guard currentSettings.agentEnabled else {
            recordEvent(event: "lock_cycle_skipped_disabled", detail: trigger)
            return
        }
        cancelActiveLockCycle(dismissIsland: false)

        let cycleID = UUID()
        let now = CACurrentMediaTime()
        lockCycleID = cycleID
        lockSessionStartMediaTime = now
        lockUIShownMediaTime = lockUIShownInitially ? now : nil
        failedAttemptsInCurrentLock = 0
        didInjectInCurrentLock = false
        pendingEvolutionMatchInfo = nil
        displayPausedForSleep = false
        pausedForScreenSaver = false
        isScanningActive = false
        isHandlingAttemptOutcome = false
        isFrameInFlight = false

        recordEvent(event: "lock_cycle_begin", detail: trigger, includeLockElapsed: true)

        activeAttemptTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Allow macOS loginwindow a brief beat to present & focus its secure password box.
            if self.configuration.lockAppearSettleSeconds > 0 {
                try? await Task.sleep(for: .seconds(self.configuration.lockAppearSettleSeconds))
            }
            guard self.isCycleActive(cycleID) else { return }

            // 1. Strict fail-closed preflight (zero prompts, zero stray windows on failure).
            let cameraAuth = AgentSystemPermissions.currentCameraAuthorization()
            let axTrusted = AgentSystemPermissions.currentAccessibilityTrusted()
            let readiness = await self.pipelineRuntime.adjudicator.syncState()
            guard self.isCycleActive(cycleID) else { return }

            self.readinessState = readiness

            guard axTrusted else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "preflight_failed_no_accessibility",
                    detail: "AXIsProcessTrusted=false -> fail-closed yield"
                )
                return
            }
            guard cameraAuth.isGranted else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "preflight_failed_no_camera",
                    detail: "cameraAuth=\(cameraAuth.rawValue) -> fail-closed yield"
                )
                return
            }
            guard case .ready(let userCount) = readiness else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "preflight_failed_adjudicator_not_ready",
                    detail: "readiness=\(String(describing: readiness)) -> fail-closed yield"
                )
                return
            }

            // 2. Preflight passed -> wait for validated physical-notch geometry (never show a placeholder frame!)
            //    then expand lock-screen island from exact notch coordinates (left padlock + right face).
            let presented = await self.islandController.presentForLockScreenAwaitingGeometry()
            guard self.isCycleActive(cycleID) else { return }
            guard presented, self.islandController.isVisibleOnLockScreen else {
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .preflightRejected,
                    event: "island_presentation_failed",
                    detail: "CGS space/panel presentation or notch geometry validation failed -> fail-closed"
                )
                return
            }
            self.activeSpaceID = self.islandController.spaceManager.activeSpaceID
            self.recordEvent(
                event: "island_expanded",
                detail: "users=\(userCount) space=\(self.activeSpaceID.map(String.init) ?? "nil")@\(self.configuration.spaceAbsoluteLevel)",
                includeLockElapsed: true
            )

            // 3. Start continuous face scanning (Attempt #1).
            await self.startAuthenticationAttempt(cycleID: cycleID, attemptNumber: 1, preserveCarouselVisual: false)
        }
    }

    private func startAuthenticationAttempt(
        cycleID: UUID,
        attemptNumber: Int,
        preserveCarouselVisual: Bool
    ) async {
        guard isCycleActive(cycleID) else { return }

        isHandlingAttemptOutcome = false
        isFrameInFlight = false
        isScanningActive = true
        if !preserveCarouselVisual {
            phase = .authenticating
            islandController.transition(to: .authenticating)
        }
        lastStatusNote = "Scanning face continuously (attempt \(attemptNumber)/\(configuration.maxFailedAttempts))"

        // Construct fresh AuthenticationSession off `@MainActor` so cold CoreML model loading never stalls lock UI.
        let runtime = pipelineRuntime
        let session: AuthenticationSession
        do {
            session = try await Task.detached(priority: .userInitiated) {
                try runtime.makeAuthenticationSession()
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
        recordEvent(
            event: "auth_attempt_started",
            detail: "attempt=\(attemptNumber)/\(configuration.maxFailedAttempts) continuous=true carouselBg=\(preserveCarouselVisual) op=\(operationID.uuidString.prefix(8))",
            includeLockElapsed: true
        )

        // Start generous unattended-screen idle ceiling (resets whenever a face is seen;
        // NEVER shakes or interrupts normal scanning with a short 4 s failure timeout).
        scheduleUnattendedIdleWatchdog(cycleID: cycleID)

        // Keep lock-screen camera feed continuously open across retries (zero stop/start flicker).
        if !cameraFeed.isRunning {
            cameraFeed.start(
                onFrame: { [weak self] frame in
                    Task { @MainActor [weak self] in
                        self?.handleCameraFrame(frame, cycleID: cycleID)
                    }
                },
                onError: { [weak self] camError in
                    Task { @MainActor [weak self] in
                        self?.handleCameraFeedError(camError, cycleID: cycleID)
                    }
                }
            )
        } else {
            cameraFeed.setConsumerBusy(false)
        }
    }

    private func scheduleUnattendedIdleWatchdog(cycleID: UUID) {
        attemptTimeoutTask?.cancel()
        let idleLimitSec = max(15.0, configuration.attemptTimeoutSeconds)
        attemptTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(idleLimitSec))
            guard let self, self.isCycleActive(cycleID), !Task.isCancelled else { return }
            self.handleUnattendedIdleCeiling(cycleID: cycleID, idleSeconds: idleLimitSec)
        }
    }

    private func handleCameraFrame(_ frame: LockScreenCameraFrame, cycleID: UUID) {
        guard isCycleActive(cycleID),
              isScanningActive,
              !isHandlingAttemptOutcome,
              !isFrameInFlight,
              let session = authSession else {
            return
        }

        isFrameInFlight = true
        cameraFeed.setConsumerBusy(true)
        Task.detached(priority: .userInitiated) { [weak self] in
            let verdict = await session.submitFrame(frame.image, timestamp: frame.timestamp)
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
        failClosedYield(
            cycleID: cycleID,
            phase: .yieldedToPasscode,
            event: "camera_error_fail_closed",
            detail: "error=\(String(describing: error))"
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
            scheduleUnattendedIdleWatchdog(cycleID: cycleID)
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

        case .precheckFailure(let readiness):
            guard !isHandlingAttemptOutcome else { return }
            isHandlingAttemptOutcome = true
            isScanningActive = false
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
            attemptTimeoutTask?.cancel()
            attemptTimeoutTask = nil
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
            authSession = nil
            cameraFeed.setConsumerBusy(true)

            let isTerminalLockout: Bool
            switch reason {
            case .adjudicatorSpoofSuspected, .adjudicatorBlocked(.lockedOut), .adjudicatorBlocked(.noSecret):
                isTerminalLockout = true
            case .adjudicatorNoMatch(.engaged), .adjudicatorNoMatch(.alreadyEngaged):
                isTerminalLockout = true
            default:
                isTerminalLockout = false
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
        guard isCycleActive(cycleID), isScanningActive, !isHandlingAttemptOutcome else { return }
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
        let injector = passwordInjector
        let focusCheck = await Task.detached(priority: .userInitiated) {
            injector.preflightFocusCheck(allowPendingLockUI: true)
        }.value
        guard isCycleActive(cycleID) else { return }
        guard focusCheck.isReadyForInjection else {
            let reasonStr: String
            if case .notFocused(let reason, let detail) = focusCheck {
                reasonStr = detail.isEmpty ? reason.rawValue : "\(reason.rawValue)(\(detail))"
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
        lastStatusNote = "Verified — unlocking…"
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
            lockUIShownAt: lockUIShownMediaTime
        )
        deferredSpinnerTask?.cancel()
        guard isCycleActive(cycleID) else { return }

        switch outcome {
        case .injected(let diag):
            didInjectInCurrentLock = true
            pendingEvolutionMatchInfo = matchInfo
            phase = .unlockedRetracting
            // On exact result frame: immediately exit Spinner (if active) -> `3 Matched` (same-frame
            // `_successColor` + checkmark + `unlock.caf`) -> `6 Finishing` -> `0.55 s` horizontal retract!
            islandController.triggerSuccess(autoRetractAfter: LAUIGlyphStateMinimumDuration.defaultStateSeconds)
            recordEvent(
                event: "password_injected_ok",
                detail: "unicode_per_char_plus_return \(diag.summary)",
                includeLockElapsed: true
            )

            // Fail-closed watchdog: if loginwindow stays locked (e.g., outdated escrowed password),
            // NEVER retry — immediately yield to manual password entry!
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
            failClosedYield(
                cycleID: cycleID,
                phase: .yieldedToPasscode,
                event: "injection_aborted",
                detail: "reason=\(abortReason.rawValue) (zero retries)"
            )
        }
    }

    // MARK: - Failure Flow (Silent Shake -> 5.5 s Carousel + Continuous Background Scanning)

    private func handleFailedAttempt(
        cycleID: UUID,
        attemptNumber: Int,
        reasonSummary: String,
        forceYieldAfterCarousel: Bool
    ) {
        failedAttemptsInCurrentLock += 1
        let reachedLimit = forceYieldAfterCarousel || (failedAttemptsInCurrentLock >= configuration.maxFailedAttempts)

        phase = .failureShakingAndCarousel
        lastStatusNote = reachedLimit
            ? "Face not matched (\(failedAttemptsInCurrentLock)/\(configuration.maxFailedAttempts)) — yielding to password"
            : "Face not matched (\(failedAttemptsInCurrentLock)/\(configuration.maxFailedAttempts)) — continuing scan"

        if reachedLimit {
            // Terminal failure limit / lockout reached -> stop camera immediately.
            cameraFeed.stop()
        } else {
            // Keep camera continuously warm & running (no LED flicker / cold-start stall);
            // only pause frame intake briefly during the ~1.11 s shake before seamlessly resuming scan.
            cameraFeed.setConsumerBusy(true)
        }

        // Trigger silent horizontal shake; LockScreenIslandController enters the 5.5 s carousel after shake.
        islandController.triggerFailure(autoEnterCarousel: true)

        recordEvent(
            event: "auth_attempt_failed",
            detail: "attempt=\(attemptNumber)/\(configuration.maxFailedAttempts) reason=\(reasonSummary) willYield=\(reachedLimit)",
            includeLockElapsed: true
        )

        let shakeWait = configuration.failureShakeDurationSeconds
        let carouselWait = configuration.carouselCycleDurationSeconds

        activeAttemptTask?.cancel()
        activeAttemptTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Wait for silent horizontal shake (~1.11 s) to settle before entering carousel.
            try? await Task.sleep(for: .seconds(shakeWait))
            guard self.isCycleActive(cycleID), !Task.isCancelled else { return }
            self.recordEvent(
                event: "carousel_entered",
                detail: reachedLimit
                    ? "terminalYieldAfter=\(String(format: "%.2f", carouselWait))s"
                    : "continuousBackgroundScan=true",
                includeLockElapsed: true
            )

            if reachedLimit {
                try? await Task.sleep(for: .seconds(carouselWait))
                guard self.isCycleActive(cycleID), !Task.isCancelled else { return }
                self.failClosedYield(
                    cycleID: cycleID,
                    phase: .yieldedToPasscode,
                    event: "failure_limit_reached_yield",
                    detail: "failedAttempts=\(self.failedAttemptsInCurrentLock)/\(self.configuration.maxFailedAttempts)"
                )
            } else {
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

        cancelActiveLockCycle(dismissIsland: true)
        phase = .standbyUnlocked

        if wasFaceUnlock, let elapsedMs {
            lastUnlockTotalDurationMs = elapsedMs
            lastStatusNote = String(format: "Last face unlock completed in %.0f ms", elapsedMs)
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
                await self?.refreshReadinessState()
            }
        } else {
            lastStatusNote = "Unlocked manually (password / Touch ID)"
            recordEvent(
                event: "unlocked_manually",
                detail: "passcode_or_touchid_takeover",
                elapsedOverrideMs: elapsedMs
            )
            // Manual passcode/Touch ID unlock resets Adjudicator lockout counters.
            Task { @MainActor [weak self] in
                await self?.pipelineRuntime.adjudicator.resetLockoutAfterPasscodeAuth()
                await self?.refreshReadinessState()
            }
        }
    }

    /// Commits post-unlock template evolution asynchronously inside the 15 s update window
    /// and schedules a 5 s UI readiness sync.
    private func scheduleAsyncTemplateEvolution(matchInfo: IdentityMatchInfo) {
        guard currentSettings.templateEvolutionEnabled else {
            recordEvent(event: "template_evolution_skipped", detail: "disabled_in_system_settings")
            return
        }
        let adjudicator = pipelineRuntime.adjudicator
        let syncDelaySec = 5.0

        Task.detached(priority: .utility) { [weak self] in
            let outcome = await adjudicator.commitTemplateEvolutionUpdate(
                operationID: matchInfo.operationID,
                receipt: matchInfo.receipt,
                dualVerdictAgreed: true,
                discreteConfidence: matchInfo.discreteConfidence,
                antiSpoofingVerified: matchInfo.antiSpoofingVerified
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch outcome {
                case .updated(let status, let buckets, let w, let beforeCos, let afterCos):
                    self.recordEvent(
                        event: "template_evolved",
                        detail: String(
                            format: "v%d buckets=%@ w=%.4f globalCos=%.4f->%.4f",
                            status.evolutionVersion,
                            buckets.map(\.shortLabel).joined(separator: ","),
                            w,
                            beforeCos,
                            afterCos
                        )
                    )
                case .haltedDriftFloor(let status, let bucket, let candCos):
                    self.recordEvent(
                        event: "template_evolution_drift_floor",
                        detail: String(
                            format: "bucket=%@ candidateCos=%.4f floor=%.2f v%d -> halted",
                            bucket.shortLabel,
                            candCos,
                            status.driftCosineFloor,
                            status.evolutionVersion
                        )
                    )
                case .skipped(let reason):
                    self.recordEvent(
                        event: "template_evolution_skipped",
                        detail: reason
                    )
                }
                Task { await self.refreshReadinessState() }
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

    private func failClosedYield(
        cycleID: UUID,
        phase targetPhase: AgentUnlockPhase,
        event: String,
        detail: String
    ) {
        guard isCycleActive(cycleID) else { return }
        lockCycleID = UUID() // invalidate any further callbacks from this cycle
        didInjectInCurrentLock = false
        isScanningActive = false
        isFrameInFlight = false
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil
        postInjectionWatchdogTask?.cancel()
        postInjectionWatchdogTask = nil
        activeAttemptTask?.cancel()
        activeAttemptTask = nil

        cameraFeed.stop()
        let activeSession = authSession
        authSession = nil
        if let activeSession {
            Task { await activeSession.cancel() }
        }

        phase = targetPhase
        lastStatusNote = "Yielded to password (\(event))"
        if islandController.isVisibleOnLockScreen {
            islandController.yieldToPasscode()
        }
        recordEvent(event: event, detail: detail, includeLockElapsed: true)
    }

    private func cancelActiveLockCycle(dismissIsland: Bool) {
        lockCycleID = UUID()
        isScanningActive = false
        isFrameInFlight = false
        activeAttemptTask?.cancel()
        activeAttemptTask = nil
        attemptTimeoutTask?.cancel()
        attemptTimeoutTask = nil
        postInjectionWatchdogTask?.cancel()
        postInjectionWatchdogTask = nil
        cameraFeed.stop()

        let activeSession = authSession
        authSession = nil
        if let activeSession {
            Task { await activeSession.cancel() }
        }

        if dismissIsland {
            islandController.dismissForUnlock()
        }
        lockSessionStartMediaTime = nil
        lockUIShownMediaTime = nil
    }

    // MARK: - Display Sleep / Wake Handling

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let sleepObs = nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning, self.isScreenLocked else { return }
                self.displayPausedForSleep = true
                self.cancelActiveLockCycle(dismissIsland: false)
                self.recordEvent(event: "display_slept_camera_stopped", detail: "paused_while_locked")
            }
        }

        let wakeObs = nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                let stillLocked = LockScreenSessionMonitor.queryCGSessionIsLocked()
                if stillLocked && self.displayPausedForSleep {
                    self.displayPausedForSleep = false
                    self.previousLockPresented = true
                    self.beginLockScreenUnlockCycle(
                        trigger: "display_wake_while_locked",
                        lockUIShownInitially: LockScreenSessionMonitor.queryLockUIIsShowing()
                    )
                }
            }
        }

        workspaceObservers = [sleepObs, wakeObs]
    }

    private func removeWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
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

    private func recordEvent(
        event: String,
        detail: String,
        includeLockElapsed: Bool = false,
        elapsedOverrideMs: Double? = nil
    ) {
        let elapsed = elapsedOverrideMs ?? (includeLockElapsed ? elapsedMillisecondsSinceLock() : nil)
        let entry = AgentTelemetryEvent(
            phase: phase,
            event: event,
            detail: detail,
            elapsedSinceLockMs: elapsed
        )

        recentEvents.insert(entry, at: 0)
        if recentEvents.count > 40 {
            recentEvents.removeLast(recentEvents.count - 40)
        }

        let elapsedText = elapsed.map { String(format: " elapsedMs=%.1f", $0) } ?? ""
        Self.logger.info("[\(entry.phase.rawValue, privacy: .public)] \(event, privacy: .public): \(detail, privacy: .public)\(elapsedText, privacy: .public)")
        appendEventToJSONLLog(entry)
    }

    private func appendEventToJSONLLog(_ entry: AgentTelemetryEvent) {
        RecognizeMeJSONLLogger.appendAsync(entry, to: configuration.eventLogURL)
    }
}
