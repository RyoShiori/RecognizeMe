// SPDX-License-Identifier: GPL-3.0-only
//
//  AntiSpoofingSlot.swift
//  RecognizeMe
//
//  Production neural anti-spoofing (PAD) evaluator combining:
//    1. CoreML 3-port PAD model (`AntiSpoofCoreMLProvider`, `AntiSpoofLiveness.mlmodelc`, v1.0.0):
//       - Unaligned `384x384` Rec.601 grayscale expanded crop (`expansion = 2.00`, `dyRatio = -0.15`,
//         zero padding, `[0, 255]` Float32 input — strictly per `REPORT.md §4.3`).
//       - Session aggregation policy: compute the **median** of per-frame Platt-calibrated
//         `log_cosine` across all frames in the adjudication quorum window and compare against
//         `τ = 0.5300` (read from bundled `manifest.json`).
//       - Fail-closed discipline: missing/unavailable model, load error, crop rasterization error,
//         or CoreML inference exception ALWAYS fails closed (`antiSpoofingVerified = false`) and
//         records a zero-image JSONL audit event (`anti-spoof-audit.jsonl`). Never falls back to
//         placeholder heuristics to fake a pass.
//    2. Co-enforced multi-frame temporal identity consistency + frozen identical-frame rejection
//       (retained strictly as a defense-in-depth AND-gate alongside neural PAD, never as a
//       degraded pass fallback).
//

import CoreGraphics
import Foundation
import Synchronization

/// Zero-image per-frame scalar diagnostics (dimensions, luminance, sharpness, macOS video effects).
nonisolated struct AntiSpoofFrameDiagnostics: Equatable, Sendable {
    let imageWidth: Int
    let imageHeight: Int
    let faceWidthPx: Int
    let faceHeightPx: Int
    let cropMeanGray: Float
    let cropStdGray: Float
    let cropLaplacianVar: Float
    let portraitEffectEnabled: Bool
    let centerStageEnabled: Bool
    let studioLightEnabled: Bool
}

/// Per-frame output from a neural PAD anti-spoofing model.
nonisolated struct AntiSpoofModelOutput: Equatable, Sendable {
    let livenessScore: Float
    let logCosine: Float
    let embedding256: [Float]
}

/// Pluggable anti-spoofing model slot for PAD / liveness CoreML models.
nonisolated protocol AntiSpoofingModelProvider: AnyObject, Sendable {
    var modelIdentifier: String { get }
    var modelVersion: String { get }
    /// Deployed Platt-calibrated `log_cosine` threshold sourced from `manifest.json` (`0.5300`).
    var deploymentThreshold: Float { get }
    /// Expected grayscale square side length (`384`).
    var inputSideLength: Int { get }
    var isAvailable: Bool { get }
    func evaluateLiveness(
        grayscaleCrop384: GrayscaleFaceCrop,
        landmarks: FivePointFaceLandmarks?
    ) throws -> AntiSpoofModelOutput
}

/// Quorum configuration for multi-frame liveness and temporal consistency checks.
nonisolated struct LivenessQuorumConfiguration: Equatable, Sendable {
    var maxFrames: Int = 8
    var minLiveFramesToDecide: Int = 3
    /// Deployed Platt-calibrated `log_cosine` median threshold (`τ = 0.5300`, val EER calibration point).
    var scoreThreshold: Float = AntiSpoofModelManifest.defaultDeploymentThreshold
    /// Minimum inter-frame embedding self-consistency (`cosine >= 0.45`) across consecutive live frames
    /// to reject sudden frame-injection / identity-swap attacks (self-calibrated between imposter p99.9
    /// `0.276` and genuine p01 `0.577`).
    var minTemporalIdentityConsistency: Float = 0.45
    /// Rejects frozen / pixel-identical photo/video replay when inter-frame cosine exceeds `0.99995`
    /// AND landmark displacement stays below `0.25 px` across the entire quorum window.
    var maxStaticIdenticalCosine: Float = 0.99995
    var minLandmarkMicroMotionPixels: Double = 0.25
}

