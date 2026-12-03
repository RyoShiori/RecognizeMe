// SPDX-License-Identifier: GPL-3.0-only
// Note: Embedded facial contour coordinates are reference geometry excluded from GPL-3.0; see LICENSES.md.
//
//  FaceGlyphPaths.swift
//  RecognizeMe
//
//  Vector contours and Core Animation layer geometry for the circular face glyph.
//

import CoreGraphics
import SwiftUI

/// Geometry and facial feature paths for the circular face glyph.
nonisolated enum FaceGlyphGeometry {

    // MARK: - Root Canvas & Scaling Metrics

    /// Root canvas size (`1088 x 1088`, y-up, anchor `(544, 544)`).
    static let canvasSize: Double = 1088.0

    /// Face layer position inside the `1088 x 1088` canvas.
    static let faceLayerPosition = CGPoint(x: 544.0, y: 775.0)

    /// Face layer 2D scale.
    static let faceLayerScale: Double = 2.0

    /// Face bounds center (`148 x 147`).
    static let faceBoundsCenter = CGPoint(x: 74.0, y: 73.5)

    /// Perspective distance `d` for depth-scaled sublayers.
    static let perspectiveDistance: Double = 1330.74

    /// Face outline zPosition `-100` perspective scale `d / (d - z)`.
    static let outlinePerspectiveScale: Double = perspectiveDistance / (perspectiveDistance + 100.0)

    /// Eyes and mouth zPosition `-50` perspective scale `d / (d - z)`.
    static let eyesMouthPerspectiveScale: Double = perspectiveDistance / (perspectiveDistance + 50.0)

    /// Nose zPosition `0` perspective scale.
    static let nosePerspectiveScale: Double = 1.0

    /// Scaling parameters relative to the reference `175 pt` container height.
    static let referenceContainerHeight: Double = 175.0
    static let baseLayerScale: Double = 0.4
    static let baseCenterOffsetY: Double = 100.0

    /// Vertical offset of the face center from the container center in SwiftUI y-down coordinates.
    static func tutorialGlyphCenterOffsetY(containerHeight: Double) -> Double {
        let ratio = containerHeight / referenceContainerHeight
        let layerScale = ratio * baseLayerScale
        let packageShiftDown = ratio * baseCenterOffsetY
        let faceAboveAnchor = (faceLayerPosition.y - canvasSize / 2.0) * layerScale
        return packageShiftDown - faceAboveAnchor
    }

    static func tutorialLayerScale(containerHeight: Double) -> Double {
        (containerHeight / referenceContainerHeight) * baseLayerScale
    }

    // MARK: - Inner Ring Metrics (in `1088`-canvas units, evaluated via `UniformCubicBSpline`)

    private static let faceOutlineOuterDiamLocal: Double = 147.010905
    private static let faceOutlineInnerDiamLocal: Double = 128.14634

    /// Centerline diameter of the inner face ring in `1088`-canvas units.
    static let innerRingCenterlineDiameter: Double = {
        let centerlineLocal = (faceOutlineOuterDiamLocal + faceOutlineInnerDiamLocal) / 2.0
        return centerlineLocal * faceLayerScale * outlinePerspectiveScale
    }()

    /// Stroke width of the inner face ring in `1088`-canvas units.
    static let innerRingStrokeWidth: Double = {
        let thicknessLocal = (faceOutlineOuterDiamLocal - faceOutlineInnerDiamLocal) / 2.0
        return thicknessLocal * faceLayerScale * outlinePerspectiveScale
    }()

    /// Center offset of the inner face ring relative to `faceBoundsCenter` in `1088` units (y-up).
    static let innerRingOffset: CGPoint = CGPoint(
        x: (73.5054525 - faceBoundsCenter.x) * faceLayerScale * outlinePerspectiveScale,
        y: (73.500923 - faceBoundsCenter.y) * faceLayerScale * outlinePerspectiveScale
    )

    // MARK: - Outer 4 Cardinal Guide Arcs Metrics (in `1088`-canvas units, evaluated via `UniformCubicBSpline`)

    static let guideCombinedScale: Double = 1.8 * 0.85
    static let guideRotationRadians: Double = .pi / 4.0 // 45°

    /// Centerline diameter of the 4 outer cardinal arcs in `1088`-canvas units.
    static let outerArcsCenterlineDiameter: Double = (115.02 * 2.0) * guideCombinedScale

    /// Resting stroke width in `1088`-canvas units.
    static let outerArcsRestingStrokeWidth: Double = 8.0 * guideCombinedScale

    /// Highlighted/captured stroke width in `1088`-canvas units.
    static let outerArcsActiveStrokeWidth: Double = 12.0 * guideCombinedScale

    static let outerArcsRestingTrim: ClosedRange<Double> = 0.15...0.85
    static let outerArcsActiveTrim: ClosedRange<Double> = 0.10...0.90
    static let outerArcsRestingOpacity: Double = 0.5
    static let outerArcsActiveOpacity: Double = 1.0

    /// Center offset of the outer guide arcs relative to `faceLayerPosition` in `1088` units (y-up).
    static let outerArcsOffset: CGPoint = CGPoint(
        x: 544.47738081 - faceLayerPosition.x,
        y: 775.42159859 - faceLayerPosition.y
    )

    /// Total outer visual diameter (including outer arc stroke width) in `1088`-canvas units.
    static let totalOuterVisualDiameter: Double = outerArcsCenterlineDiameter + outerArcsRestingStrokeWidth

    // MARK: - Facial Feature Paths

    private static let eyesMouthParentPosition = CGPoint(x: 73.050735372486, y: 73.5)
    private static let noseParentPosition = CGPoint(x: 74.0, y: 73.5)

    /// Precomputed unit-scale (`canvasScale = 1.0`, `faceCenter = .zero`) facial feature `CGPath`s
    /// so every call transforms via a single `CGAffineTransform` instead of rebuilding Bezier contours.
    /// Each constant holds an immutable `CGPath` snapshot produced by `CGMutablePath.copy()`.
    private nonisolated(unsafe) static let unitLeftEyeCGPath: CGPath = buildUnitEyeCGPath(
        positionInParent: CGPoint(x: 48.2, y: 89.006608199987)
    )
    private nonisolated(unsafe) static let unitRightEyeCGPath: CGPath = buildUnitEyeCGPath(
        positionInParent: CGPoint(x: 100.4, y: 89.006608199987)
    )
    private nonisolated(unsafe) static let unitMouthCGPath: CGPath = buildUnitMouthCGPath()
    private nonisolated(unsafe) static let unitNoseCGPath: CGPath = buildUnitNoseCGPath()

    private static func transformedFeaturePath(
        unitPath: CGPath,
        faceCenter: CGPoint,
        scale: Double,
        featureOffset: CGSize
    ) -> Path {
        var t = CGAffineTransform(
            a: scale,
            b: 0,
            c: 0,
            d: scale,
            tx: faceCenter.x + featureOffset.width * scale,
            ty: faceCenter.y - featureOffset.height * scale
        )
        if let copied = unitPath.copy(using: &t) {
            return Path(copied)
        }
        return Path(unitPath)
    }

    /// Builds a facial feature `Path` transformed from precomputed unit-scale contours
    /// into SwiftUI y-down canvas coordinates around `faceCenter`.
    static func leftEyePath(
        faceCenter: CGPoint,
        scale: Double,
        featureOffset: CGSize = .zero
    ) -> Path {
        transformedFeaturePath(
            unitPath: unitLeftEyeCGPath,
            faceCenter: faceCenter,
            scale: scale,
            featureOffset: featureOffset
        )
    }

    static func rightEyePath(
        faceCenter: CGPoint,
        scale: Double,
        featureOffset: CGSize = .zero
    ) -> Path {
        transformedFeaturePath(
            unitPath: unitRightEyeCGPath,
            faceCenter: faceCenter,
            scale: scale,
            featureOffset: featureOffset
        )
    }

    static func mouthPath(
        faceCenter: CGPoint,
        scale: Double,
        featureOffset: CGSize = .zero
    ) -> Path {
        transformedFeaturePath(
            unitPath: unitMouthCGPath,
            faceCenter: faceCenter,
            scale: scale,
            featureOffset: featureOffset
        )
    }

    static func nosePath(
        faceCenter: CGPoint,
        scale: Double,
        featureOffset: CGSize = .zero
    ) -> Path {
        transformedFeaturePath(
            unitPath: unitNoseCGPath,
            faceCenter: faceCenter,
            scale: scale,
            featureOffset: featureOffset
        )
    }

    private static func buildUnitMouthCGPath() -> CGPath {
        let bounds = CGSize(width: 43.542522, height: 15.80403)
        let pos = CGPoint(x: 74.227832937417, y: 47.52204116991)
        let pt = { (x: Double, y: Double) in
            transformFeaturePoint(
                local: CGPoint(x: x, y: y),
                bounds: bounds,
                localScale: 1.07,
                positionInParent: pos,
                parentPosition: eyesMouthParentPosition,
                zScale: eyesMouthPerspectiveScale,
                faceCenter: .zero,
                canvasScale: 1.0,
                featureOffset: .zero
            )
        }
        let p = CGMutablePath()
        p.move(to: pt(21.833722, 0))
        p.addCurve(
            to: pt(42.4164222, 8.7172019),
            control1: pt(29.3410533, 0),
            control2: pt(36.9737071, 3.2611491)
        )
        p.addCurve(
            to: pt(43.542522, 11.7903081),
            control1: pt(43.1671554, 9.4697748),
            control2: pt(43.542522, 10.4732053)
        )
        p.addCurve(
            to: pt(39.4761509, 15.80403),
            control1: pt(43.542522, 14.1106408),
            control2: pt(41.7908113, 15.80403)
        )
        p.addCurve(
            to: pt(36.222974, 14.1106408),
            control1: pt(38.28739, 15.80403),
            control2: pt(37.4115347, 15.4275429)
        )
        p.addCurve(
            to: pt(21.833722, 8.0900579),
            control1: pt(32.8444746, 10.5986341),
            control2: pt(27.3390983, 8.0900579)
        )
        p.addCurve(
            to: pt(7.3822091, 14.1106408),
            control1: pt(16.516129, 8.0900579),
            control2: pt(11.0107526, 10.4732053)
        )
        p.addCurve(
            to: pt(4.066371, 15.80403),
            control1: pt(6.4438928, 15.1140712),
            control2: pt(5.5678373, 15.80403)
        )
        p.addCurve(
            to: pt(0, 11.7903081),
            control1: pt(1.7517106, 15.80403),
            control2: pt(0, 14.1106408)
        )
        p.addCurve(
            to: pt(1.1887609, 8.7800167),
            control1: pt(0, 10.6612482),
            control2: pt(0.3753665, 9.7206324)
        )
        p.addCurve(
            to: pt(21.833722, 0),
            control1: pt(6.2561094, 3.0102914),
            control2: pt(14.2014686, 0)
        )
        p.closeSubpath()
        return p.copy() ?? p
    }

    private static func buildUnitNoseCGPath() -> CGPath {
        let bounds = CGSize(width: 15.2649071, height: 33.552307)
        let pos = CGPoint(x: 71.30987295, y: 80.5214405)
        let pt = { (x: Double, y: Double) in
            transformFeaturePoint(
                local: CGPoint(x: x, y: y),
                bounds: bounds,
                localScale: 1.06,
                positionInParent: pos,
                parentPosition: noseParentPosition,
                zScale: nosePerspectiveScale,
                faceCenter: .zero,
                canvasScale: 1.0,
                featureOffset: .zero
            )
        }
        let p = CGMutablePath()
        p.move(to: pt(5.0048875, 0))
        p.addCurve(
            to: pt(5.5680375, 0),
            control1: pt(5.1300097, 0),
            control2: pt(5.3177931, 0)
        )
        p.addCurve(
            to: pt(15.2649071, 9.7208331),
            control1: pt(11.824147, 0),
            control2: pt(15.2649071, 3.4493926)
        )
        p.addLine(to: pt(15.2649071, 29.4757703))
        p.addCurve(
            to: pt(11.260997, 33.552307),
            control1: pt(15.2649071, 31.8589177),
            control2: pt(13.6383186, 33.552307)
        )
        p.addCurve(
            to: pt(7.1319648, 29.4757703),
            control1: pt(8.8212144, 33.552307),
            control2: pt(7.1319648, 31.8589177)
        )
        p.addLine(to: pt(7.1319648, 9.1563031))
        p.addCurve(
            to: pt(6.1934482, 8.2156874),
            control1: pt(7.1319648, 8.5917731),
            control2: pt(6.7565982, 8.2156874)
        )
        p.addLine(to: pt(4.0665712, 8.2156874))
        p.addCurve(
            to: pt(0, 4.2645795),
            control1: pt(1.7517106, 8.2156874),
            control2: pt(0, 6.5222981)
        )
        p.addCurve(
            to: pt(5.0048875, 0),
            control1: pt(0, 1.5677598),
            control2: pt(1.8768328, 0)
        )
        p.closeSubpath()
        return p.copy() ?? p
    }

    // MARK: - Shared SwiftUI Inner Face Glyph Renderer

    /// Draws the monochrome B-spline circular face ring plus eyes, nose, and mouth onto a SwiftUI
    /// `GraphicsContext`, shared by `FaceGlyphView` and `CircularFaceVectorView`.
    static func drawInnerFaceGlyph(
        in context: inout GraphicsContext,
        faceCenter: CGPoint,
        scale: Double,
        tint: Color,
        splineStateScale: Double = UniformCubicBSpline.restingStateScale,
        strokeWeightScale: Double = 1.0,
        eyesMouthOffset: CGSize = .zero,
        noseOffset: CGSize = .zero
    ) {
        let innerCenter = CGPoint(
            x: faceCenter.x + innerRingOffset.x * scale,
            y: faceCenter.y - innerRingOffset.y * scale
        )
        let innerRing = UniformCubicBSpline.closedRingPath(
            center: innerCenter,
            diameter: innerRingCenterlineDiameter * scale,
            stateScale: splineStateScale
        )
        context.stroke(
            innerRing,
            with: .color(tint),
            style: StrokeStyle(
                lineWidth: innerRingStrokeWidth * scale * strokeWeightScale,
                lineCap: .round,
                lineJoin: .round
            )
        )
        context.fill(leftEyePath(faceCenter: faceCenter, scale: scale, featureOffset: eyesMouthOffset), with: .color(tint))
        context.fill(rightEyePath(faceCenter: faceCenter, scale: scale, featureOffset: eyesMouthOffset), with: .color(tint))
        context.fill(mouthPath(faceCenter: faceCenter, scale: scale, featureOffset: eyesMouthOffset), with: .color(tint))
        context.fill(nosePath(faceCenter: faceCenter, scale: scale, featureOffset: noseOffset), with: .color(tint))
    }

    // MARK: - Private Helpers

    private static func buildUnitEyeCGPath(positionInParent: CGPoint) -> CGPath {
        let bounds = CGSize(width: 21.870529174805, height: 40.9717)
        let pt = { (x: Double, y: Double) in
            transformFeaturePoint(
                local: CGPoint(x: x, y: y),
                bounds: bounds,
                localScale: 0.5,
                positionInParent: positionInParent,
                parentPosition: eyesMouthParentPosition,
                zScale: eyesMouthPerspectiveScale,
                faceCenter: .zero,
                canvasScale: 1.0,
                featureOffset: .zero
            )
        }
        let p = CGMutablePath()
        p.move(to: pt(10.867347, 0))
        p.addCurve(
            to: pt(21.870536, 11.003189),
            control1: pt(17.387755, 0),
            control2: pt(21.870536, 4.482781)
        )
        p.addCurve(
            to: pt(21.870536, 29.61352),
            control1: pt(21.870536, 17.523597),
            control2: pt(21.870536, 23.228954)
        )
        p.addCurve(
            to: pt(10.867347, 40.616709),
            control1: pt(21.870536, 35.998087),
            control2: pt(17.387755, 40.616709)
        )
        p.addCurve(
            to: pt(0, 29.61352),
            control1: pt(4.346939, 40.616709),
            control2: pt(0, 35.998087)
        )
        p.addCurve(
            to: pt(0, 11.003189),
            control1: pt(0, 23.228954),
            control2: pt(0, 17.523597)
        )
        p.addCurve(
            to: pt(10.867347, 0),
            control1: pt(0, 4.482781),
            control2: pt(4.346939, 0)
        )
        p.closeSubpath()
        return p.copy() ?? p
    }

    private static func transformFeaturePoint(
        local: CGPoint,
        bounds: CGSize,
        localScale: Double,
        positionInParent: CGPoint,
        parentPosition: CGPoint,
        zScale: Double,
        faceCenter: CGPoint,
        canvasScale: Double,
        featureOffset: CGSize
    ) -> CGPoint {
        let inParentX = (local.x - bounds.width / 2.0) * localScale + positionInParent.x
        let inParentY = (local.y - bounds.height / 2.0) * localScale + positionInParent.y
        let inTransformLayerX = (inParentX - faceBoundsCenter.x) + (parentPosition.x - faceBoundsCenter.x)
        let inTransformLayerY = (inParentY - faceBoundsCenter.y) + (parentPosition.y - faceBoundsCenter.y)
        let canvasUnitsX = inTransformLayerX * zScale * faceLayerScale
        let canvasUnitsY = inTransformLayerY * zScale * faceLayerScale
        return CGPoint(
            x: faceCenter.x + (canvasUnitsX + featureOffset.width) * canvasScale,
            y: faceCenter.y - (canvasUnitsY + featureOffset.height) * canvasScale
        )
    }
}
