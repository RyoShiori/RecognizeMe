// SPDX-License-Identifier: GPL-3.0-only
//
//  UnlockAdjudicator.swift
//  RecognizeMe
//
//  Independent Unlock Adjudication & Vault Module (`RecognizeMe/Pipeline/Adjudication/`):
//    - Exclusively owns:
//        1. `TemplateVault v2` (read-only `static` enrollment template + separately stored encrypted
//           `confirmedDynamic` and `inferredDynamic` individual observation stores)
//        2. `EscrowSecretVault` (macOS Keychain unlock secret / passcode escrow)
//        3. Private `ProbabilityCalibrator` (LUT floating-point probabilities never leave this actor)
//        4. Lockout & failure counter state machine (`consecutiveFailures`, `spoofSuspected`, etc.)
//        5. Dynamic observation evolution engine:
//             - Confirmation path: opens an in-RAM update window at attempt start (`startUpdateSession`
//               shape), filters frames by live PAD / single-person / quality / pose / gray-zone score
//               band `[0.35, certainMinCosine)`, and commits <= 3 diversity down-selected observations
//               into `confirmedDynamic` ONLY when authenticated manual unlock occurs within 30 s.
//             - Donation path: on `.certain` face unlock success, donates at most 1 winning frame per
//               unlock session into `inferredDynamic`, strictly ONLY when the winning reference is
//               `static` or `confirmedDynamic` (anti-wandering invariant).
//             - Governance: TTL expiration (`30d` confirmed / `14d` inferred), winning-reference hit
//               renewal (`+TTL/2`, capped at `90d` from `createdAt`), shared capacity cap (`40`,
//               expired-first then LRU by `lastMatchedAt`), one-click `resetDynamic`, and count-only
//               audit telemetry (zero embeddings).
//    - All numeric evolution parameters are RecognizeMe self-defined defaults — NEVER attributed to Apple.
//    - Emits only discrete `UserIdentityConfidence` (`certain / known / unsure1 / unsureN / unknown`)
//      + `rawQualityScore` + `OperationOutcome` across `AdjudicationBoundary`.
//    - Fails closed on missing calibration LUT, missing template, missing escrow secret, lockout,
//      anti-spoof failure, or unknown operation ID.
//

import CoreGraphics
import Darwin
import Foundation
import Security

nonisolated struct PersistedLockoutState: Codable, Equatable, Sendable {
    let consecutiveFailures: Int
    let lockoutReason: AdjudicatorLockoutReason?
    let lastManualAuthAtEpochSeconds: TimeInterval?
    let lastManualAuthMonotonicSeconds: TimeInterval?
    let loginSessionToken: String?

    init(
        consecutiveFailures: Int,
        lockoutReason: AdjudicatorLockoutReason?,
        lastManualAuthAtEpochSeconds: TimeInterval? = nil,
        lastManualAuthMonotonicSeconds: TimeInterval? = nil,
        loginSessionToken: String? = nil
    ) {
        self.consecutiveFailures = consecutiveFailures
        self.lockoutReason = lockoutReason
        self.lastManualAuthAtEpochSeconds = lastManualAuthAtEpochSeconds
        self.lastManualAuthMonotonicSeconds = lastManualAuthMonotonicSeconds
        self.loginSessionToken = loginSessionToken
    }

    private enum CodingKeys: String, CodingKey {
        case consecutiveFailures
        case lockoutReason
        case lastManualAuthAtEpochSeconds
        case lastManualAuthMonotonicSeconds
        case loginSessionToken
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        consecutiveFailures = try c.decodeIfPresent(Int.self, forKey: .consecutiveFailures) ?? 0
        lockoutReason = try c.decodeIfPresent(AdjudicatorLockoutReason.self, forKey: .lockoutReason)
        lastManualAuthAtEpochSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .lastManualAuthAtEpochSeconds)
        lastManualAuthMonotonicSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .lastManualAuthMonotonicSeconds)
        loginSessionToken = try c.decodeIfPresent(String.self, forKey: .loginSessionToken)
    }
}

nonisolated protocol LockoutStateStoring: Sendable {
    func load() throws -> PersistedLockoutState?
    func save(_ state: PersistedLockoutState) throws
    func clear() throws
}

nonisolated struct KeychainLockoutStateStore: LockoutStateStoring, Sendable {
    static let defaultService = "ryo.RecognizeMe.adjudicator.lockout"
    static let defaultAccount = "lockout.state.v1"

    let service: String
    let account: String
    let enabled: Bool
    let readOnly: Bool
    private let backend: any RecognizeMeKeychainBackend

    init(
        service: String = defaultService,
        account: String = defaultAccount,
        enabled: Bool = true,
        readOnly: Bool = false,
        backend: any RecognizeMeKeychainBackend = SystemRecognizeMeKeychainBackend.shared
    ) {
        self.service = service
        self.account = account
        self.enabled = enabled
        self.readOnly = readOnly
        self.backend = backend
    }

    private var itemStore: RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(service: service, account: account, backend: backend)
    }

    func load() throws -> PersistedLockoutState? {
        guard enabled else { return nil }
        let (status, data) = itemStore.load()
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard let data else { throw CocoaError(.coderReadCorrupt) }
        return try JSONDecoder().decode(PersistedLockoutState.self, from: data)
    }

    func save(_ state: PersistedLockoutState) throws {
        guard !readOnly else { throw AdjudicatorError.readOnlyMode }
        guard enabled else { return }
        let data = try JSONEncoder().encode(state)
        let status = itemStore.upsert(data, label: "RecognizeMe Lockout State")
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func clear() throws {
        guard !readOnly else { throw AdjudicatorError.readOnlyMode }
        if enabled { try itemStore.deleteIfPresent() }
    }
}

nonisolated enum AdjudicatorError: Error, Equatable, Sendable {
    case calibrationLUTMissing
    case lockedOut(AdjudicatorLockoutReason)
    case noEnrolledTemplates
    case operationAlreadyExists
    case operationNotFound
    case invalidEmbeddingDimension
    case readOnlyMode
    case lockoutStateUnavailable
}

nonisolated struct AdjudicatorReadinessSummary: Sendable {
    let readinessState: AdjudicatorReadinessState
    let enrolledUserCount: Int
    let hasEscrowedSecret: Bool
    let counters: AdjudicatorCounters
    let evolutionStatuses: [TemplateEvolutionStatus]
    let reauthRemainingSeconds: TimeInterval?
    let vaultLoadFailure: VaultLoadFailure?

    init(
        readinessState: AdjudicatorReadinessState,
        enrolledUserCount: Int,
        hasEscrowedSecret: Bool,
        counters: AdjudicatorCounters,
        evolutionStatuses: [TemplateEvolutionStatus],
        reauthRemainingSeconds: TimeInterval? = nil,
        vaultLoadFailure: VaultLoadFailure? = nil
    ) {
        self.readinessState = readinessState
        self.enrolledUserCount = enrolledUserCount
        self.hasEscrowedSecret = hasEscrowedSecret
        self.counters = counters
        self.evolutionStatuses = evolutionStatuses
        self.reauthRemainingSeconds = reauthRemainingSeconds
        self.vaultLoadFailure = vaultLoadFailure
    }
}

