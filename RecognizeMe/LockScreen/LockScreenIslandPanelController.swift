// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenIslandPanelController.swift
//  RecognizeMe
//
//  Dual-window shielding presentation host for the Lock-Screen Notch Island:
//    - Primary NSPanel at `CGShieldingWindowLevel()` (`2147483628`) — island black silhouette & backdrop.
//      Uses standard WindowServer window shadow (`hasShadow = true`) with ZERO in-layer CALayer shadow animation
//      (Report 67 §2 & 2026-12-02 brief).
//    - Companion NSPanel at `CGShieldingWindowLevel() + 1` (`2147483629`) — foreground glyphs (`hasShadow = false`).
//    - Both panels use `collectionBehavior = 0x151` (`.canJoinAllSpaces | .stationary | .ignoresCycle | .fullScreenAuxiliary`),
//      `ignoresMouseEvents = true`, `canBecomeKey = false`, `canBecomeMain = false`.
//    - Startup prewarming (`prewarm(...)`): pre-builds both panels, SwiftUI hosts, lock glyph hierarchy, and
//      biometric `.ca` stage offscreen (`alphaValue = 0`, ordered out) so first lock eliminates the ~70 ms
//      cold creation delay (Report 67 §12) and matches warm locks well within ±20 ms.
//    - Instantaneous show/hide (`alpha 0->1` / `1->0` in <=1 frame via disabled-actions `CATransaction` + `flush()`).
//    - Fail-closed: if space attachment fails when lock-screen mode is required, both panels immediately hide.
//

