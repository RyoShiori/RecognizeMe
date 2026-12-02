// SPDX-License-Identifier: GPL-3.0-only
//
//  PoseBucketClassifier.swift
//  RecognizeMe
//
//  9-bucket pose classifier and display-angle pitch-offset calculation:
//    - Pitch offset: `offset = -0.1 * (displayAngle - displayBaseAngle) - 5.0`
//      applied strictly to bucket pitch bounds (yaw unaffected)
//    - Classification order: enum tag order `0...8` (`center..northWest`)
//

import Foundation

nonisolated struct PoseBucketClassifier: Sendable {
    let effectivePitchOffsetDegrees: Double
    let extremeYawLimitDegrees: Double
    let extremePitchHalfSpanDegrees: Double

    /// 9-bucket angle bounds in degrees.
    static let v4Bounds: [FacePoseDirection: PoseAngleBounds] = [
        .center:    PoseAngleBounds(pitchRange: -10.0...10.0,  yawRange: -20.0...20.0),
        .north:     PoseAngleBounds(pitchRange: -30.0...(-10.0), yawRange: -15.0...15.0),
        .northEast: PoseAngleBounds(pitchRange: -35.0...(-15.0), yawRange: 15.0...45.0),
        .east:      PoseAngleBounds(pitchRange: -15.0...15.0,  yawRange: 20.0...45.0),
        .southEast: PoseAngleBounds(pitchRange: 15.0...35.0,   yawRange: 15.0...45.0),
        .south:     PoseAngleBounds(pitchRange: 10.0...35.0,   yawRange: -15.0...15.0),
        .southWest: PoseAngleBounds(pitchRange: 15.0...35.0,   yawRange: -45.0...(-15.0)),
        .west:      PoseAngleBounds(pitchRange: -15.0...15.0,  yawRange: -45.0...(-20.0)),
        .northWest: PoseAngleBounds(pitchRange: -35.0...(-15.0), yawRange: -45.0...(-15.0)),
    ]

    init(configuration: FaceCaptureConfiguration = .defaultMac) {
        self.effectivePitchOffsetDegrees = configuration.effectivePitchOffsetDegrees
        self.extremeYawLimitDegrees = configuration.extremeYawLimitDegrees
        self.extremePitchHalfSpanDegrees = configuration.extremePitchHalfSpanDegrees
    }

    init(
        effectivePitchOffsetDegrees: Double,
        extremeYawLimitDegrees: Double = 50.0,
        extremePitchHalfSpanDegrees: Double = 40.0
    ) {
        self.effectivePitchOffsetDegrees = effectivePitchOffsetDegrees
        self.extremeYawLimitDegrees = extremeYawLimitDegrees
        self.extremePitchHalfSpanDegrees = extremePitchHalfSpanDegrees
    }

    /// Returns the pitch-offset-adjusted bounds for a direction.
    func adjustedBounds(for direction: FacePoseDirection) -> PoseAngleBounds {
        let base = Self.v4Bounds[direction]!
        let low = base.pitchRange.lowerBound + effectivePitchOffsetDegrees
        let high = base.pitchRange.upperBound + effectivePitchOffsetDegrees
        return PoseAngleBounds(pitchRange: low...high, yawRange: base.yawRange)
    }

    /// Iterates directions `0...8` and returns the first bucket whose `(pitchRange + offset, yawRange)`
    /// contains `(pitchDegrees, yawDegrees)`.
    func classify(pitchDegrees: Double, yawDegrees: Double) -> FacePoseDirection? {
        for direction in FacePoseDirection.allCases {
            guard let base = Self.v4Bounds[direction] else { continue }
            let pitchLow = base.pitchRange.lowerBound + effectivePitchOffsetDegrees
            let pitchHigh = base.pitchRange.upperBound + effectivePitchOffsetDegrees
            if pitchDegrees >= pitchLow && pitchDegrees <= pitchHigh
                && yawDegrees >= base.yawRange.lowerBound && yawDegrees <= base.yawRange.upperBound {
                return direction
            }
        }
        return nil
    }

    /// Returns `true` when head turn exceeds the outer V4 envelope (`|yaw| > 50°` or `pitch` beyond `±40° + offset`).
    func isExtremePose(pitchDegrees: Double, yawDegrees: Double) -> Bool {
        if abs(yawDegrees) > extremeYawLimitDegrees {
            return true
        }
        let minPitch = -extremePitchHalfSpanDegrees + effectivePitchOffsetDegrees
        let maxPitch = extremePitchHalfSpanDegrees + effectivePitchOffsetDegrees
        return pitchDegrees < minPitch || pitchDegrees > maxPitch
    }
}
