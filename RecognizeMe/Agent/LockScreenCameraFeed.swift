// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenCameraFeed.swift
//  RecognizeMe
//
//  Lightweight, non-UI camera frame feeder for lock-screen authentication:
//    - Strictly off `@MainActor` (`sessionQueue` + `videoQueue`).
//    - Never triggers TCC permission prompts on the lock screen (checks `.authorized` upfront).
//    - Uses `.upMirrored` orientation matching `FaceCropExtractor` enrollment crops 1:1.
//    - Drops frames while a probe evaluation is in flight and paces delivery (~10 Hz) so
//      `AntiSpoofingEvaluator` observes natural inter-frame micro-variation across the 3-frame quorum.
//    - Skips cold-start ISP auto-exposure / temporal-NR warm-up frames (`>= 0.75 s`, up to `1.10 s`
//      while `isAdjustingExposure` / `isAdjustingWhiteBalance` settle) so unstabilized initial
//      camera frames do not poison the 3-frame neural anti-spoofing quorum.
//    - Turns off the camera hardware LED immediately on `stop()`.
//

import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import Synchronization

nonisolated enum LockScreenCameraFeedError: Error, Equatable, Sendable {
    case permissionNotAuthorized
    case cameraUnavailable
    case sessionConfigurationFailed(String)
    case sessionInterrupted
}

nonisolated struct LockScreenCameraFrame: @unchecked Sendable {
    let image: CGImage?
    let pixelBuffer: CVPixelBuffer?
    let timestamp: TimeInterval
    let frameIndex: Int
    let cameraSource: CameraSourceKind
    let cameraIdentity: CameraDeviceIdentity?
    /// Monotonic `CACurrentMediaTime()` captured when the sample buffer arrived,
    /// matching `LockScreenUnlockAgent`'s lock-cycle timestamp clock directly.
    let mediaTimestamp: CFTimeInterval

    init(
        image: CGImage? = nil,
        pixelBuffer: CVPixelBuffer? = nil,
        timestamp: TimeInterval,
        frameIndex: Int,
        cameraSource: CameraSourceKind,
        cameraIdentity: CameraDeviceIdentity? = nil,
        mediaTimestamp: CFTimeInterval = CACurrentMediaTime()
    ) {
        self.image = image
        self.pixelBuffer = pixelBuffer
        self.timestamp = timestamp
        self.frameIndex = frameIndex
        self.cameraSource = cameraSource
        self.cameraIdentity = cameraIdentity
        self.mediaTimestamp = mediaTimestamp
    }
}

private nonisolated struct CameraFeedSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
}

nonisolated protocol LockScreenCameraFeeding: AnyObject, Sendable {
    var isRunning: Bool { get }
    var activeCameraIdentity: CameraDeviceIdentity? { get }
    func setConsumerBusy(_ busy: Bool)
    func setRasterizeCGImage(_ enabled: Bool)
    func start(
        approvedExternalCamera: ExternalCameraMatchIdentity?,
        onFrame: @escaping @Sendable (LockScreenCameraFrame) -> Void,
        onCameraSelected: @escaping @Sendable (CameraDeviceIdentity) -> Void,
        onError: @escaping @Sendable (LockScreenCameraFeedError) -> Void
    )
    func stop()
}

