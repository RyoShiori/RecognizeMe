// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceGlyphView.swift
//  RecognizeMe
//
//  Reusable SwiftUI Face Recognition glyph component for tutorial pages and compact Notch indicators.
//  Circular rings and outer guide arcs are evaluated via `UniformCubicBSpline`;
//  facial features use cubic Bezier paths from `FaceGlyphGeometry`.
//

import SwiftUI

/// Cardinal outer guide arc positions around the face glyph.
enum FaceGlyphCardinal: CaseIterable, Hashable, Sendable {
    case top
    case left
    case bottom
    case right

    /// Maps each cardinal direction to the matching `UniformCubicBSpline.Quadrant`
    /// after applying `FaceGlyphGeometry.guideRotationRadians` (`+45°` CCW in math space):
    /// - `q0` (`0°...90°`) + `45°` -> `45°...135°` (top)
    /// - `q1` (`90°...180°`) + `45°` -> `135°...225°` (left)
    /// - `q2` (`-180°...-90°`) + `45°` -> `-135°...-45°` (bottom)
    /// - `q3` (`-90°...0°`) + `45°` -> `-45°...45°` (right)
    var splineQuadrant: UniformCubicBSpline.Quadrant {
        switch self {
        case .top: return .q0
        case .left: return .q1
        case .bottom: return .q2
        case .right: return .q3
        }
    }
}

/// Extensible presentation state for `FaceGlyphView`.
struct FaceGlyphState: Equatable, Sendable {
    /// Highlighted or captured outer cardinal guide arcs (empty in Welcome resting state).
    var highlightedCardinals: Set<FaceGlyphCardinal> = []

    /// Whether the 4 outer cardinal guide arcs are visible (true on tutorial pages; optional in Notch).
    var showsOuterGuides: Bool = true

    /// Per-state radial scale multiplier for the B-spline ring.
    var splineStateScale: Double = UniformCubicBSpline.restingStateScale

    /// Optional parallax offset of facial features in `1088`-canvas units.
    var eyesMouthOffset: CGSize = .zero
    var noseOffset: CGSize = .zero

    /// Welcome page resting state.
    static let welcomeResting = FaceGlyphState(
        highlightedCardinals: [],
        showsOuterGuides: true,
        splineStateScale: UniformCubicBSpline.restingStateScale
    )

    /// Compact resting state for Notch UI reuse.
    static func notch(showsOuterGuides: Bool = false) -> FaceGlyphState {
        FaceGlyphState(
            highlightedCardinals: [],
            showsOuterGuides: showsOuterGuides,
            splineStateScale: UniformCubicBSpline.restingStateScale
        )
    }
}

/// Sizing behavior for `FaceGlyphView`.
enum FaceGlyphSizing: Equatable, Sendable {
    /// Matches the tutorial icon container (`layerScale = (height / 175) * 0.4` with vertical `centerOffsetY`).
    case tutorialContainer(height: CGFloat)

    /// Fits the full outer glyph inside a centered square of `diameter` points.
    case fitSquare(diameter: CGFloat)
}

