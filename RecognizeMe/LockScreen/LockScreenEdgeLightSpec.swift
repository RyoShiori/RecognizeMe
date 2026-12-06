// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenEdgeLightSpec.swift
//  RecognizeMe
//
//  Decoded rendering, geometry, color-temperature, and dynamics specification for the
//  self-drawn Lock-Screen Edge Light overlay (Report 72 `replica-spec.tsv`, 51 rows).
//
//  All numeric constants and formulas strictly follow `research/tables/edge-light/replica-spec.tsv`
//  and RecognizeMe's existing ALS hysteresis branch (`FaceCaptureConfiguration`), with explicit
//  annotations for unresolved spec items (such as opacity ramp duration).
//

import CoreGraphics
import Foundation

/// Authoritative constants and pure mathematical formulas for the Lock-Screen Edge Light overlay.
nonisolated enum LockScreenEdgeLightSpec {
    // MARK: - Window Stack & Z-Ordering (Shared CGS Space 401, Shielding Band)

    /// Window level strictly inside the shielding band and strictly below the Notch Island:
    ///   - Edge Light overlay   : `CGShieldingWindowLevel() - 1` (`2147483627`)
    ///   - Island primary panel : `CGShieldingWindowLevel()`     (`2147483628`)
    ///   - Island companion     : `CGShieldingWindowLevel() + 1` (`2147483629`)
    /// Guarantees that if top-edge glow overlaps the notch band, the interactive Island always sits on top.
    static var edgeLightShieldingLevel: Int {
        Int(CGShieldingWindowLevel()) - 1
    }

    // MARK: - Layer Tree & Shadow Parameters (`replica-spec.tsv` rows 9-12, 36-45)

    /// Count of Swift metadata fields on Apple's `RingLightHelper.RingLightLayer`
    /// (12 named layer nodes + 5 rendering parameters = 17 fields).
    static let ringLightLayerFieldCount: Int = 17

    /// Opacity applied to all 4 additive (`plusL` / `plusLighter`) shadow glow layers (`replica-spec.tsv` row 37).
    static let additiveLayerOpacity: Float = 0.87

    /// QuartzCore additive compositing filter name (`kCAFilterPlusL` / `plusLighter`, `replica-spec.tsv` row 36).
    static let additiveCompositingFilterName: String = "plusL"

    /// Shadow opacity applied across shadow layers (`replica-spec.tsv` row 42).
    static let shadowOpacity: Float = 1.0

    /// The 7 decoded shadow radii in points (`replica-spec.tsv` rows 12, 38-40).
    static let outerShadowRadius: CGFloat = 110.0
    static let innerShadowRadius: CGFloat = 90.0
    static let outerHighlightShadowRadius: CGFloat = 75.0
    static let innerHighlightShadowRadius: CGFloat = 65.0
    static let solidRingInnerShadowRadius: CGFloat = 55.0
    static let solidRingOuterShadowRadius: CGFloat = 30.0
    static let innerRingGlowShadowRadius: CGFloat = 25.0

    /// Ordered tuple of all 7 spec shadow radii for automated verification.
    static let allShadowRadii: [CGFloat] = [
        outerShadowRadius,          // 110
        innerShadowRadius,          // 90
        outerHighlightShadowRadius, // 75
        innerHighlightShadowRadius, // 65
        solidRingInnerShadowRadius, // 55
        solidRingOuterShadowRadius, // 30
        innerRingGlowShadowRadius,  // 25
    ]

    /// Ring inset from screen edges when illuminated (`points`, `RingLightHelper` enabled state & Report 72 §2.7b).
    static let defaultLitInset: CGFloat = 4.0

    /// Ring inset when contracted/off (`points`, `RingLightHelper` disabled state).
    static let defaultOffInset: CGFloat = 25.0

    /// Fallback top menu-bar inset on non-notch displays (`points`, Report 72 §2.7b).
    static let fallbackMenuBarHeight: CGFloat = 24.0

    /// Default blur radius parameter on `RingLightLayer` (`points`).
    static let defaultBlurRadius: CGFloat = 10.0

    /// Continuous rounded-corner base constant (`RingLightHelper` `0x100002700`: `124.0 - 10.0 = 114.0`).
    static let cornerRadiusBasePoints: CGFloat = 124.0
    static let cornerRadiusOffsetPoints: CGFloat = 10.0

    /// Decoded HSB delta constants from `RingLightHelper` color chain (`replica-spec.tsv` rows 12, 45).
    static let highlightSaturationDelta: CGFloat = 0.10
    static let highlightBrightnessDelta: CGFloat = 0.03
    static let shadowAlphaDelta: CGFloat = -0.13
    static let brightCoreSaturationScale: CGFloat = 0.35
    /// Bright luminous core stroke fraction inside `innerRing` (`halfBorder * 0.70`) so the wide studio band
    /// delivers strong, even frontal illumination across the full 10..100 pt border width.
    static let brightCoreWidthRatio: CGFloat = 0.70
    static let brightCoreMinLineWidth: CGFloat = 6.0
    static let brightCoreShadowRadius: CGFloat = 18.0

    /// Solid-ring secondary layer opacity (non-additive inner/outer support bands).
    static let solidRingShadowLayerOpacity: Float = 0.80

    /// Primary `innerRing` solid-core opacity.
    static let innerRingOpacity: Float = 1.0

    // MARK: - Color Temperature Defaults (`replica-spec.tsv` rows 14, 48-51)

    /// Default normalized color temperature (`0.0` warm amber .. `0.5` neutral white .. `1.0` cool blue).
    static let defaultNormalizedTint: Double = 0.50

    // MARK: - Low-Light Dynamics & Filtering (`replica-spec.tsv` rows 15-28 & ALS branch)

    /// RecognizeMe ALS branch dark hysteresis thresholds (`FaceCaptureConfiguration`):
    /// enters low-light when hardware ALS `< 14.0 lx`, exits when `>= 24.0 lx`.
    static let alsLowLightEnterLux: Double = 14.0
    static let alsLowLightExitLux: Double = 24.0

    /// Camera Y-plane luminance fallback thresholds (`0...255`) used strictly when hardware ALS is unavailable.
    /// The wide exit ceiling (`110.0`) prevents self-strobing when Edge Light's own frontal fill raises camera
    /// auto-exposure from dark (`< 26`) into mid-tones (`~45–75`), exiting only when room lighting turns bright.
    static let fallbackDarkLuminanceEnter: Double = 26.0
    static let fallbackDarkLuminanceExit: Double = 110.0

    /// Apple live `RingLightHelper.xpc` (`0x10000258c`, const pool `0x10000db50 = 90.0`) border-width scale & base:
    /// `borderWidth = width * 90.0 + 10.0` (`10..100 pt`, matching real macOS studio Edge Light band thickness).
    static let borderWidthScalePoints: Double = 90.0
    static let borderWidthBasePoints: Double = 10.0

    /// Strength interpolation lux bounds (`replica-spec.tsv` rows 16-17: min strength at 20 lx, max at 2 lx).
    static let strengthMinAtLux: Double = 20.0
    static let strengthMaxAtLux: Double = 2.0

    /// Reference system `PTEffectRingLightConfig` thresholds (`replica-spec.tsv` rows 15, 18, 21-25).
    static let referenceSystemEnableLux: Double = 30.0
    static let referenceSystemDisableLux: Double = 70.0
    static let referenceNitsMinMin: Double = 80.0
    static let referenceNitsMinMax: Double = 250.0
    static let referenceNitsMaxMin: Double = 120.0
    static let referenceNitsMaxMax: Double = 500.0
    static let referenceDeviceMaxScreenNits: Double = 1600.0

    /// Per-update EMA smoothing factor & deadzone (`replica-spec.tsv` rows 19-20).
    static let emaFactorPerFrame: Double = 0.2
    static let deadZoneFactorPerFrame: Double = 0.2

    /// Minimum rendered strength floor while dark latch is active so the studio ring stays meaningfully wide
    /// (~73..100 pt) and steady across the hysteresis band (`14..24 lx`) without distracting shrinkage.
    static let minimumActiveStrength: Double = 0.70

    /// Strength delta deadzone while already illuminated (`replica-spec.tsv` row 20 `deadzone = 0.2`),
    /// preventing 10 Hz staircase width jumping caused by Edge Light's own reflection on the ALS sensor.
    static let inLitStrengthUpdateDeadZone: Double = 0.20

    // MARK: - Smooth Visual & Brightness Transition Timings (`replica-spec.tsv` row 27: `ramp_period` unresolved)

    /// Smooth GPU fade-in duration (seconds, Apple ease-out) synchronized with the display brightness ramp.
    static let fadeInRampDurationSeconds: TimeInterval = 0.42

    /// Smooth GPU fade-out duration (seconds, ease-out) for non-urgent extinguishes.
    static let fadeOutRampDurationSeconds: TimeInterval = 0.32

    /// Smooth S-curve display brightness ramp-up duration (seconds, synchronized with `fadeInRampDurationSeconds`).
    static let brightnessRampUpDurationSeconds: TimeInterval = 0.42

    /// Smooth S-curve display brightness restore duration (seconds) so eyes never experience an abrupt dark snap.
    static let brightnessRampDownDurationSeconds: TimeInterval = 0.38

    // MARK: - Pure Spec Formulas

    /// Clamps normalized effect strength to `[0, 1]`.
    static func clampedUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(1.0, max(0.0, value))
    }

    /// Identity mapping from normalized effect strength to normalized ring width (`replica-spec.tsv` row 26).
    static func normalizedWidth(forEffectStrength strength: Double) -> Double {
        clampedUnit(strength)
    }

    /// Ring border width formula matching live macOS `RingLightHelper.xpc` (`0x10000258c`, `[0x10000db50] = 90.0`):
    /// `borderWidth = width * 90.0 + 10.0` (`10..100 pt`; e.g., `86.5 pt` at `strength = 0.85`, `100.0 pt` at `1.0`).
    static func borderWidth(forNormalizedWidth width: Double) -> CGFloat {
        CGFloat(clampedUnit(width) * borderWidthScalePoints + borderWidthBasePoints)
    }

    /// Half border width (`(width * 90.0 + 10.0) * 0.5`).
    static func halfBorderWidth(forNormalizedWidth width: Double) -> CGFloat {
        borderWidth(forNormalizedWidth: width) * 0.5
    }

    /// Dynamic corner radii computed from `borderWidth` (clamped safely to half the smallest ring dimension).
    static func cornerRadii(
        forBorderWidth borderWidth: CGFloat,
        ringSize: CGSize
    ) -> (outer: CGFloat, mid: CGFloat, inner: CGFloat) {
        let halfBorder = borderWidth * 0.5
        let maxRadius = max(0.0, min(ringSize.width, ringSize.height) * 0.5 - 1.0)
        let rawOuter = borderWidth + cornerRadiusBasePoints - cornerRadiusOffsetPoints
        let outer = min(maxRadius, max(0.0, rawOuter))
        let mid = max(0.0, outer - halfBorder)
        let inner = max(0.0, outer - borderWidth)
        return (outer, mid, inner)
    }

    /// Exact 21-point piecewise-linear color temperature (`tint` in `0...1`) to sRGB conversion
    /// (`replica-spec.tsv` rows 48-51):
    ///   - `t <= 0.5`: `R = 1.0`, `G = 0.63 + 0.74 * t`, `B = 0.19 + 1.62 * t`
    ///   - `t >= 0.5`: `R = 1.0 - 0.54 * (t - 0.5)`, `G = 1.0 - 0.36 * (t - 0.5)`, `B = 1.0`
    static func srgbColorComponents(forNormalizedTint tint: Double) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let t = clampedUnit(tint)
        if t <= 0.5 {
            return (
                r: 1.0,
                g: CGFloat(0.63 + 0.74 * t),
                b: CGFloat(0.19 + 1.62 * t)
            )
        } else {
            let delta = t - 0.5
            return (
                r: CGFloat(1.0 - 0.54 * delta),
                g: CGFloat(1.0 - 0.36 * delta),
                b: 1.0
            )
        }
    }

    /// Maps filtered lux to normalized effect strength `0...1` using `lux_min = 20` and `lux_max = 2`
    /// (`replica-spec.tsv` rows 16-17), applying a non-zero floor when the low-light latch is active.
    static func effectStrength(forFilteredLux lux: Double, isLowLightActive: Bool) -> Double {
        guard isLowLightActive, lux.isFinite else { return 0.0 }
        let span = max(0.001, strengthMinAtLux - strengthMaxAtLux)
        let raw = clampedUnit((strengthMinAtLux - lux) / span)
        return max(minimumActiveStrength, raw)
    }

    /// Maps fallback Y-plane luminance (`0...255`) to normalized effect strength `0...1` when ALS is unavailable.
    static func effectStrength(forFallbackMeanLuminance meanLuminance: Double, isLowLightActive: Bool) -> Double {
        guard isLowLightActive, meanLuminance.isFinite else { return 0.0 }
        let span = max(1.0, fallbackDarkLuminanceExit - 4.0)
        let raw = clampedUnit((fallbackDarkLuminanceExit - meanLuminance) / span)
        return max(minimumActiveStrength, raw)
    }
}
