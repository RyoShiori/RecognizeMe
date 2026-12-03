// SPDX-License-Identifier: GPL-3.0-only
//
//  NotchScreenGeometry.swift
//  RecognizeMe
//
//  Detects physical MacBook notch geometry from `NSScreen` (`safeAreaInsets.top` +
//  `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`) and computes exact collapsed &
//  expanded coordinates for the Notch Black Panel, including a clean top-edge fallback
//  for non-notch / external displays.
//

import AppKit
import CoreGraphics

struct NotchPanelMetrics: Equatable, Sendable {
    enum DisplayAnchorKind: Equatable, Sendable {
        /// MacBook screen with a physical camera notch.
        case physicalNotch
        /// Non-notch screen or external monitor: anchored seamlessly to screen top-center bezel.
        case topEdgeFallback
    }

    let anchorKind: DisplayAnchorKind

    /// Screen bounding frame (AppKit coordinates, origin bottom-left).
    let screenFrame: CGRect

    /// Collapsed black pill footprint matching the physical notch (or thin top bezel lip on external display).
    let collapsedWidth: CGFloat
    let collapsedHeight: CGFloat
    let collapsedBottomCornerRadius: CGFloat
    let collapsedEarRadius: CGFloat

    /// Expanded black panel body dimensions (excluding left/right concave top ear fillets).
    let expandedBodyWidth: CGFloat
    let expandedHeight: CGFloat
    let expandedBottomCornerRadius: CGFloat
    let expandedEarRadius: CGFloat

    /// Vertical space reserved at the top of the expanded panel so the physical camera sits naturally in the black bezel.
    let topCameraClearance: CGFloat

    /// Rounded-rectangle live preview card size inside the expanded black panel (`aspectFill`, NOT circular).
    let previewSize: CGFloat
    let previewCornerRadius: CGFloat

    /// Fixed guidance text container height directly below the rounded square preview.
    let guidanceAreaHeight: CGFloat

    /// Full `NSPanel` frame positioned flush against `screenFrame.maxY` and centered horizontally.
    let panelWindowFrame: CGRect

    /// Total width including left/right concave ear fillets plus drop-shadow breathing room.
    let shadowHorizontalPadding: CGFloat
    let shadowBottomPadding: CGFloat

    /// Maximum horizontal width of the SwiftUI NotchPanelShape (body + 2 * earRadius).
    var expandedTotalShapeWidth: CGFloat {
        expandedBodyWidth + expandedEarRadius * 2.0
    }

