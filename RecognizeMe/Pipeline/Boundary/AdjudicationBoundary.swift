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
//         - Operation UUIDs, matched user UUID, discrete lockout/verdict enums
//    3. Enrolled biometric templates and password/unlock secret escrow never cross this boundary;
//       they reside exclusively inside `RecognizeMe/Pipeline/Adjudication/`.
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
/// attributes (`detectionConfidence`, `captureQuality`, `poseDirection`) — zero calibrated probability.
nonisolated struct AdjudicationProbeFrame: Sendable {
    let operationID: UUID
    let frameIndex: Int
    let timestamp: TimeInterval
    let embedding: [Float]
    let rawQualityScore: Float
    let poseDirection: FacePoseDirection?
    let antiSpoofingFramePassed: Bool
    /// Capture-side Vision face detection confidence (`0...1`, gate `>= 0.50`).
    let detectionConfidence: Double?
    /// Capture-side Vision face capture quality (`0...1`, gate `>= 0.30`).
    let captureQuality: Double?
    /// Whether head pose exceeded the V4 outer envelope (`PoseBucketClassifier.isExtremePose`).
    let isExtremePose: Bool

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
        isExtremePose: Bool = false
    ) {
        self.operationID = operationID
        self.frameIndex = frameIndex
        self.timestamp = timestamp
        self.embedding = embedding
        self.rawQualityScore = rawQualityScore
        self.poseDirection = poseDirection
        self.antiSpoofingFramePassed = antiSpoofingFramePassed
        self.detectionConfidence = detectionConfidence
        self.captureQuality = captureQuality
        self.isExtremePose = isExtremePose
    }
}

/// Enrollment sample feature submitted by `EnrollmentSession` to `UnlockAdjudicator` for
/// template aggregation inside the vault (template never returns across the boundary).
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

