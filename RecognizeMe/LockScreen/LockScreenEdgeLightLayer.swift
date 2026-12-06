// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenEdgeLightLayer.swift
//  RecognizeMe
//
//  CoreAnimation 17-field layer tree replicating Apple's `RingLightHelper.RingLightLayer`
//  (Report 72 `research/tables/edge-light/replica-spec.tsv`, 51 rows) using strictly public
//  QuartzCore APIs:
//    - 12 named layer nodes:
//        containerLayer
//         ├─ outerShadowLayer           (plusL, opacity 0.87, shadowRadius 110)
//         ├─ outerShadowHighlightLayer  (plusL, opacity 0.87, shadowRadius 75)
//         ├─ innerShadowLayer           (plusL, opacity 0.87, shadowRadius 90)
//         ├─ innerShadowHighlightLayer  (plusL, opacity 0.87, shadowRadius 65)
//         └─ solidRingContainer
//             ├─ innerRing              (shadowRadius 25, lineWidth halfBorder + bright core)
//             ├─ solidRingInnerShadow   (shadowRadius 55, masked by solidRingInnerShadowMaskingLayer)
//             └─ solidRingOuterShadow   (shadowRadius 30, masked by solidRingOuterShadowMaskingLayer)
//        maskingLayer                   (optional container mask; nil on lock screen)
//    - 5 rendering parameters:
//        ringColor (CGColor), width (Double), blurRadius (CGFloat), insets (CGFloat), menuBarHeight (CGFloat)
//

import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Diagnostic snapshot of the live `LockScreenEdgeLightLayer` tree for automated spec-alignment audits.
nonisolated struct LockScreenEdgeLightLayerDiagnostics: Equatable, Sendable {
    let fieldCount: Int
    let activeLayerNodeCount: Int
    let shadowRadii: [CGFloat]
    let additiveLayerCount: Int
    let additiveLayerOpacities: [Float]
    let additiveCompositingFilters: [String]
    let borderWidth: CGFloat
    let halfBorderWidth: CGFloat
    let normalizedWidth: Double
    let insets: CGFloat
    let menuBarHeight: CGFloat
    let outerCornerRadius: CGFloat
    let midCornerRadius: CGFloat
    let innerCornerRadius: CGFloat
    let shadowOpacity: Float
    let usesContinuousCornerCurve: Bool
    let ringRect: CGRect
}