    @MainActor
    static func resolve(for screen: NSScreen?) -> NotchPanelMetrics {
        let targetScreen = LockScreenIslandMetrics.preferredTargetScreen(explicit: screen)
            ?? screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let screenFrame = targetScreen?.frame ?? CGRect(x: 0, y: 0, width: 1470, height: 956)
        let safeTop = targetScreen?.safeAreaInsets.top ?? 0
        let auxLeft = targetScreen?.auxiliaryTopLeftArea
        let auxRight = targetScreen?.auxiliaryTopRightArea

        let hasPhysicalNotch: Bool
        let notchWidth: CGFloat
        let notchHeight: CGFloat
        let anchorCenterX: CGFloat

        if safeTop > 0, let left = auxLeft, let right = auxRight, right.minX > left.maxX {
            hasPhysicalNotch = true
            notchWidth = right.minX - left.maxX
            notchHeight = safeTop
            anchorCenterX = (left.maxX + right.minX) * 0.5
        } else {
            hasPhysicalNotch = false
            notchWidth = 148.0
            notchHeight = 6.0
            anchorCenterX = screenFrame.midX
        }

        let expandedBodyWidth: CGFloat = 320.0
        let expandedEarRadius: CGFloat = hasPhysicalNotch ? 14.0 : 12.0
        let expandedBottomCornerRadius: CGFloat = 34.0

        let previewSize: CGFloat = 276.0
        let previewCornerRadius: CGFloat = 28.0
        let topCameraClearance: CGFloat = hasPhysicalNotch ? max(notchHeight, 32.0) + 10.0 : 20.0
        let previewToTextSpacing: CGFloat = 14.0
        let guidanceAreaHeight: CGFloat = 68.0
        let bottomPadding: CGFloat = 18.0

        let expandedHeight = topCameraClearance
            + previewSize
            + previewToTextSpacing
            + guidanceAreaHeight
            + bottomPadding

        let shadowHorizontalPadding: CGFloat = 28.0
        let shadowBottomPadding: CGFloat = 36.0

        let windowWidth = expandedBodyWidth + expandedEarRadius * 2.0 + shadowHorizontalPadding * 2.0
        let windowHeight = expandedHeight + shadowBottomPadding
        let windowOriginX = round(anchorCenterX - windowWidth * 0.5)
        let windowOriginY = screenFrame.maxY - windowHeight

        return NotchPanelMetrics(
            anchorKind: hasPhysicalNotch ? .physicalNotch : .topEdgeFallback,
            screenFrame: screenFrame,
            collapsedWidth: notchWidth,
            collapsedHeight: notchHeight,
            collapsedBottomCornerRadius: hasPhysicalNotch ? 10.0 : 4.0,
            collapsedEarRadius: hasPhysicalNotch ? 6.0 : 4.0,
            expandedBodyWidth: expandedBodyWidth,
            expandedHeight: expandedHeight,
            expandedBottomCornerRadius: expandedBottomCornerRadius,
            expandedEarRadius: expandedEarRadius,
            topCameraClearance: topCameraClearance,
            previewSize: previewSize,
            previewCornerRadius: previewCornerRadius,
            guidanceAreaHeight: guidanceAreaHeight,
            panelWindowFrame: CGRect(x: windowOriginX, y: windowOriginY, width: windowWidth, height: windowHeight),
            shadowHorizontalPadding: shadowHorizontalPadding,
            shadowBottomPadding: shadowBottomPadding
        )
    }

    /// Reference metrics matching a 14" MacBook Pro notch for SwiftUI Previews & offscreen snapshot rendering.
    static var previewNotchedMacBook: NotchPanelMetrics {
        let screenFrame = CGRect(x: 0, y: 0, width: 1470, height: 956)
        let expandedBodyWidth: CGFloat = 320.0
        let expandedEarRadius: CGFloat = 14.0
        let topCameraClearance: CGFloat = 42.0
        let previewSize: CGFloat = 276.0
        let guidanceAreaHeight: CGFloat = 68.0
        let expandedHeight = topCameraClearance + previewSize + 14.0 + guidanceAreaHeight + 18.0
        let shadowH: CGFloat = 28.0
        let shadowB: CGFloat = 36.0
        let winW = expandedBodyWidth + expandedEarRadius * 2.0 + shadowH * 2.0
        let winH = expandedHeight + shadowB
        return NotchPanelMetrics(
            anchorKind: .physicalNotch,
            screenFrame: screenFrame,
            collapsedWidth: 179.0,
            collapsedHeight: 32.0,
            collapsedBottomCornerRadius: 10.0,
            collapsedEarRadius: 6.0,
            expandedBodyWidth: expandedBodyWidth,
            expandedHeight: expandedHeight,
            expandedBottomCornerRadius: 34.0,
            expandedEarRadius: expandedEarRadius,
            topCameraClearance: topCameraClearance,
            previewSize: previewSize,
            previewCornerRadius: 28.0,
            guidanceAreaHeight: guidanceAreaHeight,
            panelWindowFrame: CGRect(
                x: round(screenFrame.midX - winW * 0.5),
                y: screenFrame.maxY - winH,
                width: winW,
                height: winH
            ),
            shadowHorizontalPadding: shadowH,
            shadowBottomPadding: shadowB
        )
    }
}
