// SPDX-License-Identifier: GPL-3.0-only
//
//  CaptureRingAndCheckmarkView.swift
//  RecognizeMe
//
//  Bright, crystal-clear native macOS 27 Liquid Glass capture ring & checkmark stack:
//
//    CaptureOverlayStageView
//      ├── Feather-light constant circular cutout framing veil (tracks `presentation.diameter` 1:1;
//      │     NEVER darkens on face recognition or completion!)
//      ├── AnimatableCaptureRingLayer (`Animatable` on single `RingPresentation: VectorArithmetic`):
//      │     - Uses `.environment(\.colorScheme, .light)` strictly on the optical Liquid Glass layer
//      │       so macOS 27 renders crisp, luminous, crystal-clear transparent glass (NOT Dark Mode smoked gray!).
//      │     - Always hosted inside `GlassEffectContainer` with mutually disjoint geometry masks so
//      │       strictly ONE glass surface covers any pixel at every millisecond (zero stacked-glass darkening,
//      │       zero 4-piece gluing/overlap at start or end!).
//      │     - Unrecognized segments (`fill == 0`): 100% pure transparent `.clear` Liquid Glass.
//      │     - Recognized segments (`fill -> 1`): bright translucent blue `.clear.tint(ringBlue)` Liquid Glass.
//      └── CaptureCheckmarkView: bright translucent blue `.clear.tint` Liquid Glass inside `GlassEffectContainer`
//          with simultaneous stroke trim, blur-dissolve, and opacity animations.
//

import SwiftUI

// MARK: - Unified Synchronized Overlay (Cutout Veil + RingView + CheckmarkView)

struct CaptureOverlayStageView: View {
    let stage: RingStage
    let fillState: RingFillState
    let showCheckmark: Bool
    var cutoutDiameter: CGFloat = CaptureConstants.ringCutoutDiameter
    var isPreviewBlurred: Bool = false
    /// Optional explicit presentation snapshot for deterministic 60 fps verification rendering.
    var presentationOverride: RingPresentation? = nil
    var immediateCheckmarkForSnapshot: Bool = false

