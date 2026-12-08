// SPDX-License-Identifier: GPL-3.0-only
//
//  NotchPanelController.swift
//  RecognizeMe
//
//  Manages the floating, borderless, non-activating `NSPanel` anchored flush under the
//  MacBook physical notch (or screen top-center on non-notch/external displays):
//    - Interactive (with first-mouse click support) while expanded so the top-right close control works even when unfocused
//    - Automatically switches to mouse-passthrough (`ignoresMouseEvents = true`) while retracted or saving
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

/// Ensures single-click button actions inside the non-activating Notch panel fire immediately
/// even when another application currently owns keyboard focus.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
final class NotchPanelController {
    private var panel: NotchFloatingPanel?
    private var hostingView: NSView?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func setIgnoresMouseEvents(_ ignored: Bool) {
        panel?.ignoresMouseEvents = ignored
    }

    func show<Content: View>(
        metrics: NotchPanelMetrics,
        ignoresMouseEvents: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        let rootView = content()

        if let existingPanel = panel, let existingHost = hostingView as? FirstMouseHostingView<Content> {
            existingHost.rootView = rootView
            existingPanel.ignoresMouseEvents = ignoresMouseEvents
            existingPanel.setFrame(metrics.panelWindowFrame, display: true)
            existingPanel.orderFrontRegardless()
            return
        }

        if let existingPanel = panel {
            let host = makeHostView(rootView: rootView, size: metrics.panelWindowFrame.size)
            existingPanel.contentView = host
            existingPanel.ignoresMouseEvents = ignoresMouseEvents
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
        newPanel.ignoresMouseEvents = ignoresMouseEvents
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

    private func makeHostView<Content: View>(rootView: Content, size: CGSize) -> FirstMouseHostingView<Content> {
        let host = FirstMouseHostingView(rootView: rootView)
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.frame = CGRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        return host
    }

    func orderOut() {
        panel?.ignoresMouseEvents = true
        panel?.orderOut(nil)
    }

    func closeAndRelease() {
        panel?.ignoresMouseEvents = true
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        hostingView = nil
    }
}
