// SPDX-License-Identifier: GPL-3.0-only
//
//  PreviewApp.swift
//  FacePreprocessPreview
//
//  Small preview app for the recognition preprocessing added to `FaceAligner`:
//    - left: the input frame (live camera, a photo, or a synthetic demo scene) with the face box
//      (cyan) and the region the new system enlarges (yellow),
//    - right: the 112x112 crop the embedding model receives, old pipeline vs new system.
//
//  "Old pipeline" is the same `FaceAligner` with zoom and exposure normalization disabled, so both
//  columns run the real production code - only the settings differ.
//
//  Build and run: Tools/FacePreprocessPreview/build.sh --run
//  Optional launch flags: --camera, --distance 0.2, --ev -2
//

import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers
import Vision

// MARK: - Result types

struct FrameMetrics: Sendable {
    var hasFace = false
    var zoomFactor: Double = 1
    var legacyMean: Double = 0
    var newMean: Double = 0
    var gamma: Double = 1
    var gain: Double = 1
    var faceWidth: Double = 0
}

nonisolated struct AnalysisResult: @unchecked Sendable {
    let frame: CGImage
    let legacyCrop: CGImage?
    let newCrop: CGImage?
    let metrics: FrameMetrics
    /// Face box in top-left pixels of `frame`; used only for the follow-the-face preview motion.
    let faceBox: CGRect?
}

// MARK: - Frame analyzer (shared by camera, photo and demo scene)

nonisolated final class FrameAnalyzer: @unchecked Sendable {
    let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    private let newAligner = FaceAligner()
    private let legacyAligner: FaceAligner = {
        var config = FacePreprocessConfiguration.default
        config.minZoomFactor = 1_000
        config.maxZoomFactor = 1
        config.luminanceDeadband = 1_000
        return FaceAligner(preprocessConfiguration: config)
    }()

    /// Live camera frame: detect the face, then run both pipelines.
    func analyzeCameraFrame(_ frame: CGImage) -> AnalysisResult {
        guard let observation = newAligner.detectPrimaryFaceWithLandmarks(in: frame),
              let points = FaceAligner.extractFivePoints(
                  from: observation,
                  imageWidth: frame.width,
                  imageHeight: frame.height
              ) else {
            return analyze(frame: frame, points: nil, faceBox: nil)
        }
        let box = Self.topLeftBox(observation.boundingBox, width: frame.width, height: frame.height)
        return analyze(frame: frame, points: points, faceBox: box)
    }

    /// Runs the old and the new pipeline on one frame with known landmarks.
    func analyze(
        frame: CGImage,
        points: FivePointFaceLandmarks?,
        faceBox: CGRect?
    ) -> AnalysisResult {
        guard let points, let faceBox else {
            return AnalysisResult(
                frame: paint(frame: frame, faceBox: nil, zoomRect: nil, points: nil),
                legacyCrop: nil,
                newCrop: nil,
                metrics: FrameMetrics(),
                faceBox: nil
            )
        }

        let plan = FaceZoomPlanner.plan(
            imageWidth: frame.width,
            imageHeight: frame.height,
            fivePoints: points,
            targetSideLength: 112
        )
        let painted = paint(
            frame: frame,
            faceBox: faceBox,
            zoomRect: plan?.cropRectTopLeft,
            points: points
        )

        let legacy = legacyAligner.alignAndExtractGrayscale(from: frame, precomputedFivePoints: points)
        let enhanced = newAligner.alignAndExtractGrayscale(from: frame, precomputedFivePoints: points)

        var metrics = FrameMetrics()
        metrics.hasFace = legacy != nil && enhanced != nil
        metrics.zoomFactor = plan?.zoomFactor ?? 1
        metrics.faceWidth = Double(faceBox.width.rounded())
        if let legacy {
            let normalized = FaceLuminanceNormalizer.normalize(legacy)
            metrics.legacyMean = normalized.measuredMeanLuminance
            metrics.gamma = normalized.appliedGamma
            metrics.gain = normalized.appliedGain
        }
        if let enhanced {
            metrics.newMean = Double(enhanced.pixels.reduce(0) { $0 + Int($1) }) / Double(enhanced.pixels.count)
        }

        return AnalysisResult(
            frame: painted,
            legacyCrop: legacy.flatMap(Self.image(from:)),
            newCrop: enhanced.flatMap(Self.image(from:)),
            metrics: metrics,
            faceBox: faceBox
        )
    }

    // MARK: Drawing

    private func paint(
        frame: CGImage,
        faceBox: CGRect?,
        zoomRect: CGRect?,
        points: FivePointFaceLandmarks?
    ) -> CGImage {
        let width = frame.width
        let height = frame.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return frame }

        context.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))

        let frameHeight = CGFloat(height)
        context.setLineWidth(max(2, CGFloat(width) / 700))

        if let faceBox {
            context.setStrokeColor(CGColor(red: 0.30, green: 0.85, blue: 0.95, alpha: 0.95))
            context.stroke(Self.bottomLeft(faceBox, height: frameHeight))
        }
        if let zoomRect {
            context.setLineWidth(max(2.5, CGFloat(width) / 560))
            context.setStrokeColor(CGColor(red: 1.0, green: 0.80, blue: 0.20, alpha: 1.0))
            context.stroke(Self.bottomLeft(zoomRect, height: frameHeight))
        }
        if let points {
            let radius = max(3.5, CGFloat(width) / 380)
            context.setFillColor(CGColor(red: 1.0, green: 0.35, blue: 0.35, alpha: 1.0))
            for point in points.asArray {
                context.fillEllipse(in: CGRect(
                    x: point.x - radius,
                    y: frameHeight - point.y - radius,
                    width: radius * 2,
                    height: radius * 2
                ))
            }
        }
        return context.makeImage() ?? frame
    }

    // MARK: Helpers

    static func map(_ point: CGPoint, scale: CGFloat, origin: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + origin.x, y: point.y * scale + origin.y)
    }

    static func bottomLeft(_ rect: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    static func topLeftBox(_ box: CGRect, width: Int, height: Int) -> CGRect {
        CGRect(
            x: box.minX * CGFloat(width),
            y: (1.0 - box.maxY) * CGFloat(height),
            width: box.width * CGFloat(width),
            height: box.height * CGFloat(height)
        )
    }

    static func image(from crop: GrayscaleFaceCrop) -> CGImage? {
        let side = crop.sideLength
        guard let context = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let data = context.data else {
            return nil
        }
        crop.pixels.withUnsafeBytes { source in
            if let base = source.baseAddress {
                memcpy(data, base, side * side)
            }
        }
        return context.makeImage()
    }
}