    var body: some View {
        let targetPresentation = presentationOverride ?? RingPresentation.target(
            stage: stage,
            fillState: fillState,
            cutoutDiameter: cutoutDiameter
        )
        // Compact checkmark inside the contracted ring.
        let contractedRingDiameter = cutoutDiameter * CGFloat(CaptureConstants.ringContractedDiameterRatio)
        let checkmarkDiameter = contractedRingDiameter * 0.552

        ZStack {
            AnimatableCaptureRingLayer(
                presentation: targetPresentation,
                // Feather-light framing veil while camera is live & sharp; fades cleanly to 0 once
                // all enrollment finishes (`.saved`) and full-preview Gaussian blur begins.
                cutoutDimStrength: isPreviewBlurred ? 0.0 : 0.14
            )
            .animation(
                presentationOverride == nil ? CaptureConstants.ringUnifiedAnimation : nil,
                value: targetPresentation
            )
            .animation(.easeInOut(duration: 0.36), value: isPreviewBlurred)

            CaptureCheckmarkView(
                shouldShow: showCheckmark,
                diameter: checkmarkDiameter,
                strokeColor: CapturePalette.ringBlue,
                immediateForSnapshot: immediateCheckmarkForSnapshot
            )
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Single-Source Animatable Ring & Cutout Layer (`RingView` + `RingPresentation`)

/// Conforms directly to `Animatable` with `RingPresentation: VectorArithmetic` so `diameter`,
/// `lineWidth`, `rotationDegrees`, `segmentGapDegrees`, and all four `fill*` scalars interpolate
/// synchronously from ONE driving value and ONE timing curve on every display frame.
private struct AnimatableCaptureRingLayer: View, Animatable {
    var presentation: RingPresentation
    var cutoutDimStrength: Double

    nonisolated var animatableData: RingPresentation {
        get { presentation }
        set { presentation = newValue }
    }

    /// Tint opacity inside `.clear.tint(...)` under `.light` optical glass.
    private static let maxGlassTintOpacity: Double = 0.88

    var body: some View {
        let d = max(16.0, CGFloat(presentation.diameter))
        let w = max(1.0, CGFloat(presentation.lineWidth))
        let rot = presentation.rotationDegrees
        let pad = max(0.0, presentation.segmentGapDegrees)

        let f0 = max(0.0, min(1.0, presentation.fillTop))
        let f1 = max(0.0, min(1.0, presentation.fillRight))
        let f2 = max(0.0, min(1.0, presentation.fillBottom))
        let f3 = max(0.0, min(1.0, presentation.fillLeft))
        let fills = (f0, f1, f2, f3)
        let minFill = min(min(f0, f1), min(f2, f3))
        let maxFill = max(max(f0, f1), max(f2, f3))
        let avgFill = (f0 + f1 + f2 + f3) * 0.25

        // Partition segments into mutually disjoint subsets so strictly ONE glass layer covers every pixel
        // AND every layer stays inside `GlassEffectContainer` (preventing WindowServer dark backing transitions!):
        //   - When touching/merging (`pad <= 2.75°`) or uniform fill: ONE unified shape (true 360° circle at pad <= 0.02°).
        //   - When segmented with mixed fills:
        //       1) Unrecognized segments (`f <= 0.01`): ONE disjoint `UnifiedRingGlassShape` with pure `.clear`
        //       2) Fully recognized segments (`f >= 0.99`): ONE disjoint `UnifiedRingGlassShape` with `.clear.tint(blue)`
        //       3) Actively blooming segments (`0.01 < f < 0.99`): individual disjoint `.clear.tint(blue * f)`
        let usesUnifiedSingleShape = (pad <= 2.75) || (maxFill - minFill < 0.002)

        ZStack {
            // 1. Subtle constant circular cutout framing veil tracking `presentation.diameter` 1:1.
            //    Single-pass RadialGradient matches the 2 pt feathered circular cutout with zero
            //    offscreen compositingGroup / Gaussian blur / alpha mask overhead per frame.
            if cutoutDimStrength > 0.001 {
                let innerFeatherRadius = max(1.0, d * 0.5)
                let outerFeatherRadius = innerFeatherRadius + 4.0
                RadialGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: Color.black.opacity(cutoutDimStrength), location: 1.0),
                    ],
                    center: .center,
                    startRadius: innerFeatherRadius,
                    endRadius: outerFeatherRadius
                )
                .allowsHitTesting(false)
            }

            // 2. Optical bright Liquid Glass ring on macOS 26+ (`.environment(\.colorScheme, .light)` ensures clear glass
            //    stays crystal-transparent and blue glass stays bright & luminous — never smoky dark gray!).
            //    A single `GlassEffectContainer(spacing: 0)` shares ONE WindowServer backdrop sampling pass
            //    across all disjoint ring segments while keeping clear vs. blue arcs crisply separated.
            //    On macOS < 26.0, falls back to translucent glossy vector ring layers with matching geometry.
            if #available(macOS 26.0, *) {
                liquidGlassRing(
                    diameter: d,
                    lineWidth: w,
                    rotationDegrees: rot,
                    padDegrees: pad,
                    fills: fills,
                    avgFill: avgFill,
                    usesUnifiedSingleShape: usesUnifiedSingleShape
                )
            } else {
                legacyRing(
                    diameter: d,
                    lineWidth: w,
                    rotationDegrees: rot,
                    padDegrees: pad,
                    fills: fills,
                    avgFill: avgFill,
                    usesUnifiedSingleShape: usesUnifiedSingleShape
                )
            }
        }
    }

    private static func fillValue(_ segment: RingSegment, in fills: (Double, Double, Double, Double)) -> Double {
        switch segment {
        case .top: return fills.0
        case .right: return fills.1
        case .bottom: return fills.2
        case .left: return fills.3
        }
    }

    private static func masks(for fills: (Double, Double, Double, Double)) -> (clear: RingSegmentMask, filled: RingSegmentMask) {
        var clear: RingSegmentMask = []
        var filled: RingSegmentMask = []
        if fills.0 <= 0.01 { clear.insert(.top) } else if fills.0 >= 0.99 { filled.insert(.top) }
        if fills.1 <= 0.01 { clear.insert(.right) } else if fills.1 >= 0.99 { filled.insert(.right) }
        if fills.2 <= 0.01 { clear.insert(.bottom) } else if fills.2 >= 0.99 { filled.insert(.bottom) }
        if fills.3 <= 0.01 { clear.insert(.left) } else if fills.3 >= 0.99 { filled.insert(.left) }
        return (clear, filled)
    }

    @available(macOS 26.0, *)
    @ViewBuilder
    private func liquidGlassRing(
        diameter d: CGFloat,
        lineWidth w: CGFloat,
        rotationDegrees rot: Double,
        padDegrees pad: Double,
        fills: (Double, Double, Double, Double),
        avgFill: Double,
        usesUnifiedSingleShape: Bool
    ) -> some View {
        GlassEffectContainer(spacing: 0.0) {
            if usesUnifiedSingleShape {
                let unifiedShape = UnifiedRingGlassShape(
                    rotationDegrees: rot,
                    padDegrees: pad,
                    lineWidth: w,
                    segmentMask: .all
                )
                let tintAlpha = Self.maxGlassTintOpacity * avgFill
                let glassStyle: Glass = tintAlpha > 0.001
                    ? .clear.tint(CapturePalette.ringBlue.opacity(tintAlpha))
                    : .clear

                Color.clear
                    .frame(width: d, height: d)
                    .glassEffect(glassStyle, in: unifiedShape)
                    .shadow(
                        color: Color.black.opacity(0.26 * avgFill),
                        radius: 5.0 * avgFill,
                        x: 0,
                        y: 2.0 * avgFill
                    )
            } else {
                let (clearMask, filledMask) = Self.masks(for: fills)

                ZStack {
                    // Disjoint pure-transparent unrecognized segments.
                    if !clearMask.isEmpty {
                        let clearShape = UnifiedRingGlassShape(
                            rotationDegrees: rot,
                            padDegrees: pad,
                            lineWidth: w,
                            segmentMask: clearMask
                        )
                        Color.clear
                            .frame(width: d, height: d)
                            .glassEffect(.clear, in: clearShape)
                    }

                    // Disjoint fully-recognized blue Liquid Glass segments.
                    if !filledMask.isEmpty {
                        let filledShape = UnifiedRingGlassShape(
                            rotationDegrees: rot,
                            padDegrees: pad,
                            lineWidth: w,
                            segmentMask: filledMask
                        )
                        Color.clear
                            .frame(width: d, height: d)
                            .glassEffect(
                                .clear.tint(CapturePalette.ringBlue.opacity(Self.maxGlassTintOpacity)),
                                in: filledShape
                            )
                            .shadow(color: Color.black.opacity(0.26), radius: 5.0, x: 0, y: 2.0)
                    }

                    // Any segment currently mid-bloom (`0.01 < f < 0.99`): smooth tint transition.
                    ForEach(RingSegment.allCases) { segment in
                        let f = Self.fillValue(segment, in: fills)
                        if f > 0.01 && f < 0.99 {
                            let segArc = StrokedCircleArc(
                                startDegrees: segment.baseStartDegrees + rot + pad,
                                endDegrees: segment.baseEndDegrees + rot - pad,
                                lineWidth: w,
                                lineCap: .round
                            )
                            Color.clear
                                .frame(width: d, height: d)
                                .glassEffect(
                                    .clear.tint(CapturePalette.ringBlue.opacity(Self.maxGlassTintOpacity * f)),
                                    in: segArc
                                )
                                .shadow(color: Color.black.opacity(0.26 * f), radius: 5.0 * f, x: 0, y: 2.0 * f)
                        }
                    }
                }
            }
        }
        .environment(\.colorScheme, .light)
        .frame(width: d + 28.0, height: d + 28.0)
    }

    @ViewBuilder
    private func legacyRing(
        diameter d: CGFloat,
        lineWidth w: CGFloat,
        rotationDegrees rot: Double,
        padDegrees pad: Double,
        fills: (Double, Double, Double, Double),
        avgFill: Double,
        usesUnifiedSingleShape: Bool
    ) -> some View {
        ZStack {
            if usesUnifiedSingleShape {
                let unifiedShape = UnifiedRingGlassShape(
                    rotationDegrees: rot,
                    padDegrees: pad,
                    lineWidth: w,
                    segmentMask: .all
                )
                legacyGlassShape(unifiedShape, diameter: d, fill: avgFill)
            } else {
                let (clearMask, filledMask) = Self.masks(for: fills)

                if !clearMask.isEmpty {
                    let clearShape = UnifiedRingGlassShape(
                        rotationDegrees: rot,
                        padDegrees: pad,
                        lineWidth: w,
                        segmentMask: clearMask
                    )
                    legacyGlassShape(clearShape, diameter: d, fill: 0.0)
                }

                if !filledMask.isEmpty {
                    let filledShape = UnifiedRingGlassShape(
                        rotationDegrees: rot,
                        padDegrees: pad,
                        lineWidth: w,
                        segmentMask: filledMask
                    )
                    legacyGlassShape(filledShape, diameter: d, fill: 1.0)
                }

                ForEach(RingSegment.allCases) { segment in
                    let f = Self.fillValue(segment, in: fills)
                    if f > 0.01 && f < 0.99 {
                        let segArc = StrokedCircleArc(
                            startDegrees: segment.baseStartDegrees + rot + pad,
                            endDegrees: segment.baseEndDegrees + rot - pad,
                            lineWidth: w,
                            lineCap: .round
                        )
                        legacyGlassShape(segArc, diameter: d, fill: f)
                    }
                }
            }
        }
        .frame(width: d + 28.0, height: d + 28.0)
    }

    private func legacyGlassShape<S: Shape>(_ shape: S, diameter d: CGFloat, fill: Double) -> some View {
        let clampedFill = max(0.0, min(1.0, fill))
        let clearOpacity = 0.34 * (1.0 - clampedFill)
        let blueOpacity = 0.90 * clampedFill
        let sheenOpacity = 0.18 + 0.16 * clampedFill

        return ZStack {
            if clearOpacity > 0.001 {
                shape.fill(Color.white.opacity(clearOpacity))
            }
            if blueOpacity > 0.001 {
                shape.fill(CapturePalette.ringBlue.opacity(blueOpacity))
            }
            shape.fill(
                LinearGradient(
                    colors: [Color.white.opacity(sheenOpacity), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            shape.stroke(
                LinearGradient(
                    colors: [Color.white.opacity(0.60), Color.white.opacity(0.20)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.85
            )
        }
        .frame(width: d, height: d)
        .shadow(
            color: Color.black.opacity(0.14 + 0.12 * clampedFill),
            radius: 2.5 + 2.5 * clampedFill,
            x: 0,
            y: 1.0 + 1.0 * clampedFill
        )
    }
}

// MARK: - Unified True-Circle / Boolean-Union Ring Shape & Individual Arc Shape

/// Zero-allocation bitmask over the 4 cardinal `RingSegment`s.
nonisolated struct RingSegmentMask: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    static let top = RingSegmentMask(rawValue: 1 << 0)
    static let right = RingSegmentMask(rawValue: 1 << 1)
    static let bottom = RingSegmentMask(rawValue: 1 << 2)
    static let left = RingSegmentMask(rawValue: 1 << 3)
    static let all: RingSegmentMask = [.top, .right, .bottom, .left]

    func contains(_ segment: RingSegment) -> Bool {
        contains(RingSegmentMask(rawValue: 1 << UInt8(segment.rawValue)))
    }
}

/// Single closed `Shape` passed to `.glassEffect(_:in:)`:
/// - When all 4 segments are active and `padDegrees <= 0.02`: returns ONE true mathematical 360° stroked `Circle`
///   (zero 4-piece gluing, zero overlap, zero seam!).
/// - Otherwise: returns the boolean `Path.union` of the active round-capped 90° arcs.
nonisolated struct UnifiedRingGlassShape: Shape {
    var rotationDegrees: Double
    var padDegrees: Double
    var lineWidth: CGFloat
    var segmentMask: RingSegmentMask = .all

    func path(in rect: CGRect) -> Path {
        let radius = max(1.0, min(rect.width, rect.height) * 0.5 - lineWidth * 0.5)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let strokeStyle = StrokeStyle(lineWidth: lineWidth, lineCap: .round)

        let allFourActive = (segmentMask == .all)

        if padDegrees <= 0.02 && allFourActive {
            let circleRect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2.0,
                height: radius * 2.0
            )
            return Path(ellipseIn: circleRect).strokedPath(strokeStyle)
        }

        // Adjacent round caps only physically intersect when `padDegrees <= halfCapAngle`.
        let halfCap = lineWidth * 0.5
        let halfCapDegrees = (asin(min(1.0, Double(halfCap) / Double(radius))) * 180.0 / .pi) + 0.15
        let requiresUnion = padDegrees <= halfCapDegrees

        // Fast exact analytical union for 4 symmetrical touching round-capped arcs:
        // replaces 3x CPU planar CSG `Path.union()` per frame (60-120 Hz) with O(1) exact circular arcs!
        if requiresUnion && allFourActive {
            return Self.analyticalFourArcUnionPath(
                center: center,
                radius: radius,
                halfCap: halfCap,
                rotationDegrees: rotationDegrees,
                padDegrees: padDegrees
            )
        }

        var combined = Path()
        var hasAny = false
        for segment in RingSegment.allCases where segmentMask.contains(segment) {
            var centerline = Path()
            centerline.addArc(
                center: center,
                radius: radius,
                startAngle: .degrees(segment.baseStartDegrees + rotationDegrees + padDegrees),
                endAngle: .degrees(segment.baseEndDegrees + rotationDegrees - padDegrees),
                clockwise: false
            )
            let stroked = centerline.strokedPath(strokeStyle)
            if !hasAny {
                combined = stroked
                hasAny = true
            } else if requiresUnion {
                combined = combined.union(stroked)
            } else {
                combined.addPath(stroked)
            }
        }
        return combined
    }

    /// Closed-form exact silhouette union of 4 symmetrical 90° round-capped arcs whose adjacent caps overlap.
    private static func analyticalFourArcUnionPath(
        center: CGPoint,
        radius: CGFloat,
        halfCap: CGFloat,
        rotationDegrees: Double,
        padDegrees: Double
    ) -> Path {
        let R = Double(radius)
        let r = Double(halfCap)
        let p = max(0.0, padDegrees) * .pi / 180.0
        let h = R * sin(p)
        guard h < r - 1e-6 else {
            // Caps barely kiss or separate -> disjoint fast path.
            var path = Path()
            let strokeStyle = StrokeStyle(lineWidth: halfCap * 2.0, lineCap: .round)
            for segment in RingSegment.allCases {
                var arc = Path()
                arc.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(segment.baseStartDegrees + rotationDegrees + padDegrees),
                    endAngle: .degrees(segment.baseEndDegrees + rotationDegrees - padDegrees),
                    clockwise: false
                )
                path.addPath(arc.strokedPath(strokeStyle))
            }
            return path
        }

        let offset = sqrt(max(0.0, r * r - h * h))
        let rCosP = R * cos(p)
        let outerPinchR = rCosP + offset
        let innerPinchR = max(0.5, rCosP - offset)
        let outerR = radius + halfCap
        let innerR = max(0.5, radius - halfCap)
        let rotRad = rotationDegrees * .pi / 180.0

        @inline(__always)
        func point(radius dist: Double, angle: Double) -> CGPoint {
            CGPoint(x: center.x + CGFloat(dist * cos(angle)), y: center.y + CGFloat(dist * sin(angle)))
        }

        var path = Path()
        let segments = RingSegment.allCases

        // 1. Outer closed loop (increasing angle = clockwise in y-down SwiftUI space).
        for (idx, seg) in segments.enumerated() {
            let midStart = seg.baseStartDegrees * .pi / 180.0 + rotRad
            let midEnd = seg.baseEndDegrees * .pi / 180.0 + rotRad
            let startAngle = midStart + p
            let endAngle = midEnd - p

            let cStart = point(radius: R, angle: startAngle)
            let cEnd = point(radius: R, angle: endAngle)
            let pOutStart = point(radius: outerPinchR, angle: midStart)
            let pOutEnd = point(radius: outerPinchR, angle: midEnd)

            let startCapBegin = atan2(Double(pOutStart.y - cStart.y), Double(pOutStart.x - cStart.x))
            let endCapFinish = atan2(Double(pOutEnd.y - cEnd.y), Double(pOutEnd.x - cEnd.x))

            if idx == 0 {
                path.move(to: pOutStart)
            }
            path.addArc(
                center: cStart,
                radius: halfCap,
                startAngle: .radians(startCapBegin),
                endAngle: .radians(startAngle),
                clockwise: false
            )
            path.addArc(
                center: center,
                radius: outerR,
                startAngle: .radians(startAngle),
                endAngle: .radians(endAngle),
                clockwise: false
            )
            path.addArc(
                center: cEnd,
                radius: halfCap,
                startAngle: .radians(endAngle),
                endAngle: .radians(endCapFinish),
                clockwise: false
            )
        }
        path.closeSubpath()

        // 2. Inner hole closed loop (reversed winding = decreasing ring angle) so fill cleanly punches the center.
        for (idx, seg) in segments.reversed().enumerated() {
            let midStart = seg.baseStartDegrees * .pi / 180.0 + rotRad
            let midEnd = seg.baseEndDegrees * .pi / 180.0 + rotRad
            let startAngle = midStart + p
            let endAngle = midEnd - p

            let cStart = point(radius: R, angle: startAngle)
            let cEnd = point(radius: R, angle: endAngle)
            let pInStart = point(radius: innerPinchR, angle: midStart)
            let pInEnd = point(radius: innerPinchR, angle: midEnd)

            let endCapBegin = atan2(Double(pInEnd.y - cEnd.y), Double(pInEnd.x - cEnd.x))
            let startCapFinish = atan2(Double(pInStart.y - cStart.y), Double(pInStart.x - cStart.x))

            if idx == 0 {
                path.move(to: pInEnd)
            }
            path.addArc(
                center: cEnd,
                radius: halfCap,
                startAngle: .radians(endCapBegin),
                endAngle: .radians(endAngle + .pi),
                clockwise: false
            )
            path.addArc(
                center: center,
                radius: innerR,
                startAngle: .radians(endAngle),
                endAngle: .radians(startAngle),
                clockwise: true
            )
            path.addArc(
                center: cStart,
                radius: halfCap,
                startAngle: .radians(startAngle + .pi),
                endAngle: .radians(startCapFinish),
                clockwise: false
            )
        }
        path.closeSubpath()

        return path
    }
}

/// Closed stroked-outline `Shape` for a single cardinal arc.
nonisolated struct StrokedCircleArc: Shape {
    var startDegrees: Double
    var endDegrees: Double
    var lineWidth: CGFloat
    var lineCap: CGLineCap = .round

    func path(in rect: CGRect) -> Path {
        let radius = max(1.0, min(rect.width, rect.height) * 0.5 - lineWidth * 0.5)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var centerline = Path()
        centerline.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startDegrees),
            endAngle: .degrees(endDegrees),
            clockwise: false
        )
        return centerline.strokedPath(StrokeStyle(lineWidth: lineWidth, lineCap: lineCap))
    }
}