/// Reusable vector Face Recognition glyph view.
struct FaceGlyphView: View {
    var state: FaceGlyphState = .welcomeResting
    var sizing: FaceGlyphSizing = .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight)
    var tintColor: Color? = nil

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let resolvedTint = tintColor ?? defaultTintColor

        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, size in
            let metrics = renderMetrics(for: size)
            drawGlyph(in: &context, metrics: metrics, tint: resolvedTint)
        }
        .modifier(GlyphFrameModifier(sizing: sizing))
        .accessibilityHidden(true)
    }

    // MARK: - Tinting

    private var defaultTintColor: Color {
        #if os(macOS)
        isEnabled ? Color(nsColor: .labelColor) : Color(nsColor: .tertiaryLabelColor)
        #else
        isEnabled ? Color(uiColor: .label) : Color(uiColor: .tertiaryLabel)
        #endif
    }

    // MARK: - Metrics & Rendering

    private struct RenderMetrics {
        let faceCenter: CGPoint
        let canvasScale: Double
    }

    private func renderMetrics(for size: CGSize) -> RenderMetrics {
        switch sizing {
        case .tutorialContainer(let height):
            let h = Double(height)
            let scale = FaceGlyphGeometry.tutorialLayerScale(containerHeight: h)
            let offsetY = FaceGlyphGeometry.tutorialGlyphCenterOffsetY(containerHeight: h)
            return RenderMetrics(
                faceCenter: CGPoint(x: size.width / 2.0, y: size.height / 2.0 + offsetY),
                canvasScale: scale
            )

        case .fitSquare(let diameter):
            let refDiameter = state.showsOuterGuides
                ? FaceGlyphGeometry.totalOuterVisualDiameter
                : (FaceGlyphGeometry.innerRingCenterlineDiameter + FaceGlyphGeometry.innerRingStrokeWidth)
            let scale = Double(diameter) / refDiameter
            return RenderMetrics(
                faceCenter: CGPoint(x: size.width / 2.0, y: size.height / 2.0),
                canvasScale: scale
            )
        }
    }

    private func drawGlyph(in context: inout GraphicsContext, metrics: RenderMetrics, tint: Color) {
        let s = metrics.canvasScale
        let center = metrics.faceCenter

        // 1. Inner face circular outline.
        let innerCenter = CGPoint(
            x: center.x + FaceGlyphGeometry.innerRingOffset.x * s,
            y: center.y - FaceGlyphGeometry.innerRingOffset.y * s
        )
        let innerRing = UniformCubicBSpline.closedRingPath(
            center: innerCenter,
            diameter: FaceGlyphGeometry.innerRingCenterlineDiameter * s,
            stateScale: state.splineStateScale
        )
        context.stroke(
            innerRing,
            with: .color(tint),
            style: StrokeStyle(
                lineWidth: FaceGlyphGeometry.innerRingStrokeWidth * s,
                lineCap: .round,
                lineJoin: .round
            )
        )

        // 2. Facial features.
        let leftEye = FaceGlyphGeometry.leftEyePath(
            faceCenter: center,
            scale: s,
            featureOffset: state.eyesMouthOffset
        )
        let rightEye = FaceGlyphGeometry.rightEyePath(
            faceCenter: center,
            scale: s,
            featureOffset: state.eyesMouthOffset
        )
        let mouth = FaceGlyphGeometry.mouthPath(
            faceCenter: center,
            scale: s,
            featureOffset: state.eyesMouthOffset
        )
        let nose = FaceGlyphGeometry.nosePath(
            faceCenter: center,
            scale: s,
            featureOffset: state.noseOffset
        )

        context.fill(leftEye, with: .color(tint))
        context.fill(rightEye, with: .color(tint))
        context.fill(mouth, with: .color(tint))
        context.fill(nose, with: .color(tint))

        // 3. Four outer cardinal guide arcs, rotated +45° and trimmed to [0.15, 0.85] (resting) or [0.10, 0.90] (highlighted).
        if state.showsOuterGuides {
            let guidesCenter = CGPoint(
                x: center.x + FaceGlyphGeometry.outerArcsOffset.x * s,
                y: center.y - FaceGlyphGeometry.outerArcsOffset.y * s
            )
            let guideDiameter = FaceGlyphGeometry.outerArcsCenterlineDiameter * s

            for cardinal in FaceGlyphCardinal.allCases {
                let isHighlighted = state.highlightedCardinals.contains(cardinal)
                let trim = isHighlighted
                    ? FaceGlyphGeometry.outerArcsActiveTrim
                    : FaceGlyphGeometry.outerArcsRestingTrim
                let strokeWidth = (isHighlighted
                    ? FaceGlyphGeometry.outerArcsActiveStrokeWidth
                    : FaceGlyphGeometry.outerArcsRestingStrokeWidth) * s
                let opacity = isHighlighted
                    ? FaceGlyphGeometry.outerArcsActiveOpacity
                    : FaceGlyphGeometry.outerArcsRestingOpacity

                let arcPath = UniformCubicBSpline.quadrantArcPath(
                    quadrant: cardinal.splineQuadrant,
                    center: guidesCenter,
                    diameter: guideDiameter,
                    stateScale: state.splineStateScale,
                    rotationRadians: FaceGlyphGeometry.guideRotationRadians,
                    trimStart: trim.lowerBound,
                    trimEnd: trim.upperBound
                )
                context.stroke(
                    arcPath,
                    with: .color(tint.opacity(opacity)),
                    style: StrokeStyle(
                        lineWidth: strokeWidth,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            }
        }
    }
}

private struct GlyphFrameModifier: ViewModifier {
    let sizing: FaceGlyphSizing

    func body(content: Content) -> some View {
        switch sizing {
        case .tutorialContainer(let height):
            content
                .frame(maxWidth: .infinity)
                .frame(height: height)
        case .fitSquare(let diameter):
            content
                .frame(width: diameter, height: diameter)
        }
    }
}

#Preview("Welcome Resting") {
    FaceGlyphView(state: .welcomeResting)
        .padding()
        .background(Color.white)
        .preferredColorScheme(.light)
}

#Preview("Notch Compact") {
    HStack(spacing: 24) {
        FaceGlyphView(state: .notch(showsOuterGuides: false), sizing: .fitSquare(diameter: 28))
        FaceGlyphView(
            state: FaceGlyphState(highlightedCardinals: [.left, .top]),
            sizing: .fitSquare(diameter: 64)
        )
    }
    .padding()
    .background(Color.black)
    .preferredColorScheme(.dark)
}
