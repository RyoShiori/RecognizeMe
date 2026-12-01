//
//  LockScreenIslandPanelController.swift
//  RecognizeMe
//
//  Dual-window shielding presentation host for the Lock-Screen Notch Island:
//    - Primary NSPanel at `CGShieldingWindowLevel()` (`2147483628`) — island black silhouette & backdrop
//    - Companion NSPanel at `CGShieldingWindowLevel() + 1` (`2147483629`) — foreground glyphs & animations
//    - Both panels use `collectionBehavior = 0x151` (`.canJoinAllSpaces | .stationary | .ignoresCycle | .fullScreenAuxiliary`),
//      `ignoresMouseEvents = true`, `canBecomeKey = false`, `canBecomeMain = false`.
//    - Both windows are explicitly attached to the `LockScreenSpaceManager` level-401 CGS space.
//    - Fail-closed: if space attachment fails when lock-screen mode is required, both panels immediately hide.
//

import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

final class NonActivatingLockPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Prevents AppKit from clamping the lock-screen notch island below `screen.visibleFrame.maxY`
    /// (the `32 pt` menu-bar / physical notch band) during creation, `setFrame`, or lock/wake screen transitions.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Runtime metadata exposed for inspection and diagnostic logging.
nonisolated struct LockScreenPanelDiagnostics: Equatable, Sendable {
    let primaryWindowNumber: Int
    let companionWindowNumber: Int
    let primaryWindowLevel: Int
    let companionWindowLevel: Int
    let collectionBehaviorRawValue: UInt
    let spaceID: UInt64?
    let spaceAbsoluteLevel: Int32
    let anchorMode: LockScreenIslandMetrics.DisplayAnchorMode
    let windowFrame: CGRect
}

@MainActor
final class LockScreenIslandPanelController {
    /// Exact shielding window level (`CGShieldingWindowLevel()` == `2147483628`).
    static var shieldingLevel: Int {
        Int(CGShieldingWindowLevel())
    }

    /// Exact companion window level (`CGShieldingWindowLevel() + 1` == `2147483629`).
    static var companionShieldingLevel: Int {
        Int(CGShieldingWindowLevel()) + 1
    }

