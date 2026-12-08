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

nonisolated final class IdentityMatcher: Sendable {
    private struct MatchState: Sendable {
        var activeOperationID: UUID?
        var rawQualityHistory: [Float] = []
        var latenciesMs: [Double] = []
        var lastResponse: AdjudicationFrameResponse?
        var didReportFirstFace: Bool = false
    }

    let provider: any FacePrintModelProvider
    let aligner: FaceAligner
    private let adjudicator: any UnlockAdjudicating
    private let antiSpoofingEvaluator: AntiSpoofingEvaluator
    private let poseClassifier: PoseBucketClassifier
    private let minRawQualityScore: Float

    private let state = Mutex<MatchState>(MatchState())

    init(
        provider: any FacePrintModelProvider,
        adjudicator: any UnlockAdjudicating,
        aligner: FaceAligner = FaceAligner(),
        antiSpoofingEvaluator: AntiSpoofingEvaluator = AntiSpoofingEvaluator(),
        poseClassifier: PoseBucketClassifier = PoseBucketClassifier(configuration: .defaultMac),
        minRawQualityScore: Float = 0.25
    ) {
        self.provider = provider
        self.adjudicator = adjudicator
        self.aligner = aligner
        self.antiSpoofingEvaluator = antiSpoofingEvaluator
        self.poseClassifier = poseClassifier
        self.minRawQualityScore = minRawQualityScore
    }

    var isAntiSpoofingReady: Bool {
        antiSpoofingEvaluator.isModelReady
    }

    func recordAntiSpoofingUnavailableAudit(context: String) {
        antiSpoofingEvaluator.recordModelUnavailableAudit(context: context)
    }

    func beginOperation(operationID: UUID) async throws {
        state.withLock { s in
            s.rawQualityHistory.removeAll()
            s.latenciesMs.removeAll()
            s.lastResponse = nil
            s.didReportFirstFace = false
            s.activeOperationID = operationID
        }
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

    /// Processes a single captured face frame:
    ///   1. Vision 5-point similarity alignment -> `GrayscaleFaceCrop`
    ///   2. Native Swift `FacePrintModelProvider.extractFacePrint` -> 512-d L2-norm + raw confidence
    ///   3. Anti-spoofing / multi-frame temporal consistency ingestion
    ///   4. Submits raw `FacePrint` across `UnlockAdjudicating` -> receives discrete tier + raw quality
    func processProbeImage(
        _ image: CGImage,
        timestamp: TimeInterval,
        poseDirection: FacePoseDirection? = nil,
        precomputedObservation: VNFaceObservation? = nil,
        precomputedCaptureQuality: Double? = nil,
        precomputedFaceCount: Int = 1,
        cameraSource: CameraSourceKind = .builtIn
    ) async throws -> MatcherFrameStepOutcome? {
        guard let operationID = state.withLock({ $0.activeOperationID }) else { return nil }

        let obs: VNFaceObservation
        let captureQuality: Double?
        let detectedFaceCount: Int
        if let precomputed = precomputedObservation {
            obs = precomputed
            captureQuality = precomputedCaptureQuality ?? aligner.evaluateCaptureQuality(for: obs, in: image)
            detectedFaceCount = max(1, precomputedFaceCount)
        } else {
            guard let detected = aligner.detectPrimaryFaceWithLandmarksQualityAndCount(in: image) else {
                return nil
            }
            obs = detected.observation
            captureQuality = precomputedCaptureQuality ?? detected.captureQuality
            detectedFaceCount = detected.detectedFaceCount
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
        guard let alignedCrop = aligner.alignAndExtractGrayscale(
            from: image,
            targetSideLength: provider.inputSideLength,
            precomputedObservation: obs,
            precomputedFivePoints: landmarks
        ) else {
            return nil
        }

        // Extract unaligned 384x384 Rec.601 grayscale PAD crop strictly per REPORT.md §4.3
        // (`expansion = 2.00`, `dyRatio = -0.15`, `minFaceWidthPx = 60`, zero padding, NO 5-point alignment).
        let padCrop: GrayscaleFaceCrop?
        let padDiagnosticsProvider: (@Sendable () -> AntiSpoofFrameDiagnostics)?
        if antiSpoofingEvaluator.requiresLivenessCrop {
            guard let padCropRect = AntiSpoofCropSpec.cropRect(
                visionBoundingBox: obs.boundingBox,
                imageWidth: CGFloat(image.width),
                imageHeight: CGFloat(image.height)
            ) else {
                // Per REPORT.md §4.3: face width/height < 60 px -> skip frame cleanly (never pass degenerate crop).
                return nil
            }
            let extractedPadCrop = AntiSpoofCropExtractor.extractGrayscaleCrop(
                from: image,
                cropRectTopLeft: padCropRect,
                targetSideLength: antiSpoofingEvaluator.livenessCropSideLength
            )
            padCrop = extractedPadCrop
            if let extractedPadCrop {
                let imgW = image.width
                let imgH = image.height
                let bbox = obs.boundingBox
                padDiagnosticsProvider = {
                    AntiSpoofCropExtractor.computeDiagnostics(
                        imageWidth: imgW,
                        imageHeight: imgH,
                        visionBoundingBox: bbox,
                        crop: extractedPadCrop
                    )
                }
            } else {
                padDiagnosticsProvider = nil
            }
        } else {
            padCrop = nil
            padDiagnosticsProvider = nil
        }

        let facePrint = try provider.extractFacePrint(from: alignedCrop)

        let frameIndex: Int? = state.withLock { s in
            guard s.activeOperationID == operationID else { return nil }
            s.latenciesMs.append(facePrint.inferenceMilliseconds)
            s.rawQualityHistory.append(facePrint.confidence)
            return s.rawQualityHistory.count - 1
        }
        guard let frameIndex else { return nil }

        let antiSpoofStep = antiSpoofingEvaluator.ingestFrameDetailed(
            embedding: facePrint.embedding,
            landmarks: landmarks,
            grayscaleCrop384: padCrop,
            diagnosticsProvider: padDiagnosticsProvider
        )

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

        let isFirstFace: Bool? = state.withLock { s in
            guard s.activeOperationID == operationID else { return nil }
            s.lastResponse = response
            let first = !s.didReportFirstFace
            s.didReportFirstFace = true
            return first
        }
        guard let isFirstFace else { return nil }

        return MatcherFrameStepOutcome(
            operationID: operationID,
            firstFaceDetected: isFirstFace,
            discreteConfidence: response.discreteConfidence,
            rawQualityScore: response.rawQualityScore,
            framesEvaluated: response.framesEvaluated,
            quorumFramesRequired: response.quorumFramesRequired,
            quorumReached: response.quorumReached,
            inferenceMilliseconds: facePrint.inferenceMilliseconds
        )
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
            s.activeOperationID = nil
            s.rawQualityHistory.removeAll()
            s.latenciesMs.removeAll()
            s.lastResponse = nil
            s.didReportFirstFace = false
            return existing
        }
        antiSpoofingEvaluator.reset()
        if let opID {
            await adjudicator.cancelOperation(operationID: opID)
        }
    }
}
