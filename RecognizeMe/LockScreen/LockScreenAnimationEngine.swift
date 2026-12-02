// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenAnimationEngine.swift
//  RecognizeMe
//
//  Frame-accurate lock-screen island choreography & geometry engine rebuilt directly from
//  Alcove 1.7.7 runtime presentation-layer ground truth (Reports 66 & 67, `research/tables/alcove-lock/*.tsv`).
//
//  Core principles:
//  - Three-stage choreography (not a single spring):
//      * Lock (from rest)     : LockPanel instant at +60 ms -> gap -> geometry + glyph mount at +313 ms
//                               (179x32 -> 253x32, +74 pt, TSV keyframe playback, zero overshoot, settle 533..550 ms;
//                                direct parent ~600 ms fade-in, 2nd ancestor ~500 ms fade-in).
//      * Lock (from expanded) : LockPanel instant at +25 ms -> gap -> single-driven shrink at +298 ms
//                               (345x175 -> 253x32, TSV `lock_expanded.tsv` keyframe playback, |p_w - p_h| == 0,
//                                strictly monotonic zero undershoot, settle 317 ms; original expanded content
//                                dismissed only after geometry settles).
//      * Unlock               : LockPanel instant off at +199 ms -> gap -> horizontal retract at +565 ms
//                               (253x32 -> 179x32, TSV keyframe playback, zero overshoot, settle 567 ms);
//                               direct parent stays 1.0, 2nd ancestor fades out starting +25 ms after geometry
//                               start (+590 ms -> 0.00), glyph layer removed (not faded) at settle +266 ms.
//                               `unlock.caf` fires on geometry start frame (+565 ms) — marked TODO(calibrate).
//      * Interrupts           : Never cancel or reset to zero — position and velocity stay continuous:
//                               - Lock during expand  : expand channel retargets via velocity-continuous spring
//                                 (peaking via momentum then retracting), while lock channel adds +74 pt.
//                               - Unlock during lock  : lock expansion completes toward 253 before smooth turnaround
//                                 via additive composition into unlock retraction.
//      * Rest & Wake          : 179x32 rest & 253x32 lock-rest are strictly static (zero micro-motion).
//                               Startup appears instantaneously at 179x32. Wake while already locked renders
//                               253x32 terminal state on frame 1 (no entrance, no rebuild).
//      * Failure              : No failure branch on the lock-screen pill container geometry.
//

import CoreGraphics
import Foundation

// MARK: - Transition Curve Provenance

/// Identifies whether each choreography segment runs TSV keyframe playback or analytical spring physics.
nonisolated enum LockScreenTransitionCurveKind: String, Equatable, Sendable {
    /// Piecewise-interpolated 60 Hz normalized keyframe table derived from `alcove-lock/*.tsv`.
    case tsvKeyframePlayback
    /// Velocity-continuous analytical 2nd-order damped spring (used for mid-flight expand interrupt retargeting).
    case velocityContinuousSpring
    /// Additive composition of two TSV keyframe curves preserving position & velocity continuity.
    case additiveKeyframeComposition
}

// MARK: - Calibrated Timing Constants (Reports 66 & 67)