/// Outcome of the anti-spoofing + multi-frame consistency check for one authentication run.
nonisolated struct AntiSpoofSessionVerdict: Equatable, Sendable {
    let antiSpoofingVerified: Bool
    /// `true` when the production neural PAD model (`AntiSpoofLiveness`) is attached and active.
    let livenessModelAttached: Bool
    let framesEvaluated: Int
    let temporalConsistencyPassed: Bool
    /// `true` strictly when inter-frame embeddings and landmarks are frozen (static photo/screen freeze).
    let staticReplaySuspected: Bool
    /// `true` when the neural PAD model evaluated a complete quorum window and rejected `medianLogCosine < τ`.
    let padModelRejected: Bool
    /// Session-window median of per-frame `log_cosine` (nil if model unavailable or failed).
    let medianLogCosine: Float?
    let failureReason: String?

    /// Combined presentation-attack indicator forwarded to `UnlockAdjudicator` (counts toward
    /// `maxConsecutiveFailures` before engaging `.spoofSuspected` lockout).
    var spoofSuspected: Bool {
        staticReplaySuspected || padModelRejected
    }

    init(
        antiSpoofingVerified: Bool,
        livenessModelAttached: Bool,
        framesEvaluated: Int,
        temporalConsistencyPassed: Bool,
        staticReplaySuspected: Bool,
        padModelRejected: Bool = false,
        medianLogCosine: Float? = nil,
        failureReason: String?
    ) {
        self.antiSpoofingVerified = antiSpoofingVerified
        self.livenessModelAttached = livenessModelAttached
        self.framesEvaluated = framesEvaluated
        self.temporalConsistencyPassed = temporalConsistencyPassed
        self.staticReplaySuspected = staticReplaySuspected
        self.padModelRejected = padModelRejected
        self.medianLogCosine = medianLogCosine
        self.failureReason = failureReason
    }
}