nonisolated final class LockScreenCameraFeed: NSObject, LockScreenCameraFeeding, @unchecked Sendable {
    /// Minimum time between emitted frames (~10 Hz -> 3 quorum frames in ~250-350 ms with natural micro-motion).
    private let minFrameIntervalSeconds: TimeInterval
    /// Minimum initial frames skipped after `startRunning()`.
    private let warmupFramesToSkip: Int
    /// Minimum wall-clock duration skipped after the first sample buffer arrives so camera
    /// ISP auto-exposure, white balance, and temporal noise reduction converge before PAD.
    private let minWarmupDurationSeconds: TimeInterval
    /// Hard upper bound for waiting on `isAdjustingExposure` / `isAdjustingWhiteBalance` convergence.
    private let maxExposureSettleDurationSeconds: TimeInterval

    private let sessionQueue = DispatchQueue(label: "ryo.RecognizeMe.lockCamera.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "ryo.RecognizeMe.lockCamera.video", qos: .userInitiated)

    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    private struct FeedState: @unchecked Sendable {
        var session: AVCaptureSession?
        var activeDevice: AVCaptureDevice?
        var activeCameraIdentity: CameraDeviceIdentity?
        var isActive = false
        var isFrameConsumerBusy = false
        var shouldRasterizeCGImage = true
        var receivedFrameCount = 0
        var emittedFrameCount = 0
        var firstFrameMediaTime: CFTimeInterval = 0
        var lastEmittedTime: CFAbsoluteTime = 0
        var generation: UInt64 = 0
        var onFrame: (@Sendable (LockScreenCameraFrame) -> Void)?
        var onError: (@Sendable (LockScreenCameraFeedError) -> Void)?
        var onCameraSelected: (@Sendable (CameraDeviceIdentity) -> Void)?
        var runtimeErrorObserver: NSObjectProtocol?
        var interruptedObserver: NSObjectProtocol?
        var deviceDisconnectedObserver: NSObjectProtocol?
    }

    private struct StopSnapshot: @unchecked Sendable {
        let session: AVCaptureSession?
        let runtimeErrorObserver: NSObjectProtocol?
        let interruptedObserver: NSObjectProtocol?
        let deviceDisconnectedObserver: NSObjectProtocol?
    }

    private struct ActiveDeviceBox: @unchecked Sendable {
        let device: AVCaptureDevice?
    }

    private let state = Mutex<FeedState>(FeedState())

    init(
        minFrameIntervalSeconds: TimeInterval = 0.10,
        warmupFramesToSkip: Int = 2,
        minWarmupDurationSeconds: TimeInterval = 0.75,
        maxExposureSettleDurationSeconds: TimeInterval = HostPlatform.current.cameraExposureSettleCapSeconds
    ) {
        self.minFrameIntervalSeconds = max(0.03, minFrameIntervalSeconds)
        self.warmupFramesToSkip = max(0, warmupFramesToSkip)
        self.minWarmupDurationSeconds = max(0.0, minWarmupDurationSeconds)
        self.maxExposureSettleDurationSeconds = max(self.minWarmupDurationSeconds, maxExposureSettleDurationSeconds)
        super.init()
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        state.withLock { $0.isActive }
    }

    var activeCameraIdentity: CameraDeviceIdentity? {
        state.withLock { $0.activeCameraIdentity }
    }

    /// Marks whether the downstream consumer is currently busy processing a frame.
    /// While busy, incoming camera frames are discarded immediately without rasterizing `CGImage`.
    func setConsumerBusy(_ busy: Bool) {
        state.withLock { $0.isFrameConsumerBusy = busy }
    }

    /// Controls whether emitted frames rasterize a mirrored `CGImage` (`true` for authentication)
    /// or emit zero-copy `CVPixelBuffer`s (`false` for post-lock face-presence observation).
    func setRasterizeCGImage(_ enabled: Bool) {
        state.withLock { $0.shouldRasterizeCGImage = enabled }
    }

    /// Starts capturing mirrored frames on `sessionQueue`.
    /// Fails closed immediately if Camera TCC permission is not already `.authorized` (never prompts on lock screen).
    func start(
        approvedExternalCamera: ExternalCameraMatchIdentity? = nil,
        onFrame: @escaping @Sendable (LockScreenCameraFrame) -> Void,
        onCameraSelected: @escaping @Sendable (CameraDeviceIdentity) -> Void = { _ in },
        onError: @escaping @Sendable (LockScreenCameraFeedError) -> Void
    ) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            onError(.permissionNotAuthorized)
            return
        }

        let startGeneration: UInt64 = state.withLock { s in
            s.generation &+= 1
            s.isActive = true
            s.isFrameConsumerBusy = false
            s.receivedFrameCount = 0
            s.emittedFrameCount = 0
            s.firstFrameMediaTime = 0
            s.lastEmittedTime = 0
            s.activeDevice = nil
            s.activeCameraIdentity = nil
            s.onFrame = onFrame
            s.onCameraSelected = onCameraSelected
            s.onError = onError
            return s.generation
        }

        sessionQueue.async { [weak self] in
            self?.configureAndStartOnSessionQueue(
                generation: startGeneration,
                approvedExternalCamera: approvedExternalCamera
            )
        }
    }

    /// Stops capture immediately and releases the camera device (LED off).
    func stop() {
        let stopped = state.withLock { s -> StopSnapshot in
            s.generation &+= 1
            s.isActive = false
            s.isFrameConsumerBusy = false
            s.onFrame = nil
            s.onCameraSelected = nil
            s.onError = nil
            let snap = StopSnapshot(
                session: s.session,
                runtimeErrorObserver: s.runtimeErrorObserver,
                interruptedObserver: s.interruptedObserver,
                deviceDisconnectedObserver: s.deviceDisconnectedObserver
            )
            s.session = nil
            s.activeDevice = nil
            s.activeCameraIdentity = nil
            s.firstFrameMediaTime = 0
            s.runtimeErrorObserver = nil
            s.interruptedObserver = nil
            s.deviceDisconnectedObserver = nil
            return snap
        }

        if let errObs = stopped.runtimeErrorObserver { NotificationCenter.default.removeObserver(errObs) }
        if let intObs = stopped.interruptedObserver { NotificationCenter.default.removeObserver(intObs) }
        if let discObs = stopped.deviceDisconnectedObserver { NotificationCenter.default.removeObserver(discObs) }

        guard let existingSession = stopped.session else { return }
        let box = CameraFeedSessionBox(session: existingSession)
        sessionQueue.async {
            if box.session.isRunning {
                box.session.stopRunning()
            }
        }
    }

    // MARK: - Private Camera Configuration (Runs Strictly on `sessionQueue`)

    private func configureAndStartOnSessionQueue(
        generation expectedGen: UInt64,
        approvedExternalCamera: ExternalCameraMatchIdentity?
    ) {
        guard isGenerationCurrent(expectedGen) else { return }

        guard let selection = CameraDeviceSelector.selectLockScreenCameraSelection(
            approvedExternalCamera: approvedExternalCamera
        ) else {
            emitErrorAndStop(.cameraUnavailable, expectedGen: expectedGen)
            return
        }
        let device = selection.device
        let selectedIdentity = selection.identity

        let newSession = AVCaptureSession()
        newSession.beginConfiguration()

        // Attach `AVCaptureDeviceInput` BEFORE negotiating `sessionPreset` so `canSetSessionPreset`
        // evaluates against the actual device's capabilities (prevents rejecting non-720p UVC cameras).
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard newSession.canAddInput(input) else {
                newSession.commitConfiguration()
                emitErrorAndStop(.cameraUnavailable, expectedGen: expectedGen)
                return
            }
            newSession.addInput(input)
        } catch {
            newSession.commitConfiguration()
            emitErrorAndStop(.sessionConfigurationFailed(error.localizedDescription), expectedGen: expectedGen)
            return
        }

        if newSession.canSetSessionPreset(.hd1280x720) {
            newSession.sessionPreset = .hd1280x720
        } else if newSession.canSetSessionPreset(.high) {
            newSession.sessionPreset = .high
        } else if newSession.canSetSessionPreset(.medium) {
            newSession.sessionPreset = .medium
        }

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        ]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)

        guard newSession.canAddOutput(videoOutput) else {
            newSession.commitConfiguration()
            emitErrorAndStop(.cameraUnavailable, expectedGen: expectedGen)
            return
        }
        newSession.addOutput(videoOutput)
        newSession.commitConfiguration()

        let installation = state.withLock { s -> (Bool, (@Sendable (CameraDeviceIdentity) -> Void)?) in
            guard s.generation == expectedGen && s.isActive else { return (false, nil) }
            s.session = newSession
            s.activeDevice = device
            s.activeCameraIdentity = selectedIdentity
            s.runtimeErrorObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: newSession,
                queue: nil
            ) { [weak self] _ in
                self?.emitErrorAndStop(.sessionInterrupted, expectedGen: expectedGen)
            }
            s.interruptedObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: newSession,
                queue: nil
            ) { [weak self] _ in
                self?.emitErrorAndStop(.sessionInterrupted, expectedGen: expectedGen)
            }
            s.deviceDisconnectedObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification,
                object: device,
                queue: nil
            ) { [weak self] _ in
                self?.emitErrorAndStop(.cameraUnavailable, expectedGen: expectedGen)
            }
            return (true, s.onCameraSelected)
        }

        guard installation.0 else { return }
        installation.1?(selectedIdentity)
        newSession.startRunning()

        // If `stop()` ran while `startRunning()` was executing, ensure hardware shuts back down.
        if !isGenerationCurrent(expectedGen) {
            if newSession.isRunning {
                newSession.stopRunning()
            }
            return
        }

        // Fail closed immediately if the camera disconnected or became suspended during startup.
        if !device.isConnected || device.isSuspended {
            emitErrorAndStop(.cameraUnavailable, expectedGen: expectedGen)
        }
    }

    private func isGenerationCurrent(_ expectedGen: UInt64) -> Bool {
        state.withLock { $0.generation == expectedGen && $0.isActive }
    }

    private func emitErrorAndStop(_ error: LockScreenCameraFeedError, expectedGen: UInt64) {
        let errorHandler: (@Sendable (LockScreenCameraFeedError) -> Void)? = state.withLock { s in
            guard s.generation == expectedGen else { return nil }
            return s.onError
        }
        stop()
        errorHandler?(error)
    }
}

