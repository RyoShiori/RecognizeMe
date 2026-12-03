// SPDX-License-Identifier: GPL-3.0-only
//
//  TemplateEvolutionAlgorithms.swift
//  RecognizeMe
//
//  Pure, stateless algorithms & non-secret snapshot types supporting `UnlockAdjudicator`'s
//  TemplateVault v2 dynamic observation evolution:
//    - Fast unit-vector multi-bucket and dynamic category similarity (`dotSimilarityUnit`)
//    - O(K * N) farthest-point diversity down-selection returning exact candidate indices
//    - Deterministic TTL expiration + LRU capacity enforcement
//
//  Keeping pure math and governance transforms in this file lets `UnlockAdjudicator` retain
//  strict `private` access control over all enrolled templates, calibrators, and RAM buffers.
//

import Foundation

/// Non-secret metadata view of a stored dynamic observation for verification & diagnostics (ZERO embeddings).
nonisolated struct DynamicObservationMetadataSnapshot: Equatable, Sendable {
    let id: UUID
    let source: DynamicObservationSource
    let poseDirection: FacePoseDirection
    let facePrintConfidence: Float
    let frameQualityScore: Double
    let detectionConfidence: Double
    let createdAt: Date
    let expiresAt: Date
    let lastMatchedAt: Date?
    let hitCount: Int
}

/// Output of pure TTL expiry + shared-capacity LRU governance over one user's dynamic stores.
nonisolated struct DynamicGovernancePruningResult: Sendable {
    let confirmed: [DynamicFaceObservation]
    let inferred: [DynamicFaceObservation]
    let expiredConfirmed: Int
    let expiredInferred: Int
    let evictedConfirmed: Int
    let evictedInferred: Int

    var expiredTotal: Int { expiredConfirmed + expiredInferred }
    var evictedTotal: Int { evictedConfirmed + evictedInferred }
}