actor UnlockAdjudicator: UnlockAdjudicating {
    private struct DynamicPersistKey: Hashable, Sendable {
        let userID: UUID
        let source: DynamicObservationSource
    }

    private enum MatchedReferenceSource: Equatable, Hashable, Sendable {
        case staticTemplate
        case confirmedDynamic(observationID: UUID)
        case inferredDynamic(observationID: UUID)

        var isInferredDynamic: Bool {
            if case .inferredDynamic = self { return true }
            return false
        }

        var isEligibleForDonationReference: Bool {
            switch self {
            case .staticTemplate, .confirmedDynamic:
                return true
            case .inferredDynamic:
                return false
            }
        }
    }

    private struct BufferedCandidateFrame: Sendable {
        let targetUserID: UUID
        let poseDirection: FacePoseDirection
        var unitEmbedding: [Float]
        let rawQualityScore: Float
        let detectionConfidence: Double
        let captureQuality: Double
        let bestRawSimilarity: Float
        let winningSource: MatchedReferenceSource
        let frameIndex: Int
        let antiSpoofingFramePassed: Bool
        let perFrameLivenessPassed: Bool
        let isExtremePose: Bool
        let detectedFaceCount: Int

        var combinedQualityScore: Double {
            Double(rawQualityScore) + captureQuality + detectionConfidence
        }

        mutating func zeroOutEmbedding() {
            RecognizeMeSecureMemory.zeroOut(&unitEmbedding, removeAll: true)
        }
    }

    /// Ephemeral RAM-only update window opened at the start of each adjudication attempt (`startUpdateSession`).
    /// Never persisted to disk; securely zeroed and destroyed when the window closes or is invalidated.
    private struct OperationUpdateWindow {
        let operationID: UUID
        let openedAt: Date
        var isInvalidated: Bool = false
        var invalidationReason: String? = nil
        var candidates: [BufferedCandidateFrame] = []
        var discardedAboveUnlockCount: Int = 0
        var discardedBelowGrayZoneCount: Int = 0
        var discardedQualityOrPoseCount: Int = 0
        var discardedPerFrameLivenessCount: Int = 0

        mutating func zeroAndClearCandidates() {
            for idx in candidates.indices {
                candidates[idx].zeroOutEmbedding()
            }
            candidates.removeAll(keepingCapacity: false)
        }
    }

    private struct InFlightOperation {
        let operationID: UUID
        let startedAt: Date
        /// Accumulated per-user raw cosine similarities across frames in this operation.
        var perUserRawSimilarities: [UUID: [Float]] = [:]
        /// Accumulated per-user winning reference provenance for each evaluated frame.
        var perUserWinningSources: [UUID: [MatchedReferenceSource]] = [:]
        /// Accumulated per-user raw cosine similarities evaluated against `{static, confirmedDynamic}` only,
        /// used to enforce anti-wandering (rejecting donations bootstrapped by `inferredDynamic`).
        var perUserStaticOrConfirmedSimilarities: [UUID: [Float]] = [:]
        var rawQualityScores: [Float] = []
        var antiSpoofAllFramesPassed: Bool = true
        var hadMultipleFaces: Bool = false
        var allowsInferredDynamicDonation: Bool = true
        var framesEvaluated: Int = 0
        var lastDiscreteConfidence: UserIdentityConfidence = .unknown
        var lastMatchedUserID: UUID? = nil
        /// Ephemeral in-RAM candidate frames for potential `.certain` success donation.
        var donationFrames: [BufferedCandidateFrame] = []
        /// Ephemeral in-RAM update window for the failure -> manual-unlock confirmation path (`nil` when evolution disabled).
        var updateWindow: OperationUpdateWindow? = nil

        mutating func zeroAndClearAllBuffers() {
            for idx in donationFrames.indices {
                donationFrames[idx].zeroOutEmbedding()
            }
            donationFrames.removeAll(keepingCapacity: false)
            updateWindow?.zeroAndClearCandidates()
            updateWindow = nil
        }
    }

    /// Ephemeral RAM-only confirmation buffer awaiting authenticated manual unlock within `confirmationWindowSeconds` (30 s).
    private struct PendingConfirmationWindow {
        let lockSessionID: UUID
        var lastOperationID: UUID
        var openedAt: Date
        var openedAtMonotonic: TimeInterval
        var expiresAtMonotonic: TimeInterval
        var candidates: [BufferedCandidateFrame]
        var timeoutTask: Task<Void, Never>?

        mutating func zeroAndDestroy() {
            timeoutTask?.cancel()
            timeoutTask = nil
            for idx in candidates.indices {
                candidates[idx].zeroOutEmbedding()
            }
            candidates.removeAll(keepingCapacity: false)
        }
    }

    /// Ephemeral post-unlock window for asynchronous `.certain` success donation (`inferredDynamic`).
    private struct PendingDonationSession {
        let operationID: UUID
        let receiptID: UUID
        let lockSessionID: UUID
        let userID: UUID
        let openedAt: Date
        let openedAtMonotonic: TimeInterval
        let expiresAtMonotonic: TimeInterval
        let adjudicatorConfidence: UserIdentityConfidence
        let antiSpoofAllFramesPassed: Bool
        let hadMultipleFaces: Bool
        let sessionWinningSource: MatchedReferenceSource
        let requiredInferredBoost: Bool
        var frames: [BufferedCandidateFrame]
        var timeoutTask: Task<Void, Never>?

        mutating func zeroAndDestroy() {
            timeoutTask?.cancel()
            timeoutTask = nil
            for idx in frames.indices {
                frames[idx].zeroOutEmbedding()
            }
            frames.removeAll(keepingCapacity: false)
        }
    }

    private struct ManualAuthTimeAnchor: Equatable, Sendable {
        let wallClockAt: Date
        let monotonicSeconds: TimeInterval
    }

    private let templateVault: TemplateVault
    private let escrowVault: EscrowSecretVault
    private let lockoutStore: any LockoutStateStoring
    private let readOnly: Bool
    private var maxConsecutiveFailures: Int
    private var reauthPolicy: ReauthTimeoutPolicy
    private let minRawQualityScore: Float
    private(set) var evolutionPolicy: TemplateEvolutionPolicy
    let auditLog: TemplateEvolutionAuditLog
    private var auditEventSink: (@Sendable (_ event: String, _ detail: String) -> Void)?
    private let nowProvider: @Sendable () -> Date
    private let monotonicNowProvider: @Sendable () -> TimeInterval?
    private let loginSessionTokenProvider: @Sendable () -> String?

    /// Strictly private calibrator — calibrated floating-point probabilities NEVER cross the boundary.
    private var calibrator: ProbabilityCalibrator?
    private let shouldLoadBundleCalibrator: Bool
    private var hasLoadedInitialState = false
    private var lockoutReadFailed = false
    private var lockoutWriteFailed = false
    private var vaultLoadFailure: VaultLoadFailure?
    private var interruptedTemplateRemoval: UUID?
    private var hasEscrowedSecretCached: Bool? = nil

    /// Strictly private three-category templates — NEVER exposed outside Adjudication.
    /// `staticTemplatesByUserID` is strictly READ-ONLY to all evolution paths.
    private var staticTemplatesByUserID: [UUID: SealedIdentityTemplate] = [:]
    private var confirmedDynamicByUserID: [UUID: [DynamicFaceObservation]] = [:]
    private var inferredDynamicByUserID: [UUID: [DynamicFaceObservation]] = [:]

    private var activeOperations: [UUID: InFlightOperation] = [:]
    private var pendingConfirmationWindow: PendingConfirmationWindow? = nil
    private var pendingDonationSessions: [UUID: PendingDonationSession] = [:]
    private var dirtyDynamicPersistKeys: Set<DynamicPersistKey> = []
    private var pendingDynamicRenewalFlushTask: Task<Void, Never>? = nil
    private var currentLockSessionID: UUID = UUID()
    private var donationsInCurrentLockSession: Int = 0
    private var recordedOutcomes: [UUID: OperationOutcome] = [:]
    private var recordedOutcomeOrder: [UUID] = []
    private var disallowedInferredDonationOperations: Set<UUID> = []
    private static let maxRecordedOutcomes: Int = 64
    private struct EnrollmentRollbackSnapshot {
        let userID: UUID
        let previousStatic: SealedIdentityTemplate?
        let previousConfirmed: [DynamicFaceObservation]
        let previousInferred: [DynamicFaceObservation]
    }
    private var lastEnrollmentRollbackSnapshot: EnrollmentRollbackSnapshot? = nil
    private static let maxAllowedClockRollbackSeconds: TimeInterval = 60.0
    private var lockoutReason: AdjudicatorLockoutReason? = nil
    private var consecutiveFailures: Int = 0
    private var lastManualAuthAnchor: ManualAuthTimeAnchor? = nil
    private var loginSessionToken: String? = nil
    private var hasCountedCurrentReauthTimeout: Bool = false
    private var countersState = AdjudicatorCounters()

    private static func resolveInitialReauthPolicy(
        explicitPolicy: ReauthTimeoutPolicy?,
        timeoutSeconds: TimeInterval?
    ) -> ReauthTimeoutPolicy {
        if let explicitPolicy {
            return explicitPolicy
        }
        if let timeoutSeconds {
            return ReauthTimeoutPolicy.fromConfiguredSeconds(timeoutSeconds)
        }
        return .uninitialized
    }

    private init(
        templateVault: TemplateVault,
        escrowVault: EscrowSecretVault,
        calibrator: ProbabilityCalibrator?,
        shouldLoadBundleCalibrator: Bool,
        maxConsecutiveFailures: Int,
        minRawQualityScore: Float,
        evolutionPolicy: TemplateEvolutionPolicy,
        auditLog: TemplateEvolutionAuditLog,
        auditEventSink: (@Sendable (_ event: String, _ detail: String) -> Void)?,
        persistLockoutState: Bool?,
        lockoutStore: (any LockoutStateStoring)?,
        reauthPolicy: ReauthTimeoutPolicy?,
        reauthTimeoutSeconds: TimeInterval?,
        nowProvider: (@Sendable () -> Date)?,
        monotonicNowProvider: (@Sendable () -> TimeInterval?)?,
        loginSessionTokenProvider: @escaping @Sendable () -> String?,
        readOnly: Bool
    ) {
        self.templateVault = templateVault
        self.escrowVault = escrowVault
        self.readOnly = readOnly
        let shouldEnableKeychainStore = persistLockoutState ?? (escrowVault.service == EscrowSecretVault.defaultService)
        self.lockoutStore = lockoutStore ?? KeychainLockoutStateStore(
            enabled: shouldEnableKeychainStore,
            readOnly: readOnly
        )
        self.calibrator = calibrator
        self.shouldLoadBundleCalibrator = shouldLoadBundleCalibrator
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.reauthPolicy = Self.resolveInitialReauthPolicy(
            explicitPolicy: reauthPolicy,
            timeoutSeconds: reauthTimeoutSeconds
        )
        self.minRawQualityScore = minRawQualityScore
        self.evolutionPolicy = evolutionPolicy
        self.auditLog = auditLog
        self.auditEventSink = auditEventSink
        self.nowProvider = nowProvider ?? { Date() }
        self.monotonicNowProvider = monotonicNowProvider ?? { RecognizeMeMonotonicClock.continuousSeconds() }
        self.loginSessionTokenProvider = loginSessionTokenProvider
    }

    /// Default production initializer: defers disk/Keychain template decryption and bundle LUT
    /// loading until first actor call so `@MainActor` app launch never blocks on Keychain or file I/O.
    /// Starts with `reauthPolicy = .uninitialized` (fail-closed) unless explicitly configured.
    init(
        templateVault: TemplateVault = TemplateVault(),
        escrowVault: EscrowSecretVault = EscrowSecretVault(),
        maxConsecutiveFailures: Int = 5,
        minRawQualityScore: Float = 0.25,
        evolutionPolicy: TemplateEvolutionPolicy = TemplateEvolutionPolicy(),
        auditLog: TemplateEvolutionAuditLog = TemplateEvolutionAuditLog(),
        auditEventSink: (@Sendable (_ event: String, _ detail: String) -> Void)? = nil,
        persistLockoutState: Bool? = nil,
        lockoutStore: (any LockoutStateStoring)? = nil,
        reauthPolicy: ReauthTimeoutPolicy? = nil,
        reauthTimeoutSeconds: TimeInterval? = nil,
        nowProvider: (@Sendable () -> Date)? = nil,
        monotonicNowProvider: (@Sendable () -> TimeInterval?)? = nil,
        loginSessionTokenProvider: @escaping @Sendable () -> String? = { UnlockAdjudicator.currentSystemLoginSessionToken() },
        readOnly: Bool = false
    ) {
        self.init(
            templateVault: templateVault,
            escrowVault: escrowVault,
            calibrator: nil,
            shouldLoadBundleCalibrator: true,
            maxConsecutiveFailures: maxConsecutiveFailures,
            minRawQualityScore: minRawQualityScore,
            evolutionPolicy: evolutionPolicy,
            auditLog: auditLog,
            auditEventSink: auditEventSink,
            persistLockoutState: persistLockoutState,
            lockoutStore: lockoutStore,
            reauthPolicy: reauthPolicy,
            reauthTimeoutSeconds: reauthTimeoutSeconds,
            nowProvider: nowProvider,
            monotonicNowProvider: monotonicNowProvider,
            loginSessionTokenProvider: loginSessionTokenProvider,
            readOnly: readOnly
        )
    }

    /// Explicit calibrator initializer (for verification suites and fail-closed `calibrator: nil` tests).
    /// Vault template loading still runs lazily inside the actor on first access.
    /// Starts with `reauthPolicy = .uninitialized` (fail-closed) unless explicitly configured.
    init(
        templateVault: TemplateVault = TemplateVault(),
        escrowVault: EscrowSecretVault = EscrowSecretVault(),
        calibrator: ProbabilityCalibrator?,
        maxConsecutiveFailures: Int = 5,
        minRawQualityScore: Float = 0.25,
        evolutionPolicy: TemplateEvolutionPolicy = TemplateEvolutionPolicy(),
        auditLog: TemplateEvolutionAuditLog = TemplateEvolutionAuditLog(),
        auditEventSink: (@Sendable (_ event: String, _ detail: String) -> Void)? = nil,
        persistLockoutState: Bool? = nil,
        lockoutStore: (any LockoutStateStoring)? = nil,
        reauthPolicy: ReauthTimeoutPolicy? = nil,
        reauthTimeoutSeconds: TimeInterval? = nil,
        nowProvider: (@Sendable () -> Date)? = nil,
        monotonicNowProvider: (@Sendable () -> TimeInterval?)? = nil,
        loginSessionTokenProvider: @escaping @Sendable () -> String? = { UnlockAdjudicator.currentSystemLoginSessionToken() },
        readOnly: Bool = false
    ) {
        self.init(
            templateVault: templateVault,
            escrowVault: escrowVault,
            calibrator: calibrator,
            shouldLoadBundleCalibrator: false,
            maxConsecutiveFailures: maxConsecutiveFailures,
            minRawQualityScore: minRawQualityScore,
            evolutionPolicy: evolutionPolicy,
            auditLog: auditLog,
            auditEventSink: auditEventSink,
            persistLockoutState: persistLockoutState,
            lockoutStore: lockoutStore,
            reauthPolicy: reauthPolicy,
            reauthTimeoutSeconds: reauthTimeoutSeconds,
            nowProvider: nowProvider,
            monotonicNowProvider: monotonicNowProvider,
            loginSessionTokenProvider: loginSessionTokenProvider,
            readOnly: readOnly
        )
    }

    /// Attaches an external non-secret audit sink (used by `LockScreenUnlockAgent` to record the
    /// 7 dynamic observation lifecycle events into `agent-events.jsonl`).
    func setAuditEventSink(_ sink: (@Sendable (_ event: String, _ detail: String) -> Void)?) {
        self.auditEventSink = sink
    }

    /// Static per-boot UUID (`kern.bootsessionuuid`); safe to cache once per process lifetime.
    private nonisolated static let cachedBootSessionUUID: String? = {
        var size: Int = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let nulIndex = buffer.firstIndex(of: 0) ?? buffer.endIndex
        let uuid = String(decoding: buffer[..<nulIndex], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return uuid.isEmpty ? nil : uuid
    }()

    /// Combines the current macOS boot session UUID (`kern.bootsessionuuid`) and live active console GUI
    /// login audit session ID (`CGSessionCopyCurrentDictionary`) so agent restarts within the same
    /// GUI login session preserve the dual-anchored manual-auth watermark, while a fresh macOS GUI
    /// login after reboot or logout resets cleanly. Queried dynamically (never permanently caching `nil`)
    /// so early LoginItem startup or Fast User Switching transitions recover cleanly; non-GUI / SSH
    /// sessions return `nil` and can never impersonate a fresh LoginWindow authentication.
    nonisolated static func currentSystemLoginSessionToken() -> String? {
        guard let bootUUID = cachedBootSessionUUID,
              let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let auditNumber = dict["kCGSSessionAuditIDKey"] as? NSNumber,
              let loginDone = (dict["kCGSessionLoginDoneKey"] as? NSNumber)?.boolValue,
              loginDone,
              let onConsole = (dict["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue,
              onConsole else {
            return nil
        }
        return "boot:\(bootUUID)|audit:\(auditNumber.int64Value)"
    }

    private func currentMonotonicSeconds() -> TimeInterval? {
        guard let value = monotonicNowProvider(), value.isFinite, value >= 0.0 else {
            return nil
        }
        return value
    }

    /// Sole converged write point for manual-authentication watermarks (`lastManualAuthAnchor`).
    /// Never writes in `readOnly` mode; fails closed (leaves anchor `nil`) if the monotonic clock is unavailable.
    @discardableResult
    private func commitManualAuthWatermark(
        clearFailureLockout: Bool,
        now: Date,
        monotonicNow: TimeInterval?,
        sessionToken: String?
    ) -> Bool {
        guard !readOnly, !lockoutReadFailed else { return false }
        let anchor = monotonicNow.map { ManualAuthTimeAnchor(wallClockAt: now, monotonicSeconds: $0) }
        let next = PersistedLockoutState(
            consecutiveFailures: clearFailureLockout ? 0 : consecutiveFailures,
            lockoutReason: clearFailureLockout || lockoutReason == .reauthTimeout ? nil : lockoutReason,
            lastManualAuthAtEpochSeconds: anchor?.wallClockAt.timeIntervalSince1970,
            lastManualAuthMonotonicSeconds: anchor?.monotonicSeconds,
            loginSessionToken: sessionToken ?? loginSessionToken
        )
        guard saveLockoutState(next) else { return false }
        consecutiveFailures = next.consecutiveFailures
        lockoutReason = next.lockoutReason
        loginSessionToken = next.loginSessionToken
        lastManualAuthAnchor = anchor
        hasCountedCurrentReauthTimeout = false
        return true
    }

    /// Only explicit recovery events retry failed I/O. Hot-path checks use the cached outcome.
    private func ensureLoaded(retryUnavailable: Bool = false) {
        if hasLoadedInitialState {
            guard retryUnavailable else { return }
            if lockoutReadFailed { loadLockoutState() }
            if vaultLoadFailure != nil { loadVaultTemplates() }
        } else {
            hasLoadedInitialState = true
            if shouldLoadBundleCalibrator && calibrator == nil {
                calibrator = ProbabilityCalibrator.loadFromBundle()
            }
            loadLockoutState()
            loadVaultTemplates()
        }
    }

    private func loadLockoutState() {
        let now = nowProvider()
        let monoNow = currentMonotonicSeconds()
        let currentToken = loginSessionTokenProvider()
        let stored: PersistedLockoutState?
        do {
            stored = try lockoutStore.load()
            lockoutReadFailed = false
        } catch {
            lockoutReadFailed = true
            auditStorageFailure(event: "lockout_read_failed", error: error)
            return
        }
        // Missing state leaves lastManualAuthAnchor unset until a verified authentication.
        if let persisted = stored {
            self.consecutiveFailures = max(0, persisted.consecutiveFailures)
            self.lockoutReason = persisted.lockoutReason

            if let persistedToken = persisted.loginSessionToken,
               let currentToken,
               persistedToken != currentToken {
                if !readOnly {
                    // Fresh macOS GUI login (reboot or logout/re-login required LoginWindow password auth).
                    commitManualAuthWatermark(
                        clearFailureLockout: false,
                        now: now,
                        monotonicNow: monoNow,
                        sessionToken: currentToken
                    )
                } else {
                    // Pure read-only / audit path (`--status`): NEVER write Keychain or fabricate a watermark.
                    self.loginSessionToken = persistedToken
                    self.lastManualAuthAnchor = nil
                }
            } else {
                self.loginSessionToken = currentToken ?? persisted.loginSessionToken
                if let epoch = persisted.lastManualAuthAtEpochSeconds,
                   epoch.isFinite,
                   let persistedMono = persisted.lastManualAuthMonotonicSeconds,
                   persistedMono.isFinite,
                   persistedMono >= 0.0,
                   let monoNow {
                    let wallAt = Date(timeIntervalSince1970: epoch)
                    let wallElapsed = now.timeIntervalSince(wallAt)
                    let monoElapsed = monoNow - persistedMono
                    // Cross-restart dual-anchor verification: wall clock must not precede the recorded
                    // timestamp, monotonic time must not regress, and both elapsed deltas must agree
                    // within tolerance; any mismatch fails closed to manual unlock.
                    if monoElapsed.isFinite
                        && wallElapsed.isFinite
                        && monoElapsed >= 0.0
                        && wallElapsed >= 0.0
                        && abs(wallElapsed - monoElapsed) <= Self.maxAllowedClockRollbackSeconds {
                        self.lastManualAuthAnchor = ManualAuthTimeAnchor(
                            wallClockAt: wallAt,
                            monotonicSeconds: persistedMono
                        )
                    } else {
                        self.lastManualAuthAnchor = nil
                    }
                } else {
                    self.lastManualAuthAnchor = nil
                }
            }
        } else {
            self.loginSessionToken = currentToken
            self.lastManualAuthAnchor = nil
        }
    }

    private func loadVaultTemplates() {
        staticTemplatesByUserID.removeAll()
        confirmedDynamicByUserID.removeAll()
        inferredDynamicByUserID.removeAll()
        do {
            let records = try templateVault.loadAllUserRecords(allowLegacyMigration: !readOnly)
            for record in records {
                staticTemplatesByUserID[record.userID] = record.staticTemplate
                confirmedDynamicByUserID[record.userID] = record.confirmedDynamic
                inferredDynamicByUserID[record.userID] = record.inferredDynamic
            }
            if vaultLoadFailure != nil {
                auditEventSink?("vault_load_recovered", "records=\(records.count)")
            }
            vaultLoadFailure = nil
        } catch {
            if vaultLoadFailure != error {
                auditEventSink?("vault_load_failed", error.diagnostic)
            }
            vaultLoadFailure = error
        }
    }

    /// A multi-file mutation can fail after one category was already removed.
    /// Discard work derived from the old templates and read the authoritative files again.
    private func reloadAfterVaultMutationFailure(_ error: Error) {
        auditStorageFailure(event: "vault_mutation_failed", error: error)
        activeOperations.removeAll()
        closeAllPendingDonationSessions()
        discardPendingConfirmationWindowInternal(reason: "vault_mutation_failed")
        dirtyDynamicPersistKeys.removeAll()
        loadVaultTemplates()
    }

    private func auditStorageFailure(event: String, error: Error) {
        let nsError = error as NSError
        auditEventSink?(event, "domain=\(nsError.domain) code=\(nsError.code)")
    }

    private func saveLockoutState(_ state: PersistedLockoutState) -> Bool {
        do {
            try lockoutStore.save(state)
            lockoutWriteFailed = false
            return true
        } catch {
            lockoutWriteFailed = true
            auditStorageFailure(event: "lockout_write_failed", error: error)
            return false
        }
    }

    @discardableResult
    private func persistLockoutState(failures: Int, reason: AdjudicatorLockoutReason?) -> Bool {
        guard !readOnly, !lockoutReadFailed else { return false }
        return saveLockoutState(PersistedLockoutState(
            consecutiveFailures: failures,
            lockoutReason: reason,
            lastManualAuthAtEpochSeconds: lastManualAuthAnchor?.wallClockAt.timeIntervalSince1970,
            lastManualAuthMonotonicSeconds: lastManualAuthAnchor?.monotonicSeconds,
            loginSessionToken: loginSessionToken
        ))
    }

    private func isReauthTimeoutExpired(at now: Date, monotonicNow: TimeInterval?) -> Bool {
        switch reauthPolicy {
        case .uninitialized:
            return true
        case .disabled:
            return false
        case .enabled(let timeoutSeconds):
            guard let anchor = lastManualAuthAnchor,
                  let monoNow = monotonicNow,
                  monoNow.isFinite else {
                return true
            }
            let monoElapsed = monoNow - anchor.monotonicSeconds
            guard monoElapsed.isFinite, monoElapsed >= 0.0 else {
                return true
            }
            let wallElapsed = now.timeIntervalSince(anchor.wallClockAt)
            if wallElapsed < -Self.maxAllowedClockRollbackSeconds {
                return true
            }
            return monoElapsed >= timeoutSeconds
        }
    }

    private func remainingReauthSeconds(at now: Date, monotonicNow: TimeInterval?) -> TimeInterval? {
        switch reauthPolicy {
        case .uninitialized:
            return 0.0
        case .disabled:
            return nil
        case .enabled(let timeoutSeconds):
            guard let anchor = lastManualAuthAnchor,
                  let monoNow = monotonicNow,
                  monoNow.isFinite else {
                return 0.0
            }
            let monoElapsed = monoNow - anchor.monotonicSeconds
            guard monoElapsed.isFinite, monoElapsed >= 0.0 else {
                return 0.0
            }
            let wallElapsed = now.timeIntervalSince(anchor.wallClockAt)
            if wallElapsed < -Self.maxAllowedClockRollbackSeconds {
                return 0.0
            }
            return max(0.0, timeoutSeconds - monoElapsed)
        }
    }

    private func effectiveLockoutReason(
        at now: Date,
        monotonicNow: TimeInterval?,
        recordMetricIfExpired: Bool
    ) -> AdjudicatorLockoutReason? {
        guard reauthPolicy.isInitialized, !lockoutReadFailed, !lockoutWriteFailed else {
            return .system
        }
        if let explicit = lockoutReason {
            return explicit
        }
        if isReauthTimeoutExpired(at: now, monotonicNow: monotonicNow) {
            if recordMetricIfExpired && !hasCountedCurrentReauthTimeout {
                hasCountedCurrentReauthTimeout = true
                countersState.lockoutReauthTimeout += 1
            }
            return .reauthTimeout
        }
        hasCountedCurrentReauthTimeout = false
        return nil
    }

    private func recordOutcome(_ outcome: OperationOutcome, for operationID: UUID) {
        if recordedOutcomes[operationID] == nil {
            recordedOutcomeOrder.append(operationID)
        }
        recordedOutcomes[operationID] = outcome
        if recordedOutcomeOrder.count > Self.maxRecordedOutcomes {
            let overflow = recordedOutcomeOrder.count - Self.maxRecordedOutcomes
            for oldID in recordedOutcomeOrder.prefix(overflow) {
                recordedOutcomes.removeValue(forKey: oldID)
                disallowedInferredDonationOperations.remove(oldID)
            }
            recordedOutcomeOrder.removeFirst(overflow)
        }
    }

    /// Updates non-secret runtime policy settings synced from `settings.json` (written by `RecognizeMe.prefPane`).
    /// Intentionally O(1) in-memory without triggering `ensureLoaded()` so startup policy initialization
    /// never blocks lock/wake listener registration behind Keychain IPC or template vault decryption.
    func updateRuntimePolicy(
        maxConsecutiveFailures: Int,
        templateEvolutionEnabled: Bool,
        reauthTimeoutSeconds: TimeInterval? = nil
    ) {
        self.maxConsecutiveFailures = max(1, min(10, maxConsecutiveFailures))
        let wasEnabled = self.evolutionPolicy.evolutionEnabled
        self.evolutionPolicy.evolutionEnabled = templateEvolutionEnabled
        if wasEnabled && !templateEvolutionEnabled {
            // Master switch turned off: immediately zero and destroy all in-RAM evolution buffers
            // in-place (avoiding COW copies) and cancel any queued deferred renewal disk writes.
            for opID in Array(activeOperations.keys) {
                activeOperations[opID]?.zeroAndClearAllBuffers()
            }
            dirtyDynamicPersistKeys.removeAll()
            pendingDynamicRenewalFlushTask?.cancel()
            pendingDynamicRenewalFlushTask = nil
            discardPendingConfirmationWindowInternal(reason: "evolution_disabled")
            closeAllPendingDonationSessions()
        }
        if let reauth = reauthTimeoutSeconds {
            let newPolicy = ReauthTimeoutPolicy.fromConfiguredSeconds(reauth)
            self.reauthPolicy = newPolicy
            if newPolicy == .disabled
                || (hasLoadedInitialState && !isReauthTimeoutExpired(at: nowProvider(), monotonicNow: currentMonotonicSeconds())) {
                self.hasCountedCurrentReauthTimeout = false
            }
        }
    }

    /// Returns the explicit periodic-reauthentication policy state (`.uninitialized`, `.disabled`, or `.enabled`).
    func currentReauthPolicy() async -> ReauthTimeoutPolicy {
        reauthPolicy
    }

    func suspendRuntimePolicy() {
        reauthPolicy = .uninitialized
    }

    /// Returns the remaining seconds before manual Touch ID / password reauthentication is required,
    /// `nil` when reauthentication timeout is explicitly disabled, or `0.0` when uninitialized/expired.
    func reauthWindowRemainingSeconds() async -> TimeInterval? {
        ensureLoaded()
        return remainingReauthSeconds(at: nowProvider(), monotonicNow: currentMonotonicSeconds())
    }

    /// Refreshes the manual-authentication watermark (e.g. after verifying the macOS login password in Setup)
    /// without clearing unrelated failure/spoof lockouts.
    @discardableResult
    func recordManualAuthWatermark() async -> Bool {
        ensureLoaded()
        return commitManualAuthWatermark(
            clearFailureLockout: false,
            now: nowProvider(),
            monotonicNow: currentMonotonicSeconds(),
            sessionToken: loginSessionTokenProvider()
        )
    }

    // MARK: - UnlockAdjudicating: State, Escrow & Template Lifecycle

    private func cachedHasEscrowedSecret(forceRefresh: Bool = false) -> Bool {
        if !forceRefresh, let cached = hasEscrowedSecretCached {
            return cached
        }
        let exists = escrowVault.hasSecret()
        hasEscrowedSecretCached = exists
        return exists
    }

    /// Batched readiness snapshot executed in one actor hop and one Keychain check for UI/status consumers.
    func readinessSummary(retryUnavailable: Bool = false) async -> AdjudicatorReadinessSummary {
        ensureLoaded(retryUnavailable: retryUnavailable)
        let now = nowProvider()
        let monoNow = currentMonotonicSeconds()
        let escrowExists = cachedHasEscrowedSecret(forceRefresh: true)
        let evoStatuses = orderedEnrolledUserRoles().map { entry in
            buildEvolutionStatus(for: entry.userID, resolvedRole: entry.role, at: now)
        }
        return AdjudicatorReadinessSummary(
            readinessState: readiness(at: now, monotonicNow: monoNow, recordMetricIfExpired: false),
            enrolledUserCount: staticTemplatesByUserID.count,
            hasEscrowedSecret: escrowExists,
            counters: countersState,
            evolutionStatuses: evoStatuses,
            reauthRemainingSeconds: remainingReauthSeconds(at: now, monotonicNow: monoNow),
            vaultLoadFailure: vaultLoadFailure
        )
    }

    func syncState() async -> AdjudicatorReadinessState {
        ensureLoaded()
        return readiness(at: nowProvider(), monotonicNow: currentMonotonicSeconds(), recordMetricIfExpired: true)
    }

    private func readiness(at now: Date, monotonicNow: TimeInterval?, recordMetricIfExpired: Bool) -> AdjudicatorReadinessState {
        if let reason = effectiveLockoutReason(at: now, monotonicNow: monotonicNow, recordMetricIfExpired: recordMetricIfExpired) {
            return .lockedOut(reason: reason)
        }
        if vaultLoadFailure != nil { return .vaultUnavailable }
        guard !staticTemplatesByUserID.isEmpty else {
            return .noEnrolledTemplate
        }
        guard cachedHasEscrowedSecret() else {
            return .noEscrowedSecret
        }
        guard calibrator != nil else {
            return .disabled
        }
        return .ready(enrolledUserCount: staticTemplatesByUserID.count)
    }

    func counters() async -> AdjudicatorCounters {
        countersState
    }

    func enrolledUserIDs() async -> [UUID] {
        ensureLoaded()
        return orderedEnrolledUserRoles().map(\.userID)
    }

    func storeEscrowedSecret(_ secretData: Data, label: String = "RecognizeMe Unlock Escrow Secret") async throws {
        guard !readOnly else { throw AdjudicatorError.readOnlyMode }
        try escrowVault.storeSecret(secretData, label: label)
        hasEscrowedSecretCached = true
    }

    @discardableResult
    func clearEscrowedSecret() async -> Bool {
        guard !readOnly else { return false }
        do {
            try escrowVault.clearSecret()
        } catch {
            hasEscrowedSecretCached = nil
            auditStorageFailure(event: "escrow_delete_failed", error: error)
            return false
        }
        hasEscrowedSecretCached = false
        return true
    }

    /// Sole non-migration write path for `static` templates (enrollment flow).
    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole = .primary
    ) async throws -> UUID {
        guard !readOnly else { throw AdjudicatorError.readOnlyMode }
        ensureLoaded()
        if let vaultLoadFailure { throw vaultLoadFailure }
        let effectiveRole: EnrolledFaceRole = (staticTemplatesByUserID.isEmpty || (staticTemplatesByUserID.count == 1 && staticTemplatesByUserID[userID] != nil))
            ? .primary
            : faceRole
        let rollbackSnapshot = EnrollmentRollbackSnapshot(
            userID: userID,
            previousStatic: staticTemplatesByUserID[userID],
            previousConfirmed: confirmedDynamicByUserID[userID] ?? [],
            previousInferred: inferredDynamicByUserID[userID] ?? []
        )
        let sealed: SealedIdentityTemplate
        do {
            sealed = try templateVault.aggregateAndSaveTemplate(
                userID: userID, samples: samples, providerID: providerID,
                usedFewerAngles: usedFewerAngles, faceRole: effectiveRole
            )
        } catch {
            reloadAfterVaultMutationFailure(error)
            throw error
        }
        if interruptedTemplateRemoval == userID { interruptedTemplateRemoval = nil }
        lastEnrollmentRollbackSnapshot = rollbackSnapshot
        staticTemplatesByUserID[userID] = sealed
        confirmedDynamicByUserID[userID] = []
        inferredDynamicByUserID[userID] = []
        clearDirtyDynamicPersistKeys(for: userID)
        closePendingDonationSessions(forUserID: userID)
        discardPendingConfirmationWindowInternal(reason: "template_reenrolled")
        return userID
    }

    /// Finalizes a recently persisted enrollment by releasing its in-memory rollback snapshot.
    func commitEnrolledTemplate(userID: UUID) async {
        if lastEnrollmentRollbackSnapshot?.userID == userID {
            lastEnrollmentRollbackSnapshot = nil
        }
    }

    /// Rolls back a freshly persisted enrollment when a required post-enrollment step fails
    /// (e.g., external camera Keychain approval write failure), preventing a silent half-baked
    /// "template saved without camera approval" state.
    func rollbackEnrolledTemplate(userID: UUID) async {
        guard !readOnly else { return }
        ensureLoaded()
        guard let snapshot = lastEnrollmentRollbackSnapshot, snapshot.userID == userID else {
            return
        }
        lastEnrollmentRollbackSnapshot = nil

        if let previousStatic = snapshot.previousStatic {
            do {
                try templateVault.restoreStaticTemplate(previousStatic)
                staticTemplatesByUserID[userID] = previousStatic
                let now = nowProvider()
                if !snapshot.previousConfirmed.isEmpty {
                    try templateVault.saveConfirmedDynamic(snapshot.previousConfirmed, for: userID, updatedAt: now)
                }
                if !snapshot.previousInferred.isEmpty {
                    try templateVault.saveInferredDynamic(snapshot.previousInferred, for: userID, updatedAt: now)
                }
                confirmedDynamicByUserID[userID] = snapshot.previousConfirmed
                inferredDynamicByUserID[userID] = snapshot.previousInferred
                clearDirtyDynamicPersistKeys(for: userID)
                closePendingDonationSessions(forUserID: userID)
                discardPendingConfirmationWindowInternal(reason: "enrollment_rolled_back")
            } catch {
                reloadAfterVaultMutationFailure(error)
            }
        } else {
            await removeEnrolledTemplate(userID: userID)
        }
    }

    @discardableResult
    func removeEnrolledTemplate(userID: UUID) async -> Bool {
        guard !readOnly else { return false }
        ensureLoaded()
        // An unreadable vault cannot authorize a new deletion. Only the same explicit
        // operation may finish removing artifacts left by an interrupted deletion.
        guard vaultLoadFailure == nil || interruptedTemplateRemoval == userID else { return false }
        do {
            try templateVault.deleteTemplate(userID: userID)
        } catch {
            interruptedTemplateRemoval = userID
            reloadAfterVaultMutationFailure(error)
            return false
        }
        if interruptedTemplateRemoval == userID { interruptedTemplateRemoval = nil }
        if lastEnrollmentRollbackSnapshot?.userID == userID {
            lastEnrollmentRollbackSnapshot = nil
        }
        staticTemplatesByUserID.removeValue(forKey: userID)
        confirmedDynamicByUserID.removeValue(forKey: userID)
        inferredDynamicByUserID.removeValue(forKey: userID)
        clearDirtyDynamicPersistKeys(for: userID)
        closePendingDonationSessions(forUserID: userID)
        discardPendingConfirmationWindowInternal(reason: "template_removed")
        if vaultLoadFailure != nil { loadVaultTemplates() }
        activeOperations.removeAll()
        return true
    }

    @discardableResult
    func resetLockoutAfterPasscodeAuth() async -> Bool {
        ensureLoaded()
        if lockoutReadFailed { loadLockoutState() }
        return commitManualAuthWatermark(
            clearFailureLockout: true,
            now: nowProvider(),
            monotonicNow: currentMonotonicSeconds(),
            sessionToken: loginSessionTokenProvider()
        )
    }

    /// Removes the persisted Keychain lockout entry during app uninstall cleanup.
    @discardableResult
    func clearPersistedLockoutState() async -> Bool {
        guard !readOnly else { return false }
        do {
            try lockoutStore.clear()
        } catch {
            auditStorageFailure(event: "lockout_delete_failed", error: error)
            return false
        }
        lockoutReason = nil
        consecutiveFailures = 0
        lastManualAuthAnchor = nil
        loginSessionToken = nil
        hasCountedCurrentReauthTimeout = false
        return true
    }

    // MARK: - Lock Session Lifecycle

    func beginLockSession(sessionID: UUID) async {
        ensureLoaded()
        if currentLockSessionID != sessionID {
            discardPendingConfirmationWindowInternal(reason: "new_lock_session_started")
            currentLockSessionID = sessionID
            donationsInCurrentLockSession = 0
        }
    }

    // MARK: - UnlockAdjudicating: Per-Frame Evaluation & Final Independent Verdict

    func beginAuthenticationOperation(operationID: UUID) async throws {
        guard !readOnly else { throw AdjudicatorError.readOnlyMode }
        ensureLoaded()
        let now = nowProvider()
        let monoNow = currentMonotonicSeconds()
        if let reason = effectiveLockoutReason(at: now, monotonicNow: monoNow, recordMetricIfExpired: true) {
            throw AdjudicatorError.lockedOut(reason)
        }
        if let vaultLoadFailure { throw vaultLoadFailure }
        guard calibrator != nil else {
            throw AdjudicatorError.calibrationLUTMissing
        }
        guard !staticTemplatesByUserID.isEmpty else {
            throw AdjudicatorError.noEnrolledTemplates
        }
        guard activeOperations[operationID] == nil else {
            throw AdjudicatorError.operationAlreadyExists
        }

        var op = InFlightOperation(operationID: operationID, startedAt: now)
        if evolutionPolicy.evolutionEnabled {
            // Open RAM-only update window at attempt start (`startUpdateSession` pattern):
            // buffer qualified frames first, filter per-frame, commit ONLY on authenticated confirmation.
            op.updateWindow = OperationUpdateWindow(operationID: operationID, openedAt: now)
            emitEvolutionAudit(
                event: "update_window_opened",
                userID: nil,
                operationID: operationID,
                category: "confirmation",
                count: 0,
                bucket: nil,
                detail: "op=\(operationID.uuidString.prefix(8)) windowSec=\(Int(evolutionPolicy.confirmationWindowSeconds))"
            )
        }
        activeOperations[operationID] = op
    }

    func invalidateActiveUpdateWindow(operationID: UUID, reason: String) async {
        guard var op = activeOperations[operationID] else { return }
        op.hadMultipleFaces = true
        if var window = op.updateWindow {
            window.zeroAndClearCandidates()
            window.isInvalidated = true
            window.invalidationReason = reason
            op.updateWindow = window
        }
        activeOperations[operationID] = op
        discardPendingConfirmationWindowInternal(reason: reason)
    }

    func submitProbeFrame(_ frame: AdjudicationProbeFrame) async throws -> AdjudicationFrameResponse {
        guard frame.embedding.count == FacePrintOutput.embeddingDimension else {
            throw AdjudicatorError.invalidEmbeddingDimension
        }
        guard var op = activeOperations[frame.operationID] else {
            throw AdjudicatorError.operationNotFound
        }
        guard let activeCalibrator = calibrator else {
            throw AdjudicatorError.calibrationLUTMissing
        }

        let now = nowProvider()
        let (probeUnit, _) = FacePrintVectorMath.l2Normalize(frame.embedding)

        // Single-person gate: any frame with `detectedFaceCount != 1` (e.g., 2+ faces) immediately
        // invalidates the ENTIRE active update window (and any pending confirmation window from this lock session).
        if frame.detectedFaceCount != 1 {
            op.hadMultipleFaces = true
            if var window = op.updateWindow {
                window.zeroAndClearCandidates()
                window.isInvalidated = true
                window.invalidationReason = "multiple_faces_detected(count=\(frame.detectedFaceCount))"
                op.updateWindow = window
            }
            discardPendingConfirmationWindowInternal(reason: "multiple_faces_detected")
        }

        // Parallel matching: compare probe against `static` (bucket prototypes + global centroid) AND
        // every non-expired dynamic observation in the matching pose bucket (`confirmedDynamic` + `inferredDynamic`).
        // IdentityFilter / ProbabilityCalibrator / Dual-Verdict decision boundaries remain completely unchanged.
        var frameBestUserID: UUID? = nil
        var frameBestSim: Float = -Float.greatestFiniteMagnitude
        var frameBestSource: MatchedReferenceSource = .staticTemplate

        for userID in staticTemplatesByUserID.keys {
            let match = computeUserSimilarity(
                probeUnitEmbedding: probeUnit,
                probePose: frame.poseDirection,
                userID: userID,
                now: now
            )
            op.perUserRawSimilarities[userID, default: []].append(match.bestSimilarity)
            op.perUserWinningSources[userID, default: []].append(match.winningSource)
            op.perUserStaticOrConfirmedSimilarities[userID, default: []].append(match.bestStaticOrConfirmedSimilarity)

            if match.bestSimilarity > frameBestSim {
                frameBestSim = match.bestSimilarity
                frameBestUserID = userID
                frameBestSource = match.winningSource
            }
        }

        op.rawQualityScores.append(frame.rawQualityScore)
        op.framesEvaluated += 1
        if !frame.antiSpoofingFramePassed {
            op.antiSpoofAllFramesPassed = false
        }

        let perFrameLive = frame.antiSpoofingFramePassed && (frame.perFrameLivenessPassed ?? true)
        let perOpBufferCap = max(
            evolutionPolicy.maxConfirmationDownSelectCount,
            evolutionPolicy.maxBufferedConfirmationFrames
        )

        // Confirmation path per-frame buffering filter gate (RAM-only, zero disk persistence):
        //   1. Anti-spoof live passed on this frame
        //   2. Single person only (`detectedFaceCount == 1`; 2+ faces already invalidated entire window above)
        //   3. FacePrint confidence & frame capture quality pass existing pipeline gates
        //   4. Pose within V4 bucket envelope (`!isExtremePose` and valid `poseDirection`)
        //   5. Score band: `[grayZoneLowerBoundCosine, unlockThreshold)` (`[0.35, 0.518)`):
        //      - `>= unlockThreshold`: discard (`scoreAboveUnlockThreshold` — already unlockable, skip learning)
        //      - `< grayZoneLowerBoundCosine`: discard (too far — prevents mislabeling and poisoning)
        if var window = op.updateWindow, !window.isInvalidated {
            if !perFrameLive {
                window.discardedPerFrameLivenessCount += 1
            } else if frame.isExtremePose
                        || frame.poseDirection == nil
                        || frame.rawQualityScore < evolutionPolicy.minRawQualityScore
                        || (frame.detectionConfidence ?? -1.0) < evolutionPolicy.minDetectionConfidence
                        || (frame.captureQuality ?? -1.0) < evolutionPolicy.minCaptureQuality {
                window.discardedQualityOrPoseCount += 1
            } else if let bestUserID = frameBestUserID,
                      let pose = frame.poseDirection,
                      let detConf = frame.detectionConfidence,
                      let capQuality = frame.captureQuality {
                let unlockThreshold = activeCalibrator.document.tierThresholds.certainMinCosine
                let grayZoneLower = evolutionPolicy.grayZoneLowerBoundCosine
                if frameBestSim >= unlockThreshold {
                    window.discardedAboveUnlockCount += 1
                } else if frameBestSim < grayZoneLower {
                    window.discardedBelowGrayZoneCount += 1
                } else {
                    Self.appendBounded(
                        BufferedCandidateFrame(
                            targetUserID: bestUserID,
                            poseDirection: pose,
                            unitEmbedding: probeUnit,
                            rawQualityScore: frame.rawQualityScore,
                            detectionConfidence: detConf,
                            captureQuality: capQuality,
                            bestRawSimilarity: frameBestSim,
                            winningSource: frameBestSource,
                            frameIndex: frame.frameIndex,
                            antiSpoofingFramePassed: frame.antiSpoofingFramePassed,
                            perFrameLivenessPassed: perFrameLive,
                            isExtremePose: frame.isExtremePose,
                            detectedFaceCount: frame.detectedFaceCount
                        ),
                        to: &window.candidates,
                        maxCount: perOpBufferCap
                    )
                }
            }
            op.updateWindow = window
        }

        // External camera sources disable automatic post-unlock `inferredDynamic` donations
        // while keeping `confirmedDynamic` manual-unlock confirmation active.
        if !frame.cameraSource.allowsInferredDynamicEvolution {
            op.allowsInferredDynamicDonation = false
            for idx in op.donationFrames.indices {
                op.donationFrames[idx].zeroOutEmbedding()
            }
            op.donationFrames.removeAll(keepingCapacity: false)
        }

        // Donation path ephemeral frame capture (only when master evolution switch is enabled
        // and the camera source allows automatic `inferredDynamic` donations).
        if evolutionPolicy.evolutionEnabled,
           op.allowsInferredDynamicDonation,
           let bestUserID = frameBestUserID,
           let pose = frame.poseDirection,
           let detConf = frame.detectionConfidence,
           let capQuality = frame.captureQuality {
            Self.appendBounded(
                BufferedCandidateFrame(
                    targetUserID: bestUserID,
                    poseDirection: pose,
                    unitEmbedding: probeUnit,
                    rawQualityScore: frame.rawQualityScore,
                    detectionConfidence: detConf,
                    captureQuality: capQuality,
                    bestRawSimilarity: frameBestSim,
                    winningSource: frameBestSource,
                    frameIndex: frame.frameIndex,
                    antiSpoofingFramePassed: frame.antiSpoofingFramePassed,
                    perFrameLivenessPassed: perFrameLive,
                    isExtremePose: frame.isExtremePose,
                    detectedFaceCount: frame.detectedFaceCount
                ),
                to: &op.donationFrames,
                maxCount: perOpBufferCap
            )
        }

        // Aggregate per-user raw similarities across frames evaluated so far (mean over quorum frames).
        var aggregatedCandidates: [(userID: UUID, rawSimilarity: Float)] = []
        aggregatedCandidates.reserveCapacity(op.perUserRawSimilarities.count)
        for (userID, sims) in op.perUserRawSimilarities where !sims.isEmpty {
            let meanSim = sims.reduce(Float(0), +) / Float(sims.count)
            aggregatedCandidates.append((userID: userID, rawSimilarity: meanSim))
        }

        // Map internally via LUT -> STRICTLY 5-tier discrete `UserIdentityConfidence`.
        // Calibrated floating-point probability NEVER leaves this scope!
        let (matchedID, discreteTier) = activeCalibrator.classifyDiscreteConfidence(
            candidateRawSimilarities: aggregatedCandidates,
            enforceMultiUserAmbiguityMargin: false
        )

        op.lastMatchedUserID = matchedID
        op.lastDiscreteConfidence = discreteTier
        activeOperations[frame.operationID] = op

        let quorumRequired = max(1, activeCalibrator.document.quorumFrames)
        let quorumReached = op.framesEvaluated >= quorumRequired

        return AdjudicationFrameResponse(
            operationID: frame.operationID,
            matchedUserID: matchedID,
            discreteConfidence: discreteTier,
            rawQualityScore: frame.rawQualityScore,
            framesEvaluated: op.framesEvaluated,
            quorumFramesRequired: quorumRequired,
            quorumReached: quorumReached
        )
    }

    func finalizeOperation(
        operationID: UUID,
        antiSpoofingVerified: Bool,
        spoofSuspected: Bool
    ) async -> Result<OperationOutcome, OutcomeUnavailable> {
        guard var op = activeOperations.removeValue(forKey: operationID) else {
            if let existing = recordedOutcomes[operationID] {
                return .success(existing)
            }
            return .failure(.notRecorded)
        }
        defer {
            // Ensure any unconsumed RAM embeddings from this operation are always zeroed before exit.
            op.zeroAndClearAllBuffers()
        }

        guard let activeCalibrator = calibrator else {
            emitConfirmationDiscardedIfOpen(window: op.updateWindow, operationID: operationID, reason: "calibrator_missing")
            let outcome: OperationOutcome = .unlockBlocked(reason: .vaultError)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        let now = nowProvider()
        let monoNow = currentMonotonicSeconds()

        // 1. Check lockout state first (explicit lockouts + policy readiness + optional reauth timeout).
        if effectiveLockoutReason(at: now, monotonicNow: monoNow, recordMetricIfExpired: true) != nil {
            emitConfirmationDiscardedIfOpen(window: op.updateWindow, operationID: operationID, reason: "locked_out")
            let outcome: OperationOutcome = .unlockBlocked(reason: .lockedOut)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 2. Check anti-spoofing gate:
        //    ANY anti-spoof failure invalidates the ENTIRE confirmation update window (and any pending
        //    confirmation buffer in this lock session) so spoof frames can NEVER be learned.
        if spoofSuspected || !op.antiSpoofAllFramesPassed {
            discardPendingConfirmationWindowInternal(reason: "anti_spoof_failed")
            emitConfirmationDiscardedIfOpen(window: op.updateWindow, operationID: operationID, reason: "anti_spoof_spoof_suspected")

            consecutiveFailures += 1
            countersState.totalNoMatch += 1
            let change: LockoutStateChange
            if consecutiveFailures >= maxConsecutiveFailures {
                countersState.lockoutSpoofSuspected += 1
                change = (lockoutReason == .spoofSuspected) ? .alreadyEngaged : .engaged
                lockoutReason = .spoofSuspected
            } else {
                change = .unchanged
            }
            persistLockoutState(failures: consecutiveFailures, reason: lockoutReason)
            let outcome: OperationOutcome = .spoofSuspected(lockoutChange: change)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }
        guard antiSpoofingVerified else {
            discardPendingConfirmationWindowInternal(reason: "anti_spoof_unverified")
            emitConfirmationDiscardedIfOpen(window: op.updateWindow, operationID: operationID, reason: "anti_spoof_unverified")
            let outcome: OperationOutcome = .unlockBlocked(reason: .lowAssurance)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 3. Require quorum completion and minimum mean raw quality parity with `IdentityMatcher`.
        let quorumRequired = max(1, activeCalibrator.document.quorumFrames)
        let meanQuality: Float = op.rawQualityScores.isEmpty
            ? 0.0
            : (op.rawQualityScores.reduce(Float(0), +) / Float(op.rawQualityScores.count))
        guard op.framesEvaluated >= quorumRequired, meanQuality >= minRawQualityScore else {
            emitConfirmationDiscardedIfOpen(window: op.updateWindow, operationID: operationID, reason: "low_assurance")
            let outcome: OperationOutcome = .unlockBlocked(reason: .lowAssurance)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 4. Require discrete `.certain` tier + valid enrolled userID.
        guard op.lastDiscreteConfidence.meetsUnlockConfidenceBar,
              let matchedUserID = op.lastMatchedUserID else {
            // Identity mismatch (`.noMatch`) with anti-spoofing verified -> hand off valid gray-zone
            // candidates from RAM update window into the 30 s confirmation buffer (still RAM-only!).
            if evolutionPolicy.evolutionEnabled, var window = op.updateWindow {
                op.updateWindow = nil
                if window.isInvalidated || op.hadMultipleFaces {
                    let count = window.candidates.count
                    let reason = window.invalidationReason ?? "multiple_faces_detected"
                    window.zeroAndClearCandidates()
                    discardPendingConfirmationWindowInternal(reason: reason)
                    emitEvolutionAudit(
                        event: "confirmation_discarded",
                        userID: nil,
                        operationID: operationID,
                        category: "confirmation",
                        count: count,
                        bucket: nil,
                        detail: "reason=\(reason)"
                    )
                } else if !window.candidates.isEmpty {
                    let promoted = window.candidates
                    window.candidates.removeAll(keepingCapacity: false)
                    armOrExtendPendingConfirmationWindow(
                        operationID: operationID,
                        openedAt: window.openedAt,
                        now: now,
                        newCandidates: promoted
                    )
                } else {
                    emitConfirmationDiscardedIfOpen(
                        window: window,
                        operationID: operationID,
                        reason: "no_qualified_candidates(aboveUnlock=\(window.discardedAboveUnlockCount),belowGrayZone=\(window.discardedBelowGrayZoneCount),qualityOrPose=\(window.discardedQualityOrPoseCount),liveness=\(window.discardedPerFrameLivenessCount))"
                    )
                }
            }

            consecutiveFailures += 1
            countersState.totalNoMatch += 1
            let change: LockoutStateChange
            if consecutiveFailures >= maxConsecutiveFailures {
                countersState.lockoutConsecutiveFailures += 1
                change = (lockoutReason == .consecutiveFailures) ? .alreadyEngaged : .engaged
                lockoutReason = .consecutiveFailures
            } else {
                change = .unchanged
            }
            persistLockoutState(failures: consecutiveFailures, reason: lockoutReason)
            let outcome: OperationOutcome = .noMatch(lockoutChange: change)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 5. Require configured escrow secret inside the Adjudication Keychain vault.
        guard cachedHasEscrowedSecret() else {
            emitConfirmationDiscardedIfOpen(
                window: op.updateWindow,
                operationID: operationID,
                userID: matchedUserID,
                reason: "no_escrow_secret"
            )
            let outcome: OperationOutcome = .unlockBlocked(reason: .noSecret)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 6. Require valid monotonic timestamp before issuing an authorization receipt (fail-closed even when reauth is disabled).
        guard let monoNow else {
            emitConfirmationDiscardedIfOpen(
                window: op.updateWindow,
                operationID: operationID,
                userID: matchedUserID,
                reason: "monotonic_clock_unavailable"
            )
            let outcome: OperationOutcome = .unlockBlocked(reason: .vaultError)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 7. All independent Adjudicator gates passed -> issue opaque authorization receipt.
        //    Face unlock intentionally does NOT refresh `lastManualAuthAnchor` (only Touch ID / password auth does).
        if consecutiveFailures != 0 || lockoutReason != nil {
            guard persistLockoutState(failures: 0, reason: nil) else {
                let outcome: OperationOutcome = .unlockBlocked(reason: .vaultError)
                recordOutcome(outcome, for: operationID)
                return .success(outcome)
            }
            consecutiveFailures = 0
            lockoutReason = nil
        }
        countersState.totalUnlocked += 1
        let receipt = UnlockAuthorizationReceipt(
            receiptID: UUID(),
            operationID: operationID,
            userID: matchedUserID,
            issuedAt: now,
            issuedAtMonotonicSeconds: monoNow,
            escrowKeyTag: escrowVault.escrowKeyTag
        )
        let outcome: OperationOutcome = .unlocked(receipt: receipt, matcherAgreed: true)
        recordOutcome(outcome, for: operationID)

        // Face unlock succeeded -> discard any pending confirmation buffer (face unlock is NOT manual confirmation!).
        discardPendingConfirmationWindowInternal(reason: "face_unlock_succeeded")

        // Determine winning reference provenance across the matched user's quorum frames.
        let winningSummary = resolveSessionWinningReference(
            for: matchedUserID,
            operation: op,
            unlockThreshold: activeCalibrator.document.tierThresholds.certainMinCosine
        )

        // Hit renewal: if a dynamic observation served as the winning reference, extend its TTL by `+TTL/2`
        // capped strictly at `createdAt + 90d` (only when master evolution switch is enabled).
        // External camera sources never write/renew `inferredDynamic`.
        if evolutionPolicy.evolutionEnabled {
            applyHitRenewalIfDynamicWinner(
                userID: matchedUserID,
                winningSource: winningSummary.winningSource,
                allowsInferredDynamicWrite: op.allowsInferredDynamicDonation,
                now: now
            )
        }

        // 7. Arm async donation payload strictly for `.certain` + anti-spoof-verified unlocks from
        //    camera sources permitted to write `inferredDynamic` when evolution is enabled.
        if !op.allowsInferredDynamicDonation {
            disallowedInferredDonationOperations.insert(operationID)
        } else if evolutionPolicy.evolutionEnabled
            && op.lastDiscreteConfidence == .certain
            && antiSpoofingVerified
            && op.antiSpoofAllFramesPassed {
            let movedFrames = op.donationFrames
            op.donationFrames.removeAll(keepingCapacity: false)
            armPendingDonationSession(
                operationID: operationID,
                receiptID: receipt.receiptID,
                lockSessionID: currentLockSessionID,
                userID: matchedUserID,
                openedAt: now,
                confidence: op.lastDiscreteConfidence,
                antiSpoofPassed: true,
                hadMultipleFaces: op.hadMultipleFaces,
                winningSource: winningSummary.winningSource,
                requiredInferredBoost: winningSummary.requiredInferredBoost,
                frames: movedFrames
            )
        }

        return .success(outcome)
    }

    func lookUpOutcome(operationID: UUID) async -> Result<OperationOutcome, OutcomeUnavailable> {
        if let outcome = recordedOutcomes[operationID] {
            return .success(outcome)
        }
        if activeOperations[operationID] != nil {
            return .failure(.inFlight)
        }
        return .failure(.notRecorded)
    }

    func cancelOperation(operationID: UUID) async {
        guard var op = activeOperations.removeValue(forKey: operationID) else { return }
        emitConfirmationDiscardedIfOpen(window: op.updateWindow, operationID: operationID, reason: "operation_cancelled")
        op.zeroAndClearAllBuffers()
    }

    /// Records a verdict disagreement metric when `DualVerdictCoordinator` observes a mismatch.
    func recordVerdictDisagreement() async {
        countersState.totalVerdictDisagreements += 1
    }

    // MARK: - Confirmation Path Commit (`confirmedDynamic`, Authenticated Manual Unlock Only)

    /// Commits at most `N = 3` down-selected candidates from the active confirmation RAM buffer into
    /// `confirmedDynamic` when the user unlocks the SAME lock session manually (password / Touch ID)
    /// within `confirmationWindowSeconds` (30 s).
    ///
    /// RecognizeMe's own face-unlock password injection MUST NEVER call this method.
    func confirmPendingUpdateWindow() async -> ConfirmationCommitOutcome {
        guard !readOnly else { return .discarded(reason: "read_only_mode") }
        ensureLoaded()

        guard var pending = takePendingConfirmationWindow() else {
            return .noPendingWindow
        }
        defer {
            pending.zeroAndDestroy()
        }

        guard evolutionPolicy.evolutionEnabled else {
            emitEvolutionAudit(
                event: "confirmation_discarded",
                userID: nil,
                operationID: pending.lastOperationID,
                category: "confirmation",
                count: pending.candidates.count,
                bucket: nil,
                detail: "reason=evolution_disabled"
            )
            return .discarded(reason: "evolution_disabled")
        }

        guard pending.lockSessionID == currentLockSessionID else {
            emitEvolutionAudit(
                event: "confirmation_discarded",
                userID: nil,
                operationID: pending.lastOperationID,
                category: "confirmation",
                count: pending.candidates.count,
                bucket: nil,
                detail: "reason=lock_session_mismatch"
            )
            return .discarded(reason: "lock_session_mismatch")
        }

        let now = nowProvider()
        guard let monoNow = currentMonotonicSeconds(),
              monoNow >= pending.openedAtMonotonic,
              monoNow <= pending.expiresAtMonotonic else {
            emitEvolutionAudit(
                event: "confirmation_discarded",
                userID: nil,
                operationID: pending.lastOperationID,
                category: "confirmation",
                count: pending.candidates.count,
                bucket: nil,
                detail: "reason=confirmation_window_expired"
            )
            return .discarded(reason: "confirmation_window_expired")
        }

        guard !pending.candidates.isEmpty else {
            emitEvolutionAudit(
                event: "confirmation_discarded",
                userID: nil,
                operationID: pending.lastOperationID,
                category: "confirmation",
                count: 0,
                bucket: nil,
                detail: "reason=empty_buffer"
            )
            return .discarded(reason: "empty_buffer")
        }

        // Resolve target userID (the enrolled face with highest gray-zone similarity among candidates).
        // When both Primary and Alternate faces are enrolled and both produced gray-zone candidates
        // with nearly tied peak similarity, conservatively discard rather than risking cross-slot attribution.
        var peakSimByUser: [UUID: (sim: Float, quality: Double)] = [:]
        for candidate in pending.candidates {
            if let existing = peakSimByUser[candidate.targetUserID] {
                if candidate.bestRawSimilarity > existing.sim + 1e-5
                    || (abs(candidate.bestRawSimilarity - existing.sim) <= 1e-5 && candidate.combinedQualityScore > existing.quality) {
                    peakSimByUser[candidate.targetUserID] = (candidate.bestRawSimilarity, candidate.combinedQualityScore)
                }
            } else {
                peakSimByUser[candidate.targetUserID] = (candidate.bestRawSimilarity, candidate.combinedQualityScore)
            }
        }
        let rankedUsers = peakSimByUser.sorted { lhs, rhs in
            if abs(lhs.value.sim - rhs.value.sim) > 1e-5 {
                return lhs.value.sim > rhs.value.sim
            }
            if abs(lhs.value.quality - rhs.value.quality) > 1e-6 {
                return lhs.value.quality > rhs.value.quality
            }
            return lhs.key.uuidString < rhs.key.uuidString
        }
        guard let topUser = rankedUsers.first else {
            return .discarded(reason: "empty_buffer")
        }
        if rankedUsers.count >= 2 {
            let margin = topUser.value.sim - rankedUsers[1].value.sim
            if margin < TemplateEvolutionPolicy.dualUserConfirmationAmbiguityMargin {
                emitEvolutionAudit(
                    event: "confirmation_discarded",
                    userID: nil,
                    operationID: pending.lastOperationID,
                    category: "confirmation",
                    count: pending.candidates.count,
                    bucket: nil,
                    detail: "reason=ambiguous_multi_user_confirmation"
                )
                return .discarded(reason: "ambiguous_multi_user_confirmation")
            }
        }
        let targetUserID = topUser.key
        guard staticTemplatesByUserID[targetUserID] != nil else {
            emitEvolutionAudit(
                event: "confirmation_discarded",
                userID: targetUserID,
                operationID: pending.lastOperationID,
                category: "confirmation",
                count: pending.candidates.count,
                bucket: nil,
                detail: "reason=static_template_missing"
            )
            return .discarded(reason: "static_template_missing")
        }

        let userCandidates = pending.candidates.filter { $0.targetUserID == targetUserID }
        let downSelectLimit = max(1, evolutionPolicy.maxConfirmationDownSelectCount)
        let selected = Self.downSelectDiverseCandidates(userCandidates, maxCount: downSelectLimit)
        guard !selected.isEmpty else {
            return .discarded(reason: "down_selection_empty")
        }

        let expiresAt = now.addingTimeInterval(evolutionPolicy.confirmedDynamicTTLSeconds)
        let newObservations: [DynamicFaceObservation] = selected.map { candidate in
            DynamicFaceObservation(
                id: UUID(),
                embedding: candidate.unitEmbedding,
                source: .confirmedDynamic,
                poseDirection: candidate.poseDirection,
                facePrintConfidence: candidate.rawQualityScore,
                frameQualityScore: candidate.captureQuality,
                detectionConfidence: candidate.detectionConfidence,
                createdAt: now,
                expiresAt: expiresAt,
                lastMatchedAt: nil,
                hitCount: 0
            )
        }

        do {
            try enforceGovernanceAndPersist(
                for: targetUserID,
                now: now,
                operationID: pending.lastOperationID,
                appendingConfirmed: newObservations,
                forcePersistConfirmed: true,
                forcePersistInferred: false
            )
        } catch {
            emitEvolutionAudit(
                event: "confirmation_discarded",
                userID: targetUserID,
                operationID: pending.lastOperationID,
                category: "confirmation",
                count: newObservations.count,
                bucket: nil,
                detail: "reason=vault_persist_failed"
            )
            return .discarded(reason: "vault_persist_failed")
        }

        let buckets = selected.map(\.poseDirection)
        let status = buildEvolutionStatus(for: targetUserID, at: now)
        emitEvolutionAudit(
            event: "confirmation_committed",
            userID: targetUserID,
            operationID: pending.lastOperationID,
            category: DynamicObservationSource.confirmedDynamic.rawValue,
            count: newObservations.count,
            bucket: buckets.first,
            detail: "n=\(newObservations.count) buffered=\(userCandidates.count) confirmed=\(status.confirmedDynamicCount) inferred=\(status.inferredDynamicCount) buckets=\(buckets.map(\.shortLabel).joined(separator: ","))"
        )

        return .committed(
            userID: targetUserID,
            status: status,
            committedCount: newObservations.count,
            buckets: buckets
        )
    }

    func discardPendingConfirmationWindow(reason: String) async {
        discardPendingConfirmationWindowInternal(reason: reason)
    }

    // MARK: - Donation Path Commit (`inferredDynamic`, `.certain` Unlock Success)

    /// Donates at most 1 winning high-quality frame into `inferredDynamic` after a `.certain` face unlock.
    ///
    /// Gates:
    ///   1. Master evolution switch enabled (`evolutionPolicy.evolutionEnabled == true`)
    ///   2. Dual-Verdict agreed AND Adjudicator recorded `.unlocked` with matching `receipt`
    ///   3. Strictly `.certain` discrete confidence tier
    ///   4. Anti-spoofing live verified across session and winning frame
    ///   5. Single-person + quality + pose gates identical to Confirmation Path
    ///   6. Anti-wandering invariant: winning reference ∈ `{static, confirmedDynamic}` (NEVER `inferredDynamic`!)
    ///   7. Session throttle: at most 1 donation per unlock session
    func commitTemplateEvolutionUpdate(
        operationID: UUID,
        receipt: UnlockAuthorizationReceipt,
        dualVerdictAgreed: Bool,
        discreteConfidence: UserIdentityConfidence,
        antiSpoofingVerified: Bool
    ) async -> TemplateEvolutionCommitOutcome {
        guard !readOnly else { return .skipped(reason: "read_only_mode") }
        ensureLoaded()

        if disallowedInferredDonationOperations.remove(operationID) != nil {
            return .skipped(reason: "external_camera_source")
        }

        guard var pending = takePendingDonationSession(operationID: operationID) else {
            return .skipped(reason: "donation_window_missing_or_expired")
        }
        defer {
            pending.zeroAndDestroy()
        }

        guard evolutionPolicy.evolutionEnabled else {
            return .skipped(reason: "evolution_disabled")
        }

        let userID = pending.userID
        guard staticTemplatesByUserID[userID] != nil else {
            return .skipped(reason: "static_template_missing")
        }

        let now = nowProvider()
        guard let monoNow = currentMonotonicSeconds(),
              monoNow >= pending.openedAtMonotonic,
              monoNow <= pending.expiresAtMonotonic else {
            return .skipped(reason: "donation_window_expired")
        }

        // Gate 1: Dual-Verdict agreement + matching recorded Adjudicator `.unlocked` receipt
        guard dualVerdictAgreed,
              case .unlocked(let recordedReceipt, _) = recordedOutcomes[operationID],
              recordedReceipt.receiptID == receipt.receiptID,
              recordedReceipt.userID == userID,
              pending.receiptID == receipt.receiptID else {
            return .skipped(reason: "dual_verdict_not_agreed")
        }

        // Gate 2: Strictly highest discrete confidence tier (`.certain`)
        guard discreteConfidence == .certain && pending.adjudicatorConfidence == .certain else {
            return .skipped(reason: "confidence_below_certain")
        }

        // Gate 3: Anti-spoofing verified across session and all frames
        guard antiSpoofingVerified && pending.antiSpoofAllFramesPassed else {
            return .skipped(reason: "anti_spoof_not_verified")
        }

        // Gate 4: Single-person guard
        guard !pending.hadMultipleFaces else {
            return .skipped(reason: "multiple_faces_detected")
        }

        // Gate 5: Anti-wandering invariant — `inferredDynamic` MUST NEVER serve as winning reference for donation.
        guard pending.sessionWinningSource.isEligibleForDonationReference && !pending.requiredInferredBoost else {
            return .skipped(reason: "winning_reference_inferred_dynamic")
        }

        // Gate 6: Per-unlock-session throttle (`<= 1` donation per unlock session)
        let maxPerSession = max(1, evolutionPolicy.maxDonationsPerUnlockSession)
        if pending.lockSessionID == currentLockSessionID && donationsInCurrentLockSession >= maxPerSession {
            return .skipped(reason: "donation_session_throttle")
        }

        // Gate 7: Winning frame quality, live PAD, single-person, pose, and non-inferred winning source
        let qualifiedFrames = pending.frames.filter { frame in
            frame.targetUserID == userID
                && frame.antiSpoofingFramePassed
                && frame.perFrameLivenessPassed
                && frame.detectedFaceCount == 1
                && !frame.isExtremePose
                && frame.rawQualityScore >= evolutionPolicy.minRawQualityScore
                && frame.detectionConfidence >= evolutionPolicy.minDetectionConfidence
                && frame.captureQuality >= evolutionPolicy.minCaptureQuality
                && frame.winningSource.isEligibleForDonationReference
        }

        guard let winningFrame = qualifiedFrames.max(by: { lhs, rhs in
            if abs(lhs.bestRawSimilarity - rhs.bestRawSimilarity) > 1e-5 {
                return lhs.bestRawSimilarity < rhs.bestRawSimilarity
            }
            return lhs.combinedQualityScore < rhs.combinedQualityScore
        }) else {
            return .skipped(reason: "no_qualified_donation_frame")
        }

        let observation = DynamicFaceObservation(
            id: UUID(),
            embedding: winningFrame.unitEmbedding,
            source: .inferredDynamic,
            poseDirection: winningFrame.poseDirection,
            facePrintConfidence: winningFrame.rawQualityScore,
            frameQualityScore: winningFrame.captureQuality,
            detectionConfidence: winningFrame.detectionConfidence,
            createdAt: now,
            expiresAt: now.addingTimeInterval(evolutionPolicy.inferredDynamicTTLSeconds),
            lastMatchedAt: nil,
            hitCount: 0
        )

        do {
            try enforceGovernanceAndPersist(
                for: userID,
                now: now,
                operationID: operationID,
                appendingInferred: [observation],
                forcePersistConfirmed: false,
                forcePersistInferred: true
            )
        } catch {
            return .skipped(reason: "vault_persist_failed")
        }

        if pending.lockSessionID == currentLockSessionID {
            donationsInCurrentLockSession += 1
        }

        let status = buildEvolutionStatus(for: userID, at: now)
        emitEvolutionAudit(
            event: "donation_added",
            userID: userID,
            operationID: operationID,
            category: DynamicObservationSource.inferredDynamic.rawValue,
            count: 1,
            bucket: observation.poseDirection,
            detail: "bucket=\(observation.poseDirection.shortLabel) confirmed=\(status.confirmedDynamicCount) inferred=\(status.inferredDynamicCount)"
        )

        return .donated(
            status: status,
            bucket: observation.poseDirection,
            observationID: observation.id
        )
    }

    // MARK: - Governance: Status, TTL Cleaner & `resetDynamic`

    func templateEvolutionStatuses() async -> [TemplateEvolutionStatus] {
        ensureLoaded()
        let now = nowProvider()
        return orderedEnrolledUserRoles().map { entry in
            buildEvolutionStatus(for: entry.userID, resolvedRole: entry.role, at: now)
        }
    }

    /// One-click dynamic reset: wipes all `confirmedDynamic` and `inferredDynamic` observations for `userID`
    /// while NEVER touching `static`.
    func resetDynamicObservations(userID: UUID) async throws -> TemplateEvolutionStatus {
        guard !readOnly else { throw AdjudicatorError.readOnlyMode }
        ensureLoaded()
        guard staticTemplatesByUserID[userID] != nil else {
            throw TemplateVaultError.templateNotFound
        }

        let removedConfirmed = confirmedDynamicByUserID[userID]?.count ?? 0
        let removedInferred = inferredDynamicByUserID[userID]?.count ?? 0

        do {
            try templateVault.resetDynamic(userID: userID)
        } catch {
            reloadAfterVaultMutationFailure(error)
            throw error
        }
        activeOperations.removeAll()
        confirmedDynamicByUserID[userID] = []
        inferredDynamicByUserID[userID] = []
        clearDirtyDynamicPersistKeys(for: userID)
        closePendingDonationSessions(forUserID: userID)
        discardPendingConfirmationWindowInternal(reason: "dynamic_reset")

        emitEvolutionAudit(
            event: "dynamic_reset",
            userID: userID,
            operationID: nil,
            category: "all_dynamic",
            count: removedConfirmed + removedInferred,
            bucket: nil,
            detail: "removedConfirmed=\(removedConfirmed) removedInferred=\(removedInferred) staticUntouched=true"
        )

        return buildEvolutionStatus(for: userID, at: nowProvider())
    }

    /// Removes all expired dynamic observations (`now >= expiresAt`) across every enrolled user.
    /// Invoked on agent startup, on the daily periodic cleanup sweep, and before capacity enforcement.
    @discardableResult
    func purgeExpiredDynamicObservations() async -> Int {
        guard !readOnly else { return 0 }
        ensureLoaded()
        let now = nowProvider()
        var totalPurged = 0

        for userID in staticTemplatesByUserID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let confirmedBefore = confirmedDynamicByUserID[userID] ?? []
            let inferredBefore = inferredDynamicByUserID[userID] ?? []

            let confirmedAfter = confirmedBefore.filter { !$0.isExpired(at: now) }
            let inferredAfter = inferredBefore.filter { !$0.isExpired(at: now) }

            let removedConfirmed = confirmedBefore.count - confirmedAfter.count
            let removedInferred = inferredBefore.count - inferredAfter.count
            let removedTotal = removedConfirmed + removedInferred
            guard removedTotal > 0 else { continue }

            confirmedDynamicByUserID[userID] = confirmedAfter
            inferredDynamicByUserID[userID] = inferredAfter

            if removedConfirmed > 0 {
                if (try? templateVault.saveConfirmedDynamic(confirmedAfter, for: userID, updatedAt: now)) != nil {
                    clearDirtyDynamicPersistKeys(for: userID, source: .confirmedDynamic)
                }
            }
            if removedInferred > 0 {
                if (try? templateVault.saveInferredDynamic(inferredAfter, for: userID, updatedAt: now)) != nil {
                    clearDirtyDynamicPersistKeys(for: userID, source: .inferredDynamic)
                }
            }

            totalPurged += removedTotal
            emitEvolutionAudit(
                event: "observation_expired",
                userID: userID,
                operationID: nil,
                category: "all_dynamic",
                count: removedTotal,
                bucket: nil,
                detail: "expiredConfirmed=\(removedConfirmed) expiredInferred=\(removedInferred) remainingConfirmed=\(confirmedAfter.count) remainingInferred=\(inferredAfter.count)"
            )
        }

        return totalPurged
    }

    // MARK: - Verification Helpers (Strictly Digest & Non-Secret Metadata — Zero Embeddings Leak!)

    /// Returns SHA-256 hex digest of the read-only `static` template embeddings in memory.
    func staticTemplateBitwiseDigestHex(userID: UUID) async -> String? {
        ensureLoaded()
        return staticTemplatesByUserID[userID]?.embeddingBitwiseSHA256Hex()
    }

    /// Returns SHA-256 hex digest of the raw encrypted bytes of `template_<UUID>_static.enc` on disk.
    func staticTemplateFileSHA256Hex(userID: UUID) async -> String? {
        ensureLoaded()
        return templateVault.staticTemplateFileSHA256Hex(userID: userID)
    }

    /// Returns non-secret metadata snapshots of stored dynamic observations (ZERO embedding vectors).
    func dynamicObservationMetadataForVerification(userID: UUID) async -> [DynamicObservationMetadataSnapshot] {
        ensureLoaded()
        let all = (confirmedDynamicByUserID[userID] ?? []) + (inferredDynamicByUserID[userID] ?? [])
        return all.map { obs in
            DynamicObservationMetadataSnapshot(
                id: obs.id,
                source: obs.source,
                poseDirection: obs.poseDirection,
                facePrintConfidence: obs.facePrintConfidence,
                frameQualityScore: obs.frameQualityScore,
                detectionConfidence: obs.detectionConfidence,
                createdAt: obs.createdAt,
                expiresAt: obs.expiresAt,
                lastMatchedAt: obs.lastMatchedAt,
                hitCount: obs.hitCount
            )
        }
    }

    func hasPendingConfirmationWindowForVerification() async -> Bool {
        pendingConfirmationWindow != nil
    }

    func pendingConfirmationCandidateCountForVerification() async -> Int {
        pendingConfirmationWindow?.candidates.count ?? 0
    }

    func activeOperationUpdateWindowOpenForVerification(operationID: UUID) async -> Bool {
        activeOperations[operationID]?.updateWindow != nil
    }

    /// Computes best raw cosine similarity of a probe vector against `static` + live dynamic observations
    /// for acceptance testing (never leaks stored embeddings).
    func evaluateBestSimilarityForVerification(
        userID: UUID,
        poseDirection: FacePoseDirection?,
        probeEmbedding: [Float]
    ) async -> (similarity: Float, matchedCategory: String)? {
        ensureLoaded()
        guard staticTemplatesByUserID[userID] != nil else { return nil }
        let (unit, _) = FacePrintVectorMath.l2Normalize(probeEmbedding)
        let match = computeUserSimilarity(
            probeUnitEmbedding: unit,
            probePose: poseDirection,
            userID: userID,
            now: nowProvider()
        )
        let category: String
        switch match.winningSource {
        case .staticTemplate: category = "static"
        case .confirmedDynamic: category = "confirmedDynamic"
        case .inferredDynamic: category = "inferredDynamic"
        }
        return (match.bestSimilarity, category)
    }

    // MARK: - Private Matching, Hit Renewal, Down-Selection & Governance Helpers

    /// Compares a unit probe embedding in parallel against:
    ///   1. Read-only `static` template (all enrolled bucket means + global centroid)
    ///   2. All non-expired `confirmedDynamic` observations in the matching pose bucket
    ///      (unrestricted tier — equal authority to `static`, because authorization comes from
    ///       the user's authenticated manual unlock, matching the convenience-augmentation tradeoff)
    ///   3. All non-expired `inferredDynamic` observations in the matching pose bucket
    ///      (participates in matching, but tracked distinctly so it can NEVER trigger a donation)
    private func computeUserSimilarity(
        probeUnitEmbedding: [Float],
        probePose: FacePoseDirection?,
        userID: UUID,
        now: Date
    ) -> (bestSimilarity: Float, winningSource: MatchedReferenceSource, bestStaticOrConfirmedSimilarity: Float) {
        guard let staticTemplate = staticTemplatesByUserID[userID] else {
            return (-1.0, .staticTemplate, -1.0)
        }

        let staticSim = Self.computeMultiBucketTemplateSimilarity(
            probeUnitEmbedding: probeUnitEmbedding,
            probePose: probePose,
            template: staticTemplate
        )
        var bestSim = staticSim
        var bestSource: MatchedReferenceSource = .staticTemplate
        var bestStaticOrConfirmed = staticSim

        // `confirmedDynamic` participates in matching with unrestricted tier (equal authority to `static`):
        // authorization is rooted in the user's own authenticated manual unlock (password / Touch ID)
        // within the confirmation window following a near-miss failure.
        let confirmedMatch = TemplateEvolutionAlgorithms.bestDynamicMatch(
            probeUnitEmbedding: probeUnitEmbedding,
            probePose: probePose,
            observations: confirmedDynamicByUserID[userID] ?? [],
            now: now
        )
        if let obsID = confirmedMatch.bestObservationID {
            if confirmedMatch.bestSimilarity > bestStaticOrConfirmed {
                bestStaticOrConfirmed = confirmedMatch.bestSimilarity
            }
            if confirmedMatch.bestSimilarity > bestSim {
                bestSim = confirmedMatch.bestSimilarity
                bestSource = .confirmedDynamic(observationID: obsID)
            }
        }

        // `inferredDynamic` participates in matching in parallel with `static` and `confirmedDynamic`,
        // but NEVER updates `bestStaticOrConfirmed` and is tagged `.inferredDynamic` to enforce
        // anti-wandering (prohibiting second-generation self-donation).
        let inferredMatch = TemplateEvolutionAlgorithms.bestDynamicMatch(
            probeUnitEmbedding: probeUnitEmbedding,
            probePose: probePose,
            observations: inferredDynamicByUserID[userID] ?? [],
            now: now
        )
        if let obsID = inferredMatch.bestObservationID, inferredMatch.bestSimilarity > bestSim {
            bestSim = inferredMatch.bestSimilarity
            bestSource = .inferredDynamic(observationID: obsID)
        }

        return (bestSim, bestSource, bestStaticOrConfirmed)
    }

    private func resolveSessionWinningReference(
        for userID: UUID,
        operation: InFlightOperation,
        unlockThreshold: Float
    ) -> (winningSource: MatchedReferenceSource, requiredInferredBoost: Bool) {
        let sims = operation.perUserRawSimilarities[userID] ?? []
        let sources = operation.perUserWinningSources[userID] ?? []
        let staticOrConfirmedSims = operation.perUserStaticOrConfirmedSimilarities[userID] ?? []

        var bestIdx: Int? = nil
        var bestSim: Float = -Float.greatestFiniteMagnitude
        for idx in 0..<min(sims.count, sources.count) {
            if sims[idx] > bestSim {
                bestSim = sims[idx]
                bestIdx = idx
            }
        }
        let winningSource = bestIdx.map { sources[$0] } ?? .staticTemplate

        let staticOrConfirmedMean: Float = staticOrConfirmedSims.isEmpty
            ? -1.0
            : (staticOrConfirmedSims.reduce(Float(0), +) / Float(staticOrConfirmedSims.count))
        let requiredInferredBoost = (staticOrConfirmedMean < unlockThreshold)
            && sources.contains(where: \.isInferredDynamic)

        return (winningSource, requiredInferredBoost)
    }

    /// Renews a dynamic observation when it serves as the winning reference on a successful unlock:
    /// extends `expiresAt` by `+TTL/2`, strictly capped at `createdAt + maxObservationLifetimeSeconds` (90 days).
    ///
    /// Updates in-memory state immediately and defers encrypted persistence off the unlock hot path
    /// (`flushPendingDynamicRenewals`) so Keychain IPC and `fsync` never delay password injection.
    private func applyHitRenewalIfDynamicWinner(
        userID: UUID,
        winningSource: MatchedReferenceSource,
        allowsInferredDynamicWrite: Bool,
        now: Date
    ) {
        switch winningSource {
        case .staticTemplate:
            return

        case .confirmedDynamic(let obsID):
            guard var list = confirmedDynamicByUserID[userID],
                  let idx = list.firstIndex(where: { $0.id == obsID }),
                  !list[idx].isExpired(at: now) else {
                return
            }
            let halfTTL = evolutionPolicy.confirmedDynamicTTLSeconds * 0.5
            let maxExpiry = list[idx].createdAt.addingTimeInterval(evolutionPolicy.maxObservationLifetimeSeconds)
            list[idx].lastMatchedAt = now
            list[idx].hitCount += 1
            list[idx].expiresAt = min(maxExpiry, list[idx].expiresAt.addingTimeInterval(halfTTL))
            confirmedDynamicByUserID[userID] = list
            dirtyDynamicPersistKeys.insert(DynamicPersistKey(userID: userID, source: .confirmedDynamic))
            scheduleDeferredDynamicRenewalFlush()

        case .inferredDynamic(let obsID):
            guard allowsInferredDynamicWrite else { return }
            guard var list = inferredDynamicByUserID[userID],
                  let idx = list.firstIndex(where: { $0.id == obsID }),
                  !list[idx].isExpired(at: now) else {
                return
            }
            let halfTTL = evolutionPolicy.inferredDynamicTTLSeconds * 0.5
            let maxExpiry = list[idx].createdAt.addingTimeInterval(evolutionPolicy.maxObservationLifetimeSeconds)
            list[idx].lastMatchedAt = now
            list[idx].hitCount += 1
            list[idx].expiresAt = min(maxExpiry, list[idx].expiresAt.addingTimeInterval(halfTTL))
            inferredDynamicByUserID[userID] = list
            dirtyDynamicPersistKeys.insert(DynamicPersistKey(userID: userID, source: .inferredDynamic))
            scheduleDeferredDynamicRenewalFlush()
        }
    }

    private func scheduleDeferredDynamicRenewalFlush() {
        guard pendingDynamicRenewalFlushTask == nil else { return }
        pendingDynamicRenewalFlushTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingDynamicRenewalsInternal(cancelScheduledTask: false)
        }
    }

    private func clearDirtyDynamicPersistKeys(
        for userID: UUID,
        source: DynamicObservationSource? = nil
    ) {
        if let source {
            dirtyDynamicPersistKeys.remove(DynamicPersistKey(userID: userID, source: source))
        } else {
            dirtyDynamicPersistKeys.remove(DynamicPersistKey(userID: userID, source: .confirmedDynamic))
            dirtyDynamicPersistKeys.remove(DynamicPersistKey(userID: userID, source: .inferredDynamic))
        }
        if dirtyDynamicPersistKeys.isEmpty {
            pendingDynamicRenewalFlushTask?.cancel()
            pendingDynamicRenewalFlushTask = nil
        }
    }

    /// Persists all deferred hit-renewal updates using current authoritative in-memory state
    /// (preventing stale-snapshot resurrection if reset/eviction occurred before flush).
    func flushPendingDynamicRenewals() async {
        flushPendingDynamicRenewalsInternal(cancelScheduledTask: true)
    }

    private func flushPendingDynamicRenewalsInternal(cancelScheduledTask: Bool) {
        if cancelScheduledTask {
            pendingDynamicRenewalFlushTask?.cancel()
        }
        pendingDynamicRenewalFlushTask = nil

        guard !readOnly else {
            dirtyDynamicPersistKeys.removeAll()
            return
        }
        guard !dirtyDynamicPersistKeys.isEmpty else { return }
        let pendingKeys = dirtyDynamicPersistKeys
        dirtyDynamicPersistKeys.removeAll()
        let now = nowProvider()

        for key in pendingKeys {
            guard staticTemplatesByUserID[key.userID] != nil else { continue }
            switch key.source {
            case .confirmedDynamic:
                let list = confirmedDynamicByUserID[key.userID] ?? []
                try? templateVault.saveConfirmedDynamic(list, for: key.userID, updatedAt: now)
            case .inferredDynamic:
                let list = inferredDynamicByUserID[key.userID] ?? []
                try? templateVault.saveInferredDynamic(list, for: key.userID, updatedAt: now)
            }
        }
    }

    /// Enforces dynamic governance on `userID`:
    ///   1. Delete all expired observations (`now >= expiresAt`) first -> emits `observation_expired`.
    ///   2. While `confirmed.count + inferred.count > maxDynamicObservationsPerUser` (40), evict the
    ///      least-recently-matched observation (`lastMatchedAt ?? createdAt` oldest) across both
    ///      dynamic categories -> emits `observation_evicted`.
    ///   3. Persist modified dynamic category file(s) committing memory per-file only after disk write
    ///      succeeds (secondary cleanup file first, primary append file second) so memory and disk
    ///      never split-brain on partial I/O failure. NEVER touches `static`.
    private func enforceGovernanceAndPersist(
        for userID: UUID,
        now: Date,
        operationID: UUID?,
        appendingConfirmed: [DynamicFaceObservation] = [],
        appendingInferred: [DynamicFaceObservation] = [],
        forcePersistConfirmed: Bool,
        forcePersistInferred: Bool
    ) throws {
        let candidateConfirmed = (confirmedDynamicByUserID[userID] ?? []) + appendingConfirmed
        let candidateInferred = (inferredDynamicByUserID[userID] ?? []) + appendingInferred

        let pruned = TemplateEvolutionAlgorithms.pruneExpiredAndEnforceCapacity(
            confirmed: candidateConfirmed,
            inferred: candidateInferred,
            capacity: evolutionPolicy.maxDynamicObservationsPerUser,
            now: now
        )

        let capacity = max(1, evolutionPolicy.maxDynamicObservationsPerUser)
        let needSaveConfirmed = forcePersistConfirmed || pruned.expiredConfirmed > 0 || pruned.evictedConfirmed > 0
        let needSaveInferred = forcePersistInferred || pruned.expiredInferred > 0 || pruned.evictedInferred > 0

        // Persist secondary cleanup category first (if modified), then the primary append category.
        // Committing each category in memory strictly after its own encrypted file succeeds ensures
        // memory and disk stay consistent even if the second write throws.
        let saveOrder: [DynamicObservationSource] = (forcePersistConfirmed && !forcePersistInferred)
            ? [.inferredDynamic, .confirmedDynamic]
            : [.confirmedDynamic, .inferredDynamic]

        var committedExpiredConfirmed = 0
        var committedExpiredInferred = 0
        var committedEvictedConfirmed = 0
        var committedEvictedInferred = 0

        var persistError: Error? = nil
        for category in saveOrder {
            do {
                switch category {
                case .confirmedDynamic where needSaveConfirmed:
                    try templateVault.saveConfirmedDynamic(pruned.confirmed, for: userID, updatedAt: now)
                    confirmedDynamicByUserID[userID] = pruned.confirmed
                    clearDirtyDynamicPersistKeys(for: userID, source: .confirmedDynamic)
                    committedExpiredConfirmed = pruned.expiredConfirmed
                    committedEvictedConfirmed = pruned.evictedConfirmed
                case .inferredDynamic where needSaveInferred:
                    try templateVault.saveInferredDynamic(pruned.inferred, for: userID, updatedAt: now)
                    inferredDynamicByUserID[userID] = pruned.inferred
                    clearDirtyDynamicPersistKeys(for: userID, source: .inferredDynamic)
                    committedExpiredInferred = pruned.expiredInferred
                    committedEvictedInferred = pruned.evictedInferred
                default:
                    break
                }
            } catch {
                persistError = error
                break
            }
        }

        let committedExpiredTotal = committedExpiredConfirmed + committedExpiredInferred
        let committedEvictedTotal = committedEvictedConfirmed + committedEvictedInferred
        let currentConfirmedCount = confirmedDynamicByUserID[userID]?.count ?? 0
        let currentInferredCount = inferredDynamicByUserID[userID]?.count ?? 0

        if committedExpiredTotal > 0 {
            emitEvolutionAudit(
                event: "observation_expired",
                userID: userID,
                operationID: operationID,
                category: "all_dynamic",
                count: committedExpiredTotal,
                bucket: nil,
                detail: "expiredConfirmed=\(committedExpiredConfirmed) expiredInferred=\(committedExpiredInferred) remainingConfirmed=\(currentConfirmedCount) remainingInferred=\(currentInferredCount)"
            )
        }
        if committedEvictedTotal > 0 {
            emitEvolutionAudit(
                event: "observation_evicted",
                userID: userID,
                operationID: operationID,
                category: "all_dynamic",
                count: committedEvictedTotal,
                bucket: nil,
                detail: "evictedConfirmed=\(committedEvictedConfirmed) evictedInferred=\(committedEvictedInferred) capacity=\(capacity) remainingConfirmed=\(currentConfirmedCount) remainingInferred=\(currentInferredCount)"
            )
        }

        if let persistError {
            throw persistError
        }
    }

    private static func appendBounded(
        _ frame: BufferedCandidateFrame,
        to buffer: inout [BufferedCandidateFrame],
        maxCount: Int
    ) {
        let cap = max(1, maxCount)
        if buffer.count < cap {
            buffer.append(frame)
            return
        }
        var worstIdx = 0
        for idx in 1..<buffer.count {
            let lhs = buffer[idx]
            let rhs = buffer[worstIdx]
            if lhs.combinedQualityScore < rhs.combinedQualityScore - 1e-6
                || (abs(lhs.combinedQualityScore - rhs.combinedQualityScore) <= 1e-6
                    && lhs.bestRawSimilarity < rhs.bestRawSimilarity) {
                worstIdx = idx
            }
        }
        if frame.combinedQualityScore > buffer[worstIdx].combinedQualityScore + 1e-6 {
            buffer[worstIdx].zeroOutEmbedding()
            buffer[worstIdx] = frame
        } else {
            var dropped = frame
            dropped.zeroOutEmbedding()
        }
    }

    /// Down-selects at most `maxCount` candidates maximizing inter-frame embedding distance
    /// via `O(K * N)` unit-vector farthest-point sampling.
    private static func downSelectDiverseCandidateIndices(
        _ candidates: [BufferedCandidateFrame],
        maxCount: Int
    ) -> [Int] {
        TemplateEvolutionAlgorithms.downSelectDiverseIndices(
            unitEmbeddings: candidates.map(\.unitEmbedding),
            qualities: candidates.map(\.combinedQualityScore),
            frameIndices: candidates.map(\.frameIndex),
            maxCount: maxCount
        )
    }

    private static func downSelectDiverseCandidates(
        _ candidates: [BufferedCandidateFrame],
        maxCount: Int
    ) -> [BufferedCandidateFrame] {
        downSelectDiverseCandidateIndices(candidates, maxCount: maxCount).map { candidates[$0] }
    }

    // MARK: - Ephemeral RAM Window Lifecycle Helpers

    private func armOrExtendPendingConfirmationWindow(
        operationID: UUID,
        openedAt: Date,
        now: Date,
        newCandidates: [BufferedCandidateFrame]
    ) {
        let windowSec = max(1.0, evolutionPolicy.confirmationWindowSeconds)
        guard let monoNow = currentMonotonicSeconds() else {
            var dropped = newCandidates
            for idx in dropped.indices {
                dropped[idx].zeroOutEmbedding()
            }
            discardPendingConfirmationWindowInternal(reason: "monotonic_clock_unavailable")
            return
        }
        let expiresAtMono = monoNow + windowSec
        let cap = max(evolutionPolicy.maxConfirmationDownSelectCount, evolutionPolicy.maxBufferedConfirmationFrames)

        var combined: [BufferedCandidateFrame]
        if var existing = takePendingConfirmationWindow() {
            if existing.lockSessionID == currentLockSessionID,
               monoNow >= existing.openedAtMonotonic,
               monoNow <= existing.expiresAtMonotonic {
                combined = existing.candidates
                existing.candidates.removeAll(keepingCapacity: false)
                combined.append(contentsOf: newCandidates)
            } else {
                existing.zeroAndDestroy()
                combined = newCandidates
            }
        } else {
            combined = newCandidates
        }

        if combined.count > cap {
            let keptIndices = Self.downSelectDiverseCandidateIndices(combined, maxCount: cap)
            let keptSet = Set(keptIndices)
            // Zero out every dropped frame immediately by exact index (collision-free, zero string allocations).
            for idx in combined.indices where !keptSet.contains(idx) {
                combined[idx].zeroOutEmbedding()
            }
            combined = keptIndices.map { combined[$0] }
        }

        let sessionToken = currentLockSessionID
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(windowSec))
            guard !Task.isCancelled, let self else { return }
            await self.expirePendingConfirmationWindow(expectedOperationID: operationID, expectedSessionID: sessionToken)
        }

        pendingConfirmationWindow = PendingConfirmationWindow(
            lockSessionID: sessionToken,
            lastOperationID: operationID,
            openedAt: openedAt,
            openedAtMonotonic: monoNow,
            expiresAtMonotonic: expiresAtMono,
            candidates: combined,
            timeoutTask: timeoutTask
        )
    }

    private func expirePendingConfirmationWindow(expectedOperationID: UUID, expectedSessionID: UUID) {
        guard let existing = pendingConfirmationWindow,
              existing.lastOperationID == expectedOperationID,
              existing.lockSessionID == expectedSessionID else {
            return
        }
        guard let monoNow = currentMonotonicSeconds() else {
            discardPendingConfirmationWindowInternal(reason: "confirmation_window_timeout")
            return
        }
        guard monoNow < existing.openedAtMonotonic || monoNow >= existing.expiresAtMonotonic else { return }
        discardPendingConfirmationWindowInternal(reason: "confirmation_window_timeout")
    }

    private func takePendingConfirmationWindow() -> PendingConfirmationWindow? {
        guard var existing = pendingConfirmationWindow else { return nil }
        pendingConfirmationWindow = nil
        existing.timeoutTask?.cancel()
        existing.timeoutTask = nil
        return existing
    }

    private func discardPendingConfirmationWindowInternal(reason: String) {
        guard var existing = pendingConfirmationWindow else { return }
        pendingConfirmationWindow = nil
        let count = existing.candidates.count
        let opID = existing.lastOperationID
        existing.zeroAndDestroy()
        emitEvolutionAudit(
            event: "confirmation_discarded",
            userID: nil,
            operationID: opID,
            category: "confirmation",
            count: count,
            bucket: nil,
            detail: "reason=\(reason)"
        )
    }

    private func armPendingDonationSession(
        operationID: UUID,
        receiptID: UUID,
        lockSessionID: UUID,
        userID: UUID,
        openedAt: Date,
        confidence: UserIdentityConfidence,
        antiSpoofPassed: Bool,
        hadMultipleFaces: Bool,
        winningSource: MatchedReferenceSource,
        requiredInferredBoost: Bool,
        frames: [BufferedCandidateFrame]
    ) {
        let windowSec = max(1.0, evolutionPolicy.donationCommitWindowSeconds)
        guard let monoNow = currentMonotonicSeconds() else {
            var dropped = frames
            for idx in dropped.indices {
                dropped[idx].zeroOutEmbedding()
            }
            return
        }
        let expiresAtMono = monoNow + windowSec

        if var existing = pendingDonationSessions.removeValue(forKey: operationID) {
            existing.zeroAndDestroy()
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(windowSec))
            guard !Task.isCancelled, let self else { return }
            await self.expirePendingDonationSession(operationID: operationID)
        }

        pendingDonationSessions[operationID] = PendingDonationSession(
            operationID: operationID,
            receiptID: receiptID,
            lockSessionID: lockSessionID,
            userID: userID,
            openedAt: openedAt,
            openedAtMonotonic: monoNow,
            expiresAtMonotonic: expiresAtMono,
            adjudicatorConfidence: confidence,
            antiSpoofAllFramesPassed: antiSpoofPassed,
            hadMultipleFaces: hadMultipleFaces,
            sessionWinningSource: winningSource,
            requiredInferredBoost: requiredInferredBoost,
            frames: frames,
            timeoutTask: timeoutTask
        )
    }

    private func expirePendingDonationSession(operationID: UUID) {
        guard var expired = pendingDonationSessions.removeValue(forKey: operationID) else { return }
        expired.zeroAndDestroy()
    }

    private func takePendingDonationSession(operationID: UUID) -> PendingDonationSession? {
        guard var session = pendingDonationSessions.removeValue(forKey: operationID) else { return nil }
        session.timeoutTask?.cancel()
        session.timeoutTask = nil
        return session
    }

    private func closePendingDonationSessions(forUserID userID: UUID) {
        let matchingIDs = pendingDonationSessions.values.filter { $0.userID == userID }.map(\.operationID)
        for id in matchingIDs {
            if var s = pendingDonationSessions.removeValue(forKey: id) {
                s.zeroAndDestroy()
            }
        }
    }

    private func closeAllPendingDonationSessions() {
        for id in Array(pendingDonationSessions.keys) {
            if var s = pendingDonationSessions.removeValue(forKey: id) {
                s.zeroAndDestroy()
            }
        }
    }

    // MARK: - Ordered Role & Status Helpers

    private func orderedEnrolledUserRoles() -> [(userID: UUID, role: EnrolledFaceRole)] {
        let sorted = staticTemplatesByUserID.values.sorted { lhs, rhs in
            let lPriority = lhs.faceRole == .primary ? 0 : (lhs.faceRole == nil ? 1 : 2)
            let rPriority = rhs.faceRole == .primary ? 0 : (rhs.faceRole == nil ? 1 : 2)
            if lPriority != rPriority {
                return lPriority < rPriority
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.userID.uuidString < rhs.userID.uuidString
        }
        return sorted.enumerated().map { idx, template in
            (userID: template.userID, role: idx == 0 ? .primary : .alternate)
        }
    }

    private func resolvedFaceRole(for userID: UUID) -> EnrolledFaceRole {
        orderedEnrolledUserRoles().first(where: { $0.userID == userID })?.role ?? .primary
    }

    private func buildEvolutionStatus(
        for userID: UUID,
        resolvedRole: EnrolledFaceRole? = nil,
        at now: Date
    ) -> TemplateEvolutionStatus {
        let role = resolvedRole ?? resolvedFaceRole(for: userID)
        guard let staticTemplate = staticTemplatesByUserID[userID] else {
            return TemplateEvolutionStatus(
                userID: userID,
                faceRole: role,
                createdAt: nil,
                hasStaticTemplate: false,
                confirmedDynamicCount: 0,
                inferredDynamicCount: 0,
                maxDynamicObservations: evolutionPolicy.maxDynamicObservationsPerUser,
                lastUpdatedAt: nil,
                lastUpdatedBucket: nil
            )
        }

        let liveConfirmed = (confirmedDynamicByUserID[userID] ?? []).filter { !$0.isExpired(at: now) }
        let liveInferred = (inferredDynamicByUserID[userID] ?? []).filter { !$0.isExpired(at: now) }
        let latestObs = (liveConfirmed + liveInferred).max(by: { $0.createdAt < $1.createdAt })

        return TemplateEvolutionStatus(
            userID: userID,
            faceRole: role,
            createdAt: staticTemplate.createdAt,
            hasStaticTemplate: true,
            confirmedDynamicCount: liveConfirmed.count,
            inferredDynamicCount: liveInferred.count,
            maxDynamicObservations: evolutionPolicy.maxDynamicObservationsPerUser,
            lastUpdatedAt: latestObs?.createdAt,
            lastUpdatedBucket: latestObs?.poseDirection
        )
    }

    private func emitConfirmationDiscardedIfOpen(
        window: OperationUpdateWindow?,
        operationID: UUID,
        userID: UUID? = nil,
        reason: String
    ) {
        guard let window else { return }
        emitEvolutionAudit(
            event: "confirmation_discarded",
            userID: userID,
            operationID: operationID,
            category: "confirmation",
            count: window.candidates.count,
            bucket: nil,
            detail: "reason=\(reason)"
        )
    }

    private func emitEvolutionAudit(
        event: String,
        userID: UUID?,
        operationID: UUID?,
        category: String?,
        count: Int,
        bucket: FacePoseDirection?,
        detail: String
    ) {
        let confirmedCnt = userID.map { confirmedDynamicByUserID[$0]?.count ?? 0 }
        let inferredCnt = userID.map { inferredDynamicByUserID[$0]?.count ?? 0 }
        let record = TemplateEvolutionAuditRecord(
            id: UUID(),
            timestampISO8601: RecognizeMeDateFormatting.iso8601String(from: nowProvider()),
            userID: userID,
            operationID: operationID,
            event: event,
            category: category,
            count: count,
            confirmedCount: confirmedCnt,
            inferredCount: inferredCnt,
            bucket: bucket,
            detail: detail
        )
        auditLog.append(record)
        auditEventSink?(event, detail)
    }

    // MARK: - Canonical Multi-Bucket Static Template Similarity Metric

    /// Computes raw cosine similarity of a probe embedding against a multi-bucket read-only `static` template:
    /// evaluates all enrolled bucket prototypes + global centroid and returns the best (maximum)
    /// cosine similarity in `[-1, 1]`. Identical metric is used during self-calibration so the
    /// LUT reflects exact runtime multi-bucket scoring distribution!
    nonisolated static func computeMultiBucketTemplateSimilarity(
        probeUnitEmbedding: [Float],
        probePose: FacePoseDirection?,
        template: SealedIdentityTemplate
    ) -> Float {
        TemplateEvolutionAlgorithms.computeMultiBucketTemplateSimilarity(
            probeUnitEmbedding: probeUnitEmbedding,
            probePose: probePose,
            template: template
        )
    }
}
