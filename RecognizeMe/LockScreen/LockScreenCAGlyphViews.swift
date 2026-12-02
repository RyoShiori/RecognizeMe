// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenCAGlyphViews.swift
//  RecognizeMe
//
//  Right-wing biometric glyph stage for the Lock-Screen Notch Island:
//
//    - 2 global rings (`ring0`: N=1 fast axis `(1,-1,0)/√2`; `ring1`: N=0 fast axis `(-1,-1,0)/√2`)
//      x 4 shared quadrants (`q = 0...3`, each 9-control-point `UniformCubicBSpline`) = 8 vector
//      `CAShapeLayer` instances projected in 3D perspective from `LAUIDualRingAnimator`.
//    - State behavior:
//        * `.idleBreathing` (view 0 -> t=0): stationary rings (`updater == .none`), radius `0.5210`,
//          radial/color interpolation (`ring0 α=0`, `ring1 α=1`).
//        * `.authenticating` (view 1 -> t=1): stationary rings (`updater == .none`), radius `0.9436`,
//          facial features visible inside the ring.
//        * `.spinner` (view 2 -> t=3 or t=4 if Reduce Motion/Transparency):
//          - `reduceBlur == false` (t=3): dual-ring 3D quaternion rotation (`562.5 / 1200 ms`, `2400 ms`
//            4-stop color band for `style = 0`).
//          - `reduceBlur == true` (t=4): single-ring `coplanar<false>` Z-axis `(0,0,-1)` `1000 ms` rotation.
//        * `.converging` (view 5 -> t=4): single-ring `coplanar<false>` Z-axis `1000 ms` rotation.
//        * `.success` (view 3 -> t=5): immediate ring stop, quaternion ease to identity, success color,
//          and concentric checkmark stroke revealed on the same frame.
//        * `.failure` (view 4 -> t=0): immediate ring stop, quaternion ease to identity, and horizontal
//          `CAAnimationGroup` shake.
//        * `.carousel`: `5.50 s` Face <-> Fingerprint loop (20 vector ridges from `touch_ID_animation.ca`
//          with padded transparent CoreImage `CIGaussianBlur`).
//        * `.finishing` (view 6/7 -> t=5/6): stops rings (or runs one-shot `coplanar<true>` <=1000 ms if exiting coplanar).
//

import AppKit
import CoreGraphics
import CoreImage
import Foundation
import QuartzCore
import simd
import SwiftUI

// MARK: - Asset Locator

nonisolated enum LockScreenAssetLocator {
    /// Optional explicit directory override (used by standalone test drivers / verification scripts).
    nonisolated(unsafe) static var overrideDirectory: URL? = nil

    static func url(forCA name: String) -> URL? {
        #if DEBUG
        if let overrideDirectory {
            let direct = overrideDirectory.appendingPathComponent("\(name).ca", isDirectory: true)
            if FileManager.default.fileExists(atPath: direct.path) { return direct }
        }
        if let envDir = ProcessInfo.processInfo.environment["RECOGNIZEME_CA_DIR"] {
            let envURL = URL(fileURLWithPath: envDir).appendingPathComponent("\(name).ca", isDirectory: true)
            if FileManager.default.fileExists(atPath: envURL.path) { return envURL }
        }
        #endif
        if let bundleSub = Bundle.main.url(forResource: name, withExtension: "ca", subdirectory: "LockScreenCA") {
            return bundleSub
        }
        if let bundleRoot = Bundle.main.url(forResource: name, withExtension: "ca") {
            return bundleRoot
        }
        #if DEBUG
        let exeDir = Bundle.main.bundleURL.deletingLastPathComponent()
        let sibling = exeDir.appendingPathComponent("LockScreenCA/\(name).ca", isDirectory: true)
        if FileManager.default.fileExists(atPath: sibling.path) { return sibling }
        #endif
        return nil
    }
}

// MARK: - Right-Wing Biometric Glyph Stage (True 3D Dual-Ring Spline + Touch ID + Completion)

nonisolated enum BiometricStageMode: Equatable, Sendable {
    case idleBreathing
    case authenticating
    case spinner
    case converging
    case success
    case failure
    case carousel
    case fingerprintOnly
    case finishing
    case hidden
}

struct BiometricGlyphCAStageView: NSViewRepresentable {
    var mode: BiometricStageMode
    var shakeNonce: UInt64
    var glyphDiameter: CGFloat = 19.0
    var glyphStyle: LAUIGlyphStyle = .recognizeMeDefault
    var reduceBlurOverride: Bool? = nil
    var deterministicTime: TimeInterval? = nil
    var deterministicAnimator: LAUIDualRingAnimator? = nil
    var onShakeApplied: ((BuiltLAUIShakeAnimation) -> Void)? = nil

    func makeNSView(context: Context) -> BiometricGlyphStageNSView {
        let isLive = (deterministicTime == nil && deterministicAnimator == nil)
        let view: BiometricGlyphStageNSView
        if isLive, let pooled = BiometricGlyphStageNSView.checkoutPrewarmed(
            glyphDiameter: glyphDiameter,
            style: glyphStyle,
            reduceBlurOverride: reduceBlurOverride
        ) {
            view = pooled
        } else {
            view = BiometricGlyphStageNSView(
                glyphDiameter: glyphDiameter,
                style: glyphStyle,
                reduceBlurOverride: reduceBlurOverride
            )
        }
        view.onShakeApplied = onShakeApplied
        view.apply(
            mode: mode,
            shakeNonce: shakeNonce,
            style: glyphStyle,
            reduceBlurOverride: reduceBlurOverride,
            deterministicTime: deterministicTime,
            deterministicAnimator: deterministicAnimator
        )
        return view
    }

    func updateNSView(_ nsView: BiometricGlyphStageNSView, context: Context) {
        nsView.onShakeApplied = onShakeApplied
        nsView.updateDiameter(glyphDiameter)
        nsView.apply(
            mode: mode,
            shakeNonce: shakeNonce,
            style: glyphStyle,
            reduceBlurOverride: reduceBlurOverride,
            deterministicTime: deterministicTime,
            deterministicAnimator: deterministicAnimator
        )
    }

    static func dismantleNSView(_ nsView: BiometricGlyphStageNSView, coordinator: ()) {
        nsView.releaseToPrewarmPoolOrTeardown()
    }
}

final class BiometricGlyphStageNSView: NSView {
    /// Single-slot prewarmed stage pool eliminating cold `.ca` CAML disk parse & Metal/CIContext init
    /// on the first lock-screen glyph mount (Report 67 §12: cold/warm consistency within ±20 ms).
    @MainActor
    private static var prewarmedPoolSlot: BiometricGlyphStageNSView?

    @MainActor
    static func prewarmAssets(
        glyphDiameter: CGFloat = 19.0,
        style: LAUIGlyphStyle = .recognizeMeDefault
    ) {
        _ = sharedCIContext
        _ = sharedRGBColorSpace
        if prewarmedPoolSlot == nil {
            let stage = BiometricGlyphStageNSView(
                glyphDiameter: glyphDiameter,
                style: style,
                reduceBlurOverride: nil
            )
            stage.prepareForPoolReuse()
            prewarmedPoolSlot = stage
        }
    }

