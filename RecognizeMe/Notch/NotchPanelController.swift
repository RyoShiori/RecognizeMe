// SPDX-License-Identifier: GPL-3.0-only
//
//  NotchPanelController.swift
//  RecognizeMe
//
//  Manages the floating, borderless, non-activating, click-through `NSPanel` anchored flush
//  under the MacBook physical notch (or screen top-center on non-notch/external displays).
//

import AppKit
import SwiftUI

private final class NotchFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
final class NotchPanelController {
    private var panel: NotchFloatingPanel?
    private var hostingView: NSView?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func show<Content: View>(
        metrics: NotchPanelMetrics,
        @ViewBuilder content: () -> Content
    ) {
        let rootView = content()

        if let existingPanel = panel, let existingHost = hostingView as? NSHostingView<Content> {
            existingHost.rootView = rootView
            existingPanel.setFrame(metrics.panelWindowFrame, display: true)
            existingPanel.orderFrontRegardless()
            return
        }

        if let existingPanel = panel {
            let host = makeHostView(rootView: rootView, size: metrics.panelWindowFrame.size)
            existingPanel.contentView = host
            existingPanel.setFrame(metrics.panelWindowFrame, display: true)
            existingPanel.orderFrontRegardless()
            self.hostingView = host
            return
        }

        let newPanel = NotchFloatingPanel(
            contentRect: metrics.panelWindowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isFloatingPanel = true
        // Sit above the macOS menu bar so the black notch surface fuses seamlessly with the physical camera notch.
        newPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = true
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        newPanel.animationBehavior = .none

        let host = makeHostView(rootView: rootView, size: metrics.panelWindowFrame.size)

        newPanel.contentView = host
        newPanel.setFrame(metrics.panelWindowFrame, display: true)
        newPanel.orderFrontRegardless()

        self.panel = newPanel
        self.hostingView = host
    }

    private func makeHostView<Content: View>(rootView: Content, size: CGSize) -> NSHostingView<Content> {
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.frame = CGRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        return host
    }

    func orderOut() {
        panel?.orderOut(nil)
    }

    func closeAndRelease() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        hostingView = nil
    }
}