// MARK: - Live camera feed

nonisolated final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let analyzer: FrameAnalyzer
    private let sessionQueue = DispatchQueue(label: "preview.camera.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "preview.camera.video", qos: .userInitiated)
    private let lock = NSLock()

    private var session: AVCaptureSession?
    private var isRunning = false
    private var startedAt: CFTimeInterval = 0
    private var lastProcessed: CFTimeInterval = 0
    /// Frames delivered by the camera (video queue only) - used for the start-up diagnostic line.
    private var receivedFrames = 0

    /// Minimum time between analysed frames (~6 Hz is plenty for a preview).
    private let frameInterval: CFTimeInterval = 0.15
    /// Skip the first frames while the camera ISP settles its exposure.
    private let warmupSeconds: CFTimeInterval = 0.6

    var onResult: (@Sendable (AnalysisResult) -> Void)?
    var onStatus: (@Sendable (String) -> Void)?

    init(analyzer: FrameAnalyzer) {
        self.analyzer = analyzer
        super.init()
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let alreadyRunning = self.session != nil
            self.lock.unlock()
            guard !alreadyRunning else { return }

            let session = AVCaptureSession()
            session.beginConfiguration()

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                self.onStatus?("No camera found.")
                return
            }
            session.addInput(input)

            // Same preset order as the product's lock-screen feed.
            if session.canSetSessionPreset(.hd1920x1080) {
                session.sessionPreset = .hd1920x1080
            } else if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            }

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            ]
            output.setSampleBufferDelegate(self, queue: self.videoQueue)
            guard session.canAddOutput(output) else {
                self.onStatus?("Cannot read frames from this camera.")
                return
            }
            session.addOutput(output)
            session.commitConfiguration()

            self.lock.lock()
            self.session = session
            self.isRunning = true
            self.startedAt = CACurrentMediaTime()
            self.lastProcessed = 0
            self.lock.unlock()

            session.startRunning()
            self.onStatus?("Camera running: \(device.localizedName) preset=\(session.sessionPreset.rawValue) status=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
        }
    }

    func stop() {
        lock.lock()
        let existing = session
        session = nil
        isRunning = false
        lock.unlock()
        guard let existing else { return }
        sessionQueue.async {
            if existing.isRunning {
                existing.stopRunning()
            }
        }
    }

    deinit {
        stop()
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        lock.lock()
        let running = isRunning
        let warm = now - startedAt >= warmupSeconds
        let due = now - lastProcessed >= frameInterval
        if running && warm && due {
            lastProcessed = now
        }
        lock.unlock()

        receivedFrames += 1
        if receivedFrames % 30 == 1 {
            FileHandle.standardError.write(Data(
                "[camera] frames=\(receivedFrames) warm=\(warm) due=\(due)\n".utf8
            ))
        }

        guard running, warm, due else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // `.upMirrored` matches the product's lock-screen feed and preview.
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(.upMirrored)
        guard oriented.extent.width >= 32, oriented.extent.height >= 32,
              let frame = analyzer.ciContext.createCGImage(oriented, from: oriented.extent) else {
            return
        }
        let result = analyzer.analyzeCameraFrame(frame)
        onResult?(result)
    }
}

