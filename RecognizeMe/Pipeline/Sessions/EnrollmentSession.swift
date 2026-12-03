// SPDX-License-Identifier: GPL-3.0-only
//
//  EnrollmentSession.swift
//  RecognizeMe
//
//  Enrollment session orchestrator bridging capture, FacePrint extraction, and Adjudication Vault:
//    - Lifecycle: `start()` -> `collect(bucket:sample:)` -> `finish()` / `cancel()`
//    - Aligns each captured face crop via `FaceAligner`, runs `FacePrintModelProvider`,
//      verifies cross-crop consistency, and submits per-bucket `EnrollmentFeatureSample`s
//      to `UnlockAdjudicator` for encrypted template aggregation.
//    - Conforms to `FaceEnrollmentSampleConsumer` so `FaceCaptureEngine` hands off each
//      completed in-memory `EnrollmentSampleBatch` directly to template generation without
//      writing raw face images to disk.
//

import CoreGraphics
import Foundation
import Synchronization

/// Enrollment completion metadata.
nonisolated struct EnrollmentInfo: Equatable, Sendable {
    let id: UUID
    let totalSamplesAggregated: Int
    let bucketCounts: [FacePoseDirection: Int]
    let usedFewerAngles: Bool
    let providerID: String
}

/// Outcome of an enrollment session.
nonisolated enum EnrollmentSessionResult: Equatable, Sendable {
    case success(EnrollmentInfo)
    case failure
    case atCapacityFailure
    case precheckFailure
    case cropFailure
    case cropSimilarityFailure
    case authorizationFailure
    case unknownFailure

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

/// Session-level enrollment orchestrator bridging Capture -> Model Provider -> Adjudication Vault.
nonisolated final class EnrollmentSession: FaceEnrollmentSampleConsumer, Sendable {
    private struct SessionState: Sendable {
        var activeUserID: UUID?
        var activeFaceRole: EnrolledFaceRole = .primary
        var isStarted = false
        var isCancelled = false
        var collectedSamples: [EnrollmentFeatureSample] = []
    }

    private let provider: any FacePrintModelProvider
    private let adjudicator: any UnlockAdjudicating
    private let aligner: FaceAligner
    private let maxEnrolledUsers: Int
    /// Minimum center-vs-crop self-similarity sanity gate during enrollment (rejects mixed-person batches).
    private let minIntraBatchConsistency: Float

    private let state = Mutex<SessionState>(SessionState())

    init(
        provider: any FacePrintModelProvider,
        adjudicator: any UnlockAdjudicating,
        aligner: FaceAligner = FaceAligner(),
        maxEnrolledUsers: Int = RecognizeMeSharedPaths.maxEnrolledFaces,
        minIntraBatchConsistency: Float = 0.40
    ) {
        self.provider = provider
        self.adjudicator = adjudicator
        self.aligner = aligner
        self.maxEnrolledUsers = maxEnrolledUsers
        self.minIntraBatchConsistency = minIntraBatchConsistency
    }

    // MARK: - Session API (`start / collect(bucket:) / finish / cancel`)

    func start(userID: UUID = UUID(), faceRole: EnrolledFaceRole = .primary) async -> EnrollmentSessionResult? {
        guard provider.isAvailable else {
            return .precheckFailure
        }
        let existingUsers = await adjudicator.enrolledUserIDs()
        if !existingUsers.contains(userID) && existingUsers.count >= maxEnrolledUsers {
            return .atCapacityFailure
        }

        state.withLock { s in
            s.activeUserID = userID
            s.activeFaceRole = faceRole
            s.isStarted = true
            s.isCancelled = false
            s.collectedSamples.removeAll()
        }
        return nil
    }

    /// Extracts a 512-dim L2-normalized FacePrint from `sample` and buffers it for `bucket`.
    @discardableResult
    func collect(bucket: FacePoseDirection, sample: FaceCropSample) -> Bool {
        let active = state.withLock { $0.isStarted && !$0.isCancelled }
        guard active else { return false }

        guard let aligned = aligner.alignAndExtractGrayscale(
            from: sample.image,
            targetSideLength: provider.inputSideLength,
            precomputedFivePoints: sample.fivePoints
        ) else {
            return false
        }

        guard let output = try? provider.extractFacePrint(from: aligned) else {
            return false
        }

        let feature = EnrollmentFeatureSample(
            direction: bucket,
            embedding: output.embedding,
            rawQualityScore: output.confidence,
            captureQuality: sample.metadata.captureQuality,
            detectionConfidence: sample.metadata.detectionConfidence
        )

        state.withLock { s in
            if s.isStarted && !s.isCancelled {
                s.collectedSamples.append(feature)
            }
        }
        return true
    }

    /// Aggregates collected per-bucket embeddings inside `UnlockAdjudicator` and persists the
    /// encrypted template strictly inside the Adjudication Vault.
    func finish(usedFewerAngles: Bool = false) async -> EnrollmentSessionResult {
        let (userID, faceRole, started, cancelled, samples) = state.withLock { s -> (UUID?, EnrolledFaceRole, Bool, Bool, [EnrollmentFeatureSample]) in
            let snapshot = (s.activeUserID, s.activeFaceRole, s.isStarted, s.isCancelled, s.collectedSamples)
            s.isStarted = false
            s.collectedSamples.removeAll()
            return snapshot
        }

        guard started, !cancelled, let uid = userID else {
            return .failure
        }
        guard !samples.isEmpty else {
            return .cropFailure
        }

        // Intra-batch similarity consistency check:
        // compares non-center crops against the center prototype (excluding trivial self-similarity)
        // so obvious mixed-identity enrollment batches are rejected cleanly.
        let centerEmbeddings = samples.filter { $0.direction == .center }.map(\.embedding)
        let nonCenterEmbeddings = samples.filter { $0.direction != .center }.map(\.embedding)
        if let centerMean = FacePrintVectorMath.meanAndNormalize(centerEmbeddings), !nonCenterEmbeddings.isEmpty {
            let sims = nonCenterEmbeddings.map { FacePrintVectorMath.cosineSimilarity(centerMean, $0) }
            let meanSim = sims.reduce(Float(0), +) / Float(sims.count)
            if meanSim < minIntraBatchConsistency {
                return .cropSimilarityFailure
            }
        } else if samples.count >= 2 {
            // Leave-one-out consistency check when all samples fall in a single bucket.
            var looSims: [Float] = []
            for i in 0..<samples.count {
                let others = samples.enumerated().compactMap { $0.offset == i ? nil : $0.element.embedding }
                if let meanOthers = FacePrintVectorMath.meanAndNormalize(others) {
                    looSims.append(FacePrintVectorMath.cosineSimilarity(meanOthers, samples[i].embedding))
                }
            }
            if !looSims.isEmpty {
                let meanSim = looSims.reduce(Float(0), +) / Float(looSims.count)
                if meanSim < minIntraBatchConsistency {
                    return .cropSimilarityFailure
                }
            }
        }

        do {
            let registeredID = try await adjudicator.registerEnrolledTemplate(
                userID: uid,
                samples: samples,
                providerID: provider.providerIdentifier,
                usedFewerAngles: usedFewerAngles,
                faceRole: faceRole
            )
            var counts: [FacePoseDirection: Int] = Dictionary(
                uniqueKeysWithValues: FacePoseDirection.allCases.map { ($0, 0) }
            )
            for s in samples {
                counts[s.direction, default: 0] += 1
            }
            return .success(EnrollmentInfo(
                id: registeredID,
                totalSamplesAggregated: samples.count,
                bucketCounts: counts,
                usedFewerAngles: usedFewerAngles,
                providerID: provider.providerIdentifier
            ))
        } catch {
            return .failure
        }
    }

    func cancel() {
        state.withLock { s in
            s.isCancelled = true
            s.isStarted = false
            s.activeUserID = nil
            s.collectedSamples.removeAll()
        }
    }

    // MARK: - FaceEnrollmentSampleConsumer (Bridges Directly to `FaceCaptureEngine`)

    /// Consumes a completed in-memory `EnrollmentSampleBatch` from `FaceCaptureEngine`, builds
    /// and saves the encrypted template inside `UnlockAdjudicator`, and returns `true` on success
    /// (zero raw face images touch disk, and transient `CGImage` crops are released immediately).
    /// Explicitly runs Vision alignment and CoreML inference on a detached worker task so callers
    /// on `@MainActor` (under `SWIFT_APPROACHABLE_CONCURRENCY`) never stall UI animations.
    func consumeEnrollmentBatch(_ batch: EnrollmentSampleBatch) async -> Bool {
        await consumeEnrollmentBatch(batch, target: .newPrimary)
    }

    func consumeEnrollmentBatch(
        _ batch: EnrollmentSampleBatch,
        target: FaceEnrollmentTarget
    ) async -> Bool {
        let targetUserID = target.replacingUserID ?? batch.enrollmentID
        if let precheckError = await start(userID: targetUserID, faceRole: target.role), !precheckError.isSuccess {
            return false
        }

        let orderedSamples = batch.allSamplesOrdered
        let acceptedCount: Int = await Task.detached(priority: .userInitiated) { [self] in
            var accepted = 0
            for sample in orderedSamples {
                if self.collect(bucket: sample.direction, sample: sample) {
                    accepted += 1
                }
            }
            return accepted
        }.value

        guard acceptedCount > 0 else {
            cancel()
            return false
        }

        let result = await finish(usedFewerAngles: batch.usedFewerAngles)
        return result.isSuccess
    }
}
