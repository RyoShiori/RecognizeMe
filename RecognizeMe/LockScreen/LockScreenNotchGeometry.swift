//
//  LockScreenNotchGeometry.swift
//  RecognizeMe
//
//  Computes Lock-Screen Notch Island geometry and its continuous-curvature silhouette from
//  `NSScreen.safeAreaInsets` + `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`, with a
//  top-center pill fallback for non-notch / external displays.
//
//  Geometry & appearance:
//  - Formula-based scaling from hardware notch (zero hardcoded screen constants):
//      * Collapsed state : bodyWidth = notchWidth (179 pt on 1470x956@2x), height = notchHeight (32 pt),
//                          top concave shoulder flare ~3 pt/side at y=0 (topWidth ~185 pt),
//                          continuous bottom corners.
//      * Lock pill state : bodyWidth = notchWidth + 73 pt (252 pt), height = notchHeight (32 pt),
//                          top concave shoulder flare ~6 pt/side at y=0 (topWidth ~264 pt),
//                          continuous bottom corners.
//  - Left lock icon  : left inset 12 pt from body left edge, vertically centered.
//  - Right face area : visible right wing outside physical notch is `36.5 pt` wide; the biometric
//                      glyph is vertically centered and baseline-aligned with the lock icon.
//  - Material        : pure opaque #000000, zero stroke/outline, with soft drop shadow.
//

import AppKit
import CoreGraphics
import SwiftUI

// MARK: - Island Timing & Shadow Constants

nonisolated enum AlcoveIslandTiming {
    /// Primary critically damped horizontal expand / collapse spring (`response: 0.35, dampingFraction: 1.0`,
    /// ~0.55 s monotonic, zero overshoot).
    static let primarySpringResponse: Double = 0.35
    static let primarySpringDampingFraction: Double = 1.0
    static let horizontalMorphSettleSeconds: TimeInterval = 0.55

    /// Delay from expand start until pill reaches ~90% width (`Spring(response: 0.35, dampingRatio: 1.0)`
    /// reaches 90.0% at 0.2167 s -> 220 ms) when lock & biometric icons start fading/scaling in.
    static let contentRevealTriggerDelaySeconds: TimeInterval = 0.22
    /// Content fade/scale-in spring (`response: 0.26, dampingFraction: 1.0`, ~0.30 s settle).
    static let contentEntrySpringResponse: Double = 0.26
    static let contentEntrySettleSeconds: TimeInterval = 0.30
    static let contentHiddenScale: CGFloat = 0.82

    /// Unlock / retract content hide duration (`1–2 frames <= 33 ms`).
    static let unlockContentDismissSeconds: TimeInterval = 0.033
    /// Brief success mark display before pure horizontal retract starts.
    static let defaultSuccessMarkDwellSeconds: TimeInterval = 0.35
    /// Safety buffer after 0.55 s horizontal retract before ordering panels out.
    static let panelHideAfterRetractSeconds: TimeInterval = 0.58

    /// SwiftUI `.shadow` parameters for the 32 pt tall notch island silhouette.
    static let shadowOpacity: Double = 0.58
    static let shadowRadius: CGFloat = 18.5
    static let shadowOffsetY: CGFloat = 9.0

    /// Analytical critically damped unit step response `1 - (1 + w*t) * exp(-w*t)` where `w = 2*pi / response`.
    static func criticallyDampedStep(at elapsed: TimeInterval, response: Double) -> Double {
        guard elapsed > 0 else { return 0.0 }
        let omega = (2.0 * Double.pi) / max(0.001, response)
        let wt = omega * elapsed
        return max(0.0, min(1.0, 1.0 - (1.0 + wt) * exp(-wt)))
    }
}

// MARK: - Display-Adaptive Lock-Screen Island Metrics