// MARK: - Liquid Glass Stroked Completion Checkmark

struct CaptureCheckmarkView: View {
    let shouldShow: Bool
    var diameter: CGFloat = 74.0
    var strokeColor: Color = CapturePalette.ringBlue
    var immediateForSnapshot: Bool = false

    @State private var isMounted: Bool = false
    @State private var animatedStrokePercentage: CGFloat = 0.0
    @State private var animatedBlurRadius: CGFloat = 10.0
    @State private var animatedOpacity: Double = 0.0

    var body: some View {
        let trimValue = immediateForSnapshot ? (shouldShow ? 1.0 : 0.0) : animatedStrokePercentage
        let blurValue = immediateForSnapshot ? 0.0 : animatedBlurRadius
        let opacityValue = immediateForSnapshot ? (shouldShow ? 1.0 : 0.0) : animatedOpacity
        let renderCheckmark = immediateForSnapshot ? shouldShow : isMounted

        ZStack {
            // Avoid mounting a hidden Liquid Glass container + 10 pt Gaussian blur over the live
            // video preview during active capture when the completion checkmark is not visible.
            if renderCheckmark {
                AnimatableLiquidGlassCheckmark(
                    diameter: diameter,
                    trimEnd: trimValue,
                    strokeColor: strokeColor
                )
                .blur(radius: blurValue)
                .opacity(opacityValue)
            }
        }
        .onAppear {
            if shouldShow {
                isMounted = true
                applyVisibility(true, animated: !immediateForSnapshot)
            }
        }
        .onChange(of: shouldShow) { _, newValue in
            if newValue {
                isMounted = true
                if immediateForSnapshot {
                    applyVisibility(true, animated: false)
                } else {
                    // Yield one runloop turn so SwiftUI commits the initial (0, blur 10, opacity 0)
                    // insertion state before starting the 3 simultaneous reveal animations.
                    Task { @MainActor in
                        guard shouldShow else { return }
                        applyVisibility(true, animated: true)
                    }
                }
            } else {
                applyVisibility(false, animated: !immediateForSnapshot)
                if immediateForSnapshot {
                    isMounted = false
                } else {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(180))
                        if !shouldShow {
                            isMounted = false
                        }
                    }
                }
            }
        }
    }

    private func applyVisibility(_ visible: Bool, animated: Bool) {
        if !animated {
            animatedStrokePercentage = visible ? 1.0 : 0.0
            animatedBlurRadius = visible ? 0.0 : 10.0
            animatedOpacity = visible ? 1.0 : 0.0
            return
        }

        if visible {
            // Simultaneous stroke draw (`trimEnd`), blur dissolve, and opacity fade-in.
            withAnimation(.easeOut(duration: 0.44)) {
                animatedStrokePercentage = 1.0
            }
            withAnimation(.easeOut(duration: 0.36)) {
                animatedBlurRadius = 0.0
            }
            withAnimation(.easeOut(duration: 0.24)) {
                animatedOpacity = 1.0
            }
        } else {
            withAnimation(.easeIn(duration: 0.16)) {
                animatedOpacity = 0.0
                animatedBlurRadius = 6.0
            }
            animatedStrokePercentage = 0.0
        }
    }
}

