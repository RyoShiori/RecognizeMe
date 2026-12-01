//
//  LAUIBreathingEngine.swift
//  RecognizeMe
//
//  CPU-side dual-ring 3D glyph animation engine:
//  - 2 `LAUIRingContext` instances (`ring0`: N=1, fast axis `(1,-1,0)/√2`; `ring1`: N=0, fast axis `(-1,-1,0)/√2`).
//  - 4 quadrants (`q = 0...3`) share the 2 rings' quaternions, colors, and phase `φ`.
//  - Millisecond phase accumulator (`φ += dt_ms`) is zeroed only in `init()`, never reset on state transitions.
//

import CoreGraphics
import Foundation
import QuartzCore
import simd

// MARK: - Speed Tiers

nonisolated enum LAUIBreathingSpeed: String, Equatable, Sendable {
    /// `speed0` tier (style ∈ {0,1,2,4,6,8}): axis1 = `562.5 ms`, axis2 = `1200.0 ms`,
    /// color band = `2400.0 ms`, composite repeat = `18.000 s`, wrap = `675_000.0 ms`.
    case speed0
    /// `speed1` tier (style ∈ {3,5,7,9}): axis1 = `1280.0 ms`, axis2 = `2630.0 ms`,
    /// color band = `5260.0 ms`, composite repeat = `673.28 s`, wrap = `3_366_400.0 ms`.
    case speed1

    var axis1PeriodMs: Double {
        switch self {
        case .speed0: return 562.5
        case .speed1: return 1280.0
        }
    }

    var axis2PeriodMs: Double {
        switch self {
        case .speed0: return 1200.0
        case .speed1: return 2630.0
        }
    }

    var colorPeriodMs: Double {
        axis2PeriodMs * 2.0
    }

    var phaseWrapMs: Double {
        switch self {
        case .speed0: return 675_000.0
        case .speed1: return 3_366_400.0
        }
    }

    /// Exact composite repeat period in seconds (`18.0 s` for `speed0`, `673.28 s` for `speed1`).
    var compositePeriodSeconds: Double {
        switch self {
        case .speed0: return 18.0
        case .speed1: return 673.28
        }
    }
}

// MARK: - Style Selection

/// Style selector (`0...9`) controlling speed tier, color channel, and ring option flags.
nonisolated struct LAUIGlyphStyle: Equatable, Hashable, Sendable {
    let rawValue: Int

    /// Default style (`style = 0`: `speed0` + 4-stop color band).
    static let recognizeMeDefault = LAUIGlyphStyle(rawValue: 0)

    init(rawValue: Int) {
        self.rawValue = max(0, min(9, rawValue))
    }

    /// Speed-tier selector bitmask (`0x157`): `style ∈ {0,1,2,4,6,8}` -> `speed0`; `{3,5,7,9}` -> `speed1`.
    var passesGateB: Bool {
        ((1 << rawValue) & 0x157) != 0
    }

    var speedTier: LAUIBreathingSpeed {
        passesGateB ? .speed0 : .speed1
    }

    /// `style ∈ {0, 1, 2}` enables the 4-stop color band updater.
    var enablesColorBand: Bool {
        rawValue <= 2
    }

    /// Option word for 3D spinner (`target == 3`).
    var spinnerOptionWord: UInt32 {
        if enablesColorBand {
            return 0x0022_0022
        } else if passesGateB {
            return 0x0002_0002
        } else {
            return 0x0000_0002
        }
    }
}

// MARK: - View State & Target State Mapping

/// Glyph presentation state (`0...8`).
nonisolated enum LAUIPearlViewState: Int, CaseIterable, Equatable, Hashable, Sendable {
    case idle = 0
    case scanning = 1
    case spinner = 2
    case matched = 3
    case failed = 4
    case converging = 5
    case finishedSuccess = 6
    case finishingFade = 7
    case finishingStyle7 = 8

    func targetState(reduceBlur: Bool) -> LAUIFaceIDTargetState {
        switch self {
        case .idle: return .t0Idle
        case .scanning: return .t1Scan
        case .spinner: return reduceBlur ? .t4Coplanar : .t3Spinner3D
        case .matched: return .t5Success
        case .failed: return .t0Idle
        case .converging: return .t4Coplanar
        case .finishedSuccess: return .t5Success
        case .finishingFade, .finishingStyle7: return .t6Finish
        }
    }
}