nonisolated enum AlcoveLockTiming {
    /// Reference sampling cadence of the Alcove runtime TSV tables (60 Hz = 16.6667 ms/frame).
    static let referenceFrameDurationMs: Double = 1000.0 / 60.0

    // MARK: Lock from Rest (179x32 -> 253x32)
    /// Instant LockPanel appearance after LOCK event (`lock_rest_1/2/3`: 57/62/61 ms -> +60 ms, ≤1 frame, no fade).
    static let lockFromRestPanelAppearMs: Double = 60.0
    /// Geometry & lock-glyph onset after LOCK event (`lock_rest_1/2/3`: 300/332/308 ms -> +313 ms).
    static let lockFromRestGeometryDelayMs: Double = 313.0
    /// Nominal settle duration of lock-from-rest geometry (533 ms to within 0.6 pt, exact 1.0 snap at 550 ms).
    static let lockFromRestSettleMs: Double = 550.0
    /// Direct parent layer opacity fade-in duration (~600 ms, `lock_rest_1.tsv`).
    static let lockGlyphDirectParentFadeInMs: Double = 600.0
    /// Second ancestor layer opacity fade-in duration (~500 ms, Report 67 §6).
    static let lockGlyphSecondAncestorFadeInMs: Double = 500.0

    // MARK: Lock from Settled Expanded (345x175 -> 253x32)
    /// Instant LockPanel appearance after LOCK from expanded (`66 §4 C2` / `lock_expanded.tsv`: +24.7 ms).
    static let lockFromExpandedPanelAppearMs: Double = 25.0
    /// Single-driven shrink onset after LOCK from expanded (`lock_expanded.tsv`: +297.7 ms).
    static let lockFromExpandedGeometryDelayMs: Double = 298.0
    /// Single-driven shrink settle duration (`lock_expanded.tsv`: 316.6 ms, strictly monotonic, zero undershoot).
    static let lockFromExpandedSettleMs: Double = 316.6667
    /// Original expanded content icon disappears strictly after geometry finishes (`lock_expanded.tsv`: +1031 ms = settle + 417 ms).
    static let lockFromExpandedContentDismissAfterSettleMs: Double = 417.0

    // MARK: Unlock (253x32 -> 179x32)
    /// Instant LockPanel disappearance after UNLOCK event (`lock_rest_1/2/3`: 214/195/187 ms -> +199 ms, ≤1 frame, no fade).
    static let unlockPanelDisappearMs: Double = 199.0
    /// Pure horizontal retraction onset after UNLOCK event (`lock_rest_1/2/3`: 581/561/554 ms -> +565 ms).
    static let unlockGeometryDelayMs: Double = 565.0
    /// Pure horizontal retraction settle duration (`lock_rest_1/2/3`: 567 ms, exact landing at 179x32).
    static let unlockSettleMs: Double = 566.6667
    /// Delay after unlock geometry start before the 2nd ancestor begins fading out (+25 ms -> +590 ms rel UNLOCK).
    static let unlockGlyphSecondAncestorFadeDelayAfterGeometryMs: Double = 25.0
    /// Duration for the 2nd ancestor fade-out to reach 0.00 (`lockpanel_ancestor.tsv`: +590.5 -> +923.9 ms = 333.3 ms).
    static let unlockGlyphSecondAncestorFadeDurationMs: Double = 333.3333
    /// Delay after geometry settle before lock glyph layer is removed (not faded) (`lock_rest_1/2/3`: +265.8..+267.0 ms ≈ +266 ms).
    /// Set to `265.5 ms` (within 0.5 ms of nominal +266 ms) so 60 Hz frames arriving at `+265.8 ms` hit the exact removal frame.
    static let unlockGlyphRemoveAfterSettleMs: Double = 265.5

    /// TODO(calibrate): `unlock.caf` playback offset was not directly captured in Reports 66/67
    /// (bounded to the `[+199 ms ... +565 ms]` interval relative to UNLOCK).
    /// Provisionally placed on the unlock geometry start frame (`+565 ms`) per 2026-12-02 brief;
    /// relocate once CoreAudio tap measurement is completed.
    static let unlockSoundProvisionalDelayMs: Double = unlockGeometryDelayMs

    // MARK: Expand & Mid-Flight Interrupt Dynamics (Report 66 §3 & §6 E1)
    /// Click/trigger to expand geometry onset (`expand2.tsv`: +276 ms).
    static let expandGeometryDelayMs: Double = 276.0
    /// Expand settle duration (`expand2.tsv`: 650 ms, ~9% peak overshoot).
    static let expandSettleMs: Double = 650.0
    /// Delay after LOCK before an in-flight expand channel retargets smoothly to 0 via velocity-continuous spring.
    static let interruptExpandRetargetDelayMs: Double = 86.0
    /// Velocity-continuous spring natural frequency (rad/s) for mid-flight expand->lock retraction.
    static let interruptExpandRetargetOmega: Double = 16.5
    /// Velocity-continuous spring damping ratio for mid-flight expand->lock retraction (overdamped monotonic tail).
    static let interruptExpandRetargetZeta: Double = 1.05
    /// Lock width channel (+74 pt) onset during mid-flight expand interrupt (`interrupt_lock_expand.tsv`: +269 ms).
    static let interruptExpandLockGeometryDelayMs: Double = 269.0
    /// Lock glyph mount onset during mid-flight expand interrupt (`interrupt_lock_expand.tsv`: +302 ms).
    static let interruptExpandGlyphMountDelayMs: Double = 302.0
    /// Settling duration ceiling for the retargeted expand height channel.
    static let interruptExpandSpringSettleMs: Double = 700.0

    // MARK: Reference Analytical Spring Metadata (Report 66/67 Fits)
    static let fittedLockSpringZeta: Double = 1.0
    static let fittedLockSpringResponseSeconds: Double = 0.43
    static let fittedLockSpringOmega: Double = 14.5
    static let fittedUnlockSpringZeta: Double = 1.0
    static let fittedUnlockSpringResponseSeconds: Double = 0.37
    static let fittedUnlockSpringOmega: Double = 16.9

    /// Documented map of transition segment -> playback mechanism for delivery audit & runtime diagnostics.
    static let segmentCurveMap: [String: LockScreenTransitionCurveKind] = [
        "lock_rest": .tsvKeyframePlayback,
        "unlock": .tsvKeyframePlayback,
        "lock_expanded": .tsvKeyframePlayback,
        "expand": .tsvKeyframePlayback,
        "interrupt_lock_expand.expandChannel": .velocityContinuousSpring,
        "interrupt_lock_expand.lockChannel": .tsvKeyframePlayback,
        "interrupt_unlock_lock": .additiveKeyframeComposition,
    ]
}

// MARK: - Normalized 60 Hz TSV Keyframe Tables

