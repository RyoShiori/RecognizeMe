// SPDX-License-Identifier: GPL-3.0-only
//
//  IdentityMatcher.swift
//  RecognizeMe
//
//  Matching-side module of the Dual-Verdict architecture:
//    - Owns detection/alignment (`FaceAligner`), FacePrint model inference
//      (`FacePrintModelProvider`), and anti-spoofing (`AntiSpoofingEvaluator`).
//    - Never touches templates, Keychain escrow secrets, or calibrated floating-point probabilities.
//    - Evaluates each probe frame by sending raw `FacePrint` across `UnlockAdjudicating` and
//      inspecting only discrete `UserIdentityConfidence` + `rawQualityScore` to produce its
//      independent `MatcherDecision`.
//

import CoreGraphics
import Foundation
import QuartzCore
import Synchronization
import Vision

/// Independent conclusion emitted by the Matching module (NO calibrated floating-point probability!).
nonisolated struct MatcherDecision: Equatable, Sendable {
    let operationID: UUID
    let matched: Bool
    let matchedUserID: UUID?
    let discreteConfidence: UserIdentityConfidence
    let meanRawQualityScore: Float
    let antiSpoofingVerified: Bool
    /// `true` only on explicit static-photo replay or neural PAD rejection (distinct from transient head motion).
    let spoofSuspected: Bool
    let livenessModelAttached: Bool
    let framesEvaluated: Int
    let inferenceLatenciesMs: [Double]
    let failureReason: String?
}

/// Result of feeding one probe image into `IdentityMatcher`.
nonisolated struct MatcherFrameStepOutcome: Equatable, Sendable {
    let operationID: UUID
    let firstFaceDetected: Bool
    let discreteConfidence: UserIdentityConfidence
    let rawQualityScore: Float
    let framesEvaluated: Int
    let quorumFramesRequired: Int
    let quorumReached: Bool
    let inferenceMilliseconds: Double
}

/// Detailed result of feeding one probe image into `IdentityMatcher`, distinguishing
/// silent no-face / proximity skips and approach-settle frames from evaluated quorum steps.
nonisolated enum MatcherProbeStepResult: Equatable, Sendable {
    case noFace
    case faceTooFar(spanRatio: Double, minSpanRatio: Double, faceWidthPx: Int, faceHeightPx: Int)
    case approachSettleSkipped
    case evaluated(MatcherFrameStepOutcome)
}