/// Internal ring target state (`0...6`).
nonisolated enum LAUIFaceIDTargetState: Int, CaseIterable, Equatable, Hashable, Sendable {
    case t0Idle = 0
    case t1Scan = 1
    case t2Secondary = 2
    case t3Spinner3D = 3
    case t4Coplanar = 4
    case t5Success = 5
    case t6Finish = 6

    /// Alpha-channel gate (`(1 << t) & 0x37`, `t ∈ {0, 1, 2, 4, 5}`): clears `ring0` alpha while preserving `ring1`.
    var passesGateA: Bool {
        ((1 << rawValue) & 0x37) != 0
    }

    /// Control-point block index for this target state.
    var controlPointBlockIndex: Int {
        switch self {
        case .t0Idle: return 3
        case .t1Scan: return 4
        case .t2Secondary: return 2
        case .t3Spinner3D: return 1
        case .t4Coplanar, .t5Success, .t6Finish: return 0
        }
    }

    /// Normalized ring radius (`parameter / 2`, `lineThicknessScale = 1.0`).
    var normalizedRadius: Double {
        Self.normalizedRadius(forBlock: controlPointBlockIndex, lineThicknessScale: 1.0)
    }

    static func normalizedRadius(forBlock block: Int, lineThicknessScale: Double = 1.0) -> Double {
        let s = 0.105 * lineThicknessScale
        let r0 = 2.121315634 - s
        let r1 = 1.999996053 - s
        let s5 = (r0 - r1) * 0.5
        let s7 = 2.0 * 0.85 * (s5 * 0.075) // 0.007734123
        let r2 = r1 + s7
        let r3 = 1.147079792 - s
        let r4 = r1 - s7
        switch block {
        case 0: return r0 * 0.5
        case 1: return r1 * 0.5
        case 2: return r2 * 0.5
        case 3: return r3 * 0.5
        case 4: return r4 * 0.5
        default: return r0 * 0.5
        }
    }
}

// MARK: - Updater Family & Ring Context

nonisolated enum LAUIRingUpdaterKind: Equatable, Sendable {
    /// No updater installed: `φ` frozen, no rotation.
    case none
    /// Dual-axis quaternion rotation `q_slow ⊗ q_fast`.
    case ring(mirrorN: Int, speed: LAUIBreathingSpeed, colorEnabled: Bool)
    /// Coplanar Z-axis `(0,0,-1)` loop (`fmod(φ, 1000.0)`).
    case coplanarLoop
    /// One-shot coplanar finish clamping `φ` to `1000.0`, then self-clearing.
    case coplanarOneShotFinish

    var isCoplanarFamily: Bool {
        switch self {
        case .coplanarLoop, .coplanarOneShotFinish: return true
        case .none, .ring: return false
        }
    }

    var isActive: Bool {
        self != .none
    }
}

