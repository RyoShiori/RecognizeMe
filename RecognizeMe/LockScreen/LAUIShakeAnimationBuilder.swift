// SPDX-License-Identifier: GPL-3.0-only
//
//  LAUIShakeAnimationBuilder.swift
//  RecognizeMe
//
//  Horizontal failure shake `CAAnimationGroup` builder (additive push + underdamped spring pullback).
//

import CoreGraphics
import Foundation
import ObjectiveC.runtime
import QuartzCore

nonisolated struct LAUIShakeParameters: Equatable, Sendable {
    /// Amplitude ratio (`40 / 69`).
    static let amplitudeFactor: CGFloat = 0.5797101449275363
    static let pushDuration: CFTimeInterval = 0.2
    static let pushControlPoint1 = CGPoint(x: 0.25, y: 0.1)
    static let pushControlPoint2 = CGPoint(x: 0.25, y: 1.0)

    static let springBeginTime: CFTimeInterval = 0.075
    static let springMass: CGFloat = 3.0
    static let springStiffness: CGFloat = 2200.0
    static let springDamping: CGFloat = 40.0
    static let springInitialVelocity: CGFloat = 0.0
    static let springSpeed: Float = 1.4
    static let springEpsilon: Double = 0.001
    static let failureSystemSoundID: UInt32 = 1162

    let boundsWidth: CGFloat
    let amplitude: CGFloat
    let pushDuration: CFTimeInterval
    let springBeginTime: CFTimeInterval
    let springDuration: CFTimeInterval
    let totalGroupDuration: CFTimeInterval
}

nonisolated struct BuiltLAUIShakeAnimation {
    let group: CAAnimationGroup
    let pushAnimation: CABasicAnimation
    let springAnimation: CASpringAnimation
    let parameters: LAUIShakeParameters
}

