// SPDX-License-Identifier: GPL-3.0-only
//
//  AdjudicationBoundary.swift
//  RecognizeMe
//
//  Cross-Verdict Boundary Contract:
//    1. No calibrated floating-point probability crosses this boundary.
//    2. Across the Matching <-> Adjudication boundary, only:
//         - 5-tier discrete confidence enum `UserIdentityConfidence`
//           (`certain`, `known`, `unsure1`, `unsureN`, `unknown`)
//         - Raw quality / feature confidence score (`rawQualityScore: Float`)
//         - Raw probe `FacePrint` (512-d L2-norm embedding + raw confidence)
//         - Capture-side frame quality, single-person face count, per-frame PAD pass flag
//         - Operation UUIDs, matched user UUID, discrete lockout/verdict enums
//    3. Enrolled biometric templates (`static`, `confirmedDynamic`, `inferredDynamic`) and
//       password/unlock secret escrow never cross this boundary; they reside exclusively inside
//       `RecognizeMe/Pipeline/Adjudication/`.
//

import Foundation

// MARK: - 5-Tier Discrete Confidence

/// Exact 5 discrete identity confidence tiers crossing the verdict boundary.
/// Calibrated floating-point probabilities NEVER leave the Adjudicator/Calibrator module.
nonisolated enum UserIdentityConfidence: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case certain
    case known
    case unsure1
    case unsureN
    case unknown

    /// Ordered rank for discrete policy checks (`unknown = 0 ... certain = 4`).
    var ordinalRank: Int {
        switch self {
        case .unknown: return 0
        case .unsureN: return 1
        case .unsure1: return 2
        case .known:   return 3
        case .certain: return 4
        }
    }

    /// Whether this discrete confidence tier qualifies as an identity match for convenience unlock.
    var meetsUnlockConfidenceBar: Bool {
        self == .certain
    }
}

// MARK: - Probe Payload (Matching -> Adjudication)

/// Raw per-frame probe feature sent from the Matching module to the Adjudication module.
/// Contains ONLY raw model outputs (`embedding`, `rawQualityScore`) and capture-side frame-gate
/// attributes (`detectionConfidence`, `captureQuality`, `poseDirection`, `detectedFaceCount`,
/// `perFrameLivenessPassed`) — zero calibrated probability.
nonisolated struct AdjudicationProbeFrame: Sendable {
    let operationID: UUID
    let frameIndex: Int
    let timestamp: TimeInterval
    let embedding: [Float]
    let rawQualityScore: Float
    let poseDirection: FacePoseDirection?
    /// Session-level anti-spoof ingestion pass flag (used by Adjudicator fail-closed spoof gate).
    let antiSpoofingFramePassed: Bool
    /// Per-frame neural PAD liveness verdict (`logCosine >= scoreThreshold`), used to gate
    /// individual candidate frames for dynamic observation buffering and donation.
    /// When `nil` (legacy callers / unit tests), falls back to `antiSpoofingFramePassed`.
    let perFrameLivenessPassed: Bool?
    /// Total number of faces detected by Vision in this camera frame (`1` required for evolution;
    /// `!= 1`, e.g. `>= 2`, invalidates the entire active confirmation update window).
    let detectedFaceCount: Int
    /// Capture-side Vision face detection confidence (`0...1`, gate `>= 0.50`).
    let detectionConfidence: Double?
    /// Capture-side Vision face capture quality (`0...1`, gate `>= 0.30`).
    let captureQuality: Double?
    /// Whether head pose exceeded the V4 outer envelope (`PoseBucketClassifier.isExtremePose`).
    let isExtremePose: Bool
    /// Origin camera source (`builtIn`, `appleDisplay`, or `external`). External sources disable
    /// automatic `inferredDynamic` donations while keeping `confirmedDynamic` manual confirmation.
    let cameraSource: CameraSourceKind

    init(
        operationID: UUID,
        frameIndex: Int,
        timestamp: TimeInterval,
        embedding: [Float],
        rawQualityScore: Float,
        poseDirection: FacePoseDirection?,
        antiSpoofingFramePassed: Bool,
        detectionConfidence: Double? = nil,
        captureQuality: Double? = nil,
        isExtremePose: Bool = false,
        detectedFaceCount: Int = 1,
        perFrameLivenessPassed: Bool? = nil,
        cameraSource: CameraSourceKind = .builtIn
    ) {
        self.operationID = operationID
        self.frameIndex = frameIndex
        self.timestamp = timestamp
        self.embedding = embedding
        self.rawQualityScore = rawQualityScore
        self.poseDirection = poseDirection
        self.antiSpoofingFramePassed = antiSpoofingFramePassed
        self.perFrameLivenessPassed = perFrameLivenessPassed
        self.detectedFaceCount = detectedFaceCount
        self.detectionConfidence = detectionConfidence
        self.captureQuality = captureQuality
        self.isExtremePose = isExtremePose
        self.cameraSource = cameraSource
    }
}

