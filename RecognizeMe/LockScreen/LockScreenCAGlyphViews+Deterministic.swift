// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenCAGlyphViews+Deterministic.swift
//  RecognizeMe
//
//  Deterministic frame-by-frame evaluation path used by offscreen 60 fps verification renders.
//

import AppKit
import CoreGraphics
import Foundation
import QuartzCore

@MainActor
extension BiometricGlyphStageNSView {

    // MARK: - Deterministic Frame Evaluation (Offscreen 60 fps Verification)

    func renderDeterministic(
        mode: BiometricStageMode,
        time: TimeInterval,
        style: LAUIGlyphStyle,
        reduceBlur: Bool,
        externalAnimator: LAUIDualRingAnimator? = nil
    ) {
        rebuildFeaturePathsIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAllAnimations()

        let hasExternal = (externalAnimator != nil)
        let detAnim = externalAnimator ?? LAUIDualRingAnimator(style: style, reduceBlur: reduceBlur)
        let tClamped = max(0.0, time)

        switch mode {
        case .hidden:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            faceSlotContainer.opacity = 0
            touchSlotContainer.opacity = 0

        case .idleBreathing:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.idle, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .authenticating:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.scanning, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .spinner:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.spinner, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .converging:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.converging, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .success:
            // Single-transition success (`view 3 -> t=5`): ring color and checkmark stroke draw start
            // simultaneously on frame 0 (`duration = 0.28 s` smooth cubic ease-out).
            clearBlursAndTransforms()
            if !hasExternal {
                detAnim.setState(.matched, animated: false)
            }
            let dur = Self.checkmarkDrawDurationSeconds // 0.28 s
            let u = max(0.0, min(1.0, tClamped / dur))
            // Smooth cubic ease-out matching live `CAMediaTimingFunction(0.22, 1.0, 0.36, 1.0)`
            let easeOut = 1.0 - pow(1.0 - u, 3.0)
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            checkmarkLayer.opacity = Float(min(1.0, tClamped / 0.04 + 0.15))
            checkmarkLayer.strokeEnd = CGFloat(max(0.04, easeOut))
            checkmarkLayer.strokeColor = detAnim.ring1.displayCGColor
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .failure:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.failed, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0
            let dx = LAUIShakeAnimationBuilder.evaluateHorizontalOffset(at: tClamped, boundsWidth: glyphDiameter)
            faceSlotContainer.transform = CATransform3DMakeTranslation(dx, 0, 0)

        case .carousel:
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.scanning, animated: false)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            applyTouchColor(detAnim.ring1.displayCGColor)
            let frame = BiometricCarouselTiming.evaluate(elapsedSeconds: tClamped)
            applyCarouselFrame(frame, allowCachedSnapshots: false)

        case .fingerprintOnly:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.idle, animated: false)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            applyTouchColor(detAnim.ring1.displayCGColor)
            faceSlotContainer.opacity = 0.0
            touchSlotContainer.opacity = 1.0

        case .finishing:
            clearBlursAndTransforms()
            if !hasExternal {
                detAnim.setState(.finishedSuccess, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            checkmarkLayer.opacity = 1.0
            checkmarkLayer.strokeEnd = 1.0
            checkmarkLayer.strokeColor = detAnim.ring1.displayCGColor
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0
        }

        CATransaction.commit()
    }
}
