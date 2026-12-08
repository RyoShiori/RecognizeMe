// SPDX-License-Identifier: GPL-3.0-only
//
//  AuthenticationSession.swift
//  RecognizeMe
//
//  Authentication session orchestrating per-frame matching and Dual-Verdict resolution:
//    - Lifecycle: `start(onResult:)` / `submitFrame(...)` / `cancel()`
//    - Event stream: `.progress(.firstFaceDetected)`, `.success(IdentityMatchInfo)`,
//      `.failure(operationID:reason:)`, `.precheckFailure(AdjudicatorReadinessState)`
//    - Enforces Dual-Verdict resolution via `DualVerdictCoordinator` (Matcher decision +
//      independent `UnlockAdjudicator.lookUpOutcome(operationID:)` -> fail-closed on disagreement).
//

import CoreGraphics
import Foundation
import Synchronization
import Vision

/// Match payload carrying discrete confidence tier and opaque unlock receipt (no float probability).
nonisolated struct IdentityMatchInfo: Equatable, Sendable {
    let userID: UUID
    let antiSpoofingVerified: Bool
    let operationID: UUID
    let discreteConfidence: UserIdentityConfidence
    let receipt: UnlockAuthorizationReceipt
    let cameraSource: CameraSourceKind

    init(
        userID: UUID,
        antiSpoofingVerified: Bool,
        operationID: UUID,
        discreteConfidence: UserIdentityConfidence,
        receipt: UnlockAuthorizationReceipt,
        cameraSource: CameraSourceKind = .builtIn
    ) {
        self.userID = userID
        self.antiSpoofingVerified = antiSpoofingVerified
        self.operationID = operationID
        self.discreteConfidence = discreteConfidence
        self.receipt = receipt
        self.cameraSource = cameraSource
    }
}

nonisolated enum IdentityMatchingProgress: Equatable, Sendable {
    case firstFaceDetected
}

/// Authentication event stream emitted by `AuthenticationSession`.
nonisolated enum IdentityMatchingResult: Equatable, Sendable {
    case progress(IdentityMatchingProgress)
    case success(IdentityMatchInfo)
    case failure(operationID: UUID, reason: DualVerdictRejectionReason)
    case precheckFailure(AdjudicatorReadinessState)
}

