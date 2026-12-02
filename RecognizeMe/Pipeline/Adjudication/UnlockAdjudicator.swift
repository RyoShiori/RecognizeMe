// SPDX-License-Identifier: GPL-3.0-only
//
//  UnlockAdjudicator.swift
//  RecognizeMe
//
//  Independent Unlock Adjudication & Vault Module (`RecognizeMe/Pipeline/Adjudication/`):
//    - Exclusively owns:
//        1. `TemplateVault` (dual-version AES-256-GCM encrypted original + evolved templates)
//        2. `EscrowSecretVault` (macOS Keychain unlock secret / passcode escrow)
//        3. Private `ProbabilityCalibrator` (LUT floating-point probabilities never leave this actor)
//        4. Lockout & failure counter state machine (`consecutiveFailures`, `spoofSuspected`, etc.)
//        5. `updateSessionWindow` (15 s) asynchronous template evolution with anti-drift floor (`0.85`),
//           one-click bitwise rollback to original, and zero-image JSONL audit log.
//    - Emits only discrete `UserIdentityConfidence` (`certain / known / unsure1 / unsureN / unknown`)
//      + `rawQualityScore` + `OperationOutcome` across `AdjudicationBoundary`.
//    - Fails closed on missing calibration LUT, missing template, missing escrow secret, lockout,
//      anti-spoof failure, or unknown operation ID.
//

import CoreGraphics
import Darwin
import Foundation

nonisolated struct PersistedLockoutState: Codable, Equatable, Sendable {
    let consecutiveFailures: Int
    let lockoutReason: AdjudicatorLockoutReason?
    let lastManualAuthAtEpochSeconds: TimeInterval?
    let loginSessionToken: String?

    init(
        consecutiveFailures: Int,
        lockoutReason: AdjudicatorLockoutReason?,
        lastManualAuthAtEpochSeconds: TimeInterval? = nil,
        loginSessionToken: String? = nil
    ) {
        self.consecutiveFailures = consecutiveFailures
        self.lockoutReason = lockoutReason
        self.lastManualAuthAtEpochSeconds = lastManualAuthAtEpochSeconds
        self.loginSessionToken = loginSessionToken
    }

    private enum CodingKeys: String, CodingKey {
        case consecutiveFailures
        case lockoutReason
        case lastManualAuthAtEpochSeconds
        case loginSessionToken
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        consecutiveFailures = try c.decodeIfPresent(Int.self, forKey: .consecutiveFailures) ?? 0
        lockoutReason = try c.decodeIfPresent(AdjudicatorLockoutReason.self, forKey: .lockoutReason)
        lastManualAuthAtEpochSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .lastManualAuthAtEpochSeconds)
        loginSessionToken = try c.decodeIfPresent(String.self, forKey: .loginSessionToken)
    }
}

nonisolated protocol LockoutStateStoring: Sendable {
    var isPersistenceEnabled: Bool { get }
    func load() -> PersistedLockoutState?
    func save(_ state: PersistedLockoutState)
    func clear()
}

private nonisolated struct KeychainLockoutStateStore: LockoutStateStoring, Sendable {
    static let defaultService = "ryo.RecognizeMe.adjudicator.lockout"
    static let defaultAccount = "lockout.state.v1"

    let service: String
    let account: String
    let enabled: Bool

    var isPersistenceEnabled: Bool { enabled }

    init(
        service: String = defaultService,
        account: String = defaultAccount,
        enabled: Bool = true
    ) {
        self.service = service
        self.account = account
        self.enabled = enabled
    }

    private var itemStore: RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(service: service, account: account)
    }

    func load() -> PersistedLockoutState? {
        guard enabled, let data = itemStore.load().data else { return nil }
        return try? JSONDecoder().decode(PersistedLockoutState.self, from: data)
    }

    func save(_ state: PersistedLockoutState) {
        guard enabled, let data = try? JSONEncoder().encode(state) else { return }
        _ = itemStore.upsert(data, label: "RecognizeMe Lockout State")
    }

    func clear() {
        guard enabled else { return }
        _ = itemStore.delete()
    }
}

nonisolated enum AdjudicatorError: Error, Equatable, Sendable {
    case calibrationLUTMissing
    case lockedOut(AdjudicatorLockoutReason)
    case noEnrolledTemplates
    case operationAlreadyExists
    case operationNotFound
    case invalidEmbeddingDimension
}

nonisolated struct AdjudicatorReadinessSummary: Sendable {
    let readinessState: AdjudicatorReadinessState
    let enrolledUserCount: Int
    let hasEscrowedSecret: Bool
    let counters: AdjudicatorCounters
    let evolutionStatuses: [TemplateEvolutionStatus]
    let reauthRemainingSeconds: TimeInterval?

    init(
        readinessState: AdjudicatorReadinessState,
        enrolledUserCount: Int,
        hasEscrowedSecret: Bool,
        counters: AdjudicatorCounters,
        evolutionStatuses: [TemplateEvolutionStatus],
        reauthRemainingSeconds: TimeInterval? = nil
    ) {
        self.readinessState = readinessState
        self.enrolledUserCount = enrolledUserCount
        self.hasEscrowedSecret = hasEscrowedSecret
        self.counters = counters
        self.evolutionStatuses = evolutionStatuses
        self.reauthRemainingSeconds = reauthRemainingSeconds
    }
}

