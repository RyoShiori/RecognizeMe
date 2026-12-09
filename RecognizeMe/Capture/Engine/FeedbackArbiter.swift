// SPDX-License-Identifier: GPL-3.0-only
//
//  FeedbackArbiter.swift
//  RecognizeMe
//
//  Deterministic single-feedback arbiter implementing:
//    1. 7-tier priority order:
//       multiple faces > no face / off-center > too close / too far > extreme pose > occlusion > quality > lighting
//    2. `noFaceTimeout = 1.0 s` before raising `.noFaceDetected`
//    3. `0.30 s` persistence debounce for other feedback transitions, clearing immediately on any qualified frame.
//

import CoreGraphics
import Foundation

/// Per-frame measurements fed into `FeedbackArbiter`.
nonisolated struct FrameGateMetrics: Sendable {
    let timestamp: TimeInterval
    /// Number of faces passing the `confidence >= 0.5` detection gate.
    let validFaceCount: Int
    /// Normalized center of the primary face in the visible 1:1 square (`[0, 1] x [0, 1]`).
    let visibleFaceCenter: CGPoint?
    /// Normalized span `max(visibleWidth, visibleHeight)` in the visible 1:1 square (Mac distance proxy).
    let faceSpan: Double?
    let pitchDegrees: Double?
    let yawDegrees: Double?
    let isExtremePose: Bool
    /// Landmark occlusion / eye visibility check results.
    let isFaceOccluded: Bool
    let areEyesClosedOrCovered: Bool
    /// `VNDetectFaceCaptureQualityRequest` score (`0...1`, gate `>= 0.30`).
    let captureQuality: Double?
    /// Active ambient illuminance in lux (`als_hid` direct reading or `exif_fallback` ISO 2720 estimate).
    let estimatedLux: Double?
    /// Authoritative signal source supplying `estimatedLux`.
    let lightingSource: LightingSignalSource
    /// Normalized Y-plane luminance (`0...255`) and highlight-clipped ratio (`0...1`).
    let meanLuminance: Double
    let brightClippedRatio: Double
    /// Optional Y-plane luminance (`0...255`) and clipped ratio sampled strictly inside the face box.
    /// Preferred over whole-frame `meanLuminance` when evaluating whether the user's face is well-lit.
    let faceMeanLuminance: Double?
    let faceBrightClippedRatio: Double?

    init(
        timestamp: TimeInterval,
        validFaceCount: Int,
        visibleFaceCenter: CGPoint?,
        faceSpan: Double?,
        pitchDegrees: Double?,
        yawDegrees: Double?,
        isExtremePose: Bool,
        isFaceOccluded: Bool,
        areEyesClosedOrCovered: Bool,
        captureQuality: Double?,
        estimatedLux: Double?,
        lightingSource: LightingSignalSource = .exifFallback,
        meanLuminance: Double,
        brightClippedRatio: Double,
        faceMeanLuminance: Double? = nil,
        faceBrightClippedRatio: Double? = nil
    ) {
        self.timestamp = timestamp
        self.validFaceCount = validFaceCount
        self.visibleFaceCenter = visibleFaceCenter
        self.faceSpan = faceSpan
        self.pitchDegrees = pitchDegrees
        self.yawDegrees = yawDegrees
        self.isExtremePose = isExtremePose
        self.isFaceOccluded = isFaceOccluded
        self.areEyesClosedOrCovered = areEyesClosedOrCovered
        self.captureQuality = captureQuality
        self.estimatedLux = estimatedLux
        self.lightingSource = lightingSource
        self.meanLuminance = meanLuminance
        self.brightClippedRatio = brightClippedRatio
        self.faceMeanLuminance = faceMeanLuminance
        self.faceBrightClippedRatio = faceBrightClippedRatio
    }
}

/// Output of one frame evaluation by `FeedbackArbiter`.
nonisolated struct FeedbackArbitrationOutput: Equatable, Sendable {
    /// Raw instantaneous fault detected on this frame (`nil` iff the frame passed ALL gates and may enter a bucket).
    let rawFrameFault: CaptureFeedback?
    /// Debounced feedback currently active for UI display (`nil` clears immediately on any qualified frame).
    let displayedFeedback: CaptureFeedback?
    /// `true` when `displayedFeedback` changed on this frame and should emit `.feedbackChanged`.
    let didDisplayedFeedbackChange: Bool
    /// `true` iff this frame passed every gate and is eligible for pose-bucket cropping & counting.
    var isQualifiedFrame: Bool { rawFrameFault == nil }
}

