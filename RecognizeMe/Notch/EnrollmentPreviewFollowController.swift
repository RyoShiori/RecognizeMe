// SPDX-License-Identifier: GPL-3.0-only
//
//  EnrollmentPreviewFollowController.swift
//  RecognizeMe
//
//  Display-only Center Stage–style framing follow for the enrollment Notch camera preview:
//    - Consumes only the normalized primary-face center (`0...1`, Vision bottom-left) already
//      computed by `FaceCapturePipelineWorker`; never touches capture frames, crops, or gates.
//    - Center deadzone + floating tracking leash absorbs small head sway and Vision box jitter
//      so stationary users see a rock-steady preview while sustained movement glides smoothly.
//    - Smooth `tanh` saturation capped at `5.5%` pan (`maxPanFraction`) keeps framing and pose
//      guidance unmistakable against the fixed Liquid Glass capture ring.
//    - Face-loss grace hold prevents single-frame flicker, followed by smooth recentering.
//    - Exact analytic critically-damped 2nd-order spring (`bounce == 0`) gives C1 velocity
//      continuity with zero oscillation or overshoot at 60 Hz / 120 Hz ProMotion.
//    - Zoom is derived from instantaneous radial pan (`1 + zoomPerPanRadius * panRadius`) plus
//      hard shift clamping in `layerAffineTransform`, guaranteeing zero black edges at every frame.
//    - Honors macOS Reduce Motion (`accessibilityDisplayShouldReduceMotion` / SwiftUI environment)
//      by disabling follow and keeping the preview fixed and centered.
//

import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Display transform for the enrollment `AVCaptureVideoPreviewLayer` in preview-card coordinates.
/// - `zoom`: uniform scale factor (`>= 1.0`), guaranteed to keep the card covered with zero black edges.
/// - `offset`: pan as a fraction of preview-card size (`width > 0` shifts video right; `height > 0` shifts video down).
nonisolated struct EnrollmentPreviewFollowTransform: Equatable, Sendable {
    var zoom: CGFloat
    var offset: CGSize

    static let identity = EnrollmentPreviewFollowTransform(zoom: 1.0, offset: .zero)

    /// Pure scale+translate `CGAffineTransform` for a layer anchored at `(0.5, 0.5)` with `bounds.size`.
    /// Hard-clamps translation to `±(z - 1) * size * 0.5` so the preview layer can never expose
    /// black edges inside `bounds`, regardless of input.
    func layerAffineTransform(in bounds: CGRect, isGeometryFlipped: Bool) -> CGAffineTransform {
        guard bounds.width > 0, bounds.height > 0 else {
            return .identity
        }
        let z = zoom.isFinite ? max(1.0, zoom) : 1.0
        let maxShiftX = max(0.0, (z - 1.0) * bounds.width * 0.5)
        let maxShiftY = max(0.0, (z - 1.0) * bounds.height * 0.5)
        let ySign: CGFloat = isGeometryFlipped ? 1.0 : -1.0
        let rawShiftX = offset.width.isFinite ? offset.width * bounds.width : 0.0
        let rawShiftY = offset.height.isFinite ? ySign * offset.height * bounds.height : 0.0
        let shiftX = min(maxShiftX, max(-maxShiftX, rawShiftX))
        let shiftY = min(maxShiftY, max(-maxShiftY, rawShiftY))
        if z == 1.0 && shiftX == 0.0 && shiftY == 0.0 {
            return .identity
        }
        return CGAffineTransform(a: z, b: 0.0, c: 0.0, d: z, tx: shiftX, ty: shiftY)
    }
}

