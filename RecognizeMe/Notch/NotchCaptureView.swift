// SPDX-License-Identifier: GPL-3.0-only
//
//  NotchCaptureView.swift
//  RecognizeMe
//
//  The expanding pure-black Notch capture surface:
//    - Anchored seamlessly to the MacBook physical notch (or screen top bezel fallback)
//    - Rounded-rectangle live camera preview (`aspectFill`, NOT clipped to a circle,
//      sharing the single `AVCaptureSession` via `AVCaptureVideoPreviewLayer`)
//    - Circular cutout blur overlay (`VideoPreviewBlurMaskView`-style) + 4-segment circular ring
//      + completion checkmark inside the ring
//    - Guidance / feedback text centered directly below the rounded square inside the black panel
//    - Subtle top-right close button on the preview (hidden on `.saved` & snapshots) alongside Esc/⌘. cancellation
//

import AppKit
import AVFoundation
import QuartzCore
import SwiftUI

struct NotchCaptureView: View {
    let coordinator: CaptureCoordinator
    var language: AppLocaleOverride? = nil
    var immediateForSnapshot: Bool = false
    /// Optional explicit presentation override for deterministic frame-by-frame recording.
    var ringPresentationOverride: RingPresentation? = nil

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    var body: some View {
        let metrics = coordinator.notchMetrics
        let expanded = coordinator.isNotchExpanded
        let contentVisible = coordinator.isNotchContentVisible

        let currentBodyWidth = expanded ? metrics.expandedBodyWidth : metrics.collapsedWidth
        let currentHeight = expanded ? metrics.expandedHeight : metrics.collapsedHeight
        let currentEarRadius = expanded ? metrics.expandedEarRadius : metrics.collapsedEarRadius
        let currentBottomCorner = expanded ? metrics.expandedBottomCornerRadius : metrics.collapsedBottomCornerRadius

        let panelShape = NotchPanelShape(
            bodyWidth: currentBodyWidth,
            height: currentHeight,
            earRadius: currentEarRadius,
            bottomCornerRadius: currentBottomCorner
        )

        ZStack(alignment: .top) {
            // Pure-black morphing Notch silhouette with soft ambient shadow on screen.
            // Keep blur radius & offset constant so CoreAnimation animates only shadow opacity.
            panelShape
                .fill(Color.black)
                .shadow(
                    color: Color.black.opacity(expanded ? 0.52 : 0.0),
                    radius: 24,
                    x: 0,
                    y: 12
                )

            // Capture content clipped smoothly inside the morphing black notch silhouette.
            VStack(spacing: 0) {
                // Top forehead space that fuses with the physical camera notch.
                Spacer()
                    .frame(height: metrics.topCameraClearance)

                // 1. Rounded-rectangle live camera preview (`aspectFill`, NOT clipped to circle)
                //    + Gaussian blur starting ONLY once all enrollment finishes (`.saved`, never during
                //      the `"Look straight ahead."` / `.saving` prompt!)
                //    + unified Liquid Glass ring & checkmark.
                ZStack {
                    let shouldBlurPreview = (coordinator.phase == .saved)

                    let showingLiveVideo = (coordinator.previewLayer != nil && coordinator.hasLiveCameraFrame)

                    if !showingLiveVideo || coordinator.showsSimulatedCameraBackdrop {
                        SimulatedPreviewBackdrop(
                            isBlurred: !showingLiveVideo && shouldBlurPreview,
                            showSilhouette: coordinator.showsSimulatedCameraBackdrop,
                            facePresent: coordinator.simulatedFacePresent
                        )
                        .transition(.opacity)
                        .animation(.easeOut(duration: 0.22), value: showingLiveVideo)
                    }

                    if let previewLayer = coordinator.previewLayer {
                        VideoPreviewHostView(
                            previewLayer: previewLayer,
                            followDriver: coordinator.previewFollowDriver,
                            zoomScale: 1.0,
                            cornerRadius: metrics.previewCornerRadius,
                            reduceMotion: accessibilityReduceMotion,
                            isBlurred: shouldBlurPreview
                        )
                        .opacity(coordinator.hasLiveCameraFrame ? 1.0 : 0.0)
                        .animation(.easeOut(duration: 0.20), value: coordinator.hasLiveCameraFrame)
                    }

                    // Unified `RingPresentation`-driven cutout veil + Liquid Glass ring + checkmark.
                    CaptureOverlayStageView(
                        stage: coordinator.ringStage,
                        fillState: coordinator.fillState,
                        showCheckmark: coordinator.showCheckmark,
                        cutoutDiameter: CaptureConstants.ringCutoutDiameter,
                        isPreviewBlurred: shouldBlurPreview,
                        presentationOverride: ringPresentationOverride,
                        immediateCheckmarkForSnapshot: immediateForSnapshot
                    )
                }
                .frame(width: metrics.previewSize, height: metrics.previewSize)
                .clipShape(RoundedRectangle(cornerRadius: metrics.previewCornerRadius, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if !immediateForSnapshot && contentVisible && coordinator.phase != .saved && !coordinator.isCancellingCapture {
                        NotchCancelButton(
                            helpText: CaptureStrings.cancelButtonTitle(language: language),
                            action: {
                                coordinator.cancelCapture(source: "notch_close_button")
                            }
                        )
                        .padding(10)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: metrics.previewCornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )

                // 2. Guidance / feedback text centered directly below the rounded square inside the black panel.
                NotchGuidanceTextView(
                    content: coordinator.resolvedGuidance(language: language)
                )
                .frame(width: metrics.previewSize, height: metrics.guidanceAreaHeight)
                .padding(.top, 14)

                Spacer(minLength: 0)
            }
            .frame(width: metrics.expandedBodyWidth, height: metrics.expandedHeight, alignment: .top)
            .opacity(contentVisible ? 1.0 : 0.0)
            .scaleEffect(contentVisible ? 1.0 : 0.92, anchor: .top)
            .clipShape(panelShape)
        }
        .frame(
            width: metrics.panelWindowFrame.width,
            height: metrics.panelWindowFrame.height,
            alignment: .top
        )
        .environment(\.colorScheme, .dark)
        .animation(
            expanded
                ? .spring(duration: 0.44, bounce: 0.0)
                : .spring(duration: 0.34, bounce: 0.0),
            value: expanded
        )
        .animation(
            contentVisible
                ? .easeOut(duration: 0.20)
                : .easeIn(duration: 0.14),
            value: contentVisible
        )
    }
}

// MARK: - Isolated Leaf Cancel Control Inside Notch Preview

private struct NotchCancelButton: View {
    let helpText: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.black.opacity(isHovered ? 0.68 : 0.44))
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(isHovered ? 0.34 : 0.18), lineWidth: 0.75)
                    )
                    .frame(width: 26, height: 26)

                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(isHovered ? 0.96 : 0.78))
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

