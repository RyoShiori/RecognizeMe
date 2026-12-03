// SPDX-License-Identifier: GPL-3.0-only
//
//  CircularFaceIconRenderer.swift
//  RecognizeMeShared
//
//  Pure vector SwiftUI circular face glyph (`FaceGlyphGeometry` + `UniformCubicBSpline`)
//  used in `RecognizeMePrefPaneView`.
//

import CoreGraphics
import SwiftUI

/// Reusable SwiftUI circular-face monochrome vector glyph (ring + eyes + nose + smile).
struct CircularFaceVectorView: View, Equatable {
    var size: CGFloat
    var tint: Color = .white
    var strokeWeightScale: Double = 1.0

    var body: some View {
        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, canvasSize in
            let d = Double(min(canvasSize.width, canvasSize.height))
            let refDiam = FaceGlyphGeometry.innerRingCenterlineDiameter + FaceGlyphGeometry.innerRingStrokeWidth
            FaceGlyphGeometry.drawInnerFaceGlyph(
                in: &context,
                faceCenter: CGPoint(x: d * 0.5, y: d * 0.5),
                scale: d / refDiam,
                tint: tint,
                strokeWeightScale: strokeWeightScale
            )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
