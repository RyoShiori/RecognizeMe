// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenEdgeLightPanelController.swift
//  RecognizeMe
//
//  Presentation host for the self-drawn Lock-Screen Edge Light overlay.
//
//  Stacking & lifecycle invariants:
//    1. Shares the EXACT `LockScreenSpaceManager` owned by `LockScreenIslandController`
//       (CGS space absolute level 401). NEVER creates or destroys a CGS space on its own.
//    2. Uses `NonActivatingLockPanel` at `CGShieldingWindowLevel() - 1` (`2147483627`),
//       strictly below the Notch Island (`2147483628` primary, `2147483629` companion) so
//       interactive island visuals always sit on top if top-edge glow overlaps the notch band.
//    3. Borderless, transparent, `hasShadow = false`, `ignoresMouseEvents = true`,
//       `canBecomeKey = false`, `canBecomeMain = false`, `collectionBehavior = 0x151`.
//    4. Detached from the CGS space and ordered out whenever extinguished (zero residual
//       windows, zero CGS space growth across repeated show/hide cycles).
//

import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Runtime metadata exposed for inspection, logging, and automated stack verification.
nonisolated struct LockScreenEdgeLightPanelDiagnostics: Equatable, Sendable {
    let windowNumber: Int
    let windowLevel: Int
    let collectionBehaviorRawValue: UInt
    let spaceID: UInt64?
    let spaceAbsoluteLevel: Int32
    let windowFrame: CGRect
    let isVisible: Bool
    let isAttachedToSpace: Bool
    let alphaValue: CGFloat
    let ignoresMouseEvents: Bool
    let isOpaque: Bool
    let hasShadow: Bool
    let canBecomeKey: Bool
    let canBecomeMain: Bool
    let isBrightnessBoosted: Bool
    let savedPreBoostBrightness: Float?
    let layerDiagnostics: LockScreenEdgeLightLayerDiagnostics
}

/// Layer-hosted transparent `NSView` owning a single `LockScreenEdgeLightLayer`.
@MainActor
private final class EdgeLightHostView: NSView {
    let edgeLightLayer = LockScreenEdgeLightLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = edgeLightLayer
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer = edgeLightLayer
        autoresizingMask = [.width, .height]
    }

    override func makeBackingLayer() -> CALayer {
        edgeLightLayer
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeLightLayer.frame = bounds
        edgeLightLayer.setNeedsLayout()
        edgeLightLayer.layoutIfNeeded()
        CATransaction.commit()
    }
}

@MainActor
final class LockScreenEdgeLightPanelController {
    /// Exact shielding window level for Edge Light (`CGShieldingWindowLevel() - 1` == `2147483627`),
    /// strictly below Island primary (`2147483628`) and companion (`2147483629`).
    static var edgeLightShieldingLevel: Int {
        LockScreenEdgeLightSpec.edgeLightShieldingLevel
    }

    let spaceManager: LockScreenSpaceManager
    private let attachToCGSSpace: Bool
    private let brightnessController: LockScreenEdgeLightBrightnessController?

    private var panel: NonActivatingLockPanel?
    private var hostView: EdgeLightHostView?
    private var currentMetrics: LockScreenIslandMetrics
    private var currentStrength: Double = 0.0
    private var currentTint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint
    private(set) var isPrewarmed: Bool = false
    private(set) var isAttachedToSpace: Bool = false
    private(set) var isLit: Bool = false

    private var transitionGeneration: UInt64 = 0
    private var dismissCleanupTask: Task<Void, Never>?

    private static let opacityAnimationKey = "edgeLightOpacityRamp"

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    var backingLayer: LockScreenEdgeLightLayer? {
        hostView?.edgeLightLayer
    }