extension LockScreenCameraFeed: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let mediaNow = CACurrentMediaTime()

        // Snapshot device reference outside the hot lock before querying AVFoundation ISP flags.
        let currentDevice = state.withLock { ActiveDeviceBox(device: $0.isActive ? $0.activeDevice : nil) }.device
        let isISPAdjusting = currentDevice.map { $0.isAdjustingExposure || $0.isAdjustingWhiteBalance } ?? false

        let action: (
            shouldEmit: Bool,
            frameIndex: Int,
            rasterizeCGImage: Bool,
            cameraIdentity: CameraDeviceIdentity?,
            callback: (@Sendable (LockScreenCameraFrame) -> Void)?
        ) = state.withLock { s in
            guard s.isActive, let cb = s.onFrame else {
                return (false, 0, false, nil, nil)
            }
            s.receivedFrameCount += 1
            if s.firstFrameMediaTime == 0 {
                s.firstFrameMediaTime = mediaNow
            }
            let warmupElapsed = mediaNow - s.firstFrameMediaTime
            if s.receivedFrameCount <= warmupFramesToSkip || warmupElapsed < minWarmupDurationSeconds {
                return (false, 0, false, nil, nil)
            }
            if isISPAdjusting && warmupElapsed < maxExposureSettleDurationSeconds {
                return (false, 0, false, nil, nil)
            }
            guard !s.isFrameConsumerBusy else {
                return (false, 0, false, nil, nil)
            }
            guard let identity = s.activeCameraIdentity else {
                return (false, 0, false, nil, nil)
            }
            if s.lastEmittedTime > 0 && (now - s.lastEmittedTime) < minFrameIntervalSeconds {
                return (false, 0, false, nil, nil)
            }
            // Atomically latch busy state before releasing lock so a back-to-back camera frame
            // never races ahead of downstream `setConsumerBusy(true)`.
            s.isFrameConsumerBusy = true
            s.lastEmittedTime = now
            let idx = s.emittedFrameCount
            s.emittedFrameCount += 1
            return (true, idx, s.shouldRasterizeCGImage, identity, cb)
        }

        guard action.shouldEmit, let identity = action.cameraIdentity, let callback = action.callback else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            setConsumerBusy(false)
            return
        }

        if !action.rasterizeCGImage {
            guard CVPixelBufferGetWidth(pixelBuffer) >= 32,
                  CVPixelBufferGetHeight(pixelBuffer) >= 32 else {
                setConsumerBusy(false)
                return
            }
            callback(LockScreenCameraFrame(
                image: nil,
                pixelBuffer: pixelBuffer,
                timestamp: now,
                frameIndex: action.frameIndex,
                cameraSource: identity.source,
                cameraIdentity: identity,
                mediaTimestamp: mediaNow
            ))
            return
        }

        // Match `FaceCropExtractor` orientation (`.upMirrored`) so pose geometry & symmetry match enrollment 1:1.
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(.upMirrored)
        let extent = oriented.extent
        guard extent.width >= 32, extent.height >= 32 else {
            setConsumerBusy(false)
            return
        }
        guard let cgImage = ciContext.createCGImage(oriented, from: extent) else {
            setConsumerBusy(false)
            return
        }

        callback(LockScreenCameraFrame(
            image: cgImage,
            pixelBuffer: pixelBuffer,
            timestamp: now,
            frameIndex: action.frameIndex,
            cameraSource: identity.source,
            cameraIdentity: identity,
            mediaTimestamp: mediaNow
        ))
    }

    /// Fast strided Y-plane mean luminance sampler (`0...255`) for non-ALS fallback lighting checks.
    static func sampleMeanLuminance(from pixelBuffer: CVPixelBuffer) -> Double? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            return nil
        }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 0, height > 0, bytesPerRow >= width else { return nil }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / 16)
        let stepY = max(1, height / 16)
        var sum: Double = 0.0
        var count: Int = 0
        var y = stepY / 2
        while y < height {
            let row = ptr.advanced(by: y * bytesPerRow)
            var x = stepX / 2
            while x < width {
                sum += Double(row[x])
                count += 1
                x += stepX
            }
            y += stepY
        }
        guard count > 0 else { return nil }
        return sum / Double(count)
    }
}