/// Self-drawn Edge Light `CALayer` matching `RingLightHelper.RingLightLayer` (`replica-spec.tsv`).
nonisolated final class LockScreenEdgeLightLayer: CALayer {
    // MARK: - 12 Named Layer Nodes (`replica-spec.tsv` row 10)

    let containerLayer = CALayer()
    let solidRingContainer = CALayer()
    let innerRing = CAShapeLayer()
    let solidRingInnerShadow = CAShapeLayer()
    let solidRingInnerShadowMaskingLayer = CAShapeLayer()
    let solidRingOuterShadow = CAShapeLayer()
    let solidRingOuterShadowMaskingLayer = CAShapeLayer()
    let outerShadowLayer = CAShapeLayer()
    let outerShadowHighlightLayer = CAShapeLayer()
    let innerShadowLayer = CAShapeLayer()
    let innerShadowHighlightLayer = CAShapeLayer()
    var maskingLayer: CALayer? {
        didSet {
            containerLayer.mask = maskingLayer
        }
    }

    /// Luminous highlight core stroke hosted inside `innerRing` (HSB `brightness = 1.0`, Report 72 §2.7b).
    private let brightCoreLayer = CAShapeLayer()

    // MARK: - 5 Rendering Parameters (`replica-spec.tsv` row 11)

    var ringColor: CGColor = LockScreenEdgeLightLayer.cgColor(forNormalizedTint: LockScreenEdgeLightSpec.defaultNormalizedTint) {
        didSet {
            applyColors()
        }
    }

    /// Normalized width in `0...1` (identity-mapped from effect strength `width = strength`).
    var width: Double = 0.0 {
        didSet {
            let clamped = LockScreenEdgeLightSpec.clampedUnit(width)
            if width != clamped {
                width = clamped
                return
            }
            if oldValue != width {
                setNeedsLayout()
            }
        }
    }

    var blurRadius: CGFloat = LockScreenEdgeLightSpec.defaultBlurRadius {
        didSet {
            if oldValue != blurRadius {
                setNeedsLayout()
            }
        }
    }

    var insets: CGFloat = LockScreenEdgeLightSpec.defaultLitInset {
        didSet {
            if oldValue != insets {
                setNeedsLayout()
            }
        }
    }

    var menuBarHeight: CGFloat = LockScreenEdgeLightSpec.fallbackMenuBarHeight {
        didSet {
            if oldValue != menuBarHeight {
                setNeedsLayout()
            }
        }
    }

    // MARK: - Cached Computed Geometry for Diagnostics

    private(set) var lastComputedRingRect: CGRect = .zero
    private(set) var lastComputedBorderWidth: CGFloat = LockScreenEdgeLightSpec.borderWidth(forNormalizedWidth: 0.0)
    private(set) var lastComputedHalfBorderWidth: CGFloat = LockScreenEdgeLightSpec.halfBorderWidth(forNormalizedWidth: 0.0)
    private(set) var lastComputedCornerRadii: (outer: CGFloat, mid: CGFloat, inner: CGFloat) = (0, 0, 0)
    private var lastAppliedParameterKey: (width: Double, tint: Double, insets: CGFloat, menuBarHeight: CGFloat, bounds: CGRect)?

    // MARK: - Initialization

    override init() {
        super.init()
        configureLayerHierarchy()
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? LockScreenEdgeLightLayer {
            self.ringColor = other.ringColor
            self.width = other.width
            self.blurRadius = other.blurRadius
            self.insets = other.insets
            self.menuBarHeight = other.menuBarHeight
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayerHierarchy()
    }

    private func configureLayerHierarchy() {
        backgroundColor = NSColor.clear.cgColor
        isOpaque = false
        masksToBounds = true
        actions = Self.disabledImplicitActions

        containerLayer.backgroundColor = NSColor.clear.cgColor
        containerLayer.isOpaque = false
        containerLayer.masksToBounds = false
        containerLayer.cornerCurve = .continuous
        // Rasterize the 8-shadow blur tree ONCE into a single GPU Metal texture at 1x logical scale
        // (1470x956) so fade-in / fade-out opacity animations run at locked 60/120 Hz (<0.1 ms/frame)
        // instead of re-computing 8 full-screen Gaussian blurs on every frame.
        containerLayer.shouldRasterize = true
        containerLayer.rasterizationScale = 1.0
        containerLayer.actions = Self.disabledImplicitActions

        solidRingContainer.backgroundColor = NSColor.clear.cgColor
        solidRingContainer.isOpaque = false
        solidRingContainer.masksToBounds = false
        solidRingContainer.cornerCurve = .continuous
        solidRingContainer.actions = Self.disabledImplicitActions

        // Configure the 4 additive (`plusL`, opacity 0.87) glow layers (`replica-spec.tsv` rows 36-40).
        let additiveSpecs: [(layer: CAShapeLayer, radius: CGFloat)] = [
            (outerShadowLayer, LockScreenEdgeLightSpec.outerShadowRadius),
            (outerShadowHighlightLayer, LockScreenEdgeLightSpec.outerHighlightShadowRadius),
            (innerShadowLayer, LockScreenEdgeLightSpec.innerShadowRadius),
            (innerShadowHighlightLayer, LockScreenEdgeLightSpec.innerHighlightShadowRadius),
        ]
        for spec in additiveSpecs {
            configureRingStrokeLayer(
                spec.layer,
                shadowRadius: spec.radius,
                opacity: LockScreenEdgeLightSpec.additiveLayerOpacity,
                compositingFilterName: LockScreenEdgeLightSpec.additiveCompositingFilterName
            )
        }

        // Configure the 3 solid-ring layers (`55 / 30 / 25` pt shadow radii, `replica-spec.tsv` row 40).
        configureRingStrokeLayer(
            innerRing,
            shadowRadius: LockScreenEdgeLightSpec.innerRingGlowShadowRadius,
            opacity: LockScreenEdgeLightSpec.innerRingOpacity,
            compositingFilterName: nil
        )
        configureRingStrokeLayer(
            solidRingInnerShadow,
            shadowRadius: LockScreenEdgeLightSpec.solidRingInnerShadowRadius,
            opacity: LockScreenEdgeLightSpec.solidRingShadowLayerOpacity,
            compositingFilterName: nil
        )
        configureRingStrokeLayer(
            solidRingOuterShadow,
            shadowRadius: LockScreenEdgeLightSpec.solidRingOuterShadowRadius,
            opacity: LockScreenEdgeLightSpec.solidRingShadowLayerOpacity,
            compositingFilterName: nil
        )

        // Configure bright core stroke inside `innerRing` (scales with `halfBorder` for full studio illumination).
        brightCoreLayer.fillColor = nil
        brightCoreLayer.lineWidth = LockScreenEdgeLightSpec.brightCoreMinLineWidth
        brightCoreLayer.shadowRadius = LockScreenEdgeLightSpec.brightCoreShadowRadius
        brightCoreLayer.shadowOpacity = LockScreenEdgeLightSpec.shadowOpacity
        brightCoreLayer.shadowOffset = .zero
        brightCoreLayer.cornerCurve = .continuous
        brightCoreLayer.actions = Self.disabledImplicitActions
        innerRing.addSublayer(brightCoreLayer)

        // Configure masking layers for `solidRingInnerShadow` and `solidRingOuterShadow`.
        for maskLayer in [solidRingInnerShadowMaskingLayer, solidRingOuterShadowMaskingLayer] {
            maskLayer.backgroundColor = NSColor.clear.cgColor
            maskLayer.fillColor = NSColor.white.cgColor
            maskLayer.strokeColor = nil
            maskLayer.cornerCurve = .continuous
            maskLayer.actions = Self.disabledImplicitActions
        }
        solidRingOuterShadowMaskingLayer.fillRule = .evenOdd
        solidRingInnerShadow.mask = solidRingInnerShadowMaskingLayer
        solidRingOuterShadow.mask = solidRingOuterShadowMaskingLayer

        // Exact `RingLightHelper` sublayer z-order:
        //   solidRingContainer: [innerRing, solidRingInnerShadow, solidRingOuterShadow]
        //   containerLayer:     [outerShadow, outerShadowHighlight, innerShadow, innerShadowHighlight, solidRingContainer]
        solidRingContainer.sublayers = [
            innerRing,
            solidRingInnerShadow,
            solidRingOuterShadow,
        ]
        containerLayer.sublayers = [
            outerShadowLayer,
            outerShadowHighlightLayer,
            innerShadowLayer,
            innerShadowHighlightLayer,
            solidRingContainer,
        ]
        addSublayer(containerLayer)

        applyColors()
        setNeedsLayout()
    }

    private func configureRingStrokeLayer(
        _ layer: CAShapeLayer,
        shadowRadius: CGFloat,
        opacity: Float,
        compositingFilterName: String?
    ) {
        layer.backgroundColor = NSColor.clear.cgColor
        layer.fillColor = nil
        layer.lineJoin = .round
        layer.lineCap = .round
        layer.shadowRadius = shadowRadius
        layer.shadowOpacity = LockScreenEdgeLightSpec.shadowOpacity
        layer.shadowOffset = .zero
        layer.opacity = opacity
        layer.compositingFilter = compositingFilterName
        layer.cornerCurve = .continuous
        layer.masksToBounds = false
        layer.actions = Self.disabledImplicitActions
    }

    // MARK: - Public Parameter Update

    /// Atomically updates normalized strength (`0...1` -> identity `width`), normalized color temperature (`0...1`),
    /// insets, and top menu-bar / notch clearance inside a disabled-actions transaction.
    /// No-ops cleanly when parameters and bounds are unchanged to preserve `containerLayer.shouldRasterize`'s GPU cache.
    func applyParameters(
        strength: Double,
        tint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint,
        insets: CGFloat = LockScreenEdgeLightSpec.defaultLitInset,
        menuBarHeight: CGFloat
    ) {
        let clampedWidth = LockScreenEdgeLightSpec.normalizedWidth(forEffectStrength: strength)
        let clampedTint = LockScreenEdgeLightSpec.clampedUnit(tint)
        let clampedInsets = max(0.0, insets)
        let clampedMenuBar = max(0.0, menuBarHeight)

        if let prev = lastAppliedParameterKey,
           abs(prev.width - clampedWidth) < 1e-4,
           abs(prev.tint - clampedTint) < 1e-4,
           abs(prev.insets - clampedInsets) < 1e-3,
           abs(prev.menuBarHeight - clampedMenuBar) < 1e-3,
           prev.bounds == bounds,
           lastComputedRingRect != .zero {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.width = clampedWidth
        self.insets = clampedInsets
        self.menuBarHeight = clampedMenuBar
        self.ringColor = Self.cgColor(forNormalizedTint: clampedTint)
        layoutSublayers()
        lastAppliedParameterKey = (
            width: clampedWidth,
            tint: clampedTint,
            insets: clampedInsets,
            menuBarHeight: clampedMenuBar,
            bounds: bounds
        )
        CATransaction.commit()
    }

    // MARK: - Layout

    override func layoutSublayers() {
        super.layoutSublayers()

        let fullBounds = bounds
        guard fullBounds.width > 4.0, fullBounds.height > 4.0 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        containerLayer.frame = fullBounds
        solidRingContainer.frame = fullBounds

        // Standard AppKit non-flipped coordinates (`y = 0` bottom, `y = height` top):
        // inset bottom by `insets`, top by `insets + menuBarHeight`, left/right by `insets`.
        let clampedMenuBar = min(max(0.0, menuBarHeight), max(0.0, fullBounds.height - 2.0 * insets - 8.0))
        let ringRect = CGRect(
            x: insets,
            y: insets,
            width: max(4.0, fullBounds.width - 2.0 * insets),
            height: max(4.0, fullBounds.height - 2.0 * insets - clampedMenuBar)
        )

        let border = LockScreenEdgeLightSpec.borderWidth(forNormalizedWidth: width)
        let halfBorder = LockScreenEdgeLightSpec.halfBorderWidth(forNormalizedWidth: width)
        let radii = LockScreenEdgeLightSpec.cornerRadii(forBorderWidth: border, ringSize: ringRect.size)

        lastComputedRingRect = ringRect
        lastComputedBorderWidth = border
        lastComputedHalfBorderWidth = halfBorder
        lastComputedCornerRadii = radii

        let strokeRect = ringRect.insetBy(dx: halfBorder, dy: halfBorder)
        let strokePath = Self.roundedRectPath(in: strokeRect, cornerRadius: radii.mid)

        // 4 additive glow layers (110 / 75 / 90 / 65 pt shadow radii, opacity 0.87, plusL).
        for layer in [outerShadowLayer, outerShadowHighlightLayer, innerShadowLayer, innerShadowHighlightLayer] {
            layer.frame = fullBounds
            layer.path = strokePath
            layer.lineWidth = border
            layer.cornerRadius = radii.mid
        }

        // Solid ring layers (55 / 30 / 25 pt shadow radii).
        // `innerRing` fills the full studio ring thickness (`border`) with a luminous core (`brightCoreLayer`)
        // so the 60..100 pt border delivers strong, even frontal fill across all four edges.
        innerRing.frame = fullBounds
        innerRing.path = strokePath
        innerRing.lineWidth = border
        innerRing.cornerRadius = radii.mid

        brightCoreLayer.frame = fullBounds
        brightCoreLayer.path = strokePath
        brightCoreLayer.lineWidth = max(
            LockScreenEdgeLightSpec.brightCoreMinLineWidth,
            halfBorder * LockScreenEdgeLightSpec.brightCoreWidthRatio
        )
        brightCoreLayer.cornerRadius = radii.mid

        solidRingInnerShadow.frame = fullBounds
        solidRingInnerShadow.path = strokePath
        solidRingInnerShadow.lineWidth = border
        solidRingInnerShadow.cornerRadius = radii.inner

        solidRingOuterShadow.frame = fullBounds
        solidRingOuterShadow.path = strokePath
        solidRingOuterShadow.lineWidth = border
        solidRingOuterShadow.cornerRadius = radii.outer

        // Mask `solidRingInnerShadow` cleanly to the interior of `ringRect`.
        solidRingInnerShadowMaskingLayer.frame = fullBounds
        solidRingInnerShadowMaskingLayer.path = Self.roundedRectPath(in: ringRect, cornerRadius: radii.outer)
        solidRingInnerShadowMaskingLayer.cornerRadius = radii.outer

        // Mask `solidRingOuterShadow` cleanly to the outer ring + screen corners (even-odd punchout of inner cutout).
        let innerCutout = ringRect.insetBy(dx: border, dy: border)
        let outerMaskPath = CGMutablePath()
        outerMaskPath.addRect(fullBounds)
        if innerCutout.width > 2.0 && innerCutout.height > 2.0 {
            outerMaskPath.addPath(Self.roundedRectPath(in: innerCutout, cornerRadius: radii.inner))
        }
        solidRingOuterShadowMaskingLayer.frame = fullBounds
        solidRingOuterShadowMaskingLayer.path = outerMaskPath
        solidRingOuterShadowMaskingLayer.cornerRadius = radii.outer
    }

    // MARK: - Color Chain (`replica-spec.tsv` rows 13-14, 45, 48-51)

    /// Converts normalized tint (`0...1`) to an sRGB `CGColor` via the exact 21-point piecewise-linear formula.
    nonisolated static func cgColor(forNormalizedTint tint: Double) -> CGColor {
        let comps = LockScreenEdgeLightSpec.srgbColorComponents(forNormalizedTint: tint)
        return NSColor(srgbRed: comps.r, green: comps.g, blue: comps.b, alpha: 1.0).cgColor
    }

    /// Replicates `RingLightHelper`'s color highlight chain (`colorWithCGColor` -> `deviceRGBColorSpace`
    /// -> `getHue:saturation:brightness:alpha:` -> `colorWithHue:saturation:brightness:alpha:`).
    private static func deriveColorVariants(from baseColor: CGColor) -> (
        baseShadow: CGColor,
        highlightShadow: CGColor,
        brightCore: CGColor
    ) {
        guard let nsColor = NSColor(cgColor: baseColor),
              let rgbColor = nsColor.usingColorSpace(.deviceRGB) ?? nsColor.usingColorSpace(.sRGB) else {
            return (baseColor, baseColor, NSColor.white.cgColor)
        }

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 1
        rgbColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        let baseShadowAlpha = max(0.0, min(1.0, brightness + LockScreenEdgeLightSpec.shadowAlphaDelta))
        let baseShadow = NSColor(
            deviceHue: hue,
            saturation: saturation,
            brightness: brightness,
            alpha: baseShadowAlpha
        ).cgColor

        // Preserve achromatic neutral white (`tint = 0.5`, where `saturation == 0` and AppKit reports `hue == 0`)
        // so adding `+0.10` saturation does not introduce a pink tint on neutral white illumination.
        let hiSat: CGFloat = saturation > 0.001
            ? min(1.0, max(0.0, saturation + LockScreenEdgeLightSpec.highlightSaturationDelta))
            : 0.0
        let hiBright = min(1.0, max(0.0, max(1.0, brightness + LockScreenEdgeLightSpec.highlightBrightnessDelta)))
        let hiAlpha = max(0.0, min(1.0, brightness + LockScreenEdgeLightSpec.shadowAlphaDelta))
        let highlightShadow = NSColor(
            deviceHue: hue,
            saturation: hiSat,
            brightness: hiBright,
            alpha: hiAlpha
        ).cgColor

        let coreColor = NSColor(
            deviceHue: hue,
            saturation: saturation * LockScreenEdgeLightSpec.brightCoreSaturationScale,
            brightness: 1.0,
            alpha: 1.0
        ).cgColor

        return (baseShadow, highlightShadow, coreColor)
    }

    private func applyColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let variants = Self.deriveColorVariants(from: ringColor)

        innerRing.strokeColor = ringColor
        innerRing.shadowColor = ringColor

        brightCoreLayer.strokeColor = variants.brightCore
        brightCoreLayer.shadowColor = variants.brightCore

        solidRingOuterShadow.strokeColor = ringColor
        solidRingOuterShadow.shadowColor = ringColor

        solidRingInnerShadow.strokeColor = ringColor
        solidRingInnerShadow.shadowColor = ringColor

        outerShadowLayer.strokeColor = variants.baseShadow
        outerShadowLayer.shadowColor = variants.baseShadow

        innerShadowLayer.strokeColor = variants.baseShadow
        innerShadowLayer.shadowColor = variants.baseShadow

        outerShadowHighlightLayer.strokeColor = variants.highlightShadow
        outerShadowHighlightLayer.shadowColor = variants.highlightShadow

        innerShadowHighlightLayer.strokeColor = variants.highlightShadow
        innerShadowHighlightLayer.shadowColor = variants.highlightShadow
    }

    // MARK: - Diagnostics & Deterministic Offscreen Render

    func diagnostics() -> LockScreenEdgeLightLayerDiagnostics {
        let additiveLayers = [
            outerShadowLayer,
            innerShadowLayer,
            outerShadowHighlightLayer,
            innerShadowHighlightLayer,
        ]
        let allActiveNodes: [CALayer] = [
            containerLayer,
            outerShadowLayer,
            outerShadowHighlightLayer,
            innerShadowLayer,
            innerShadowHighlightLayer,
            solidRingContainer,
            innerRing,
            solidRingInnerShadow,
            solidRingInnerShadowMaskingLayer,
            solidRingOuterShadow,
            solidRingOuterShadowMaskingLayer,
        ]
        let allRadii: [CGFloat] = [
            outerShadowLayer.shadowRadius,
            innerShadowLayer.shadowRadius,
            outerShadowHighlightLayer.shadowRadius,
            innerShadowHighlightLayer.shadowRadius,
            solidRingInnerShadow.shadowRadius,
            solidRingOuterShadow.shadowRadius,
            innerRing.shadowRadius,
        ]
        return LockScreenEdgeLightLayerDiagnostics(
            fieldCount: LockScreenEdgeLightSpec.ringLightLayerFieldCount,
            activeLayerNodeCount: allActiveNodes.count,
            shadowRadii: allRadii,
            additiveLayerCount: additiveLayers.count,
            additiveLayerOpacities: additiveLayers.map(\.opacity),
            additiveCompositingFilters: additiveLayers.compactMap { $0.compositingFilter as? String },
            borderWidth: lastComputedBorderWidth,
            halfBorderWidth: lastComputedHalfBorderWidth,
            normalizedWidth: width,
            insets: insets,
            menuBarHeight: menuBarHeight,
            outerCornerRadius: lastComputedCornerRadii.outer,
            midCornerRadius: lastComputedCornerRadii.mid,
            innerCornerRadius: lastComputedCornerRadii.inner,
            shadowOpacity: outerShadowLayer.shadowOpacity,
            usesContinuousCornerCurve: allActiveNodes.dropFirst().allSatisfy { $0.cornerCurve == .continuous },
            ringRect: lastComputedRingRect
        )
    }

    /// Renders this layer deterministically into an RGBA `CGImage` for visual verification and luminance audits.
    func renderOffscreenImage(size: CGSize, scale: CGFloat = 2.0) -> CGImage? {
        let pixelW = max(1, Int((size.width * scale).rounded()))
        let pixelH = max(1, Int((size.height * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = CGRect(origin: .zero, size: size)
        contentsScale = scale
        applyContentsScale(scale, to: self)
        layoutSublayers()
        CATransaction.commit()

        ctx.scaleBy(x: scale, y: scale)
        render(in: ctx)
        return ctx.makeImage()
    }

    private func applyContentsScale(_ scale: CGFloat, to layer: CALayer) {
        layer.contentsScale = scale
        if let mask = layer.mask {
            applyContentsScale(scale, to: mask)
        }
        for sub in layer.sublayers ?? [] {
            applyContentsScale(scale, to: sub)
        }
    }

    private static func roundedRectPath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        guard rect.width > 0.0, rect.height > 0.0 else {
            return CGPath(rect: .zero, transform: nil)
        }
        let maxR = min(rect.width, rect.height) * 0.5
        let clampedR = max(0.0, min(cornerRadius, maxR))
        return CGPath(
            roundedRect: rect,
            cornerWidth: clampedR,
            cornerHeight: clampedR,
            transform: nil
        )
    }

    private static var disabledImplicitActions: [String: any CAAction] {
        [
            "bounds": NSNull(),
            "frame": NSNull(),
            "position": NSNull(),
            "opacity": NSNull(),
            "path": NSNull(),
            "lineWidth": NSNull(),
            "strokeColor": NSNull(),
            "shadowColor": NSNull(),
            "shadowRadius": NSNull(),
            "cornerRadius": NSNull(),
            "sublayers": NSNull(),
            "mask": NSNull(),
        ]
    }
}