    /// Collection behavior bitmask (`0x151`) for lock-screen overlay panels.
    static let lockScreenCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,     // 0x001
        .stationary,           // 0x010
        .ignoresCycle,         // 0x040
        .fullScreenAuxiliary,  // 0x100
    ]

    let spaceManager: LockScreenSpaceManager
    private let attachToCGSSpace: Bool

    private var primaryPanel: NonActivatingLockPanel?
    private var companionPanel: NonActivatingLockPanel?
    private var primaryHost: NSHostingView<AnyView>?
    private var companionHost: NSHostingView<AnyView>?
    private var screenObserver: NSObjectProtocol?
    private var currentMetrics: LockScreenIslandMetrics

    var onScreenMetricsChanged: ((LockScreenIslandMetrics) -> Void)?

    var isVisible: Bool {
        (primaryPanel?.isVisible ?? false) || (companionPanel?.isVisible ?? false)
    }

    var metrics: LockScreenIslandMetrics {
        currentMetrics
    }

    init(
        spaceManager: LockScreenSpaceManager,
        attachToCGSSpace: Bool = true,
        initialMetrics: LockScreenIslandMetrics? = nil
    ) {
        self.spaceManager = spaceManager
        self.attachToCGSSpace = attachToCGSSpace
        self.currentMetrics = initialMetrics ?? LockScreenIslandMetrics.resolve(for: nil)
        observeScreenParameters()
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Shows or updates the dual-panel lock-screen island with zero first-frame positioning drift:
    ///   1. Sets exact unclamped `panelWindowFrame` (`constrainFrameRect` override + `sizingOptions = []`).
    ///   2. Forces full AppKit + SwiftUI layout and display commit while invisible (`alphaValue = 0`).
    ///   3. Attaches both panels to CGS space 401 BEFORE ordering front, then re-confirms exact frame & space.
    ///   4. Atomically reveals (`alphaValue = 1.0`) inside a disabled-actions `CATransaction` + `flush()`.
    @discardableResult
    func show<Backdrop: View, Foreground: View>(
        metrics: LockScreenIslandMetrics? = nil,
        @ViewBuilder backdrop: () -> Backdrop,
        @ViewBuilder foreground: () -> Foreground
    ) -> LockScreenPanelDiagnostics? {
        if let metrics {
            currentMetrics = metrics
        } else if let validated = LockScreenIslandMetrics.resolveValidated(for: nil) {
            currentMetrics = validated
        } else {
            return nil
        }

        let targetFrame = currentMetrics.panelWindowFrame
        let backdropRoot = AnyView(backdrop())
        let foregroundRoot = AnyView(foreground())
        let wasVisible = isVisible

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if primaryPanel == nil || companionPanel == nil {
            buildPanels(frame: targetFrame, backdropRoot: backdropRoot, foregroundRoot: foregroundRoot)
        } else {
            primaryHost?.rootView = backdropRoot
            companionHost?.rootView = foregroundRoot
            applyExactFrame(targetFrame)
        }

        guard let primary = primaryPanel, let companion = companionPanel else {
            CATransaction.commit()
            hideImmediately()
            return nil
        }

        // Hide during initial mount/re-mount until space attachment, exact frame, and SwiftUI layout
        // have ALL committed — guarantees frame 1 composites at exact notch coordinates (zero drift).
        if !wasVisible {
            primary.alphaValue = 0.0
            companion.alphaValue = 0.0
        }

        // Force synchronous AppKit + SwiftUI layout & backing display before the panel ever becomes visible.
        applyExactFrame(targetFrame)
        forceLayoutAndFlush(primary: primary, companion: companion)

        // Attach to CGS lock-screen space BEFORE ordering front so WindowServer places both windows
        // directly onto the lock-screen space from frame 1 (never flashing on the desktop space first).
        if attachToCGSSpace {
            let attachedBeforeOrder = spaceManager.attach(windows: [primary, companion])
            if !attachedBeforeOrder {
                CATransaction.commit()
                hideImmediately()
                return nil
            }
        }

        // Order primary first, then companion +1 immediately above it (still alpha=0 on cold mount).
        primary.orderFrontRegardless()
        companion.orderFrontRegardless()

        if attachToCGSSpace {
            let attachedAfterOrder = spaceManager.attach(windows: [primary, companion])
            if !attachedAfterOrder {
                CATransaction.commit()
                hideImmediately()
                return nil
            }
        }

        // Re-assert exact frame after orderFront in case WindowServer adjusted bounds on space entry,
        // flush the backing layer tree, then reveal atomically.
        if primary.frame != targetFrame || companion.frame != targetFrame {
            applyExactFrame(targetFrame)
            forceLayoutAndFlush(primary: primary, companion: companion)
        }

        primary.alphaValue = 1.0
        companion.alphaValue = 1.0
        CATransaction.commit()
        CATransaction.flush()

        return diagnostics()
    }

    /// Updates frames when screen parameters change (e.g., plugging/unplugging an external display).
    func updateMetrics(_ metrics: LockScreenIslandMetrics) {
        currentMetrics = metrics
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyExactFrame(metrics.panelWindowFrame)
        if let primary = primaryPanel, let companion = companionPanel {
            forceLayoutAndFlush(primary: primary, companion: companion)
            if attachToCGSSpace && isVisible {
                _ = spaceManager.attach(windows: [primary, companion])
            }
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Immediately orders both panels off screen and detaches them from the CGS space.
    func hideImmediately() {
        if let primary = primaryPanel, let companion = companionPanel {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            companion.alphaValue = 0.0
            primary.alphaValue = 0.0
            if attachToCGSSpace {
                spaceManager.detach(windows: [primary, companion])
            }
            companion.orderOut(nil)
            primary.orderOut(nil)
            CATransaction.commit()
            CATransaction.flush()
        }
    }

    /// Releases windows and tears down the underlying CGS space cleanly.
    func shutdownAndRelease() {
        hideImmediately()
        companionPanel?.contentView = nil
        primaryPanel?.contentView = nil
        companionPanel?.close()
        primaryPanel?.close()
        companionPanel = nil
        primaryPanel = nil
        companionHost = nil
        primaryHost = nil
        _ = spaceManager.teardown()
    }

    func diagnostics() -> LockScreenPanelDiagnostics? {
        guard let primary = primaryPanel, let companion = companionPanel else { return nil }
        return LockScreenPanelDiagnostics(
            primaryWindowNumber: primary.windowNumber,
            companionWindowNumber: companion.windowNumber,
            primaryWindowLevel: primary.level.rawValue,
            companionWindowLevel: companion.level.rawValue,
            collectionBehaviorRawValue: primary.collectionBehavior.rawValue,
            spaceID: spaceManager.activeSpaceID,
            spaceAbsoluteLevel: spaceManager.absoluteLevel,
            anchorMode: currentMetrics.anchorMode,
            windowFrame: primary.frame
        )
    }

    // MARK: - Private Construction

    private func buildPanels(
        frame: CGRect,
        backdropRoot: AnyView,
        foregroundRoot: AnyView
    ) {
        let primary = makePanel(frame: frame, level: Self.shieldingLevel)
        let companion = makePanel(frame: frame, level: Self.companionShieldingLevel)

        let pHost = makeHostView(rootView: backdropRoot, size: frame.size)
        let cHost = makeHostView(rootView: foregroundRoot, size: frame.size)

        primary.contentView = pHost
        companion.contentView = cHost
        primary.setFrame(frame, display: false)
        companion.setFrame(frame, display: false)

        self.primaryPanel = primary
        self.companionPanel = companion
        self.primaryHost = pHost
        self.companionHost = cHost
    }

    private func applyExactFrame(_ frame: CGRect) {
        let localBounds = CGRect(origin: .zero, size: frame.size)
        primaryPanel?.setFrame(frame, display: false)
        companionPanel?.setFrame(frame, display: false)
        primaryHost?.frame = localBounds
        companionHost?.frame = localBounds
    }

    private func forceLayoutAndFlush(primary: NonActivatingLockPanel, companion: NonActivatingLockPanel) {
        primary.layoutIfNeeded()
        primaryHost?.layoutSubtreeIfNeeded()
        companion.layoutIfNeeded()
        companionHost?.layoutSubtreeIfNeeded()
        primary.displayIfNeeded()
        companion.displayIfNeeded()
    }

    private func makePanel(frame: CGRect, level: Int) -> NonActivatingLockPanel {
        let panel = NonActivatingLockPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: level)
        panel.collectionBehavior = Self.lockScreenCollectionBehavior
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.setFrame(frame, display: false)
        return panel
    }

    private func makeHostView(rootView: AnyView, size: CGSize) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: rootView)
        // Critical: prevent NSHostingView from installing min/max/intrinsic window sizing constraints
        // that fight `panel.setFrame` and cause a first-frame vertical/horizontal jump on lock screen!
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        host.frame = CGRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        return host
    }

    private func observeScreenParameters() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Ignore unsettled transient display ticks; only push validated notch geometry.
                guard let updated = LockScreenIslandMetrics.resolveValidated(for: nil) else { return }
                self.updateMetrics(updated)
                self.onScreenMetricsChanged?(updated)
            }
        }
    }
}