    @MainActor
    static func checkoutPrewarmed(
        glyphDiameter: CGFloat,
        style: LAUIGlyphStyle,
        reduceBlurOverride: Bool?
    ) -> BiometricGlyphStageNSView? {
        guard let stage = prewarmedPoolSlot else { return nil }
        prewarmedPoolSlot = nil
        stage.reduceBlurOverride = reduceBlurOverride
        stage.updateDiameter(glyphDiameter)
        stage.ringAnimator.setStyle(style, animated: false)
        return stage
    }

    /// Resets transient playback state while keeping preloaded CAML layers & accessibility observer warm.
    func prepareForPoolReuse() {
        stopLiveTimer()
        if let c = touchController { CAPackageBridge.cancelTimers(on: c) }
        hideCheckmarkImmediately()
        clearBlursAndTransforms()
        layer?.removeAllAnimations()
        onShakeApplied = nil
        currentMode = .hidden
        lastShakeNonce = 0
        deterministicTime = nil
        ringAnimator.setPaused(true)
    }

    func releaseToPrewarmPoolOrTeardown() {
        if deterministicTime == nil && Self.prewarmedPoolSlot == nil {
            prepareForPoolReuse()
            Self.prewarmedPoolSlot = self
        } else {
            teardown()
        }
    }
    /// Generous transparent padding on each side of `glyphDiameter` when rasterizing blurred
    /// crossfade frames (`3 * 3.0 pt = 9.0 pt` Gaussian tail fits with >2x safety margin -> ZERO square!).
    private static let blurCanvasPadding: CGFloat = 18.0
    private static let blurActivationThreshold: CGFloat = 0.05