actor UnlockAdjudicator: UnlockAdjudicating {
    private struct BufferedProbeFrame: Sendable {
        let poseDirection: FacePoseDirection?
        let unitEmbedding: [Float]
        let rawQualityScore: Float
        let detectionConfidence: Double?
        let captureQuality: Double?
        let isExtremePose: Bool
        let antiSpoofingFramePassed: Bool
    }

    private struct InFlightOperation {
        let operationID: UUID
        let startedAt: Date
        /// Accumulated per-user raw cosine similarities across frames in this operation.
        var perUserRawSimilarities: [UUID: [Float]] = [:]
        var rawQualityScores: [Float] = []
        var antiSpoofAllFramesPassed: Bool = true
        var framesEvaluated: Int = 0
        var lastDiscreteConfidence: UserIdentityConfidence = .unknown
        var lastMatchedUserID: UUID? = nil
        /// Ephemeral in-RAM embeddings buffered strictly inside Adjudication for post-unlock `updateSession`.
        var bufferedFrames: [BufferedProbeFrame] = []
    }

    /// Ephemeral post-unlock `updateSession` window (`15 s`).
    /// Holds zero images; automatically purged upon commit or 15 s timer expiration (`closeUpdateWindow`).
    private struct PendingUpdateSession {
        let operationID: UUID
        let receiptID: UUID
        let userID: UUID
        let openedAt: Date
        let expiresAt: Date
        let adjudicatorConfidence: UserIdentityConfidence
        let antiSpoofAllFramesPassed: Bool
        let frames: [BufferedProbeFrame]
        var timeoutTask: Task<Void, Never>?
    }

    private let templateVault: TemplateVault
    private let escrowVault: EscrowSecretVault
    private let lockoutStore: any LockoutStateStoring
    private var maxConsecutiveFailures: Int
    private var reauthTimeoutSeconds: TimeInterval
    private let minRawQualityScore: Float
    private(set) var evolutionPolicy: TemplateEvolutionPolicy
    let auditLog: TemplateEvolutionAuditLog
    private let nowProvider: @Sendable () -> Date
    private let loginSessionTokenProvider: @Sendable () -> String?

    /// Strictly private calibrator — calibrated floating-point probabilities NEVER cross the boundary.
    private var calibrator: ProbabilityCalibrator?
    private let shouldLoadBundleCalibrator: Bool
    private var hasLoadedVaultTemplates: Bool = false

    /// Strictly private dual-version templates — NEVER exposed outside Adjudication.
    private var originalTemplatesByUserID: [UUID: SealedIdentityTemplate] = [:]
    private var evolvedTemplatesByUserID: [UUID: SealedIdentityTemplate] = [:]
    private var driftHaltedUserIDs: Set<UUID> = []

    private var activeOperations: [UUID: InFlightOperation] = [:]
    private var pendingUpdateSessions: [UUID: PendingUpdateSession] = [:]
    private var recordedOutcomes: [UUID: OperationOutcome] = [:]
    private var recordedOutcomeOrder: [UUID] = []
    private static let maxRecordedOutcomes: Int = 64
    private static let maxAllowedClockRollbackSeconds: TimeInterval = 60.0
    private var lockoutReason: AdjudicatorLockoutReason? = nil
    private var consecutiveFailures: Int = 0
    private var lastManualAuthAt: Date? = nil
    private var loginSessionToken: String? = nil
    private var hasCountedCurrentReauthTimeout: Bool = false
    private var countersState = AdjudicatorCounters()

    /// Default production initializer: defers disk/Keychain template decryption and bundle LUT
    /// loading until first actor call so `@MainActor` app launch never blocks on Keychain or file I/O.
    init(
        templateVault: TemplateVault = TemplateVault(),
        escrowVault: EscrowSecretVault = EscrowSecretVault(),
        maxConsecutiveFailures: Int = 5,
        minRawQualityScore: Float = 0.25,
        evolutionPolicy: TemplateEvolutionPolicy = TemplateEvolutionPolicy(),
        auditLog: TemplateEvolutionAuditLog = TemplateEvolutionAuditLog(),
        persistLockoutState: Bool? = nil,
        lockoutStore: (any LockoutStateStoring)? = nil,
        reauthTimeoutSeconds: TimeInterval = 0.0,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        loginSessionTokenProvider: @escaping @Sendable () -> String? = { UnlockAdjudicator.currentSystemLoginSessionToken() }
    ) {
        self.templateVault = templateVault
        self.escrowVault = escrowVault
        let shouldPersist = persistLockoutState ?? (escrowVault.service == EscrowSecretVault.defaultService)
        self.lockoutStore = lockoutStore ?? KeychainLockoutStateStore(enabled: shouldPersist)
        self.calibrator = nil
        self.shouldLoadBundleCalibrator = true
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.reauthTimeoutSeconds = (reauthTimeoutSeconds.isFinite && reauthTimeoutSeconds > 0.0) ? reauthTimeoutSeconds : 0.0
        self.minRawQualityScore = minRawQualityScore
        self.evolutionPolicy = evolutionPolicy
        self.auditLog = auditLog
        self.nowProvider = nowProvider
        self.loginSessionTokenProvider = loginSessionTokenProvider
    }

    /// Explicit calibrator initializer (for verification suites and fail-closed `calibrator: nil` tests).
    /// Vault template loading still runs lazily inside the actor on first access.
    init(
        templateVault: TemplateVault = TemplateVault(),
        escrowVault: EscrowSecretVault = EscrowSecretVault(),
        calibrator: ProbabilityCalibrator?,
        maxConsecutiveFailures: Int = 5,
        minRawQualityScore: Float = 0.25,
        evolutionPolicy: TemplateEvolutionPolicy = TemplateEvolutionPolicy(),
        auditLog: TemplateEvolutionAuditLog = TemplateEvolutionAuditLog(),
        persistLockoutState: Bool? = nil,
        lockoutStore: (any LockoutStateStoring)? = nil,
        reauthTimeoutSeconds: TimeInterval = 0.0,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        loginSessionTokenProvider: @escaping @Sendable () -> String? = { UnlockAdjudicator.currentSystemLoginSessionToken() }
    ) {
        self.templateVault = templateVault
        self.escrowVault = escrowVault
        let shouldPersist = persistLockoutState ?? (escrowVault.service == EscrowSecretVault.defaultService)
        self.lockoutStore = lockoutStore ?? KeychainLockoutStateStore(enabled: shouldPersist)
        self.calibrator = calibrator
        self.shouldLoadBundleCalibrator = false
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.reauthTimeoutSeconds = (reauthTimeoutSeconds.isFinite && reauthTimeoutSeconds > 0.0) ? reauthTimeoutSeconds : 0.0
        self.minRawQualityScore = minRawQualityScore
        self.evolutionPolicy = evolutionPolicy
        self.auditLog = auditLog
        self.nowProvider = nowProvider
        self.loginSessionTokenProvider = loginSessionTokenProvider
    }

    /// Combines the current macOS boot session UUID (`kern.bootsessionuuid`) and GUI login audit session ID
    /// so agent restarts within the same login session preserve `lastManualAuthAt`, while a fresh macOS
    /// login after reboot or logout resets the manual-authentication watermark cleanly.
    nonisolated static func currentSystemLoginSessionToken() -> String? {
        var parts: [String] = []
        var size: Int = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 {
                let uuid = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
                if !uuid.isEmpty {
                    parts.append("boot:\(uuid)")
                }
            }
        }
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let auditNumber = dict["kCGSSessionAuditIDKey"] as? NSNumber {
            parts.append("audit:\(auditNumber.int64Value)")
        } else {
            var auditInfo = auditinfo_addr_t()
            if getaudit_addr(&auditInfo, Int32(MemoryLayout<auditinfo_addr_t>.size)) == 0 {
                parts.append("audit:\(auditInfo.ai_asid)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "|")
    }

    /// Loads encrypted templates, persisted lockout state, and default bundle LUT once inside the actor.
    private func ensureLoaded() {
        guard !hasLoadedVaultTemplates else { return }
        hasLoadedVaultTemplates = true

        if shouldLoadBundleCalibrator && calibrator == nil {
            calibrator = ProbabilityCalibrator.loadFromBundle()
        }

        let now = nowProvider()
        let currentToken = loginSessionTokenProvider()
        if let persisted = lockoutStore.load() {
            self.consecutiveFailures = max(0, persisted.consecutiveFailures)
            self.lockoutReason = persisted.lockoutReason

            if let persistedToken = persisted.loginSessionToken,
               let currentToken,
               persistedToken != currentToken {
                // Fresh macOS login (reboot or logout/re-login required login password authentication).
                self.lastManualAuthAt = now
                self.loginSessionToken = currentToken
                if self.lockoutReason == .reauthTimeout {
                    self.lockoutReason = nil
                }
                self.hasCountedCurrentReauthTimeout = false
                persistLockoutState()
            } else {
                self.loginSessionToken = currentToken ?? persisted.loginSessionToken
                if let epoch = persisted.lastManualAuthAtEpochSeconds, epoch.isFinite {
                    self.lastManualAuthAt = Date(timeIntervalSince1970: epoch)
                } else {
                    // Upgrade from earlier persisted state without manual-auth watermark.
                    self.lastManualAuthAt = now
                    persistLockoutState()
                }
            }
        } else {
            self.lastManualAuthAt = now
            self.loginSessionToken = currentToken
            if lockoutStore.isPersistenceEnabled {
                persistLockoutState()
            }
        }

        var origMap: [UUID: SealedIdentityTemplate] = [:]
        var evolvedMap: [UUID: SealedIdentityTemplate] = [:]
        var haltedSet = Set<UUID>()
        for pair in templateVault.loadAllTemplatePairs() {
            origMap[pair.userID] = pair.original
            if let ev = pair.evolved {
                evolvedMap[pair.userID] = ev
                if ev.evolutionMetadata?.driftFloorReached == true {
                    haltedSet.insert(pair.userID)
                }
            }
        }
        self.originalTemplatesByUserID = origMap
        self.evolvedTemplatesByUserID = evolvedMap
        self.driftHaltedUserIDs = haltedSet
    }

    private func persistLockoutState() {
        lockoutStore.save(PersistedLockoutState(
            consecutiveFailures: consecutiveFailures,
            lockoutReason: lockoutReason,
            lastManualAuthAtEpochSeconds: lastManualAuthAt?.timeIntervalSince1970,
            loginSessionToken: loginSessionToken
        ))
    }

    private func isReauthTimeoutExpired(at now: Date) -> Bool {
        guard reauthTimeoutSeconds > 0.0 else { return false }
        guard let lastAuth = lastManualAuthAt else { return true }
        let elapsed = now.timeIntervalSince(lastAuth)
        if elapsed < -Self.maxAllowedClockRollbackSeconds {
            // Fail closed if the system clock jumped significantly backward.
            return true
        }
        return elapsed >= reauthTimeoutSeconds
    }

    private func remainingReauthSeconds(at now: Date) -> TimeInterval? {
        guard reauthTimeoutSeconds > 0.0 else { return nil }
        guard let lastAuth = lastManualAuthAt else { return 0.0 }
        let elapsed = now.timeIntervalSince(lastAuth)
        if elapsed < -Self.maxAllowedClockRollbackSeconds {
            return 0.0
        }
        return max(0.0, reauthTimeoutSeconds - elapsed)
    }

    private func effectiveLockoutReason(at now: Date, recordMetricIfExpired: Bool) -> AdjudicatorLockoutReason? {
        if let explicit = lockoutReason {
            return explicit
        }
        if isReauthTimeoutExpired(at: now) {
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
            }
            recordedOutcomeOrder.removeFirst(overflow)
        }
    }

    /// Updates the internal self-calibrated LUT (e.g. after running calibration or switching model).
    func updateCalibrator(_ newCalibrator: ProbabilityCalibrator?) {
        ensureLoaded()
        self.calibrator = newCalibrator
    }

    /// Updates non-secret runtime policy thresholds synced from `settings.json` (written by `RecognizeMe.prefPane`).
    func updateRuntimePolicy(
        maxConsecutiveFailures: Int,
        driftCosineFloor: Float,
        reauthTimeoutSeconds: TimeInterval? = nil
    ) {
        ensureLoaded()
        let previousFloor = self.evolutionPolicy.driftCosineFloor
        let clampedFloor = max(0.75, min(0.95, driftCosineFloor))
        self.maxConsecutiveFailures = max(1, min(10, maxConsecutiveFailures))
        self.evolutionPolicy.driftCosineFloor = clampedFloor
        if clampedFloor < previousFloor {
            reconcileDriftHaltedStatesForUpdatedFloor(clampedFloor)
        }
        if let reauth = reauthTimeoutSeconds {
            let normalized: TimeInterval = (reauth.isFinite && reauth > 0.0) ? reauth : 0.0
            self.reauthTimeoutSeconds = normalized
            if normalized == 0.0 || !isReauthTimeoutExpired(at: nowProvider()) {
                self.hasCountedCurrentReauthTimeout = false
            }
        }
    }

    private func reconcileDriftHaltedStatesForUpdatedFloor(_ newFloor: Float) {
        let candidateIDs = Set(driftHaltedUserIDs).union(
            evolvedTemplatesByUserID.compactMap { uid, tpl in
                tpl.evolutionMetadata?.driftFloorReached == true ? uid : nil
            }
        )
        for userID in candidateIDs {
            guard let existingEvolved = evolvedTemplatesByUserID[userID] else {
                driftHaltedUserIDs.remove(userID)
                continue
            }
            let meta = existingEvolved.evolutionMetadata ?? .originalBaseline(driftFloor: newFloor)
            guard meta.globalCosineToOriginal >= newFloor && meta.minBucketCosineToOriginal >= newFloor else {
                continue
            }
            driftHaltedUserIDs.remove(userID)
            if meta.driftFloorReached || abs(meta.driftCosineFloor - newFloor) > 1e-6 {
                let updatedMeta = TemplateEvolutionMetadata(
                    evolutionVersion: meta.evolutionVersion,
                    totalUpdatesApplied: meta.totalUpdatesApplied,
                    lastUpdatedAt: meta.lastUpdatedAt,
                    lastUpdatedBucket: meta.lastUpdatedBucket,
                    globalCosineToOriginal: meta.globalCosineToOriginal,
                    minBucketCosineToOriginal: meta.minBucketCosineToOriginal,
                    driftFloorReached: false,
                    driftCosineFloor: newFloor
                )
                let updatedTemplate = SealedIdentityTemplate(
                    schemaVersion: existingEvolved.schemaVersion,
                    userID: existingEvolved.userID,
                    createdAt: existingEvolved.createdAt,
                    providerID: existingEvolved.providerID,
                    usedFewerAngles: existingEvolved.usedFewerAngles,
                    totalSampleCount: existingEvolved.totalSampleCount,
                    bucketEntries: existingEvolved.bucketEntries,
                    globalCentroidEmbedding: existingEvolved.globalCentroidEmbedding,
                    evolutionMetadata: updatedMeta,
                    faceRole: existingEvolved.faceRole
                )
                if (try? templateVault.saveEvolvedTemplate(updatedTemplate)) != nil {
                    evolvedTemplatesByUserID[userID] = updatedTemplate
                }
            }
        }
    }

    /// Returns the remaining seconds before manual Touch ID / password reauthentication is required,
    /// or `nil` when reauthentication timeout is disabled.
    func reauthWindowRemainingSeconds() async -> TimeInterval? {
        ensureLoaded()
        return remainingReauthSeconds(at: nowProvider())
    }

    /// Refreshes the manual-authentication watermark (e.g. after verifying the macOS login password in Setup)
    /// without clearing unrelated failure/spoof lockouts.
    func recordManualAuthWatermark() async {
        ensureLoaded()
        lastManualAuthAt = nowProvider()
        loginSessionToken = loginSessionTokenProvider() ?? loginSessionToken
        if lockoutReason == .reauthTimeout {
            lockoutReason = nil
        }
        hasCountedCurrentReauthTimeout = false
        persistLockoutState()
    }

    // MARK: - UnlockAdjudicating: State, Escrow & Template Lifecycle

    /// Batched readiness snapshot executed in one actor hop and one Keychain check for UI/status consumers.
    func readinessSummary() async -> AdjudicatorReadinessSummary {
        ensureLoaded()
        let now = nowProvider()
        let escrowExists = escrowVault.hasSecret()
        let state: AdjudicatorReadinessState
        if let reason = effectiveLockoutReason(at: now, recordMetricIfExpired: false) {
            state = .lockedOut(reason: reason)
        } else if originalTemplatesByUserID.isEmpty {
            state = .noEnrolledTemplate
        } else if !escrowExists {
            state = .noEscrowedSecret
        } else if calibrator == nil {
            state = .disabled
        } else {
            state = .ready(enrolledUserCount: originalTemplatesByUserID.count)
        }
        let evoStatuses = orderedEnrolledUserRoles().map { entry in
            buildEvolutionStatus(for: entry.userID, resolvedRole: entry.role)
        }
        return AdjudicatorReadinessSummary(
            readinessState: state,
            enrolledUserCount: originalTemplatesByUserID.count,
            hasEscrowedSecret: escrowExists,
            counters: countersState,
            evolutionStatuses: evoStatuses,
            reauthRemainingSeconds: remainingReauthSeconds(at: now)
        )
    }

    func syncState() async -> AdjudicatorReadinessState {
        ensureLoaded()
        if let reason = effectiveLockoutReason(at: nowProvider(), recordMetricIfExpired: true) {
            return .lockedOut(reason: reason)
        }
        guard !originalTemplatesByUserID.isEmpty else {
            return .noEnrolledTemplate
        }
        guard escrowVault.hasSecret() else {
            return .noEscrowedSecret
        }
        guard calibrator != nil else {
            return .disabled
        }
        return .ready(enrolledUserCount: originalTemplatesByUserID.count)
    }

    func counters() async -> AdjudicatorCounters {
        countersState
    }

    func enrolledUserIDs() async -> [UUID] {
        ensureLoaded()
        return orderedEnrolledUserRoles().map(\.userID)
    }

    func storeEscrowedSecret(_ secretData: Data, label: String = "RecognizeMe Unlock Escrow Secret") async throws {
        try escrowVault.storeSecret(secretData, label: label)
    }

    func clearEscrowedSecret() async {
        escrowVault.clearSecret()
    }

    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole = .primary
    ) async throws -> UUID {
        ensureLoaded()
        // If no other template exists yet, normalize role to `.primary`.
        let effectiveRole: EnrolledFaceRole = (originalTemplatesByUserID.isEmpty || (originalTemplatesByUserID.count == 1 && originalTemplatesByUserID[userID] != nil))
            ? .primary
            : faceRole
        let sealed = try templateVault.aggregateAndSaveTemplate(
            userID: userID,
            samples: samples,
            providerID: providerID,
            usedFewerAngles: usedFewerAngles,
            faceRole: effectiveRole
        )
        originalTemplatesByUserID[userID] = sealed
        evolvedTemplatesByUserID.removeValue(forKey: userID)
        driftHaltedUserIDs.remove(userID)
        return userID
    }

    func removeEnrolledTemplate(userID: UUID) async {
        ensureLoaded()
        originalTemplatesByUserID.removeValue(forKey: userID)
        evolvedTemplatesByUserID.removeValue(forKey: userID)
        driftHaltedUserIDs.remove(userID)
        closePendingUpdateSessions(forUserID: userID)
        templateVault.deleteTemplate(userID: userID)
    }

    func resetLockoutAfterPasscodeAuth() async {
        ensureLoaded()
        lockoutReason = nil
        consecutiveFailures = 0
        lastManualAuthAt = nowProvider()
        loginSessionToken = loginSessionTokenProvider() ?? loginSessionToken
        hasCountedCurrentReauthTimeout = false
        persistLockoutState()
    }

    /// Removes the persisted Keychain lockout entry during app uninstall cleanup.
    func clearPersistedLockoutState() async {
        lockoutReason = nil
        consecutiveFailures = 0
        lastManualAuthAt = nil
        loginSessionToken = nil
        hasCountedCurrentReauthTimeout = false
        lockoutStore.clear()
    }

    // MARK: - UnlockAdjudicating: Per-Frame Evaluation & Final Independent Verdict

    func beginAuthenticationOperation(operationID: UUID) async throws {
        ensureLoaded()
        let now = nowProvider()
        if let reason = effectiveLockoutReason(at: now, recordMetricIfExpired: true) {
            throw AdjudicatorError.lockedOut(reason)
        }
        guard calibrator != nil else {
            throw AdjudicatorError.calibrationLUTMissing
        }
        guard !originalTemplatesByUserID.isEmpty else {
            throw AdjudicatorError.noEnrolledTemplates
        }
        guard activeOperations[operationID] == nil else {
            throw AdjudicatorError.operationAlreadyExists
        }
        activeOperations[operationID] = InFlightOperation(operationID: operationID, startedAt: now)
    }

    func submitProbeFrame(_ frame: AdjudicationProbeFrame) async throws -> AdjudicationFrameResponse {
        guard frame.embedding.count == FacePrintOutput.embeddingDimension else {
            throw AdjudicatorError.invalidEmbeddingDimension
        }
        guard var op = activeOperations[frame.operationID] else {
            throw AdjudicatorError.operationNotFound
        }
        guard let activeCalibrator = calibrator else {
            // Fail closed when no calibration LUT is present.
            throw AdjudicatorError.calibrationLUTMissing
        }

        // Normalize probe defensively to guarantee unit norm.
        let (probeUnit, _) = FacePrintVectorMath.l2Normalize(frame.embedding)

        // Score probe against every enrolled user's active template (`evolved ?? original`) strictly inside Adjudication.
        for userID in originalTemplatesByUserID.keys {
            guard let template = activeTemplate(for: userID) else { continue }
            let rawSim = Self.computeMultiBucketTemplateSimilarity(
                probeUnitEmbedding: probeUnit,
                probePose: frame.poseDirection,
                template: template
            )
            op.perUserRawSimilarities[userID, default: []].append(rawSim)
        }

        op.rawQualityScores.append(frame.rawQualityScore)
        op.framesEvaluated += 1
        if !frame.antiSpoofingFramePassed {
            op.antiSpoofAllFramesPassed = false
        }
        op.bufferedFrames.append(BufferedProbeFrame(
            poseDirection: frame.poseDirection,
            unitEmbedding: probeUnit,
            rawQualityScore: frame.rawQualityScore,
            detectionConfidence: frame.detectionConfidence,
            captureQuality: frame.captureQuality,
            isExtremePose: frame.isExtremePose,
            antiSpoofingFramePassed: frame.antiSpoofingFramePassed
        ))

        // Aggregate per-user raw similarities across frames evaluated so far (mean over quorum frames).
        var aggregatedCandidates: [(userID: UUID, rawSimilarity: Float)] = []
        aggregatedCandidates.reserveCapacity(op.perUserRawSimilarities.count)
        for (userID, sims) in op.perUserRawSimilarities where !sims.isEmpty {
            let meanSim = sims.reduce(Float(0), +) / Float(sims.count)
            aggregatedCandidates.append((userID: userID, rawSimilarity: meanSim))
        }

        // Map internally via LUT -> STRICTLY 5-tier discrete `UserIdentityConfidence`.
        // Calibrated floating-point probability NEVER leaves this scope!
        // All enrolled templates (Primary + Alternate Face) unlock the same local macOS user account,
        // so disable multi-user ambiguity margin (`enforceMultiUserAmbiguityMargin: false`).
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
        guard let op = activeOperations.removeValue(forKey: operationID) else {
            if let existing = recordedOutcomes[operationID] {
                return .success(existing)
            }
            return .failure(.notRecorded)
        }

        guard let activeCalibrator = calibrator else {
            let outcome: OperationOutcome = .unlockBlocked(reason: .vaultError)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        let now = nowProvider()

        // 1. Check lockout state first (explicit lockouts + optional reauth timeout).
        if effectiveLockoutReason(at: now, recordMetricIfExpired: true) != nil {
            let outcome: OperationOutcome = .unlockBlocked(reason: .lockedOut)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 2. Check anti-spoofing gate:
        //    - Explicit static-photo replay or PAD rejection strictly rejects unlock and counts toward
        //      `maxConsecutiveFailures` before engaging `.spoofSuspected` lockout.
        //    - Transient multi-frame inconsistency (e.g., user turned head or someone walked past)
        //      fails closed with `.lowAssurance` without prematurely locking out Face Unlock.
        if spoofSuspected || !op.antiSpoofAllFramesPassed {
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
            persistLockoutState()
            let outcome: OperationOutcome = .spoofSuspected(lockoutChange: change)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }
        guard antiSpoofingVerified else {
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
            let outcome: OperationOutcome = .unlockBlocked(reason: .lowAssurance)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 4. Require discrete `.certain` tier + valid enrolled userID.
        guard op.lastDiscreteConfidence.meetsUnlockConfidenceBar,
              let matchedUserID = op.lastMatchedUserID else {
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
            persistLockoutState()
            let outcome: OperationOutcome = .noMatch(lockoutChange: change)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 5. Require configured escrow secret inside the Adjudication Keychain vault.
        guard escrowVault.hasSecret() else {
            let outcome: OperationOutcome = .unlockBlocked(reason: .noSecret)
            recordOutcome(outcome, for: operationID)
            return .success(outcome)
        }

        // 6. All independent Adjudicator gates passed -> issue opaque authorization receipt.
        //    Face unlock intentionally does NOT refresh `lastManualAuthAt` (only Touch ID / password auth does).
        if consecutiveFailures != 0 || lockoutReason != nil {
            consecutiveFailures = 0
            lockoutReason = nil
            persistLockoutState()
        }
        countersState.totalUnlocked += 1
        let receipt = UnlockAuthorizationReceipt(
            receiptID: UUID(),
            operationID: operationID,
            userID: matchedUserID,
            issuedAt: now,
            escrowKeyTag: escrowVault.escrowKeyTag
        )
        let outcome: OperationOutcome = .unlocked(receipt: receipt, matcherAgreed: true)
        recordOutcome(outcome, for: operationID)

        // 7. Arm `updateSessionWindow` (15 s) strictly for `.certain` + anti-spoof-verified unlocks.
        if op.lastDiscreteConfidence == .certain && antiSpoofingVerified && op.antiSpoofAllFramesPassed {
            armUpdateSessionWindow(
                operationID: operationID,
                receiptID: receipt.receiptID,
                userID: matchedUserID,
                openedAt: now,
                confidence: op.lastDiscreteConfidence,
                antiSpoofPassed: true,
                frames: op.bufferedFrames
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
        activeOperations.removeValue(forKey: operationID)
    }

    /// Records a verdict disagreement metric when `DualVerdictCoordinator` observes a mismatch.
    func recordVerdictDisagreement() async {
        countersState.totalVerdictDisagreements += 1
    }

    // MARK: - Post-Unlock Template Evolution (`updateSessionWindow = 15 s`, Anti-Drift Floor = 0.85)

    /// Merges high-quality unlock frames from `operationID` into the separately versioned evolved template
    /// if AND ONLY IF all 4 trigger conditions hold within the 15 s `updateSessionWindow`:
    ///   1. Dual-Verdict agreed AND Adjudicator recorded `.unlocked` with matching `receipt`
    ///   2. Session confidence tier is strictly `.certain`
    ///   3. Anti-spoofing passed on both session & all frames
    ///   4. Participating frames meet capture-side quality gates (`det >= 0.50`, `capQ >= 0.30`, `rawQ >= 0.30`, non-extreme pose)
    func commitTemplateEvolutionUpdate(
        operationID: UUID,
        receipt: UnlockAuthorizationReceipt,
        dualVerdictAgreed: Bool,
        discreteConfidence: UserIdentityConfidence,
        antiSpoofingVerified: Bool
    ) async -> TemplateEvolutionCommitOutcome {
        // Always close and purge the ephemeral pending session upon exit (`commitUpdateWindow` -> `closeUpdateWindow`).
        guard let pending = takePendingUpdateSession(operationID: operationID) else {
            return .skipped(reason: "update_window_missing_or_expired")
        }

        let userID = pending.userID
        guard let original = originalTemplatesByUserID[userID] else {
            return .skipped(reason: "original_template_missing")
        }

        // Gate 0: updateSessionWindow (15 s) deadline check
        let now = nowProvider()
        guard now <= pending.expiresAt else {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "window_timeout",
                bucket: nil,
                evolutionVersion: currentEvolutionVersion(for: userID),
                appliedWeight: nil,
                bucketCosineBefore: nil,
                bucketCosineAfter: nil,
                globalCosineBefore: nil,
                globalCosineAfter: nil,
                detail: "updateSessionWindow(\(Int(evolutionPolicy.updateSessionWindowSeconds))s) expired before commit"
            )
            return .skipped(reason: "update_window_expired")
        }

        // Gate 1: Dual-Verdict agreement + matching recorded Adjudicator `.unlocked` receipt
        guard dualVerdictAgreed,
              case .unlocked(let recordedReceipt, _) = recordedOutcomes[operationID],
              recordedReceipt.receiptID == receipt.receiptID,
              recordedReceipt.userID == userID,
              pending.receiptID == receipt.receiptID else {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "rejected_gate",
                bucket: nil,
                evolutionVersion: currentEvolutionVersion(for: userID),
                appliedWeight: nil,
                bucketCosineBefore: nil,
                bucketCosineAfter: nil,
                globalCosineBefore: nil,
                globalCosineAfter: nil,
                detail: "dual_verdict_or_receipt_mismatch"
            )
            return .skipped(reason: "dual_verdict_not_agreed")
        }

        // Gate 2: Strictly highest discrete confidence tier (`.certain`)
        guard discreteConfidence == .certain && pending.adjudicatorConfidence == .certain else {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "rejected_gate",
                bucket: nil,
                evolutionVersion: currentEvolutionVersion(for: userID),
                appliedWeight: nil,
                bucketCosineBefore: nil,
                bucketCosineAfter: nil,
                globalCosineBefore: nil,
                globalCosineAfter: nil,
                detail: "confidence_not_certain(caller=\(discreteConfidence.rawValue),adj=\(pending.adjudicatorConfidence.rawValue))"
            )
            return .skipped(reason: "confidence_below_certain")
        }

        // Gate 3: Anti-spoofing verified across session and all frames
        guard antiSpoofingVerified && pending.antiSpoofAllFramesPassed else {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "rejected_gate",
                bucket: nil,
                evolutionVersion: currentEvolutionVersion(for: userID),
                appliedWeight: nil,
                bucketCosineBefore: nil,
                bucketCosineAfter: nil,
                globalCosineBefore: nil,
                globalCosineAfter: nil,
                detail: "anti_spoofing_not_verified"
            )
            return .skipped(reason: "anti_spoof_not_verified")
        }

        // Gate 3.5: Already halted at anti-drift floor -> stop updating until re-enrollment or rollback
        if driftHaltedUserIDs.contains(userID) || evolvedTemplatesByUserID[userID]?.evolutionMetadata?.driftFloorReached == true {
            let status = buildEvolutionStatus(for: userID)
            return .haltedDriftFloor(
                status: status,
                attemptedBucket: status.lastUpdatedBucket ?? .center,
                candidateCosineToOriginal: status.minBucketCosineToOriginal
            )
        }

        // Gate 4: Filter participating frames using Capture-side quality thresholds
        let qualifiedFrames = pending.frames.filter { frame in
            guard frame.antiSpoofingFramePassed,
                  !frame.isExtremePose,
                  frame.poseDirection != nil,
                  frame.rawQualityScore >= evolutionPolicy.minRawQualityScore else {
                return false
            }
            if let det = frame.detectionConfidence, det < evolutionPolicy.minDetectionConfidence {
                return false
            }
            if let capQ = frame.captureQuality, capQ < evolutionPolicy.minCaptureQuality {
                return false
            }
            // Require explicit capture-side confidence & quality metrics to be present and passing!
            guard frame.detectionConfidence != nil, frame.captureQuality != nil else {
                return false
            }
            return true
        }

        guard !qualifiedFrames.isEmpty else {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "rejected_gate",
                bucket: nil,
                evolutionVersion: currentEvolutionVersion(for: userID),
                appliedWeight: nil,
                bucketCosineBefore: nil,
                bucketCosineAfter: nil,
                globalCosineBefore: nil,
                globalCosineAfter: nil,
                detail: "no_frames_passed_capture_quality_gates(total=\(pending.frames.count))"
            )
            return .skipped(reason: "frames_below_capture_quality_gate")
        }

        // Group qualified frames by pose bucket (V4 9-bucket table).
        var framesByBucket: [FacePoseDirection: [BufferedProbeFrame]] = [:]
        for f in qualifiedFrames {
            if let dir = f.poseDirection {
                framesByBucket[dir, default: []].append(f)
            }
        }

        let currentActive = activeTemplate(for: userID) ?? original
        let originalByDir = Dictionary(uniqueKeysWithValues: original.bucketEntries.map { ($0.direction, $0) })
        var updatedByDir = Dictionary(uniqueKeysWithValues: currentActive.bucketEntries.map { ($0.direction, $0) })

        let globalCosineBefore = FacePrintVectorMath.cosineSimilarity(
            currentActive.globalCentroidEmbedding,
            original.globalCentroidEmbedding
        )

        var lastAppliedWeight: Float = 0.0
        var updatedBuckets: [FacePoseDirection] = []
        var bucketDriftTrace: [(dir: FacePoseDirection, before: Float, after: Float, weight: Float)] = []

        // Evaluate candidate updates for every populated bucket in this unlock session.
        for direction in FacePoseDirection.allCases {
            guard let bucketFrames = framesByBucket[direction], !bucketFrames.isEmpty else { continue }
            guard let meanProbe = FacePrintVectorMath.meanAndNormalize(bucketFrames.map(\.unitEmbedding)) else { continue }

            let originalEntry = originalByDir[direction]
            let originalRefVec = originalEntry?.aggregatedEmbedding ?? original.globalCentroidEmbedding
            let existingEntry = updatedByDir[direction]
            let currentVec = existingEntry?.aggregatedEmbedding ?? currentActive.globalCentroidEmbedding
            // Anchor single-update merge weight to the original enrollment bucket count (`N_orig`, floor 5),
            // keeping steady-state EMA `w <= min(0.08, 0.5 / (max(N_orig, 5) + 1))` without freezing after many unlocks.
            let baselineBucketCount = originalEntry?.sampleCount ?? 0

            // Single-update weight capped at <= 1/2 of one new enrollment sample (`0.5 / (max(N_orig, 5) + 1)`, <= 0.08).
            let weight = evolutionPolicy.mergeWeight(forBucketSampleCount: baselineBucketCount)
            let beforeBucketCosine = FacePrintVectorMath.cosineSimilarity(currentVec, originalRefVec)

            var blended = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
            let keep = 1.0 - weight
            for i in 0..<FacePrintOutput.embeddingDimension {
                blended[i] = keep * currentVec[i] + weight * meanProbe[i]
            }
            let (candidateVec, _) = FacePrintVectorMath.l2Normalize(blended)
            let afterBucketCosine = FacePrintVectorMath.cosineSimilarity(candidateVec, originalRefVec)

            // Anti-drift floor check (bucket level): if candidate crosses below floor (`0.85`), HALT immediately!
            if afterBucketCosine < evolutionPolicy.driftCosineFloor {
                markDriftFloorReached(
                    userID: userID,
                    original: original,
                    currentActive: currentActive,
                    attemptedBucket: direction,
                    operationID: operationID,
                    beforeBucketCosine: beforeBucketCosine,
                    candidateBucketCosine: afterBucketCosine,
                    globalCosineBefore: globalCosineBefore,
                    weight: weight
                )
                let status = buildEvolutionStatus(for: userID)
                return .haltedDriftFloor(
                    status: status,
                    attemptedBucket: direction,
                    candidateCosineToOriginal: afterBucketCosine
                )
            }

            let meanRawQ = bucketFrames.reduce(Float(0)) { $0 + $1.rawQualityScore } / Float(bucketFrames.count)
            let meanCapQ = bucketFrames.compactMap(\.captureQuality).reduce(0.0, +) / Double(bucketFrames.count)
            let meanDetC = bucketFrames.compactMap(\.detectionConfidence).reduce(0.0, +) / Double(bucketFrames.count)

            let nextEntry: BucketTemplateEntry
            if let prev = existingEntry {
                nextEntry = BucketTemplateEntry(
                    direction: direction,
                    aggregatedEmbedding: candidateVec,
                    sampleCount: prev.sampleCount + 1,
                    meanRawQualityScore: keep * prev.meanRawQualityScore + weight * meanRawQ,
                    meanCaptureQuality: Double(keep) * prev.meanCaptureQuality + Double(weight) * meanCapQ,
                    meanDetectionConfidence: Double(keep) * prev.meanDetectionConfidence + Double(weight) * meanDetC
                )
            } else {
                nextEntry = BucketTemplateEntry(
                    direction: direction,
                    aggregatedEmbedding: candidateVec,
                    sampleCount: 1,
                    meanRawQualityScore: meanRawQ,
                    meanCaptureQuality: meanCapQ,
                    meanDetectionConfidence: meanDetC
                )
            }

            updatedByDir[direction] = nextEntry
            updatedBuckets.append(direction)
            lastAppliedWeight = weight
            bucketDriftTrace.append((dir: direction, before: beforeBucketCosine, after: afterBucketCosine, weight: weight))
        }

        guard !updatedBuckets.isEmpty else {
            return .skipped(reason: "no_bucket_updates_produced")
        }

        let orderedEntries = FacePoseDirection.allCases.compactMap { updatedByDir[$0] }
        guard let candidateGlobalCentroid = FacePrintVectorMath.meanAndNormalize(orderedEntries.map(\.aggregatedEmbedding)) else {
            return .skipped(reason: "centroid_normalization_failed")
        }

        let globalCosineAfter = FacePrintVectorMath.cosineSimilarity(
            candidateGlobalCentroid,
            original.globalCentroidEmbedding
        )

        // Anti-drift floor check (global centroid level): if global cosine crosses below `0.85`, HALT immediately!
        if globalCosineAfter < evolutionPolicy.driftCosineFloor {
            let primaryBucket = updatedBuckets.first ?? .center
            let trace = bucketDriftTrace.first
            markDriftFloorReached(
                userID: userID,
                original: original,
                currentActive: currentActive,
                attemptedBucket: primaryBucket,
                operationID: operationID,
                beforeBucketCosine: trace?.before ?? globalCosineBefore,
                candidateBucketCosine: globalCosineAfter,
                globalCosineBefore: globalCosineBefore,
                weight: lastAppliedWeight
            )
            let status = buildEvolutionStatus(for: userID)
            return .haltedDriftFloor(
                status: status,
                attemptedBucket: primaryBucket,
                candidateCosineToOriginal: globalCosineAfter
            )
        }

        // Compute minimum per-bucket cosine across all buckets vs original baseline.
        let minBucketCosine = Self.computeMinBucketCosineToOriginal(
            candidateEntries: orderedEntries,
            original: original
        )

        let prevMeta = evolvedTemplatesByUserID[userID]?.evolutionMetadata
        let nextVersion = (prevMeta?.evolutionVersion ?? 0) + 1
        let nextTotalUpdates = (prevMeta?.totalUpdatesApplied ?? 0) + 1
        let primaryBucket = updatedBuckets.last ?? .center

        let nextMeta = TemplateEvolutionMetadata(
            evolutionVersion: nextVersion,
            totalUpdatesApplied: nextTotalUpdates,
            lastUpdatedAt: now,
            lastUpdatedBucket: primaryBucket,
            globalCosineToOriginal: globalCosineAfter,
            minBucketCosineToOriginal: minBucketCosine,
            driftFloorReached: false,
            driftCosineFloor: evolutionPolicy.driftCosineFloor
        )

        let evolvedTemplate = SealedIdentityTemplate(
            schemaVersion: 2,
            userID: userID,
            createdAt: currentActive.createdAt,
            providerID: currentActive.providerID,
            usedFewerAngles: currentActive.usedFewerAngles,
            totalSampleCount: orderedEntries.reduce(0) { $0 + $1.sampleCount },
            bucketEntries: orderedEntries,
            globalCentroidEmbedding: candidateGlobalCentroid,
            evolutionMetadata: nextMeta,
            faceRole: original.faceRole
        )

        do {
            try templateVault.saveEvolvedTemplate(evolvedTemplate)
            evolvedTemplatesByUserID[userID] = evolvedTemplate
        } catch {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "persist_failed",
                bucket: primaryBucket,
                evolutionVersion: nextVersion - 1,
                appliedWeight: lastAppliedWeight,
                bucketCosineBefore: bucketDriftTrace.last?.before,
                bucketCosineAfter: bucketDriftTrace.last?.after,
                globalCosineBefore: globalCosineBefore,
                globalCosineAfter: globalCosineAfter,
                detail: "vault_save_error=\(error.localizedDescription)"
            )
            return .skipped(reason: "vault_persist_failed")
        }

        // Audit every updated bucket (time, bucket, before/after cosine to original — ZERO images!).
        for item in bucketDriftTrace {
            appendAudit(
                userID: userID,
                operationID: operationID,
                outcome: "updated",
                bucket: item.dir,
                evolutionVersion: nextVersion,
                appliedWeight: item.weight,
                bucketCosineBefore: item.before,
                bucketCosineAfter: item.after,
                globalCosineBefore: globalCosineBefore,
                globalCosineAfter: globalCosineAfter,
                detail: "merged_high_quality_unlock_frames(buckets=\(updatedBuckets.map(\.shortLabel).joined(separator: ",")))"
            )
        }

        let status = buildEvolutionStatus(for: userID)
        return .updated(
            status: status,
            updatedBuckets: updatedBuckets,
            appliedWeight: lastAppliedWeight,
            beforeGlobalCosine: globalCosineBefore,
            afterGlobalCosine: globalCosineAfter
        )
    }

    func templateEvolutionStatuses() async -> [TemplateEvolutionStatus] {
        ensureLoaded()
        return orderedEnrolledUserRoles().map { entry in
            buildEvolutionStatus(for: entry.userID, resolvedRole: entry.role)
        }
    }

    func rollbackTemplateToOriginal(userID: UUID) async throws -> TemplateEvolutionStatus {
        ensureLoaded()
        let prevVersion = currentEvolutionVersion(for: userID)
        let prevGlobalCos = activeTemplate(for: userID).flatMap { active in
            originalTemplatesByUserID[userID].map { orig in
                FacePrintVectorMath.cosineSimilarity(active.globalCentroidEmbedding, orig.globalCentroidEmbedding)
            }
        }

        let restoredOriginal = try templateVault.rollbackToOriginal(userID: userID)
        originalTemplatesByUserID[userID] = restoredOriginal
        evolvedTemplatesByUserID.removeValue(forKey: userID)
        driftHaltedUserIDs.remove(userID)
        closePendingUpdateSessions(forUserID: userID)

        appendAudit(
            userID: userID,
            operationID: nil,
            outcome: "rolled_back",
            bucket: nil,
            evolutionVersion: 0,
            appliedWeight: nil,
            bucketCosineBefore: nil,
            bucketCosineAfter: nil,
            globalCosineBefore: prevGlobalCos,
            globalCosineAfter: 1.0,
            detail: "rolled_back_from_v\(prevVersion)_to_immutable_original"
        )

        return buildEvolutionStatus(for: userID)
    }

    // MARK: - Verification Helpers (Strictly Digest-Only — Zero Raw Embeddings Leave Adjudication!)

    /// Returns SHA-256 hex digest of the active template embeddings (used to verify exact bitwise rollback).
    func activeTemplateBitwiseDigestHex(userID: UUID) async -> String? {
        ensureLoaded()
        return activeTemplate(for: userID)?.embeddingBitwiseSHA256Hex()
    }

    /// Returns SHA-256 hex digest of the immutable original template embeddings.
    func originalTemplateBitwiseDigestHex(userID: UUID) async -> String? {
        ensureLoaded()
        return originalTemplatesByUserID[userID]?.embeddingBitwiseSHA256Hex()
    }

    /// Returns cosine similarity of an arbitrary probe vector against the active template's bucket
    /// for acceptance testing (gradual shift convergence check).
    func activeBucketSimilarityForVerification(userID: UUID, direction: FacePoseDirection, probeEmbedding: [Float]) async -> Float? {
        ensureLoaded()
        guard let active = activeTemplate(for: userID) else { return nil }
        let (unit, _) = FacePrintVectorMath.l2Normalize(probeEmbedding)
        let vec = active.bucketEntries.first(where: { $0.direction == direction })?.aggregatedEmbedding
            ?? active.globalCentroidEmbedding
        return FacePrintVectorMath.cosineSimilarity(unit, vec)
    }

    // MARK: - Private Evolution & Window Helpers

    private func activeTemplate(for userID: UUID) -> SealedIdentityTemplate? {
        evolvedTemplatesByUserID[userID] ?? originalTemplatesByUserID[userID]
    }

    private func currentEvolutionVersion(for userID: UUID) -> Int {
        evolvedTemplatesByUserID[userID]?.evolutionMetadata?.evolutionVersion ?? 0
    }

    private func armUpdateSessionWindow(
        operationID: UUID,
        receiptID: UUID,
        userID: UUID,
        openedAt: Date,
        confidence: UserIdentityConfidence,
        antiSpoofPassed: Bool,
        frames: [BufferedProbeFrame]
    ) {
        let windowSec = max(1.0, evolutionPolicy.updateSessionWindowSeconds)
        let expiresAt = openedAt.addingTimeInterval(windowSec)

        // Cancel any stale pending session with the same operationID.
        if let existing = pendingUpdateSessions.removeValue(forKey: operationID) {
            existing.timeoutTask?.cancel()
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(windowSec))
            guard !Task.isCancelled, let self else { return }
            await self.expireUpdateSessionWindow(operationID: operationID)
        }

        pendingUpdateSessions[operationID] = PendingUpdateSession(
            operationID: operationID,
            receiptID: receiptID,
            userID: userID,
            openedAt: openedAt,
            expiresAt: expiresAt,
            adjudicatorConfidence: confidence,
            antiSpoofAllFramesPassed: antiSpoofPassed,
            frames: frames,
            timeoutTask: timeoutTask
        )
    }

    private func expireUpdateSessionWindow(operationID: UUID) {
        guard let expired = pendingUpdateSessions.removeValue(forKey: operationID) else { return }
        expired.timeoutTask?.cancel()
        appendAudit(
            userID: expired.userID,
            operationID: operationID,
            outcome: "window_timeout",
            bucket: nil,
            evolutionVersion: currentEvolutionVersion(for: expired.userID),
            appliedWeight: nil,
            bucketCosineBefore: nil,
            bucketCosineAfter: nil,
            globalCosineBefore: nil,
            globalCosineAfter: nil,
            detail: "closeUpdateWindow(reason:timeout)"
        )
    }

    private func takePendingUpdateSession(operationID: UUID) -> PendingUpdateSession? {
        guard let session = pendingUpdateSessions.removeValue(forKey: operationID) else { return nil }
        session.timeoutTask?.cancel()
        return session
    }

    private func closePendingUpdateSessions(forUserID userID: UUID) {
        let matchingIDs = pendingUpdateSessions.values.filter { $0.userID == userID }.map(\.operationID)
        for id in matchingIDs {
            if let s = pendingUpdateSessions.removeValue(forKey: id) {
                s.timeoutTask?.cancel()
            }
        }
    }

    private func markDriftFloorReached(
        userID: UUID,
        original: SealedIdentityTemplate,
        currentActive: SealedIdentityTemplate,
        attemptedBucket: FacePoseDirection,
        operationID: UUID,
        beforeBucketCosine: Float,
        candidateBucketCosine: Float,
        globalCosineBefore: Float,
        weight: Float
    ) {
        driftHaltedUserIDs.insert(userID)

        // Persist the halted flag on the evolved template (WITHOUT modifying its embeddings, so it stays >= 0.85!).
        if let existingEvolved = evolvedTemplatesByUserID[userID] {
            let prev = existingEvolved.evolutionMetadata ?? .originalBaseline(driftFloor: evolutionPolicy.driftCosineFloor)
            let haltedMeta = TemplateEvolutionMetadata(
                evolutionVersion: prev.evolutionVersion,
                totalUpdatesApplied: prev.totalUpdatesApplied,
                lastUpdatedAt: prev.lastUpdatedAt,
                lastUpdatedBucket: prev.lastUpdatedBucket,
                globalCosineToOriginal: prev.globalCosineToOriginal,
                minBucketCosineToOriginal: prev.minBucketCosineToOriginal,
                driftFloorReached: true,
                driftCosineFloor: evolutionPolicy.driftCosineFloor
            )
            let haltedCopy = SealedIdentityTemplate(
                schemaVersion: existingEvolved.schemaVersion,
                userID: existingEvolved.userID,
                createdAt: existingEvolved.createdAt,
                providerID: existingEvolved.providerID,
                usedFewerAngles: existingEvolved.usedFewerAngles,
                totalSampleCount: existingEvolved.totalSampleCount,
                bucketEntries: existingEvolved.bucketEntries,
                globalCentroidEmbedding: existingEvolved.globalCentroidEmbedding,
                evolutionMetadata: haltedMeta,
                faceRole: existingEvolved.faceRole ?? original.faceRole
            )
            evolvedTemplatesByUserID[userID] = haltedCopy
            try? templateVault.saveEvolvedTemplate(haltedCopy)
        }

        appendAudit(
            userID: userID,
            operationID: operationID,
            outcome: "halted_drift_floor",
            bucket: attemptedBucket,
            evolutionVersion: currentEvolutionVersion(for: userID),
            appliedWeight: weight,
            bucketCosineBefore: beforeBucketCosine,
            bucketCosineAfter: candidateBucketCosine,
            globalCosineBefore: globalCosineBefore,
            globalCosineAfter: globalCosineBefore,
            detail: String(format: "candidate_cosine=%.4f_below_floor=%.2f_halted_recommend_reenroll", candidateBucketCosine, evolutionPolicy.driftCosineFloor)
        )
    }

    /// Returns enrolled templates in deterministic slot order (`primary` first, then `alternate`).
    /// When only 1 template exists, it always resolves as `.primary` (automatically promoting an
    /// alternate face if the previous primary was removed).
    private func orderedEnrolledUserRoles() -> [(userID: UUID, role: EnrolledFaceRole)] {
        let sorted = originalTemplatesByUserID.values.sorted { lhs, rhs in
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
        resolvedRole: EnrolledFaceRole? = nil
    ) -> TemplateEvolutionStatus {
        let role = resolvedRole ?? resolvedFaceRole(for: userID)
        guard let original = originalTemplatesByUserID[userID] else {
            return TemplateEvolutionStatus(
                userID: userID,
                faceRole: role,
                createdAt: nil,
                hasOriginalTemplate: false,
                hasEvolvedTemplate: false,
                evolutionVersion: 0,
                totalUpdatesApplied: 0,
                lastUpdatedAt: nil,
                lastUpdatedBucket: nil,
                globalCosineToOriginal: 1.0,
                minBucketCosineToOriginal: 1.0,
                driftFloorReached: false,
                driftCosineFloor: evolutionPolicy.driftCosineFloor
            )
        }

        if let evolved = evolvedTemplatesByUserID[userID] {
            let globalCos = FacePrintVectorMath.cosineSimilarity(
                evolved.globalCentroidEmbedding,
                original.globalCentroidEmbedding
            )
            let minBucketCos = Self.computeMinBucketCosineToOriginal(
                candidateEntries: evolved.bucketEntries,
                original: original
            )
            let meta = evolved.evolutionMetadata
            let halted = driftHaltedUserIDs.contains(userID) || (meta?.driftFloorReached == true)
            return TemplateEvolutionStatus(
                userID: userID,
                faceRole: role,
                createdAt: original.createdAt,
                hasOriginalTemplate: true,
                hasEvolvedTemplate: true,
                evolutionVersion: meta?.evolutionVersion ?? 1,
                totalUpdatesApplied: meta?.totalUpdatesApplied ?? 1,
                lastUpdatedAt: meta?.lastUpdatedAt,
                lastUpdatedBucket: meta?.lastUpdatedBucket,
                globalCosineToOriginal: globalCos,
                minBucketCosineToOriginal: minBucketCos,
                driftFloorReached: halted,
                driftCosineFloor: evolutionPolicy.driftCosineFloor
            )
        }

        return TemplateEvolutionStatus(
            userID: userID,
            faceRole: role,
            createdAt: original.createdAt,
            hasOriginalTemplate: true,
            hasEvolvedTemplate: false,
            evolutionVersion: 0,
            totalUpdatesApplied: 0,
            lastUpdatedAt: nil,
            lastUpdatedBucket: nil,
            globalCosineToOriginal: 1.0,
            minBucketCosineToOriginal: 1.0,
            driftFloorReached: driftHaltedUserIDs.contains(userID),
            driftCosineFloor: evolutionPolicy.driftCosineFloor
        )
    }

    private static func computeMinBucketCosineToOriginal(
        candidateEntries: [BucketTemplateEntry],
        original: SealedIdentityTemplate
    ) -> Float {
        let origByDir = Dictionary(uniqueKeysWithValues: original.bucketEntries.map { ($0.direction, $0.aggregatedEmbedding) })
        var minCos: Float = 1.0
        for entry in candidateEntries {
            let ref = origByDir[entry.direction] ?? original.globalCentroidEmbedding
            let cos = FacePrintVectorMath.cosineSimilarity(entry.aggregatedEmbedding, ref)
            if cos < minCos { minCos = cos }
        }
        return minCos
    }

    private func appendAudit(
        userID: UUID,
        operationID: UUID?,
        outcome: String,
        bucket: FacePoseDirection?,
        evolutionVersion: Int,
        appliedWeight: Float?,
        bucketCosineBefore: Float?,
        bucketCosineAfter: Float?,
        globalCosineBefore: Float?,
        globalCosineAfter: Float?,
        detail: String
    ) {
        let record = TemplateEvolutionAuditRecord(
            id: UUID(),
            timestampISO8601: RecognizeMeDateFormatting.iso8601String(),
            userID: userID,
            operationID: operationID,
            outcome: outcome,
            bucket: bucket,
            evolutionVersion: evolutionVersion,
            appliedWeight: appliedWeight,
            bucketCosineBeforeToOriginal: bucketCosineBefore,
            bucketCosineAfterToOriginal: bucketCosineAfter,
            globalCosineBeforeToOriginal: globalCosineBefore,
            globalCosineAfterToOriginal: globalCosineAfter,
            driftFloor: evolutionPolicy.driftCosineFloor,
            detail: detail
        )
        auditLog.append(record)
    }

    // MARK: - Canonical Multi-Bucket Template Similarity Metric

    /// Computes raw cosine similarity of a probe embedding against a multi-bucket enrolled template:
    /// evaluates all enrolled bucket prototypes + global centroid and returns the best (maximum)
    /// cosine similarity in `[-1, 1]`. Identical metric is used during self-calibration so the
    /// LUT reflects exact runtime multi-bucket scoring distribution!
    nonisolated static func computeMultiBucketTemplateSimilarity(
        probeUnitEmbedding: [Float],
        probePose: FacePoseDirection?,
        template: SealedIdentityTemplate
    ) -> Float {
        var bestSim = FacePrintVectorMath.cosineSimilarity(
            probeUnitEmbedding,
            template.globalCentroidEmbedding
        )

        for entry in template.bucketEntries {
            let sim = FacePrintVectorMath.cosineSimilarity(
                probeUnitEmbedding,
                entry.aggregatedEmbedding
            )
            if sim > bestSim {
                bestSim = sim
            }
        }
        return bestSim
    }
}