// MARK: - Preview model

@MainActor
final class PreviewModel: ObservableObject {
    enum Mode {
        case scene
        case camera

        var title: String {
            switch self {
            case .scene: return "Simulated scene"
            case .camera: return "Live camera"
            }
        }
    }

    @Published private(set) var frame: CGImage?
    @Published private(set) var legacyCrop: CGImage?
    @Published private(set) var newCrop: CGImage?
    @Published private(set) var metrics = FrameMetrics()
    @Published private(set) var mode: Mode = .scene
    @Published private(set) var sourceName = "Synthetic demo face"
    @Published private(set) var message: String?

    /// Smooth "Center Stage"-style framing of the live preview.
    @Published private(set) var followCenter = CGPoint(x: 0.5, y: 0.5)
    @Published private(set) var followZoom: CGFloat = 1.0
    @Published var followFace = true {
        didSet {
            if !followFace {
                followCenter = CGPoint(x: 0.5, y: 0.5)
                followZoom = 1.0
            }
        }
    }

    /// Display size of the preview frame in points (kept in sync with `ContentView`).
    private let previewWidth: CGFloat = 620
    private let previewHeight: CGFloat = 349

    @Published var distance: Double = 1.0 { didSet { if mode == .scene { rebuildScene() } } }
    @Published var exposureEV: Double = 0.0 { didSet { if mode == .scene { rebuildScene() } } }

    private let frameWidth = 1024
    private let frameHeight = 576
    private let analyzer = FrameAnalyzer()
    private lazy var camera = CameraFeed(analyzer: analyzer)

    private var launchDistance: Double?
    private var launchEV: Double?
    private var launchCamera = false
    private var photo: DemoPhoto

    init() {
        self.photo = Self.makeSyntheticPhoto()
        let arguments = ProcessInfo.processInfo.arguments
        launchCamera = arguments.contains("--camera")
        if let index = arguments.firstIndex(of: "--distance"),
           index + 1 < arguments.count,
           let value = Double(arguments[index + 1]) {
            launchDistance = min(1.0, max(0.12, value))
        }
        if let index = arguments.firstIndex(of: "--ev"),
           index + 1 < arguments.count,
           let value = Double(arguments[index + 1]) {
            launchEV = min(2.0, max(-3.5, value))
        }
        rebuildScene()
    }

    /// Applies `--camera` / `--distance` / `--ev` once the view is on screen.
    func applyLaunchOverridesIfNeeded() {
        if let value = launchDistance {
            distance = value
        }
        launchDistance = nil
        if let value = launchEV {
            exposureEV = value
        }
        launchEV = nil
        if launchCamera {
            launchCamera = false
            startCamera()
        }
    }

    // MARK: Modes