    /// Shared GPU-backed CoreImage context & color space for zero-square `CIGaussianBlur` during the 0.75 s crossfade.
    private static let sharedCIContext: CIContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])
    private static let sharedRGBColorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()

    // MARK: - Dual-Ring 3D Animator & 8 Spline Instance Layers (4 Quadrants x 2 Rings)

    let ringAnimator: LAUIDualRingAnimator
    private var reduceBlurOverride: Bool?
    nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?

    private let faceSlotContainer = CALayer()
    private let faceVectorHost = CALayer()
    private let faceVectorRoot = CALayer() // `isGeometryFlipped = true` (y-down, matching FaceGlyphGeometry)

    /// 4 quadrant spline instances bound to `ring0` (`N = 1`, fast axis `(1,-1,0)/√2`).
    private let ring0QuadrantLayers: [CAShapeLayer] = (0..<4).map { _ in CAShapeLayer() }
    /// 4 quadrant spline instances bound to `ring1` (`N = 0`, fast axis `(-1,-1,0)/√2`).
    private let ring1QuadrantLayers: [CAShapeLayer] = (0..<4).map { _ in CAShapeLayer() }

    /// Facial features centered inside the stationary ring.
    private let faceFeaturesContainer = CALayer()
    private let faceLeftEyeLayer = CAShapeLayer()
    private let faceRightEyeLayer = CAShapeLayer()
    private let faceNoseLayer = CAShapeLayer()
    private let faceMouthLayer = CAShapeLayer()
    private let faceBlurImageLayer = CALayer()
    private var builtFeatureDiameter: CGFloat = 0

    // MARK: - Touch ID Fingerprint Layers (`touch_ID_animation.ca`, 20 Vector Ridges)

    private var touchPackage: LoadedCAPackage?
    private var touchController: AnyObject?
    private let touchSlotContainer = CALayer()
    private let touchVectorHost = CALayer()
    private var touchRidgeLayers: [CAShapeLayer] = []
    private let touchBlurImageLayer = CALayer()

    // MARK: - Single-Transition Checkmark Layer

    /// Vector checkmark `CAShapeLayer` (`54 x 53` aspect box, stroke weight matched to the outer ring),
    /// drawn concentrically inside the ring (`r = 1.0082`, `t = 5`) on the same frame as the success color
    /// transition (`duration = 0.28 s` ease-out).
    static let checkmarkDrawDurationSeconds: TimeInterval = 0.28
    private let checkmarkLayer = CAShapeLayer()

    // MARK: - State & Clock

    private var glyphDiameter: CGFloat
    private var currentMode: BiometricStageMode = .hidden
    private var lastShakeNonce: UInt64 = 0
    private var deterministicTime: TimeInterval?

    nonisolated(unsafe) private var frameTimer: Timer?
    nonisolated(unsafe) private var carouselHoldWakeTimer: Timer?
    private var lastTickMediaTime: CFTimeInterval = 0
    private var carouselElapsedSeconds: TimeInterval = 0
    private var fingerprintOnlyTransitionElapsed: TimeInterval = BiometricCarouselTiming.faceToFingerprintDuration
    private var lastAppliedCarouselFrame: BiometricCarouselFrame?
    private var cachedFaceSharpCI: CIImage?
    private var cachedTouchSharpCI: CIImage?
    private var cachedBlurPixelSize: CGSize = .zero
    private lazy var reusableBlurFilter: CIFilter? = CIFilter(name: "CIGaussianBlur")

    var onShakeApplied: ((BuiltLAUIShakeAnimation) -> Void)?

    var loadedPackageSummary: (faceID: Bool, touchID: Bool, completion: Bool) {
        (true, touchPackage != nil, LockScreenAssetLocator.url(forCA: "faceid-completion") != nil)
    }

    init(
        glyphDiameter: CGFloat,
        style: LAUIGlyphStyle = .recognizeMeDefault,
        reduceBlurOverride: Bool? = nil
    ) {
        self.glyphDiameter = glyphDiameter
        self.reduceBlurOverride = reduceBlurOverride
        let initialReduceBlur = reduceBlurOverride ?? Self.systemReduceBlurEnabled()
        self.ringAnimator = LAUIDualRingAnimator(style: style, reduceBlur: initialReduceBlur)

        super.init(frame: CGRect(x: 0, y: 0, width: glyphDiameter, height: glyphDiameter))
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        setupSlots()
        buildDualRingAndFeatureLayers()
        loadCAPackages()
        rebuildFeaturePathsIfNeeded()
        applySublayerLayout()
        renderCurrentRingFrame()
        observeAccessibilityOptions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        frameTimer?.invalidate()
        carouselHoldWakeTimer?.invalidate()
        if let obs = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    override var isFlipped: Bool { false }

    func updateDiameter(_ diameter: CGFloat) {
        guard glyphDiameter != diameter else { return }
        glyphDiameter = diameter
        invalidateBlurSnapshotCaches()
        rebuildFeaturePathsIfNeeded()
        applySublayerLayout()
        renderCurrentRingFrame()
        needsLayout = true
    }

    /// Read-only inspection snapshot for automated verification of single-transition success & feature visibility.
    var debugLayerSummary: (featuresOpacity: Float, checkmarkOpacity: Float, checkmarkStrokeEnd: CGFloat, ring0Alpha: Float, ring1Alpha: Float) {
        (
            faceFeaturesContainer.opacity,
            checkmarkLayer.opacity,
            checkmarkLayer.strokeEnd,
            ring0QuadrantLayers.first?.opacity ?? 0,
            ring1QuadrantLayers.first?.opacity ?? 0
        )
    }

    var debugSlotOpacities: (faceOpacity: Float, touchOpacity: Float) {
        (faceSlotContainer.opacity, touchSlotContainer.opacity)
    }

    func apply(
        mode: BiometricStageMode,
        shakeNonce: UInt64,
        style: LAUIGlyphStyle = .recognizeMeDefault,
        reduceBlurOverride: Bool? = nil,
        deterministicTime: TimeInterval?,
        deterministicAnimator: LAUIDualRingAnimator? = nil
    ) {
        let previousMode = currentMode
        let modeChanged = (mode != currentMode)
        let detChanged = (deterministicTime != self.deterministicTime) || (deterministicAnimator != nil)
        let shouldShake = (shakeNonce != lastShakeNonce && shakeNonce > 0)

        self.reduceBlurOverride = reduceBlurOverride
        let effectiveReduceBlur = reduceBlurOverride ?? Self.systemReduceBlurEnabled()
        ringAnimator.setStyle(style, animated: deterministicTime == nil)
        ringAnimator.setReduceBlur(effectiveReduceBlur, animated: deterministicTime == nil)

        self.currentMode = mode
        self.deterministicTime = deterministicTime
        self.lastShakeNonce = shakeNonce

        if let detTime = deterministicTime {
            stopLiveTimer()
            if modeChanged || detChanged {
                renderDeterministic(
                    mode: mode,
                    time: detTime,
                    style: style,
                    reduceBlur: effectiveReduceBlur,
                    externalAnimator: deterministicAnimator
                )
            }
            return
        }

        if modeChanged {
            enterLiveMode(mode, from: previousMode)
        } else if !ringAnimator.isSettled && mode != .hidden {
            startLiveTimer()
        }

        if shouldShake, let hostLayer = layer {
            let built = LAUIShakeAnimationBuilder.apply(to: hostLayer, boundsWidth: glyphDiameter)
            onShakeApplied?(built)
        }
    }

    func teardown() {
        stopLiveTimer()
        if let obs = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            accessibilityObserver = nil
        }
        if let c = touchController { CAPackageBridge.cancelTimers(on: c) }
        checkmarkLayer.removeAllAnimations()
        layer?.removeAllAnimations()
    }

    private static func systemReduceBlurEnabled() -> Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    private func observeAccessibilityOptions() {
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.reduceBlurOverride == nil else { return }
                self.ringAnimator.setReduceBlur(Self.systemReduceBlurEnabled(), animated: true)
                if self.deterministicTime == nil && self.currentMode != .hidden && !self.ringAnimator.isSettled {
                    self.startLiveTimer()
                }
            }
        }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        applySublayerLayout()
    }

    private func applySublayerLayout() {
        rebuildFeaturePathsIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let refWidth = bounds.width > 0.5 ? bounds.width : glyphDiameter
        let refHeight = bounds.height > 0.5 ? bounds.height : glyphDiameter
        let center = CGPoint(x: refWidth * 0.5, y: refHeight * 0.5)
        let paddedSize = glyphDiameter + Self.blurCanvasPadding * 2.0
        let paddedBox = CGRect(x: 0, y: 0, width: paddedSize, height: paddedSize)
        let paddedCenter = CGPoint(x: paddedBox.midX, y: paddedBox.midY)
        let tightBox = CGRect(x: 0, y: 0, width: glyphDiameter, height: glyphDiameter)
        let scale = resolvedBackingScale()

        // 1. Face + Dual-Ring slot (padded transparent canvas)
        faceSlotContainer.bounds = paddedBox
        faceSlotContainer.position = center

        faceVectorHost.bounds = paddedBox
        faceVectorHost.position = paddedCenter
        faceVectorRoot.bounds = tightBox
        faceVectorRoot.position = paddedCenter
        faceFeaturesContainer.bounds = tightBox
        faceFeaturesContainer.position = CGPoint(x: tightBox.midX, y: tightBox.midY)

        for layer in ring0QuadrantLayers + ring1QuadrantLayers {
            layer.bounds = tightBox
            layer.position = CGPoint(x: tightBox.midX, y: tightBox.midY)
        }
        checkmarkLayer.bounds = tightBox
        checkmarkLayer.position = CGPoint(x: tightBox.midX, y: tightBox.midY)

        faceBlurImageLayer.bounds = paddedBox
        faceBlurImageLayer.position = paddedCenter
        faceBlurImageLayer.contentsScale = scale

        // 2. Touch ID Fingerprint slot (`touch_ID_animation.ca` 20 vector ridges, padded transparent canvas)
        touchSlotContainer.bounds = paddedBox
        touchSlotContainer.position = center

        touchVectorHost.bounds = paddedBox
        touchVectorHost.position = paddedCenter
        if let touchRoot = touchPackage?.rootLayer {
            let s = (glyphDiameter * 0.96) / 106.0
            touchRoot.transform = CATransform3DMakeScale(s, s, 1.0)
            let dy = (100.0 - 97.0) * s
            touchRoot.position = CGPoint(x: paddedCenter.x, y: paddedCenter.y + dy)
        }

        touchBlurImageLayer.bounds = paddedBox
        touchBlurImageLayer.position = paddedCenter
        touchBlurImageLayer.contentsScale = scale

        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = resolvedBackingScale()
        invalidateBlurSnapshotCaches()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyContentsScale(scale)
        CATransaction.commit()
    }

    private func resolvedBackingScale() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func applyContentsScale(_ scale: CGFloat) {
        for layer in ring0QuadrantLayers + ring1QuadrantLayers {
            layer.contentsScale = scale
        }
        checkmarkLayer.contentsScale = scale
        faceLeftEyeLayer.contentsScale = scale
        faceRightEyeLayer.contentsScale = scale
        faceNoseLayer.contentsScale = scale
        faceMouthLayer.contentsScale = scale
        faceBlurImageLayer.contentsScale = scale

        touchPackage?.rootLayer.contentsScale = scale
        for ridge in touchRidgeLayers { ridge.contentsScale = scale }
        touchBlurImageLayer.contentsScale = scale
    }

    // MARK: - Setup & Asset Loading

    private func setupSlots() {
        guard let root = layer else { return }

        for slot in [faceSlotContainer, touchSlotContainer] {
            slot.masksToBounds = false
            slot.backgroundColor = nil
            slot.isOpaque = false
            slot.opacity = 0.0
            root.addSublayer(slot)
        }

        for host in [faceVectorHost, touchVectorHost] {
            host.isGeometryFlipped = false
            host.masksToBounds = false
            host.backgroundColor = nil
            host.isOpaque = false
        }

        for blurLayer in [faceBlurImageLayer, touchBlurImageLayer] {
            blurLayer.isGeometryFlipped = false
            blurLayer.masksToBounds = false
            blurLayer.backgroundColor = nil
            blurLayer.isOpaque = false
            blurLayer.contentsGravity = .resize
            blurLayer.isHidden = true
        }

        faceSlotContainer.addSublayer(faceVectorHost)
        faceSlotContainer.addSublayer(faceBlurImageLayer)

        touchSlotContainer.addSublayer(touchVectorHost)
        touchSlotContainer.addSublayer(touchBlurImageLayer)
    }

    private func buildDualRingAndFeatureLayers() {
        let scale = resolvedBackingScale()

        faceVectorRoot.isGeometryFlipped = true // y-down canvas coordinates
        faceVectorRoot.masksToBounds = false
        faceVectorRoot.backgroundColor = nil
        faceVectorRoot.isOpaque = false
        faceVectorHost.addSublayer(faceVectorRoot)

        // 8 spline instance layers: 4 quadrants for ring0 (N=1) + 4 quadrants for ring1 (N=0)
        for shape in ring0QuadrantLayers + ring1QuadrantLayers {
            shape.fillColor = nil
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.masksToBounds = false
            shape.contentsScale = scale
            faceVectorRoot.addSublayer(shape)
        }

        faceFeaturesContainer.masksToBounds = false
        faceFeaturesContainer.backgroundColor = nil
        faceFeaturesContainer.isOpaque = false
        faceVectorRoot.addSublayer(faceFeaturesContainer)

        for featureLayer in [faceLeftEyeLayer, faceRightEyeLayer, faceNoseLayer, faceMouthLayer] {
            featureLayer.strokeColor = nil
            featureLayer.masksToBounds = false
            featureLayer.contentsScale = scale
            faceFeaturesContainer.addSublayer(featureLayer)
        }

        // Single-transition checkmark layer hosted inside the exact same `faceVectorRoot` concentric with ring1.
        checkmarkLayer.fillColor = nil
        checkmarkLayer.lineCap = .round
        checkmarkLayer.lineJoin = .round
        checkmarkLayer.strokeStart = 0.0
        checkmarkLayer.strokeEnd = 0.0
        checkmarkLayer.opacity = 0.0
        checkmarkLayer.masksToBounds = false
        checkmarkLayer.contentsScale = scale
        faceVectorRoot.addSublayer(checkmarkLayer)
    }

    private func rebuildFeaturePathsIfNeeded() {
        guard abs(builtFeatureDiameter - glyphDiameter) > 0.01 else { return }
        builtFeatureDiameter = glyphDiameter

        let d = Double(glyphDiameter)
        // Scale facial features cleanly inside the `0.9436` scanning ring (`ringDiam ~ d * 0.85`).
        let s = (d * 1.15) / FaceGlyphGeometry.totalOuterVisualDiameter
        let center = CGPoint(x: d * 0.5, y: d * 0.5)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        faceLeftEyeLayer.path = FaceGlyphGeometry.leftEyePath(faceCenter: center, scale: s).cgPath
        faceRightEyeLayer.path = FaceGlyphGeometry.rightEyePath(faceCenter: center, scale: s).cgPath
        faceNoseLayer.path = FaceGlyphGeometry.nosePath(faceCenter: center, scale: s).cgPath
        faceMouthLayer.path = FaceGlyphGeometry.mouthPath(faceCenter: center, scale: s).cgPath
        checkmarkLayer.path = Self.buildCheckmarkPath(inDiameter: d)
        // Match outer ring stroke thickness 1:1 (`max(1.15, d * 0.072)`) so checkmark feels crisp & native, not bloated.
        checkmarkLayer.lineWidth = CGFloat(max(1.15, d * 0.072))
        CATransaction.commit()
    }

    /// Vector checkmark path in a `54 x 53` y-down aspect box:
    /// `M(1.0, 28.8) -> L(19.5, 52.0) -> C(19.9, 52.5; 20.6, 52.4; 21.0, 51.9) -> L(53.6, 1.0)`
    /// Sized to `0.45 * ringDiameter` and optically centered inside the outer ring.
    private static func buildCheckmarkPath(inDiameter d: Double) -> CGPath {
        let ringDiam = d * 0.88 * LAUIFaceIDTargetState.t5Success.normalizedRadius
        let scale = (ringDiam * 0.45) / 52.6
        let cx = d * 0.5
        let cy = d * 0.5
        // BBox: x = [1.0 .. 53.6] (mid 27.3), y = [1.0 .. 52.5] (mid 26.75); optical center at (27.3, 27.0).
        let refX = 27.3
        let refY = 27.0
        func pt(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: cx + (x - refX) * scale, y: cy + (y - refY) * scale)
        }
        let path = CGMutablePath()
        path.move(to: pt(1.0, 28.8))
        path.addLine(to: pt(19.5, 52.0))
        path.addCurve(
            to: pt(21.0, 51.9),
            control1: pt(19.9, 52.5),
            control2: pt(20.6, 52.4)
        )
        path.addLine(to: pt(53.6, 1.0))
        return path
    }

    private func loadCAPackages() {
        let scale = resolvedBackingScale()
        let initialColor = ringAnimator.ring1.displayCGColor

        // 1. touch_ID_animation.ca — strip opaque blue disc (`circle_grp`) & mask, 20 pure vector ridges
        if let url = LockScreenAssetLocator.url(forCA: "touch_ID_animation"),
           let loaded = CAPackageBridge.loadCAMLBundle(at: url) {
            loaded.rootLayer.isGeometryFlipped = false
            loaded.rootLayer.contentsScale = scale
            loaded.rootLayer.backgroundColor = nil
            loaded.rootLayer.isOpaque = false
            loaded.rootLayer.masksToBounds = false
            Self.stripTouchIDBackdrop(rootLayer: loaded.rootLayer)
            self.touchPackage = loaded
            self.touchController = CAPackageBridge.makeStateController(layer: loaded.rootLayer, delegate: nil)

            touchVectorHost.addSublayer(loaded.rootLayer)
            if let ctrl = touchController, let st = CAPackageBridge.state(named: "Animate IN", on: loaded.rootLayer) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                CAPackageBridge.setState(st, of: loaded.rootLayer, using: ctrl, transitionSpeed: 0.0)
                CATransaction.commit()
            }

            touchRidgeLayers = Self.collectShapeLayers(in: loaded.rootLayer)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let fpGrp = Self.findLayer(named: "FingerPrint_grp", in: loaded.rootLayer) {
                fpGrp.opacity = 1.0
            }
            for ridge in touchRidgeLayers {
                ridge.strokeEnd = 1.0
                ridge.fillColor = nil
                ridge.lineCap = .round
                ridge.lineWidth = 4.6
                ridge.strokeColor = initialColor
                ridge.contentsScale = scale
            }
            CATransaction.commit()
        }

        needsLayout = true
    }

    private static func stripTouchIDBackdrop(rootLayer: CALayer) {
        for sub in rootLayer.sublayers ?? [] {
            if sub.name == "circle_grp" {
                sub.removeFromSuperlayer()
            } else if sub.name == "finger_print" {
                sub.mask = nil
            }
        }
    }

    private static func collectShapeLayers(in root: CALayer) -> [CAShapeLayer] {
        var result: [CAShapeLayer] = []
        if let shape = root as? CAShapeLayer {
            result.append(shape)
        }
        for child in root.sublayers ?? [] {
            result.append(contentsOf: collectShapeLayers(in: child))
        }
        return result
    }

    private static func findLayer(named targetName: String, in root: CALayer) -> CALayer? {
        if root.name == targetName { return root }
        for child in root.sublayers ?? [] {
            if let found = findLayer(named: targetName, in: child) {
                return found
            }
        }
        return nil
    }

    // MARK: - True 3D Dual-Ring Spline Projection (4 Quadrants x 2 Rings = 8 Instances)

    /// Projects a single uniform cubic B-spline quadrant rotated in 3D by `quaternion` into a 2D `CGPath`
    /// with perspective projection (`dCam = 2.6 * glyphDiameter`), strictly sharing the ring's attitude
    /// across all 4 quadrants with zero per-quadrant phase offset.
    static func projected3DQuadrantPath(
        quadrant: UniformCubicBSpline.Quadrant,
        diameter: Double,
        quaternion: simd_quatf,
        center: CGPoint,
        perspectiveDistance: Double,
        trimStart: Double = 0.0,
        trimEnd: Double = 1.0
    ) -> CGPath {
        let segments = UniformCubicBSpline.bezierSegments(
            for: quadrant,
            diameter: diameter,
            stateScale: UniformCubicBSpline.restingStateScale,
            rotationRadians: 0.0,
            trimStart: trimStart,
            trimEnd: trimEnd
        )
        let dCam = Float(max(10.0, perspectiveDistance))

        func project(_ p: CGPoint) -> CGPoint {
            let rotated = quaternion.act(SIMD3<Float>(Float(p.x), Float(p.y), 0.0))
            let denom = max(1.0, dCam - rotated.z)
            let persp = dCam / denom
            let sx = Double(rotated.x * persp)
            let sy = Double(rotated.y * persp)
            // Math space (+y up) -> y-down layer coordinates
            return CGPoint(x: center.x + sx, y: center.y - sy)
        }

        let path = CGMutablePath()
        guard let first = segments.first else { return path }
        path.move(to: project(first.p0))
        for seg in segments {
            path.addCurve(
                to: project(seg.p3),
                control1: project(seg.p1),
                control2: project(seg.p2)
            )
        }
        return path
    }

    /// Renders the current state of `ringAnimator` (both rings, all 8 quadrant instances, & facial features).
    private func renderCurrentRingFrame(overrideAnimator: LAUIDualRingAnimator? = nil, showFeatures: Bool? = nil) {
        let anim = overrideAnimator ?? ringAnimator
        let d = Double(glyphDiameter)
        let center = CGPoint(x: d * 0.5, y: d * 0.5)
        let baseRingDiam = d * 0.88
        // Apple's raw `t0Idle` block radius (`0.5210`) is a tiny resting Pearl dot for 69 pt LAUI sheets;
        // inside a compact 32 pt notch wing, flooring visual display radius at `t1Scan` (`0.9436`) keeps
        // the Circular Face at full optical size (~17 pt, matching the padlock & Touch ID fingerprint)
        // across idle, scanning, failure shake, and carousel, while preserving the subtle success bloom (`1.0082`).
        let visualNormalizedRadius = max(LAUIFaceIDTargetState.t1Scan.normalizedRadius, anim.currentNormalizedRadius)
        let ringDiam = baseRingDiam * visualNormalizedRadius
        let perspDist = d * 2.6
        let strokeW = CGFloat(max(1.15, d * 0.072))

        let r0 = anim.ring0
        let r1 = anim.ring1
        let isCoplanar = (r1.updater.isCoplanarFamily)
        // Slight arc separation only during coplanar single-axis Z rotation so 1000 ms Z-axis motion reads clearly.
        let trimStart = isCoplanar ? 0.06 : 0.0
        let trimEnd = isCoplanar ? 0.94 : 1.0

        let r0Color = r0.displayCGColor
        let r1Color = r1.displayCGColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Update all 4 quadrants of ring0 (N=1) and ring1 (N=0) from the exact same 2 ring quaternions & colors.
        for (idx, q) in UniformCubicBSpline.Quadrant.allCases.enumerated() {
            let l0 = ring0QuadrantLayers[idx]
            l0.path = Self.projected3DQuadrantPath(
                quadrant: q,
                diameter: ringDiam,
                quaternion: r0.currentQuaternion,
                center: center,
                perspectiveDistance: perspDist,
                trimStart: trimStart,
                trimEnd: trimEnd
            )
            l0.strokeColor = r0Color
            l0.lineWidth = strokeW
            l0.opacity = r0.currentColor.w

            let l1 = ring1QuadrantLayers[idx]
            l1.path = Self.projected3DQuadrantPath(
                quadrant: q,
                diameter: ringDiam,
                quaternion: r1.currentQuaternion,
                center: center,
                perspectiveDistance: perspDist,
                trimStart: trimStart,
                trimEnd: trimEnd
            )
            l1.strokeColor = r1Color
            l1.lineWidth = strokeW
            l1.opacity = r1.currentColor.w
        }

        // Facial features: visible in stationary Face states (idle/scanning/failure/carousel),
        // hidden during Spinner / Converging so the 3D tumbling dual rings read cleanly.
        let featuresVisible = showFeatures ?? (
            anim.viewState == .idle ||
            anim.viewState == .scanning ||
            anim.viewState == .failed
        )
        let featureScale = CGFloat(max(0.95, min(1.05, visualNormalizedRadius / LAUIFaceIDTargetState.t1Scan.normalizedRadius)))
        faceFeaturesContainer.opacity = featuresVisible ? 1.0 : 0.0
        faceFeaturesContainer.transform = CATransform3DMakeScale(featureScale, featureScale, 1.0)
        for featureLayer in [faceLeftEyeLayer, faceRightEyeLayer, faceNoseLayer, faceMouthLayer] {
            featureLayer.fillColor = r1Color
        }
        checkmarkLayer.strokeColor = r1Color

        if currentMode == .carousel || currentMode == .fingerprintOnly {
            applyTouchColor(r1Color)
        }

        CATransaction.commit()
    }

    // MARK: - Live State Transitions

    private func enterLiveMode(_ mode: BiometricStageMode, from previousMode: BiometricStageMode) {
        switch mode {
        case .hidden:
            stopLiveTimer()
            ringAnimator.setPaused(true) // Freeze φ without resetting!
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            setSlotVisibility(face: 0, touch: 0, animated: true)

        case .idleBreathing:
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            ringAnimator.setState(.idle, animated: true)
            renderCurrentRingFrame(showFeatures: true)
            setSlotVisibility(face: 1.0, touch: 0, animated: true)
            startLiveTimer()

        case .authenticating:
            // Scanning (view state 1 / Reticles -> t=1): NO updater, rings STRICTLY STATIONARY!
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            ringAnimator.setState(.scanning, animated: true)
            renderCurrentRingFrame(showFeatures: true)
            setSlotVisibility(face: 1.0, touch: 0, animated: true)
            startLiveTimer()

        case .spinner:
            // Spinner (view state 2 -> t=3 dual-ring 3D or t=4 coplanar when reduceBlur=true):
            // Resumes continuously from frozen `φ` without resetting!
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            ringAnimator.setState(.spinner, animated: true)
            renderCurrentRingFrame(showFeatures: false)
            setSlotVisibility(face: 1.0, touch: 0, animated: true)
            startLiveTimer()

        case .converging:
            // Converging (view state 5 -> t=4 `coplanar<false>`, Z-axis 1000 ms from `fmod(φ, 1000)`).
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            ringAnimator.setState(.converging, animated: true)
            renderCurrentRingFrame(showFeatures: false)
            setSlotVisibility(face: 1.0, touch: 0, animated: true)
            startLiveTimer()

        case .success:
            // Matched (view state 3 -> t=5): stop rings, ease quaternion to identity, switch to success color,
            // hide face features, and draw the checkmark `0 -> 1` on the same frame.
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            ringAnimator.setState(.matched, animated: true)
            renderCurrentRingFrame(showFeatures: false)
            setSlotVisibility(face: 1.0, touch: 0, animated: false)
            igniteSingleTransitionCheckmark()
            startLiveTimer()

        case .failure:
            // Failed (view state 4 -> t=0): immediate ring stop + ease quat to identity + horizontal shake.
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            ringAnimator.setState(.failed, animated: true)
            renderCurrentRingFrame(showFeatures: true)
            setSlotVisibility(face: 1.0, touch: 0.0, animated: false)
            startLiveTimer()

        case .carousel:
            // `5.50 s` Face <-> Fingerprint carousel (stationary ring at scanning radius).
            ringAnimator.setPaused(false)
            carouselElapsedSeconds = 0
            lastAppliedCarouselFrame = nil
            invalidateBlurSnapshotCaches()
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            ringAnimator.setState(.scanning, animated: true)
            renderCurrentRingFrame(showFeatures: true)
            applyCarouselFrame(BiometricCarouselTiming.evaluate(elapsedSeconds: 0), allowCachedSnapshots: false)
            startLiveTimer()

        case .fingerprintOnly:
            // Terminal Touch ID fingerprint only (after max face failures, idle timeout, or unavailable Face ID).
            let crossfadeDur = BiometricCarouselTiming.faceToFingerprintDuration
            if previousMode == .hidden || faceSlotContainer.opacity <= 0.01 {
                fingerprintOnlyTransitionElapsed = crossfadeDur
            } else if previousMode == .carousel, let lastFrame = lastAppliedCarouselFrame {
                switch lastFrame.phase {
                case .fingerprintHold:
                    fingerprintOnlyTransitionElapsed = crossfadeDur
                case .faceToFingerprint:
                    fingerprintOnlyTransitionElapsed = max(0.0, min(crossfadeDur, lastFrame.cycleTime - BiometricCarouselTiming.faceHoldDuration))
                case .fingerprintToFace:
                    let t3 = BiometricCarouselTiming.faceHoldDuration
                        + BiometricCarouselTiming.faceToFingerprintDuration
                        + BiometricCarouselTiming.fingerprintHoldDuration
                    let u = max(0.0, min(1.0, (lastFrame.cycleTime - t3) / BiometricCarouselTiming.fingerprintToFaceDuration))
                    fingerprintOnlyTransitionElapsed = (1.0 - u) * crossfadeDur
                case .faceHold:
                    fingerprintOnlyTransitionElapsed = 0.0
                }
            } else {
                fingerprintOnlyTransitionElapsed = 0.0
            }

            ringAnimator.setPaused(false)
            lastAppliedCarouselFrame = nil
            hideCheckmarkImmediately()
            ringAnimator.setState(.idle, animated: true)
            renderCurrentRingFrame(showFeatures: true)
            applyTouchColor(ringAnimator.ring1.displayCGColor)

            if fingerprintOnlyTransitionElapsed >= crossfadeDur {
                clearBlursAndTransforms()
                setSlotVisibility(face: 0.0, touch: 1.0, animated: false)
                if ringAnimator.isSettled {
                    stopLiveTimer()
                } else {
                    startLiveTimer()
                }
            } else {
                invalidateBlurSnapshotCaches()
                let frame = BiometricCarouselTiming.evaluate(
                    elapsedSeconds: BiometricCarouselTiming.faceHoldDuration + fingerprintOnlyTransitionElapsed
                )
                applyCarouselFrame(frame, allowCachedSnapshots: false)
                startLiveTimer()
            }

        case .finishing:
            // View state 6 (`t=5`, `_finishedColor`): preserves checkmark if arriving from `.success`,
            // or runs one-shot `coplanar<true>` ≤1000 ms if arriving from coplanar (`t=4`).
            let fromCoplanar = ringAnimator.ring1.updater.isCoplanarFamily
            ringAnimator.setPaused(false)
            clearBlursAndTransforms()
            ringAnimator.setState(.finishedSuccess, animated: true)
            renderCurrentRingFrame(showFeatures: false)
            if fromCoplanar {
                hideCheckmarkImmediately()
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                checkmarkLayer.opacity = 1.0
                checkmarkLayer.strokeEnd = 1.0
                CATransaction.commit()
            }
            setSlotVisibility(face: 1.0, touch: 0.0, animated: false)
            startLiveTimer()
        }
    }

    /// Fires checkmark stroke draw (`strokeEnd: 0 -> 1`) on the EXACT SAME FRAME as `_successColor`
    /// (`beginTime = 0`, `duration = 0.28 s` smooth cubic ease-out, fast 40 ms opacity ramp to avoid
    /// a static round cap dot at `strokeEnd = 0`).
    private func igniteSingleTransitionCheckmark() {
        checkmarkLayer.removeAllAnimations()
        let dur = Self.checkmarkDrawDurationSeconds // 0.28 s

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        checkmarkLayer.opacity = 1.0
        checkmarkLayer.strokeEnd = 1.0
        checkmarkLayer.strokeColor = ringAnimator.ring1.displayCGColor
        CATransaction.commit()

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0.0
        draw.toValue = 1.0
        draw.duration = dur
        draw.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        checkmarkLayer.add(draw, forKey: "checkmarkStrokeDraw")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = 0.04
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        checkmarkLayer.add(fade, forKey: "checkmarkFadeIn")
    }

    private func hideCheckmarkImmediately() {
        checkmarkLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        checkmarkLayer.opacity = 0.0
        checkmarkLayer.strokeEnd = 0.0
        CATransaction.commit()
    }

    // MARK: - Demand-Driven 60 fps CPU Render Loop (Auto-Pauses When Settled / During Static Holds)

    private func startLiveTimer() {
        carouselHoldWakeTimer?.invalidate()
        carouselHoldWakeTimer = nil
        guard frameTimer == nil else { return }
        lastTickMediaTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickLiveFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func stopLiveTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
        carouselHoldWakeTimer?.invalidate()
        carouselHoldWakeTimer = nil
    }

    /// Pauses the 60 fps timer during static 2.0 s carousel holds and wakes right before the next 0.75 s crossfade.
    private func sleepCarouselUntilNextTransition(delaySeconds: TimeInterval) {
        frameTimer?.invalidate()
        frameTimer = nil
        carouselHoldWakeTimer?.invalidate()
        let clampedDelay = max(0.016, delaySeconds)
        let wake = Timer(timeInterval: clampedDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.currentMode == .carousel, self.deterministicTime == nil else { return }
                self.carouselHoldWakeTimer = nil
                let now = CACurrentMediaTime()
                let elapsed = max(0.0, now - self.lastTickMediaTime)
                self.lastTickMediaTime = now
                self.carouselElapsedSeconds += elapsed
                self.startLiveTimer()
                self.tickLiveFrame()
            }
        }
        RunLoop.main.add(wake, forMode: .common)
        carouselHoldWakeTimer = wake
    }

    private func tickLiveFrame() {
        let now = CACurrentMediaTime()
        let dt = max(0.0, min(0.1, now - lastTickMediaTime))
        lastTickMediaTime = now

        let wasSettled = ringAnimator.isSettled
        if !wasSettled {
            ringAnimator.step(dtSeconds: dt)
        }

        switch currentMode {
        case .idleBreathing, .authenticating, .failure:
            if !wasSettled {
                renderCurrentRingFrame(showFeatures: true)
            }
            if ringAnimator.isSettled {
                stopLiveTimer()
            }

        case .spinner, .converging, .finishing, .success:
            if !wasSettled {
                renderCurrentRingFrame(showFeatures: false)
            }
            if ringAnimator.isSettled {
                stopLiveTimer()
            }

        case .carousel:
            carouselElapsedSeconds += dt
            if !wasSettled {
                renderCurrentRingFrame(showFeatures: true)
                invalidateBlurSnapshotCaches()
            }
            let frame = BiometricCarouselTiming.evaluate(elapsedSeconds: carouselElapsedSeconds)
            if frame != lastAppliedCarouselFrame {
                lastAppliedCarouselFrame = frame
                applyCarouselFrame(frame, allowCachedSnapshots: ringAnimator.isSettled)
            }
            // During the two 2.0 s static hold phases (73% of carousel time), sleep until the next crossfade
            // once the ring radius/color transition has settled — zero CPU/GPU churn while holding steady!
            if ringAnimator.isSettled {
                let remainingHold: TimeInterval?
                switch frame.phase {
                case .faceHold:
                    remainingHold = BiometricCarouselTiming.faceHoldDuration - frame.cycleTime
                case .fingerprintHold:
                    let holdEnd = BiometricCarouselTiming.faceHoldDuration
                        + BiometricCarouselTiming.faceToFingerprintDuration
                        + BiometricCarouselTiming.fingerprintHoldDuration
                    remainingHold = holdEnd - frame.cycleTime
                case .faceToFingerprint, .fingerprintToFace:
                    remainingHold = nil
                }
                if let wait = remainingHold, wait > 0.032 {
                    sleepCarouselUntilNextTransition(delaySeconds: wait - 0.008)
                }
            }

        case .fingerprintOnly:
            let crossfadeDur = BiometricCarouselTiming.faceToFingerprintDuration
            fingerprintOnlyTransitionElapsed = min(crossfadeDur, fingerprintOnlyTransitionElapsed + dt)
            if !wasSettled {
                renderCurrentRingFrame(showFeatures: true)
                invalidateBlurSnapshotCaches()
            }
            if fingerprintOnlyTransitionElapsed < crossfadeDur {
                let frame = BiometricCarouselTiming.evaluate(
                    elapsedSeconds: BiometricCarouselTiming.faceHoldDuration + fingerprintOnlyTransitionElapsed
                )
                applyCarouselFrame(frame, allowCachedSnapshots: ringAnimator.isSettled)
            } else {
                clearBlursAndTransforms()
                setSlotVisibility(face: 0.0, touch: 1.0, animated: false)
                if ringAnimator.isSettled {
                    stopLiveTimer()
                }
            }

        case .hidden:
            stopLiveTimer()
        }
    }

    private func applyTouchColor(_ color: CGColor) {
        for ridge in touchRidgeLayers {
            ridge.strokeColor = color
        }
    }

    private var cachedFaceBlurredCG: [Int: CGImage] = [:]
    private var cachedTouchBlurredCG: [Int: CGImage] = [:]

    private func invalidateBlurSnapshotCaches() {
        cachedFaceSharpCI = nil
        cachedTouchSharpCI = nil
        cachedFaceBlurredCG.removeAll(keepingCapacity: true)
        cachedTouchBlurredCG.removeAll(keepingCapacity: true)
        cachedBlurPixelSize = .zero
    }

    // MARK: - Zero-Square CoreImage Gaussian Blur Crossfade

    private func applyCarouselFrame(_ frame: BiometricCarouselFrame, allowCachedSnapshots: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        faceSlotContainer.opacity = Float(frame.faceOpacity)
        faceSlotContainer.transform = CATransform3DMakeScale(frame.faceScale, frame.faceScale, 1.0)
        applySlotBlur(
            vectorHost: faceVectorHost,
            blurLayer: faceBlurImageLayer,
            isFaceSlot: true,
            opacity: frame.faceOpacity,
            blurRadius: frame.faceBlurRadius,
            allowCachedSnapshots: allowCachedSnapshots
        )

        touchSlotContainer.opacity = Float(frame.fingerprintOpacity)
        touchSlotContainer.transform = CATransform3DMakeScale(frame.fingerprintScale, frame.fingerprintScale, 1.0)
        applySlotBlur(
            vectorHost: touchVectorHost,
            blurLayer: touchBlurImageLayer,
            isFaceSlot: false,
            opacity: frame.fingerprintOpacity,
            blurRadius: frame.fingerprintBlurRadius,
            allowCachedSnapshots: allowCachedSnapshots
        )

        CATransaction.commit()
    }

    private func applySlotBlur(
        vectorHost: CALayer,
        blurLayer: CALayer,
        isFaceSlot: Bool,
        opacity: Double,
        blurRadius: CGFloat,
        allowCachedSnapshots: Bool
    ) {
        guard opacity > 0.002 else {
            vectorHost.isHidden = false
            blurLayer.isHidden = true
            blurLayer.contents = nil
            return
        }

        if blurRadius <= Self.blurActivationThreshold {
            vectorHost.isHidden = false
            blurLayer.isHidden = true
            blurLayer.contents = nil
            return
        }

        if let blurredImage = renderZeroSquareBlurredImage(
            of: vectorHost,
            isFaceSlot: isFaceSlot,
            blurRadiusPoints: blurRadius,
            allowCachedSnapshot: allowCachedSnapshots
        ) {
            blurLayer.contents = blurredImage
            blurLayer.isHidden = false
            vectorHost.isHidden = true
        } else {
            vectorHost.isHidden = false
            blurLayer.isHidden = true
        }
    }

    private func renderZeroSquareBlurredImage(
        of vectorHost: CALayer,
        isFaceSlot: Bool,
        blurRadiusPoints: CGFloat,
        allowCachedSnapshot: Bool
    ) -> CGImage? {
        let size = vectorHost.bounds.size
        guard size.width > 1, size.height > 1 else { return nil }

        let scale = resolvedBackingScale()
        let pixelW = max(2, Int((size.width * scale).rounded()))
        let pixelH = max(2, Int((size.height * scale).rounded()))
        let pixelSize = CGSize(width: pixelW, height: pixelH)

        if cachedBlurPixelSize != pixelSize {
            cachedFaceSharpCI = nil
            cachedTouchSharpCI = nil
            cachedFaceBlurredCG.removeAll(keepingCapacity: true)
            cachedTouchBlurredCG.removeAll(keepingCapacity: true)
            cachedBlurPixelSize = pixelSize
        }

        let radiusBucket = max(1, Int((blurRadiusPoints * 8.0).rounded()))
        if allowCachedSnapshot,
           let cachedCG = (isFaceSlot ? cachedFaceBlurredCG[radiusBucket] : cachedTouchBlurredCG[radiusBucket]) {
            return cachedCG
        }

        // Reuse the rasterized sharp CIImage across all 45 frames of the 0.75 s crossfade instead of
        // allocating a CGContext + calling CALayer.render(in:) on CPU 120 times per second!
        let ciInput: CIImage
        if allowCachedSnapshot, let cached = (isFaceSlot ? cachedFaceSharpCI : cachedTouchSharpCI) {
            ciInput = cached
        } else {
            guard let ctx = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: Self.sharedRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }

            ctx.clear(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
            ctx.scaleBy(x: scale, y: scale)

            let wasHidden = vectorHost.isHidden
            vectorHost.isHidden = false
            vectorHost.render(in: ctx)
            vectorHost.isHidden = wasHidden

            guard let sharpCG = ctx.makeImage() else { return nil }
            let captured = CIImage(cgImage: sharpCG)
            if allowCachedSnapshot {
                if isFaceSlot {
                    cachedFaceSharpCI = captured
                } else {
                    cachedTouchSharpCI = captured
                }
            }
            ciInput = captured
        }

        let pixelRadius = Double(blurRadiusPoints * scale)
        guard let blurFilter = reusableBlurFilter else { return nil }
        blurFilter.setValue(ciInput, forKey: kCIInputImageKey)
        blurFilter.setValue(pixelRadius, forKey: kCIInputRadiusKey)
        guard let blurredCI = blurFilter.outputImage else { return nil }

        let cropRect = CGRect(x: 0, y: 0, width: pixelW, height: pixelH)
        let rendered = Self.sharedCIContext.createCGImage(blurredCI, from: cropRect)
        if allowCachedSnapshot, let rendered {
            if isFaceSlot {
                if cachedFaceBlurredCG.count < 48 { cachedFaceBlurredCG[radiusBucket] = rendered }
            } else {
                if cachedTouchBlurredCG.count < 48 { cachedTouchBlurredCG[radiusBucket] = rendered }
            }
        }
        return rendered
    }

    // MARK: - Deterministic Frame Evaluation (Offscreen 60 fps Verification)

    private func renderDeterministic(
        mode: BiometricStageMode,
        time: TimeInterval,
        style: LAUIGlyphStyle,
        reduceBlur: Bool,
        externalAnimator: LAUIDualRingAnimator? = nil
    ) {
        rebuildFeaturePathsIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAllAnimations()

        let hasExternal = (externalAnimator != nil)
        let detAnim = externalAnimator ?? LAUIDualRingAnimator(style: style, reduceBlur: reduceBlur)
        let tClamped = max(0.0, time)

        switch mode {
        case .hidden:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            faceSlotContainer.opacity = 0
            touchSlotContainer.opacity = 0

        case .idleBreathing:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.idle, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .authenticating:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.scanning, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .spinner:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.spinner, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .converging:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.converging, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .success:
            // Single-transition success (`view 3 -> t=5`): ring color and checkmark stroke draw start
            // simultaneously on frame 0 (`duration = 0.28 s` smooth cubic ease-out).
            clearBlursAndTransforms()
            if !hasExternal {
                detAnim.setState(.matched, animated: false)
            }
            let dur = Self.checkmarkDrawDurationSeconds // 0.28 s
            let u = max(0.0, min(1.0, tClamped / dur))
            // Smooth cubic ease-out matching live `CAMediaTimingFunction(0.22, 1.0, 0.36, 1.0)`
            let easeOut = 1.0 - pow(1.0 - u, 3.0)
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            checkmarkLayer.opacity = Float(min(1.0, tClamped / 0.04 + 0.15))
            checkmarkLayer.strokeEnd = CGFloat(max(0.04, easeOut))
            checkmarkLayer.strokeColor = detAnim.ring1.displayCGColor
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .failure:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.failed, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0
            let dx = LAUIShakeAnimationBuilder.evaluateHorizontalOffset(at: tClamped, boundsWidth: glyphDiameter)
            faceSlotContainer.transform = CATransform3DMakeTranslation(dx, 0, 0)

        case .carousel:
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.scanning, animated: false)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            applyTouchColor(detAnim.ring1.displayCGColor)
            let frame = BiometricCarouselTiming.evaluate(elapsedSeconds: tClamped)
            applyCarouselFrame(frame, allowCachedSnapshots: false)

        case .fingerprintOnly:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.idle, animated: false)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            applyTouchColor(detAnim.ring1.displayCGColor)
            faceSlotContainer.opacity = 0.0
            touchSlotContainer.opacity = 1.0

        case .finishing:
            clearBlursAndTransforms()
            if !hasExternal {
                detAnim.setState(.finishedSuccess, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            checkmarkLayer.opacity = 1.0
            checkmarkLayer.strokeEnd = 1.0
            checkmarkLayer.strokeColor = detAnim.ring1.displayCGColor
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0
        }

        CATransaction.commit()
    }

    private func setSlotVisibility(face: Float, touch: Float, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(LAUIGlyphStateMinimumDuration.defaultStateSeconds)
        faceSlotContainer.opacity = face
        touchSlotContainer.opacity = touch
        CATransaction.commit()
    }

    private func clearBlursAndTransforms() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        faceVectorHost.isHidden = false
        faceBlurImageLayer.isHidden = true
        faceBlurImageLayer.contents = nil
        touchVectorHost.isHidden = false
        touchBlurImageLayer.isHidden = true
        touchBlurImageLayer.contents = nil
        faceSlotContainer.transform = CATransform3DIdentity
        touchSlotContainer.transform = CATransform3DIdentity
        CATransaction.commit()
    }
}