/// Evaluates `.glassEffect(.clear.tint(...), in:)` live at every interpolated `(diameter, trimEnd)` frame
/// so shrinking the completed checkmark preserves true native Liquid Glass geometry & refraction until the end.
private struct AnimatableLiquidGlassCheckmark: View, Animatable {
    var diameter: CGFloat
    var trimEnd: CGFloat
    var strokeColor: Color

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(diameter, trimEnd) }
        set {
            diameter = newValue.first
            trimEnd = newValue.second
        }
    }

    var body: some View {
        let clampedDia = max(12.0, diameter)
        let strokeWidth = max(4.5, clampedDia * 0.122)
        let checkmarkShape = StrokedCheckmarkOutlineShape(
            trimEnd: trimEnd,
            lineWidth: strokeWidth
        )

        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                Color.clear
                    .frame(width: clampedDia, height: clampedDia)
                    .glassEffect(
                        .clear.tint(strokeColor.opacity(0.88)),
                        in: checkmarkShape
                    )
            }
            .environment(\.colorScheme, .light)
            .shadow(color: Color.black.opacity(0.26), radius: 5.0, x: 0, y: 2.0)
        } else {
            ZStack {
                checkmarkShape
                    .fill(strokeColor.opacity(0.90))
                checkmarkShape
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.32), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                checkmarkShape
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.58), Color.white.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            }
            .frame(width: clampedDia, height: clampedDia)
            .shadow(color: Color.black.opacity(0.26), radius: 5.0, x: 0, y: 2.0)
        }
    }
}

/// Closed stroked-outline checkmark `Shape` suitable for `.glassEffect(_:in:)`.
private nonisolated struct StrokedCheckmarkOutlineShape: Shape {
    var trimEnd: CGFloat
    var lineWidth: CGFloat

    var animatableData: CGFloat {
        get { trimEnd }
        set { trimEnd = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = max(0.0, min(1.0, trimEnd))
        guard clamped > 0.001 else { return Path() }

        let w = rect.width
        let h = rect.height
        var centerline = Path()
        centerline.move(to: CGPoint(x: rect.minX + w * 0.14, y: rect.minY + h * 0.54))
        centerline.addLine(to: CGPoint(x: rect.minX + w * 0.39, y: rect.minY + h * 0.78))
        centerline.addLine(to: CGPoint(x: rect.minX + w * 0.86, y: rect.minY + h * 0.24))

        let trimmed = centerline.trimmedPath(from: 0.0, to: clamped)
        return trimmed.strokedPath(
            StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
        )
    }
}
