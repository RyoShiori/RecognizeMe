// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceCapturePipelineWorker.swift
//  RecognizeMe
//
//  Non-isolated per-frame Vision face-detection, landmark/occlusion evaluation,
//  feedback arbitration, and 9-bucket pose ingestion worker running strictly on `videoQueue`.
//

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Synchronization
import Vision

/// Runs strictly on `videoQueue` (explicitly `nonisolated` because target uses `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`).
nonisolated final class FaceCapturePipelineWorker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let telemetryLogger = Logger(subsystem: "ryo.RecognizeMe", category: "Lighting")

    private let config: FaceCaptureConfiguration
    private let classifier: PoseBucketClassifier
    private let arbiter: FeedbackArbiter
    private let store: PoseBucketStore
    private let cropExtractor: FaceCropExtractor
    private let emitsFrameTelemetry: Bool
    private let sessionID: String
    private let sessionStartedAt: CFAbsoluteTime
    private let auditLog: EnrollmentAuditLog
    private let onEvent: @Sendable (FaceCaptureEvent) -> Void
    private let onRequiredBucketsCompleted: @Sendable (EnrollmentSampleBatch) -> Void

    private let invalidatedState = Mutex<Bool>(false)
    private var didNotifyFirstFrame = false
    private var hasRecognizedQualifiedFace = false
    private var lastProcessedTime: CFAbsoluteTime = 0
    private var lastReportedTarget: FacePoseDirection? = .center
    private var lastAuditedLightingSource: LightingSignalSource? = nil
    private var lastAuditedFallbackReason: ALSFallbackReason? = nil
    private var lastFaultHeartbeatTime: CFAbsoluteTime = 0

    /// Target processing cadence (`~12.5 Hz`, aligned with `minBucketSampleIntervalSeconds = 0.08 s`).
    private let minFrameInterval: CFAbsoluteTime = 0.08
    /// Interval between throttled persistent audit heartbeats while a feedback fault persists.
    private let faultHeartbeatInterval: CFAbsoluteTime = 5.0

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
        sessionID: String = UUID().uuidString,
        sessionStartedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        auditLog: EnrollmentAuditLog = .shared,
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
        self.sessionID = sessionID
        self.sessionStartedAt = sessionStartedAt
        self.auditLog = auditLog
        self.onEvent = onEvent
        self.onRequiredBucketsCompleted = onRequiredBucketsCompleted
        super.init()
    }

    func invalidate() {
        invalidatedState.withLock { $0 = true }
    }

    private func checkInvalidated() -> Bool {
        invalidatedState.withLock { $0 }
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
        var detectedLandmarkFace: VNFaceObservation?
        var visibleCenter: CGPoint?
        var faceSpan: Double?
        var pitchDeg: Double?
        var yawDeg: Double?
        var rollDeg: Double = 0.0
        var isExtremePose = false
        var isFaceOccluded = false
        var areEyesClosedOrCovered = false
        var captureQuality: Double?
        var faceMeanLuminance: Double?
        var faceBrightClippedRatio: Double?

        if validFaces.count == 1 {
            let face = validFaces[0]
            primaryFace = face
            let box = face.boundingBox

            if let faceLuma = FaceCropExtractor.sampleFaceLuminance(
                pixelBuffer: pixelBuffer,
                mirroredVisionBoundingBox: box
            ) {
                faceMeanLuminance = faceLuma.mean
                faceBrightClippedRatio = faceLuma.brightClippedRatio
            }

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

                // Judge landmarks and capture quality on the image the new preprocessing produces:
                // a dim frame is lifted toward the target exposure before Vision scores it, so a dark
                // room is no longer rejected before the brightness correction can run. The reported
                // face luminance is the conditioned one, so the lighting gate below judges the same
                // image instead of the raw (still dark) frame.
                var scoringHandler = handler
                if let rawFaceLuminance = faceMeanLuminance,
                   let conditioned = cropExtractor.conditionedFrame(
                       from: pixelBuffer,
                       faceBoundingBox: face.boundingBox,
                       faceMeanLuminance: rawFaceLuminance,
                       configuration: FacePreprocessConfiguration.default
                   ) {
                    scoringHandler = VNImageRequestHandler(cgImage: conditioned.image, orientation: .up, options: [:])
                    faceMeanLuminance = conditioned.meanLuminance
                }

                if (try? scoringHandler.perform([landmarksRequest, qualityRequest])) != nil {
                    if let landmarkFace = landmarksRequest.results?.first {
                        detectedLandmarkFace = landmarkFace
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

        // Preview follow (Center Stage style): stream the face centre before the gates run, so the
        // notch camera view can drift toward the face while guidance text is shown.
        onEvent(.previewFaceCenterChanged(visibleCenter))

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
            brightClippedRatio: lighting.brightClippedRatio,
            faceMeanLuminance: faceMeanLuminance,
            faceBrightClippedRatio: faceBrightClippedRatio
        )
        let arbitration = arbiter.process(metrics)

        let elapsedMs = max(0, Int(((now - sessionStartedAt) * 1000.0).rounded()))

        // Lazy side-by-side EXIF enrichment: extracted at most once per frame ONLY when an audit event fires.
        var cachedLazyExif: (
            estimatedLux: Double?,
            exposureISO: Float?,
            exposureDurationSeconds: Double?,
            brightnessValue: Double?
        )?
        func recordAudit(_ event: String) {
            let exifLux: Double?
            let exifISO: Float?
            let exifDuration: Double?
            if lighting.exifEstimatedLux != nil || lighting.exposureISO != nil || lighting.exposureDurationSeconds != nil {
                exifLux = lighting.exifEstimatedLux
                exifISO = lighting.exposureISO
                exifDuration = lighting.exposureDurationSeconds
            } else {
                let resolved = cachedLazyExif ?? FaceCropExtractor.extractExifExposure(from: sampleBuffer)
                cachedLazyExif = resolved
                exifLux = resolved.estimatedLux
                exifISO = resolved.exposureISO
                exifDuration = resolved.exposureDurationSeconds
            }
            auditLog.append(EnrollmentAuditRecord(
                sessionID: sessionID,
                event: event,
                feedback: arbitration.displayedFeedback?.diagnosticName ?? "none",
                rawFault: arbitration.rawFrameFault?.diagnosticName ?? "none",
                lightingSource: lighting.lightingSource.rawValue,
                fallbackReason: lighting.fallbackReason?.rawValue,
                alsService: lighting.alsServiceDescription,
                alsIsBuiltIn: lighting.alsIsBuiltIn,
                clamshellClosed: lighting.clamshellClosed,
                estimatedLux: lighting.estimatedLux,
                alsLevelLux: lighting.alsLevelLux,
                alsTimestampTicks: lighting.alsTimestampTicks,
                exifEstimatedLux: exifLux,
                exposureISO: exifISO,
                exposureDurationSeconds: exifDuration,
                meanLuminance: lighting.meanLuminance,
                faceMeanLuminance: faceMeanLuminance,
                brightClippedRatio: lighting.brightClippedRatio,
                validFaceCount: validFaces.count,
                faceSpan: faceSpan,
                captureQuality: captureQuality,
                elapsedMs: elapsedMs
            ))
        }

        if lighting.lightingSource != lastAuditedLightingSource || lighting.fallbackReason != lastAuditedFallbackReason {
            lastAuditedLightingSource = lighting.lightingSource
            lastAuditedFallbackReason = lighting.fallbackReason
            recordAudit("lighting_source_active")
        }

        if arbitration.didDisplayedFeedbackChange {
            lastFaultHeartbeatTime = now
            recordAudit("feedback_changed")
            onEvent(.feedbackChanged(arbitration.displayedFeedback))
        } else if arbitration.displayedFeedback != nil,
                  (now - lastFaultHeartbeatTime) >= faultHeartbeatInterval {
            lastFaultHeartbeatTime = now
            recordAudit("lighting_heartbeat")
        }

        // One-shot ring-segmentation trigger: fires IMMEDIATELY on the VERY FIRST frame that passes
        // all engine frame gates (`validFaces.count == 1 && arbitration.isQualifiedFrame`),
        // without waiting for the `center` bucket to reach 5/5.
        if validFaces.count == 1 && arbitration.isQualifiedFrame && !hasRecognizedQualifiedFace {
            hasRecognizedQualifiedFace = true
            recordAudit("first_qualified_face")
            onEvent(.qualifiedFaceRecognized)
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
               let extracted = cropExtractor.extractCropWithLandmarks(
                   from: pixelBuffer,
                   faceBoundingBox: face.boundingBox,
                   landmarkFace: detectedLandmarkFace,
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
                    image: extracted.image,
                    metadata: metadata,
                    fivePoints: extracted.fivePoints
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
                faceMeanLuminance: faceMeanLuminance,
                activeFeedback: arbitration.displayedFeedback
            )
            let luxStr = lighting.estimatedLux.map { String(format: "%.2f", $0) } ?? "nil"
            let exifStr = lighting.exifEstimatedLux.map { String(format: "%.2f", $0) } ?? "nil"
            let lumaStr = String(format: "%.1f", lighting.meanLuminance)
            let faceLumaStr = faceMeanLuminance.map { String(format: "%.1f", $0) } ?? "nil"
            let fbStr = arbitration.displayedFeedback.map { "\($0)" } ?? "none"
            let reasonStr = lighting.fallbackReason?.rawValue ?? "none"
            Self.telemetryLogger.info(
                "[Telemetry] source=\(lighting.lightingSource.rawValue, privacy: .public) lux=\(luxStr, privacy: .public) exifLux=\(exifStr, privacy: .public) meanLuma=\(lumaStr, privacy: .public) faceLuma=\(faceLumaStr, privacy: .public) feedback=\(fbStr, privacy: .public) fallbackReason=\(reasonStr, privacy: .public)"
            )
            onEvent(.frameTelemetry(telemetry))
        }
    }
}
