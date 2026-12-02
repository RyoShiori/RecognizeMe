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

nonisolated enum LockScreenCameraFeedError: Error, Equatable, Sendable {
    case permissionNotAuthorized
    case cameraUnavailable
    case sessionConfigurationFailed(String)
    case sessionInterrupted
}

nonisolated struct LockScreenCameraFrame: @unchecked Sendable {
    let image: CGImage
    let timestamp: TimeInterval
    let frameIndex: Int
    /// Monotonic `CACurrentMediaTime()` captured when the sample buffer arrived,
    /// matching `LockScreenUnlockAgent`'s lock-cycle timestamp clock directly.
    let mediaTimestamp: CFTimeInterval

    init(
        image: CGImage,
        timestamp: TimeInterval,
        frameIndex: Int,
        mediaTimestamp: CFTimeInterval = CACurrentMediaTime()
    ) {
        self.image = image
        self.timestamp = timestamp
        self.frameIndex = frameIndex
        self.mediaTimestamp = mediaTimestamp
    }
}

private nonisolated struct CameraFeedSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
}

nonisolated final class LockScreenCameraFeed: NSObject, @unchecked Sendable {
    /// Minimum time between emitted frames (~10 Hz -> 3 quorum frames in ~250-350 ms with natural micro-motion).
    private let minFrameIntervalSeconds: TimeInterval
    /// Minimum initial frames skipped after `startRunning()`.
    private let warmupFramesToSkip: Int
    /// Minimum wall-clock duration skipped after the first sample buffer arrives so Apple Silicon
    /// camera ISP auto-exposure, white balance, and temporal noise reduction converge before PAD.
    private let minWarmupDurationSeconds: TimeInterval
    /// Hard upper bound for waiting on `isAdjustingExposure` / `isAdjustingWhiteBalance` convergence.
    private let maxExposureSettleDurationSeconds: TimeInterval

    private let sessionQueue = DispatchQueue(label: "ryo.RecognizeMe.lockCamera.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "ryo.RecognizeMe.lockCamera.video", qos: .userInitiated)

    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    private let lock = NSLock()
    private var session: AVCaptureSession?
    private var activeDevice: AVCaptureDevice?
    private var isActive = false
    private var isFrameConsumerBusy = false
    private var receivedFrameCount = 0
    private var emittedFrameCount = 0
    private var firstFrameMediaTime: CFTimeInterval = 0
    private var lastEmittedTime: CFAbsoluteTime = 0
    private var generation: UInt64 = 0
    private var onFrame: (@Sendable (LockScreenCameraFrame) -> Void)?
    private var onError: (@Sendable (LockScreenCameraFeedError) -> Void)?
    private var runtimeErrorObserver: NSObjectProtocol?
    private var interruptedObserver: NSObjectProtocol?

    init(
        minFrameIntervalSeconds: TimeInterval = 0.10,
        warmupFramesToSkip: Int = 2,
        minWarmupDurationSeconds: TimeInterval = 0.75,
        maxExposureSettleDurationSeconds: TimeInterval = 1.10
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
        lock.withLock { isActive }
    }

    /// Marks whether the downstream `AuthenticationSession` is currently busy processing a frame.
    /// While busy, incoming camera frames are discarded immediately without rasterizing `CGImage`.
    func setConsumerBusy(_ busy: Bool) {
        lock.withLock {
            isFrameConsumerBusy = busy
        }
    }

    /// Starts capturing mirrored frames on `sessionQueue`.
    /// Fails closed immediately if Camera TCC permission is not already `.authorized` (never prompts on lock screen).
    func start(
        onFrame: @escaping @Sendable (LockScreenCameraFrame) -> Void,
        onError: @escaping @Sendable (LockScreenCameraFeedError) -> Void
    ) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            onError(.permissionNotAuthorized)
            return
        }

        let startGeneration: UInt64 = lock.withLock {
            generation &+= 1
            isActive = true
            isFrameConsumerBusy = false
            receivedFrameCount = 0
            emittedFrameCount = 0
            firstFrameMediaTime = 0
            lastEmittedTime = 0
            activeDevice = nil
            self.onFrame = onFrame
            self.onError = onError
            return generation
        }

        sessionQueue.async { [weak self] in
            self?.configureAndStartOnSessionQueue(generation: startGeneration)
        }
    }

    /// Stops capture immediately and releases the camera device (LED off).
    func stop() {
        let (existingSession, errObs, intObs) = lock.withLock { () -> (AVCaptureSession?, NSObjectProtocol?, NSObjectProtocol?) in
            generation &+= 1
            isActive = false
            isFrameConsumerBusy = false
            onFrame = nil
            onError = nil
            let s = session
            session = nil
            activeDevice = nil
            firstFrameMediaTime = 0
            let eo = runtimeErrorObserver
            runtimeErrorObserver = nil
            let io = interruptedObserver
            interruptedObserver = nil
            return (s, eo, io)
        }

        if let errObs { NotificationCenter.default.removeObserver(errObs) }
        if let intObs { NotificationCenter.default.removeObserver(intObs) }

        guard let existingSession else { return }
        let box = CameraFeedSessionBox(session: existingSession)
        sessionQueue.async {
            if box.session.isRunning {
                box.session.stopRunning()
            }
        }
    }

    // MARK: - Private Camera Configuration (Runs Strictly on `sessionQueue`)

    private func configureAndStartOnSessionQueue(generation expectedGen: UInt64) {
        guard isGenerationCurrent(expectedGen) else { return }

        guard let device = CameraDeviceSelector.selectLockScreenCamera() else {
            emitErrorAndStop(.cameraUnavailable, expectedGen: expectedGen)
            return
        }

        let newSession = AVCaptureSession()
        newSession.beginConfiguration()

        if newSession.canSetSessionPreset(.hd1280x720) {
            newSession.sessionPreset = .hd1280x720
        } else if newSession.canSetSessionPreset(.high) {
            newSession.sessionPreset = .high
        } else if newSession.canSetSessionPreset(.medium) {
            newSession.sessionPreset = .medium
        }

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

        let installed = lock.withLock { () -> Bool in
            guard generation == expectedGen && isActive else { return false }
            session = newSession
            activeDevice = device
            runtimeErrorObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: newSession,
                queue: nil
            ) { [weak self] _ in
                self?.emitErrorAndStop(.sessionInterrupted, expectedGen: expectedGen)
            }
            interruptedObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: newSession,
                queue: nil
            ) { [weak self] _ in
                self?.emitErrorAndStop(.sessionInterrupted, expectedGen: expectedGen)
            }
            return true
        }

        guard installed else { return }
        newSession.startRunning()

        // If `stop()` ran while `startRunning()` was executing, ensure hardware shuts back down.
        if !isGenerationCurrent(expectedGen) && newSession.isRunning {
            newSession.stopRunning()
        }
    }

    private func isGenerationCurrent(_ expectedGen: UInt64) -> Bool {
        lock.withLock { generation == expectedGen && isActive }
    }

    private func emitErrorAndStop(_ error: LockScreenCameraFeedError, expectedGen: UInt64) {
        let errorHandler: (@Sendable (LockScreenCameraFeedError) -> Void)? = lock.withLock {
            guard generation == expectedGen else { return nil }
            return onError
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
        let currentDevice: AVCaptureDevice? = lock.withLock { isActive ? activeDevice : nil }
        let isISPAdjusting = currentDevice.map { $0.isAdjustingExposure || $0.isAdjustingWhiteBalance } ?? false

        let action: (shouldEmit: Bool, frameIndex: Int, callback: (@Sendable (LockScreenCameraFrame) -> Void)?) = lock.withLock {
            guard isActive, let cb = onFrame else {
                return (false, 0, nil)
            }
            receivedFrameCount += 1
            if firstFrameMediaTime == 0 {
                firstFrameMediaTime = mediaNow
            }
            let warmupElapsed = mediaNow - firstFrameMediaTime
            if receivedFrameCount <= warmupFramesToSkip || warmupElapsed < minWarmupDurationSeconds {
                return (false, 0, nil)
            }
            if isISPAdjusting && warmupElapsed < maxExposureSettleDurationSeconds {
                return (false, 0, nil)
            }
            guard !isFrameConsumerBusy else {
                return (false, 0, nil)
            }
            if lastEmittedTime > 0 && (now - lastEmittedTime) < minFrameIntervalSeconds {
                return (false, 0, nil)
            }
            lastEmittedTime = now
            let idx = emittedFrameCount
            emittedFrameCount += 1
            return (true, idx, cb)
        }

        guard action.shouldEmit, let callback = action.callback else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Match `FaceCropExtractor` orientation (`.upMirrored`) so pose geometry & symmetry match enrollment 1:1.
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(.upMirrored)
        let extent = oriented.extent
        guard extent.width >= 32, extent.height >= 32 else { return }
        guard let cgImage = ciContext.createCGImage(oriented, from: extent) else { return }

        callback(LockScreenCameraFrame(
            image: cgImage,
            timestamp: now,
            frameIndex: action.frameIndex,
            mediaTimestamp: mediaNow
        ))
    }
}