    func startCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            launchCameraFeed()
        case .notDetermined:
            message = "Waiting for camera permission…"
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if granted {
                        self.launchCameraFeed()
                    } else {
                        self.message = "Camera access denied. Allow it in System Settings > Privacy & Security > Camera."
                    }
                }
            }
        case .denied, .restricted:
            message = "Camera access denied. Allow it in System Settings > Privacy & Security > Camera."
        @unknown default:
            message = "Camera access is not available."
        }
    }

    private func launchCameraFeed() {
        camera.stop()
        camera = CameraFeed(analyzer: analyzer)
        camera.onStatus = { status in
            DispatchQueue.main.async { [weak self] in
                self?.message = status
            }
        }
        camera.onResult = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.mode == .camera else { return }
                self.apply(result)
            }
        }
        mode = .camera
        sourceName = "Live camera"
        message = "Starting camera…"
        camera.start()
    }

    func useSyntheticDemo() {
        camera.stop()
        mode = .scene
        photo = Self.makeSyntheticPhoto()
        sourceName = "Synthetic demo face"
        message = nil
        distance = 1.0
        exposureEV = 0.0
        rebuildScene()
    }

    func openPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Pick a photo with one face."
        guard panel.runModal() == .OK, let url = panel.url else { return }

        camera.stop()
        mode = .scene
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            message = "Cannot read this image file."
            return
        }
        guard let observation = FaceAligner().detectPrimaryFaceWithLandmarks(in: image),
              let points = FaceAligner.extractFivePoints(
                  from: observation,
                  imageWidth: image.width,
                  imageHeight: image.height
              ) else {
            message = "No face found in this photo. Try another one."
            return
        }
        let box = FrameAnalyzer.topLeftBox(observation.boundingBox, width: image.width, height: image.height)
        photo = DemoPhoto(image: image, points: points, box: box, name: url.lastPathComponent)
        sourceName = url.lastPathComponent
        message = nil
        rebuildScene()
    }

    func resetSliders() {
        distance = 1.0
        exposureEV = 0.0
    }

    // MARK: Scene rendering

    private func rebuildScene() {
        guard mode == .scene else { return }
        let frameSize = CGSize(width: frameWidth, height: frameHeight)
        let fitScale = min(
            frameSize.width / CGFloat(photo.image.width),
            frameSize.height / CGFloat(photo.image.height)
        )
        let scale = fitScale * CGFloat(distance)
        let drawnWidth = CGFloat(photo.image.width) * scale
        let drawnHeight = CGFloat(photo.image.height) * scale
        let origin = CGPoint(
            x: (frameSize.width - drawnWidth) * 0.5,
            y: (frameSize.height - drawnHeight) * 0.5
        )

        let points = FivePointFaceLandmarks(
            leftEye: FrameAnalyzer.map(photo.points.leftEye, scale: scale, origin: origin),
            rightEye: FrameAnalyzer.map(photo.points.rightEye, scale: scale, origin: origin),
            noseTip: FrameAnalyzer.map(photo.points.noseTip, scale: scale, origin: origin),
            leftMouth: FrameAnalyzer.map(photo.points.leftMouth, scale: scale, origin: origin),
            rightMouth: FrameAnalyzer.map(photo.points.rightMouth, scale: scale, origin: origin)
        )
        let faceBox = CGRect(
            x: photo.box.origin.x * scale + origin.x,
            y: photo.box.origin.y * scale + origin.y,
            width: photo.box.width * scale,
            height: photo.box.height * scale
        )

        guard let sceneFrame = renderScene(
            drawRect: CGRect(x: origin.x, y: origin.y, width: drawnWidth, height: drawnHeight)
        ) else {
            message = "Cannot render the frame."
            return
        }
        apply(analyzer.analyze(frame: sceneFrame, points: points, faceBox: faceBox))
    }

    private func renderScene(drawRect: CGRect) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let baseContext = CGContext(
            data: nil,
            width: frameWidth,
            height: frameHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        baseContext.setFillColor(CGColor(red: 0.30, green: 0.32, blue: 0.36, alpha: 1))
        baseContext.fill(CGRect(x: 0, y: 0, width: frameWidth, height: frameHeight))
        baseContext.interpolationQuality = .high
        baseContext.draw(
            photo.image,
            in: FrameAnalyzer.bottomLeft(drawRect, height: CGFloat(frameHeight))
        )
        guard let baseImage = baseContext.makeImage() else { return nil }

        guard abs(exposureEV) > 0.01 else { return baseImage }
        let exposed = CIImage(cgImage: baseImage).applyingFilter(
            "CIExposureAdjust",
            parameters: ["inputEV": exposureEV]
        )
        return analyzer.ciContext.createCGImage(exposed, from: exposed.extent) ?? baseImage
    }

    // MARK: State

    /// Offset in points that puts the followed face at the centre of the clipped preview.
    var followOffset: CGSize {
        CGSize(
            width: (0.5 - followCenter.x) * previewWidth * followZoom,
            height: (0.5 - followCenter.y) * previewHeight * followZoom
        )
    }

    private func apply(_ result: AnalysisResult) {
        frame = result.frame
        legacyCrop = result.legacyCrop
        newCrop = result.newCrop
        metrics = result.metrics
        if mode == .camera {
            message = result.metrics.hasFace ? nil : "No face in view. Move closer and face the camera."
            updateFollowMotion(faceBox: result.faceBox, frameSize: CGSize(width: result.frame.width, height: result.frame.height))
        }

        FileHandle.standardError.write(Data(String(
            format: "[preview] mode=%@ face=%.1fpx zoom=%.2f mean=%.1f->%.1f gamma=%.2f gain=%.2f follow=%.2f@(%.2f,%.2f)\n",
            mode == .camera ? "camera" : "scene",
            result.metrics.faceWidth,
            result.metrics.zoomFactor,
            result.metrics.legacyMean,
            result.metrics.newMean,
            result.metrics.gamma,
            result.metrics.gain,
            followZoom,
            followCenter.x,
            followCenter.y
        ).utf8))
    }

    /// Eases the preview framing toward the face (exponential smoothing, ~0.4 s settle time at 6 Hz).
    private func updateFollowMotion(faceBox: CGRect?, frameSize: CGSize) {
        guard followFace, let faceBox, frameSize.width > 0, frameSize.height > 0 else { return }

        let targetCenter = CGPoint(
            x: faceBox.midX / frameSize.width,
            y: faceBox.midY / frameSize.height
        )
        // Zoom so the face takes roughly 30% of the visible width; never wider than the source.
        let faceFraction = max(0.02, faceBox.width / frameSize.width)
        let targetZoom = min(2.2, max(1.0, 0.30 / faceFraction))
        let zoom = followZoom + (targetZoom - followZoom) * 0.16

        // Keep the smoothed centre inside the visible crop so the edges never show.
        let half = 0.5 / zoom
        let centerX = min(1.0 - half, max(half, followCenter.x + (targetCenter.x - followCenter.x) * 0.22))
        let centerY = min(1.0 - half, max(half, followCenter.y + (targetCenter.y - followCenter.y) * 0.22))

        followZoom = zoom
        followCenter = CGPoint(x: centerX, y: centerY)
    }

    // MARK: Synthetic demo photo

    struct DemoPhoto {
        let image: CGImage
        let points: FivePointFaceLandmarks
        let box: CGRect
        let name: String
    }

    static func makeSyntheticPhoto() -> DemoPhoto {
        let width = 960
        let height = 660
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.setFillColor(CGColor(red: 0.30, green: 0.32, blue: 0.36, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let center = CGPoint(x: 480, y: 310)
        let h = CGFloat(height)
        func flip(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: h - rect.maxY, width: rect.width, height: rect.height)
        }

        context.setFillColor(CGColor(red: 0.72, green: 0.60, blue: 0.51, alpha: 1))
        context.fillEllipse(in: flip(CGRect(x: center.x - 105, y: center.y - 135, width: 210, height: 270)))

        context.setFillColor(CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1))
        for dx in [CGFloat(-48), CGFloat(48)] {
            context.fillEllipse(in: flip(CGRect(x: center.x + dx - 16, y: center.y - 20, width: 32, height: 18)))
        }

        context.setFillColor(CGColor(red: 0.55, green: 0.42, blue: 0.34, alpha: 1))
        context.fill(flip(CGRect(x: center.x - 11, y: center.y + 4, width: 22, height: 46)))

        context.setFillColor(CGColor(red: 0.34, green: 0.11, blue: 0.14, alpha: 1))
        context.fill(flip(CGRect(x: center.x - 34, y: center.y + 66, width: 68, height: 16)))

        let points = FivePointFaceLandmarks(
            leftEye: CGPoint(x: center.x - 48, y: center.y - 11),
            rightEye: CGPoint(x: center.x + 48, y: center.y - 11),
            noseTip: CGPoint(x: center.x, y: center.y + 34),
            leftMouth: CGPoint(x: center.x - 29, y: center.y + 74),
            rightMouth: CGPoint(x: center.x + 29, y: center.y + 74)
        )
        let box = CGRect(x: center.x - 105, y: center.y - 135, width: 210, height: 270)
        return DemoPhoto(image: context.makeImage()!, points: points, box: box, name: "Synthetic demo face")
    }
}

