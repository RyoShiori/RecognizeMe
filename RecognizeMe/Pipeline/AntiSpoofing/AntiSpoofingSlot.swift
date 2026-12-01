//
//  AntiSpoofingSlot.swift
//  RecognizeMe
//
//  Pluggable anti-spoofing architecture slot:
//    - Reserves `AntiSpoofingModelProvider` (`384x384` grayscale input -> `livenessScore`,
//      `embedding256`, `logCosine`, optional `planarityScore`) + `LivenessQuorumConfiguration`
//      for drop-in PAD model integration.
//    - Enforces multi-frame identity consistency and rejects frozen/static photo replay attacks
//      by requiring natural inter-frame landmark/embedding micro-variation.
//    - Explicitly reports `livenessModelAttached = false` when no neural PAD model is installed.
//

import CoreGraphics
import Foundation

/// Per-frame output from a neural PAD anti-spoofing model.
nonisolated struct AntiSpoofModelOutput: Equatable, Sendable {
    let livenessScore: Float
    let logCosine: Float
    let embedding256: [Float]
    let planarityScore: Float?
}

/// Pluggable anti-spoofing model slot for PAD / liveness model drop-in.
nonisolated protocol AntiSpoofingModelProvider: AnyObject, Sendable {
    var modelIdentifier: String { get }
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
    var scoreThreshold: Float = 0.50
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
    /// `true` only when a real neural PAD model is attached; `false` in v1 multi-frame-consistency-only mode.
    let livenessModelAttached: Bool
    let framesEvaluated: Int
    let temporalConsistencyPassed: Bool
    let staticReplaySuspected: Bool
    let failureReason: String?
}

