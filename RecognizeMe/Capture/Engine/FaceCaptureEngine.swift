// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceCaptureEngine.swift
//  RecognizeMe
//
//  Face Capture Engine sitting between the Notch panel UI and the recognition pipeline:
//    1. Single shared `AVCaptureSession` driving both `AVCaptureVideoPreviewLayer`
//       and `AVCaptureVideoDataOutput` Vision frame analysis.
//    2. 1080p preset (`hd1920x1080`, native `420v`, `<= 30 fps`, fallback `hd1280x720`),
//       configured and started off `@MainActor` on `sessionQueue`.
//    3. Zero direct UI/SwiftUI imports — emits `FaceCaptureEvent` stream.
//    4. Delivers in-memory `EnrollmentSampleBatch` directly to `FaceEnrollmentSampleConsumer`
//       without writing raw face images to disk.
//    5. 9-bucket pose classifier, pitch offset (`-0.1 * displayAngle - 5.0`),
//       5 crops/bucket (25 required, 45 cap), 7-tier feedback arbitration,
//       60.0 s cardinal timeout (`forceComplete()`), and 120.0 s overall timeout.
//

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Vision

@MainActor
final class FaceCaptureEngine {
    /// Engine -> UI pure event callback.
    var onEvent: (@MainActor (FaceCaptureEvent) -> Void)?

    /// Optional downstream recognition / embedding pipeline consumer.
    var sampleConsumer: (any FaceEnrollmentSampleConsumer)?

    /// Active capture configuration.
    let configuration: FaceCaptureConfiguration

    /// Optional injected ambient light sensor provider (when `nil`, creates `IOHIDAmbientLightSensorReader`).
    private let ambientLightSensor: (any AmbientLightSensorProviding)?

    /// Shared preview layer attached to the single `AVCaptureSession`.
    private(set) var previewLayer: AVCaptureVideoPreviewLayer?

    private let emitsFrameTelemetry: Bool
    private var session: AVCaptureSession?
    private var worker: FaceCapturePipelineWorker?

    /// Preserved sample store reference across the 60 s cardinal timeout so `forceComplete()`
    /// ("Continue with Fewer Angles") can finalize the already-captured in-memory crops.
    private var retainedStore: PoseBucketStore?

    private let sessionQueue = DispatchQueue(label: "ryo.RecognizeMe.captureSession", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "ryo.RecognizeMe.videoPipeline", qos: .userInitiated)

    private var runtimeErrorObserver: NSObjectProtocol?
    private var overallTimeoutTask: Task<Void, Never>?
    private var cardinalTimeoutTask: Task<Void, Never>?
    private var isActiveEnrollment = false
    private let generationBox = EngineGenerationCounter()