// MARK: - Live Video Preview Host

/// Hosts the externally provided `AVCaptureVideoPreviewLayer` with display-only Center Stage follow
/// (clipped strictly inside the rounded preview card) and applies CoreAnimation
/// `CAFilter("gaussianBlur")` (`inputNormalizeEdges = true`) when setup completes so the live
/// camera feed smoothly blurs behind the contracted Liquid Glass ring & checkmark.
struct VideoPreviewHostView: NSViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer
    var followDriver: EnrollmentPreviewFollowDriver? = nil
    var zoomScale: CGFloat = 1.0
    var cornerRadius: CGFloat = 28.0
    var reduceMotion: Bool = false
    var isBlurred: Bool = false

    func makeNSView(context: Context) -> VideoPreviewNSView {
        let view = VideoPreviewNSView()
        view.attach(
            previewLayer: previewLayer,
            followDriver: followDriver,
            zoomScale: zoomScale,
            cornerRadius: cornerRadius,
            reduceMotion: reduceMotion,
            isBlurred: isBlurred
        )
        return view
    }

    func updateNSView(_ nsView: VideoPreviewNSView, context: Context) {
        nsView.attach(
            previewLayer: previewLayer,
            followDriver: followDriver,
            zoomScale: zoomScale,
            cornerRadius: cornerRadius,
            reduceMotion: reduceMotion,
            isBlurred: isBlurred
        )
    }

    static func dismantleNSView(_ nsView: VideoPreviewNSView, coordinator: ()) {
        nsView.teardown()
    }
}

@MainActor
private final class PreviewFollowDisplayLinkProxy: NSObject {
    weak var owner: VideoPreviewNSView?

    @objc func handleDisplayLinkTick(_ link: CADisplayLink) {
        owner?.handleDisplayLinkTick()
    }
}

final class VideoPreviewNSView: NSView {
    private weak var hostedLayer: AVCaptureVideoPreviewLayer?
    private weak var followDriver: EnrollmentPreviewFollowDriver?
    private var baseZoomScale: CGFloat = 1.0
    private var cornerRadius: CGFloat = 28.0
    private var swiftUIReduceMotion: Bool = false
    private var isCurrentlyBlurred: Bool = false
    private let blurTargetRadius: Double = 13.0

    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var displayLinkProxy: PreviewFollowDisplayLinkProxy?
    nonisolated(unsafe) private var accessibilityObserver: NSObjectProtocol?
    private var lastAppliedBoundsSize: CGSize = .zero
    private var lastAppliedAffineTransform: CGAffineTransform? = nil

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        configureBackingLayerClipping()
        observeAccessibilityOptions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        displayLink?.invalidate()
        if let obs = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    override var isFlipped: Bool { false }