nonisolated enum LAUIShakeAnimationBuilder {
    /// Builds the additive horizontal shake `CAAnimationGroup`.
    static func build(boundsWidth: CGFloat) -> BuiltLAUIShakeAnimation {
        let amplitude = boundsWidth * LAUIShakeParameters.amplitudeFactor

        // Segment A: horizontal push `0 -> (+A, 0)` over 0.2 s
        let push = CABasicAnimation(keyPath: "position")
        push.isAdditive = true
        setRelativeBeginTimeMode(on: push)
        push.timingFunction = CAMediaTimingFunction(
            controlPoints: Float(LAUIShakeParameters.pushControlPoint1.x),
            Float(LAUIShakeParameters.pushControlPoint1.y),
            Float(LAUIShakeParameters.pushControlPoint2.x),
            Float(LAUIShakeParameters.pushControlPoint2.y)
        )
        push.duration = LAUIShakeParameters.pushDuration
        push.fillMode = .forwards
        push.fromValue = NSValue(point: .zero)
        push.toValue = NSValue(point: CGPoint(x: amplitude, y: 0.0))

        // Segment B: underdamped spring pullback `0 -> (-A, 0)` starting at 0.075 s
        let spring = CASpringAnimation(keyPath: "position")
        spring.isAdditive = true
        setRelativeBeginTimeMode(on: spring)
        spring.fillMode = .forwards
        spring.beginTime = LAUIShakeParameters.springBeginTime
        spring.mass = LAUIShakeParameters.springMass
        spring.stiffness = LAUIShakeParameters.springStiffness
        spring.damping = LAUIShakeParameters.springDamping
        spring.initialVelocity = LAUIShakeParameters.springInitialVelocity
        spring.timingFunction = CAMediaTimingFunction(name: .linear)
        spring.speed = LAUIShakeParameters.springSpeed
        let springDur = resolveDurationForEpsilon(on: spring, epsilon: LAUIShakeParameters.springEpsilon)
        spring.duration = springDur
        spring.fromValue = NSValue(point: .zero)
        spring.toValue = NSValue(point: CGPoint(x: -amplitude, y: 0.0))

        let groupDuration = max(
            push.beginTime + push.duration,
            spring.beginTime + spring.duration
        )

        let group = CAAnimationGroup()
        setRelativeBeginTimeMode(on: group)
        group.animations = [push, spring]
        group.duration = groupDuration
        group.isRemovedOnCompletion = true

        let params = LAUIShakeParameters(
            boundsWidth: boundsWidth,
            amplitude: amplitude,
            pushDuration: push.duration,
            springBeginTime: spring.beginTime,
            springDuration: springDur,
            totalGroupDuration: groupDuration
        )
        return BuiltLAUIShakeAnimation(
            group: group,
            pushAnimation: push,
            springAnimation: spring,
            parameters: params
        )
    }

    /// Attaches the additive shake group to `layer` with a monotonically keyed animation key.
    @discardableResult
    static func apply(to layer: CALayer, boundsWidth: CGFloat? = nil) -> BuiltLAUIShakeAnimation {
        let width = boundsWidth ?? layer.bounds.width
        let built = build(boundsWidth: width)
        let key = nextAdditivePositionKey(on: layer)
        layer.add(built.group, forKey: key)
        return built
    }

    /// Analytical horizontal displacement `dx(t)` (pure horizontal, `dy == 0`) for deterministic
    /// offscreen rendering & automated trajectory verification.
    static func evaluateHorizontalOffset(at time: Double, boundsWidth: CGFloat) -> CGFloat {
        let amplitude = Double(boundsWidth * LAUIShakeParameters.amplitudeFactor)
        guard time >= 0 else { return 0 }

        // Segment A: cubic-bezier(0.25, 0.1, 0.25, 1.0) over [0, 0.2] with fillMode = forwards
        let pushProgress: Double
        if time >= LAUIShakeParameters.pushDuration {
            pushProgress = 1.0
        } else {
            pushProgress = evalCubicBezierY(
                atX: time / LAUIShakeParameters.pushDuration,
                x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0
            )
        }
        let dxPush = amplitude * pushProgress

        // Segment B: CASpringAnimation(m=3, k=2200, c=40, v0=0, speed=1.4) starting at t = 0.075 s
        let dxSpring: Double
        if time <= LAUIShakeParameters.springBeginTime {
            dxSpring = 0.0
        } else {
            // CAMediaTiming applies `speed = 1.4` to local time.
            let localT = (time - LAUIShakeParameters.springBeginTime) * Double(LAUIShakeParameters.springSpeed)
            let m = Double(LAUIShakeParameters.springMass)
            let k = Double(LAUIShakeParameters.springStiffness)
            let c = Double(LAUIShakeParameters.springDamping)
            let omega0 = sqrt(k / m)
            let zeta = c / (2.0 * sqrt(k * m))
            let omegaD = omega0 * sqrt(1.0 - zeta * zeta)
            let decay = exp(-zeta * omega0 * localT)
            let stepResponse = 1.0 - decay * (cos(omegaD * localT) + (zeta * omega0 / omegaD) * sin(omegaD * localT))
            dxSpring = -amplitude * stepResponse
        }

        // After total group duration (~1.11 s), additive group removes on completion -> 0.
        let totalDur = LAUIShakeParameters.springBeginTime + analyticalSettlingDuration()
        if time >= totalDur {
            return 0.0
        }
        return CGFloat(dxPush + dxSpring)
    }

    /// Queries `-[CASpringAnimation durationForEpsilon:]`, falling back to `settlingDuration` / analytical value.
    private static func resolveDurationForEpsilon(on spring: CASpringAnimation, epsilon: Double) -> CFTimeInterval {
        let sel = NSSelectorFromString("durationForEpsilon:")
        if spring.responds(to: sel),
           let cls = object_getClass(spring),
           class_respondsToSelector(cls, sel) {
            let imp = class_getMethodImplementation(cls, sel)
            typealias Fn = @convention(c) (AnyObject, Selector, Double) -> CFTimeInterval
            let val = unsafeBitCast(imp, to: Fn.self)(spring, sel, epsilon)
            if val.isFinite && val > 0.1 {
                return val
            }
        }
        let fallback = spring.settlingDuration
        return (fallback.isFinite && fallback > 0.1) ? fallback : analyticalSettlingDuration()
    }

    /// Sets `beginTimeMode = "relative"` on `animation` when supported.
    static func setRelativeBeginTimeMode(on animation: CAAnimation) {
        let sel = NSSelectorFromString("setBeginTimeMode:")
        if animation.responds(to: sel) {
            animation.setValue("relative", forKey: "beginTimeMode")
        }
    }

    static func beginTimeMode(of animation: CAAnimation) -> String? {
        let sel = NSSelectorFromString("beginTimeMode")
        guard animation.responds(to: sel) else { return nil }
        return animation.value(forKey: "beginTimeMode") as? String
    }

    static func analyticalSettlingDuration() -> CFTimeInterval {
        let m = Double(LAUIShakeParameters.springMass)
        let c = Double(LAUIShakeParameters.springDamping)
        let zetaOmega0 = c / (2.0 * m) // 40 / 6 = 6.66667 / s
        return log(1.0 / LAUIShakeParameters.springEpsilon) / zetaOmega0 // ≈ 1.03616 s
    }

    private static func nextAdditivePositionKey(on layer: CALayer) -> String {
        let prefix = "laui.position.shake."
        let existingMax = (layer.animationKeys() ?? [])
            .compactMap { key -> Int? in
                guard key.hasPrefix(prefix) else { return nil }
                return Int(key.dropFirst(prefix.count))
            }
            .max() ?? 0
        return "\(prefix)\(existingMax + 1)"
    }

    private static func evalCubicBezierY(atX x: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> Double {
        let targetX = max(0.0, min(1.0, x))
        var t = targetX
        for _ in 0..<8 {
            let u = 1.0 - t
            let bx = 3.0 * u * u * t * x1 + 3.0 * u * t * t * x2 + t * t * t
            let dbx = 3.0 * u * u * x1 + 6.0 * u * t * (x2 - x1) + 3.0 * t * t * (1.0 - x2)
            let err = bx - targetX
            if abs(err) < 1e-6 || abs(dbx) < 1e-6 { break }
            t = max(0.0, min(1.0, t - err / dbx))
        }
        let u = 1.0 - t
        return 3.0 * u * u * t * y1 + 3.0 * u * t * t * y2 + t * t * t
    }
}
