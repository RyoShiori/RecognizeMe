// SPDX-License-Identifier: GPL-3.0-only
//
//  TutorialAnimationView.swift
//  RecognizeMe
//
//  `CAPackage` + `CAStateController` host for `faceAnimation_03.ca`.
//
//  - Loads `faceAnimation_03.ca` via `CAPackage` (`kCAPackageTypeCAMLBundle`).
//  - Masks a solid `tintFillLayer` (`NSColor.labelColor`) using `package.rootLayer`.
//  - Scales by `(height / 175.0) * 0.4` and positions `rootLayer` in macOS y-up coordinates.
//  - Drives the `Root Layer` state machine (`Start -> ... -> Finish`) and loops via
//    `playing -> dwelling -> rewinding -> playing`.
//

import AppKit
import QuartzCore
import SwiftUI

struct TutorialAnimationView: NSViewRepresentable {
    /// Whether the CAML state machine is actively playing.
    var isAnimated: Bool = true

    /// Container height (`131.25 pt` in SplitLayout, `175.0 pt` in FullBleed).
    var height: CGFloat = TutorialLayoutConstants.iconContainerHeight

    /// Dwell pause at terminal state `"Finish"` before rewinding.
    var dwellDuration: Duration = TutorialLayoutConstants.animationDwellDuration

    /// Optional static state override (e.g. `"Left"` or `"Up"`) for snapshot verification.
    /// When `nil` (normal runtime), plays the live looping state machine.
    var staticPreviewState: String? = nil

