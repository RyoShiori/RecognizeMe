// SPDX-License-Identifier: GPL-3.0-only
//
//  ProbabilityCalibrator.swift
//  RecognizeMe
//
//  Self-calibrated piecewise-linear probability LUT used exclusively inside the Adjudication
//  module to map raw cosine similarities into calibrated probabilities and then into the 5
//  discrete `UserIdentityConfidence` tiers (`certain / known / unsure1 / unsureN / unknown`).
//
//  Boundary discipline:
//    - Calibrated floating-point probabilities never leave `ProbabilityCalibrator` / `UnlockAdjudicator`.
//    - Fails closed (`nil` -> `.unknown`) when no calibrated LUT is loaded.
//

import Foundation

/// Piecewise-linear lookup table `{ x: [Float], y: [Float] }` with self-calibrated tier thresholds
/// and multi-frame quorum count.
nonisolated struct SelfCalibratedLUTDocument: Codable, Equatable, Sendable {
    struct Curve: Codable, Equatable, Sendable {
        let x: [Float]
        let y: [Float]
    }

    struct TierThresholds: Codable, Equatable, Sendable {
        /// Calibrated probability >= `certainProbability` AND raw cosine >= `certainMinCosine` -> `.certain`
        let certainProbability: Float
        let certainMinCosine: Float
        /// Calibrated probability >= `knownProbability` -> `.known`
        let knownProbability: Float
        /// Calibrated probability >= `unsure1Probability` -> `.unsure1`
        let unsure1Probability: Float
        /// Calibrated probability >= `unsureNProbability` (or multiple close candidates) -> `.unsureN`
        let unsureNProbability: Float
        /// Ambiguity margin between top-1 and top-2 enrolled users below which multi-candidate returns `.unsureN`.
        let multiCandidateMargin: Float
    }

    struct CalibrationMetrics: Codable, Equatable, Sendable {
        let modelIdentifier: String
        let calibratedAtISO8601: String
        let genuinePairCount: Int
        let imposterPairCount: Int
        let rawBrierScore: Double
        let calibratedBrierScore: Double
        let rawECE: Double
        let calibratedECE: Double
        let validationAUC: Double
        let singleFrameTARAtOperatingPoint: Double
        let singleFrameFARAtOperatingPoint: Double
        let multiFrameQuorumCount: Int
        let multiFrameExpectedFAR: Double
    }

    let schemaVersion: Int
    let modelIdentifier: String
    let similarityCurve: Curve
    let tierThresholds: TierThresholds
    let quorumFrames: Int
    let metrics: CalibrationMetrics
}