nonisolated enum AlcoveLockKeyframes {
    /// Consensus normalized progress `0 -> 1` for Lock from Rest (`179x32 -> 253x32`, 34 frames @ 60 Hz, 0..550 ms).
    /// Derived directly from the 3-run mean of `lock_rest_1.tsv`, `lock_rest_2.tsv`, `lock_rest_3.tsv`.
    /// Strictly monotonic, zero overshoot.
    static let lockRest: [Double] = [
        0.0220, 0.0749, 0.1427, 0.2220, 0.3047, 0.3784, 0.4510, 0.5194,
        0.5820, 0.6390, 0.6880, 0.7283, 0.7672, 0.8013, 0.8304, 0.8553,
        0.8770, 0.8969, 0.9115, 0.9251, 0.9375, 0.9467, 0.9548, 0.9620,
        0.9679, 0.9731, 0.9773, 0.9810, 0.9840, 0.9866, 0.9886, 0.9907,
        0.9920, 1.0000,
    ]

    /// Consensus normalized progress `0 -> 1` for Unlock (`253x32 -> 179x32`, 35 frames @ 60 Hz, 0..566.7 ms).
    /// Derived directly from the 3-run mean of `lock_rest_1/2/3.tsv` unlock trajectories.
    /// Strictly monotonic, zero overshoot.
    static let unlock: [Double] = [
        0.0394, 0.1124, 0.2059, 0.2972, 0.3968, 0.4737, 0.5437, 0.5960,
        0.6547, 0.7003, 0.7417, 0.7764, 0.8050, 0.8335, 0.8558, 0.8751,
        0.8922, 0.9072, 0.9204, 0.9298, 0.9401, 0.9482, 0.9547, 0.9612,
        0.9662, 0.9709, 0.9753, 0.9782, 0.9812, 0.9839, 0.9861, 0.9878,
        0.9896, 0.9911, 1.0000,
    ]

    /// Single-driven normalized progress `0 -> 1` for Lock from Settled Expanded (`345x175 -> 253x32`,
    /// 20 frames @ 60 Hz, 0..316.7 ms). Derived directly from `lock_expanded.tsv`.
    /// Strictly monotonic, zero undershoot (`bodyWidth >= 253.0`, `bodyHeight >= 32.0`, `|p_w - p_h| == 0`).
    static let lockExpanded: [Double] = [
        0.0587, 0.1994, 0.3542, 0.4960, 0.6150, 0.7150, 0.7970, 0.8425,
        0.8830, 0.9158, 0.9420, 0.9578, 0.9689, 0.9760, 0.9825, 0.9864,
        0.9915, 0.9934, 0.9952, 1.0000,
    ]

    /// Normalized progress `0 -> ~1.09 -> 1.0` for Expanded (`179x32 -> 345x175`, 40 frames @ 60 Hz, 0..650 ms).
    /// Derived directly from `expand2.tsv` (used for expanded-state & mid-flight interrupt continuity).
    static let expand: [Double] = [
        0.0204, 0.0833, 0.1781, 0.2823, 0.4045, 0.5142, 0.6285, 0.7257,
        0.8144, 0.8926, 0.9542, 1.0010, 1.0376, 1.0635, 1.0795, 1.0878,
        1.0897, 1.0870, 1.0806, 1.0726, 1.0637, 1.0545, 1.0457, 1.0376,
        1.0303, 1.0239, 1.0185, 1.0139, 1.0102, 1.0072, 1.0049, 1.0031,
        1.0018, 1.0008, 1.0002, 0.9998, 0.9997, 0.9998, 0.9999, 1.0000,
    ]

    /// Lock glyph direct-parent opacity fade-in (`0 -> 1` over 600 ms, 37 frames @ 60 Hz).
    /// Paired with `glyphSecondAncestorFadeIn` so their product reproduces `lock_rest_1.tsv` `glyph_parent_op` (`<= 0.001`).
    static let glyphDirectParentFadeIn: [Double] = [
        0.0224, 0.0556, 0.1002, 0.1680, 0.2269, 0.3020, 0.3647, 0.4260,
        0.4910, 0.5522, 0.6063, 0.6501, 0.6928, 0.7358, 0.7705, 0.7997,
        0.8269, 0.8512, 0.8710, 0.8896, 0.9067, 0.9202, 0.9315, 0.9423,
        0.9496, 0.9575, 0.9640, 0.9695, 0.9742, 0.9780, 0.9790, 0.9810,
        0.9840, 0.9870, 0.9890, 0.9910, 1.0000,
    ]

    /// Lock glyph 2nd-ancestor opacity fade-in (`0 -> 1` over 500 ms, 31 frames @ 60 Hz).
    static let glyphSecondAncestorFadeIn: [Double] = [
        0.0447, 0.1259, 0.2195, 0.3154, 0.4099, 0.4933, 0.5704, 0.6408,
        0.7007, 0.7497, 0.7916, 0.8291, 0.8588, 0.8834, 0.9047, 0.9216,
        0.9360, 0.9480, 0.9575, 0.9656, 0.9716, 0.9770, 0.9812, 0.9848,
        0.9878, 0.9900, 0.9917, 0.9933, 0.9947, 0.9958, 1.0000,
    ]

    /// Unlock 2nd-ancestor opacity fade-out (`1.00 -> 0.94 -> 0.22 -> 0.00` over 333.3 ms, 21 frames @ 60 Hz)
    /// starting +25 ms after unlock geometry onset (`+590 ms` rel UNLOCK). Derived from `lockpanel_ancestor.tsv`.
    static let glyphSecondAncestorFadeOut: [Double] = [
        0.9400, 0.7600, 0.6400, 0.5000, 0.3800, 0.2900, 0.2200, 0.1600,
        0.1190, 0.0900, 0.0700, 0.0500, 0.0400, 0.0300, 0.0200, 0.0200,
        0.0100, 0.0100, 0.0100, 0.0100, 0.0000,
    ]

    /// Evaluates a 60 Hz keyframe table at `elapsedMs` relative to its first moving frame (`index 0`).
    /// For `-frameDurationMs < elapsedMs < 0`, smoothly ramps from `startValue` to `table[0]`.
    static func evaluate(
        _ table: [Double],
        elapsedMs: Double,
        startValue: Double = 0.0
    ) -> Double {
        guard !table.isEmpty else { return startValue }
        let dt = AlcoveLockTiming.referenceFrameDurationMs
        if elapsedMs <= -dt {
            return startValue
        }
        if elapsedMs < 0.0 {
            let u = (elapsedMs + dt) / dt
            return startValue + (table[0] - startValue) * u
        }
        let idxFloat = elapsedMs / dt
        let idx = Int(floor(idxFloat))
        if idx >= table.count - 1 {
            return table[table.count - 1]
        }
        let frac = idxFloat - Double(idx)
        return table[idx] + (table[idx + 1] - table[idx]) * frac
    }

    /// Central finite-difference velocity (units / second) of a 60 Hz keyframe table at `elapsedMs`.
    static func evaluateVelocity(
        _ table: [Double],
        elapsedMs: Double,
        startValue: Double = 0.0
    ) -> Double {
        let hMs = 2.0
        let vPlus = evaluate(table, elapsedMs: elapsedMs + hMs, startValue: startValue)
        let vMinus = evaluate(table, elapsedMs: elapsedMs - hMs, startValue: startValue)
        return (vPlus - vMinus) / ((2.0 * hMs) / 1000.0)
    }

    /// Exact analytical 2nd-order damped spring evaluation from `(x0, v0)` toward `target` over `dtSeconds`.
    /// Supports underdamped (`zeta < 1`), critically damped (`zeta == 1`), and overdamped (`zeta > 1`).
    static func evaluateSpring(
        x0: Double,
        v0: Double,
        target: Double,
        dtSeconds: Double,
        omega: Double,
        zeta: Double
    ) -> (position: Double, velocity: Double) {
        guard dtSeconds > 0 else { return (x0, v0) }
        let d0 = x0 - target
        if abs(zeta - 1.0) < 1e-6 {
            let e = exp(-omega * dtSeconds)
            let c1 = d0
            let c2 = v0 + omega * d0
            let disp = (c1 + c2 * dtSeconds) * e
            let vel = (c2 - omega * (c1 + c2 * dtSeconds)) * e
            return (target + disp, vel)
        } else if zeta < 1.0 {
            let wd = omega * sqrt(1.0 - zeta * zeta)
            let e = exp(-zeta * omega * dtSeconds)
            let c1 = d0
            let c2 = (v0 + zeta * omega * d0) / wd
            let cosT = cos(wd * dtSeconds)
            let sinT = sin(wd * dtSeconds)
            let disp = e * (c1 * cosT + c2 * sinT)
            let vel = e * ((-zeta * omega * c1 + wd * c2) * cosT + (-zeta * omega * c2 - wd * c1) * sinT)
            return (target + disp, vel)
        } else {
            let s = sqrt(zeta * zeta - 1.0)
            let r1 = omega * (zeta - s)
            let r2 = omega * (zeta + s)
            let denom = max(1e-9, r2 - r1)
            let c1 = (r2 * d0 + v0) / denom
            let c2 = (-r1 * d0 - v0) / denom
            let e1 = exp(-r1 * dtSeconds)
            let e2 = exp(-r2 * dtSeconds)
            let disp = c1 * e1 + c2 * e2
            let vel = -r1 * c1 * e1 - r2 * c2 * e2
            return (target + disp, vel)
        }
    }
}