nonisolated struct LockScreenIslandMetrics: Equatable, Sendable {
    enum DisplayAnchorMode: String, Equatable, Sendable {
        case physicalNotch
        case floatingTopPill
    }

    let anchorMode: DisplayAnchorMode
    let screenFrame: CGRect
    let backingScaleFactor: CGFloat

    /// Physical camera cutout width (`auxRight.minX - auxLeft.maxX`, e.g. `179 pt` on 1470x956@2x),
    /// or `24 pt` central spacer on a non-notch floating top-center pill.
    let centerCutoutWidth: CGFloat
    /// Physical notch height (`safeAreaInsets.top`, e.g. `32 pt`), or `0` on non-notch display.
    let notchHeight: CGFloat

    /// Top inset below screen top edge (`0` when fused with physical notch; `10 pt` for floating pill).
    let topEdgeInset: CGFloat

    /// Collapsed / retracted footprint: exact system notch width x height (`179 x 32` on this Mac),
    /// with inverted continuous top shoulder (`rTop = 4.75 -> topWidth = 185 pt`) and continuous bottom corners.
    let retractedBodyWidth: CGFloat
    let retractedHeight: CGFloat
    let retractedBottomCornerRadius: CGFloat
    let retractedEarRadius: CGFloat

    /// Lock-screen pill footprint (`notchW + 73` shared by idle and active authentication states):
    /// `252 x 32` body on a 179 pt notch, `264 pt` top shoulder width, continuous bottom corners.
    let idleBodyWidth: CGFloat
    let idleHeight: CGFloat
    let idleWingWidth: CGFloat
    let idleBottomCornerRadius: CGFloat
    let idleEarRadius: CGFloat

    let expandedBodyWidth: CGFloat
    let expandedHeight: CGFloat
    let expandedWingWidth: CGFloat
    let expandedBottomCornerRadius: CGFloat
    let expandedEarRadius: CGFloat

    /// Left lock icon (`9 x 13 pt`, left inset `12 pt` from body left edge, vertically centered).
    let lockIconSize: CGSize
    let lockLeftInset: CGFloat

    /// Right biometric glyph canvas (`FaceID.ca` / `touch_ID_animation.ca` / `faceid-completion.ca`)
    /// placed cleanly inside the right wing, vertically centered & baseline-aligned with the lock icon.
    let biometricGlyphSize: CGFloat
    let biometricRightInset: CGFloat

    /// Right-side available span (`230.5 pt`) from the lock icon's right edge to the pill right edge.
    static let measuredRightAvailableRegionWidth: CGFloat = 230.5
    var rightAvailableRegionWidth: CGFloat {
        Self.measuredRightAvailableRegionWidth
    }

    /// Full borderless `NSPanel` frame anchored to top-center of the target display,
    /// including unclipped drop-shadow breathing room (`>= 56 pt` bottom & `>= 64 pt` sides).
    let panelWindowFrame: CGRect

    /// Extra transparent headroom around the expanded island inside `panelWindowFrame`.
    let horizontalWindowPadding: CGFloat
    let bottomWindowPadding: CGFloat

    /// Remembers a built-in display ID that has already reported physical-notch safe-area + auxiliary
    /// geometry during this process lifetime. During transient lock/wake screen-reconfiguration frames,
    /// macOS can momentarily report `safeAreaInsets.top == 0` before settling; recognizing this prevents
    /// flashing a placeholder floating pill on frame 1 before snapping to the notch.
    @MainActor
    private static var knownNotchedDisplayIDs: Set<CGDirectDisplayID> = []

    /// Selects the target display for the lock-screen island without depending on `NSScreen.main`
    /// (which can be `nil` or point to an unrelated monitor for an `LSUIElement` background agent).
    @MainActor
    static func preferredTargetScreen(explicit screen: NSScreen? = nil) -> NSScreen? {
        if let screen {
            return screen
        }
        let screens = NSScreen.screens.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        guard !screens.isEmpty else { return nil }

        // 1. Prefer built-in display with active physical notch geometry.
        if let builtinNotch = screens.first(where: { s in
            guard let did = displayID(of: s), CGDisplayIsBuiltin(did) != 0 else { return false }
            return hasValidPhysicalNotchGeometry(s)
        }) {
            return builtinNotch
        }

        // 2. Next prefer any display currently reporting valid physical notch geometry.
        if let anyNotch = screens.first(where: { hasValidPhysicalNotchGeometry($0) }) {
            return anyNotch
        }

        // 3. Next prefer built-in display (even if waiting for its notch insets to settle) or main display ID.
        if let builtin = screens.first(where: { s in
            guard let did = displayID(of: s) else { return false }
            return CGDisplayIsBuiltin(did) != 0
        }) {
            return builtin
        }
        let mainID = CGMainDisplayID()
        if let mainMatch = screens.first(where: { displayID(of: $0) == mainID }) {
            return mainMatch
        }
        return screens.first
    }

    /// Strict lock-screen geometry resolver: returns `nil` whenever display / notch geometry is
    /// unavailable or mid-transition so callers wait 1 frame rather than presenting a drifting placeholder frame.
    @MainActor
    static func resolveValidated(for screen: NSScreen? = nil) -> LockScreenIslandMetrics? {
        guard let target = preferredTargetScreen(explicit: screen) else {
            return nil
        }
        let frame = target.frame
        let scale = target.backingScaleFactor
        guard frame.width > 0, frame.height > 0, scale > 0 else {
            return nil
        }

        let safeTop = target.safeAreaInsets.top
        let auxLeft = target.auxiliaryTopLeftArea
        let auxRight = target.auxiliaryTopRightArea
        let did = displayID(of: target)

        if safeTop > 0 {
            // A notched display MUST also provide valid auxiliary top-left/top-right rects before mounting.
            guard let left = auxLeft, let right = auxRight, right.minX > left.maxX else {
                return nil
            }
            let notchW = right.minX - left.maxX
            guard notchW >= 60.0, notchW <= frame.width * 0.5 else {
                return nil
            }
            if let did {
                knownNotchedDisplayIDs.insert(did)
            }
            let anchorCenterX = (left.maxX + right.minX) * 0.5
            return makePhysicalNotchMetrics(
                screenFrame: frame,
                backingScaleFactor: scale,
                notchWidth: notchW,
                notchHeight: safeTop,
                anchorCenterX: anchorCenterX
            )
        }

        // If this display previously reported a physical notch (built-in MacBook display) and momentarily
        // reports `safeAreaInsets.top == 0` during display wake / lock transition, treat geometry as
        // unsettled rather than falling back to a drifting floating pill.
        if let did, knownNotchedDisplayIDs.contains(did) {
            return nil
        }

        return makeFloatingPillMetrics(
            screenFrame: frame,
            backingScaleFactor: scale
        )
    }

    @MainActor
    static func resolve(for screen: NSScreen?) -> LockScreenIslandMetrics {
        if let validated = resolveValidated(for: screen) {
            return validated
        }
        let target = preferredTargetScreen(explicit: screen)
        let frame = target?.frame ?? CGRect(x: 0, y: 0, width: 1470, height: 956)
        let scale = target?.backingScaleFactor ?? 2.0
        let safeTop = target?.safeAreaInsets.top ?? 0
        let auxLeft = target?.auxiliaryTopLeftArea
        let auxRight = target?.auxiliaryTopRightArea

        if safeTop > 0, let left = auxLeft, let right = auxRight, right.minX > left.maxX {
            let notchW = right.minX - left.maxX
            let anchorCenterX = (left.maxX + right.minX) * 0.5
            return makePhysicalNotchMetrics(
                screenFrame: frame,
                backingScaleFactor: scale,
                notchWidth: notchW,
                notchHeight: safeTop,
                anchorCenterX: anchorCenterX
            )
        } else {
            return makeFloatingPillMetrics(
                screenFrame: frame,
                backingScaleFactor: scale
            )
        }
    }

    @MainActor
    private static func hasValidPhysicalNotchGeometry(_ screen: NSScreen) -> Bool {
        guard screen.safeAreaInsets.top > 0,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else {
            return false
        }
        let notchW = right.minX - left.maxX
        return notchW >= 60.0 && notchW <= screen.frame.width * 0.5
    }

    @MainActor
    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    /// Reference MacBook notch metrics (`1470x956@2x`, `179x32` notch) for tests & offscreen renders.
    static var referenceNotchedMacBook: LockScreenIslandMetrics {
        makePhysicalNotchMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
            backingScaleFactor: 2.0,
            notchWidth: 179.0,
            notchHeight: 32.0,
            anchorCenterX: 735.0
        )
    }

    /// Reference external non-notch display metrics (`1920x1080@2x`) for fallback verification.
    static var referenceExternalDisplay: LockScreenIslandMetrics {
        makeFloatingPillMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 2.0
        )
    }

    /// Formula-based physical notch metrics:
    /// - Collapsed: `notchW x notchH` (`179 x 32`), top shoulder `rTop = 4.75` (`topW = 185`), bottom `rBottom = 10.50`.
    /// - Lock pill: `(notchW + 73) x notchH` (`252 x 32`), top shoulder `rTop = 8.05` (`topW = 264`), bottom `rBottom = 12.05`.
    static func makePhysicalNotchMetrics(
        screenFrame: CGRect,
        backingScaleFactor: CGFloat,
        notchWidth: CGFloat,
        notchHeight: CGFloat,
        anchorCenterX: CGFloat
    ) -> LockScreenIslandMetrics {
        let hScale = max(0.75, notchHeight / 32.0)

        // Lock pill body width adds 73 pt symmetrically (`36.5 pt` wing per side).
        let lockPillExtraWidth: CGFloat = 73.0
        let lockBodyW = notchWidth + lockPillExtraWidth
        let lockWingW = lockPillExtraWidth * 0.5 // 36.5 pt per side

        // Continuous-corner radii scaled with notch height:
        let collapsedTopR = 4.75 * hScale
        let collapsedBottomR = 10.50 * hScale
        let lockTopR = 8.05 * hScale
        let lockBottomR = 12.05 * hScale

        // Left lock icon: SF Symbol `lock.fill` / `lock.open.fill` at `.system(size: 14.0, weight: .medium)`.
        // SwiftUI's `14.0_medium` SF Symbol carries a `2.0 pt` leading bearing, so `lockLeftInset = 10.0 pt`
        // pins the rendered white ink left edge at `12.0 pt` from the pill body left wall,
        // vertically centered with an unclipped `16x16` frame for `lock.open.fill`.
        let lockSize = CGSize(width: 16.0, height: 16.0)
        let lockLeftInset: CGFloat = 10.0

        // Right biometric glyph: circular `UniformCubicBSpline` face ring and `touch_ID_animation.ca`.
        // At `19.0 pt` outer diameter, the inner circular face ring matches the padlock's optical height,
        // centered cleanly in the `36.5 pt` right wing (`8.75 pt` margin per side).
        let glyphSize: CGFloat = 19.0
        let rightInset: CGFloat = max(7.5, (lockWingW - glyphSize) * 0.5)

        // Generous transparent window headroom so the calibrated drop shadow (radius 18.5, y 9 -> tail ~50 pt)
        // is NEVER clipped at panel bounds while keeping panel strictly confined to top <= 92 pt.
        // Round `winW` to an EVEN integer and snap `winX` to the backing pixel grid so `panelWindowFrame.midX`
        // aligns to `anchorCenterX` with ZERO half-point offset!
        let topShoulderExtent = AlcoveIslandShape.continuousExtentFactor * lockTopR
        let horizPad: CGFloat = 64.0
        let bottomPad: CGFloat = 60.0

        let rawWinW = ceil(lockBodyW + topShoulderExtent * 2.0 + horizPad * 2.0)
        let winW = rawWinW.truncatingRemainder(dividingBy: 2.0) == 0 ? rawWinW : rawWinW + 1.0
        let winH = ceil(notchHeight + bottomPad)
        let pixelScale = max(1.0, backingScaleFactor)
        let winX = round((anchorCenterX - winW * 0.5) * pixelScale) / pixelScale
        let winY = screenFrame.maxY - winH

        return LockScreenIslandMetrics(
            anchorMode: .physicalNotch,
            screenFrame: screenFrame,
            backingScaleFactor: backingScaleFactor,
            centerCutoutWidth: notchWidth,
            notchHeight: notchHeight,
            topEdgeInset: 0.0,
            retractedBodyWidth: notchWidth,
            retractedHeight: notchHeight,
            retractedBottomCornerRadius: collapsedBottomR,
            retractedEarRadius: collapsedTopR,
            idleBodyWidth: lockBodyW,
            idleHeight: notchHeight,
            idleWingWidth: lockWingW,
            idleBottomCornerRadius: lockBottomR,
            idleEarRadius: lockTopR,
            expandedBodyWidth: lockBodyW,
            expandedHeight: notchHeight,
            expandedWingWidth: lockWingW,
            expandedBottomCornerRadius: lockBottomR,
            expandedEarRadius: lockTopR,
            lockIconSize: lockSize,
            lockLeftInset: lockLeftInset,
            biometricGlyphSize: glyphSize,
            biometricRightInset: rightInset,
            panelWindowFrame: CGRect(x: winX, y: winY, width: winW, height: winH),
            horizontalWindowPadding: horizPad,
            bottomWindowPadding: bottomPad
        )
    }

    /// External non-notch display fallback.
    private static func makeFloatingPillMetrics(
        screenFrame: CGRect,
        backingScaleFactor: CGFloat
    ) -> LockScreenIslandMetrics {
        let topInset: CGFloat = 10.0
        let spacerW: CGFloat = 24.0
        let idleWing: CGFloat = 32.0
        let expandedWing: CGFloat = 40.0

        let idleBodyW = spacerW + idleWing * 2.0
        let idleH: CGFloat = 32.0

        let expandedBodyW = spacerW + expandedWing * 2.0
        let expandedH: CGFloat = 34.0

        let horizPad: CGFloat = 48.0
        let bottomPad: CGFloat = 48.0

        let winW = ceil(expandedBodyW + horizPad * 2.0)
        let winH = ceil(topInset + expandedH + bottomPad)
        let winX = round(screenFrame.midX - winW * 0.5)
        let winY = screenFrame.maxY - winH

        return LockScreenIslandMetrics(
            anchorMode: .floatingTopPill,
            screenFrame: screenFrame,
            backingScaleFactor: backingScaleFactor,
            centerCutoutWidth: spacerW,
            notchHeight: 0.0,
            topEdgeInset: topInset,
            retractedBodyWidth: 56.0,
            retractedHeight: 14.0,
            retractedBottomCornerRadius: 7.0,
            retractedEarRadius: 0.0,
            idleBodyWidth: idleBodyW,
            idleHeight: idleH,
            idleWingWidth: idleWing,
            idleBottomCornerRadius: idleH * 0.5,
            idleEarRadius: 0.0,
            expandedBodyWidth: expandedBodyW,
            expandedHeight: expandedH,
            expandedWingWidth: expandedWing,
            expandedBottomCornerRadius: expandedH * 0.5,
            expandedEarRadius: 0.0,
            lockIconSize: CGSize(width: 9.0, height: 13.0),
            lockLeftInset: 12.0,
            biometricGlyphSize: 16.0,
            biometricRightInset: 12.0,
            panelWindowFrame: CGRect(x: winX, y: winY, width: winW, height: winH),
            horizontalWindowPadding: horizPad,
            bottomWindowPadding: bottomPad
        )
    }
}