import AppKit
import CoreGraphics
@preconcurrency import ObjectiveC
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
    let primaryHasWindowShadow: Bool
    let companionHasWindowShadow: Bool
    let wasPrewarmed: Bool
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
    private var primaryHost: NSView?
    private var companionHost: NSView?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    private var currentMetrics: LockScreenIslandMetrics
    private(set) var isPrewarmed: Bool = false
    private(set) var lastFailure: IslandPresentationFailure? = nil

    var onScreenMetricsChanged: ((LockScreenIslandMetrics) -> Void)?

    var isVisible: Bool {
        (primaryPanel?.isVisible ?? false) || (companionPanel?.isVisible ?? false)
    }

    var metrics: LockScreenIslandMetrics {
        currentMetrics
    }

    var primaryHasWindowShadow: Bool {
        primaryPanel?.hasShadow ?? false
    }

    var companionHasWindowShadow: Bool {
        companionPanel?.hasShadow ?? false
    }

    /// Exposes root backing layer for presentation-layer / shadow-opacity verification audits.
    var primaryBackingLayer: CALayer? {
        primaryHost?.layer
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

    /// Pre-builds both `NonActivatingLockPanel` instances, their `NSHostingView` subtrees, SF Symbol lock
    /// layer tree, and biometric `.ca` stage while strictly hidden (`alphaValue = 0`, ordered out).
    /// Eliminates the ~70 ms cold-start panel/layer creation delay on the first lock (Report 67 §12).
    func prewarm<Backdrop: View, Foreground: View>(
        metrics: LockScreenIslandMetrics? = nil,
        @ViewBuilder backdrop: () -> Backdrop,
        @ViewBuilder foreground: () -> Foreground
    ) {
        if let metrics {
            currentMetrics = metrics
        } else if let validated = LockScreenIslandMetrics.resolveValidated(for: nil) {
            currentMetrics = validated
        }

        let targetFrame = currentMetrics.panelWindowFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if primaryPanel == nil || companionPanel == nil {
            buildPanels(
                frame: targetFrame,
                backdropRoot: backdrop(),
                foregroundRoot: foreground()
            )
        }

        if let primary = primaryPanel, let companion = companionPanel {
            primary.alphaValue = 0.0
            companion.alphaValue = 0.0
            applyExactFrame(targetFrame)
            forceLayoutAndFlush(primary: primary, companion: companion)
            // Attach both permanent lock-screen panels exclusively to the prepared CGS space while
            // still offscreen so they never inherit user desktop space membership on first orderFront.
            if attachToCGSSpace {
                _ = spaceManager.attachIfSpaceExists(windows: [primary, companion])
            }
        }

        CATransaction.commit()
        CATransaction.flush()
        isPrewarmed = (primaryPanel != nil && companionPanel != nil)
    }

    /// Re-runs synchronous hidden layout/display commit (used during prewarm warm-up pass for lock glyph layers).
    func flushHiddenLayout() {
        guard let primary = primaryPanel, let companion = companionPanel else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        forceLayoutAndFlush(primary: primary, companion: companion)
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Re-attaches prewarmed offscreen island panels to the active CGS lock-screen space after
    /// console reactivation (Fast User Switching) so the next lock mounts in <= 1 frame.
    func reattachOffscreenPanelsToSpaceIfNeeded() {
        guard attachToCGSSpace, let primary = primaryPanel, let companion = companionPanel else { return }
        _ = spaceManager.attach(windows: [primary, companion])
    }

    /// Shows or updates the dual-panel lock-screen island instantaneously (<=1 frame, zero fade, zero first-frame drift):
    ///   1. Validates notch geometry (`resolveValidated`), refusing to present a drifting placeholder frame.
    ///   2. Reuses prewarmed panels & persistent `@Observable`-bound SwiftUI hosts (avoiding rootView rebuild latency).
    ///   3. Forces synchronous AppKit + SwiftUI layout and display commit while invisible (`alphaValue = 0`).
    ///   4. Attaches both panels to CGS space 401 BEFORE ordering front, then re-confirms exact frame & space.
    ///   5. Atomically reveals (`alphaValue = 1.0`) inside a disabled-actions `CATransaction` + `flush()`.
    @discardableResult
    func show<Backdrop: View, Foreground: View>(
        metrics: LockScreenIslandMetrics? = nil,
        @ViewBuilder backdrop: () -> Backdrop,
        @ViewBuilder foreground: () -> Foreground
    ) -> LockScreenPanelDiagnostics? {
        lastFailure = nil
        if let metrics {
            currentMetrics = metrics
        } else {
            switch LockScreenIslandMetrics.resolveValidatedWithDiagnostics(for: nil) {
            case .success(let validated):
                currentMetrics = validated
            case .failure(let error):
                lastFailure = error
                return nil
            }
        }

        let targetFrame = currentMetrics.panelWindowFrame
        let wasVisible = isVisible

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if primaryPanel == nil || companionPanel == nil {
            buildPanels(
                frame: targetFrame,
                backdropRoot: backdrop(),
                foregroundRoot: foreground()
            )
        } else {
            applyExactFrame(targetFrame)
        }

        guard let primary = primaryPanel, let companion = companionPanel else {
            lastFailure = IslandPresentationFailure(
                category: .panel,
                code: .panelAllocationFailed,
                detail: "primaryNil=\(primaryPanel == nil) companionNil=\(companionPanel == nil)"
            )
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

        // Force synchronous AppKit + SwiftUI layout & backing display before the panel becomes visible.
        applyExactFrame(targetFrame)
        forceLayoutAndFlush(primary: primary, companion: companion)

        // Attach to CGS lock-screen space BEFORE ordering front so WindowServer places both windows
        // directly onto the lock-screen space from frame 1 (never flashing on the desktop space first).
        if attachToCGSSpace {
            let attachedBeforeOrder = spaceManager.attach(windows: [primary, companion])
            if !attachedBeforeOrder {
                lastFailure = spaceManager.lastFailure ?? IslandPresentationFailure(
                    category: .cgsSpace,
                    code: .cgsSpaceAttachFailed,
                    detail: "stage=before_order level=\(spaceManager.absoluteLevel)"
                )
                CATransaction.commit()
                hideImmediately()
                return nil
            }
        }

        // Order primary first, then companion +1 immediately above it (still alpha=0 on mount).
        primary.orderFrontRegardless()
        companion.orderFrontRegardless()

        if attachToCGSSpace {
            let attachedAfterOrder = spaceManager.attach(windows: [primary, companion])
            if !attachedAfterOrder {
                lastFailure = spaceManager.lastFailure ?? IslandPresentationFailure(
                    category: .cgsSpace,
                    code: .cgsSpaceAttachFailed,
                    detail: "stage=after_order level=\(spaceManager.absoluteLevel)"
                )
                CATransaction.commit()
                hideImmediately()
                return nil
            }
        }

        // Re-assert exact frame after orderFront in case WindowServer adjusted bounds on space entry,
        // flush the backing layer tree, invalidate WindowServer shadow, then reveal atomically in <=1 frame.
        if primary.frame != targetFrame || companion.frame != targetFrame {
            applyExactFrame(targetFrame)
            forceLayoutAndFlush(primary: primary, companion: companion)
        }

        primary.alphaValue = 1.0
        companion.alphaValue = 1.0
        primary.invalidateShadow()
        CATransaction.commit()
        CATransaction.flush()

        guard primary.isVisible && companion.isVisible else {
            lastFailure = IslandPresentationFailure(
                category: .panel,
                code: .panelNotVisibleAfterShow,
                detail: "primaryVisible=\(primary.isVisible) companionVisible=\(companion.isVisible) primaryWin=\(primary.windowNumber) companionWin=\(companion.windowNumber)"
            )
            hideImmediately()
            return nil
        }

        return diagnostics()
    }

    /// Requests WindowServer to refresh the standard window shadow after dynamic pill-silhouette geometry updates.
    func invalidatePrimaryShadow() {
        guard let primary = primaryPanel, primary.isVisible else { return }
        primary.invalidateShadow()
    }

    /// Updates frames when screen parameters change (e.g., plugging/unplugging an external display).
    func updateMetrics(_ metrics: LockScreenIslandMetrics) {
        currentMetrics = metrics
        let targetFrame = metrics.panelWindowFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyExactFrame(targetFrame)
        if let primary = primaryPanel, let companion = companionPanel {
            forceLayoutAndFlush(primary: primary, companion: companion)
            if attachToCGSSpace && isVisible {
                _ = spaceManager.attach(windows: [primary, companion])
            }
            if primary.isVisible {
                primary.invalidateShadow()
            }
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Immediately hides both panels in <=1 frame (`alphaValue = 0`, ordered out) while keeping them
    /// permanently and exclusively attached to the lock-screen CGS space across lock/unlock cycles
    /// (zero CGS space transitions on unlock; detaching a live `.canJoinAllSpaces` window causes
    /// WindowServer to re-assign it into all user desktop spaces). Full detach runs in `shutdownAndRelease()`.
    func hideImmediately() {
        if let primary = primaryPanel, let companion = companionPanel {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            companion.alphaValue = 0.0
            primary.alphaValue = 0.0
            companion.orderOut(nil)
            primary.orderOut(nil)
            CATransaction.commit()
            CATransaction.flush()
        }
    }

    /// Releases windows and tears down the underlying CGS space cleanly.
    func shutdownAndRelease() {
        hideImmediately()
        if attachToCGSSpace {
            let livePanels = [primaryPanel, companionPanel].compactMap { $0 }
            if !livePanels.isEmpty {
                spaceManager.detach(windows: livePanels)
            }
        }
        companionPanel?.contentView = nil
        primaryPanel?.contentView = nil
        companionPanel?.close()
        primaryPanel?.close()
        companionPanel = nil
        primaryPanel = nil
        companionHost = nil
        primaryHost = nil
        isPrewarmed = false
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
            windowFrame: primary.frame,
            primaryHasWindowShadow: primary.hasShadow,
            companionHasWindowShadow: companion.hasShadow,
            wasPrewarmed: isPrewarmed
        )
    }

    // MARK: - Private Construction

    private func buildPanels<Backdrop: View, Foreground: View>(
        frame: CGRect,
        backdropRoot: Backdrop,
        foregroundRoot: Foreground
    ) {
        // Primary silhouette panel uses standard WindowServer window shadow (`hasShadow = true`, Report 67 §2);
        // companion foreground glyph panel disables window shadow (`hasShadow = false`) so glyphs do not double-cast.
        let primary = makePanel(frame: frame, level: Self.shieldingLevel, hasShadow: true)
        let companion = makePanel(frame: frame, level: Self.companionShieldingLevel, hasShadow: false)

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
        if primaryPanel?.frame != frame {
            primaryPanel?.setFrame(frame, display: false)
        }
        if companionPanel?.frame != frame {
            companionPanel?.setFrame(frame, display: false)
        }
        if primaryHost?.frame != localBounds {
            primaryHost?.frame = localBounds
        }
        if companionHost?.frame != localBounds {
            companionHost?.frame = localBounds
        }
    }

    private func forceLayoutAndFlush(primary: NonActivatingLockPanel, companion: NonActivatingLockPanel) {
        primary.layoutIfNeeded()
        primaryHost?.layoutSubtreeIfNeeded()
        companion.layoutIfNeeded()
        companionHost?.layoutSubtreeIfNeeded()
        primary.displayIfNeeded()
        companion.displayIfNeeded()
    }

    private func makePanel(frame: CGRect, level: Int, hasShadow: Bool) -> NonActivatingLockPanel {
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
        panel.hasShadow = hasShadow
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.setFrame(frame, display: false)
        return panel
    }

    private func makeHostView<Content: View>(rootView: Content, size: CGSize) -> NSHostingView<Content> {
        let host = NSHostingView(rootView: rootView)
        // Critical: prevent NSHostingView from installing min/max/intrinsic window sizing constraints
        // that fight `panel.setFrame` and cause a first-frame vertical/horizontal jump on lock screen!
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        host.layer?.shadowOpacity = 0.0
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
