// SPDX-License-Identifier: GPL-3.0-only
//
//  BiometricCarouselTiming.swift
//  RecognizeMe
//
//  5.5 s Face <-> Fingerprint carousel rhythm:
//
//    [0.00 s, 2.00 s)  Face hold (2.00 s)
//    [2.00 s, 2.75 s)  Face -> Fingerprint blur-scale crossfade (0.75 s)
//    [2.75 s, 4.75 s)  Fingerprint hold (2.00 s)
//    [4.75 s, 5.50 s)  Fingerprint -> Face blur-scale crossfade (0.75 s)
//    ------------------------------------------------------------------
//    Total cycle     = 5.50 s
//

import CoreGraphics
import Foundation

nonisolated enum BiometricCarouselPhase: String, Equatable, Sendable {
    case faceHold
    case faceToFingerprint
    case fingerprintHold
    case fingerprintToFace
}

nonisolated struct BiometricCarouselFrame: Equatable, Sendable {
    let cycleTime: TimeInterval
    let phase: BiometricCarouselPhase
    let faceOpacity: Double
    let faceBlurRadius: CGFloat
    let faceScale: CGFloat
    let fingerprintOpacity: Double
    let fingerprintBlurRadius: CGFloat
    let fingerprintScale: CGFloat

    /// Active dominant glyph (`true` when Face is primary, `false` when Fingerprint is primary).
    var isFingerprintDominant: Bool {
        fingerprintOpacity > faceOpacity
    }
}

nonisolated enum BiometricCarouselTiming {
    static let faceHoldDuration: TimeInterval = 2.00
    static let faceToFingerprintDuration: TimeInterval = 0.75
    static let fingerprintHoldDuration: TimeInterval = 2.00
    static let fingerprintToFaceDuration: TimeInterval = 0.75

    /// Total loop duration (`2.0 + 0.75 + 2.0 + 0.75 = 5.50 s`).
    static let totalCycleDuration: TimeInterval =
        faceHoldDuration + faceToFingerprintDuration + fingerprintHoldDuration + fingerprintToFaceDuration

    static let transitionMaxBlurRadius: CGFloat = 3.0
    static let transitionMinScale: CGFloat = 0.86

    static func evaluate(elapsedSeconds: TimeInterval) -> BiometricCarouselFrame {
        let cycle = totalCycleDuration
        var t = elapsedSeconds.truncatingRemainder(dividingBy: cycle)
        if t < 0 { t += cycle }

        let t1 = faceHoldDuration                             // 2.00
        let t2 = t1 + faceToFingerprintDuration               // 2.75
        let t3 = t2 + fingerprintHoldDuration                 // 4.75

        if t < t1 {
            return BiometricCarouselFrame(
                cycleTime: t,
                phase: .faceHold,
                faceOpacity: 1.0,
                faceBlurRadius: 0.0,
                faceScale: 1.0,
                fingerprintOpacity: 0.0,
                fingerprintBlurRadius: transitionMaxBlurRadius,
                fingerprintScale: transitionMinScale
            )
        } else if t < t2 {
            let u = (t - t1) / faceToFingerprintDuration
            let (outOp, outBlur, outScale, inOp, inBlur, inScale) = crossfade(progress: u)
            return BiometricCarouselFrame(
                cycleTime: t,
                phase: .faceToFingerprint,
                faceOpacity: outOp,
                faceBlurRadius: outBlur,
                faceScale: outScale,
                fingerprintOpacity: inOp,
                fingerprintBlurRadius: inBlur,
                fingerprintScale: inScale
            )
        } else if t < t3 {
            return BiometricCarouselFrame(
                cycleTime: t,
                phase: .fingerprintHold,
                faceOpacity: 0.0,
                faceBlurRadius: transitionMaxBlurRadius,
                faceScale: transitionMinScale,
                fingerprintOpacity: 1.0,
                fingerprintBlurRadius: 0.0,
                fingerprintScale: 1.0
            )
        } else {
            let u = (t - t3) / fingerprintToFaceDuration
            let (outOp, outBlur, outScale, inOp, inBlur, inScale) = crossfade(progress: u)
            return BiometricCarouselFrame(
                cycleTime: t,
                phase: .fingerprintToFace,
                faceOpacity: inOp,
                faceBlurRadius: inBlur,
                faceScale: inScale,
                fingerprintOpacity: outOp,
                fingerprintBlurRadius: outBlur,
                fingerprintScale: outScale
            )
        }
    }

    /// Blur-scale crossover: outgoing blurs/shrinks out across `[0.0, 0.80]`,
    /// incoming unblurs/expands in across `[0.20, 1.0]`.
    private static func crossfade(progress u: Double) -> (Double, CGFloat, CGFloat, Double, CGFloat, CGFloat) {
        let outT = smoothstep(u / 0.80)
        let inT = smoothstep((u - 0.20) / 0.80)

        let outOpacity = 1.0 - outT
        let outBlur = CGFloat(outT) * transitionMaxBlurRadius
        let outScale = 1.0 - CGFloat(outT) * (1.0 - transitionMinScale)

        let inOpacity = inT
        let inBlur = CGFloat(1.0 - inT) * transitionMaxBlurRadius
        let inScale = transitionMinScale + CGFloat(inT) * (1.0 - transitionMinScale)

        return (outOpacity, outBlur, outScale, inOpacity, inBlur, inScale)
    }

    private static func smoothstep(_ x: Double) -> Double {
        let c = max(0.0, min(1.0, x))
        return c * c * (3.0 - 2.0 * c)
    }
}