    private nonisolated static var defaultEmitsFrameTelemetry: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["RECOGNIZEME_LOG_TELEMETRY"] == "1"
        #else
        false
        #endif
    }

    init(
        configuration: FaceCaptureConfiguration = .defaultMac,
        sampleConsumer: (any FaceEnrollmentSampleConsumer)? = nil,
        ambientLightSensor: (any AmbientLightSensorProviding)? = nil,
        emitsFrameTelemetry: Bool = FaceCaptureEngine.defaultEmitsFrameTelemetry
    ) {
        self.configuration = configuration
        self.sampleConsumer = sampleConsumer
        self.ambientLightSensor = ambientLightSensor
        self.emitsFrameTelemetry = emitsFrameTelemetry
    }

    // MARK: - Lifecycle

    /// Requests camera permission (never called during Page 1 Tutorial), configures the single
    /// shared 1080p `AVCaptureSession` + `AVCaptureVideoPreviewLayer` off `@MainActor`, starts
    /// Vision face/pose/quality/bucket ingestion, and starts the 120 s overall enrollment timer.
    func start() async {
        stop(clearRetainedSamples: true)

        let startGen = generationBox.current()

        // 1. Camera authorization (strictly on user action, never during Tutorial Page 1).
        let authorized = await ensureCameraAuthorization()
        guard generationBox.current() == startGen, !Task.isCancelled else {
            return
        }
        guard authorized else {
            emit(.enrollmentFailed(.cameraPermissionDenied))
            return
        }

        // 2. Construct fresh bucket store + non-isolated Vision pipeline worker and pre-warm Vision
        //    on `videoQueue` in parallel with CMIO camera discovery & sensor spin-up.
        let store = PoseBucketStore(configuration: configuration)
        self.retainedStore = store

        let newWorker = FaceCapturePipelineWorker(
            configuration: configuration,
            store: store,
            ambientLightSensor: self.ambientLightSensor,
            emitsFrameTelemetry: emitsFrameTelemetry,
            onEvent: { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleWorkerEvent(event, generation: startGen)
                    }
                }
            },
            onRequiredBucketsCompleted: { [weak self] rawBatch in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleRequiredBucketsCompleted(rawBatch, generation: startGen)
                    }
                }
            }
        )
        self.worker = newWorker
        videoQueue.async {
            newWorker.warmUpIfNeeded()
        }

        // 3. Configure single shared 1080p `AVCaptureSession` + `AVCaptureVideoPreviewLayer`
        //    strictly off `@MainActor` on `sessionQueue`.
        let genBox = self.generationBox
        let captureVideoQueue = self.videoQueue
        let configResult: Result<EngineConfiguredSessionBox, EnrollmentFailureReason> = await withCheckedContinuation { continuation in
            sessionQueue.async {
                guard genBox.current() == startGen else {
                    continuation.resume(returning: .failure(.sessionInterrupted))
                    return
                }

                guard let device = Self.selectCameraDeviceOffMain() else {
                    continuation.resume(returning: .failure(.cameraUnavailable))
                    return
                }

                let newSession = AVCaptureSession()
                newSession.beginConfiguration()

                // Target 1080p (`hd1920x1080`, native `420v`, `<= 30 fps`);
                // fall back gracefully to 720p / `.high` on cameras that do not advertise 1080p.
                let preferredFormat = Self.selectOptimalFormat(for: device)
                if let fmt = preferredFormat {
                    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                    if dims.width >= 1920 && newSession.canSetSessionPreset(.hd1920x1080) {
                        newSession.sessionPreset = .hd1920x1080
                    } else if newSession.canSetSessionPreset(.hd1280x720) {
                        newSession.sessionPreset = .hd1280x720
                    } else if newSession.canSetSessionPreset(.high) {
                        newSession.sessionPreset = .high
                    }
                } else if newSession.canSetSessionPreset(.hd1920x1080) {
                    newSession.sessionPreset = .hd1920x1080
                } else if newSession.canSetSessionPreset(.hd1280x720) {
                    newSession.sessionPreset = .hd1280x720
                } else if newSession.canSetSessionPreset(.high) {
                    newSession.sessionPreset = .high
                }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    guard newSession.canAddInput(input) else {
                        newSession.commitConfiguration()
                        continuation.resume(returning: .failure(.cameraUnavailable))
                        return
                    }
                    newSession.addInput(input)
                } catch {
                    newSession.commitConfiguration()
                    continuation.resume(returning: .failure(.cameraUnavailable))
                    return
                }

                let videoOutput = AVCaptureVideoDataOutput()
                videoOutput.alwaysDiscardsLateVideoFrames = true

                var outputSettings: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                ]
                if let fmt = preferredFormat {
                    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                    outputSettings[kCVPixelBufferWidthKey as String] = Int(dims.width)
                    outputSettings[kCVPixelBufferHeightKey as String] = Int(dims.height)
                }
                videoOutput.videoSettings = outputSettings
                videoOutput.setSampleBufferDelegate(newWorker, queue: captureVideoQueue)

                guard newSession.canAddOutput(videoOutput) else {
                    newSession.commitConfiguration()
                    continuation.resume(returning: .failure(.cameraUnavailable))
                    return
                }
                newSession.addOutput(videoOutput)
                newSession.commitConfiguration()

                if let fmt = preferredFormat {
                    Self.applyOptimalFormat(fmt, to: device)
                }

                // Bind `AVCaptureVideoPreviewLayer` BEFORE `startRunning()` so both preview and
                // Vision share the exact same `AVCaptureSession` with zero mid-stream rebuilds.
                let layer = AVCaptureVideoPreviewLayer(session: newSession)
                layer.videoGravity = .resizeAspectFill
                if let connection = layer.connection, connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = true
                }

                continuation.resume(returning: .success(EngineConfiguredSessionBox(session: newSession, previewLayer: layer)))
            }
        }

        let configured: EngineConfiguredSessionBox
        switch configResult {
        case .success(let box):
            configured = box
        case .failure(let reason):
            newWorker.invalidate()
            if self.worker === newWorker { self.worker = nil }
            guard generationBox.current() == startGen, !Task.isCancelled else { return }
            emit(.enrollmentFailed(reason))
            return
        }

        guard generationBox.current() == startGen, !Task.isCancelled else {
            newWorker.invalidate()
            configured.previewLayer.session = nil
            return
        }

        self.session = configured.session
        self.previewLayer = configured.previewLayer
        self.isActiveEnrollment = true

        // Mount shared preview layer immediately and declare initial target bucket (`center`).
        emit(.previewLayerReady(configured.previewLayer))
        emit(.targetBucketChanged(.center))

        // 4. Observe runtime session errors.
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: configured.session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generationBox.current() == startGen, self.isActiveEnrollment else { return }
                self.stop(clearRetainedSamples: true)
                self.emit(.enrollmentFailed(.sessionInterrupted))
            }
        }

        // 5. Start the 120.0 s overall enrollment timeout.
        startOverallTimeoutTimer(generation: startGen)

        // 6. Start `AVCaptureSession` off `@MainActor`.
        let sessionBox = EngineSessionBox(session: configured.session)
        let started: Bool = await withCheckedContinuation { continuation in
            sessionQueue.async {
                guard genBox.current() == startGen else {
                    continuation.resume(returning: false)
                    return
                }
                sessionBox.session.startRunning()
                continuation.resume(returning: true)
            }
        }

        guard started, generationBox.current() == startGen, !Task.isCancelled else {
            sessionQueue.async {
                if sessionBox.session.isRunning {
                    sessionBox.session.stopRunning()
                }
            }
            return
        }

        if let connection = configured.previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    /// Forces completion with whatever buckets have already been captured (invoked from the
    /// Finalizes enrollment with whatever samples were already collected (triggered by the
    /// 60 s timeout page's "Continue with Fewer Angles" button), hands them in memory to
    /// `sampleConsumer`, and emits `.enrollmentCompleted(batch)` with `usedFewerAngles = true`.
    func forceComplete() {
        let activeGen = generationBox.current()
        cancelTimers()
        isActiveEnrollment = false

        // Stop camera capture if still running, but keep `retainedStore` for packaging.
        stopSessionAndWorkerOnly()

        let store = retainedStore ?? PoseBucketStore(configuration: configuration)
        let rawBatch = store.makeBatch(usedFewerAngles: true)
        retainedStore = nil

        finalizeAndDeliverBatch(rawBatch, generation: activeGen)
    }

    /// Stops capture immediately, cancels timers, and tears down `AVCaptureSession` off `@MainActor`.
    func stop(clearRetainedSamples: Bool = true) {
        generationBox.increment()
        isActiveEnrollment = false
        cancelTimers()
        stopSessionAndWorkerOnly()
        if clearRetainedSamples {
            retainedStore = nil
        }
    }

    // MARK: - Internal Event Routing & Timers

    private func handleWorkerEvent(_ event: FaceCaptureEvent, generation: UInt64) {
        guard generationBox.current() == generation, isActiveEnrollment else { return }

        if case .qualifiedFaceRecognized = event {
            // Start the 60.0 s cardinal poses timer the moment the ring splits on the first qualified face.
            startCardinalTimeoutTimer(generation: generation)
        }

        emit(event)
    }

    private func handleRequiredBucketsCompleted(_ rawBatch: EnrollmentSampleBatch, generation: UInt64) {
        guard generationBox.current() == generation, isActiveEnrollment else { return }

        // Stop timers and halt further frame ingestion immediately, while keeping the live
        // `AVCaptureSession` running briefly so the Notch panel can blur the live camera
        // behind the contracted ring + checkmark until the coordinator calls `stop()`.
        cancelTimers()
        isActiveEnrollment = false
        worker?.invalidate()
        worker = nil
        retainedStore = nil

        emit(.allRequiredBucketsCaptured(totalSampleCount: rawBatch.totalSampleCount))
        finalizeAndDeliverBatch(rawBatch, generation: generation)
    }

    private func finalizeAndDeliverBatch(_ rawBatch: EnrollmentSampleBatch, generation: UInt64) {
        let consumer = sampleConsumer

        Task { @MainActor [weak self] in
            // Deliver in-memory crops directly to the recognition pipeline (zero raw face images ever touch disk).
            var consumerSucceeded = true
            if let consumer {
                consumerSucceeded = await consumer.consumeEnrollmentBatch(rawBatch)
            }

            // Emit a metadata-only batch (`samplesByDirection: [:]`) so raw `CGImage` crops are released immediately.
            let lightweightSummary = EnrollmentSampleBatch(
                enrollmentID: rawBatch.enrollmentID,
                createdAt: rawBatch.createdAt,
                usedFewerAngles: rawBatch.usedFewerAngles,
                configurationDisplayAngle: rawBatch.configurationDisplayAngle,
                effectivePitchOffsetDegrees: rawBatch.effectivePitchOffsetDegrees,
                samplesByDirection: [:]
            )

            guard let self, self.generationBox.current() == generation else { return }
            if !consumerSucceeded {
                self.emit(.enrollmentFailed(.sessionInterrupted))
            } else {
                self.emit(.enrollmentCompleted(lightweightSummary))
            }
        }
    }

    private func startCardinalTimeoutTimer(generation: UInt64) {
        cardinalTimeoutTask?.cancel()
        let timeoutSeconds = configuration.cardinalTimeoutSeconds
        cardinalTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard let self, self.generationBox.current() == generation, self.isActiveEnrollment, !Task.isCancelled else {
                return
            }

            // Stop camera & worker immediately (LED off during timeout recovery screen),
            // while RETAINING `retainedStore` so "Continue with Fewer Angles" -> `forceComplete()`
            // can package and deliver every already-collected sample.
            self.cancelTimers()
            self.isActiveEnrollment = false
            self.stopSessionAndWorkerOnly()

            let collectedCount = self.retainedStore?.totalSampleCount ?? 0
            let filledCardinals = self.retainedStore?.filledCardinalCount ?? 0
            self.emit(.cardinalTimeoutReached(
                collectedSampleCount: collectedCount,
                filledCardinalCount: filledCardinals
            ))
        }
    }

    private func startOverallTimeoutTimer(generation: UInt64) {
        overallTimeoutTask?.cancel()
        let timeoutSeconds = configuration.overallTimeoutSeconds
        overallTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard let self, self.generationBox.current() == generation, self.isActiveEnrollment, !Task.isCancelled else {
                return
            }
            self.stop(clearRetainedSamples: true)
            self.emit(.enrollmentFailed(.verificationTimeout))
        }
    }

    private func cancelTimers() {
        cardinalTimeoutTask?.cancel()
        cardinalTimeoutTask = nil
        overallTimeoutTask?.cancel()
        overallTimeoutTask = nil
    }

    private func stopSessionAndWorkerOnly() {
        if let obs = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(obs)
            runtimeErrorObserver = nil
        }

        worker?.invalidate()
        worker = nil

        let sessionToStop = session
        let layerToDetach = previewLayer
        session = nil
        previewLayer = nil

        if let sessionToStop {
            let sessionBox = EngineSessionBox(session: sessionToStop)
            let layerBox = EnginePreviewLayerBox(layer: layerToDetach)
            sessionQueue.async {
                if sessionBox.session.isRunning {
                    sessionBox.session.stopRunning()
                }
                // Detach preview layer ONLY after `stopRunning()` completes so AVCaptureSession
                // never rebuilds the live CMIO graph synchronously on the Main Thread.
                DispatchQueue.main.async {
                    layerBox.layer?.session = nil
                }
            }
        } else {
            layerToDetach?.session = nil
        }
    }

    private func emit(_ event: FaceCaptureEvent) {
        onEvent?(event)
    }

    // MARK: - Camera Authorization & Off-Main 1080p Format Selection

    private func ensureCameraAuthorization() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Runs strictly on `sessionQueue`: prefers the built-in MacBook FaceTime camera directly
    /// to avoid external/Continuity enumeration latency when a built-in sensor exists.
    private nonisolated static func selectCameraDeviceOffMain() -> AVCaptureDevice? {
        CameraDeviceSelector.selectDefaultCamera()
    }

    /// Selects native 1920x1080 `420v` 30 fps format,
    /// with fallback to native 1280x720 `420v` 30 fps on 720p cameras.
    private nonisolated static func selectOptimalFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let preferredPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var best1080p420v: AVCaptureDevice.Format?
        var best1080pAny: AVCaptureDevice.Format?
        var best720p420v: AVCaptureDevice.Format?
        var best720pAny: AVCaptureDevice.Format?

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let supports30fps = format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29.0 }
            guard supports30fps else { continue }
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)

            if dims.width == 1920 && dims.height == 1080 {
                if subtype == preferredPixelFormat {
                    best1080p420v = format
                    break
                } else if best1080pAny == nil {
                    best1080pAny = format
                }
            } else if dims.width == 1280 && dims.height == 720 {
                if subtype == preferredPixelFormat && best720p420v == nil {
                    best720p420v = format
                } else if best720pAny == nil {
                    best720pAny = format
                }
            }
        }

        return best1080p420v ?? best1080pAny ?? best720p420v ?? best720pAny
    }

    private nonisolated static func applyOptimalFormat(_ format: AVCaptureDevice.Format, to device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.activeFormat != format {
                device.activeFormat = format
            }
            if let range = format.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate >= 29.0 }) {
                let targetDuration = CMTime(value: 1, timescale: 30)
                if CMTimeCompare(targetDuration, range.minFrameDuration) >= 0,
                   CMTimeCompare(targetDuration, range.maxFrameDuration) <= 0 {
                    device.activeVideoMinFrameDuration = targetDuration
                }
            }
        } catch {
            // Non-fatal: fall back to session preset format.
        }
    }
}