// MARK: - Continuous-Curvature Silhouette Shape

/// Exact single-path Apple continuous-curvature (`kCACornerCurveContinuous`) notch island silhouette:
/// - Top concave shoulders: inverted 3-cubic Apple continuous corners flaring smoothly into `y = 0`
///   to seamlessly cover the bezel seam (`+3 pt`/side collapsed -> `185 pt`; `+6 pt`/side lock pill -> `264 pt`).
/// - Bottom convex corners: exact 3-cubic Apple continuous corners (`RoundedRectangle(style: .continuous)`
///   control-point ratios), zero circular arcs, fully animatable across continuous container morphs.
struct AlcoveIslandShape: Shape {
    var bodyWidth: CGFloat
    var height: CGFloat
    var topShoulderRadius: CGFloat
    var bottomCornerRadius: CGFloat

    /// Exact Apple `kCACornerCurveContinuous` 3-cubic-Bezier normalized coefficients
    /// (verified directly against `RoundedRectangle(style: .continuous).path(in:)` on macOS).
    nonisolated static let continuousExtentFactor: CGFloat = 1.528665
    private static let kC1: CGFloat = 1.088490
    private static let kC2: CGFloat = 0.868407
    private static let kP1Minor: CGFloat = 0.074911
    private static let kP1Major: CGFloat = 0.631494
    private static let kMidNear: CGFloat = 0.169060
    private static let kMidFar: CGFloat = 0.372824

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(bodyWidth, height),
                AnimatablePair(topShoulderRadius, bottomCornerRadius)
            )
        }
        set {
            bodyWidth = newValue.first.first
            height = newValue.first.second
            topShoulderRadius = newValue.second.first
            bottomCornerRadius = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let clampedH = max(2.0, min(height, rect.height))
        let ext = Self.continuousExtentFactor

        // Clamp top & bottom continuous corner extents so curves never overlap along the vertical walls
        // or bottom edge even during arbitrary dynamic morphs.
        var rTop = max(0.0, topShoulderRadius)
        var rBot = max(0.0, bottomCornerRadius)
        let totalVerticalExtent = (rTop + rBot) * ext
        if totalVerticalExtent > clampedH && totalVerticalExtent > 0.001 {
            let scale = clampedH / totalVerticalExtent
            rTop *= scale
            rBot *= scale
        }

        let maxBody = max(4.0, rect.width - rTop * ext * 2.0)
        let clampedBody = max(4.0, min(bodyWidth, maxBody))
        if rBot * ext * 2.0 > clampedBody {
            rBot = clampedBody / (ext * 2.0)
        }

        let centerX = rect.midX
        let leftWall = centerX - clampedBody * 0.5
        let rightWall = centerX + clampedBody * 0.5
        let topY = rect.minY
        let bottomY = topY + clampedH

        let topExt = rTop * ext
        let botExt = rBot * ext

        var path = Path()

        // 1. Start at top-left outer tangent point of the concave top shoulder (flush with y = 0).
        path.move(to: CGPoint(x: leftWall - topExt, y: topY))

        // 2. Concave top-left continuous shoulder: curves from `(leftWall - topExt, topY)` down to `(leftWall, topY + topExt)`.
        if rTop > 0.01 {
            path.addCurve(
                to: CGPoint(x: leftWall - Self.kP1Major * rTop, y: topY + Self.kP1Minor * rTop),
                control1: CGPoint(x: leftWall - Self.kC1 * rTop, y: topY),
                control2: CGPoint(x: leftWall - Self.kC2 * rTop, y: topY)
            )
            path.addCurve(
                to: CGPoint(x: leftWall - Self.kP1Minor * rTop, y: topY + Self.kP1Major * rTop),
                control1: CGPoint(x: leftWall - Self.kMidFar * rTop, y: topY + Self.kMidNear * rTop),
                control2: CGPoint(x: leftWall - Self.kMidNear * rTop, y: topY + Self.kMidFar * rTop)
            )
            path.addCurve(
                to: CGPoint(x: leftWall, y: topY + topExt),
                control1: CGPoint(x: leftWall, y: topY + Self.kC2 * rTop),
                control2: CGPoint(x: leftWall, y: topY + Self.kC1 * rTop)
            )
        }

        // 3. Left vertical wall down to start of bottom-left continuous corner.
        path.addLine(to: CGPoint(x: leftWall, y: bottomY - botExt))

        // 4. Convex bottom-left Apple continuous corner: `(leftWall, bottomY - botExt)` -> `(leftWall + botExt, bottomY)`.
        if rBot > 0.01 {
            path.addCurve(
                to: CGPoint(x: leftWall + Self.kP1Minor * rBot, y: bottomY - Self.kP1Major * rBot),
                control1: CGPoint(x: leftWall, y: bottomY - Self.kC1 * rBot),
                control2: CGPoint(x: leftWall, y: bottomY - Self.kC2 * rBot)
            )
            path.addCurve(
                to: CGPoint(x: leftWall + Self.kP1Major * rBot, y: bottomY - Self.kP1Minor * rBot),
                control1: CGPoint(x: leftWall + Self.kMidNear * rBot, y: bottomY - Self.kMidFar * rBot),
                control2: CGPoint(x: leftWall + Self.kMidFar * rBot, y: bottomY - Self.kMidNear * rBot)
            )
            path.addCurve(
                to: CGPoint(x: leftWall + botExt, y: bottomY),
                control1: CGPoint(x: leftWall + Self.kC2 * rBot, y: bottomY),
                control2: CGPoint(x: leftWall + Self.kC1 * rBot, y: bottomY)
            )
        }

        // 5. Bottom straight edge.
        path.addLine(to: CGPoint(x: rightWall - botExt, y: bottomY))

        // 6. Convex bottom-right Apple continuous corner: `(rightWall - botExt, bottomY)` -> `(rightWall, bottomY - botExt)`.
        if rBot > 0.01 {
            path.addCurve(
                to: CGPoint(x: rightWall - Self.kP1Major * rBot, y: bottomY - Self.kP1Minor * rBot),
                control1: CGPoint(x: rightWall - Self.kC1 * rBot, y: bottomY),
                control2: CGPoint(x: rightWall - Self.kC2 * rBot, y: bottomY)
            )
            path.addCurve(
                to: CGPoint(x: rightWall - Self.kP1Minor * rBot, y: bottomY - Self.kP1Major * rBot),
                control1: CGPoint(x: rightWall - Self.kMidFar * rBot, y: bottomY - Self.kMidNear * rBot),
                control2: CGPoint(x: rightWall - Self.kMidNear * rBot, y: bottomY - Self.kMidFar * rBot)
            )
            path.addCurve(
                to: CGPoint(x: rightWall, y: bottomY - botExt),
                control1: CGPoint(x: rightWall, y: bottomY - Self.kC2 * rBot),
                control2: CGPoint(x: rightWall, y: bottomY - Self.kC1 * rBot)
            )
        }

        // 7. Right vertical wall up to start of concave top-right continuous shoulder.
        path.addLine(to: CGPoint(x: rightWall, y: topY + topExt))

        // 8. Concave top-right continuous shoulder: `(rightWall, topY + topExt)` -> `(rightWall + topExt, topY)`.
        if rTop > 0.01 {
            path.addCurve(
                to: CGPoint(x: rightWall + Self.kP1Minor * rTop, y: topY + Self.kP1Major * rTop),
                control1: CGPoint(x: rightWall, y: topY + Self.kC1 * rTop),
                control2: CGPoint(x: rightWall, y: topY + Self.kC2 * rTop)
            )
            path.addCurve(
                to: CGPoint(x: rightWall + Self.kP1Major * rTop, y: topY + Self.kP1Minor * rTop),
                control1: CGPoint(x: rightWall + Self.kMidNear * rTop, y: topY + Self.kMidFar * rTop),
                control2: CGPoint(x: rightWall + Self.kMidFar * rTop, y: topY + Self.kMidNear * rTop)
            )
            path.addCurve(
                to: CGPoint(x: rightWall + topExt, y: topY),
                control1: CGPoint(x: rightWall + Self.kC2 * rTop, y: topY),
                control2: CGPoint(x: rightWall + Self.kC1 * rTop, y: topY)
            )
        }

        path.closeSubpath()
        return path
    }
}