/// Enrollment sample feature submitted by `EnrollmentSession` to `UnlockAdjudicator` for
/// read-only `static` template aggregation inside the vault (template never returns across the boundary).
nonisolated struct EnrollmentFeatureSample: Sendable {
    let direction: FacePoseDirection
    let embedding: [Float]
    let rawQualityScore: Float
    let captureQuality: Double
    let detectionConfidence: Double
}

// MARK: - Discrete Evaluation Response (Adjudication -> Matching)

/// Per-frame / quorum evaluation returned from Adjudication to Matching.
/// STRICTLY discrete confidence tier + raw quality score — ZERO calibrated probability float!
nonisolated struct AdjudicationFrameResponse: Equatable, Sendable {
    let operationID: UUID
    let matchedUserID: UUID?
    let discreteConfidence: UserIdentityConfidence
    let rawQualityScore: Float
    let framesEvaluated: Int
    let quorumFramesRequired: Int
    let quorumReached: Bool
}

// MARK: - Unlock Adjudication Outcome

nonisolated enum UnlockBlockReason: String, Codable, Equatable, Hashable, Sendable {
    case lockedOut
    case lowAssurance
    case noSecret
    case noUnlockChannel
    case malformedIdentity
    case antiSpoofRace
    case vaultError
}

nonisolated enum LockoutStateChange: String, Codable, Equatable, Hashable, Sendable {
    case engaged
    case alreadyEngaged
    case unchanged
}

nonisolated enum AdjudicatorLockoutReason: String, Codable, Equatable, Hashable, Sendable {
    case consecutiveFailures
    case spoofSuspected
    case system
    case reauthTimeout
    case passcode
}

/// Explicit periodic-reauthentication policy state.
/// Distinguishes `.uninitialized` (startup policy not yet applied -> strictly fail-closed)
/// from `.disabled` (explicitly configured Off / `0`) and `.enabled(seconds:)`.
nonisolated enum ReauthTimeoutPolicy: Equatable, Sendable {
    case uninitialized
    case disabled
    case enabled(seconds: TimeInterval)

    static func fromConfiguredSeconds(_ raw: TimeInterval) -> ReauthTimeoutPolicy {
        if raw.isFinite && raw > 0.0 {
            return .enabled(seconds: raw)
        }
        return .disabled
    }

    var isInitialized: Bool {
        self != .uninitialized
    }

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    var configuredTimeoutSeconds: TimeInterval? {
        switch self {
        case .uninitialized:
            return nil
        case .disabled:
            return 0.0
        case .enabled(let seconds):
            return seconds
        }
    }
}

/// Opaque single-use unlock authorization receipt issued ONLY when Adjudicator grants unlock.
/// Does not leak the raw escrowed master secret unless explicitly redeemed by an authorized unlock consumer.
nonisolated struct UnlockAuthorizationReceipt: Equatable, Sendable {
    let receiptID: UUID
    let operationID: UUID
    let userID: UUID
    let issuedAt: Date
    let issuedAtMonotonicSeconds: TimeInterval?
    let escrowKeyTag: String

    init(
        receiptID: UUID,
        operationID: UUID,
        userID: UUID,
        issuedAt: Date,
        issuedAtMonotonicSeconds: TimeInterval? = RecognizeMeMonotonicClock.continuousSeconds(),
        escrowKeyTag: String
    ) {
        self.receiptID = receiptID
        self.operationID = operationID
        self.userID = userID
        self.issuedAt = issuedAt
        self.issuedAtMonotonicSeconds = issuedAtMonotonicSeconds
        self.escrowKeyTag = escrowKeyTag
    }
}