/// Internal calibrator owned privately by `UnlockAdjudicator`.
/// Implements clamped piecewise-linear lookup and discrete 5-tier classification.
nonisolated struct ProbabilityCalibrator: Sendable {
    let document: SelfCalibratedLUTDocument

    init(document: SelfCalibratedLUTDocument) {
        self.document = document
    }

    /// Loads `calibration_lut.json` from the app bundle (`Resources/Models` or bundle root)
    /// or an explicit file URL. Returns `nil` on missing/corrupt data (caller MUST fail closed!).
    static func loadFromBundle(
        fileURL: URL? = nil,
        bundle: Bundle = .main
    ) -> ProbabilityCalibrator? {
        let candidateURLs: [URL] = {
            if let explicit = fileURL {
                return [explicit]
            }
            var urls: [URL] = []
            if let u = bundle.url(forResource: "calibration_lut", withExtension: "json", subdirectory: "Models") {
                urls.append(u)
            }
            if let u = bundle.url(forResource: "calibration_lut", withExtension: "json") {
                urls.append(u)
            }
            return urls
        }()

        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let doc = try? JSONDecoder().decode(SelfCalibratedLUTDocument.self, from: data),
               doc.similarityCurve.x.count >= 2,
               doc.similarityCurve.x.count == doc.similarityCurve.y.count {
                return ProbabilityCalibrator(document: doc)
            }
        }
        return nil
    }

    /// Clamped piecewise-linear interpolation:
    ///   - `v <= x[0]` -> `y[0]` (clamped)
    ///   - `v >= x[last]` -> `y[last]` (clamped)
    ///   - else linear interpolation between `x[i-1]` and `x[i]`
    /// Kept internal to Adjudication — never exposed across `AdjudicationBoundary`.
    func calibratedProbabilityInternal(forRawSimilarity v: Float) -> Float {
        let xs = document.similarityCurve.x
        let ys = document.similarityCurve.y
        let n = xs.count
        guard n >= 2, ys.count == n, v.isFinite else { return 0.0 }

        if v <= xs[0] {
            return max(0.0, min(1.0, ys[0]))
        }
        if v >= xs[n - 1] {
            return max(0.0, min(1.0, ys[n - 1]))
        }

        // Binary search for first `xs[hi] >= v`.
        var low = 1
        var high = n - 1
        while low < high {
            let mid = low + (high - low) / 2
            if xs[mid] < v {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let hi = low
        let lo = hi - 1
        let dx = xs[hi] - xs[lo]
        guard dx > 1e-7 else {
            return max(0.0, min(1.0, ys[hi]))
        }
        let t = (v - xs[lo]) / dx
        let y = ys[lo] + t * (ys[hi] - ys[lo])
        return max(0.0, min(1.0, y))
    }

    /// Maps raw candidate similarities (per enrolled template) into strictly the 5 discrete
    /// `UserIdentityConfidence` tiers (`certain / known / unsure1 / unsureN / unknown`).
    /// Calibrated probabilities remain strictly inside this function and are NEVER returned!
    ///
    /// Note on `enforceMultiUserAmbiguityMargin`:
    /// - In RecognizeMe, all enrolled faces (Primary Face + Alternate Face) belong to the SAME
    ///   local macOS user account (e.g., same person with/without glasses, or a second trusted face
    ///   unlocking the same user). When `enforceMultiUserAmbiguityMargin == false` (default), two
    ///   templates scoring similarly high MUST NOT downgrade `.certain` to `.unsureN`; the highest-
    ///   scoring template wins cleanly so both recognition and per-template evolution target it.
    /// - Set `enforceMultiUserAmbiguityMargin == true` only for multi-account ambiguity tests.
    func classifyDiscreteConfidence(
        candidateRawSimilarities: [(userID: UUID, rawSimilarity: Float)],
        enforceMultiUserAmbiguityMargin: Bool = false
    ) -> (matchedUserID: UUID?, confidence: UserIdentityConfidence) {
        guard !candidateRawSimilarities.isEmpty else {
            return (nil, .unknown)
        }

        let sorted = candidateRawSimilarities.sorted { lhs, rhs in
            if lhs.rawSimilarity != rhs.rawSimilarity {
                return lhs.rawSimilarity > rhs.rawSimilarity
            }
            return lhs.userID.uuidString < rhs.userID.uuidString
        }
        let top = sorted[0]
        let topProb = calibratedProbabilityInternal(forRawSimilarity: top.rawSimilarity)
        let th = document.tierThresholds

        // Multi-user ambiguity check applies only when candidates map to distinct user accounts.
        if enforceMultiUserAmbiguityMargin && sorted.count >= 2 {
            let second = sorted[1]
            let secondProb = calibratedProbabilityInternal(forRawSimilarity: second.rawSimilarity)
            if topProb >= th.unsureNProbability && (topProb - secondProb) < th.multiCandidateMargin {
                return (nil, .unsureN)
            }
        }

        if topProb >= th.certainProbability && top.rawSimilarity >= th.certainMinCosine {
            return (top.userID, .certain)
        }
        if topProb >= th.knownProbability {
            return (top.userID, .known)
        }
        if topProb >= th.unsure1Probability {
            return (top.userID, .unsure1)
        }
        if topProb >= th.unsureNProbability {
            return (nil, .unsureN)
        }
        return (nil, .unknown)
    }
}
