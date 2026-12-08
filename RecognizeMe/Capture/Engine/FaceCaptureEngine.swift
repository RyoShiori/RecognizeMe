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
import CoreMedia
import CoreVideo
import Foundation
import Synchronization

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
    private var deviceDisconnectedObserver: NSObjectProtocol?
    private var overallTimeoutTask: Task<Void, Never>?
    private var cardinalTimeoutTask: Task<Void, Never>?
    private var isActiveEnrollment = false
    private let generationBox = EngineGenerationCounter()
    private let auditLog: EnrollmentAuditLog
    private(set) var activeSessionID: String = UUID().uuidString
    private var sessionStartedAt: CFAbsoluteTime = 0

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
        emitsFrameTelemetry: Bool = FaceCaptureEngine.defaultEmitsFrameTelemetry,
        auditLog: EnrollmentAuditLog = .shared
    ) {
        self.configuration = configuration
        self.sampleConsumer = sampleConsumer
        self.ambientLightSensor = ambientLightSensor
        self.emitsFrameTelemetry = emitsFrameTelemetry
        self.auditLog = auditLog
    }

    func recordSessionAudit(event: String, detail: String? = nil, feedback: CaptureFeedback? = nil) {
        let elapsedMs: Int? = sessionStartedAt > 0
            ? max(0, Int(((CFAbsoluteTimeGetCurrent() - sessionStartedAt) * 1000.0).rounded()))
            : nil
        auditLog.append(EnrollmentAuditRecord(
            sessionID: activeSessionID,
            event: event,
            detail: detail,
            feedback: feedback?.diagnosticName,
            elapsedMs: elapsedMs
        ))
    }

    // MARK: - Lifecycle

    /// Requests camera permission (never called during Page 1 Tutorial), configures the single
    /// shared 1080p `AVCaptureSession` + `AVCaptureVideoPreviewLayer` off `@MainActor`, starts
    /// Vision face/pose/quality/bucket ingestion, and starts the 120 s overall enrollment timer.
    func start(
        sessionContext: String? = nil,
        approvedExternalCamera: ExternalCameraMatchIdentity? = nil,
        confirmExternalCamera: (@MainActor (CameraDeviceIdentity) async -> Bool)? = nil
    ) async {
        stop(clearRetainedSamples: true)

        let startGen = generationBox.current()
        let sessionID = UUID().uuidString
        let startedAt = CFAbsoluteTimeGetCurrent()
        self.activeSessionID = sessionID
        self.sessionStartedAt = startedAt
        let log = self.auditLog

        log.append(EnrollmentAuditRecord(
            sessionID: sessionID,
            event: "session_started",
            detail: sessionContext,
            elapsedMs: 0
        ))

        // 1. Camera authorization (strictly on user action, never during Tutorial Page 1).
        let authorized = await ensureCameraAuthorization()
        guard generationBox.current() == startGen, !Task.isCancelled else {
            return
        }
        guard authorized else {
            recordSessionAudit(event: "session_failed", detail: "reason=\(EnrollmentFailureReason.cameraPermissionDenied.diagnosticName)")
            emit(.enrollmentFailed(.cameraPermissionDenied))
            return
        }

        // 2. Prefer built-in Mac camera, then Apple first-party external display cameras (no extra consent).
        //    Third-party physical external cameras require explicit user consent unless this exact device
        //    (matching uniqueID, modelID, and manufacturer) was previously approved.
        //    All CMIO device metadata extraction runs strictly off `@MainActor` on `sessionQueue`.
        let genBox = self.generationBox
        let cameraCandidates: EnrollmentCameraCandidates<CameraDeviceSelection> = await withCheckedContinuation { continuation in
            sessionQueue.async {
                let candidates = CameraDeviceSelector.discoverEnrollmentCandidates(
                    preferredExternalApproval: approvedExternalCamera
                )
                continuation.resume(returning: candidates)
            }
        }
        guard generationBox.current() == startGen, !Task.isCancelled else {
            return
        }

        let confirmExternal: (@MainActor @Sendable (CameraDeviceSelection) async -> Bool)?
        if let confirmExternalCamera {
            confirmExternal = { [weak self] candidate in
                guard let self else { return false }
                let disconnectObserver = NotificationCenter.default.addObserver(
                    forName: AVCaptureDevice.wasDisconnectedNotification,
                    object: candidate.device,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.generationBox.current() == startGen else { return }
                        self.emit(.externalCameraDisconnected)
                    }
                }
                defer {
                    NotificationCenter.default.removeObserver(disconnectObserver)
                }
                guard candidate.device.isConnected else {
                    self.emit(.externalCameraDisconnected)
                    return false
                }
                let accepted = await confirmExternalCamera(candidate.identity)
                guard self.generationBox.current() == startGen, !Task.isCancelled else {
                    return false
                }
                return accepted
            }
        } else {
            confirmExternal = nil
        }

        let selectionQueue = sessionQueue
        let selection = await EnrollmentCameraSelectionFlow.resolve(
            candidates: cameraCandidates,
            approvedExternalCamera: approvedExternalCamera,
            matchIdentity: { $0.identity.matchIdentity },
            confirmExternal: confirmExternal,
            revalidate: { requestedIdentity in
                await withCheckedContinuation { continuation in
                    selectionQueue.async {
                        let current = CameraDeviceSelector.discoverEnrollmentCandidates(
                            preferredExternalApproval: requestedIdentity
                        )
                        continuation.resume(returning: current)
                    }
                }
            }
        )
        guard generationBox.current() == startGen, !Task.isCancelled else {
            return
        }

        let selectedCamera: CameraDeviceSelection
        let selectedExternalMatchIdentity: ExternalCameraMatchIdentity?
        switch selection {
        case .builtIn(let camera), .appleDisplay(let camera):
            selectedCamera = camera
            selectedExternalMatchIdentity = nil
        case .external(let camera, _):
            selectedCamera = camera
            selectedExternalMatchIdentity = camera.identity.matchIdentity
        case .cancelled:
            recordSessionAudit(event: "session_cancelled", detail: "source=external_camera_declined")
            emit(.enrollmentCancelled)
            return
        case .noCamera:
            recordSessionAudit(event: "session_failed", detail: "reason=\(EnrollmentFailureReason.noCameraDetected.diagnosticName)")
            emit(.enrollmentFailed(.noCameraDetected))
            return
        case .unavailable:
            recordSessionAudit(event: "session_failed", detail: "reason=\(EnrollmentFailureReason.cameraUnavailable.diagnosticName)")
            emit(.enrollmentFailed(.cameraUnavailable))
            return
        }
        emit(.cameraSelected(selectedCamera.identity))

        // 3. Construct fresh bucket store + non-isolated Vision pipeline worker and pre-warm Vision.
        let store = PoseBucketStore(configuration: configuration)
        self.retainedStore = store

        let newWorker = FaceCapturePipelineWorker(
            configuration: configuration,
            store: store,
            ambientLightSensor: self.ambientLightSensor,
            emitsFrameTelemetry: emitsFrameTelemetry,
            sessionID: sessionID,
            sessionStartedAt: startedAt,
            auditLog: log,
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

        // 4. Configure single shared 1080p `AVCaptureSession` + `AVCaptureVideoPreviewLayer`
        //    strictly off `@MainActor` on `sessionQueue`.
        let captureVideoQueue = self.videoQueue
        let configResult: Result<EngineConfiguredSessionBox, EnrollmentFailureReason> = await withCheckedContinuation { continuation in
            sessionQueue.async {
                guard genBox.current() == startGen else {
                    continuation.resume(returning: .failure(.sessionInterrupted))
                    return
                }

                let device = selectedCamera.device
                guard CameraDeviceSelector.revalidateSelectedDevice(
                    device,
                    expectedSource: selectedCamera.identity.source,
                    expectedExternalIdentity: selectedExternalMatchIdentity
                ) else {
                    continuation.resume(returning: .failure(.cameraUnavailable))
                    return
                }

                let newSession = AVCaptureSession()
                newSession.beginConfiguration()

                // Attach `AVCaptureDeviceInput` BEFORE negotiating `sessionPreset` so `canSetSessionPreset`
                // checks against the actual device's formats (critical for non-1080p/non-720p UVC webcams).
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

                // Target 1080p (`hd1920x1080`, native `420v`, `<= 30 fps`);
                // fall back gracefully to 720p / `.high` / `.medium` on cameras with smaller native formats.
                let preferredFormat = Self.selectOptimalFormat(for: device)
                if let fmt = preferredFormat {
                    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                    if dims.width >= 1920 && newSession.canSetSessionPreset(.hd1920x1080) {
                        newSession.sessionPreset = .hd1920x1080
                    } else if newSession.canSetSessionPreset(.hd1280x720) {
                        newSession.sessionPreset = .hd1280x720
                    } else if newSession.canSetSessionPreset(.high) {
                        newSession.sessionPreset = .high
                    } else if newSession.canSetSessionPreset(.medium) {
                        newSession.sessionPreset = .medium
                    }
                } else if newSession.canSetSessionPreset(.hd1920x1080) {
                    newSession.sessionPreset = .hd1920x1080
                } else if newSession.canSetSessionPreset(.hd1280x720) {
                    newSession.sessionPreset = .hd1280x720
                } else if newSession.canSetSessionPreset(.high) {
                    newSession.sessionPreset = .high
                } else if newSession.canSetSessionPreset(.medium) {
                    newSession.sessionPreset = .medium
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

                let activeDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                let plugInID = CameraDeviceSelector.cmioPlugInBundleID(for: device.uniqueID) ?? "unknown"
                let cameraDetail = "name=\(device.localizedName) model=\(device.modelID) plugIn=\(plugInID) dims=\(activeDims.width)x\(activeDims.height)"
                log.append(EnrollmentAuditRecord(
                    sessionID: sessionID,
                    event: "camera_selected",
                    detail: cameraDetail,
                    elapsedMs: max(0, Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded()))
                ))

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
            recordSessionAudit(event: "session_failed", detail: "reason=\(reason.diagnosticName)")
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

        // 5. Observe runtime session errors and mid-capture device disconnect so unplugging an
        //    external camera fails closed immediately instead of hanging until enrollment timeout.
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: configured.session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generationBox.current() == startGen, self.isActiveEnrollment else { return }
                self.recordSessionAudit(event: "session_failed", detail: "reason=runtimeError")
                self.stop(clearRetainedSamples: true)
                self.emit(.enrollmentFailed(.sessionInterrupted))
            }
        }
        deviceDisconnectedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: selectedCamera.device,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generationBox.current() == startGen, self.isActiveEnrollment else { return }
                self.stop(clearRetainedSamples: true)
                self.emit(.enrollmentFailed(.cameraUnavailable))
            }
        }

        // 6. Start the 120.0 s overall enrollment timeout.
        startOverallTimeoutTimer(generation: startGen)

        // 7. Start `AVCaptureSession` off `@MainActor`.
        let sessionBox = EngineSessionBox(session: configured.session)
        let startedAndConnected: Bool = await withCheckedContinuation { continuation in
            sessionQueue.async {
                guard genBox.current() == startGen else {
                    continuation.resume(returning: false)
                    return
                }
                sessionBox.session.startRunning()
                let stillConnected = selectedCamera.device.isConnected && !selectedCamera.device.isSuspended
                continuation.resume(returning: stillConnected)
            }
        }

        guard generationBox.current() == startGen, !Task.isCancelled else {
            sessionQueue.async {
                if sessionBox.session.isRunning {
                    sessionBox.session.stopRunning()
                }
            }
            return
        }
        guard startedAndConnected else {
            stop(clearRetainedSamples: true)
            emit(.enrollmentFailed(.cameraUnavailable))
            return
        }

        if let connection = configured.previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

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
        } else if case .centerBucketCompleted(let sampleCount) = event {
            recordSessionAudit(event: "center_completed", detail: "samples=\(sampleCount)")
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
                self.recordSessionAudit(event: "session_failed", detail: "reason=consumerFailed")
                self.emit(.enrollmentFailed(.sessionInterrupted))
            } else {
                self.recordSessionAudit(
                    event: "session_completed",
                    detail: "usedFewerAngles=\(rawBatch.usedFewerAngles) totalSamples=\(rawBatch.totalSampleCount)"
                )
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
            self.recordSessionAudit(
                event: "cardinal_timeout",
                detail: "collectedSamples=\(collectedCount) filledCardinals=\(filledCardinals)"
            )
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
            self.recordSessionAudit(event: "session_failed", detail: "reason=\(EnrollmentFailureReason.verificationTimeout.diagnosticName)")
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
        if let obs = deviceDisconnectedObserver {
            NotificationCenter.default.removeObserver(obs)
            deviceDisconnectedObserver = nil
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

private nonisolated final class EngineGenerationCounter: Sendable {
    private let value = Mutex<UInt64>(0)

    func current() -> UInt64 {
        value.withLock { $0 }
    }

    func increment() {
        value.withLock { $0 &+= 1 }
    }
}