/// Independent unlock verdict recorded inside `UnlockAdjudicator`.
nonisolated enum OperationOutcome: Equatable, Sendable {
    case unlocked(receipt: UnlockAuthorizationReceipt, matcherAgreed: Bool)
    case unlockBlocked(reason: UnlockBlockReason)
    case noMatch(lockoutChange: LockoutStateChange)
    case spoofSuspected(lockoutChange: LockoutStateChange)

    var isUnlocked: Bool {
        if case .unlocked = self { return true }
        return false
    }
}

/// Unavailable lookup states (all fail-closed).
nonisolated enum OutcomeUnavailable: Error, Equatable, Sendable {
    case adjudicatorUnreachable(cause: String)
    case notRecorded
    case inFlight
}

/// Overall adjudicator readiness state.
nonisolated enum AdjudicatorReadinessState: Equatable, Sendable {
    case ready(enrolledUserCount: Int)
    case noEnrolledTemplate
    case vaultUnavailable
    case noEscrowedSecret
    case lockedOut(reason: AdjudicatorLockoutReason)
    case disabled
}

/// Lockout and failure counters.
nonisolated struct AdjudicatorCounters: Codable, Equatable, Sendable {
    var lockoutConsecutiveFailures: UInt64 = 0
    var lockoutSpoofSuspected: UInt64 = 0
    var lockoutSystem: UInt64 = 0
    var lockoutReauthTimeout: UInt64 = 0
    var totalUnlocked: UInt64 = 0
    var totalNoMatch: UInt64 = 0
    var totalVerdictDisagreements: UInt64 = 0

    init(
        lockoutConsecutiveFailures: UInt64 = 0,
        lockoutSpoofSuspected: UInt64 = 0,
        lockoutSystem: UInt64 = 0,
        lockoutReauthTimeout: UInt64 = 0,
        totalUnlocked: UInt64 = 0,
        totalNoMatch: UInt64 = 0,
        totalVerdictDisagreements: UInt64 = 0
    ) {
        self.lockoutConsecutiveFailures = lockoutConsecutiveFailures
        self.lockoutSpoofSuspected = lockoutSpoofSuspected
        self.lockoutSystem = lockoutSystem
        self.lockoutReauthTimeout = lockoutReauthTimeout
        self.totalUnlocked = totalUnlocked
        self.totalNoMatch = totalNoMatch
        self.totalVerdictDisagreements = totalVerdictDisagreements
    }

    private enum CodingKeys: String, CodingKey {
        case lockoutConsecutiveFailures
        case lockoutSpoofSuspected
        case lockoutSystem
        case lockoutReauthTimeout
        case totalUnlocked
        case totalNoMatch
        case totalVerdictDisagreements
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lockoutConsecutiveFailures = try c.decodeIfPresent(UInt64.self, forKey: .lockoutConsecutiveFailures) ?? 0
        lockoutSpoofSuspected = try c.decodeIfPresent(UInt64.self, forKey: .lockoutSpoofSuspected) ?? 0
        lockoutSystem = try c.decodeIfPresent(UInt64.self, forKey: .lockoutSystem) ?? 0
        lockoutReauthTimeout = try c.decodeIfPresent(UInt64.self, forKey: .lockoutReauthTimeout) ?? 0
        totalUnlocked = try c.decodeIfPresent(UInt64.self, forKey: .totalUnlocked) ?? 0
        totalNoMatch = try c.decodeIfPresent(UInt64.self, forKey: .totalNoMatch) ?? 0
        totalVerdictDisagreements = try c.decodeIfPresent(UInt64.self, forKey: .totalVerdictDisagreements) ?? 0
    }
}

// MARK: - Dynamic Observation Evolution Contract (RecognizeMe Self-Defined Parameters)