// MARK: - Evaluated Frame Snapshot

nonisolated struct LockScreenAnimationFrame: Equatable, Sendable {
    let timestampMs: Double

    /// Normalized progress channels (`0` = rest, `1` = lock pill / expanded).
    let expandProgress: Double
    let lockProgress: Double

    /// Derived continuous-curvature silhouette dimensions for `AlcoveIslandShape`.
    let bodyWidth: CGFloat
    let bodyHeight: CGFloat
    let topShoulderRadius: CGFloat
    let bottomCornerRadius: CGFloat

    /// Derived outer top-shoulder flare per side (`topShoulderRadius * 1.528665`).
    var topShoulderExtent: CGFloat {
        topShoulderRadius * AlcoveIslandShape.continuousExtentFactor
    }

    /// Total rendered path bounding-box width (`bodyWidth + 2 * topShoulderExtent`).
    var pathBoundingWidth: CGFloat {
        bodyWidth + topShoulderExtent * 2.0
    }

    /// LockPanel overlay visibility (instantaneous 0/1 transitions at +60/+25 ms on lock, +199 ms on unlock).
    let lockPanelVisible: Bool

    /// Whether the lock + biometric glyph layer tree is mounted (mounted on lock geometry start frame;
    /// removed without fading at unlock settle + 266 ms).
    let glyphLayerMounted: Bool

    /// Direct parent opacity of the lock/biometric glyph layer (~600 ms fade-in on lock; stays 1.0 on unlock).
    let glyphDirectParentOpacity: Double

    /// 2nd ancestor opacity wrapping the direct parent (~500 ms fade-in on lock; fades out starting +25 ms
    /// after unlock geometry onset: 0.94 -> 0.22 -> 0.00).
    let glyphSecondAncestorOpacity: Double

    /// Whether original expanded-state content icon remains mounted (only dismissed after `lock_expanded` geometry settles).
    let expandedContentMounted: Bool

    /// One-shot edge trigger: fires on the unlock geometry start frame (+565 ms rel UNLOCK).
    /// TODO(calibrate): provisional `unlock.caf` trigger point pending CoreAudio tap measurement.
    let shouldPlayUnlockSound: Bool

    /// One-shot edge trigger: fires when an unlock choreography finishes removing the glyph layer (settle + 266 ms).
    let didCompleteUnlockSequence: Bool

    /// `true` while any scheduled event or geometric/opacity transition is still in progress.
    /// When `false`, the live display link stops completely (0% CPU, strictly static rest / lock-rest).
    let isAnimating: Bool

    /// Effective visual opacity of the lock/biometric content (`directParent * secondAncestor` when mounted).
    var effectiveGlyphOpacity: Double {
        glyphLayerMounted ? (glyphDirectParentOpacity * glyphSecondAncestorOpacity) : 0.0
    }
}

// MARK: - Unified Lock-Screen Animation Engine