    init(
        spaceManager: LockScreenSpaceManager,
        attachToCGSSpace: Bool = true,
        initialMetrics: LockScreenIslandMetrics? = nil,
        brightnessController: LockScreenEdgeLightBrightnessController? = nil
    ) {
        self.spaceManager = spaceManager
        self.attachToCGSSpace = attachToCGSSpace
        self.currentMetrics = initialMetrics ?? LockScreenIslandMetrics.resolve(for: nil)
        self.brightnessController = brightnessController
    }

    /// Reclaims any stale display brightness boost persisted by a previously crashed process.
    @discardableResult
    func reclaimStaleBrightnessBoostIfNeeded() -> Float? {
        brightnessController?.reclaimStaleBoostIfNeeded()
    }

    /// Pre-builds the borderless Edge Light panel & 17-field layer tree strictly offscreen
    /// (`alphaValue = 0`, ordered out, NOT attached to the CGS space) alongside Island prewarm.
    func prewarm(metrics: LockScreenIslandMetrics? = nil) {
        if let metrics {
            currentMetrics = metrics
        } else if let validated = LockScreenIslandMetrics.resolveValidated(for: nil) {
            currentMetrics = validated
        }

        let targetFrame = currentMetrics.screenFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if panel == nil {
            buildPanel(frame: targetFrame)
        }
        if let panel, let hostView {
            panel.alphaValue = 0.0
            hostView.edgeLightLayer.opacity = 0.0
            applyExactFrame(targetFrame)
            // Pre-bake the GPU-rasterized 17-field blur texture at the typical dark-room lit width
            // (`0.85` -> `86.5 pt`) while strictly hidden so Frame 1 on lock starts at 0 ms with zero stutter.
            hostView.edgeLightLayer.applyParameters(
                strength: 0.85,
                tint: currentTint,
                insets: LockScreenEdgeLightSpec.defaultLitInset,
                menuBarHeight: resolvedMenuBarHeight(for: currentMetrics)
            )
            panel.layoutIfNeeded()
            hostView.layoutSubtreeIfNeeded()
        }

        CATransaction.commit()
        CATransaction.flush()
        isPrewarmed = (panel != nil)
    }