/// Policy parameters governing RecognizeMe's three-category dynamic observation evolution.
///
/// NOTE: Every numeric default below is a RecognizeMe self-defined operating parameter calibrated
/// for this Mac pipeline — NOT a value copied from or attributed to Apple.
nonisolated struct TemplateEvolutionPolicy: Codable, Equatable, Sendable {
    static let defaultMaxDynamicObservationsPerUser: Int = 40
    /// Minimum cosine separation required between Primary and Alternate gray-zone peak similarities
    /// when both enrolled faces produced gray-zone candidates in the same confirmation window.
    static let dualUserConfirmationAmbiguityMargin: Float = 0.04

    /// Master switch for template evolution (`false` = neither confirmation nor donation writes,
    /// and no per-attempt RAM update window is opened).
    var evolutionEnabled: Bool = true
    /// Lower cosine bound of the near-miss gray zone `[grayZoneLowerBoundCosine, certainMinCosine)`.
    /// RecognizeMe self-defined default (`0.35`), verified against the local AdaFace calibration corpus
    /// impostor tail (`0 / 5,320` held-out impostors >= 0.35; `1 / 16,240` full-corpus pairs in `[0.35, 0.518)`).
    var grayZoneLowerBoundCosine: Float = 0.35
    /// Time window (seconds) after a failed face attempt within which manual password / Touch ID unlock
    /// confirms and commits buffered near-miss frames into `confirmedDynamic` (RecognizeMe default: `30 s`).
    var confirmationWindowSeconds: TimeInterval = 30.0
    /// Maximum observations down-selected from the RAM buffer on a single confirmation commit (`N = 3`).
    var maxConfirmationDownSelectCount: Int = 3
    /// Shared per-user dynamic observation capacity across `confirmedDynamic` + `inferredDynamic` (`40`).
    var maxDynamicObservationsPerUser: Int = defaultMaxDynamicObservationsPerUser
    /// Initial TTL for `confirmedDynamic` observations (`30 days`).
    var confirmedDynamicTTLSeconds: TimeInterval = 30.0 * 86_400.0
    /// Initial TTL for `inferredDynamic` observations (`14 days`).
    var inferredDynamicTTLSeconds: TimeInterval = 14.0 * 86_400.0
    /// Hard total lifetime ceiling from `createdAt` even after repeated hit renewals (`90 days`).
    var maxObservationLifetimeSeconds: TimeInterval = 90.0 * 86_400.0
    /// Maximum `inferredDynamic` donations allowed per unlock session (`<= 1`).
    var maxDonationsPerUnlockSession: Int = 1
    /// Post-unlock async commit grace window for the success donation path (`15 s`).
    var donationCommitWindowSeconds: TimeInterval = 15.0
    /// Capture-side minimum Vision face detection confidence (`0.50`).
    var minDetectionConfidence: Double = FaceCaptureConfiguration().minDetectionConfidence
    /// Capture-side minimum Vision face capture quality (`0.30`).
    var minCaptureQuality: Double = FaceCaptureConfiguration().minCaptureQuality
    /// Minimum FacePrint raw feature confidence score for evolution candidates (`0.30`).
    var minRawQualityScore: Float = 0.30
    /// Hard in-RAM candidate buffer cap per lock session to keep transient memory tightly bounded.
    var maxBufferedConfirmationFrames: Int = 64
}

/// Enrollment target describing whether an enrollment session creates a new Primary/Alternate face
/// or safely replaces an existing enrolled template in place upon completion.
nonisolated struct FaceEnrollmentTarget: Equatable, Hashable, Sendable {
    let role: EnrolledFaceRole
    /// Non-nil when re-enrolling an existing face so the previous template stays intact until capture succeeds.
    let replacingUserID: UUID?

    static let newPrimary = FaceEnrollmentTarget(role: .primary, replacingUserID: nil)
    static let newAlternate = FaceEnrollmentTarget(role: .alternate, replacingUserID: nil)

    static func replace(userID: UUID, role: EnrolledFaceRole) -> FaceEnrollmentTarget {
        FaceEnrollmentTarget(role: role, replacingUserID: userID)
    }

    var isAlternate: Bool {
        role == .alternate
    }

    var isReplacement: Bool {
        replacingUserID != nil
    }
}

