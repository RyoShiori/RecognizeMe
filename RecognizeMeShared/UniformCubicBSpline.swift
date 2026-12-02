// SPDX-License-Identifier: GPL-3.0-only
//
//  UniformCubicBSpline.swift
//  RecognizeMe
//
//  Uniform cubic B-spline ring and arc generator evaluated from 4 quadrants x 9 control points.
//

import CoreGraphics
import SwiftUI

/// Uniform cubic B-spline generator for circular rings and cardinal guide arcs.
nonisolated enum UniformCubicBSpline {

    // MARK: - B-Spline Constants

    /// `2 + cos(pi / 12)` so the uniform cubic B-spline passes at exact radius `r = diameter / 2` at knots:
    /// `rho = 3 * (diameter / 2) / (2 + cos(pi / 12))`.
    static let radiusConstant: Double = 2.965925693511963

    /// Base arc starting angle: `165°` (`11 * pi / 12`).
    static let baseArcStartRad: Double = 2.879793405532837

    /// Angular step between adjacent control points: `15°` (`pi / 12`).
    static let angleStepRad: Double = 0.2617993950843811

    /// Control points per quadrant (`i = 0...8`, spanning `120°` so the 6 uniform cubic spans cover `90°`).
    static let controlPointsPerQuadrant: Int = 9

    /// Number of uniform cubic B-spline spans per quadrant (`9 - 3 = 6`).
    static let spansPerQuadrant: Int = 6

    /// Resting-state radial scale factor.
    static let restingStateScale: Double = 1.0

    /// Compact and expanded radial scale constants.
    static let compactStateScale: Double = 0.9874699711799622
    static let expandedStateScale: Double = 1.4

    // MARK: - Quadrant Transforms

    /// `(sx, sy, isReversed)` transforms mapping the 9-point base arc to all four quadrants CCW.
    enum Quadrant: Int, CaseIterable, Hashable, Sendable {
        case q0 = 0 // 0° ... 90°     (sx = -1, sy = -1, reversed = false)
        case q1 = 1 // 90° ... 180°   (sx = +1, sy = -1, reversed = true)
        case q2 = 2 // -180° ... -90° (sx = +1, sy = +1, reversed = false)
        case q3 = 3 // -90° ... 0°    (sx = -1, sy = +1, reversed = true)

        var sx: Double {
            switch self {
            case .q0, .q3: return -1.0
            case .q1, .q2: return +1.0
            }
        }

        var sy: Double {
            switch self {
            case .q0, .q1: return -1.0
            case .q2, .q3: return +1.0
            }
        }

        var isReversed: Bool {
            switch self {
            case .q0, .q2: return false
            case .q1, .q3: return true
            }
        }
    }

    // MARK: - Exact Cubic Bezier Span Representation

    struct CubicBezierSegment: Sendable {
        let p0: CGPoint
        let p1: CGPoint
        let p2: CGPoint
        let p3: CGPoint

        /// Exact De Casteljau sub-curve on `[t0, t1]` within `[0, 1]`.
        func trimmed(from t0: Double, to t1: Double) -> CubicBezierSegment {
            let clamped0 = max(0.0, min(1.0, t0))
            let clamped1 = max(clamped0, min(1.0, t1))
            if clamped0 == 0.0 && clamped1 == 1.0 { return self }

            // First split at clamped0 and keep the right portion [clamped0, 1].
            let right = split(at: clamped0).right
            let span = 1.0 - clamped0
            guard span > 1e-12 else {
                return CubicBezierSegment(p0: right.p0, p1: right.p0, p2: right.p0, p3: right.p0)
            }
            // Then split the remainder at the remapped clamped1 and keep the left portion.
            let localT1 = (clamped1 - clamped0) / span
            return right.split(at: localT1).left
        }

        private func split(at t: Double) -> (left: CubicBezierSegment, right: CubicBezierSegment) {
            let q0 = lerp(p0, p1, t)
            let q1 = lerp(p1, p2, t)
            let q2 = lerp(p2, p3, t)
            let r0 = lerp(q0, q1, t)
            let r1 = lerp(q1, q2, t)
            let s0 = lerp(r0, r1, t)
            return (
                left: CubicBezierSegment(p0: p0, p1: q0, p2: r0, p3: s0),
                right: CubicBezierSegment(p0: s0, p1: r1, p2: q2, p3: p3)
            )
        }
    }

    // MARK: - Precomputed Unit-Diameter Bezier Cache (Zero Trig Allocations Per Frame)

    /// Precomputed 6 uniform cubic Bezier spans for each quadrant at unit `diameter = 1.0`, `stateScale = 1.0`.
    /// Because B-spline control points and cubic Bezier conversion are strictly linear in `diameter * stateScale`,
    /// scaling these cached unit segments avoids 9× `cos`/`sin` + array allocations on every 60 fps animation frame.
    private static let unitQuadrantBeziers: [[CubicBezierSegment]] = Quadrant.allCases.map { quadrant in
        let rho = controlPolygonRadius(diameter: 1.0, stateScale: 1.0)
        var ctrl: [CGPoint] = []
        ctrl.reserveCapacity(controlPointsPerQuadrant)
        for i in 0..<controlPointsPerQuadrant {
            let theta = baseArcStartRad + Double(i) * angleStepRad
            ctrl.append(CGPoint(x: quadrant.sx * rho * cos(theta), y: quadrant.sy * rho * sin(theta)))
        }
        if quadrant.isReversed {
            ctrl.reverse()
        }
        var segments: [CubicBezierSegment] = []
        segments.reserveCapacity(spansPerQuadrant)
        for j in 0..<spansPerQuadrant {
            let p0 = ctrl[j]
            let p1 = ctrl[j + 1]
            let p2 = ctrl[j + 2]
            let p3 = ctrl[j + 3]
            let q0 = CGPoint(x: (p0.x + 4.0 * p1.x + p2.x) / 6.0, y: (p0.y + 4.0 * p1.y + p2.y) / 6.0)
            let q1 = CGPoint(x: (4.0 * p1.x + 2.0 * p2.x) / 6.0, y: (4.0 * p1.y + 2.0 * p2.y) / 6.0)
            let q2 = CGPoint(x: (2.0 * p1.x + 4.0 * p2.x) / 6.0, y: (2.0 * p1.y + 4.0 * p2.y) / 6.0)
            let q3 = CGPoint(x: (p1.x + 4.0 * p2.x + p3.x) / 6.0, y: (p1.y + 4.0 * p2.y + p3.y) / 6.0)
            segments.append(CubicBezierSegment(p0: q0, p1: q1, p2: q2, p3: q3))
        }
        return segments
    }

    // MARK: - Control Point Generation & Evaluation

    /// Radius of the control polygon: `rho = 1.5 * diameter * stateScale / (2 + cos(pi / 12))`.
    static func controlPolygonRadius(diameter: Double, stateScale: Double = restingStateScale) -> Double {
        (1.5 * diameter * stateScale) / radiusConstant
    }

    /// Generates the 9 control points in math space (origin at center, +x right, +y up) for a quadrant.
    static func controlPoints(
        for quadrant: Quadrant,
        diameter: Double,
        stateScale: Double = restingStateScale
    ) -> [CGPoint] {
        let rho = controlPolygonRadius(diameter: diameter, stateScale: stateScale)
        var points: [CGPoint] = []
        points.reserveCapacity(controlPointsPerQuadrant)

        for i in 0..<controlPointsPerQuadrant {
            let theta = baseArcStartRad + Double(i) * angleStepRad
            let x = quadrant.sx * rho * cos(theta)
            let y = quadrant.sy * rho * sin(theta)
            points.append(CGPoint(x: x, y: y))
        }

        if quadrant.isReversed {
            points.reverse()
        }
        return points
    }

    /// Converts the 6 uniform cubic B-spline spans of a quadrant into exact equivalent cubic Bezier
    /// segments, optionally rotated and trimmed in normalized quadrant parameter space `0...1`.
    ///
    /// Exact basis identity for uniform cubic B-spline span `(P0, P1, P2, P3)`:
    /// - `Q0 = (1/6) P0 + (4/6) P1 + (1/6) P2`
    /// - `Q1 =            (4/6) P1 + (2/6) P2`
    /// - `Q2 =            (2/6) P1 + (4/6) P2`
    /// - `Q3 =            (1/6) P1 + (4/6) P2 + (1/6) P3`
    static func bezierSegments(
        for quadrant: Quadrant,
        diameter: Double,
        stateScale: Double = restingStateScale,
        rotationRadians: Double = 0.0,
        trimStart: Double = 0.0,
        trimEnd: Double = 1.0
    ) -> [CubicBezierSegment] {
        let scale = diameter * stateScale
        let unitSpans = unitQuadrantBeziers[quadrant.rawValue]
        let hasRotation = rotationRadians != 0.0
        let cosR = hasRotation ? cos(rotationRadians) : 1.0
        let sinR = hasRotation ? sin(rotationRadians) : 0.0

        @inline(__always)
        func transform(_ p: CGPoint) -> CGPoint {
            let sx = p.x * scale
            let sy = p.y * scale
            if !hasRotation {
                return CGPoint(x: sx, y: sy)
            }
            return CGPoint(x: sx * cosR - sy * sinR, y: sx * sinR + sy * cosR)
        }

        let clampedStart = max(0.0, min(1.0, trimStart))
        let clampedEnd = max(clampedStart, min(1.0, trimEnd))
        let isFullRange = (clampedStart == 0.0 && clampedEnd == 1.0)
        let tStart = clampedStart * Double(spansPerQuadrant)
        let tEnd = clampedEnd * Double(spansPerQuadrant)

        var segments: [CubicBezierSegment] = []
        segments.reserveCapacity(spansPerQuadrant)

        for j in 0..<spansPerQuadrant {
            let spanStart = Double(j)
            let spanEnd = Double(j + 1)
            if !isFullRange && !(tEnd > spanStart && tStart < spanEnd) { continue }

            let u = unitSpans[j]
            let full = CubicBezierSegment(
                p0: transform(u.p0),
                p1: transform(u.p1),
                p2: transform(u.p2),
                p3: transform(u.p3)
            )
            if isFullRange {
                segments.append(full)
            } else {
                let localStart = max(0.0, tStart - spanStart)
                let localEnd = min(1.0, tEnd - spanStart)
                segments.append(full.trimmed(from: localStart, to: localEnd))
            }
        }

        return segments
    }

    /// Builds a SwiftUI `Path` (y-down canvas space) for a single B-spline quadrant arc.
    static func quadrantArcPath(
        quadrant: Quadrant,
        center: CGPoint,
        diameter: Double,
        stateScale: Double = restingStateScale,
        rotationRadians: Double = 0.0,
        trimStart: Double = 0.0,
        trimEnd: Double = 1.0
    ) -> Path {
        let segments = bezierSegments(
            for: quadrant,
            diameter: diameter,
            stateScale: stateScale,
            rotationRadians: rotationRadians,
            trimStart: trimStart,
            trimEnd: trimEnd
        )
        return Path { path in
            guard let first = segments.first else { return }
            path.move(to: toCanvasPoint(first.p0, center: center))
            for seg in segments {
                path.addCurve(
                    to: toCanvasPoint(seg.p3, center: center),
                    control1: toCanvasPoint(seg.p1, center: center),
                    control2: toCanvasPoint(seg.p2, center: center)
                )
            }
        }
    }

    /// Builds a continuous closed circular ring `Path` from all 4 B-spline quadrants.
    static func closedRingPath(
        center: CGPoint,
        diameter: Double,
        stateScale: Double = restingStateScale,
        rotationRadians: Double = 0.0
    ) -> Path {
        Path { path in
            var started = false
            for quadrant in Quadrant.allCases {
                let segments = bezierSegments(
                    for: quadrant,
                    diameter: diameter,
                    stateScale: stateScale,
                    rotationRadians: rotationRadians
                )
                for seg in segments {
                    if !started {
                        path.move(to: toCanvasPoint(seg.p0, center: center))
                        started = true
                    }
                    path.addCurve(
                        to: toCanvasPoint(seg.p3, center: center),
                        control1: toCanvasPoint(seg.p1, center: center),
                        control2: toCanvasPoint(seg.p2, center: center)
                    )
                }
            }
            if started {
                path.closeSubpath()
            }
        }
    }

    // MARK: - Helpers

    private static func toCanvasPoint(_ mathPoint: CGPoint, center: CGPoint) -> CGPoint {
        // Math space has +y up; SwiftUI / CoreGraphics Canvas has +y down.
        CGPoint(x: center.x + mathPoint.x, y: center.y - mathPoint.y)
    }

    private static func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        CGPoint(
            x: a.x + (b.x - a.x) * t,
            y: a.y + (b.y - a.y) * t
        )
    }
}