    /// Presents (or updates) the Edge Light overlay inside the Island's existing CGS space (`level 401`).
    /// Fail-closed: if `attachToCGSSpace` is true and the Island's CGS space is not active, refuses to
    /// allocate a new space and returns `nil`.
    @discardableResult
    func show(
        metrics: LockScreenIslandMetrics? = nil,
        strength: Double,
        tint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint,
        animated: Bool = true,
        belowIslandWindowNumber: Int? = nil
    ) -> LockScreenEdgeLightPanelDiagnostics? {
        if let metrics {
            currentMetrics = metrics
        } else if let validated = LockScreenIslandMetrics.resolveValidated(for: nil) {
            currentMetrics = validated
        }

        // Strict discipline (Requirement 1): NEVER create a second CGS space; require the Island's live space.
        if attachToCGSSpace && spaceManager.activeSpaceID == nil {
            hideImmediately()
            return nil
        }

        transitionGeneration &+= 1
        dismissCleanupTask?.cancel()
        dismissCleanupTask = nil

        currentStrength = LockScreenEdgeLightSpec.clampedUnit(strength)
        currentTint = LockScreenEdgeLightSpec.clampedUnit(tint)
        let targetFrame = currentMetrics.screenFrame
        let wasAlreadyVisible = isVisible && isLit

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if panel == nil {
            buildPanel(frame: targetFrame)
        }
        guard let panel, let hostView else {
            CATransaction.commit()
            return nil
        }

        let currentVisualOpacity: Float = isVisible
            ? (hostView.edgeLightLayer.presentation()?.opacity ?? hostView.edgeLightLayer.opacity)
            : 0.0
        hostView.edgeLightLayer.removeAnimation(forKey: Self.opacityAnimationKey)

        applyExactFrame(targetFrame)
        hostView.edgeLightLayer.applyParameters(
            strength: currentStrength,
            tint: currentTint,
            insets: LockScreenEdgeLightSpec.defaultLitInset,
            menuBarHeight: resolvedMenuBarHeight(for: currentMetrics)
        )
        hostView.edgeLightLayer.contentsScale = currentMetrics.backingScaleFactor
        panel.layoutIfNeeded()
        hostView.layoutSubtreeIfNeeded()

        // Keep `panel.alphaValue = 1.0` and set the model `edgeLightLayer.opacity = 1.0` directly:
        // - On live awake displays, WindowServer's GPU compositor runs `CABasicAnimation` at locked 60/120 Hz
        //   over the single pre-rasterized `containerLayer` texture (zero main-thread wakeups, <0.1 ms/frame).
        // - On asleep/VSync-paused lock shields, model `opacity = 1.0` guarantees it never stalls at `0.0`.
        panel.alphaValue = 1.0
        hostView.edgeLightLayer.opacity = 1.0

        if animated && !wasAlreadyVisible {
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = currentVisualOpacity
            fadeIn.toValue = Float(1.0)
            fadeIn.duration = LockScreenEdgeLightSpec.fadeInRampDurationSeconds
            fadeIn.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            fadeIn.fillMode = .backwards
            hostView.edgeLightLayer.add(fadeIn, forKey: Self.opacityAnimationKey)
        }

        if attachToCGSSpace {
            let attachedBefore = spaceManager.attachIfSpaceExists(windows: [panel])
            guard attachedBefore else {
                CATransaction.commit()
                hideImmediately()
                return nil
            }
            isAttachedToSpace = true
        }

        // Order front strictly at `CGShieldingWindowLevel() - 1` (`2147483627`), and if an Island window
        // number is provided, reinforce z-ordering strictly below the Island.
        if let islandWinNum = belowIslandWindowNumber, islandWinNum > 0 {
            panel.order(.below, relativeTo: islandWinNum)
        } else {
            panel.orderFrontRegardless()
        }

        if attachToCGSSpace {
            let attachedAfter = spaceManager.attachIfSpaceExists(windows: [panel])
            guard attachedAfter else {
                CATransaction.commit()
                hideImmediately()
                return nil
            }
            isAttachedToSpace = true
        }

        if panel.frame != targetFrame {
            applyExactFrame(targetFrame)
            panel.layoutIfNeeded()
            hostView.layoutSubtreeIfNeeded()
        }

        isLit = true

        // Temporarily boost display brightness to maximum (1.0) on a synchronized smooth S-curve;
        // `brightnessController` is idempotent and saves the user's pre-boost brightness once per lit session.
        _ = brightnessController?.boostToMaximumIfNeeded(
            displayID: resolvedDisplayID(for: currentMetrics),
            animated: animated
        )

        CATransaction.commit()
        return diagnostics()
    }

    /// Smoothly updates strength & tint while already illuminated without re-ordering or space churn.
    func updateIntensity(
        strength: Double,
        tint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint
    ) {
        currentStrength = LockScreenEdgeLightSpec.clampedUnit(strength)
        currentTint = LockScreenEdgeLightSpec.clampedUnit(tint)
        guard isLit, let hostView else { return }
        hostView.edgeLightLayer.applyParameters(
            strength: currentStrength,
            tint: currentTint,
            insets: LockScreenEdgeLightSpec.defaultLitInset,
            menuBarHeight: resolvedMenuBarHeight(for: currentMetrics)
        )
    }