// MARK: - Concurrency Boxes & Generation Counter

private nonisolated struct EngineSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
}

private nonisolated struct EnginePreviewLayerBox: @unchecked Sendable {
    let layer: AVCaptureVideoPreviewLayer?
}

private nonisolated struct EngineConfiguredSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
    let previewLayer: AVCaptureVideoPreviewLayer
}

private nonisolated final class EngineGenerationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func current() -> UInt64 {
        lock.lock()
        let v = value
        lock.unlock()
        return v
    }

    func increment() {
        lock.lock()
        value &+= 1
        lock.unlock()
    }
}

// MARK: - Non-Isolated Per-Frame Vision + Arbitration + Bucket Pipeline Worker

/// Runs strictly on `videoQueue` (explicitly `nonisolated` because target uses `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`).
private nonisolated final class FaceCapturePipelineWorker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let telemetryLogger = Logger(subsystem: "ryo.RecognizeMe", category: "Lighting")

    private let config: FaceCaptureConfiguration
    private let classifier: PoseBucketClassifier
    private let arbiter: FeedbackArbiter
    private let store: PoseBucketStore
    private let cropExtractor: FaceCropExtractor
    private let emitsFrameTelemetry: Bool
    private let onEvent: @Sendable (FaceCaptureEvent) -> Void
    private let onRequiredBucketsCompleted: @Sendable (EnrollmentSampleBatch) -> Void

    private let lock = NSLock()
    private var isInvalidated = false
    private var didNotifyFirstFrame = false
    private var hasRecognizedQualifiedFace = false
    private var lastProcessedTime: CFAbsoluteTime = 0
    private var lastReportedFacePresence: Bool = false
    private var lastReportedTarget: FacePoseDirection? = .center

    /// Target processing cadence (`~12.5 Hz`, aligned with `minBucketSampleIntervalSeconds = 0.08 s`).
    private let minFrameInterval: CFAbsoluteTime = 0.08

    /// Persistent Vision requests reused across frames.
    private let rectRequest: VNDetectFaceRectanglesRequest = {
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        return req
    }()

    private let landmarksRequest: VNDetectFaceLandmarksRequest = {
        let req = VNDetectFaceLandmarksRequest()
        req.revision = VNDetectFaceLandmarksRequestRevision3
        return req
    }()

    private let qualityRequest = VNDetectFaceCaptureQualityRequest()

    init(
        configuration: FaceCaptureConfiguration,
        store: PoseBucketStore,
        ambientLightSensor: (any AmbientLightSensorProviding)?,
        emitsFrameTelemetry: Bool,
        onEvent: @escaping @Sendable (FaceCaptureEvent) -> Void,
        onRequiredBucketsCompleted: @escaping @Sendable (EnrollmentSampleBatch) -> Void
    ) {
        self.config = configuration
        self.classifier = PoseBucketClassifier(configuration: configuration)
        self.arbiter = FeedbackArbiter(configuration: configuration)
        self.store = store
        self.cropExtractor = FaceCropExtractor(
            ambientLightSensor: ambientLightSensor,
            enablesDirectALS: configuration.enablesDirectALS
        )
        self.emitsFrameTelemetry = emitsFrameTelemetry
        self.onEvent = onEvent
        self.onRequiredBucketsCompleted = onRequiredBucketsCompleted
        super.init()
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        lock.unlock()
    }

    private func checkInvalidated() -> Bool {
        lock.lock()
        let v = isInvalidated
        lock.unlock()
        return v
    }

    /// Pre-warms hardware ALS sensor and Vision face-rectangle model on `videoQueue` in parallel with camera spin-up.
    func warmUpIfNeeded() {
        guard !checkInvalidated() else { return }
        cropExtractor.warmUpLightingSensor()
        var dummyBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            160,
            120,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &dummyBuffer
        )
        guard status == kCVReturnSuccess, let pb = dummyBuffer else { return }
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .upMirrored, options: [:])
        try? handler.perform([rectRequest])
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !checkInvalidated() else { return }

        if !didNotifyFirstFrame {
            didNotifyFirstFrame = true
            onEvent(.firstFrameRendered)
        }

        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastProcessedTime >= minFrameInterval else { return }
        lastProcessedTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        let imageSize = CGSize(width: width, height: height)
        let sensorAspect = Double(width) / Double(height)

        // 1. Lighting estimate (hardware ALS primary; skips EXIF copy when ALS succeeds and telemetry is off).
        let lighting = cropExtractor.estimateLighting(
            sampleBuffer: sampleBuffer,
            pixelBuffer: pixelBuffer,
            includeExifWhenALSActive: emitsFrameTelemetry
        )

        // 2. Vision face detection (`.upMirrored` matches mirrored preview 1:1).
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .upMirrored, options: [:])
        do {
            try handler.perform([rectRequest])
        } catch {
            return
        }
        guard !checkInvalidated() else { return }

        let validFaces = (rectRequest.results ?? []).filter {
            Double($0.confidence) >= config.minDetectionConfidence
        }

        // 3. Extract primary face geometry, pose, landmarks (occlusion/eyes), and capture quality.
        var primaryFace: VNFaceObservation?
        var visibleCenter: CGPoint?
        var faceSpan: Double?
        var pitchDeg: Double?
        var yawDeg: Double?
        var rollDeg: Double = 0.0
        var isExtremePose = false
        var isFaceOccluded = false
        var areEyesClosedOrCovered = false
        var captureQuality: Double?

        if validFaces.count == 1 {
            let face = validFaces[0]
            primaryFace = face
            let box = face.boundingBox

            // Project normalized sensor rect into the visible 1:1 aspectFill square crop.
            let visCenterX: Double
            let visCenterY: Double
            let visWidth: Double
            let visHeight: Double
            if sensorAspect >= 1.0 {
                visCenterX = (Double(box.midX) - 0.5) * sensorAspect + 0.5
                visCenterY = Double(box.midY)
                visWidth = Double(box.width) * sensorAspect
                visHeight = Double(box.height)
            } else {
                let inv = 1.0 / max(sensorAspect, 0.01)
                visCenterX = Double(box.midX)
                visCenterY = (Double(box.midY) - 0.5) * inv + 0.5
                visWidth = Double(box.width)
                visHeight = Double(box.height) * inv
            }

            let centerPoint = CGPoint(x: visCenterX, y: visCenterY)
            let span = max(visWidth, visHeight)
            visibleCenter = centerPoint
            faceSpan = span

            let yaw = (face.yaw?.doubleValue ?? 0.0) * (180.0 / .pi)
            let pitch = (face.pitch?.doubleValue ?? 0.0) * (180.0 / .pi)
            let roll = (face.roll?.doubleValue ?? 0.0) * (180.0 / .pi)
            yawDeg = yaw
            pitchDeg = pitch
            rollDeg = roll
            isExtremePose = classifier.isExtremePose(pitchDegrees: pitch, yawDegrees: yaw)

            // Run landmarks & quality ONLY when tiers 1..4 pass (framing, distance, pose envelope),
            // passing `inputFaceObservations = [face]` so Vision skips redundant face detection.
            let passesFramingGates = config.rectOfInterest.contains(centerPoint)
                && span >= config.minFaceSpanRatio
                && span <= config.maxFaceSpanRatio
                && !isExtremePose

            if passesFramingGates {
                // Default to fail-closed until Vision landmarks & capture quality complete on this frame.
                isFaceOccluded = true
                landmarksRequest.inputFaceObservations = [face]
                qualityRequest.inputFaceObservations = [face]
                if (try? handler.perform([landmarksRequest, qualityRequest])) != nil {
                    if let landmarkFace = landmarksRequest.results?.first {
                        let occlusion = FaceCropExtractor.evaluateOcclusionAndEyes(
                            face: landmarkFace,
                            imageSize: imageSize,
                            yawDegrees: yaw,
                            pitchDegrees: pitch,
                            minFrontalEyeAspectRatio: config.minFrontalEyeAspectRatio
                        )
                        isFaceOccluded = occlusion.isFaceOccluded
                        areEyesClosedOrCovered = occlusion.areEyesClosedOrCovered
                    }
                    captureQuality = qualityRequest.results?.first?.faceCaptureQuality.map { Double($0) }
                }
            }
        }

        guard !checkInvalidated() else { return }

        // 4. Single-feedback arbitration (7-tier priority + ALS dark hysteresis + 1.0 s no-face + 0.30 s debounce + immediate clear).
        let metrics = FrameGateMetrics(
            timestamp: now,
            validFaceCount: validFaces.count,
            visibleFaceCenter: visibleCenter,
            faceSpan: faceSpan,
            pitchDegrees: pitchDeg,
            yawDegrees: yawDeg,
            isExtremePose: isExtremePose,
            isFaceOccluded: isFaceOccluded,
            areEyesClosedOrCovered: areEyesClosedOrCovered,
            captureQuality: captureQuality,
            estimatedLux: lighting.estimatedLux,
            lightingSource: lighting.lightingSource,
            meanLuminance: lighting.meanLuminance,
            brightClippedRatio: lighting.brightClippedRatio
        )
        let arbitration = arbiter.process(metrics)

        if arbitration.didDisplayedFeedbackChange {
            onEvent(.feedbackChanged(arbitration.displayedFeedback))
        }

        // One-shot ring-segmentation trigger: fires IMMEDIATELY on the VERY FIRST frame that passes
        // all engine frame gates (`validFaces.count == 1 && arbitration.isQualifiedFrame`),
        // without waiting for the `center` bucket to reach 5/5.
        let faceReady = (validFaces.count == 1 && arbitration.isQualifiedFrame)
        if faceReady && !hasRecognizedQualifiedFace {
            hasRecognizedQualifiedFace = true
            onEvent(.qualifiedFaceRecognized)
        }
        if faceReady != lastReportedFacePresence {
            lastReportedFacePresence = faceReady
            onEvent(.facePresenceChanged(faceReady))
        }

        // 5. Classify pose into V4 9-bucket table & crop/ingest ONLY qualified frames.
        var classifiedDirection: FacePoseDirection?
        if arbitration.isQualifiedFrame,
           let face = primaryFace,
           let pitch = pitchDeg,
           let yaw = yawDeg {
            classifiedDirection = classifier.classify(pitchDegrees: pitch, yawDegrees: yaw)

            if let direction = classifiedDirection,
               store.canAccept(direction: direction, at: now),
               let cropImage = cropExtractor.extractCrop(
                   from: pixelBuffer,
                   faceBoundingBox: face.boundingBox,
                   marginRatio: config.cropContextMarginRatio,
                   maxDimension: config.cropMaxPixelDimension
               ) {
                let bucketIndex = store.nextBucketIndex(for: direction)
                let metadata = FaceSampleMetadata(
                    direction: direction,
                    bucketIndex: bucketIndex,
                    capturedAt: Date(),
                    rawPitchDegrees: pitch,
                    effectivePitchOffsetDegrees: config.effectivePitchOffsetDegrees,
                    yawDegrees: yaw,
                    rollDegrees: rollDeg,
                    detectionConfidence: Double(face.confidence),
                    captureQuality: captureQuality ?? 0.0,
                    normalizedBoundingBox: face.boundingBox,
                    estimatedLux: lighting.estimatedLux,
                    lightingSource: lighting.lightingSource,
                    exifEstimatedLux: lighting.exifEstimatedLux,
                    exposureISO: lighting.exposureISO,
                    exposureDurationSeconds: lighting.exposureDurationSeconds,
                    meanLuminance: lighting.meanLuminance
                )
                let sample = FaceCropSample(
                    id: UUID(),
                    direction: direction,
                    image: cropImage,
                    metadata: metadata
                )

                let outcome = store.ingest(sample, at: now)
                if outcome.accepted {
                    onEvent(.bucketCountUpdated(
                        direction: outcome.direction,
                        count: outcome.newBucketCount,
                        requiredCount: outcome.requiredPerBucket,
                        totalSampleCount: outcome.totalSampleCount,
                        countsByDirection: outcome.countsByDirection
                    ))

                    if outcome.bucketJustCompleted {
                        onEvent(.bucketCompleted(
                            direction: outcome.direction,
                            cardinalFillOrder: outcome.cardinalFillOrder
                        ))
                    }

                    if outcome.centerSetJustCompleted {
                        onEvent(.centerBucketCompleted(sampleCount: outcome.newBucketCount))
                    }

                    if outcome.nextTargetDirection != lastReportedTarget {
                        lastReportedTarget = outcome.nextTargetDirection
                        onEvent(.targetBucketChanged(outcome.nextTargetDirection))
                    }

                    if outcome.allRequiredBucketsCompleted {
                        let batch = store.makeBatch(usedFewerAngles: false)
                        invalidate()
                        onRequiredBucketsCompleted(batch)
                        return
                    }
                }
            }
        }

        if emitsFrameTelemetry {
            let telemetry = FaceCaptureFrameTelemetry(
                timestamp: now,
                validFaceCount: validFaces.count,
                pitchDegrees: pitchDeg,
                yawDegrees: yawDeg,
                effectivePitchOffset: config.effectivePitchOffsetDegrees,
                classifiedDirection: classifiedDirection,
                detectionConfidence: primaryFace.map { Double($0.confidence) },
                captureQuality: captureQuality,
                faceSpan: faceSpan,
                estimatedLux: lighting.estimatedLux,
                lightingSource: lighting.lightingSource,
                exifEstimatedLux: lighting.exifEstimatedLux,
                alsFallbackReason: lighting.fallbackReason,
                meanLuminance: lighting.meanLuminance,
                activeFeedback: arbitration.displayedFeedback
            )
            let luxStr = lighting.estimatedLux.map { String(format: "%.2f", $0) } ?? "nil"
            let exifStr = lighting.exifEstimatedLux.map { String(format: "%.2f", $0) } ?? "nil"
            let lumaStr = String(format: "%.1f", lighting.meanLuminance)
            let fbStr = arbitration.displayedFeedback.map { "\($0)" } ?? "none"
            let reasonStr = lighting.fallbackReason?.rawValue ?? "none"
            Self.telemetryLogger.info(
                "[Telemetry] source=\(lighting.lightingSource.rawValue, privacy: .public) lux=\(luxStr, privacy: .public) exifLux=\(exifStr, privacy: .public) meanLuma=\(lumaStr, privacy: .public) feedback=\(fbStr, privacy: .public) fallbackReason=\(reasonStr, privacy: .public)"
            )
            onEvent(.frameTelemetry(telemetry))
        }
    }
}