nonisolated final class AuthenticationSession: Sendable {
    private struct SessionState: Sendable {
        var activeOperationID: UUID?
        var isCompleted = false
        var isCancelled = false
        var isProcessingFrame = false
        var effectiveCameraSource: CameraSourceKind = .builtIn
        var resultCallback: (@Sendable (IdentityMatchingResult) -> Void)?
    }

    private let matcher: IdentityMatcher
    private let adjudicator: any UnlockAdjudicating

    private let state = Mutex<SessionState>(SessionState())

    init(
        provider: any FacePrintModelProvider,
        adjudicator: any UnlockAdjudicating,
        aligner: FaceAligner = FaceAligner(),
        antiSpoofingEvaluator: AntiSpoofingEvaluator = AntiSpoofingEvaluator(),
        minRawQualityScore: Float = 0.25
    ) {
        self.adjudicator = adjudicator
        self.matcher = IdentityMatcher(
            provider: provider,
            adjudicator: adjudicator,
            aligner: aligner,
            antiSpoofingEvaluator: antiSpoofingEvaluator,
            minRawQualityScore: minRawQualityScore
        )
    }

    /// Starts a new authentication session after prechecking Adjudicator readiness & model availability.
    @discardableResult
    func start(
        operationID: UUID = UUID(),
        onResult: @escaping @Sendable (IdentityMatchingResult) -> Void
    ) async -> Bool {
        let readiness = await adjudicator.syncState()
        guard case .ready = readiness, matcher.provider.isAvailable else {
            onResult(.precheckFailure(readiness))
            return false
        }
        guard matcher.isAntiSpoofingReady else {
            matcher.recordAntiSpoofingUnavailableAudit(
                context: "AuthenticationSession.start refused because neural PAD model is unavailable."
            )
            onResult(.precheckFailure(readiness))
            return false
        }

        do {
            try await matcher.beginOperation(operationID: operationID)
        } catch {
            let state = await adjudicator.syncState()
            onResult(.precheckFailure(state))
            return false
        }

        state.withLock { s in
            s.activeOperationID = operationID
            s.isCompleted = false
            s.isCancelled = false
            s.effectiveCameraSource = .builtIn
            s.resultCallback = onResult
        }
        return true
    }

    /// Feeds one live or test probe frame into the session; once quorum is reached, runs
    /// Dual-Verdict resolution (Matcher decision vs independent Adjudicator `lookUpOutcome`)
    /// and emits the final `.success` or `.failure` callback.
    @discardableResult
    func submitFrame(
        _ image: CGImage,
        timestamp: TimeInterval,
        poseDirection: FacePoseDirection? = nil,
        precomputedObservation: VNFaceObservation? = nil,
        precomputedCaptureQuality: Double? = nil,
        precomputedFaceCount: Int = 1,
        cameraSource: CameraSourceKind = .builtIn
    ) async -> DualVerdictResult? {
        let (shouldProcess, callback) = state.withLock { s -> (Bool, (@Sendable (IdentityMatchingResult) -> Void)?) in
            guard s.activeOperationID != nil, !s.isCompleted, !s.isCancelled, !s.isProcessingFrame else {
                return (false, nil)
            }
            s.isProcessingFrame = true
            if cameraSource == .external || (cameraSource == .appleDisplay && s.effectiveCameraSource == .builtIn) {
                s.effectiveCameraSource = cameraSource
            }
            return (true, s.resultCallback)
        }
        guard shouldProcess else { return nil }
        defer {
            state.withLock { $0.isProcessingFrame = false }
        }

        guard let step = try? await matcher.processProbeImage(
            image,
            timestamp: timestamp,
            poseDirection: poseDirection,
            precomputedObservation: precomputedObservation,
            precomputedCaptureQuality: precomputedCaptureQuality,
            precomputedFaceCount: precomputedFaceCount,
            cameraSource: cameraSource
        ) else {
            return nil
        }

        let stillActiveAfterStep = state.withLock { s in
            s.activeOperationID == step.operationID && !s.isCompleted && !s.isCancelled
        }
        guard stillActiveAfterStep else {
            return nil
        }

        if step.firstFaceDetected {
            callback?(.progress(.firstFaceDetected))
        }

        guard step.quorumReached else {
            return nil
        }

        // Quorum reached -> resolve BOTH independent sides of the Dual Verdict!
        guard let matcherDecision = matcher.finalizeMatcherDecision() else {
            return nil
        }

        let stillActiveBeforeFinalize = state.withLock { s in
            s.activeOperationID == step.operationID && !s.isCompleted && !s.isCancelled
        }
        guard stillActiveBeforeFinalize else {
            return nil
        }

        let adjudicatorLookup = await adjudicator.finalizeOperation(
            operationID: step.operationID,
            antiSpoofingVerified: matcherDecision.antiSpoofingVerified,
            spoofSuspected: matcherDecision.spoofSuspected
        )
        let verdict = DualVerdictCoordinator.resolve(
            matcherDecision: matcherDecision,
            adjudicatorLookup: adjudicatorLookup
        )
        if case .rejected(_, _, .verdictDisagreement) = verdict {
            await adjudicator.recordVerdictDisagreement()
        }

        let (shouldEmit, effectiveSource) = state.withLock { s -> (Bool, CameraSourceKind) in
            let emit = !s.isCompleted && !s.isCancelled && s.activeOperationID == step.operationID
            let source = s.effectiveCameraSource
            if emit {
                s.isCompleted = true
                s.activeOperationID = nil
            }
            return (emit, source)
        }

        if shouldEmit {
            switch verdict {
            case .unlocked(let userID, let opID, let tier, let antiSpoof, let receipt):
                callback?(.success(IdentityMatchInfo(
                    userID: userID,
                    antiSpoofingVerified: antiSpoof,
                    operationID: opID,
                    discreteConfidence: tier,
                    receipt: receipt,
                    cameraSource: effectiveSource
                )))
            case .rejected(let opID, _, let reason):
                callback?(.failure(operationID: opID, reason: reason))
            }
        }

        return verdict
    }

    func cancel() async {
        state.withLock { s in
            s.isCancelled = true
            s.isCompleted = true
            s.activeOperationID = nil
            s.resultCallback = nil
        }
        await matcher.cancelOperation()
    }
}