/// Pure, deterministic Center Stage–style follow state machine for the enrollment preview.
nonisolated struct EnrollmentPreviewFollowController: Sendable {
    struct Configuration: Equatable, Sendable {
        /// Maximum radial pan magnitude as a fraction of the preview card (`5.5%`).
        var maxPanFraction: CGFloat = 0.055
        /// Proportional response outside the center deadzone before smooth `tanh` saturation.
        var gain: CGFloat = 0.65
        /// Normalized face-center deadzone radius around `(0.5, 0.5)` where desired pan stays zero.
        var centerDeadzoneRadius: CGFloat = 0.035
        /// Floating tracking deadzone leash (fraction of card size) absorbing small head sway
        /// and Vision box jitter even when the user sits slightly off-center.
        var trackingDeadzoneFraction: CGFloat = 0.0065
        /// Hold duration before smoothly recentering after face loss (avoids flicker on 1–2 dropped frames).
        var faceLossGraceDuration: TimeInterval = 0.28
        /// Critically-damped smooth time constant while actively following a face.
        var followSmoothTime: TimeInterval = 0.30
        /// Critically-damped smooth time constant while smoothly returning to centered neutral.
        var recenterSmoothTime: TimeInterval = 0.42
        /// Zoom added per unit radial pan (`> 2.0` keeps all four edges covered with sub-pixel safety margin).
        var zoomPerPanRadius: CGFloat = 2.15
        /// Maximum integration timestep (`1/15 s`) guarding against single-frame jumps after UI stalls.
        var maxStepDuration: TimeInterval = 1.0 / 15.0
        /// Position settling threshold (fraction of card size; `0.00015 * 276 pt ≈ 0.04 pt`).
        var settlePositionEpsilon: CGFloat = 0.00015
        /// Velocity settling threshold (card-fraction / second).
        var settleVelocityEpsilon: CGFloat = 0.0005

        static let `default` = Configuration()
    }

    let config: Configuration

    private(set) var isActive: Bool = true
    private(set) var isReduceMotionEnabled: Bool
    private(set) var targetPan: CGPoint = .zero
    private(set) var currentPan: CGPoint = .zero
    private(set) var velocity: CGPoint = .zero
    private(set) var isRecentering: Bool = false

    private var faceLostSince: TimeInterval? = nil
    private var lastStepTimestamp: TimeInterval? = nil

    init(
        configuration: Configuration = .default,
        reduceMotion: Bool = false
    ) {
        self.config = configuration
        self.isReduceMotionEnabled = reduceMotion
    }

    /// Current display transform derived strictly from `currentPan`.
    var currentTransform: EnrollmentPreviewFollowTransform {
        guard !isReduceMotionEnabled else {
            return .identity
        }
        let clampedPan = Self.clampedRadial(currentPan, maxRadius: config.maxPanFraction)
        let panRadius = hypot(clampedPan.x, clampedPan.y)
        guard panRadius > 0 else {
            return .identity
        }
        let zoom = 1.0 + config.zoomPerPanRadius * panRadius
        return EnrollmentPreviewFollowTransform(
            zoom: zoom,
            offset: CGSize(width: clampedPan.x, height: clampedPan.y)
        )
    }

    /// `true` when the preview is completely at rest and needs no display-link ticks.
    var isSettled: Bool {
        if isReduceMotionEnabled {
            return true
        }
        if faceLostSince != nil && (targetPan != .zero || currentPan != .zero) {
            return false
        }
        let posErr = hypot(currentPan.x - targetPan.x, currentPan.y - targetPan.y)
        let speed = hypot(velocity.x, velocity.y)
        return posErr <= config.settlePositionEpsilon && speed <= config.settleVelocityEpsilon
    }

    /// Immediately resets follow state to centered neutral (`.identity`).
    mutating func reset(at timestamp: TimeInterval) {
        isActive = true
        targetPan = .zero
        currentPan = .zero
        velocity = .zero
        isRecentering = false
        faceLostSince = nil
        lastStepTimestamp = timestamp
    }

    /// Enables or disables active face following (e.g. entering `.saving` / `.saved` / cancelling).
    /// When deactivated with `animated: true`, smoothly glides back to centered neutral with zero jump cut.
    mutating func setActive(_ active: Bool, animated: Bool, at timestamp: TimeInterval) {
        let wasSettled = isSettled
        isActive = active
        if !active {
            faceLostSince = nil
            targetPan = .zero
            if !animated || isReduceMotionEnabled {
                currentPan = .zero
                velocity = .zero
                isRecentering = false
                lastStepTimestamp = timestamp
            } else if currentPan != .zero || velocity != .zero {
                isRecentering = true
                if wasSettled {
                    lastStepTimestamp = timestamp
                }
            } else {
                isRecentering = false
            }
        }
    }

    /// Updates Reduce Motion accessibility state. Enabling Reduce Motion immediately locks
    /// the preview to fixed centered `.identity` and clears any pending follow state.
    mutating func setReduceMotion(_ enabled: Bool, at timestamp: TimeInterval) {
        isReduceMotionEnabled = enabled
        if enabled {
            targetPan = .zero
            currentPan = .zero
            velocity = .zero
            isRecentering = false
            faceLostSince = nil
            lastStepTimestamp = timestamp
        } else {
            lastStepTimestamp = timestamp
        }
    }

    /// Feeds the latest primary-face center (`0...1`, Vision bottom-left in visible 1:1 square)
    /// or `nil` when no single face is present. Returns `true` if animation work is now pending.
    @discardableResult
    mutating func updateFaceCenter(_ center: CGPoint?, at timestamp: TimeInterval) -> Bool {
        guard isActive, !isReduceMotionEnabled else {
            return false
        }

        let wasSettled = isSettled

        guard let center, center.x.isFinite, center.y.isFinite else {
            if targetPan == .zero {
                faceLostSince = nil
                if currentPan == .zero && velocity == .zero {
                    isRecentering = false
                    return false
                }
                isRecentering = true
                if wasSettled && !isSettled {
                    lastStepTimestamp = timestamp
                }
                return !isSettled
            }
            if faceLostSince == nil {
                faceLostSince = timestamp
            }
            if let lostAt = faceLostSince, (timestamp - lostAt) >= config.faceLossGraceDuration {
                targetPan = .zero
                isRecentering = true
                faceLostSince = nil
            }
            if wasSettled && !isSettled {
                lastStepTimestamp = timestamp
            }
            return !isSettled
        }

        faceLostSince = nil
        isRecentering = false

        let desiredPan = desiredPanForFaceCenter(center)
        if desiredPan == .zero {
            targetPan = .zero
        } else {
            let dx = desiredPan.x - targetPan.x
            let dy = desiredPan.y - targetPan.y
            let dist = hypot(dx, dy)
            if dist > config.trackingDeadzoneFraction, dist > 0 {
                let pull = (dist - config.trackingDeadzoneFraction) / dist
                let pulled = CGPoint(
                    x: targetPan.x + dx * pull,
                    y: targetPan.y + dy * pull
                )
                targetPan = Self.clampedRadial(pulled, maxRadius: config.maxPanFraction)
            }
        }

        if wasSettled && !isSettled {
            lastStepTimestamp = timestamp
        }
        return !isSettled
    }

    /// Advances the critically-damped follow integrator to `timestamp` and returns the updated transform.
    @discardableResult
    mutating func advance(to timestamp: TimeInterval) -> EnrollmentPreviewFollowTransform {
        guard !isReduceMotionEnabled else {
            lastStepTimestamp = timestamp
            return .identity
        }

        if let lostAt = faceLostSince, (timestamp - lostAt) >= config.faceLossGraceDuration {
            targetPan = .zero
            isRecentering = true
            faceLostSince = nil
        }

        guard let previous = lastStepTimestamp else {
            lastStepTimestamp = timestamp
            return currentTransform
        }

        let rawDt = timestamp - previous
        guard rawDt > 0 else {
            return currentTransform
        }
        lastStepTimestamp = timestamp

        let dt = min(rawDt, max(1.0 / 240.0, min(config.maxStepDuration, 0.25)))
        let smoothTime = max(0.05, isRecentering ? config.recenterSmoothTime : config.followSmoothTime)
        let omega = CGFloat(2.0 / smoothTime)
        let dtCG = CGFloat(dt)
        let expFactor = CGFloat(exp(-Double(omega) * dt))

        let steppedX = Self.stepCriticallyDampedAxis(
            position: currentPan.x,
            velocity: velocity.x,
            target: targetPan.x,
            omega: omega,
            dt: dtCG,
            expFactor: expFactor
        )
        let steppedY = Self.stepCriticallyDampedAxis(
            position: currentPan.y,
            velocity: velocity.y,
            target: targetPan.y,
            omega: omega,
            dt: dtCG,
            expFactor: expFactor
        )

        let rawNextPan = CGPoint(x: steppedX.position, y: steppedY.position)
        let clampedNextPan = Self.clampedRadial(rawNextPan, maxRadius: config.maxPanFraction)
        var nextVelocity = CGPoint(x: steppedX.velocity, y: steppedY.velocity)
        if clampedNextPan != rawNextPan {
            let radius = hypot(clampedNextPan.x, clampedNextPan.y)
            if radius > 0 {
                let nx = clampedNextPan.x / radius
                let ny = clampedNextPan.y / radius
                let outwardSpeed = nextVelocity.x * nx + nextVelocity.y * ny
                if outwardSpeed > 0 {
                    nextVelocity.x -= outwardSpeed * nx
                    nextVelocity.y -= outwardSpeed * ny
                }
            }
        }

        currentPan = clampedNextPan
        velocity = nextVelocity

        let posErr = hypot(currentPan.x - targetPan.x, currentPan.y - targetPan.y)
        let speed = hypot(velocity.x, velocity.y)
        let posEps = max(0.0, config.settlePositionEpsilon)
        let velEps = max(0.0, config.settleVelocityEpsilon)
        if posErr <= posEps && speed <= velEps {
            currentPan = targetPan
            velocity = .zero
            if targetPan == .zero {
                isRecentering = false
            }
        }

        return currentTransform
    }

    /// Synchronizes the integration clock when a display link starts (e.g. after mounting into a window)
    /// without altering `faceLostSince`, avoiding an oversized first-frame integration step.
    mutating func syncIntegrationClock(to timestamp: TimeInterval) {
        guard timestamp.isFinite else { return }
        lastStepTimestamp = timestamp
    }

    // MARK: - Private Geometry Helpers

    /// Exact analytic solution to the 1D critically-damped spring: `x'' + 2*omega*x' + omega^2*(x - x_T) = 0`.
    /// C1 velocity continuous, unconditionally stable at any refresh rate, zero oscillation.
    private static func stepCriticallyDampedAxis(
        position: CGFloat,
        velocity: CGFloat,
        target: CGFloat,
        omega: CGFloat,
        dt: CGFloat,
        expFactor: CGFloat
    ) -> (position: CGFloat, velocity: CGFloat) {
        let error = position - target
        let temp = velocity + omega * error
        let nextPosition = target + (error + temp * dt) * expFactor
        let nextVelocity = (velocity - omega * temp * dt) * expFactor
        return (nextPosition, nextVelocity)
    }

    private func desiredPanForFaceCenter(_ center: CGPoint) -> CGPoint {
        // Vision coordinates have bottom-left origin (`x` right, `y` up) in the mirrored visible square.
        // Positive `offset.width` pans the video right (countering a face on the left: `0.5 - x > 0`).
        // Positive `offset.height` pans the video down (countering a face near the top: `y - 0.5 > 0`).
        let rawDx = 0.5 - center.x
        let rawDy = center.y - 0.5
        let dist = hypot(rawDx, rawDy)
        guard dist > config.centerDeadzoneRadius, dist > 0 else {
            return .zero
        }
        let excess = dist - config.centerDeadzoneRadius
        let ceiling = config.maxPanFraction + config.trackingDeadzoneFraction
        guard ceiling > 0 else {
            return .zero
        }
        let linearMag = excess * config.gain
        let saturatedMag = ceiling * CGFloat(tanh(Double(linearMag / ceiling)))
        let scale = saturatedMag / dist
        return CGPoint(x: rawDx * scale, y: rawDy * scale)
    }

    private static func clampedRadial(_ point: CGPoint, maxRadius: CGFloat) -> CGPoint {
        guard maxRadius > 0 else { return .zero }
        let radius = hypot(point.x, point.y)
        guard radius > maxRadius, radius > 0 else { return point }
        let scale = maxRadius / radius
        return CGPoint(x: point.x * scale, y: point.y * scale)
    }
}