nonisolated final class FeedbackArbiter {
    private let config: FaceCaptureConfiguration

    private var activeFeedback: CaptureFeedback? = nil
    private var pendingCandidate: CaptureFeedback? = nil
    private var pendingCandidateSince: TimeInterval = 0
    private var noFaceSince: TimeInterval? = nil

    /// Stateful ALS dark hysteresis latches (`14/10 lx` enter, `24/20 lx` exit)
    /// active only when `lightingSource == .alsDirect`. Cleared on `reset()` or EXIF fallback.
    private(set) var isALSDarkWarningActive: Bool = false
    private(set) var isALSSevereDarkActive: Bool = false

    init(configuration: FaceCaptureConfiguration = .defaultMac) {
        self.config = configuration
    }

    func reset() {
        activeFeedback = nil
        pendingCandidate = nil
        pendingCandidateSince = 0
        noFaceSince = nil
        isALSDarkWarningActive = false
        isALSSevereDarkActive = false
    }

    /// Evaluates raw priority fault for a single frame (pure, stateless helper for unit testing).
    func evaluateRawFault(for metrics: FrameGateMetrics) -> CaptureFeedback? {
        evaluateRawFault(for: metrics, alsDarkOverride: nil)
    }

    private func evaluateRawFault(
        for metrics: FrameGateMetrics,
        alsDarkOverride: Bool?
    ) -> CaptureFeedback? {
        let conditions = config.frameCheckConditions

        // Tier 1: Multiple faces
        if metrics.validFaceCount > 1 {
            return .multipleFacesDetected
        }

        // Tier 2a: No valid face detected (confidence >= 0.5)
        if metrics.validFaceCount == 0 {
            return .noFaceDetected
        }

        // Tier 2b: Face center outside ROI `(0.15, 0.15, 0.70, 0.70)`
        if conditions.contains(.framingAndPose),
           let center = metrics.visibleFaceCenter,
           !config.rectOfInterest.contains(center) {
            return .faceOffCenter
        }

        // Tier 3: Distance proxy (too close / too far)
        if conditions.contains(.framingAndPose), let span = metrics.faceSpan {
            if span > config.maxFaceSpanRatio {
                return .faceTooClose
            }
            if span < config.minFaceSpanRatio {
                return .faceTooFar
            }
        }

        // Tier 4: Extreme pose (outside V4 envelope)
        if conditions.contains(.framingAndPose), metrics.isExtremePose {
            return .extremePose
        }

        // Tier 5: Occlusion or eyes not visible
        if conditions.contains(.occlusionAndEyewear), metrics.isFaceOccluded {
            return .faceOccluded
        }
        if conditions.contains(.eyeClosed), metrics.areEyesClosedOrCovered {
            return .eyesClosed
        }

        // Tier 6: Capture quality gate (`>= 0.30` frontal, easing off for turned poses,
        // fail-closed when missing)
        if conditions.contains(.quality) {
            let required = Self.requiredCaptureQuality(metrics: metrics, configuration: config)
            guard let quality = metrics.captureQuality,
                  quality.isFinite,
                  quality >= required else {
                return .lowCaptureQuality
            }
        }

        // Tier 7: Ambient lighting (direct hardware ALS with hysteresis, or EXIF + Y-plane fallback).
        // Always cross-checks against actual face/frame Y-plane luminance so a shaded, covered,
        // clamshell-closed, or stuck-at-zero ALS reading never vetoes a clearly illuminated face.
        if conditions.contains(.lighting) {
            let effectiveLuminance = metrics.faceMeanLuminance ?? metrics.meanLuminance
            let effectiveClippedRatio = metrics.faceBrightClippedRatio ?? metrics.brightClippedRatio
            let isTooDark: Bool
            let isTooBright: Bool

            if metrics.lightingSource == .alsDirect, let lux = metrics.estimatedLux, lux.isFinite {
                let alsDark = alsDarkOverride
                    ?? (lux < config.alsDarkWarningEnterLux || lux < config.alsSevereDarkEnterLux)
                isTooDark = (alsDark && effectiveLuminance < config.darkLuminanceWithLowLuxCeiling)
                    || (effectiveLuminance < config.darkLuminanceThreshold)
                isTooBright = (lux > config.maxEstimatedLux && effectiveLuminance > 220.0)
                    || (effectiveLuminance > config.brightLuminanceThreshold
                        && effectiveClippedRatio > config.brightClippedPixelRatioThreshold)
            } else {
                if let lux = metrics.estimatedLux {
                    isTooDark = (lux < config.minEstimatedLux && effectiveLuminance < config.darkLuminanceWithLowLuxCeiling)
                        || (effectiveLuminance < config.darkLuminanceThreshold)
                } else {
                    isTooDark = effectiveLuminance < config.darkLuminanceThreshold
                }

                if let lux = metrics.estimatedLux {
                    isTooBright = (lux > config.maxEstimatedLux && effectiveLuminance > 220.0)
                        || (effectiveLuminance > config.brightLuminanceThreshold
                            && effectiveClippedRatio > config.brightClippedPixelRatioThreshold)
                } else {
                    isTooBright = effectiveLuminance > config.brightLuminanceThreshold
                        && effectiveClippedRatio > config.brightClippedPixelRatioThreshold
                }
            }

            if isTooDark {
                return .sceneTooDark
            }
            if isTooBright {
                return .sceneTooBright
            }
        }

        return nil
    }

    /// Vision's capture-quality score drops as the head turns away from the camera. Enrollment asks
    /// for exactly those cardinal poses (look up / down / left / right), so the floor eases off with
    /// the pose deviation: `0.30` frontal down to `0.18` at the edge of the pose envelope.
    static func requiredCaptureQuality(
        metrics: FrameGateMetrics,
        configuration: FaceCaptureConfiguration
    ) -> Double {
        let yaw = abs(metrics.yawDegrees ?? 0.0)
        let pitch = abs(metrics.pitchDegrees ?? 0.0)
        let deviation = min(1.0, max(yaw / 40.0, pitch / 30.0))
        return configuration.minCaptureQuality * (1.0 - 0.4 * deviation)
    }

    /// Runs priority arbitration + ALS dark hysteresis + `1.0 s` no-face timeout + `0.30 s` debounce + immediate clear on recovery.
    func process(_ metrics: FrameGateMetrics) -> FeedbackArbitrationOutput {
        let now = metrics.timestamp

        // Update stateful ALS dark hysteresis before Tier 1-7 evaluation
        // so lighting state tracks real-time ambient light continuously even while face is out of view.
        let alsDarkOverride: Bool?
        if config.frameCheckConditions.contains(.lighting),
           metrics.lightingSource == .alsDirect,
           let lux = metrics.estimatedLux,
           lux.isFinite {
            let warningEnter = config.alsDarkWarningEnterLux
            let warningExit = max(warningEnter, config.alsDarkWarningExitLux)
            isALSDarkWarningActive = isALSDarkWarningActive ? (lux < warningExit) : (lux < warningEnter)

            let severeEnter = config.alsSevereDarkEnterLux
            let severeExit = max(severeEnter, config.alsSevereDarkExitLux)
            isALSSevereDarkActive = isALSSevereDarkActive ? (lux < severeExit) : (lux < severeEnter)

            alsDarkOverride = isALSDarkWarningActive || isALSSevereDarkActive
        } else {
            isALSDarkWarningActive = false
            isALSSevereDarkActive = false
            alsDarkOverride = nil
        }

        let rawFault = evaluateRawFault(for: metrics, alsDarkOverride: alsDarkOverride)
        let previousDisplayed = activeFeedback

        // Maintain `noFaceTimeout` (`1.0 s`) timer independently of other faults.
        if rawFault == .noFaceDetected {
            if noFaceSince == nil {
                noFaceSince = now
            }
        } else {
            noFaceSince = nil
        }

        // Recovery rule: any qualified frame clears active feedback immediately.
        guard let fault = rawFault else {
            pendingCandidate = nil
            pendingCandidateSince = 0
            activeFeedback = nil
            return FeedbackArbitrationOutput(
                rawFrameFault: nil,
                displayedFeedback: nil,
                didDisplayedFeedbackChange: previousDisplayed != nil
            )
        }

        // `.noFaceDetected` respects the `1.0 s` no-face timeout.
        if fault == .noFaceDetected {
            pendingCandidate = nil
            if let since = noFaceSince, (now - since) >= config.noFaceTimeoutSeconds {
                activeFeedback = .noFaceDetected
            }
            return FeedbackArbitrationOutput(
                rawFrameFault: .noFaceDetected,
                displayedFeedback: activeFeedback,
                didDisplayedFeedbackChange: activeFeedback != previousDisplayed
            )
        }

        // All other faults require continuous persistence for `feedbackDebounceSeconds` (`0.30 s`).
        if fault == activeFeedback {
            pendingCandidate = nil
        } else if pendingCandidate != fault {
            pendingCandidate = fault
            pendingCandidateSince = now
        } else if (now - pendingCandidateSince) >= config.feedbackDebounceSeconds {
            activeFeedback = fault
            pendingCandidate = nil
        }

        return FeedbackArbitrationOutput(
            rawFrameFault: fault,
            displayedFeedback: activeFeedback,
            didDisplayedFeedbackChange: activeFeedback != previousDisplayed
        )
    }
}