nonisolated final class IdentityMatcher: Sendable {
    private struct MatchState: Sendable {
        var activeOperationID: UUID?
        var minFaceSpanRatio: Double
        var minDetectionConfidence: Double
        var rawQualityHistory: [Float] = []
        var latenciesMs: [Double] = []
        var lastResponse: AdjudicationFrameResponse?
        var didReportFirstFace: Bool = false
        var lastAcceptedFrameTimestamp: TimeInterval? = nil
        var lastAcceptedFrameProcessingSeconds: TimeInterval = 0.0
        var firstAbsenceTimestamp: TimeInterval? = nil
        var pendingApproachSettle: Bool = false
    }

    /// Upper bound on latency compensation added to `maxQuorumInterFrameGapSeconds` so slow
    /// CPU/GPU inference never counts pipeline busy time as user absence while keeping stale
    /// quorum expiration bounded.
    static let maxPipelineLatencyCompensationSeconds: TimeInterval = 1.5

    let provider: any FacePrintModelProvider
    let aligner: FaceAligner
    private let adjudicator: any UnlockAdjudicating
    private let antiSpoofingEvaluator: AntiSpoofingEvaluator
    private let poseClassifier: PoseBucketClassifier
    private let minRawQualityScore: Float
    private let maxQuorumInterFrameGapSeconds: TimeInterval
    private let enableApproachSettleFrame: Bool
    private let approachAbsenceSettleThresholdSeconds: TimeInterval

    private let state: Mutex<MatchState>

    init(
        provider: any FacePrintModelProvider,
        adjudicator: any UnlockAdjudicating,
        aligner: FaceAligner = FaceAligner(),
        antiSpoofingEvaluator: AntiSpoofingEvaluator = AntiSpoofingEvaluator(),
        poseClassifier: PoseBucketClassifier = PoseBucketClassifier(configuration: .defaultMac),
        minRawQualityScore: Float = 0.25,
        minFaceSpanRatio: Double = 0.0,
        minDetectionConfidence: Double = 0.0,
        maxQuorumInterFrameGapSeconds: TimeInterval = 1.5,
        enableApproachSettleFrame: Bool = false,
        approachAbsenceSettleThresholdSeconds: TimeInterval = 0.8
    ) {
        self.provider = provider
        self.adjudicator = adjudicator
        self.aligner = aligner
        self.antiSpoofingEvaluator = antiSpoofingEvaluator
        self.poseClassifier = poseClassifier
        self.minRawQualityScore = minRawQualityScore
        self.maxQuorumInterFrameGapSeconds = max(0.0, maxQuorumInterFrameGapSeconds)
        self.enableApproachSettleFrame = enableApproachSettleFrame
        self.approachAbsenceSettleThresholdSeconds = max(0.0, approachAbsenceSettleThresholdSeconds)
        let cleanSpan = (minFaceSpanRatio.isFinite && minFaceSpanRatio > 0.0) ? minFaceSpanRatio : 0.0
        let cleanConf = (minDetectionConfidence.isFinite && minDetectionConfidence > 0.0) ? minDetectionConfidence : 0.0
        self.state = Mutex<MatchState>(
            MatchState(
                minFaceSpanRatio: cleanSpan,
                minDetectionConfidence: cleanConf
            )
        )
    }

    /// Live-updates the proximity threshold (e.g. when the user changes Unlock Distance in Settings).
    func updateMinFaceSpanRatio(_ ratio: Double) {
        let clean = (ratio.isFinite && ratio > 0.0) ? ratio : 0.0
        state.withLock { $0.minFaceSpanRatio = clean }
    }

    /// Evaluates whether the inter-frame gap since the last accepted quorum frame is stale.
    /// Keeps the base `maxGapSeconds` (default 1.5 s) unchanged while stretching the window only
    /// by the measured inference duration of the previous accepted frame (capped at
    /// `maxPipelineLatencyCompensationSeconds = 1.5 s`) so pipeline busy time is not mistaken for
    /// user absence on slower CPU/GPU hosts.
    static func isQuorumGapStale(
        frameTimestamp: TimeInterval,
        lastAcceptedTimestamp: TimeInterval,
        lastAcceptedProcessingSeconds: TimeInterval,
        maxGapSeconds: TimeInterval
    ) -> Bool {
        guard maxGapSeconds > 0.0,
              frameTimestamp.isFinite,
              lastAcceptedTimestamp.isFinite else {
            return false
        }
        if frameTimestamp < lastAcceptedTimestamp {
            return true
        }
        let compensation: TimeInterval
        if lastAcceptedProcessingSeconds.isFinite && lastAcceptedProcessingSeconds > 0.0 {
            compensation = min(lastAcceptedProcessingSeconds, maxPipelineLatencyCompensationSeconds)
        } else {
            compensation = 0.0
        }
        return (frameTimestamp - lastAcceptedTimestamp) > (maxGapSeconds + compensation)
    }

    /// Returns `true` when an in-progress partial quorum has gone stale (`> maxQuorumInterFrameGapSeconds`
    /// plus bounded previous-frame processing compensation since the last accepted frame, or
    /// non-monotonic clock regression), so the caller can silently recycle the operation without
    /// contaminating a fresh arrival with stale frames or burning a failed attempt.
    func isPartialQuorumStale(at timestamp: TimeInterval) -> Bool {
        guard maxQuorumInterFrameGapSeconds > 0.0, timestamp.isFinite else { return false }
        return state.withLock { s in
            guard s.activeOperationID != nil,
                  !s.rawQualityHistory.isEmpty,
                  let lastAccepted = s.lastAcceptedFrameTimestamp else {
                return false
            }
            return Self.isQuorumGapStale(
                frameTimestamp: timestamp,
                lastAcceptedTimestamp: lastAccepted,
                lastAcceptedProcessingSeconds: s.lastAcceptedFrameProcessingSeconds,
                maxGapSeconds: maxQuorumInterFrameGapSeconds
            )
        }
    }

    var isAntiSpoofingReady: Bool {
        antiSpoofingEvaluator.isModelReady
    }

    func recordAntiSpoofingUnavailableAudit(context: String) {
        antiSpoofingEvaluator.recordModelUnavailableAudit(context: context)
    }

    private static func resetOperationState(_ s: inout MatchState, activeOperationID: UUID?) {
        s.activeOperationID = activeOperationID
        s.rawQualityHistory.removeAll()
        s.latenciesMs.removeAll()
        s.lastResponse = nil
        s.didReportFirstFace = false
        s.lastAcceptedFrameTimestamp = nil
        s.lastAcceptedFrameProcessingSeconds = 0.0
        s.firstAbsenceTimestamp = nil
        s.pendingApproachSettle = false
    }

    func beginOperation(operationID: UUID) async throws {
        state.withLock { Self.resetOperationState(&$0, activeOperationID: operationID) }
        antiSpoofingEvaluator.reset()
        do {
            try await adjudicator.beginAuthenticationOperation(operationID: operationID)
        } catch {
            state.withLock { s in
                if s.activeOperationID == operationID {
                    s.activeOperationID = nil
                }
            }
            throw error
        }
    }

    func processProbeImageDetailed(
        _ image: CGImage,
        timestamp: TimeInterval,
        poseDirection: FacePoseDirection? = nil,
        precomputedObservation: VNFaceObservation? = nil,
        precomputedCaptureQuality: Double? = nil,
        precomputedFaceCount: Int = 1,
        cameraSource: CameraSourceKind = .builtIn
    ) async throws -> MatcherProbeStepResult {
        let processingStartedAt = CACurrentMediaTime()
        let activeConfig: (operationID: UUID, minFaceSpanRatio: Double, minDetectionConfidence: Double)? = state.withLock { s in
            guard let opID = s.activeOperationID else { return nil }
            return (opID, s.minFaceSpanRatio, s.minDetectionConfidence)
        }
        guard let activeConfig else { return .noFace }
        let operationID = activeConfig.operationID
        let minSpanRatio = activeConfig.minFaceSpanRatio
        let minDetConf = activeConfig.minDetectionConfidence
        let minPixelDim: CGFloat = antiSpoofingEvaluator.requiresLivenessCrop
            ? AntiSpoofCropSpec.minFaceWidthPx
            : 0.0

        func recordNoFaceAbsence() {
            guard enableApproachSettleFrame, timestamp.isFinite else { return }
            state.withLock { s in
                guard s.activeOperationID == operationID, s.rawQualityHistory.isEmpty else { return }
                if let firstAbs = s.firstAbsenceTimestamp {
                    if timestamp < firstAbs {
                        s.firstAbsenceTimestamp = timestamp
                    } else if (timestamp - firstAbs) >= approachAbsenceSettleThresholdSeconds {
                        s.pendingApproachSettle = true
                    }
                } else {
                    s.firstAbsenceTimestamp = timestamp
                }
            }
        }

        func recordFaceTooFarTransition() {
            guard enableApproachSettleFrame else { return }
            state.withLock { s in
                guard s.activeOperationID == operationID, s.rawQualityHistory.isEmpty else { return }
                s.pendingApproachSettle = true
                if s.firstAbsenceTimestamp == nil && timestamp.isFinite {
                    s.firstAbsenceTimestamp = timestamp
                }
            }
        }

        let effectiveMinSpan = FaceProximityGeometry.effectiveMinSpanRatio(
            minFaceSpanRatio: minSpanRatio,
            minPixelDimension: Double(minPixelDim),
            imageWidth: image.width,
            imageHeight: image.height
        )

        let obs: VNFaceObservation
        let captureQuality: Double?
        let detectedFaceCount: Int
        if let precomputed = precomputedObservation {
            if minDetConf > 0.0 && Double(precomputed.confidence) < minDetConf {
                recordNoFaceAbsence()
                return .noFace
            }
            guard let metrics = FaceProximityGeometry.measure(
                visionBoundingBox: precomputed.boundingBox,
                imageWidth: image.width,
                imageHeight: image.height
            ) else {
                recordNoFaceAbsence()
                return .noFace
            }
            if !FaceProximityGeometry.passesGate(
                metrics,
                minFaceSpanRatio: minSpanRatio,
                minPixelDimension: Double(minPixelDim)
            ) {
                recordFaceTooFarTransition()
                return .faceTooFar(
                    spanRatio: metrics.spanRatio,
                    minSpanRatio: effectiveMinSpan,
                    faceWidthPx: metrics.roundedWidthPx,
                    faceHeightPx: metrics.roundedHeightPx
                )
            }
            obs = precomputed
            captureQuality = precomputedCaptureQuality ?? aligner.evaluateCaptureQuality(for: obs, in: image)
            detectedFaceCount = max(1, precomputedFaceCount)
        } else {
            let outcome = aligner.detectPrimaryFaceWithLandmarksQualityAndCount(
                in: image,
                minFaceSpanRatio: minSpanRatio,
                minDetectionConfidence: minDetConf,
                minFacePixelDimension: minPixelDim
            )
            switch outcome {
            case .noFace:
                recordNoFaceAbsence()
                return .noFace
            case .faceTooFar(let span, let widthPx, let heightPx, _):
                recordFaceTooFarTransition()
                return .faceTooFar(
                    spanRatio: span,
                    minSpanRatio: effectiveMinSpan,
                    faceWidthPx: widthPx,
                    faceHeightPx: heightPx
                )
            case .detected(let detectedObs, let detectedQuality, let faceCount):
                obs = detectedObs
                captureQuality = precomputedCaptureQuality ?? detectedQuality
                detectedFaceCount = faceCount
            }
        }

        // Rising-edge approach settle: skip 1 boundary-crossing frame (~100 ms) after prolonged
        // absence or `.faceTooFar` so mid-stride leaning-in motion blur does not poison PAD frame 1.
        // Zero latency added when the user is already seated on lock/wake (`pendingApproachSettle == false`).
        let shouldSkipForApproachSettle: Bool = state.withLock { s in
            guard s.activeOperationID == operationID else { return false }
            s.firstAbsenceTimestamp = nil
            if s.rawQualityHistory.isEmpty && s.pendingApproachSettle {
                s.pendingApproachSettle = false
                return true
            }
            s.pendingApproachSettle = false
            return false
        }
        if shouldSkipForApproachSettle {
            return .approachSettleSkipped
        }

        // Single-person evolution invariant: if 2+ faces appear in the frame, immediately invalidate
        // the active update window even if subsequent alignment/crop rejects the frame.
        if detectedFaceCount != 1 {
            await adjudicator.invalidateActiveUpdateWindow(
                operationID: operationID,
                reason: "multiple_faces_detected(count=\(detectedFaceCount))"
            )
        }

        // Reuse Capture-side V4 pose classifier (`PoseBucketClassifier`) & Vision capture quality gate.
        let yawDeg = (obs.yaw?.doubleValue ?? 0.0) * (180.0 / .pi)
        let pitchDeg = (obs.pitch?.doubleValue ?? 0.0) * (180.0 / .pi)
        let isExtreme = poseClassifier.isExtremePose(pitchDegrees: pitchDeg, yawDegrees: yawDeg)
        let resolvedPose = poseDirection ?? poseClassifier.classify(pitchDegrees: pitchDeg, yawDegrees: yawDeg)
        let detectionConf = Double(obs.confidence)

        let landmarks = FaceAligner.extractFivePoints(from: obs, imageWidth: image.width, imageHeight: image.height)

        // Pre-validate unaligned 384x384 Rec.601 PAD crop bounds per REPORT.md §4.3 before running
        // either model (`minFaceWidthPx = 60`, zero padding, NO 5-point alignment).
        let padCropRect: CGRect?
        if antiSpoofingEvaluator.requiresLivenessCrop {
            guard let rect = AntiSpoofCropSpec.cropRect(
                visionBoundingBox: obs.boundingBox,
                imageWidth: CGFloat(image.width),
                imageHeight: CGFloat(image.height)
            ) else {
                // Per REPORT.md §4.3: face width/height < 60 px -> skip frame cleanly (never pass degenerate crop).
                return .noFace
            }
            padCropRect = rect
        } else {
            padCropRect = nil
        }

        // Overlap Branch B (384x384 PAD crop + AntiSpoof CoreML) concurrently with Branch A
        // (112x112 alignment + ArcFace CoreML). Branch B is pure (no evaluator mutation or audit
        // log write) until Branch A succeeds and the operation is confirmed still active.
        struct PadBranchOutput: Sendable {
            let evaluation: AntiSpoofingEvaluator.PrecomputedFrameEvaluation
            let diagnosticsProvider: (@Sendable () -> AntiSpoofFrameDiagnostics)?
        }
        let padBranchTask: Task<PadBranchOutput, Never>?
        if let padCropRect {
            let evaluator = antiSpoofingEvaluator
            let padSide = evaluator.livenessCropSideLength
            let imgW = image.width
            let imgH = image.height
            let bbox = obs.boundingBox
            padBranchTask = Task.detached(priority: .userInitiated) { () -> PadBranchOutput in
                let extractedPadCrop = AntiSpoofCropExtractor.extractGrayscaleCrop(
                    from: image,
                    cropRectTopLeft: padCropRect,
                    targetSideLength: padSide
                )
                let evaluation = evaluator.evaluateFrameLivenessPure(
                    grayscaleCrop384: extractedPadCrop,
                    landmarks: landmarks
                )
                let diagnosticsProvider: (@Sendable () -> AntiSpoofFrameDiagnostics)?
                if let crop = extractedPadCrop {
                    diagnosticsProvider = {
                        AntiSpoofCropExtractor.computeDiagnostics(
                            imageWidth: imgW,
                            imageHeight: imgH,
                            visionBoundingBox: bbox,
                            crop: crop
                        )
                    }
                } else {
                    diagnosticsProvider = nil
                }
                return PadBranchOutput(evaluation: evaluation, diagnosticsProvider: diagnosticsProvider)
            }
        } else {
            padBranchTask = nil
        }

        guard let alignedCrop = aligner.alignAndExtractGrayscale(
            from: image,
            targetSideLength: provider.inputSideLength,
            precomputedObservation: obs,
            precomputedFivePoints: landmarks
        ) else {
            padBranchTask?.cancel()
            return .noFace
        }

        let facePrint: FacePrintOutput
        do {
            facePrint = try provider.extractFacePrint(from: alignedCrop)
        } catch {
            padBranchTask?.cancel()
            throw error
        }

        let precomputedPad = await padBranchTask?.value

        let frameIndex: Int? = state.withLock { s in
            guard s.activeOperationID == operationID else { return nil }
            s.latenciesMs.append(facePrint.inferenceMilliseconds)
            s.rawQualityHistory.append(facePrint.confidence)
            return s.rawQualityHistory.count - 1
        }
        guard let frameIndex else { return .noFace }

        let antiSpoofStep: (sessionAccepted: Bool, frameLivePassed: Bool)
        if let precomputedPad {
            antiSpoofStep = antiSpoofingEvaluator.commitPrecomputedFrame(
                precomputedPad.evaluation,
                embedding: facePrint.embedding,
                landmarks: landmarks,
                diagnosticsProvider: precomputedPad.diagnosticsProvider
            )
        } else {
            antiSpoofStep = antiSpoofingEvaluator.ingestFrameDetailed(
                embedding: facePrint.embedding,
                landmarks: landmarks,
                grayscaleCrop384: nil,
                diagnosticsProvider: nil
            )
        }

        let probeFrame = AdjudicationProbeFrame(
            operationID: operationID,
            frameIndex: frameIndex,
            timestamp: timestamp,
            embedding: facePrint.embedding,
            rawQualityScore: facePrint.confidence,
            poseDirection: resolvedPose,
            antiSpoofingFramePassed: antiSpoofStep.sessionAccepted,
            detectionConfidence: detectionConf,
            captureQuality: captureQuality,
            isExtremePose: isExtreme,
            detectedFaceCount: detectedFaceCount,
            perFrameLivenessPassed: antiSpoofStep.frameLivePassed,
            cameraSource: cameraSource
        )

        let response = try await adjudicator.submitProbeFrame(probeFrame)

        let processingDuration = max(0.0, CACurrentMediaTime() - processingStartedAt)
        let isFirstFace: Bool? = state.withLock { s in
            guard s.activeOperationID == operationID else { return nil }
            s.lastResponse = response
            s.lastAcceptedFrameTimestamp = timestamp
            s.lastAcceptedFrameProcessingSeconds = processingDuration
            let first = !s.didReportFirstFace
            s.didReportFirstFace = true
            return first
        }
        guard let isFirstFace else { return .noFace }

        return .evaluated(MatcherFrameStepOutcome(
            operationID: operationID,
            firstFaceDetected: isFirstFace,
            discreteConfidence: response.discreteConfidence,
            rawQualityScore: response.rawQualityScore,
            framesEvaluated: response.framesEvaluated,
            quorumFramesRequired: response.quorumFramesRequired,
            quorumReached: response.quorumReached,
            inferenceMilliseconds: facePrint.inferenceMilliseconds
        ))
    }

    /// Produces the Matching module's independent conclusion from discrete confidence tier,
    /// raw quality floor, and anti-spoofing / multi-frame consistency check.
    func finalizeMatcherDecision() -> MatcherDecision? {
        let snapshot: (operationID: UUID, response: AdjudicationFrameResponse, qualities: [Float], latencies: [Double])? = state.withLock { s in
            guard let operationID = s.activeOperationID, let response = s.lastResponse else {
                return nil
            }
            return (operationID, response, s.rawQualityHistory, s.latenciesMs)
        }
        guard let snapshot else {
            return nil
        }

        let operationID = snapshot.operationID
        let response = snapshot.response
        let meanQuality: Float = snapshot.qualities.isEmpty
            ? 0.0
            : (snapshot.qualities.reduce(Float(0), +) / Float(snapshot.qualities.count))

        let spoofVerdict = antiSpoofingEvaluator.evaluateVerdict(
            minFramesRequired: response.quorumFramesRequired
        )

        // If the operation was cancelled concurrently while computing the verdict, abort cleanly.
        guard state.withLock({ $0.activeOperationID == operationID }) else {
            return nil
        }

        let qualityOK = meanQuality >= minRawQualityScore
        let tierOK = response.discreteConfidence.meetsUnlockConfidenceBar && response.matchedUserID != nil
        let matched = response.quorumReached && tierOK && qualityOK && spoofVerdict.antiSpoofingVerified

        let failureReason: String?
        if matched {
            failureReason = nil
        } else if !spoofVerdict.antiSpoofingVerified {
            failureReason = spoofVerdict.failureReason
        } else if !response.quorumReached {
            failureReason = "Quorum not reached (\(response.framesEvaluated)/\(response.quorumFramesRequired))."
        } else if !qualityOK {
            failureReason = "Mean raw quality score \(meanQuality) below floor \(minRawQualityScore)."
        } else {
            failureReason = "Discrete confidence tier '\(response.discreteConfidence.rawValue)' below unlock bar."
        }

        return MatcherDecision(
            operationID: operationID,
            matched: matched,
            matchedUserID: matched ? response.matchedUserID : nil,
            discreteConfidence: response.discreteConfidence,
            meanRawQualityScore: meanQuality,
            antiSpoofingVerified: spoofVerdict.antiSpoofingVerified,
            spoofSuspected: spoofVerdict.spoofSuspected,
            livenessModelAttached: spoofVerdict.livenessModelAttached,
            framesEvaluated: response.framesEvaluated,
            inferenceLatenciesMs: snapshot.latencies,
            failureReason: failureReason
        )
    }

    func cancelOperation() async {
        let opID: UUID? = state.withLock { s in
            let existing = s.activeOperationID
            Self.resetOperationState(&s, activeOperationID: nil)
            return existing
        }
        antiSpoofingEvaluator.reset()
        if let opID {
            await adjudicator.cancelOperation(operationID: opID)
        }
    }
}