    /// Updates full-screen frame & notch/menu-bar inset when display configuration changes.
    func updateMetrics(_ metrics: LockScreenIslandMetrics) {
        currentMetrics = metrics
        guard let panel, let hostView else { return }
        let targetFrame = metrics.screenFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyExactFrame(targetFrame)
        hostView.edgeLightLayer.applyParameters(
            strength: currentStrength,
            tint: currentTint,
            insets: LockScreenEdgeLightSpec.defaultLitInset,
            menuBarHeight: resolvedMenuBarHeight(for: metrics)
        )
        hostView.edgeLightLayer.contentsScale = metrics.backingScaleFactor
        panel.layoutIfNeeded()
        hostView.layoutSubtreeIfNeeded()
        if attachToCGSSpace && isLit && isVisible {
            isAttachedToSpace = spaceManager.attachIfSpaceExists(windows: [panel])
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Extinguishes Edge Light smoothly (or immediately) and strictly orders out + detaches the window
    /// so zero residual window occupies the CGS space while off.
    func hide(animated: Bool) {
        guard animated && isVisible && isLit else {
            // Even when the window dismisses immediately (e.g. unlock succeeded), glide display brightness
            // back smoothly if we were lit so eyes never experience a jarring single-frame backlight snap.
            hideImmediately(smoothBrightnessRestore: isLit)
            return
        }

        transitionGeneration &+= 1
        let gen = transitionGeneration
        isLit = false
        dismissCleanupTask?.cancel()
        dismissCleanupTask = nil

        guard let hostView else {
            hideImmediately(smoothBrightnessRestore: true)
            return
        }

        let fadeSec = LockScreenEdgeLightSpec.fadeOutRampDurationSeconds
        let startOpacity = hostView.edgeLightLayer.presentation()?.opacity ?? hostView.edgeLightLayer.opacity

        // Begin restoring the user's pre-boost display brightness smoothly in sync with the GPU fade-out.
        _ = brightnessController?.restoreIfNeeded(animated: true)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostView.edgeLightLayer.removeAnimation(forKey: Self.opacityAnimationKey)
        hostView.edgeLightLayer.opacity = 0.0
        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = startOpacity
        fadeOut.toValue = Float(0.0)
        fadeOut.duration = fadeSec
        fadeOut.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
        fadeOut.fillMode = .backwards
        hostView.edgeLightLayer.add(fadeOut, forKey: Self.opacityAnimationKey)
        CATransaction.commit()

        // Single lightweight completion timer to orderOut and detach from space 401 once the GPU fade finishes.
        dismissCleanupTask = Task { @MainActor [weak self] in
            let waitMs = max(16, Int((fadeSec * 1000.0).rounded()) + 20)
            try? await Task.sleep(for: .milliseconds(waitMs), tolerance: .milliseconds(5))
            guard !Task.isCancelled, let self, self.transitionGeneration == gen, !self.isLit else { return }
            self.orderOutAndDetachNow(restoreBrightnessImmediately: false)
        }
    }

    /// Synchronously sets opacity/alpha to 0, orders the panel out, and detaches from CGS space 401 in <=1 frame.
    /// When `smoothBrightnessRestore` is true, lets display backlight glide gently back to saved brightness
    /// instead of snapping harshly on unlock.
    func hideImmediately(smoothBrightnessRestore: Bool = false) {
        transitionGeneration &+= 1
        dismissCleanupTask?.cancel()
        dismissCleanupTask = nil
        isLit = false
        currentStrength = 0.0
        if smoothBrightnessRestore {
            _ = brightnessController?.restoreIfNeeded(animated: true)
            orderOutAndDetachNow(restoreBrightnessImmediately: false)
        } else {
            orderOutAndDetachNow(restoreBrightnessImmediately: true)
        }
    }

    /// Synchronously finishes any active or mid-glide display brightness restore (e.g. right before sleep).
    func finishPendingBrightnessRestoreSynchronously() {
        brightnessController?.forceFinishPendingRestoreSynchronously()
    }

    /// Releases the panel cleanly without tearing down the Island-owned CGS space, synchronously finishing
    /// any pending brightness restore before shutdown.
    func shutdownAndRelease() {
        hideImmediately(smoothBrightnessRestore: false)
        brightnessController?.forceFinishPendingRestoreSynchronously()
        panel?.contentView = nil
        panel?.close()
        panel = nil
        hostView = nil
        isPrewarmed = false
    }

    func diagnostics() -> LockScreenEdgeLightPanelDiagnostics? {
        guard let panel, let hostView else { return nil }
        return LockScreenEdgeLightPanelDiagnostics(
            windowNumber: panel.windowNumber,
            windowLevel: panel.level.rawValue,
            collectionBehaviorRawValue: panel.collectionBehavior.rawValue,
            spaceID: isAttachedToSpace ? spaceManager.activeSpaceID : nil,
            spaceAbsoluteLevel: spaceManager.absoluteLevel,
            windowFrame: panel.frame,
            isVisible: panel.isVisible,
            isAttachedToSpace: isAttachedToSpace,
            alphaValue: panel.isVisible ? CGFloat(hostView.edgeLightLayer.opacity) * panel.alphaValue : 0.0,
            ignoresMouseEvents: panel.ignoresMouseEvents,
            isOpaque: panel.isOpaque,
            hasShadow: panel.hasShadow,
            canBecomeKey: panel.canBecomeKey,
            canBecomeMain: panel.canBecomeMain,
            isBrightnessBoosted: brightnessController?.isBoosted ?? false,
            savedPreBoostBrightness: brightnessController?.savedBrightness,
            layerDiagnostics: hostView.edgeLightLayer.diagnostics()
        )
    }

    // MARK: - Private Construction & Cleanup

    private func orderOutAndDetachNow(restoreBrightnessImmediately: Bool) {
        if restoreBrightnessImmediately {
            _ = brightnessController?.restoreIfNeeded(animated: false)
        }
        guard let panel else {
            isAttachedToSpace = false
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostView?.edgeLightLayer.removeAnimation(forKey: Self.opacityAnimationKey)
        hostView?.edgeLightLayer.opacity = 0.0
        panel.alphaValue = 0.0
        // Order out strictly BEFORE detaching from space 401 so WindowServer never re-homes an
        // onscreen `.canJoinAllSpaces` panel into user desktop spaces mid-transition.
        panel.orderOut(nil)
        if attachToCGSSpace {
            spaceManager.detach(windows: [panel])
        }
        isAttachedToSpace = false
        CATransaction.commit()
    }

    private func buildPanel(frame: CGRect) {
        let p = NonActivatingLockPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = NSWindow.Level(rawValue: Self.edgeLightShieldingLevel)
        p.collectionBehavior = LockScreenIslandPanelController.lockScreenCollectionBehavior
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.acceptsMouseMovedEvents = false
        p.isMovable = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.alphaValue = 0.0
        p.setFrame(frame, display: false)

        let host = EdgeLightHostView(frame: CGRect(origin: .zero, size: frame.size))
        p.contentView = host

        self.panel = p
        self.hostView = host
    }

    private func applyExactFrame(_ frame: CGRect) {
        let localBounds = CGRect(origin: .zero, size: frame.size)
        if panel?.frame != frame {
            panel?.setFrame(frame, display: false)
        }
        if hostView?.frame != localBounds {
            hostView?.frame = localBounds
        }
        if hostView?.edgeLightLayer.frame != localBounds {
            hostView?.edgeLightLayer.frame = localBounds
        }
    }

    private func resolvedMenuBarHeight(for metrics: LockScreenIslandMetrics) -> CGFloat {
        switch metrics.anchorMode {
        case .physicalNotch:
            return max(LockScreenEdgeLightSpec.fallbackMenuBarHeight, metrics.notchHeight)
        case .floatingTopPill:
            return LockScreenEdgeLightSpec.fallbackMenuBarHeight
        }
    }

    private func resolvedDisplayID(for metrics: LockScreenIslandMetrics) -> CGDirectDisplayID {
        let targetFrame = metrics.screenFrame
        if let matchedScreen = NSScreen.screens.first(where: { $0.frame == targetFrame }),
           let screenNum = matchedScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(screenNum.uint32Value)
        }
        return CGMainDisplayID()
    }
}