/// Pure deterministic choreography engine shared identically between live display-link playback
/// and bilateral TSV diff verification.
nonisolated final class LockScreenAnimationEngine {
    enum ActiveGeometryMode: Equatable, Sendable {
        /// Static rest (`179x32`) or static lock-rest (`253x32`) or static expanded (`345x175`).
        case settled
        /// Expanding `179x32 -> 345x175` via `expand` keyframes.
        case expanding(geoStartMs: Double)
        /// Single-driven shrink `345x175 -> 253x32` via `lockExpanded` keyframes (`|p_w - p_h| == 0`),
        /// optionally composed with a trailing unlock retraction if interrupted before settle.
        case lockFromExpanded(geoStartMs: Double, unlockGeoStartMs: Double?)
        /// Mid-flight expand interrupted by LOCK: velocity-continuous spring on `expandProgress` + `lockRest` on `lockProgress`,
        /// optionally composed with a trailing unlock retraction.
        case interruptLockDuringExpand(
            expandGeoStartMs: Double,
            retargetMs: Double,
            retargetX0: Double,
            retargetV0: Double,
            lockGeoStartMs: Double,
            unlockGeoStartMs: Double?
        )
        /// Horizontal lock/unlock channel (`lock_rest`, `unlock`, or non-cancelling `interrupt_unlock_lock`).
        case horizontalLockUnlock(
            baseLockProgress: Double,
            lockGeoStartMs: Double?,
            unlockGeoStartMs: Double?
        )
    }

    private(set) var mode: ActiveGeometryMode = .settled

    // Settled channel baseline (used when `mode == .settled`).
    private var settledExpandProgress: Double = 0.0
    private var settledLockProgress: Double = 0.0

    // Scheduled / active LockPanel instant transitions.
    private var lockPanelVisibleBaseline: Bool = false
    private var pendingLockPanelShowMs: Double? = nil
    private var pendingLockPanelHideMs: Double? = nil

    // Scheduled / active glyph mount & two-level opacity timelines.
    private var glyphMountedBaseline: Bool = false
    private var glyphMountStartMs: Double? = nil
    private var glyphUnlockFadeStartMs: Double? = nil
    private var glyphRemoveMs: Double? = nil

    // Expanded content icon lifecycle (only dismissed after `lock_expanded` geometry finishes).
    private var expandedContentBaseline: Bool = false
    private var expandedContentDismissMs: Double? = nil

    // One-shot sound & completion triggers (provisional `unlock.caf` @ geometry start frame).
    private var pendingUnlockSoundMs: Double? = nil
    private var didFireUnlockSound: Bool = false
    private var didEmitUnlockCompletion: Bool = false

    // Last evaluated timestamp for live velocity / state queries.
    private var lastEvaluatedMs: Double = 0.0

    init() {}

    // MARK: - Instant Snaps (Zero Entrance / Zero Rebuild)

    /// Snaps instantaneously to static resting notch (`179x32`, zero micro-motion, zero entrance animation).
    func snapToRest(atMs nowMs: Double = 0.0) {
        mode = .settled
        settledExpandProgress = 0.0
        settledLockProgress = 0.0
        lockPanelVisibleBaseline = false
        pendingLockPanelShowMs = nil
        pendingLockPanelHideMs = nil
        glyphMountedBaseline = false
        glyphMountStartMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        expandedContentBaseline = false
        expandedContentDismissMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false
        lastEvaluatedMs = nowMs
    }

    /// Snaps instantaneously to locked terminal state (`253x32`, full opacity glyphs, LockPanel active).
    /// Used on lock-screen wake while already locked so frame 1 is already terminal state (zero entrance/rebuild).
    func snapToLockedRest(atMs nowMs: Double = 0.0) {
        mode = .settled
        settledExpandProgress = 0.0
        settledLockProgress = 1.0
        lockPanelVisibleBaseline = true
        pendingLockPanelShowMs = nil
        pendingLockPanelHideMs = nil
        glyphMountedBaseline = true
        glyphMountStartMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        expandedContentBaseline = false
        expandedContentDismissMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false
        lastEvaluatedMs = nowMs
    }

    /// Snaps instantaneously to settled expanded state (`345x175`, expanded content visible).
    func snapToExpanded(atMs nowMs: Double = 0.0) {
        mode = .settled
        settledExpandProgress = 1.0
        settledLockProgress = 0.0
        lockPanelVisibleBaseline = false
        pendingLockPanelShowMs = nil
        pendingLockPanelHideMs = nil
        glyphMountedBaseline = false
        glyphMountStartMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        expandedContentBaseline = true
        expandedContentDismissMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false
        lastEvaluatedMs = nowMs
    }

    // MARK: - Event Triggers (Three-Stage Choreography & Continuous Interrupts)

    /// Triggers an expand transition (`179x32 -> 345x175`) starting at `atMs + 276 ms`.
    func triggerExpand(atMs nowMs: Double) {
        lastEvaluatedMs = nowMs
        let geoStart = nowMs + AlcoveLockTiming.expandGeometryDelayMs
        mode = .expanding(geoStartMs: geoStart)
        settledExpandProgress = 0.0
        settledLockProgress = 0.0
        lockPanelVisibleBaseline = false
        pendingLockPanelShowMs = nil
        pendingLockPanelHideMs = nil
        glyphMountedBaseline = false
        glyphMountStartMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        expandedContentBaseline = true
        expandedContentDismissMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false
    }

    /// Triggers LOCK choreography at `nowMs`:
    /// - From rest (`179x32`): LockPanel +60 ms -> geometry + glyph at +313 ms (`lockRest` keyframes).
    /// - From settled expanded (`345x175`): LockPanel +25 ms -> single-driven shrink at +298 ms (`lockExpanded` keyframes),
    ///   original content dismissed only after geometry settles (+417 ms after settle).
    /// - From in-flight expand: NEVER cancels or resets! Retargets expand via velocity-continuous spring at +86 ms
    ///   (carrying upward momentum to peak before retracting) while adding lock width at +269 ms & glyph at +302 ms.
    func triggerLock(atMs nowMs: Double) {
        let current = evaluateChannels(atMs: nowMs)
        lastEvaluatedMs = nowMs
        pendingLockPanelHideMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false

        // Case 1: Already locked & settled (or lock already scheduled with no pending unlock) -> idempotent no-op.
        if case .settled = mode, settledLockProgress >= 0.999, settledExpandProgress <= 0.001, lockPanelVisibleBaseline {
            return
        }

        // Case 2: Interrupting an in-flight EXPAND!
        if case .expanding(let expGeoStart) = mode {
            let expandSettledAt = expGeoStart + AlcoveLockTiming.expandSettleMs
            if nowMs < expandSettledAt {
                // Mid-flight expand interrupt: keep momentum until retarget at LOCK + 86 ms.
                let retargetMs = nowMs + AlcoveLockTiming.interruptExpandRetargetDelayMs
                let x0 = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.expand, elapsedMs: retargetMs - expGeoStart)
                let v0 = AlcoveLockKeyframes.evaluateVelocity(AlcoveLockKeyframes.expand, elapsedMs: retargetMs - expGeoStart)
                let lockGeoStart = nowMs + AlcoveLockTiming.interruptExpandLockGeometryDelayMs
                let glyphMount = nowMs + AlcoveLockTiming.interruptExpandGlyphMountDelayMs

                mode = .interruptLockDuringExpand(
                    expandGeoStartMs: expGeoStart,
                    retargetMs: retargetMs,
                    retargetX0: x0,
                    retargetV0: v0,
                    lockGeoStartMs: lockGeoStart,
                    unlockGeoStartMs: nil
                )
                pendingLockPanelShowMs = nowMs + AlcoveLockTiming.lockFromRestPanelAppearMs
                glyphMountedBaseline = false
                glyphMountStartMs = glyphMount
                expandedContentBaseline = true
                expandedContentDismissMs = retargetMs + AlcoveLockTiming.interruptExpandSpringSettleMs
                return
            } else {
                // Expand had already settled -> treat as Lock from Settled Expanded.
                settledExpandProgress = 1.0
                settledLockProgress = 0.0
                mode = .settled
            }
        }

        // Case 3: Lock from Settled Expanded (`345x175 -> 253x32`, single-driven `lock_expanded.tsv`).
        if current.expandProgress >= 0.99 {
            let geoStart = nowMs + AlcoveLockTiming.lockFromExpandedGeometryDelayMs
            let settleMs = geoStart + AlcoveLockTiming.lockFromExpandedSettleMs
            mode = .lockFromExpanded(geoStartMs: geoStart, unlockGeoStartMs: nil)
            pendingLockPanelShowMs = nowMs + AlcoveLockTiming.lockFromExpandedPanelAppearMs
            glyphMountedBaseline = false
            glyphMountStartMs = geoStart
            expandedContentBaseline = true
            // Original expanded content icon only disappears AFTER geometry finishes.
            expandedContentDismissMs = settleMs + AlcoveLockTiming.lockFromExpandedContentDismissAfterSettleMs
            return
        }

        // Case 4: Lock from Rest (`179x32 -> 253x32`, 3-stage choreography).
        let geoStart = nowMs + AlcoveLockTiming.lockFromRestGeometryDelayMs
        let baseLock = current.lockProgress
        mode = .horizontalLockUnlock(
            baseLockProgress: baseLock,
            lockGeoStartMs: geoStart,
            unlockGeoStartMs: nil
        )
        pendingLockPanelShowMs = nowMs + AlcoveLockTiming.lockFromRestPanelAppearMs
        glyphMountedBaseline = (baseLock > 0.01 && glyphMountedBaseline)
        glyphMountStartMs = geoStart
        expandedContentBaseline = false
        expandedContentDismissMs = nil
    }

    /// Triggers UNLOCK choreography at `nowMs`:
    /// - NEVER cancels or resets a pending/in-flight lock animation (Report 66 §6 E1 interrupt continuity).
    /// - LockPanel disappears instantaneously at `nowMs + 199 ms`.
    /// - Pure horizontal retraction (`253x32 -> 179x32`) starts at `nowMs + 565 ms`, settling at `+1132 ms`.
    /// - `unlock.caf` fires on geometry start frame (`+565 ms`, marked provisional `TODO(calibrate)`).
    /// - Direct parent opacity stays `1.0`; 2nd ancestor fades out starting at `+590 ms` (`+25 ms` after geo start).
    /// - Lock glyph layer is removed (not faded) at `settle + 266 ms` (`+1398 ms`).
    func triggerUnlock(atMs nowMs: Double) {
        let current = evaluateChannels(atMs: nowMs)
        let currentPanelVisible = evaluateLockPanelVisible(atMs: nowMs)
        let hasPendingLock: Bool
        switch mode {
        case .horizontalLockUnlock(_, let lockStart, _):
            hasPendingLock = (lockStart != nil)
        case .lockFromExpanded, .interruptLockDuringExpand:
            hasPendingLock = true
        case .settled, .expanding:
            hasPendingLock = false
        }

        // Ignore unlock if completely at rest with no pending lock.
        guard current.lockProgress > 0.0001 || currentPanelVisible || hasPendingLock || glyphMountedBaseline || glyphMountStartMs != nil else {
            return
        }

        lastEvaluatedMs = nowMs
        let unlockPanelOff = nowMs + AlcoveLockTiming.unlockPanelDisappearMs
        let baseUnlockGeoStart = nowMs + AlcoveLockTiming.unlockGeometryDelayMs
        let effectiveUnlockGeoStart: Double
        switch mode {
        case .horizontalLockUnlock(_, let existingLockStart, _):
            if let lStart = existingLockStart {
                // Report 66 §6 E1: if UNLOCK arrives while lock expand is pending/in-flight,
                // wait until lock finishes climbing near 253 (~500 ms after lock geo start)
                // before smoothly turning around into retraction with continuous position & velocity.
                effectiveUnlockGeoStart = max(baseUnlockGeoStart, lStart + 500.0)
            } else {
                effectiveUnlockGeoStart = baseUnlockGeoStart
            }
        case .lockFromExpanded(let lockExpStart, _):
            effectiveUnlockGeoStart = max(baseUnlockGeoStart, lockExpStart + AlcoveLockTiming.lockFromExpandedSettleMs)
        case .interruptLockDuringExpand(_, _, _, _, let lockGeoStart, _):
            effectiveUnlockGeoStart = max(baseUnlockGeoStart, lockGeoStart + 500.0)
        case .settled, .expanding:
            effectiveUnlockGeoStart = baseUnlockGeoStart
        }

        let unlockSettle = effectiveUnlockGeoStart + AlcoveLockTiming.unlockSettleMs
        let anc2FadeStart = effectiveUnlockGeoStart + AlcoveLockTiming.unlockGlyphSecondAncestorFadeDelayAfterGeometryMs
        let glyphRemove = unlockSettle + AlcoveLockTiming.unlockGlyphRemoveAfterSettleMs

        pendingLockPanelHideMs = unlockPanelOff
        glyphUnlockFadeStartMs = anc2FadeStart
        glyphRemoveMs = glyphRemove
        pendingUnlockSoundMs = effectiveUnlockGeoStart // TODO(calibrate): provisional unlock.caf on unlock geometry start frame
        didFireUnlockSound = false
        didEmitUnlockCompletion = false

        switch mode {
        case .horizontalLockUnlock(let baseLock, let existingLockStart, _):
            // Preserve the in-flight/pending lock expansion so width finishes expanding toward 253
            // before smoothly turning around at `effectiveUnlockGeoStart` with continuous position & velocity!
            mode = .horizontalLockUnlock(
                baseLockProgress: baseLock,
                lockGeoStartMs: existingLockStart,
                unlockGeoStartMs: effectiveUnlockGeoStart
            )

        case .lockFromExpanded(let lockExpStart, _):
            // Keep the single-driven 345x175 -> 253x32 shrink intact so height continuously settles to 32,
            // then smoothly compose unlock retraction at `effectiveUnlockGeoStart`.
            mode = .lockFromExpanded(
                geoStartMs: lockExpStart,
                unlockGeoStartMs: effectiveUnlockGeoStart
            )

        case .interruptLockDuringExpand(let expStart, let retargetMs, let x0, let v0, let lockGeoStart, _):
            // Preserve both expand height settling and lock width expansion, then compose unlock smoothly.
            mode = .interruptLockDuringExpand(
                expandGeoStartMs: expStart,
                retargetMs: retargetMs,
                retargetX0: x0,
                retargetV0: v0,
                lockGeoStartMs: lockGeoStart,
                unlockGeoStartMs: effectiveUnlockGeoStart
            )

        case .settled, .expanding:
            mode = .horizontalLockUnlock(
                baseLockProgress: max(current.lockProgress, 1.0),
                lockGeoStartMs: nil,
                unlockGeoStartMs: effectiveUnlockGeoStart
            )
        }
    }

    // MARK: - Frame Evaluation

    /// Evaluates the exact frame at `nowMs` for `metrics`, advancing one-shot triggers and settling cleanly
    /// once all active timelines finish.
    func evaluate(atMs nowMs: Double, metrics: LockScreenIslandMetrics) -> LockScreenAnimationFrame {
        lastEvaluatedMs = nowMs

        // 1. Evaluate geometry channels (expandProgress, lockProgress)
        let channels = evaluateChannels(atMs: nowMs)

        // 2. Derive silhouette geometry from the single unified progress path
        let bodyW: CGFloat
        let bodyH: CGFloat
        let topR: CGFloat
        let botR: CGFloat

        if metrics.anchorMode == .physicalNotch {
            let hScale = max(0.75, metrics.notchHeight / 32.0)
            let w = Double(metrics.retractedBodyWidth)
                + Double(metrics.expandedModalExtraWidth) * channels.expandProgress
                + Double(metrics.lockPillExtraWidth) * channels.lockProgress
            let h = Double(metrics.retractedHeight)
                + Double(metrics.expandedModalExtraHeight) * channels.expandProgress
            // Exact Alcove CAShapeLayer closed-form corner radii:
            //   Rest (0,0)     : rTop = 5.0 -> topExt = 7.643 pt/side;  rBot = 10.0 -> curvature = 20.85 pt
            //   Lock (0,1)     : rTop = 8.0 -> topExt = 12.229 pt/side; rBot = 11.5 -> curvature = 23.98 pt
            //   Expanded (1,0) : rTop = 16.5 -> topExt = 25.22 pt/side; rBot = 24.0
            let rTop = (5.0 + 3.0 * channels.lockProgress + 11.5 * channels.expandProgress) * Double(hScale)
            let rBot = (10.0 + 1.5 * channels.lockProgress + 14.0 * channels.expandProgress) * Double(hScale)

            bodyW = CGFloat(w)
            bodyH = CGFloat(h)
            topR = CGFloat(max(0.0, rTop))
            botR = CGFloat(max(0.0, rBot))
        } else {
            // Non-notch external display floating pill fallback: single-driven interpolation.
            let p = CGFloat(max(0.0, min(1.0, max(channels.lockProgress, channels.expandProgress))))
            bodyW = metrics.retractedBodyWidth + (metrics.expandedBodyWidth - metrics.retractedBodyWidth) * p
            bodyH = metrics.retractedHeight + (metrics.expandedHeight - metrics.retractedHeight) * p
            topR = 0.0
            botR = metrics.retractedBottomCornerRadius + (metrics.expandedBottomCornerRadius - metrics.retractedBottomCornerRadius) * p
        }

        // 3. Evaluate instantaneous LockPanel visibility
        let lockPanelVisible = evaluateLockPanelVisible(atMs: nowMs)

        // 4. Evaluate lock glyph mount & two-level ancestor opacity hierarchy
        let (glyphMounted, directOp, anc2Op) = evaluateGlyphHierarchy(atMs: nowMs)

        // 5. Evaluate expanded content icon visibility (dismissed strictly AFTER geometry finishes)
        let expandedContentMounted = evaluateExpandedContentMounted(atMs: nowMs)

        // 6. One-shot unlock sound trigger (`TODO(calibrate)`: placed at unlock geometry start frame +565 ms)
        var fireUnlockSound = false
        if let soundMs = pendingUnlockSoundMs, !didFireUnlockSound, nowMs >= soundMs {
            didFireUnlockSound = true
            fireUnlockSound = true
        }

        // 7. Determine whether all scheduled events & curves have settled
        let animating = isAnyTimelineActive(atMs: nowMs)
        var emitUnlockComplete = false

        if !animating {
            // Commit settled state cleanly so subsequent static ticks do zero work.
            let hadUnlockRemoval = (glyphRemoveMs != nil)
            settledExpandProgress = channels.expandProgress
            settledLockProgress = channels.lockProgress
            lockPanelVisibleBaseline = lockPanelVisible
            glyphMountedBaseline = glyphMounted
            expandedContentBaseline = expandedContentMounted
            mode = .settled
            pendingLockPanelShowMs = nil
            pendingLockPanelHideMs = nil
            glyphMountStartMs = nil
            glyphUnlockFadeStartMs = nil
            glyphRemoveMs = nil
            expandedContentDismissMs = nil
            pendingUnlockSoundMs = nil

            if hadUnlockRemoval && !didEmitUnlockCompletion {
                didEmitUnlockCompletion = true
                emitUnlockComplete = true
            }
        }

        return LockScreenAnimationFrame(
            timestampMs: nowMs,
            expandProgress: channels.expandProgress,
            lockProgress: channels.lockProgress,
            bodyWidth: bodyW,
            bodyHeight: bodyH,
            topShoulderRadius: topR,
            bottomCornerRadius: botR,
            lockPanelVisible: lockPanelVisible,
            glyphLayerMounted: glyphMounted,
            glyphDirectParentOpacity: directOp,
            glyphSecondAncestorOpacity: anc2Op,
            expandedContentMounted: expandedContentMounted,
            shouldPlayUnlockSound: fireUnlockSound,
            didCompleteUnlockSequence: emitUnlockComplete,
            isAnimating: animating
        )
    }

    /// Pure read-only evaluation of the two normalized geometry channels at `nowMs`.
    private func evaluateChannels(atMs nowMs: Double) -> (expandProgress: Double, lockProgress: Double) {
        switch mode {
        case .settled:
            return (settledExpandProgress, settledLockProgress)

        case .expanding(let geoStartMs):
            let p = (nowMs >= geoStartMs - AlcoveLockTiming.referenceFrameDurationMs)
                ? AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.expand, elapsedMs: nowMs - geoStartMs)
                : 0.0
            return (p, 0.0)

        case .lockFromExpanded(let geoStartMs, let unlockGeoStartMs):
            // Single-driven shrink `345x175 -> 253x32`: ONE progress `p` drives both width & height
            // so normalized width progress and height progress are bit-for-bit identical (`|p_w - p_h| == 0`).
            let p: Double
            if nowMs < geoStartMs - AlcoveLockTiming.referenceFrameDurationMs {
                p = 0.0
            } else {
                p = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.lockExpanded, elapsedMs: nowMs - geoStartMs)
            }
            let clamped = max(0.0, min(1.0, p))
            var lockP = clamped
            if let uStart = unlockGeoStartMs, nowMs >= uStart - AlcoveLockTiming.referenceFrameDurationMs {
                lockP -= AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.unlock, elapsedMs: nowMs - uStart)
            }
            return (1.0 - clamped, max(0.0, min(1.0, lockP)))

        case .interruptLockDuringExpand(let expStart, let retargetMs, let x0, let v0, let lockGeoStart, let unlockGeoStartMs):
            let pe: Double
            if nowMs <= retargetMs {
                pe = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.expand, elapsedMs: nowMs - expStart)
            } else {
                let dtSec = (nowMs - retargetMs) / 1000.0
                var springPos = AlcoveLockKeyframes.evaluateSpring(
                    x0: x0,
                    v0: v0,
                    target: 0.0,
                    dtSeconds: dtSec,
                    omega: AlcoveLockTiming.interruptExpandRetargetOmega,
                    zeta: AlcoveLockTiming.interruptExpandRetargetZeta
                ).position
                if springPos < 0.004 && (nowMs - retargetMs) > 650.0 {
                    springPos = 0.0
                }
                pe = max(0.0, springPos)
            }
            var pl = (nowMs >= lockGeoStart - AlcoveLockTiming.referenceFrameDurationMs)
                ? AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.lockRest, elapsedMs: nowMs - lockGeoStart)
                : 0.0
            if let uStart = unlockGeoStartMs, nowMs >= uStart - AlcoveLockTiming.referenceFrameDurationMs {
                pl -= AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.unlock, elapsedMs: nowMs - uStart)
            }
            return (pe, max(0.0, min(1.0, pl)))

        case .horizontalLockUnlock(let baseLock, let lockGeoStart, let unlockGeoStart):
            var lockP = baseLock
            if let lStart = lockGeoStart {
                let delta = 1.0 - baseLock
                if nowMs >= lStart - AlcoveLockTiming.referenceFrameDurationMs {
                    let fLock = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.lockRest, elapsedMs: nowMs - lStart)
                    lockP = baseLock + delta * fLock
                }
            }
            if let uStart = unlockGeoStart {
                if nowMs >= uStart - AlcoveLockTiming.referenceFrameDurationMs {
                    let fUnlock = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.unlock, elapsedMs: nowMs - uStart)
                    lockP -= fUnlock
                }
            }
            return (0.0, max(0.0, min(1.0, lockP)))
        }
    }

    private func evaluateLockPanelVisible(atMs nowMs: Double) -> Bool {
        var visible = lockPanelVisibleBaseline
        if let showMs = pendingLockPanelShowMs, nowMs >= showMs {
            visible = true
        }
        if let hideMs = pendingLockPanelHideMs, nowMs >= hideMs {
            // If both show and hide are scheduled (interrupt_unlock_lock), whichever is later governs once passed.
            if let showMs = pendingLockPanelShowMs {
                if hideMs >= showMs {
                    visible = false
                }
            } else {
                visible = false
            }
        }
        return visible
    }

    private func evaluateGlyphHierarchy(atMs nowMs: Double) -> (mounted: Bool, directParentOp: Double, secondAncestorOp: Double) {
        // 1. Mount / unmount state: mounts on exact lock geometry start frame; removed (not faded) at settle + 266 ms.
        var mounted = glyphMountedBaseline
        if let mountMs = glyphMountStartMs, nowMs >= mountMs {
            mounted = true
        }
        if let removeMs = glyphRemoveMs, nowMs >= removeMs {
            mounted = false
        }
        guard mounted else {
            return (false, 0.0, 0.0)
        }

        // 2. Direct parent opacity: fades in over ~600 ms on lock-in; NEVER fades out on unlock (stays 1.0).
        let directOp: Double
        if let mountMs = glyphMountStartMs {
            directOp = AlcoveLockKeyframes.evaluate(
                AlcoveLockKeyframes.glyphDirectParentFadeIn,
                elapsedMs: nowMs - mountMs,
                startValue: 0.0
            )
        } else {
            directOp = 1.0
        }

        // 3. 2nd ancestor opacity: fades in over ~500 ms on lock-in; fades out starting +25 ms after unlock geometry onset.
        var anc2Op: Double
        if let mountMs = glyphMountStartMs {
            anc2Op = AlcoveLockKeyframes.evaluate(
                AlcoveLockKeyframes.glyphSecondAncestorFadeIn,
                elapsedMs: nowMs - mountMs,
                startValue: 0.0
            )
        } else {
            anc2Op = 1.0
        }

        if let fadeOutStart = glyphUnlockFadeStartMs, nowMs >= fadeOutStart - AlcoveLockTiming.referenceFrameDurationMs {
            let fadeOutVal = AlcoveLockKeyframes.evaluate(
                AlcoveLockKeyframes.glyphSecondAncestorFadeOut,
                elapsedMs: nowMs - fadeOutStart,
                startValue: 1.0
            )
            anc2Op = min(anc2Op, fadeOutVal)
        }

        return (true, max(0.0, min(1.0, directOp)), max(0.0, min(1.0, anc2Op)))
    }

    private func evaluateExpandedContentMounted(atMs nowMs: Double) -> Bool {
        var mounted = expandedContentBaseline
        if let dismissMs = expandedContentDismissMs, nowMs >= dismissMs {
            mounted = false
        }
        return mounted
    }

    private func isAnyTimelineActive(atMs nowMs: Double) -> Bool {
        if let showMs = pendingLockPanelShowMs, nowMs < showMs { return true }
        if let hideMs = pendingLockPanelHideMs, nowMs < hideMs { return true }
        if let mountMs = glyphMountStartMs, nowMs < mountMs + AlcoveLockTiming.lockGlyphDirectParentFadeInMs { return true }
        if let fadeOutStart = glyphUnlockFadeStartMs, nowMs < fadeOutStart + AlcoveLockTiming.unlockGlyphSecondAncestorFadeDurationMs { return true }
        if let removeMs = glyphRemoveMs, nowMs < removeMs { return true }
        if let dismissMs = expandedContentDismissMs, nowMs < dismissMs { return true }
        if let soundMs = pendingUnlockSoundMs, !didFireUnlockSound, nowMs < soundMs { return true }

        switch mode {
        case .settled:
            return false
        case .expanding(let geoStart):
            return nowMs < geoStart + AlcoveLockTiming.expandSettleMs
        case .lockFromExpanded(let geoStart, let unlockStart):
            if nowMs < geoStart + AlcoveLockTiming.lockFromExpandedSettleMs { return true }
            if let uStart = unlockStart, nowMs < uStart + AlcoveLockTiming.unlockSettleMs { return true }
            return false
        case .interruptLockDuringExpand(_, let retargetMs, _, _, let lockGeoStart, let unlockStart):
            let expEnd = retargetMs + AlcoveLockTiming.interruptExpandSpringSettleMs
            let lockEnd = lockGeoStart + AlcoveLockTiming.lockFromRestSettleMs
            let unlockEnd = unlockStart.map { $0 + AlcoveLockTiming.unlockSettleMs } ?? 0.0
            return nowMs < max(max(expEnd, lockEnd), unlockEnd)
        case .horizontalLockUnlock(_, let lockStart, let unlockStart):
            if let lStart = lockStart, nowMs < lStart + AlcoveLockTiming.lockFromRestSettleMs {
                return true
            }
            if let uStart = unlockStart, nowMs < uStart + AlcoveLockTiming.unlockSettleMs {
                return true
            }
            return false
        }
    }
}