/// Stateful per-session evaluator combining:
///   1. v1 multi-frame temporal identity consistency + frozen-photo static-replay rejection
///   2. Optional drop-in `AntiSpoofingModelProvider` neural liveness quorum when attached.
nonisolated final class AntiSpoofingEvaluator: @unchecked Sendable {
    private struct FrameSample {
        let embedding: [Float]
        let landmarks: FivePointFaceLandmarks?
    }

    private let config: LivenessQuorumConfiguration
    private let modelProvider: (any AntiSpoofingModelProvider)?

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var frames: [FrameSample] = []
    private var modelLiveFrameCount: Int = 0
    private var modelEvaluatedCount: Int = 0

    init(
        configuration: LivenessQuorumConfiguration = LivenessQuorumConfiguration(),
        modelProvider: (any AntiSpoofingModelProvider)? = nil
    ) {
        self.config = configuration
        self.modelProvider = modelProvider
    }

    /// `true` when an attached neural PAD provider requires `inputSideLength` crops per frame.
    var requiresLivenessCrop: Bool {
        modelProvider?.isAvailable == true
    }

    var livenessCropSideLength: Int {
        modelProvider?.inputSideLength ?? 384
    }

    func reset() {
        lock.withLock {
            generation &+= 1
            frames.removeAll()
            modelLiveFrameCount = 0
            modelEvaluatedCount = 0
        }
    }

    /// Ingests one authentication frame's embedding, landmarks, and optional crop for the PAD slot.
    /// Returns `false` when an attached neural PAD model rejects the frame (or cannot evaluate it);
    /// returns `true` when no PAD model is attached or the frame passes neural liveness.
    @discardableResult
    func ingestFrame(
        embedding: [Float],
        landmarks: FivePointFaceLandmarks?,
        grayscaleCrop384: GrayscaleFaceCrop? = nil
    ) -> Bool {
        let startGeneration = lock.withLock { generation }

        var modelLiveOutcome: Bool? = nil
        var framePassed = true
        if let provider = modelProvider, provider.isAvailable {
            if let crop384 = grayscaleCrop384,
               let out = try? provider.evaluateLiveness(grayscaleCrop384: crop384, landmarks: landmarks) {
                let isLive = (out.livenessScore >= config.scoreThreshold)
                modelLiveOutcome = isLive
                framePassed = isLive
            } else {
                modelLiveOutcome = false
                framePassed = false
            }
        }

        lock.withLock {
            guard generation == startGeneration else { return }
            frames.append(FrameSample(embedding: embedding, landmarks: landmarks))
            if let isLive = modelLiveOutcome {
                modelEvaluatedCount += 1
                if isLive {
                    modelLiveFrameCount += 1
                }
            }
        }
        return framePassed
    }

    /// Evaluates whether the collected multi-frame sequence passes v1 consistency (and PAD model if attached).
    func evaluateVerdict(minFramesRequired: Int) -> AntiSpoofSessionVerdict {
        let (snapshotFrames, evaluatedCount, liveCount) = lock.withLock {
            (frames, modelEvaluatedCount, modelLiveFrameCount)
        }
        let count = snapshotFrames.count
        let hasModel = (modelProvider?.isAvailable == true)

        guard count >= max(1, minFramesRequired) else {
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: hasModel,
                framesEvaluated: count,
                temporalConsistencyPassed: false,
                staticReplaySuspected: false,
                failureReason: "Insufficient frames for multi-frame consistency (\(count)/\(minFramesRequired))."
            )
        }

        // 1. Multi-frame identity consistency + static-frame replay detection.
        var minPairCosine: Float = 1.0
        var maxPairCosine: Float = -1.0
        var maxLandmarkShift: Double = 0.0
        var hasLandmarkPairs = false

        if count >= 2 {
            for i in 1..<count {
                let prev = snapshotFrames[i - 1]
                let curr = snapshotFrames[i]
                let cos = FacePrintVectorMath.cosineSimilarity(prev.embedding, curr.embedding)
                if cos < minPairCosine { minPairCosine = cos }
                if cos > maxPairCosine { maxPairCosine = cos }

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

        // Check consistency across frames: rejects sudden swap / inconsistent stream.
        let temporalConsistent = (count < 2) || (minPairCosine >= config.minTemporalIdentityConsistency)

        // Check frozen/identical static photo injection:
        // If ALL consecutive embeddings are bit-for-bit/near-identical (`> 0.99995`) AND
        // landmarks exhibit zero micro-motion (`< 0.25 px`, or no motion signal at all), flag static replay!
        let staticReplay: Bool
        if count >= 2 {
            let embeddingsFrozen = (minPairCosine >= config.maxStaticIdenticalCosine)
            let landmarksFrozen = !hasLandmarkPairs || (maxLandmarkShift < config.minLandmarkMicroMotionPixels)
            staticReplay = embeddingsFrozen && landmarksFrozen
        } else {
            staticReplay = false
        }

        if staticReplay {
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: hasModel,
                framesEvaluated: count,
                temporalConsistencyPassed: temporalConsistent,
                staticReplaySuspected: true,
                failureReason: "Static identical frame replay suspected (zero inter-frame micro-variation)."
            )
        }

        if !temporalConsistent {
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: false,
                livenessModelAttached: hasModel,
                framesEvaluated: count,
                temporalConsistencyPassed: false,
                staticReplaySuspected: false,
                failureReason: "Multi-frame temporal consistency failed (min cosine \(minPairCosine))."
            )
        }

        // 2. If a neural PAD model is attached, require its quorum too.
        if hasModel {
            let needed = max(1, min(config.minLiveFramesToDecide, count))
            let modelPassed = evaluatedCount >= needed && liveCount >= needed
            return AntiSpoofSessionVerdict(
                antiSpoofingVerified: modelPassed,
                livenessModelAttached: true,
                framesEvaluated: count,
                temporalConsistencyPassed: true,
                staticReplaySuspected: !modelPassed,
                failureReason: modelPassed ? nil : "Neural liveness quorum failed (\(liveCount)/\(evaluatedCount))."
            )
        }

        // v1 slot behavior: multi-frame consistency + static-replay rejection passed,
        // explicitly reporting `livenessModelAttached = false`.
        return AntiSpoofSessionVerdict(
            antiSpoofingVerified: true,
            livenessModelAttached: false,
            framesEvaluated: count,
            temporalConsistencyPassed: true,
            staticReplaySuspected: false,
            failureReason: nil
        )
    }
}
