// SPDX-License-Identifier: GPL-3.0-only
//
//  NotchPanelShape.swift
//  RecognizeMe
//
//  Continuous MacBook Notch / Dynamic-Island silhouette with inverted concave top ear fillets
//  so the pure-black capture surface seamlessly merges into the top screen bezel and physical camera notch.
//

import SwiftUI

nonisolated struct NotchPanelShape: Shape {
    var bodyWidth: CGFloat
    var height: CGFloat
    var earRadius: CGFloat
    var bottomCornerRadius: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(bodyWidth, height),
                AnimatablePair(earRadius, bottomCornerRadius)
            )
        }
        set {
            bodyWidth = newValue.first.first
            height = newValue.first.second
            earRadius = newValue.second.first
            bottomCornerRadius = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let clampedHeight = max(2.0, min(height, rect.height))
        let clampedEar = max(0.0, min(earRadius, clampedHeight * 0.45))
        let maxBody = max(4.0, rect.width - clampedEar * 2.0)
        let clampedBody = max(4.0, min(bodyWidth, maxBody))
        let clampedBottomR = max(0.0, min(bottomCornerRadius, min(clampedBody * 0.5, clampedHeight - clampedEar)))

        let centerX = rect.midX
        let leftWall = centerX - clampedBody * 0.5
        let rightWall = centerX + clampedBody * 0.5
        let topY = rect.minY
        let bottomY = topY + clampedHeight

        var path = Path()

        // Top-left outer tip of concave ear fillet (flush with display top edge y = 0).
        path.move(to: CGPoint(x: leftWall - clampedEar, y: topY))

        // Concave top-left ear curving smoothly down onto the left vertical wall.
        if clampedEar > 0.01 {
            path.addQuadCurve(
                to: CGPoint(x: leftWall, y: topY + clampedEar),
                control: CGPoint(x: leftWall, y: topY)
            )
        }

        // Left vertical edge down to bottom-left continuous rounded corner.
        path.addLine(to: CGPoint(x: leftWall, y: bottomY - clampedBottomR))

        // Smooth bottom-left corner (cubic approximation of continuous squircle fillet).
        if clampedBottomR > 0.01 {
            let k: CGFloat = 0.5522847498
            let c = clampedBottomR * k
            path.addCurve(
                to: CGPoint(x: leftWall + clampedBottomR, y: bottomY),
                control1: CGPoint(x: leftWall, y: bottomY - clampedBottomR + c),
                control2: CGPoint(x: leftWall + clampedBottomR - c, y: bottomY)
            )
        }

        // Bottom horizontal edge.
        path.addLine(to: CGPoint(x: rightWall - clampedBottomR, y: bottomY))

        // Smooth bottom-right corner.
        if clampedBottomR > 0.01 {
            let k: CGFloat = 0.5522847498
            let c = clampedBottomR * k
            path.addCurve(
                to: CGPoint(x: rightWall, y: bottomY - clampedBottomR),
                control1: CGPoint(x: rightWall - clampedBottomR + c, y: bottomY),
                control2: CGPoint(x: rightWall, y: bottomY - clampedBottomR + c)
            )
        }

        // Right vertical edge up to concave top-right ear fillet.
        path.addLine(to: CGPoint(x: rightWall, y: topY + clampedEar))

        // Concave top-right ear flaring seamlessly into the top bezel.
        if clampedEar > 0.01 {
            path.addQuadCurve(
                to: CGPoint(x: rightWall + clampedEar, y: topY),
                control: CGPoint(x: rightWall, y: topY)
            )
        }

        path.closeSubpath()
        return path
    }
}