/// Stateful per-session evaluator enforcing BOTH:
///   1. Production CoreML neural PAD (`median(log_cosine) >= τ` over the adjudication quorum window,
///      strictly fail-closed + audited on any model unavailability or runtime inference error).
///   2. Co-enforced multi-frame temporal identity consistency + frozen identical-frame rejection.
nonisolated final class AntiSpoofingEvaluator: Sendable {
    private struct FrameSample: Sendable {
        let embedding: [Float]
        let landmarks: FivePointFaceLandmarks?
    }

    private struct EvaluatorState: Sendable {
        var generation: UInt64 = 0
        var frames: [FrameSample] = []
        var modelLogCosineScores: [Float] = []
        var modelRawScores: [Float] = []
        var frameDiagnostics: [AntiSpoofFrameDiagnostics] = []
        var lastDeferredDiagnostics: (@Sendable () -> AntiSpoofFrameDiagnostics)? = nil
        var hasModelFailure: Bool = false
        var firstModelFailureDetail: String? = nil
        var loggedUnavailableForGeneration: Bool = false
    }

    private let config: LivenessQuorumConfiguration
    private let modelProvider: (any AntiSpoofingModelProvider)?
    private let auditLogURL: URL

    private let state = Mutex<EvaluatorState>(EvaluatorState())

    init(
        configuration: LivenessQuorumConfiguration? = nil,
        modelProvider: (any AntiSpoofingModelProvider)? = nil,
        auditLogURL: URL = RecognizeMeSharedPaths.antiSpoofAuditLogFileURL
    ) {
        if let configuration {
            self.config = configuration
        } else {
            var resolved = LivenessQuorumConfiguration()
            if let provider = modelProvider {
                resolved.scoreThreshold = provider.deploymentThreshold
            }
            self.config = resolved
        }
        self.modelProvider = modelProvider
        self.auditLogURL = auditLogURL
    }

    /// `true` when an attached neural PAD provider is loaded and ready for inference.
    var isModelReady: Bool {
        modelProvider?.isAvailable == true
    }

    /// `true` when an attached neural PAD provider requires `inputSideLength` crops per frame.
    var requiresLivenessCrop: Bool {
        modelProvider?.isAvailable == true
    }

    var livenessCropSideLength: Int {
        modelProvider?.inputSideLength ?? AntiSpoofCropSpec.targetSize
    }

    var activeModelVersion: String? {
        modelProvider?.modelVersion
    }

    func reset() {
        state.withLock { s in
            s.generation &+= 1
            s.frames.removeAll()
            s.modelLogCosineScores.removeAll()
            s.modelRawScores.removeAll()
            s.frameDiagnostics.removeAll()
            s.lastDeferredDiagnostics = nil
            s.hasModelFailure = false
            s.firstModelFailureDetail = nil
            s.loggedUnavailableForGeneration = false
        }
    }

    func recordModelUnavailableAudit(context: String) {
        AntiSpoofAuditLog.record(
            event: "pad_model_unavailable_fail_closed",
            modelVersion: modelProvider?.modelVersion,
            detail: context,
            fileURL: auditLogURL
        )
    }

    /// Ingests one authentication frame's embedding, landmarks, and unaligned `384x384` Rec.601 PAD crop.
    ///
    /// Session aggregation note:
    ///   Per the RecognizeMe PAD contract, neural liveness is decided by the **median** of per-frame
    ///   `log_cosine` across the adjudication quorum window compared against `τ = 0.5300` (not by
    ///   requiring every single individual frame to exceed `τ`, which would falsely engage hard
    ///   `.spoofSuspected` lockout inside `UnlockAdjudicator` on a single motion-blurred live frame).
    ///   Therefore, this method records each frame's `log_cosine` (or latches `hasModelFailure = true`
    ///   + writes an audit event on any crop/inference/availability error) and defers the session
    ///   verdict to `evaluateVerdict(minFramesRequired:)`.
    @discardableResult
    func ingestFrame(
        embedding: [Float],
        landmarks: FivePointFaceLandmarks?,
        grayscaleCrop384: GrayscaleFaceCrop? = nil,
        diagnostics: AntiSpoofFrameDiagnostics? = nil
    ) -> Bool {
        ingestFrameDetailed(
            embedding: embedding,
            landmarks: landmarks,
            grayscaleCrop384: grayscaleCrop384,
            diagnostics: diagnostics
        ).sessionAccepted
    }

    /// Ingests a probe frame and returns BOTH:
    ///   - `sessionAccepted`: whether session-level collection continues (`true` so multi-frame median
    ///     PAD decides in `evaluateVerdict`, keeping existing session anti-spoof semantics intact).
    ///   - `frameLivePassed`: per-frame neural PAD result (`logCosine >= config.scoreThreshold` with no
    ///     crop/inference error), used by template evolution to gate individual candidate frames.
    func ingestFrameDetailed(
        embedding: [Float],
        landmarks: FivePointFaceLandmarks?,
        grayscaleCrop384: GrayscaleFaceCrop? = nil,
        diagnostics: AntiSpoofFrameDiagnostics? = nil,
        diagnosticsProvider: (@Sendable () -> AntiSpoofFrameDiagnostics)? = nil
    ) -> (sessionAccepted: Bool, frameLivePassed: Bool) {
        let startGeneration = state.withLock { $0.generation }

        guard let provider = modelProvider, provider.isAvailable else {
            let shouldAudit: Bool = state.withLock { s in
                guard s.generation == startGeneration else { return false }
                s.frames.append(FrameSample(embedding: embedding, landmarks: landmarks))
                s.hasModelFailure = true
                if s.firstModelFailureDetail == nil {
                    s.firstModelFailureDetail = "Neural PAD model provider is unavailable."
                }
                if !s.loggedUnavailableForGeneration {
                    s.loggedUnavailableForGeneration = true
                    return true
                }
                return false
            }
            if shouldAudit {
                recordModelUnavailableAudit(context: "ingestFrame called without an available neural PAD model.")
            }
            return (sessionAccepted: true, frameLivePassed: false)
        }

        var evaluatedLogCosine: Float? = nil
        var evaluatedRawScore: Float? = nil
        var failureEvent: String? = nil
        var failureDetail: String? = nil

        if let crop384 = grayscaleCrop384 {
            do {
                let out = try provider.evaluateLiveness(grayscaleCrop384: crop384, landmarks: landmarks)
                guard out.logCosine.isFinite,
                      out.logCosine >= 0.0,
                      out.logCosine <= 1.0,
                      out.livenessScore.isFinite,
                      out.embedding256.count == AntiSpoofCoreMLProvider.expectedEmbeddingDimension,
                      out.embedding256.allSatisfy(\.isFinite) else {
                    failureEvent = "pad_inference_failed"
                    failureDetail = "Non-finite or invalid PAD output tensor."
                    throw AntiSpoofProviderError.invalidOutputTensor(failureDetail ?? "invalid output")
                }
                evaluatedLogCosine = out.logCosine
                evaluatedRawScore = out.livenessScore
            } catch {
                if failureEvent == nil {
                    failureEvent = "pad_inference_failed"
                    failureDetail = error.localizedDescription
                }
            }
        } else {
            failureEvent = "pad_crop_failed"
            failureDetail = "Missing 384x384 PAD grayscale crop for active neural model."
        }

        if let event = failureEvent, let detail = failureDetail {
            AntiSpoofAuditLog.record(
                event: event,
                modelVersion: provider.modelVersion,
                detail: detail,
                fileURL: auditLogURL
            )
        }

        let frameLivePassed: Bool = {
            guard let logCosine = evaluatedLogCosine, failureEvent == nil else { return false }
            return logCosine >= config.scoreThreshold
        }()

        state.withLock { s in
            guard s.generation == startGeneration else { return }
            s.frames.append(FrameSample(embedding: embedding, landmarks: landmarks))
            if let diagnostics {
                s.frameDiagnostics.append(diagnostics)
                s.lastDeferredDiagnostics = nil
            } else if let diagnosticsProvider {
                s.lastDeferredDiagnostics = diagnosticsProvider
            }
            if let logCosine = evaluatedLogCosine, let rawScore = evaluatedRawScore {
                s.modelLogCosineScores.append(logCosine)
                s.modelRawScores.append(rawScore)
            } else {
                s.hasModelFailure = true
                if s.firstModelFailureDetail == nil {
                    s.firstModelFailureDetail = failureDetail ?? "Neural PAD inference error."
                }
            }
        }

        return (sessionAccepted: true, frameLivePassed: frameLivePassed)
    }

    /// Evaluates the collected multi-frame sequence using BOTH:
    ///   1. Fail-closed neural PAD session verdict: `median(log_cosine) >= τ` (`0.5300`).
    ///   2. Co-enforced temporal identity consistency + frozen identical-frame replay rejection.
    func evaluateVerdict(minFramesRequired: Int) -> AntiSpoofSessionVerdict {
        let snapshot = state.withLock { s in
            (
                frames: s.frames,
                logCosineScores: s.modelLogCosineScores,
                rawScores: s.modelRawScores,
                diagnostics: s.frameDiagnostics,
                deferredDiagnostics: s.lastDeferredDiagnostics,
                hasModelFailure: s.hasModelFailure,
                failureDetail: s.firstModelFailureDetail
            )
        }
        let count = snapshot.frames.count
        let hasModel = (modelProvider?.isAvailable == true)

        // 0. Strict fail-closed gate: missing/unavailable neural PAD model NEVER falls back to heuristics!
        guard hasModel else {
            let shouldAudit: Bool = state.withLock { s in
                if !s.loggedUnavailableForGeneration {
                    s.loggedUnavailableForGeneration = true
                    return true
                }
                return false
            }
            if shouldAudit {
                recordModelUnavailableAudit(context: "evaluateVerdict called without an available neural PAD model.")
            }
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: false,
                framesEvaluated: count,
                temporalConsistencyPassed: false,
                staticReplaySuspected: false,
                medianLogCosine: nil,
                failureReason: "Neural PAD model unavailable (fail-closed; no heuristic fallback)."
            )
        }

        // 0b. Strict fail-closed gate: any crop or inference exception aborts verification immediately.
        if snapshot.hasModelFailure {
            let detail = snapshot.failureDetail ?? "Neural PAD inference error."
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: true,
                framesEvaluated: count,
                temporalConsistencyPassed: false,
                staticReplaySuspected: false,
                medianLogCosine: Self.computeMedian(snapshot.logCosineScores),
                failureReason: "Neural PAD failed closed: \(detail)"
            )
        }

        let requiredFrames = max(1, minFramesRequired)
        guard count >= requiredFrames else {
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: true,
                framesEvaluated: count,
                temporalConsistencyPassed: false,
                staticReplaySuspected: false,
                medianLogCosine: Self.computeMedian(snapshot.logCosineScores),
                failureReason: "Insufficient frames for anti-spoofing quorum (\(count)/\(requiredFrames))."
            )
        }

        // 1. Co-enforced temporal identity consistency + frozen identical-frame replay AND-gate.
        var minPairCosine: Float = 1.0
        var maxLandmarkShift: Double = 0.0
        var hasLandmarkPairs = false

        if count >= 2 {
            for i in 1..<count {
                let prev = snapshot.frames[i - 1]
                let curr = snapshot.frames[i]
                let cos = FacePrintVectorMath.cosineSimilarity(prev.embedding, curr.embedding)
                if cos < minPairCosine { minPairCosine = cos }

                if let prevLM = prev.landmarks, let currLM = curr.landmarks {
                    hasLandmarkPairs = true
                    let shifts = zip(prevLM.asArray, currLM.asArray).map { a, b in
                        hypot(Double(a.x - b.x), Double(a.y - b.y))
                    }
                    if !shifts.isEmpty {
                        let meanShift = shifts.reduce(0.0, +) / Double(shifts.count)
                        if meanShift > maxLandmarkShift {
                            maxLandmarkShift = meanShift
                        }
                    }
                }
            }
        }

        let temporalConsistent = (count < 2) || (minPairCosine >= config.minTemporalIdentityConsistency)

        let staticReplay: Bool
        if count >= 2 {
            let embeddingsFrozen = (minPairCosine >= config.maxStaticIdenticalCosine)
            let landmarksFrozen = !hasLandmarkPairs || (maxLandmarkShift < config.minLandmarkMicroMotionPixels)
            staticReplay = embeddingsFrozen && landmarksFrozen
        } else {
            staticReplay = false
        }

        let medianProb = Self.computeMedian(snapshot.logCosineScores)

        if staticReplay {
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: true,
                framesEvaluated: count,
                temporalConsistencyPassed: temporalConsistent,
                staticReplaySuspected: true,
                medianLogCosine: medianProb,
                failureReason: "Static identical frame replay suspected (zero inter-frame micro-variation)."
            )
        }

        if !temporalConsistent {
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: true,
                framesEvaluated: count,
                temporalConsistencyPassed: false,
                staticReplaySuspected: false,
                medianLogCosine: medianProb,
                failureReason: "Multi-frame temporal consistency failed (min cosine \(minPairCosine))."
            )
        }

        // 2. Neural PAD quorum window median adjudication (`median(log_cosine) >= τ = 0.5300`).
        guard snapshot.logCosineScores.count >= requiredFrames,
              let medianLogCosine = medianProb,
              medianLogCosine.isFinite else {
            AntiSpoofAuditLog.record(
                event: "pad_inference_failed",
                modelVersion: modelProvider?.modelVersion,
                detail: "Missing PAD scores for quorum window (\(snapshot.logCosineScores.count)/\(requiredFrames)).",
                fileURL: auditLogURL
            )
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: true,
                framesEvaluated: count,
                temporalConsistencyPassed: true,
                staticReplaySuspected: false,
                medianLogCosine: medianProb,
                failureReason: "Neural PAD score count incomplete (\(snapshot.logCosineScores.count)/\(requiredFrames))."
            )
        }

        let threshold = config.scoreThreshold
        let modelPassed = (medianLogCosine >= threshold)
        if !modelPassed {
            let scoresStr = snapshot.logCosineScores.map { String(format: "%.4f", $0) }.joined(separator: ",")
            let rawStr = snapshot.rawScores.map { String(format: "%.3f", $0) }.joined(separator: ",")
            let diagStr: String
            if let d = snapshot.diagnostics.last ?? snapshot.deferredDiagnostics?() {
                let fx = "P\(d.portraitEffectEnabled ? 1 : 0)/C\(d.centerStageEnabled ? 1 : 0)/S\(d.studioLightEnabled ? 1 : 0)"
                diagStr = String(
                    format: " img=%dx%d face=%dx%d mean=%.1f std=%.1f lap=%.1f fx=%@",
                    d.imageWidth, d.imageHeight, d.faceWidthPx, d.faceHeightPx,
                    d.cropMeanGray, d.cropStdGray, d.cropLaplacianVar, fx
                )
            } else {
                diagStr = ""
            }
            AntiSpoofAuditLog.record(
                event: "pad_spoof_rejected",
                modelVersion: modelProvider?.modelVersion,
                detail: String(
                    format: "median_log_cosine=%.4f_below_threshold=%.4f_frames=%d scores=[%@] raw=[%@]%@",
                    medianLogCosine,
                    threshold,
                    snapshot.logCosineScores.count,
                    scoresStr,
                    rawStr,
                    diagStr
                ),
                fileURL: auditLogURL
            )
        }

        return AntiSpoofSessionVerdict(
            antiSpoofingVerified: modelPassed,
            livenessModelAttached: true,
            framesEvaluated: count,
            temporalConsistencyPassed: true,
            staticReplaySuspected: false,
            padModelRejected: !modelPassed,
            medianLogCosine: medianLogCosine,
            failureReason: modelPassed
                ? nil
                : String(
                    format: "Neural PAD rejected (median log_cosine %.4f < %.4f across %d frames).",
                    medianLogCosine,
                    threshold,
                    snapshot.logCosineScores.count
                )
        )
    }

    /// Computes exact sample median (middle element for odd count, average of middle two for even count).
    static func computeMedian(_ values: [Float]) -> Float? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return 0.5 * (sorted[mid - 1] + sorted[mid])
    }
}