    /// Optional explicit URL to `faceAnimation_03.ca` (defaults to `Bundle.main`).
    var packageURL: URL? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(dwellDuration: dwellDuration)
    }

    func makeNSView(context: Context) -> AnimationContainerNSView {
        let view = AnimationContainerNSView(height: height)
        context.coordinator.configure(view: view, packageURL: resolvedPackageURL)
        applyPlaybackState(in: context.coordinator, view: view)
        return view
    }

    func updateNSView(_ nsView: AnimationContainerNSView, context: Context) {
        nsView.updateMetrics(height: height)
        nsView.refreshTintColor()
        context.coordinator.dwellDuration = dwellDuration
        applyPlaybackState(in: context.coordinator, view: nsView)
    }

    static func dismantleNSView(_ nsView: AnimationContainerNSView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    // MARK: - Helpers

    private var resolvedPackageURL: URL? {
        if let packageURL { return packageURL }
        if let bundleURL = Bundle.main.url(
            forResource: TutorialLayoutConstants.animationResourceName,
            withExtension: TutorialLayoutConstants.animationResourceExtension
        ) {
            return bundleURL
        }
        return Bundle.main.url(
            forResource: TutorialLayoutConstants.animationResourceName,
            withExtension: TutorialLayoutConstants.animationResourceExtension,
            subdirectory: "Resources"
        )
    }

    private func applyPlaybackState(in coordinator: Coordinator, view: AnimationContainerNSView) {
        if let staticState = staticPreviewState {
            coordinator.jumpToStaticState(named: staticState)
        } else if isAnimated {
            coordinator.startPlayingIfNeeded()
        } else {
            coordinator.stopAtNeutralFrame()
        }
        view.needsLayout = true
    }

    // MARK: - Container NSView

    final class AnimationContainerNSView: NSView {
        private let tintFillLayer = CALayer()
        private(set) var packageLayer: CALayer?
        private var containerHeight: CGFloat

        init(height: CGFloat) {
            self.containerHeight = height
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = false
            tintFillLayer.backgroundColor = resolvedLabelCGColor()
            layer?.addSublayer(tintFillLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var isFlipped: Bool {
            // Keep macOS native y-up coordinate space to match `faceAnimation_03.ca` (`geometryFlipped = false`).
            false
        }

        func installPackageLayer(_ rootLayer: CALayer) {
            packageLayer?.removeFromSuperlayer()
            packageLayer = rootLayer

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rootLayer.isGeometryFlipped = false
            rootLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            tintFillLayer.mask = rootLayer
            CATransaction.commit()

            needsLayout = true
            layoutSubtreeIfNeeded()
        }

        func updateMetrics(height: CGFloat) {
            guard containerHeight != height else { return }
            containerHeight = height
            needsLayout = true
        }

        func refreshTintColor() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tintFillLayer.backgroundColor = resolvedLabelCGColor()
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            refreshTintColor()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let scale = window?.backingScaleFactor {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tintFillLayer.contentsScale = scale
                packageLayer?.contentsScale = scale
                CATransaction.commit()
            }
            refreshTintColor()
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tintFillLayer.frame = bounds

            if let rootLayer = packageLayer {
                let ratio = containerHeight / CGFloat(FaceGlyphGeometry.referenceContainerHeight)
                let layerScale = ratio * CGFloat(FaceGlyphGeometry.baseLayerScale)
                let centerOffsetY = ratio * CGFloat(FaceGlyphGeometry.baseCenterOffsetY)

                rootLayer.transform = CATransform3DMakeScale(layerScale, layerScale, 1.0)
                // In y-up macOS coordinates, shifting the 1088x1088 root anchor DOWN by `centerOffsetY`
                // places the `face` layer (at y=775, +231 above anchor) at `midY - 5.70 pt`, matching
                // `FaceGlyphView` (`midY + 5.70 pt` in SwiftUI y-down) with zero vertical jump.
                rootLayer.position = CGPoint(x: bounds.midX, y: bounds.midY - centerOffsetY)
            }
            CATransaction.commit()
        }

        private func resolvedLabelCGColor() -> CGColor {
            var color = NSColor.labelColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                color = NSColor.labelColor.cgColor
            }
            return color
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject {
        enum Phase {
            case idle
            case playing
            case dwelling
            case rewinding
        }

        var dwellDuration: Duration

        private var loadedPackage: LoadedCAPackage?
        nonisolated(unsafe) private var stateController: AnyObject?
        private var packageLayer: CALayer?
        private var phase: Phase = .idle
        nonisolated(unsafe) private var dwellTask: Task<Void, Never>?

        init(dwellDuration: Duration) {
            self.dwellDuration = dwellDuration
            super.init()
        }

        deinit {
            dwellTask?.cancel()
            if let controller = stateController {
                // `CAStateController.delegate` is `assign` (unretained); clear synchronously before `self` frees.
                CAPackageBridge.clearDelegate(on: controller)
                if Thread.isMainThread {
                    CAPackageBridge.cancelTimers(on: controller)
                } else {
                    nonisolated(unsafe) let retainedController = controller
                    DispatchQueue.main.async {
                        CAPackageBridge.cancelTimers(on: retainedController)
                    }
                }
            }
        }

        func configure(view: AnimationContainerNSView, packageURL: URL?) {
            guard packageLayer == nil,
                  let url = packageURL,
                  let loaded = CAPackageBridge.loadCAMLBundle(at: url) else {
                return
            }
            self.loadedPackage = loaded
            self.packageLayer = loaded.rootLayer
            view.installPackageLayer(loaded.rootLayer)

            self.stateController = CAPackageBridge.makeStateController(layer: loaded.rootLayer, delegate: self)
        }

        func startPlayingIfNeeded() {
            guard phase == .idle,
                  let controller = stateController,
                  let layer = packageLayer,
                  let startState = CAPackageBridge.state(
                      named: TutorialLayoutConstants.animationStartStateName,
                      on: layer
                  ) else {
                return
            }
            phase = .playing
            CAPackageBridge.setInitialStates(
                of: layer,
                using: controller,
                transitionSpeed: TutorialLayoutConstants.animationTransitionSpeed
            )
            CAPackageBridge.setState(
                startState,
                of: layer,
                using: controller,
                transitionSpeed: TutorialLayoutConstants.animationTransitionSpeed
            )
        }

        func jumpToStaticState(named stateName: String) {
            dwellTask?.cancel()
            dwellTask = nil
            phase = .idle
            guard let controller = stateController, let layer = packageLayer else { return }
            CAPackageBridge.cancelTimers(on: controller)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            if let target = CAPackageBridge.state(named: stateName, on: layer) {
                // 3-arg with speed 0 sets exact model pose without scheduling nextDelay timers.
                CAPackageBridge.setState(target, of: layer, using: controller, transitionSpeed: 0.0)
            }
            CATransaction.commit()
        }

        func stopAtNeutralFrame() {
            dwellTask?.cancel()
            dwellTask = nil
            phase = .idle
            guard let controller = stateController, let layer = packageLayer else { return }
            CAPackageBridge.cancelTimers(on: controller)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            CAPackageBridge.setInitialStates(of: layer, using: controller, transitionSpeed: 0.0)
            CATransaction.commit()
        }

        func teardown() {
            dwellTask?.cancel()
            dwellTask = nil
            phase = .idle
            if let controller = stateController {
                CAPackageBridge.clearDelegate(on: controller)
                CAPackageBridge.cancelTimers(on: controller)
            }
            packageLayer?.removeAllAnimations()
            stateController = nil
            packageLayer = nil
            loadedPackage = nil
        }

        // MARK: - `CAStateControllerDelegate`

        @objc(stateController:transitionDidStop:completed:)
        func stateController(
            _ controller: AnyObject,
            transitionDidStop transition: AnyObject,
            completed: Bool
        ) {
            guard completed, let layer = packageLayer else { return }
            let endpoints = CAPackageBridge.transitionEndpoints(transition)

            switch phase {
            case .playing:
                guard endpoints.to == TutorialLayoutConstants.animationTerminalStateName else { return }
                phase = .dwelling
                dwellTask?.cancel()
                let sleepDuration = dwellDuration
                dwellTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: sleepDuration)
                    guard !Task.isCancelled,
                          let self,
                          self.phase == .dwelling,
                          let controller = self.stateController,
                          let layer = self.packageLayer else {
                        return
                    }
                    self.phase = .rewinding
                    CAPackageBridge.setInitialStates(
                        of: layer,
                        using: controller,
                        transitionSpeed: TutorialLayoutConstants.animationTransitionSpeed
                    )
                }

            case .dwelling, .idle:
                return

            case .rewinding:
                // `setInitialStatesOfLayer` fires transitions from each inherited state;
                // matching `fromState == "Finish"` triggers replay once.
                guard endpoints.from == TutorialLayoutConstants.animationTerminalStateName else { return }
                phase = .playing
                if let startState = CAPackageBridge.state(
                    named: TutorialLayoutConstants.animationStartStateName,
                    on: layer
                ) {
                    CAPackageBridge.setState(
                        startState,
                        of: layer,
                        using: controller,
                        transitionSpeed: TutorialLayoutConstants.animationTransitionSpeed
                    )
                }
            }
        }
    }
}