/// Non-secret template evolution status exposed to the Status UI and audit tooling.
/// Contains ZERO embeddings, ZERO images, and ZERO calibrated probabilities.
nonisolated struct TemplateEvolutionStatus: Codable, Equatable, Sendable, Identifiable {
    var id: UUID { userID }
    let userID: UUID
    let faceRole: EnrolledFaceRole
    let createdAt: Date?
    let hasStaticTemplate: Bool
    let confirmedDynamicCount: Int
    let inferredDynamicCount: Int
    let maxDynamicObservations: Int
    let lastUpdatedAt: Date?
    let lastUpdatedBucket: FacePoseDirection?

    var totalDynamicCount: Int {
        confirmedDynamicCount + inferredDynamicCount
    }

    var hasDynamicObservations: Bool {
        totalDynamicCount > 0
    }

    init(
        userID: UUID,
        faceRole: EnrolledFaceRole = .primary,
        createdAt: Date? = nil,
        hasStaticTemplate: Bool,
        confirmedDynamicCount: Int,
        inferredDynamicCount: Int,
        maxDynamicObservations: Int = TemplateEvolutionPolicy.defaultMaxDynamicObservationsPerUser,
        lastUpdatedAt: Date? = nil,
        lastUpdatedBucket: FacePoseDirection? = nil
    ) {
        self.userID = userID
        self.faceRole = faceRole
        self.createdAt = createdAt
        self.hasStaticTemplate = hasStaticTemplate
        self.confirmedDynamicCount = confirmedDynamicCount
        self.inferredDynamicCount = inferredDynamicCount
        self.maxDynamicObservations = maxDynamicObservations
        self.lastUpdatedAt = lastUpdatedAt
        self.lastUpdatedBucket = lastUpdatedBucket
    }
}

/// Structured result of an asynchronous post-unlock success donation attempt (`inferredDynamic`).
nonisolated enum TemplateEvolutionCommitOutcome: Equatable, Sendable {
    case donated(
        status: TemplateEvolutionStatus,
        bucket: FacePoseDirection,
        observationID: UUID
    )
    case skipped(reason: String)
}

/// Structured result of committing buffered near-miss observations after manual unlock confirmation.
nonisolated enum ConfirmationCommitOutcome: Equatable, Sendable {
    case committed(
        userID: UUID,
        status: TemplateEvolutionStatus,
        committedCount: Int,
        buckets: [FacePoseDirection]
    )
    case discarded(reason: String)
    case noPendingWindow
}

/// Strictly non-image, non-embedding audit log entry persisted to `template-evolution-audit.jsonl`.
/// Records counts, categories, and lifecycle event names only — NEVER embeddings or raw pixels.
nonisolated struct TemplateEvolutionAuditRecord: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let timestampISO8601: String
    let userID: UUID?
    let operationID: UUID?
    let event: String
    let category: String?
    let count: Int
    let confirmedCount: Int?
    let inferredCount: Int?
    let bucket: FacePoseDirection?
    let detail: String
}

// MARK: - Isolated Adjudicator Service Protocol (XPC-Ready Async Boundary)