    func attach(
        previewLayer: AVCaptureVideoPreviewLayer,
        followDriver: EnrollmentPreviewFollowDriver? = nil,
        zoomScale: CGFloat,
        cornerRadius: CGFloat = 28.0,
        reduceMotion: Bool = false,
        isBlurred: Bool
    ) {
        let zoomChanged = self.baseZoomScale != zoomScale
        let cornerChanged = self.cornerRadius != cornerRadius
        self.baseZoomScale = zoomScale
        self.cornerRadius = cornerRadius
        self.swiftUIReduceMotion = reduceMotion
        if cornerChanged || layer?.cornerRadius != cornerRadius {
            configureBackingLayerClipping()
        }
        if accessibilityObserver == nil {
            observeAccessibilityOptions()
        }

        let layerChanged = hostedLayer !== previewLayer
        if layerChanged {
            if let oldLayer = hostedLayer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                oldLayer.transform = CATransform3DIdentity
                CATransaction.commit()
                oldLayer.removeFromSuperlayer()
            }
            previewLayer.removeFromSuperlayer()
            previewLayer.videoGravity = .resizeAspectFill
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.transform = CATransform3DIdentity
            CATransaction.commit()
            layer?.addSublayer(previewLayer)
            hostedLayer = previewLayer
            lastAppliedBoundsSize = .zero
            lastAppliedAffineTransform = nil
            isCurrentlyBlurred = false
            applyBlur(isBlurred, animated: false)
        } else if isBlurred != isCurrentlyBlurred {
            applyBlur(isBlurred, animated: true)
        }

        if self.followDriver !== followDriver {
            self.followDriver?.unbind(owner: self)
            self.followDriver = followDriver
            followDriver?.bind(owner: self) { [weak self] in
                self?.syncFollowState()
            }
        }

        syncReduceMotionState()

