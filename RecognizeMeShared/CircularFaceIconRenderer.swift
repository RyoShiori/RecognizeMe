// SPDX-License-Identifier: GPL-3.0-only
//
//  CircularFaceIconRenderer.swift
//  RecognizeMeShared
//
//  Renders the circular face glyph (`FaceGlyphGeometry` + `UniformCubicBSpline`) uniformly for:
//    1. Menu bar status item (`NSStatusItem` monochrome template image, adapts to Light/Dark)
//    2. System Settings prefPane & first-launch onboarding header icon badge
//

import AppKit
import CoreGraphics
import SwiftUI

nonisolated enum CircularFaceIconRenderer {
    /// Draws the circular face glyph (ring + eyes + nose + smile)
    /// into `ctx` centered inside `rect` (standard y-up CoreGraphics coordinates).
    static func drawCircularFace(
        in ctx: CGContext,
        rect: CGRect,
        tint: CGColor,
        strokeBoost: CGFloat = 1.0
    ) {
        let diameter = Double(min(rect.width, rect.height))
        let refDiam = FaceGlyphGeometry.innerRingCenterlineDiameter + FaceGlyphGeometry.innerRingStrokeWidth
        let s = diameter / refDiam
        let center = CGPoint(x: Double(rect.midX), y: Double(rect.midY))

        ctx.saveGState()
        // Flip into y-down canvas matching `FaceGlyphView`
        ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
        ctx.scaleBy(x: 1, y: -1)

        let innerCenter = CGPoint(
            x: center.x + FaceGlyphGeometry.innerRingOffset.x * s,
            y: center.y - FaceGlyphGeometry.innerRingOffset.y * s
        )
        let ringPath = UniformCubicBSpline.closedRingPath(
            center: innerCenter,
            diameter: FaceGlyphGeometry.innerRingCenterlineDiameter * s,
            stateScale: UniformCubicBSpline.restingStateScale
        )
        ctx.addPath(ringPath.cgPath)
        ctx.setStrokeColor(tint)
        ctx.setLineWidth(CGFloat(FaceGlyphGeometry.innerRingStrokeWidth * s) * strokeBoost)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        let features = [
            FaceGlyphGeometry.leftEyePath(faceCenter: center, scale: s),
            FaceGlyphGeometry.rightEyePath(faceCenter: center, scale: s),
            FaceGlyphGeometry.nosePath(faceCenter: center, scale: s),
            FaceGlyphGeometry.mouthPath(faceCenter: center, scale: s),
        ]
        ctx.setFillColor(tint)
        for f in features {
            ctx.addPath(f.cgPath)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    /// Creates a monochrome template `NSImage` for the macOS menu bar (`NSStatusItem`).
    static func makeMenuBarTemplateImage(pointSize: CGFloat = 18.0) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: false) { dstRect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            let pad = pointSize * 0.08
            let glyphRect = dstRect.insetBy(dx: pad, dy: pad)
            drawCircularFace(
                in: ctx,
                rect: glyphRect,
                tint: NSColor.black.cgColor,
                strokeBoost: 1.22
            )
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Reusable SwiftUI circular-face monochrome vector glyph (ring + eyes + nose + smile).
/// Pure vector SwiftUI view rendering the circular face glyph used in `RecognizeMePrefPaneView`.
struct CircularFaceVectorView: View {
    var size: CGFloat
    var tint: Color = .white
    var strokeWeightScale: Double = 1.0

    var body: some View {
        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, canvasSize in
            let d = Double(min(canvasSize.width, canvasSize.height))
            let refDiam = FaceGlyphGeometry.innerRingCenterlineDiameter + FaceGlyphGeometry.innerRingStrokeWidth
            let s = d / refDiam
            let center = CGPoint(x: d * 0.5, y: d * 0.5)

            let innerCenter = CGPoint(
                x: center.x + FaceGlyphGeometry.innerRingOffset.x * s,
                y: center.y - FaceGlyphGeometry.innerRingOffset.y * s
            )
            let ring = UniformCubicBSpline.closedRingPath(
                center: innerCenter,
                diameter: FaceGlyphGeometry.innerRingCenterlineDiameter * s,
                stateScale: UniformCubicBSpline.restingStateScale
            )
            context.stroke(
                ring,
                with: .color(tint),
                style: StrokeStyle(
                    lineWidth: FaceGlyphGeometry.innerRingStrokeWidth * s * strokeWeightScale,
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            context.fill(FaceGlyphGeometry.leftEyePath(faceCenter: center, scale: s), with: .color(tint))
            context.fill(FaceGlyphGeometry.rightEyePath(faceCenter: center, scale: s), with: .color(tint))
            context.fill(FaceGlyphGeometry.nosePath(faceCenter: center, scale: s), with: .color(tint))
            context.fill(FaceGlyphGeometry.mouthPath(faceCenter: center, scale: s), with: .color(tint))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