/// Async protocol isolating the Adjudication / Vault module (holds templates, Keychain keys,
/// password escrow, and internal probability calibration) from Matching and UI layers.
nonisolated protocol UnlockAdjudicating: Sendable {
    func syncState() async -> AdjudicatorReadinessState
    func counters() async -> AdjudicatorCounters
    func enrolledUserIDs() async -> [UUID]

    /// Configures or updates the escrowed unlock credential stored strictly inside Adjudication Keychain.
    func storeEscrowedSecret(_ secretData: Data, label: String) async throws
    @discardableResult
    func clearEscrowedSecret() async -> Bool

    /// Aggregates per-bucket embeddings into the read-only encrypted `static` template inside the vault.
    /// Raw template embeddings NEVER return across this boundary.
    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole
    ) async throws -> UUID

    /// Deletes an enrolled user's static + dynamic encrypted templates and Keychain keys from the vault.
    @discardableResult
    func removeEnrolledTemplate(userID: UUID) async -> Bool

    /// Marks the start of a new lock-screen session (resets per-session donation throttle and
    /// discards any stale confirmation buffer from a previous lock session).
    func beginLockSession(sessionID: UUID) async

    /// Begins a new authentication operation inside Adjudication (and opens an in-RAM update window
    /// when template evolution is enabled).
    func beginAuthenticationOperation(operationID: UUID) async throws

    /// Submits one probe frame (`embedding` + `rawQualityScore`) and receives ONLY a discrete
    /// `UserIdentityConfidence` tier + `rawQualityScore` (ZERO calibrated float probability!).
    func submitProbeFrame(_ frame: AdjudicationProbeFrame) async throws -> AdjudicationFrameResponse

    /// Explicitly invalidates the active operation's RAM update window (e.g., when Vision detects 2+ faces
    /// even if alignment/crop skips submitting the frame).
    func invalidateActiveUpdateWindow(operationID: UUID, reason: String) async

    /// Finalizes the Adjudicator's independent verdict for `operationID`, incorporating anti-spoof
    /// verification status and recording `OperationOutcome` for dual-verdict agreement lookup.
    func finalizeOperation(
        operationID: UUID,
        antiSpoofingVerified: Bool,
        spoofSuspected: Bool
    ) async -> Result<OperationOutcome, OutcomeUnavailable>

    /// Looks up the recorded independent `OperationOutcome`.
    func lookUpOutcome(operationID: UUID) async -> Result<OperationOutcome, OutcomeUnavailable>

    /// Cancels an in-flight operation and zeroes/clears its ephemeral frame buffer.
    func cancelOperation(operationID: UUID) async

    /// Records a dual-verdict disagreement counter when matcher and adjudicator diverge.
    func recordVerdictDisagreement() async

    /// Resets lockout state after explicit passcode / Touch ID re-authentication.
    @discardableResult func resetLockoutAfterPasscodeAuth() async -> Bool

    /// Commits at most `N = 3` down-selected candidates from the active confirmation RAM buffer into
    /// `confirmedDynamic` when the user unlocks manually (password / Touch ID) within the confirmation window.
    /// Face-unlock password injection MUST NEVER call this method.
    func confirmPendingUpdateWindow() async -> ConfirmationCommitOutcome

    /// Zeroes and discards any pending confirmation RAM buffer without persisting any observation.
    func discardPendingConfirmationWindow(reason: String) async

    /// Asynchronously donates the winning high-quality frame into `inferredDynamic` after a `.certain`
    /// face unlock succeeds when winning reference ∈ `{static, confirmedDynamic}` (<= 1 per session).
    func commitTemplateEvolutionUpdate(
        operationID: UUID,
        receipt: UnlockAuthorizationReceipt,
        dualVerdictAgreed: Bool,
        discreteConfidence: UserIdentityConfidence,
        antiSpoofingVerified: Bool
    ) async -> TemplateEvolutionCommitOutcome

    /// Returns non-secret evolution status for all enrolled templates (for Status UI).
    func templateEvolutionStatuses() async -> [TemplateEvolutionStatus]

    /// One-click dynamic reset: wipes `confirmedDynamic` and `inferredDynamic` for `userID`,
    /// strictly NEVER touching `static`.
    func resetDynamicObservations(userID: UUID) async throws -> TemplateEvolutionStatus

    /// Purges all expired dynamic observations (`now >= expiresAt`) across enrolled users.
    @discardableResult
    func purgeExpiredDynamicObservations() async -> Int

    /// Persists any deferred dynamic hit-renewal updates (deferred off the unlock hot path).
    func flushPendingDynamicRenewals() async
}

nonisolated extension UnlockAdjudicating {
    func recordVerdictDisagreement() async {}
    func beginLockSession(sessionID: UUID) async {}
    func invalidateActiveUpdateWindow(operationID: UUID, reason: String) async {}
    func confirmPendingUpdateWindow() async -> ConfirmationCommitOutcome { .noPendingWindow }
    func discardPendingConfirmationWindow(reason: String) async {}
    @discardableResult
    func purgeExpiredDynamicObservations() async -> Int { 0 }
    func flushPendingDynamicRenewals() async {}

    func finalizeOperation(
        operationID: UUID,
        antiSpoofingVerified: Bool
    ) async -> Result<OperationOutcome, OutcomeUnavailable> {
        await finalizeOperation(
            operationID: operationID,
            antiSpoofingVerified: antiSpoofingVerified,
            spoofSuspected: !antiSpoofingVerified
        )
    }

    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool
    ) async throws -> UUID {
        try await registerEnrolledTemplate(
            userID: userID,
            samples: samples,
            providerID: providerID,
            usedFewerAngles: usedFewerAngles,
            faceRole: .primary
        )
    }
}