        if layerChanged || zoomChanged {
            needsLayout = true
        }
        syncFollowState()
    }

    func teardown() {
        stopDisplayLink()
        followDriver?.unbind(owner: self)
        followDriver = nil
        if let obs = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            accessibilityObserver = nil
        }
        if let hostedLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
        hostedLayer = nil
        lastAppliedBoundsSize = .zero
        lastAppliedAffineTransform = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncFollowState()
    }

    private func observeAccessibilityOptions() {
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncReduceMotionState()
                self.syncFollowState()
            }
        }
    }

    private var effectiveReduceMotion: Bool {
        swiftUIReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func syncReduceMotionState() {
        followDriver?.setReduceMotion(effectiveReduceMotion)
    }

    private func syncFollowState() {
        applyCurrentTransform(forceLayout: false)
        guard let driver = followDriver,
              !effectiveReduceMotion,
              window != nil,
              !driver.isSettled else {
            stopDisplayLink()
            return
        }
        startDisplayLinkIfNeeded()
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, window != nil else { return }
        followDriver?.markDisplayLinkStarted(at: CACurrentMediaTime())
        let proxy = PreviewFollowDisplayLinkProxy()
        proxy.owner = self
        let link = self.displayLink(
            target: proxy,
            selector: #selector(PreviewFollowDisplayLinkProxy.handleDisplayLinkTick(_:))
        )
        link.add(to: .main, forMode: .common)
        self.displayLinkProxy = proxy
        self.displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
    }

    fileprivate func handleDisplayLinkTick() {
        guard let driver = followDriver, !effectiveReduceMotion else {
            stopDisplayLink()
            applyCurrentTransform(forceLayout: false)
            return
        }
        _ = driver.advance(to: CACurrentMediaTime())
        applyCurrentTransform(forceLayout: false)
        if driver.isSettled {
            stopDisplayLink()
        }
    }

    private func applyBlur(_ blurred: Bool, animated: Bool) {
        isCurrentlyBlurred = blurred
        guard let targetLayer = hostedLayer ?? layer else { return }

        let targetRadius: Double = blurred ? blurTargetRadius : 0.0
        let startRadius: Double = blurred ? 0.0 : blurTargetRadius

        // Use CoreAnimation `CAFilter("gaussianBlur")` with `inputNormalizeEdges = true`
        // for edge-artifact-free GPU blur on the live AVCaptureVideoPreviewLayer.
        if let filter = Self.makeGaussianBlurFilter(initialRadius: animated ? startRadius : targetRadius) {
            if targetLayer.filters == nil || targetLayer.filters?.isEmpty == true {
                targetLayer.filters = [filter]
            }
            if animated {
                let anim = CABasicAnimation(keyPath: "filters.gaussianBlur.inputRadius")
                anim.fromValue = startRadius
                anim.toValue = targetRadius
                anim.duration = 0.44
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                targetLayer.add(anim, forKey: "previewGaussianBlur")
            }
            targetLayer.setValue(targetRadius, forKeyPath: "filters.gaussianBlur.inputRadius")
            if !blurred && !animated {
                targetLayer.filters = nil
            }
        }
    }

    private static func makeGaussianBlurFilter(initialRadius: Double) -> NSObject? {
        guard let cls = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("filterWithType:")
        guard cls.responds(to: selector),
              let unmanaged = cls.perform(selector, with: "gaussianBlur"),
              let filter = unmanaged.takeUnretainedValue() as? NSObject else {
            return nil
        }
        filter.setValue("gaussianBlur", forKey: "name")
        filter.setValue(initialRadius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        return filter
    }

    override func layout() {
        super.layout()
        configureBackingLayerClipping()
        applyCurrentTransform(forceLayout: true)
    }

    private func configureBackingLayerClipping() {
        layer?.masksToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
    }

    private func applyCurrentTransform(forceLayout: Bool) {
        guard let previewLayer = hostedLayer else { return }
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }

        let baseZoom = max(1.0, baseZoomScale)
        let followTransform: EnrollmentPreviewFollowTransform
        if effectiveReduceMotion {
            followTransform = EnrollmentPreviewFollowTransform(zoom: baseZoom, offset: .zero)
        } else if let driver = followDriver {
            let raw = driver.currentTransform
            followTransform = EnrollmentPreviewFollowTransform(
                zoom: max(baseZoom, raw.zoom),
                offset: raw.offset
            )
        } else {
            followTransform = EnrollmentPreviewFollowTransform(zoom: baseZoom, offset: .zero)
        }

        let isFlippedGeometry = layer?.isGeometryFlipped ?? false
        let affine = followTransform.layerAffineTransform(in: b, isGeometryFlipped: isFlippedGeometry)
        let needsMirrorFix = previewLayer.connection.map {
            $0.isVideoMirroringSupported && !$0.isVideoMirrored
        } ?? false

        if !forceLayout && !needsMirrorFix && b.size == lastAppliedBoundsSize && affine == lastAppliedAffineTransform {
            return
        }

        lastAppliedBoundsSize = b.size
        lastAppliedAffineTransform = affine

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if previewLayer.anchorPoint != CGPoint(x: 0.5, y: 0.5) {
            previewLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        }
        let targetBounds = CGRect(origin: .zero, size: b.size)
        if previewLayer.bounds != targetBounds {
            previewLayer.bounds = targetBounds
        }
        let targetPosition = CGPoint(x: b.midX, y: b.midY)
        if previewLayer.position != targetPosition {
            previewLayer.position = targetPosition
        }
        previewLayer.setAffineTransform(affine)
        if let connection = previewLayer.connection,
           connection.isVideoMirroringSupported,
           !connection.isVideoMirrored {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        CATransaction.commit()
    }
}

// MARK: - Guidance / Feedback Text Area

private struct NotchGuidanceTextView: View {
    let content: GuidanceDisplayContent

    var body: some View {
        VStack(alignment: .center, spacing: 3) {
            if let title = content.title {
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let subtitle = content.subtitle {
                Text(subtitle)
                    .font(.system(
                        size: content.title == nil ? 14.0 : 12.5,
                        weight: content.title == nil ? .medium : .regular
                    ))
                    .foregroundStyle(Color.white.opacity(content.title == nil ? 0.92 : 0.68))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .id(content)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.22), value: content)
    }
}

// MARK: - Warm-up / Demo Preview Backdrop (used only while camera warms up or in demo snapshot mode)

private struct SimulatedPreviewBackdrop: View {
    let isBlurred: Bool
    let showSilhouette: Bool
    let facePresent: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.19, green: 0.19, blue: 0.18),
                    Color(red: 0.11, green: 0.11, blue: 0.10),
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [
                    Color(red: 0.34, green: 0.32, blue: 0.30).opacity(showSilhouette && facePresent ? 0.52 : 0.22),
                    Color.clear,
                ],
                center: .center,
                startRadius: 10,
                endRadius: 150
            )

            if showSilhouette && facePresent {
                VStack(spacing: 10) {
                    Ellipse()
                        .fill(Color(red: 0.64, green: 0.50, blue: 0.38).opacity(0.65))
                        .frame(width: 104, height: 132)
                    Capsule()
                        .fill(Color(red: 0.62, green: 0.62, blue: 0.60).opacity(0.50))
                        .frame(width: 210, height: 84)
                }
                .offset(y: 44)
                .transition(.opacity)
            }
        }
        .blur(radius: isBlurred ? 11.5 : 0.0)
        .scaleEffect(isBlurred ? 1.07 : 1.0)
        .animation(.easeInOut(duration: 0.44), value: isBlurred)
        .animation(.easeInOut(duration: 0.35), value: facePresent)
    }
}