/// State for one animated ring (`ring0` N=1, `ring1` N=0).
nonisolated struct LAUIRingContext: Equatable, Sendable {
    /// `1` for `ring0` (fast axis `(1,-1,0)/√2`), `0` for `ring1` (fast axis `(-1,-1,0)/√2`).
    let mirrorN: Int
    /// Option flags (bit1 = quaternion channel, bit5 = color band channel).
    var optionWord: UInt32 = 0
    /// Active updater (or `.none`).
    var updater: LAUIRingUpdaterKind = .none
    /// Millisecond phase accumulator; zeroed only in `init()`, never reset on state transitions.
    private(set) var phaseMs: Double = 0.0
    /// Live quaternion attitude shared across all 4 quadrants bound to this ring.
    var currentQuaternion: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    /// Live sRGB RGBA color (alpha = 0 hides `ring0` when single-ring alpha gate applies).
    var currentColor: SIMD4<Float>
    var targetColor: SIMD4<Float>

    // Smooth finite ease-back to flat XY plane / identity `(0,0,0,1)` upon exit.
    private var isEasingToIdentity: Bool = false
    private var exitStartQuaternion: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var exitTargetQuaternion: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var exitEaseElapsedSeconds: Double = 0.0
    private var exitEaseDurationSeconds: Double = LAUIGlyphStateMinimumDuration.defaultStateSeconds

    init(mirrorN: Int, initialColor: SIMD4<Float>) {
        self.mirrorN = mirrorN
        self.phaseMs = 0.0
        let alphaCleared = (mirrorN != 0)
            ? SIMD4<Float>(initialColor.x, initialColor.y, initialColor.z, 0.0)
            : initialColor
        self.currentColor = alphaCleared
        self.targetColor = alphaCleared
    }

    /// Applies target updater and color policy without resetting `phaseMs`.
    mutating func applyTarget(
        targetState: LAUIFaceIDTargetState,
        style: LAUIGlyphStyle,
        baseTargetColor: SIMD4<Float>,
        animated: Bool
    ) {
        let wasCoplanar = updater.isCoplanarFamily

        // 1. Alpha rule: `t ∈ {0,1,2,4,5}` clears N=1 alpha; `t == 3` keeps both rings lit; `t == 6` clears both.
        let resolvedColor: SIMD4<Float>
        if targetState == .t6Finish {
            resolvedColor = SIMD4<Float>(baseTargetColor.x, baseTargetColor.y, baseTargetColor.z, 0.0)
        } else if targetState.passesGateA {
            if mirrorN != 0 {
                resolvedColor = SIMD4<Float>(baseTargetColor.x, baseTargetColor.y, baseTargetColor.z, 0.0)
            } else {
                resolvedColor = baseTargetColor
            }
        } else {
            resolvedColor = baseTargetColor
        }
        targetColor = resolvedColor
        if !animated {
            currentColor = resolvedColor
        }

        // 2. Updater selection (preserves `phaseMs`).
        switch targetState {
        case .t3Spinner3D:
            updater = .ring(mirrorN: mirrorN, speed: style.speedTier, colorEnabled: style.enablesColorBand)
            optionWord = style.spinnerOptionWord
            isEasingToIdentity = false
            evaluateActiveUpdaterAtCurrentPhase()

        case .t4Coplanar:
            updater = .coplanarLoop
            optionWord = 0x0000_0002
            isEasingToIdentity = false
            evaluateActiveUpdaterAtCurrentPhase()

        case .t5Success, .t6Finish:
            if wasCoplanar && animated {
                // Exiting coplanar into `t=5/6` runs a one-shot finish clamping `φ` to 1000 ms.
                if phaseMs >= LAUICoplanarConstants.periodMs {
                    phaseMs = fmod(phaseMs, LAUICoplanarConstants.periodMs)
                }
                updater = .coplanarOneShotFinish
                optionWord = 0x0000_0002
                isEasingToIdentity = false
                evaluateActiveUpdaterAtCurrentPhase()
            } else {
                clearUpdaterAndEaseToIdentity(animated: animated)
            }

        case .t0Idle, .t1Scan, .t2Secondary:
            clearUpdaterAndEaseToIdentity(animated: animated)
        }
    }

    private mutating func clearUpdaterAndEaseToIdentity(animated: Bool) {
        updater = .none
        optionWord = 0
        let id = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        if animated {
            let n = currentQuaternion.act(SIMD3<Float>(0, 0, 1))
            if abs(n.z) < 0.9999 {
                exitStartQuaternion = currentQuaternion
                // Shortest-tilt geodesic to the nearest flat XY-plane normal (`+Z` if `n.z >= 0`, `-Z` if `n.z < 0`):
                // guaranteed <= 90 deg tilt, ZERO edge-on vertical-bar (`|`) collapse behind the checkmark!
                let flatNormal = SIMD3<Float>(0, 0, n.z >= 0 ? 1 : -1)
                let deltaToFlat = simd_quatf(from: simd_normalize(n), to: flatNormal)
                exitTargetQuaternion = simd_normalize(simd_mul(deltaToFlat, currentQuaternion))
                exitEaseElapsedSeconds = 0.0
                isEasingToIdentity = true
            } else {
                currentQuaternion = id
                exitTargetQuaternion = id
                isEasingToIdentity = false
            }
        } else {
            currentQuaternion = id
            exitTargetQuaternion = id
            isEasingToIdentity = false
        }
    }

    /// Evaluates active updater at the current `phaseMs` without advancing `phaseMs` (used on entry / `dt = 0`).
    private mutating func evaluateActiveUpdaterAtCurrentPhase() {
        switch updater {
        case .none:
            break
        case .ring(let n, let speed, let colorEnabled):
            let sample = LAUIBreathingEngine.evaluate(
                phaseMs: phaseMs,
                speed: speed,
                mirrorAxis: (n != 0)
            )
            currentQuaternion = sample.quaternion
            if colorEnabled {
                currentColor = sample.srgbColor
            }
        case .coplanarLoop:
            let wrapped = phaseMs >= LAUICoplanarConstants.periodMs
                ? fmod(phaseMs, LAUICoplanarConstants.periodMs)
                : phaseMs
            currentQuaternion = LAUICoplanarConstants.quaternion(atPhaseMs: wrapped)
        case .coplanarOneShotFinish:
            let clamped = min(LAUICoplanarConstants.periodMs, max(0.0, phaseMs))
            currentQuaternion = LAUICoplanarConstants.quaternion(atPhaseMs: clamped)
        }
    }

    /// Per-frame renderLoop step (`dtMs = max(0, dtSeconds) * 1000.0`).
    mutating func step(dtSeconds: TimeInterval) {
        let dt = max(0.0, dtSeconds)
        let dtMs = dt * 1000.0

        switch updater {
        case .none:
            // `phaseMs` stays strictly frozen!
            if isEasingToIdentity && dt > 0 {
                exitEaseElapsedSeconds += dt
                let t = min(1.0, exitEaseElapsedSeconds / max(0.001, exitEaseDurationSeconds))
                // Smooth cubic ease-out (`1 - (1 - t)^3`) so the ring opens briskly into a circle
                let smooth = Float(1.0 - pow(1.0 - t, 3.0))
                let target = exitTargetQuaternion
                let start = simd_dot(exitStartQuaternion.vector, target.vector) < 0
                    ? simd_quatf(vector: -exitStartQuaternion.vector)
                    : exitStartQuaternion
                currentQuaternion = simd_normalize(simd_slerp(start, target, smooth))
                if t >= 1.0 {
                    // Now completely flat in XY plane -> commit exact canonical identity `(0,0,0,1)` seamlessly.
                    currentQuaternion = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
                    isEasingToIdentity = false
                }
            }
            interpolateColorTowardTarget(dtSeconds: dt)

        case .ring(let n, let speed, let colorEnabled):
            phaseMs += dtMs
            if phaseMs >= speed.phaseWrapMs {
                phaseMs = fmod(phaseMs, speed.phaseWrapMs)
            }
            let sample = LAUIBreathingEngine.evaluate(
                phaseMs: phaseMs,
                speed: speed,
                mirrorAxis: (n != 0)
            )
            // Pure quaternion rotation: ZERO easing, ZERO spring, ZERO damping!
            currentQuaternion = sample.quaternion
            if colorEnabled {
                currentColor = sample.srgbColor
            } else {
                interpolateColorTowardTarget(dtSeconds: dt)
            }

        case .coplanarLoop:
            phaseMs += dtMs
            if phaseMs >= LAUICoplanarConstants.periodMs {
                phaseMs = fmod(phaseMs, LAUICoplanarConstants.periodMs)
            }
            currentQuaternion = LAUICoplanarConstants.quaternion(atPhaseMs: phaseMs)
            interpolateColorTowardTarget(dtSeconds: dt)

        case .coplanarOneShotFinish:
            phaseMs = min(LAUICoplanarConstants.periodMs, phaseMs + dtMs)
            currentQuaternion = LAUICoplanarConstants.quaternion(atPhaseMs: phaseMs)
            interpolateColorTowardTarget(dtSeconds: dt)
            if phaseMs >= LAUICoplanarConstants.periodMs {
                updater = .none
                optionWord = 0
                currentQuaternion = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
                isEasingToIdentity = false
            }
        }
    }

    /// `true` once this ring has no active rotation updater, has finished easing to flat identity,
    /// and its displayed color has converged to `targetColor`.
    var isSettled: Bool {
        updater == .none
            && !isEasingToIdentity
            && simd_length_squared(currentColor - targetColor) < 1e-6
    }

    private mutating func interpolateColorTowardTarget(dtSeconds: TimeInterval) {
        guard dtSeconds > 0 else { return }
        if simd_length_squared(targetColor - currentColor) < 1e-6 {
            currentColor = targetColor
            return
        }
        // `tau = 0.05 s` reaches ~95% of target color within `0.15 s`.
        let alpha = Float(min(1.0, 1.0 - exp(-dtSeconds / 0.05)))
        currentColor = simd_mix(currentColor, targetColor, SIMD4<Float>(repeating: alpha))
        if simd_length_squared(targetColor - currentColor) < 1e-6 {
            currentColor = targetColor
        }
    }

    var displayCGColor: CGColor {
        CGColor(
            srgbRed: CGFloat(max(0, min(1, currentColor.x))),
            green: CGFloat(max(0, min(1, currentColor.y))),
            blue: CGFloat(max(0, min(1, currentColor.z))),
            alpha: CGFloat(max(0, min(1, currentColor.w)))
        )
    }
}