/// Opaque single-use unlock authorization receipt issued ONLY when Adjudicator grants unlock.
/// Does not leak the raw escrowed master secret unless explicitly redeemed by an authorized unlock consumer.
nonisolated struct UnlockAuthorizationReceipt: Equatable, Sendable {
    let receiptID: UUID
    let operationID: UUID
    let userID: UUID
    let issuedAt: Date
    let escrowKeyTag: String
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

// MARK: - Template Continuous Evolution Contract

/// Policy parameters governing post-unlock template evolution.
nonisolated struct TemplateEvolutionPolicy: Codable, Equatable, Sendable {
    /// Post-unlock window during which template evolution updates may commit (`15 s`).
    var updateSessionWindowSeconds: TimeInterval = 15.0
    /// Periodic UI/state synchronization interval (`5 s`).
    var perceptionSyncIntervalSeconds: TimeInterval = 5.0
    /// Capture-side minimum detection confidence (`0.50`).
    var minDetectionConfidence: Double = FaceCaptureConfiguration().minDetectionConfidence
    /// Capture-side minimum capture quality (`0.30`).
    var minCaptureQuality: Double = FaceCaptureConfiguration().minCaptureQuality
    /// Minimum ArcFace raw feature quality score for frames eligible to evolve the template.
    var minRawQualityScore: Float = 0.30
    /// Single update weight never exceeds `0.5` of one new enrollment sample (`1 / (N + 1)`).
    var singleUpdateEnrollmentWeightFraction: Float = 0.50
    /// Hard upper cap on a single update merge weight (`0.08 < 0.5 / 6 = 0.0833`).
    var maxSingleUpdateWeight: Float = 0.08
    /// Effective bucket sample count floor (`requiredCropsPerBucket = 5`) so sparse buckets cannot be dominated.
    var minEffectiveBucketSampleCount: Int = FaceCaptureConfiguration().requiredCropsPerBucket
    /// Anti-drift cosine similarity floor between evolved template and immutable original (`0.85`).
    var driftCosineFloor: Float = 0.85

    /// Computes capped merge weight `w <= min(maxSingleUpdateWeight, fraction / (max(N, 5) + 1))`.
    func mergeWeight(forBucketSampleCount existingCount: Int) -> Float {
        let effectiveN = max(existingCount, minEffectiveBucketSampleCount)
        let boundedByHalfSample = singleUpdateEnrollmentWeightFraction / Float(effectiveN + 1)
        return max(0.001, min(maxSingleUpdateWeight, boundedByHalfSample))
    }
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
    let hasOriginalTemplate: Bool
    let hasEvolvedTemplate: Bool
    let evolutionVersion: Int
    let totalUpdatesApplied: Int
    let lastUpdatedAt: Date?
    let lastUpdatedBucket: FacePoseDirection?
    /// Cosine similarity between active global centroid and immutable original global centroid (`1.0` if original).
    let globalCosineToOriginal: Float
    /// Minimum per-bucket cosine similarity against immutable original template (`1.0` if original).
    let minBucketCosineToOriginal: Float
    /// `true` once any candidate update touched `< driftCosineFloor` (evolution halted; re-enroll advised).
    let driftFloorReached: Bool
    let driftCosineFloor: Float

    init(
        userID: UUID,
        faceRole: EnrolledFaceRole = .primary,
        createdAt: Date? = nil,
        hasOriginalTemplate: Bool,
        hasEvolvedTemplate: Bool,
        evolutionVersion: Int,
        totalUpdatesApplied: Int,
        lastUpdatedAt: Date?,
        lastUpdatedBucket: FacePoseDirection?,
        globalCosineToOriginal: Float,
        minBucketCosineToOriginal: Float,
        driftFloorReached: Bool,
        driftCosineFloor: Float
    ) {
        self.userID = userID
        self.faceRole = faceRole
        self.createdAt = createdAt
        self.hasOriginalTemplate = hasOriginalTemplate
        self.hasEvolvedTemplate = hasEvolvedTemplate
        self.evolutionVersion = evolutionVersion
        self.totalUpdatesApplied = totalUpdatesApplied
        self.lastUpdatedAt = lastUpdatedAt
        self.lastUpdatedBucket = lastUpdatedBucket
        self.globalCosineToOriginal = globalCosineToOriginal
        self.minBucketCosineToOriginal = minBucketCosineToOriginal
        self.driftFloorReached = driftFloorReached
        self.driftCosineFloor = driftCosineFloor
    }
}

/// Structured result of an asynchronous post-unlock template evolution attempt.
nonisolated enum TemplateEvolutionCommitOutcome: Equatable, Sendable {
    case updated(
        status: TemplateEvolutionStatus,
        updatedBuckets: [FacePoseDirection],
        appliedWeight: Float,
        beforeGlobalCosine: Float,
        afterGlobalCosine: Float
    )
    case haltedDriftFloor(
        status: TemplateEvolutionStatus,
        attemptedBucket: FacePoseDirection,
        candidateCosineToOriginal: Float
    )
    case skipped(reason: String)
}

/// Strictly non-image, non-embedding audit log entry persisted to `template-evolution-audit.jsonl`.
nonisolated struct TemplateEvolutionAuditRecord: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let timestampISO8601: String
    let userID: UUID
    let operationID: UUID?
    let outcome: String
    let bucket: FacePoseDirection?
    let evolutionVersion: Int
    let appliedWeight: Float?
    let bucketCosineBeforeToOriginal: Float?
    let bucketCosineAfterToOriginal: Float?
    let globalCosineBeforeToOriginal: Float?
    let globalCosineAfterToOriginal: Float?
    let driftFloor: Float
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
    func clearEscrowedSecret() async

    /// Aggregates per-bucket embeddings into an encrypted template inside the Adjudication vault.
    /// Raw template embeddings NEVER return across this boundary.
    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole
    ) async throws -> UUID

    /// Deletes an enrolled user's encrypted template and Keychain key from the vault.
    func removeEnrolledTemplate(userID: UUID) async

    /// Begins a new authentication operation inside Adjudication.
    func beginAuthenticationOperation(operationID: UUID) async throws

    /// Submits one probe frame (`embedding` + `rawQualityScore`) and receives ONLY a discrete
    /// `UserIdentityConfidence` tier + `rawQualityScore` (ZERO calibrated float probability!).
    func submitProbeFrame(_ frame: AdjudicationProbeFrame) async throws -> AdjudicationFrameResponse

    /// Finalizes the Adjudicator's independent verdict for `operationID`, incorporating anti-spoof
    /// verification status and recording `OperationOutcome` for dual-verdict agreement lookup.
    /// Only explicit `spoofSuspected` triggers hard anti-spoof lockout; transient multi-frame motion
    /// inconsistency (`antiSpoofingVerified == false, spoofSuspected == false`) fails closed with `.lowAssurance`.
    func finalizeOperation(
        operationID: UUID,
        antiSpoofingVerified: Bool,
        spoofSuspected: Bool
    ) async -> Result<OperationOutcome, OutcomeUnavailable>

    /// Looks up the recorded independent `OperationOutcome`.
    func lookUpOutcome(operationID: UUID) async -> Result<OperationOutcome, OutcomeUnavailable>

    /// Cancels an in-flight operation and clears its ephemeral frame buffer.
    func cancelOperation(operationID: UUID) async

    /// Records a dual-verdict disagreement counter when matcher and adjudicator diverge.
    func recordVerdictDisagreement() async

    /// Resets lockout state after explicit passcode / Touch ID re-authentication.
    func resetLockoutAfterPasscodeAuth() async

    /// Asynchronously merges high-quality unlock frames into the versioned evolved template inside
    /// `updateSessionWindow` (15 s) ONLY when all 4 gates pass. Never blocks unlock flow.
    func commitTemplateEvolutionUpdate(
        operationID: UUID,
        receipt: UnlockAuthorizationReceipt,
        dualVerdictAgreed: Bool,
        discreteConfidence: UserIdentityConfidence,
        antiSpoofingVerified: Bool
    ) async -> TemplateEvolutionCommitOutcome

    /// Returns non-secret evolution status for all enrolled templates (for Status UI).
    func templateEvolutionStatuses() async -> [TemplateEvolutionStatus]

    /// One-click rollback deleting the evolved version and restoring the immutable original template bit-for-bit.
    func rollbackTemplateToOriginal(userID: UUID) async throws -> TemplateEvolutionStatus
}

nonisolated extension UnlockAdjudicating {
    func recordVerdictDisagreement() async {}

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