// MARK: - App

@main
struct FacePreprocessPreviewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = PreviewModel()

    var body: some Scene {
        WindowGroup("Face Recognition Preprocess Preview") {
            ContentView(model: model)
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - UI

struct ContentView: View {
    @ObservedObject var model: PreviewModel

    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(model.mode == .camera ? "Live camera frame" : "Simulated camera frame")
                        .font(.headline)
                    Spacer()
                    Text(model.mode.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let frame = model.frame {
                    ZStack {
                        Image(decorative: frame, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 620, height: 349)
                            .scaleEffect(model.followZoom)
                            .offset(x: model.followOffset.width, y: model.followOffset.height)
                    }
                    .frame(width: 620, height: 349)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .animation(.easeOut(duration: 0.22), value: model.followZoom)
                    .animation(.easeOut(duration: 0.22), value: model.followCenter)
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.35))
                        .frame(width: 620, height: 349)
                }

                HStack(spacing: 16) {
                    legend(color: .cyan, text: "face box")
                    legend(color: .yellow, text: "area the new system enlarges")
                    legend(color: .red, text: "5 landmarks")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Toggle("Follow the face — smooth camera move, live camera only", isOn: $model.followFace)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .disabled(model.mode != .camera)

                HStack(spacing: 10) {
                    Button("Live Camera") { model.startCamera() }
                        .disabled(model.mode == .camera)
                    Button("Demo Face") { model.useSyntheticDemo() }
                    Button("Open Photo…") { model.openPhoto() }
                    Button("Reset") { model.resetSliders() }
                        .disabled(model.mode == .camera)
                }
                .controlSize(.large)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Distance: \(distanceLabel) — simulated scene only")
                        .font(.subheadline.weight(.medium))
                    Slider(value: $model.distance, in: 0.12...1.0)
                        .disabled(model.mode == .camera)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(String(format: "Small room light: %+.1f EV — simulated scene only", model.exposureEV))
                        .font(.subheadline.weight(.medium))
                    Slider(value: $model.exposureEV, in: -3.5...2.0)
                        .disabled(model.mode == .camera)
                }

                Text("Source: \(model.sourceName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let message = model.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                Text("What the embedding model receives (112×112)")
                    .font(.headline)

                HStack(alignment: .top, spacing: 18) {
                    CropPanel(
                        title: "Old pipeline",
                        subtitle: "fixed crop, no zoom, no exposure fix",
                        image: model.legacyCrop,
                        mean: model.metrics.legacyMean,
                        tint: .secondary
                    )
                    CropPanel(
                        title: "New system",
                        subtitle: "face zoom + brightness fix",
                        image: model.newCrop,
                        mean: model.metrics.newMean,
                        tint: .green
                    )
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow {
                        Text("Software zoom").foregroundStyle(.secondary)
                        Text(String(format: "×%.2f", model.metrics.zoomFactor))
                            .fontWeight(.semibold)
                    }
                    GridRow {
                        Text("Face width in frame").foregroundStyle(.secondary)
                        Text(String(format: "%.0f px", model.metrics.faceWidth))
                            .fontWeight(.semibold)
                    }
                    GridRow {
                        Text("Mean brightness").foregroundStyle(.secondary)
                        Text(String(
                            format: "%.0f → %.0f",
                            model.metrics.legacyMean,
                            model.metrics.newMean
                        ))
                        .fontWeight(.semibold)
                    }
                    GridRow {
                        Text("Tone curve").foregroundStyle(.secondary)
                        Text(String(
                            format: "gamma %.2f, gain %.2f",
                            model.metrics.gamma,
                            model.metrics.gain
                        ))
                        .fontWeight(.semibold)
                    }
                }
                .font(.callout)

                Text("""
                The old pipeline cuts a 112×112 crop straight from the frame, so a far or badly lit \
                face becomes blurry or too dark. The new system finds the face, enlarges the exact \
                area it needs with a high-quality filter, then lifts or lowers the brightness \
                before the face model sees it. Zoom stays off when the face is already close, and \
                the brightness step stays off when the face is already well exposed.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 430, alignment: .leading)
            }
            .frame(width: 440, alignment: .leading)
        }
        .padding(22)
        .frame(width: 1180, height: 760, alignment: .topLeading)
        .onAppear { model.applyLaunchOverridesIfNeeded() }
    }

    private var distanceLabel: String {
        switch model.distance {
        case ..<0.3: return "far"
        case ..<0.6: return "medium"
        default: return "close"
        }
    }

    private func legend(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(text)
        }
    }
}

struct CropPanel: View {
    let title: String
    let subtitle: String
    let image: CGImage?
    let mean: Double
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: 200, height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint.opacity(0.5), lineWidth: 1))
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.3))
                    .frame(width: 200, height: 200)
            }
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 200, alignment: .leading)
            Text(String(format: "mean brightness %.0f / 255", mean))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