// MARK: - Coplanar Z-Axis Constants

nonisolated enum LAUICoplanarConstants {
    static let periodMs: Double = 1000.0
    static let axis = SIMD3<Float>(0.0, 0.0, -1.0)

    static func quaternion(atPhaseMs phaseMs: Double) -> simd_quatf {
        let theta = (phaseMs / periodMs) * (2.0 * Double.pi)
        let half = Float(theta * 0.5)
        return simd_normalize(simd_quatf(vector: SIMD4<Float>(axis * sinf(half), cosf(half))))
    }
}

// MARK: - Full Dual-Ring Animator

/// Dual-ring glyph animator managing 2 `LAUIRingContext` instances shared across 4 quadrants.
nonisolated final class LAUIDualRingAnimator {
    /// Per-quadrant base angles in radians.
    static let quadrantAngleA: [Double] = [0.0, -.pi * 0.5, -.pi, .pi * 0.5]
    static let quadrantAngleB: [Double] = [.pi * 0.5, 0.0, -.pi * 0.5, .pi]

    /// Base state colors (sRGB RGBA).
    static let idleColor = SIMD4<Float>(0.04, 0.52, 1.00, 1.0)
    static let defaultColor = SIMD4<Float>(0.02, 0.62, 1.00, 1.0)
    static let successColor = SIMD4<Float>(0.18, 0.84, 0.44, 1.0)
    static let finishedColor = SIMD4<Float>(0.18, 0.84, 0.44, 1.0)

    private(set) var viewState: LAUIPearlViewState = .idle
    private(set) var targetState: LAUIFaceIDTargetState = .t0Idle
    private(set) var style: LAUIGlyphStyle
    private(set) var reduceBlur: Bool
    private(set) var isPaused: Bool = false

    /// 2 ring contexts (`rings[0]`: N=1, `rings[1]`: N=0).
    private(set) var rings: [LAUIRingContext]

    /// Smoothly interpolated normalized ring radius (`0.52104 .. 1.00816`).
    private(set) var currentNormalizedRadius: Double
    private(set) var targetNormalizedRadius: Double
    private var lastPreservedColor: SIMD4<Float> = LAUIDualRingAnimator.idleColor

    init(style: LAUIGlyphStyle = .recognizeMeDefault, reduceBlur: Bool = false) {
        self.style = style
        self.reduceBlur = reduceBlur
        let initialR = LAUIFaceIDTargetState.t0Idle.normalizedRadius
        self.currentNormalizedRadius = initialR
        self.targetNormalizedRadius = initialR
        self.rings = [
            LAUIRingContext(mirrorN: 1, initialColor: Self.idleColor), // ring0: N=1, fast axis (1,-1,0)/√2
            LAUIRingContext(mirrorN: 0, initialColor: Self.idleColor), // ring1: N=0, fast axis (-1,-1,0)/√2
        ]
    }

    var ring0: LAUIRingContext { rings[0] }
    var ring1: LAUIRingContext { rings[1] }

    /// `true` when radius, ring rotations, and colors have all reached steady state (allows pausing 60 fps ticks).
    var isSettled: Bool {
        abs(targetNormalizedRadius - currentNormalizedRadius) < 1e-5
            && rings.allSatisfy(\.isSettled)
    }

    /// Freezes phase advancement without resetting `φ`.
    func setPaused(_ paused: Bool) {
        self.isPaused = paused
    }

    /// Updates style without reconstructing rings or resetting `φ`.
    func setStyle(_ newStyle: LAUIGlyphStyle, animated: Bool = true) {
        guard newStyle != style else { return }
        style = newStyle
        applyCurrentStateTarget(animated: animated)
    }

    /// Updates Reduce Motion / Reduce Transparency flag without resetting `φ`.
    func setReduceBlur(_ newReduceBlur: Bool, animated: Bool = true) {
        guard newReduceBlur != reduceBlur else { return }
        reduceBlur = newReduceBlur
        applyCurrentStateTarget(animated: animated)
    }

    /// Transitions view state (`0...8`), preserving `φ` across all transitions.
    func setState(_ newState: LAUIPearlViewState, animated: Bool = true) {
        guard newState != viewState else { return }
        viewState = newState
        applyCurrentStateTarget(animated: animated && !isPaused)
    }

    private func applyCurrentStateTarget(animated: Bool) {
        let newTarget = viewState.targetState(reduceBlur: reduceBlur)
        targetState = newTarget
        targetNormalizedRadius = newTarget.normalizedRadius
        if !animated {
            currentNormalizedRadius = targetNormalizedRadius
        }

        let targetColor = resolvedBaseColor(for: viewState)
        if viewState != .scanning {
            lastPreservedColor = targetColor
        }

        for i in 0..<rings.count {
            rings[i].applyTarget(
                targetState: newTarget,
                style: style,
                baseTargetColor: targetColor,
                animated: animated
            )
        }
    }

    private func resolvedBaseColor(for state: LAUIPearlViewState) -> SIMD4<Float> {
        switch state {
        case .idle, .failed:
            return Self.idleColor
        case .scanning:
            return lastPreservedColor
        case .spinner, .converging:
            return Self.defaultColor
        case .matched:
            return Self.successColor
        case .finishedSuccess:
            return Self.finishedColor
        case .finishingFade, .finishingStyle7:
            return Self.idleColor
        }
    }

    /// Advances the dual-ring animator by `dtSeconds` (no-op when paused).
    func step(dtSeconds: TimeInterval) {
        guard !isPaused else { return }
        let dt = max(0.0, dtSeconds)

        // Smooth radial control-point interpolation toward target state's normalized radius (`0.5210..1.0082`).
        if dt > 0 {
            let alpha = min(1.0, 1.0 - exp(-dt / 0.09))
            currentNormalizedRadius += (targetNormalizedRadius - currentNormalizedRadius) * alpha
            if abs(targetNormalizedRadius - currentNormalizedRadius) < 1e-5 {
                currentNormalizedRadius = targetNormalizedRadius
            }
        }

        // Advance both rings in lockstep with the exact same `dtSeconds`.
        for i in 0..<rings.count {
            rings[i].step(dtSeconds: dt)
        }
    }
}

