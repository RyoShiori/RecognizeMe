// SPDX-License-Identifier: GPL-3.0-only
//
//  PoseBucketStore.swift
//  RecognizeMe
//
//  9-bucket pose sample store:
//    - 9 buckets (`center`, `north`, `northEast`, `east`, `southEast`, `south`, `southWest`, `west`, `northWest`)
//    - Each bucket holds at most `5` qualified face crops
//    - Required buckets = `center` + 4 cardinals (`5 x 5 = 25` required crops)
//    - Diagonal buckets = opportunistic (`4 x 5 = 20` bonus crops -> `45` total cap)
//    - Zero disk I/O here; captured crops remain strictly in RAM until template generation finishes.
//

import CoreGraphics
import Foundation

/// Outcome of attempting to add one qualified frame sample into `PoseBucketStore`.
nonisolated struct BucketIngestionOutcome: Sendable {
    let accepted: Bool
    let direction: FacePoseDirection
    let newBucketCount: Int
    let requiredPerBucket: Int
    let totalSampleCount: Int
    let countsByDirection: [FacePoseDirection: Int]
    let bucketJustCompleted: Bool
    let cardinalFillOrder: CardinalFillOrder?
    let centerSetJustCompleted: Bool
    let allRequiredBucketsCompleted: Bool
    let nextTargetDirection: FacePoseDirection?
}

nonisolated final class PoseBucketStore {
    let requiredPerBucket: Int
    let minSampleInterval: TimeInterval
    let displayAngleDegrees: Double
    let effectivePitchOffsetDegrees: Double

    private(set) var setPhase: PoseBucketSetPhase = .center
    private(set) var enrollmentID = UUID()

    private var buckets: [FacePoseDirection: [FaceCropSample]] = [:]
    private var lastAcceptedAt: [FacePoseDirection: TimeInterval] = [:]
    private var completedCardinalsOrder: [FacePoseDirection] = []

    init(configuration: FaceCaptureConfiguration = .defaultMac) {
        self.requiredPerBucket = configuration.requiredCropsPerBucket
        self.minSampleInterval = configuration.minBucketSampleIntervalSeconds
        self.displayAngleDegrees = configuration.macDisplayAngleDegrees
        self.effectivePitchOffsetDegrees = configuration.effectivePitchOffsetDegrees
        reset()
    }

    func reset() {
        enrollmentID = UUID()
        setPhase = .center
        buckets = Dictionary(uniqueKeysWithValues: FacePoseDirection.allCases.map { ($0, []) })
        lastAcceptedAt = [:]
        completedCardinalsOrder = []
    }

    var totalSampleCount: Int {
        buckets.values.reduce(0) { $0 + $1.count }
    }

    var requiredSampleCount: Int {
        FacePoseDirection.requiredDirections.reduce(0) { $0 + (buckets[$1]?.count ?? 0) }
    }

    var filledCardinalCount: Int {
        completedCardinalsOrder.count
    }

    var isCenterCompleted: Bool {
        (buckets[.center]?.count ?? 0) >= requiredPerBucket
    }

    var areAllRequiredCompleted: Bool {
        FacePoseDirection.requiredDirections.allSatisfy { (buckets[$0]?.count ?? 0) >= requiredPerBucket }
    }

    var countsByDirection: [FacePoseDirection: Int] {
        var result: [FacePoseDirection: Int] = [:]
        for dir in FacePoseDirection.allCases {
            result[dir] = buckets[dir]?.count ?? 0
        }
        return result
    }

    /// Current UI target bucket (`center` while unfilled, otherwise first unfilled cardinal in `[N, E, S, W]`).
    var currentTargetDirection: FacePoseDirection? {
        if !isCenterCompleted {
            return .center
        }
        return FacePoseDirection.cardinalDirections.first { (buckets[$0]?.count ?? 0) < requiredPerBucket }
    }

    /// Checks whether a qualified frame classified into `direction` at `timestamp` can be accepted right now
    /// (fast pre-check before allocating a cropped `CGImage`).
    ///
    /// Note: Because the UI ring segments immediately on the first qualified face frame, all 9 buckets
    /// accept qualified poses immediately while `areAllRequiredCompleted` still strictly enforces all
    /// 5 required buckets (`center` + 4 cardinals = 25 required, 45 cap).
    func canAccept(direction: FacePoseDirection, at timestamp: TimeInterval) -> Bool {
        guard !areAllRequiredCompleted else { return false }

        let currentCount = buckets[direction]?.count ?? 0
        guard currentCount < requiredPerBucket else { return false }

        if let prev = lastAcceptedAt[direction], (timestamp - prev) < minSampleInterval {
            return false
        }

        return true
    }

    /// Next `0..<(requiredPerBucket)` index if `direction` accepts a sample now.
    func nextBucketIndex(for direction: FacePoseDirection) -> Int {
        buckets[direction]?.count ?? 0
    }

    /// Ingests a cropped qualified sample into its bucket and updates bucket/completion state.
    func ingest(_ sample: FaceCropSample, at timestamp: TimeInterval) -> BucketIngestionOutcome {
        let dir = sample.direction
        guard canAccept(direction: dir, at: timestamp) else {
            return BucketIngestionOutcome(
                accepted: false,
                direction: dir,
                newBucketCount: buckets[dir]?.count ?? 0,
                requiredPerBucket: requiredPerBucket,
                totalSampleCount: totalSampleCount,
                countsByDirection: countsByDirection,
                bucketJustCompleted: false,
                cardinalFillOrder: nil,
                centerSetJustCompleted: false,
                allRequiredBucketsCompleted: areAllRequiredCompleted,
                nextTargetDirection: currentTargetDirection
            )
        }

        buckets[dir, default: []].append(sample)
        lastAcceptedAt[dir] = timestamp

        let newCount = buckets[dir]?.count ?? 0
        let justCompleted = (newCount == requiredPerBucket)

        var centerJustCompleted = false
        var fillOrder: CardinalFillOrder? = nil

        if justCompleted {
            if dir == .center && setPhase == .center {
                setPhase = .cardinals
                centerJustCompleted = true
            } else if dir.isCardinal && !completedCardinalsOrder.contains(dir) {
                completedCardinalsOrder.append(dir)
                fillOrder = CardinalFillOrder(rawValue: completedCardinalsOrder.count)
            }
        }

        return BucketIngestionOutcome(
            accepted: true,
            direction: dir,
            newBucketCount: newCount,
            requiredPerBucket: requiredPerBucket,
            totalSampleCount: totalSampleCount,
            countsByDirection: countsByDirection,
            bucketJustCompleted: justCompleted,
            cardinalFillOrder: fillOrder,
            centerSetJustCompleted: centerJustCompleted,
            allRequiredBucketsCompleted: areAllRequiredCompleted,
            nextTargetDirection: currentTargetDirection
        )
    }

    /// Finalizes all currently collected samples into an `EnrollmentSampleBatch` (for normal or forced completion).
    func makeBatch(usedFewerAngles: Bool) -> EnrollmentSampleBatch {
        EnrollmentSampleBatch(
            enrollmentID: enrollmentID,
            createdAt: Date(),
            usedFewerAngles: usedFewerAngles,
            configurationDisplayAngle: displayAngleDegrees,
            effectivePitchOffsetDegrees: effectivePitchOffsetDegrees,
            samplesByDirection: buckets
        )
    }
}