nonisolated enum TemplateEvolutionAlgorithms {
    /// Computes raw cosine similarity of a unit probe embedding against a multi-bucket read-only
    /// `static` template: evaluates all enrolled bucket prototypes + global centroid and returns the
    /// maximum cosine similarity in `[-1, 1]`. Identical metric is used during self-calibration.
    static func computeMultiBucketTemplateSimilarity(
        probeUnitEmbedding: [Float],
        probePose: FacePoseDirection?,
        template: SealedIdentityTemplate
    ) -> Float {
        var bestSim = FacePrintVectorMath.dotSimilarityUnit(
            probeUnitEmbedding,
            template.globalCentroidEmbedding
        )

        for entry in template.bucketEntries {
            let sim = FacePrintVectorMath.dotSimilarityUnit(
                probeUnitEmbedding,
                entry.aggregatedEmbedding
            )
            if sim > bestSim {
                bestSim = sim
            }
        }
        return bestSim
    }

    /// Evaluates a unit probe embedding against every non-expired dynamic observation in the
    /// matching pose bucket using fast `dotSimilarityUnit` (both operands are L2-normalized).
    static func bestDynamicMatch(
        probeUnitEmbedding: [Float],
        probePose: FacePoseDirection?,
        observations: [DynamicFaceObservation],
        now: Date
    ) -> (bestSimilarity: Float, bestObservationID: UUID?) {
        var bestSim: Float = -Float.greatestFiniteMagnitude
        var bestID: UUID? = nil

        for obs in observations {
            guard !obs.isExpired(at: now) else { continue }
            if let probePose, obs.poseDirection != probePose { continue }
            let sim = FacePrintVectorMath.dotSimilarityUnit(probeUnitEmbedding, obs.embedding)
            if sim > bestSim {
                bestSim = sim
                bestID = obs.id
            }
        }
        return (bestSim, bestID)
    }

    /// Selects at most `maxCount` indices from `embeddings` (all L2-normalized unit vectors) via
    /// farthest-point sampling maximizing inter-frame cosine distance `1 - dot(u_i, u_j)`, breaking
    /// equal-distance ties in favor of higher `qualities` (then earlier `frameIndices`).
    ///
    /// Maintains a running `minDistToSelected` cache so greedy expansion runs in `O(K * N)` dot
    /// products rather than `O(K^2 * N)` full cosine norms, and returns exact indices for collision-free
    /// zeroing of unselected embeddings.
    static func downSelectDiverseIndices(
        unitEmbeddings: [[Float]],
        qualities: [Double],
        frameIndices: [Int],
        maxCount: Int
    ) -> [Int] {
        let count = unitEmbeddings.count
        guard count > 0, maxCount > 0 else { return [] }
        guard count > maxCount else { return Array(0..<count) }

        if maxCount == 1 {
            var bestIdx = 0
            for idx in 1..<count {
                let qDiff = qualities[idx] - qualities[bestIdx]
                if qDiff > 1e-6 || (abs(qDiff) <= 1e-6 && frameIndices[idx] < frameIndices[bestIdx]) {
                    bestIdx = idx
                }
            }
            return [bestIdx]
        }

        let distanceTolerance: Float = 1e-3

        // Step 1: Pick the pair `(i, j)` with maximum cosine distance `1 - dot(v_i, v_j)`,
        // breaking ties within `distanceTolerance` by higher combined quality sum.
        var bestPair = (0, 1)
        var bestPairDist: Float = -1.0
        var bestPairQuality: Double = -Double.greatestFiniteMagnitude
        for i in 0..<(count - 1) {
            for j in (i + 1)..<count {
                let dist = max(0.0, 1.0 - FacePrintVectorMath.dotSimilarityUnit(unitEmbeddings[i], unitEmbeddings[j]))
                let qualitySum = qualities[i] + qualities[j]
                if dist > bestPairDist + distanceTolerance
                    || (abs(dist - bestPairDist) <= distanceTolerance && qualitySum > bestPairQuality) {
                    bestPair = (i, j)
                    bestPairDist = dist
                    bestPairQuality = qualitySum
                }
            }
        }

        var selectedIndices: [Int] = [bestPair.0, bestPair.1]
        selectedIndices.reserveCapacity(maxCount)
        var isSelected = [Bool](repeating: false, count: count)
        isSelected[bestPair.0] = true
        isSelected[bestPair.1] = true

        // Initialize cached minimum cosine distance from every remaining point to `{bestPair.0, bestPair.1}`.
        var minDistToSelected = [Float](repeating: Float.greatestFiniteMagnitude, count: count)
        for idx in 0..<count where !isSelected[idx] {
            let d0 = max(0.0, 1.0 - FacePrintVectorMath.dotSimilarityUnit(unitEmbeddings[idx], unitEmbeddings[bestPair.0]))
            let d1 = max(0.0, 1.0 - FacePrintVectorMath.dotSimilarityUnit(unitEmbeddings[idx], unitEmbeddings[bestPair.1]))
            minDistToSelected[idx] = min(d0, d1)
        }

        // Step 2: O(K * N) farthest-point expansion updating `minDistToSelected` incrementally.
        while selectedIndices.count < maxCount {
            var nextBestIdx: Int? = nil
            var nextBestMinDist: Float = -1.0
            var nextBestQuality: Double = -Double.greatestFiniteMagnitude

            for idx in 0..<count where !isSelected[idx] {
                let minDist = minDistToSelected[idx]
                let q = qualities[idx]
                if minDist > nextBestMinDist + distanceTolerance
                    || (abs(minDist - nextBestMinDist) <= distanceTolerance && q > nextBestQuality) {
                    nextBestIdx = idx
                    nextBestMinDist = minDist
                    nextBestQuality = q
                }
            }

            guard let chosen = nextBestIdx else { break }
            selectedIndices.append(chosen)
            isSelected[chosen] = true

            if selectedIndices.count < maxCount {
                for idx in 0..<count where !isSelected[idx] {
                    let d = max(0.0, 1.0 - FacePrintVectorMath.dotSimilarityUnit(unitEmbeddings[idx], unitEmbeddings[chosen]))
                    if d < minDistToSelected[idx] {
                        minDistToSelected[idx] = d
                    }
                }
            }
        }

        return selectedIndices
    }

    /// Pure deterministic dynamic governance transform:
    ///   1. Removes expired observations (`now >= expiresAt`) first.
    ///   2. Enforces shared capacity (`confirmed.count + inferred.count <= capacity`) by evicting the
    ///      least-recently-matched observation (`lastMatchedAt ?? createdAt` oldest) across both stores.
    static func pruneExpiredAndEnforceCapacity(
        confirmed inputConfirmed: [DynamicFaceObservation],
        inferred inputInferred: [DynamicFaceObservation],
        capacity rawCapacity: Int,
        now: Date
    ) -> DynamicGovernancePruningResult {
        var confirmed = inputConfirmed
        var inferred = inputInferred

        // Step 1: Purge expired observations first.
        let confirmedBeforeExp = confirmed.count
        let inferredBeforeExp = inferred.count
        confirmed.removeAll(where: { $0.isExpired(at: now) })
        inferred.removeAll(where: { $0.isExpired(at: now) })
        let expiredConfirmed = confirmedBeforeExp - confirmed.count
        let expiredInferred = inferredBeforeExp - inferred.count

        // Step 2: Shared capacity enforcement via deterministic LRU across both dynamic categories.
        let capacity = max(1, rawCapacity)
        var evictedConfirmed = 0
        var evictedInferred = 0

        while (confirmed.count + inferred.count) > capacity {
            let oldestConfirmedIdx = lruIndex(in: confirmed)
            let oldestInferredIdx = lruIndex(in: inferred)

            switch (oldestConfirmedIdx, oldestInferredIdx) {
            case (let cIdx?, let iIdx?):
                if shouldEvictFirst(inferred[iIdx], before: confirmed[cIdx]) {
                    inferred.remove(at: iIdx)
                    evictedInferred += 1
                } else {
                    confirmed.remove(at: cIdx)
                    evictedConfirmed += 1
                }
            case (let cIdx?, nil):
                confirmed.remove(at: cIdx)
                evictedConfirmed += 1
            case (nil, let iIdx?):
                inferred.remove(at: iIdx)
                evictedInferred += 1
            case (nil, nil):
                break
            }
        }

        return DynamicGovernancePruningResult(
            confirmed: confirmed,
            inferred: inferred,
            expiredConfirmed: expiredConfirmed,
            expiredInferred: expiredInferred,
            evictedConfirmed: evictedConfirmed,
            evictedInferred: evictedInferred
        )
    }

    static func lruIndex(in list: [DynamicFaceObservation]) -> Int? {
        guard !list.isEmpty else { return nil }
        var bestIdx = 0
        for idx in 1..<list.count {
            if shouldEvictFirst(list[idx], before: list[bestIdx]) {
                bestIdx = idx
            }
        }
        return bestIdx
    }

    /// Strict deterministic LRU comparator:
    ///   1. Oldest `lruTimestamp` (`lastMatchedAt ?? createdAt`) evicted first
    ///   2. Tie-break: oldest `createdAt` evicted first
    ///   3. Tie-break: `inferredDynamic` evicted before `confirmedDynamic`
    ///   4. Tie-break: lexicographical `id`
    static func shouldEvictFirst(
        _ lhs: DynamicFaceObservation,
        before rhs: DynamicFaceObservation
    ) -> Bool {
        if lhs.lruTimestamp != rhs.lruTimestamp {
            return lhs.lruTimestamp < rhs.lruTimestamp
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        if lhs.source != rhs.source {
            return lhs.source == .inferredDynamic
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