// MARK: - Stateless Updater Math

nonisolated struct LAUIBreathingSample: Equatable, Sendable {
    let phaseMs: Double
    let theta1Rad: Double
    let theta2Rad: Double
    let quaternion: simd_quatf
    /// Pre-linearization sRGB color from the 4-stop 3-segment smoothstep band (alpha = 1.0).
    let srgbColor: SIMD4<Float>
    /// Linearized RGBA color (alpha = 1.0).
    let linearColor: SIMD4<Float>
    /// Projected 3D tilt angles derived from `quaternion`.
    let tiltXRadians: Double
    let tiltYRadians: Double

    /// Display sRGB `CGColor` suitable for `CALayer` stroke/fill.
    var displayCGColor: CGColor {
        CGColor(
            srgbRed: CGFloat(srgbColor.x),
            green: CGFloat(srgbColor.y),
            blue: CGFloat(srgbColor.z),
            alpha: CGFloat(srgbColor.w)
        )
    }

    /// Perspective `CATransform3D` derived from the quaternion.
    func wobbleTransform3D(maxTiltRadians: Double = 0.22) -> CATransform3D {
        var t = CATransform3DIdentity
        t.m34 = -1.0 / 240.0
        t = CATransform3DRotate(t, CGFloat(tiltYRadians * maxTiltRadians), 0, 1, 0)
        t = CATransform3DRotate(t, CGFloat(tiltXRadians * maxTiltRadians), 1, 0, 0)
        return t
    }
}