/// `@MainActor` bridge held as `@ObservationIgnored` on `CaptureCoordinator` so 12.5 Hz Vision
/// face-center updates drive `VideoPreviewNSView` via `CADisplayLink` without invalidating SwiftUI.
@MainActor
final class EnrollmentPreviewFollowDriver {
    private var controller: EnrollmentPreviewFollowController
    private weak var observerOwner: AnyObject?
    private var onStateChanged: (() -> Void)?

    init(
        configuration: EnrollmentPreviewFollowController.Configuration = .default,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        self.controller = EnrollmentPreviewFollowController(
            configuration: configuration,
            reduceMotion: reduceMotion
        )
    }

    var currentTransform: EnrollmentPreviewFollowTransform {
        controller.currentTransform
    }

    var isSettled: Bool {
        controller.isSettled
    }

    var isReduceMotionEnabled: Bool {
        controller.isReduceMotionEnabled
    }

    func bind(owner: AnyObject, onStateChanged: @escaping () -> Void) {
        self.observerOwner = owner
        self.onStateChanged = onStateChanged
    }

    func unbind(owner: AnyObject) {
        guard observerOwner === owner else { return }
        observerOwner = nil
        onStateChanged = nil
    }

    func markDisplayLinkStarted(at timestamp: TimeInterval = CACurrentMediaTime()) {
        controller.syncIntegrationClock(to: timestamp)
    }

    func reset(at timestamp: TimeInterval = CACurrentMediaTime()) {
        controller.reset(at: timestamp)
        onStateChanged?()
    }

    func setFollowActive(_ active: Bool, animated: Bool, at timestamp: TimeInterval = CACurrentMediaTime()) {
        controller.setActive(active, animated: animated, at: timestamp)
        onStateChanged?()
    }

    func setReduceMotion(_ enabled: Bool, at timestamp: TimeInterval = CACurrentMediaTime()) {
        guard controller.isReduceMotionEnabled != enabled else { return }
        controller.setReduceMotion(enabled, at: timestamp)
        onStateChanged?()
    }

    func updateFaceCenter(_ center: CGPoint?, at timestamp: TimeInterval = CACurrentMediaTime()) {
        let needsAnimation = controller.updateFaceCenter(center, at: timestamp)
        if needsAnimation {
            onStateChanged?()
        }
    }

    @discardableResult
    func advance(to timestamp: TimeInterval = CACurrentMediaTime()) -> EnrollmentPreviewFollowTransform {
        controller.advance(to: timestamp)
    }
}