nonisolated enum LAUIBreathingEngine {
    private static let invSqrt2: Float = 1.0 / sqrt(2.0)
    static let axisA0 = SIMD3<Float>(-invSqrt2, -invSqrt2, 0.0) // N=0 (`ring1`)
    static let axisA1 = SIMD3<Float>(invSqrt2, -invSqrt2, 0.0)  // N=1 (`ring0`)
    static let axisB = SIMD3<Float>(0.0, invSqrt2, -invSqrt2)   // Shared slow axis

    static let stopC0 = SIMD3<Float>(0.1176, 0.0000, 1.0000)
    static let stopC1 = SIMD3<Float>(0.0000, 0.4471, 1.0000)
    static let stopC2 = SIMD3<Float>(0.0000, 0.9648, 1.0000)
    static let stopC3 = SIMD3<Float>(0.0000, 1.0000, 0.5000)

    /// Advances millisecond phase `phiMs` by `dtSeconds * 1000.0`, applying `fmod` wrap.
    static func advance(phaseMs: Double, dtSeconds: Double, speed: LAUIBreathingSpeed = .speed0) -> Double {
        guard dtSeconds > 0 else { return phaseMs }
        var next = phaseMs + dtSeconds * 1000.0
        let wrap = speed.phaseWrapMs
        if next >= wrap {
            next = fmod(next, wrap)
        }
        return next
    }

    /// Evaluates dual-axis quaternion (`q_slow ⊗ q_fast`) and 4-stop smoothstep color band at `phaseMs`.
    static func evaluate(
        phaseMs: Double,
        speed: LAUIBreathingSpeed = .speed0,
        mirrorAxis: Bool = false
    ) -> LAUIBreathingSample {
        let twoPi = 2.0 * Double.pi
        let theta1 = (phaseMs / speed.axis1PeriodMs) * twoPi
        let theta2 = (phaseMs / speed.axis2PeriodMs) * twoPi

        let half1 = Float(theta1 * 0.5)
        let half2 = Float(theta2 * 0.5)

        let axis1 = mirrorAxis ? axisA1 : axisA0
        let q1 = simd_quatf(vector: SIMD4<Float>(axis1 * sinf(half1), cosf(half1)))
        let q2 = simd_quatf(vector: SIMD4<Float>(axisB * sinf(half2), cosf(half2)))
        // Hamilton composition: `q_total = q_slow ⊗ q_fast` (`q2 ⊗ q1`).
        let q = simd_normalize(simd_mul(q2, q1))

        // Color band scalar: `x = sin(pi * phiMs / C2)` (period = 2 * C2 = 2400 ms for speed0).
        let x = sin(Double.pi * phaseMs / speed.axis2PeriodMs)
        let w1 = Float(smoothstep((x + 1.0) / 0.7))
        let w2 = Float(smoothstep((x + 0.3) / 0.6))
        let w3 = Float(smoothstep((x - 0.3) / 0.7))

        let c01 = simd_mix(stopC0, stopC1, SIMD3<Float>(repeating: w1))
        let c012 = simd_mix(c01, stopC2, SIMD3<Float>(repeating: w2))
        let srgb3 = simd_mix(c012, stopC3, SIMD3<Float>(repeating: w3))
        let srgb4 = SIMD4<Float>(srgb3.x, srgb3.y, srgb3.z, 1.0)

        let linear4 = SIMD4<Float>(
            srgbToLinear(srgb3.x),
            srgbToLinear(srgb3.y),
            srgbToLinear(srgb3.z),
            1.0
        )

        let rotatedZ = q.act(SIMD3<Float>(0, 0, 1))
        let tiltY = Double(rotatedZ.x)
        let tiltX = Double(-rotatedZ.y)

        return LAUIBreathingSample(
            phaseMs: phaseMs,
            theta1Rad: theta1,
            theta2Rad: theta2,
            quaternion: q,
            srgbColor: srgb4,
            linearColor: linear4,
            tiltXRadians: tiltX,
            tiltYRadians: tiltY
        )
    }

    private static func smoothstep(_ t: Double) -> Double {
        let clamped = max(0.0, min(1.0, t))
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }

    private static func srgbToLinear(_ c: Float) -> Float {
        if c > 0.04045 {
            return powf((c + 0.055) / 1.055, 2.4)
        } else {
            return c / 12.92
        }
    }
}

// MARK: - Minimum State Durations

nonisolated enum LAUIGlyphStateMinimumDuration {
    static let state1Seconds: TimeInterval = 0.75
    static let state5Seconds: TimeInterval = 0.50
    static let defaultStateSeconds: TimeInterval = 0.15
}
