// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceCropExtractor.swift
//  RecognizeMe
//
//  Non-isolated per-frame media utilities for `FaceCaptureEngine`:
//    1. Cropped face image extraction (`CVPixelBuffer` -> `.upMirrored` cropped `CGImage` <= 256 px)
//    2. Mac ambient lighting measurement:
//       - Primary: read-only Apple Silicon SPU Ambient Light Sensor via `IOHIDEventSystem` (`als_hid`)
//       - Fallback: CMSampleBuffer EXIF exposure metadata (`ExposureTime`, `ISOSpeedRatings`,
//         `FNumber`, `BrightnessValue` -> ISO 2720 `exifEstimatedLux`) + biplanar Y-plane luminance (`exif_fallback`)
//    3. Vision landmark occlusion & frontal eye-closed (Eye Aspect Ratio) evaluator
//

import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import os
import Vision

/// Combined ambient lighting measurement for a single video frame.
/// `estimatedLux` carries the active illuminance supplied by `lightingSource` (true hardware ALS
/// when `.alsDirect`, or EXIF ISO 2720 fallback when `.exifFallback`).
nonisolated struct ExposureLightingEstimate: Sendable {
    /// Active ambient illuminance in lux from `lightingSource` (hardware ALS lux when `.alsDirect`;
    /// ISO 2720 EXIF fallback estimate when `.exifFallback`, or `nil` if EXIF omits exposure metadata).
    let estimatedLux: Double?
    /// Authoritative signal source supplying `estimatedLux` (`als_hid` vs `exif_fallback`).
    let lightingSource: LightingSignalSource
    /// Machine-readable reason when `lightingSource == .exifFallback`; `nil` when `.alsDirect`.
    let fallbackReason: ALSFallbackReason?
    /// Raw camera EXIF ISO 2720 illuminance estimate preserved alongside ALS for side-by-side diagnostics.
    let exifEstimatedLux: Double?
    /// Active hardware ALS service descriptor when `.alsDirect`; `nil` when `.exifFallback`.
    let alsServiceDescription: String?
    /// Raw integer ALS level (`lx`), HID event timestamp ticks, built-in flag, and clamshell state for diagnostics.
    let alsLevelLux: Int64?
    let alsTimestampTicks: UInt64?
    let alsIsBuiltIn: Bool?
    let clamshellClosed: Bool?
    let exposureISO: Float?
    let exposureDurationSeconds: Double?
    let brightnessValue: Double?
    /// Full-range `[0, 255]` normalized mean Y-plane luminance across the central 60% crop.
    let meanLuminance: Double
    /// Fraction `[0, 1]` of sampled Y pixels near highlight clipping.
    let brightClippedRatio: Double

    init(
        estimatedLux: Double?,
        lightingSource: LightingSignalSource = .exifFallback,
        fallbackReason: ALSFallbackReason? = nil,
        exifEstimatedLux: Double? = nil,
        alsServiceDescription: String? = nil,
        alsLevelLux: Int64? = nil,
        alsTimestampTicks: UInt64? = nil,
        alsIsBuiltIn: Bool? = nil,
        clamshellClosed: Bool? = nil,
        exposureISO: Float?,
        exposureDurationSeconds: Double?,
        brightnessValue: Double?,
        meanLuminance: Double,
        brightClippedRatio: Double
    ) {
        self.estimatedLux = estimatedLux
        self.lightingSource = lightingSource
        self.fallbackReason = fallbackReason
        self.exifEstimatedLux = exifEstimatedLux
        self.alsServiceDescription = alsServiceDescription
        self.alsLevelLux = alsLevelLux
        self.alsTimestampTicks = alsTimestampTicks
        self.alsIsBuiltIn = alsIsBuiltIn
        self.clamshellClosed = clamshellClosed
        self.exposureISO = exposureISO
        self.exposureDurationSeconds = exposureDurationSeconds
        self.brightnessValue = brightnessValue
        self.meanLuminance = meanLuminance
        self.brightClippedRatio = brightClippedRatio
    }
}

/// Result of Vision 2D landmark occlusion & eye-openness checks.
nonisolated struct OcclusionEvaluation: Sendable {
    let isFaceOccluded: Bool
    let areEyesClosedOrCovered: Bool
}

/// Reusable background helper executing strictly on `videoQueue`.
nonisolated final class FaceCropExtractor {
    private static let lightingLogger = Logger(subsystem: "ryo.RecognizeMe", category: "Lighting")

    private let ciContext: CIContext
    private var ambientLightSensor: (any AmbientLightSensorProviding)?
    private let enablesDirectALS: Bool

    /// Typical MacBook 1080p FaceTime HD aperture (`f/2.2`) when EXIF omits `FNumber`.
    private let defaultMacLensAperture: Double = 2.2

    /// Tracks the last logged supply source so transitions (`als_hid <-> exif_fallback`) are always logged once.
    private var lastLoggedSource: LightingSignalSource?
    private var lastLoggedFallbackReason: ALSFallbackReason?

    /// Defers `IOHIDAmbientLightSensorReader` creation/connection to `videoQueue` (via `warmUpLightingSensor()`
    /// or first frame) so `@MainActor` never stalls on `dlopen(IOKit)` or HID IPC during Notch expansion.
    init(
        ambientLightSensor: (any AmbientLightSensorProviding)? = nil,
        enablesDirectALS: Bool = true
    ) {
        self.ciContext = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
        self.ambientLightSensor = ambientLightSensor
        self.enablesDirectALS = enablesDirectALS
    }

    func warmUpLightingSensor() {
        _ = resolvedAmbientLightSensor()
    }

    private func resolvedAmbientLightSensor() -> any AmbientLightSensorProviding {
        if let existing = ambientLightSensor {
            return existing
        }
        let created = IOHIDAmbientLightSensorReader.makeDefault(enabled: enablesDirectALS)
        ambientLightSensor = created
        return created
    }

    // MARK: - 1. Cropped Face Sample Extraction

    /// Crops the detected face from `pixelBuffer` in `.upMirrored` coordinates (matching both Vision
    /// `VNFaceObservation.boundingBox` and the mirrored Notch preview), expands by `marginRatio`,
    /// downscales if needed to `maxDimension`, and renders a standalone `CGImage`.
    func extractCrop(
        from pixelBuffer: CVPixelBuffer,
        faceBoundingBox: CGRect,
        marginRatio: Double,
        maxDimension: Int
    ) -> CGImage? {
        extractCropWithLandmarks(
            from: pixelBuffer,
            faceBoundingBox: faceBoundingBox,
            landmarkFace: nil,
            marginRatio: marginRatio,
            maxDimension: maxDimension
        )?.image
    }

    /// Extracts the cropped face `CGImage` AND projects the already-detected full-frame 5-point landmarks
    /// into the crop's top-left pixel coordinates so enrollment skips 25–45 redundant Vision landmark passes.
    func extractCropWithLandmarks(
        from pixelBuffer: CVPixelBuffer,
        faceBoundingBox: CGRect,
        landmarkFace: VNFaceObservation?,
        marginRatio: Double,
        maxDimension: Int
    ) -> (image: CGImage, fivePoints: FivePointFaceLandmarks?)? {
        guard faceBoundingBox.width > 0.01, faceBoundingBox.height > 0.01 else {
            return nil
        }

        let orientedImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(.upMirrored)
        let extent = orientedImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        // Vision `boundingBox` & `CIImage` share bottom-left normalized coordinates.
        let facePixelRect = CGRect(
            x: extent.origin.x + faceBoundingBox.minX * extent.width,
            y: extent.origin.y + faceBoundingBox.minY * extent.height,
            width: faceBoundingBox.width * extent.width,
            height: faceBoundingBox.height * extent.height
        )

        let padX = facePixelRect.width * max(0.0, marginRatio)
        let padY = facePixelRect.height * max(0.0, marginRatio)
        let expandedRect = facePixelRect
            .insetBy(dx: -padX, dy: -padY)
            .intersection(extent)
            .integral

        guard expandedRect.width >= 16, expandedRect.height >= 16 else {
            return nil
        }

        var cropped = orientedImage.cropped(to: expandedRect)

        // Translate to origin `(0, 0)` before scaling so output extent stays tightly bounded.
        if cropped.extent.origin != .zero {
            cropped = cropped.transformed(
                by: CGAffineTransform(translationX: -cropped.extent.origin.x, y: -cropped.extent.origin.y)
            )
        }

        var outputScale: CGFloat = 1.0
        let longestSide = max(cropped.extent.width, cropped.extent.height)
        if maxDimension > 0, longestSide > CGFloat(maxDimension) {
            outputScale = CGFloat(maxDimension) / longestSide
            cropped = cropped.transformed(by: CGAffineTransform(scaleX: outputScale, y: outputScale))
        }

        let renderRect = cropped.extent.integral
        guard renderRect.width >= 16, renderRect.height >= 16 else {
            return nil
        }

        guard let cgImage = ciContext.createCGImage(cropped, from: renderRect) else {
            return nil
        }

        var mappedFivePoints: FivePointFaceLandmarks?
        if let landmarkFace,
           let fullFramePts = FaceAligner.extractFivePoints(
               from: landmarkFace,
               imageWidth: Int(extent.width.rounded()),
               imageHeight: Int(extent.height.rounded())
           ) {
            let fullH = Double(extent.height)
            let cropMinX = Double(expandedRect.minX)
            let cropMinY = Double(expandedRect.minY)
            let renderMinX = Double(renderRect.minX)
            let renderMinY = Double(renderRect.minY)
            let scale = Double(outputScale)
            let outH = Double(cgImage.height)

            func mapPoint(_ p: CGPoint) -> CGPoint {
                let bx = Double(p.x) - cropMinX
                let by = (fullH - Double(p.y)) - cropMinY
                let outX = bx * scale - renderMinX
                let outYBottom = by * scale - renderMinY
                return CGPoint(x: outX, y: outH - outYBottom)
            }

            let leftEye = mapPoint(fullFramePts.leftEye)
            let rightEye = mapPoint(fullFramePts.rightEye)
            let noseTip = mapPoint(fullFramePts.noseTip)
            let leftMouth = mapPoint(fullFramePts.leftMouth)
            let rightMouth = mapPoint(fullFramePts.rightMouth)

            let interocular = hypot(rightEye.x - leftEye.x, rightEye.y - leftEye.y)
            let eyeMidY = (leftEye.y + rightEye.y) * 0.5
            let mouthMidY = (leftMouth.y + rightMouth.y) * 0.5
            if interocular >= 6.0 && mouthMidY > eyeMidY {
                mappedFivePoints = FivePointFaceLandmarks(
                    leftEye: leftEye,
                    rightEye: rightEye,
                    noseTip: noseTip,
                    leftMouth: leftMouth,
                    rightMouth: rightMouth
                )
            }
        }

        return (cgImage, mappedFivePoints)
    }

    // MARK: - 1b. Enrollment Frame Conditioning

    /// Renders the mirrored camera frame with the same tone curve the new preprocessing applies to
    /// the face crop. Enrollment runs Vision landmark and capture-quality checks on this image, so a
    /// dim room is judged on the frame the face model will actually receive instead of being
    /// rejected before the brightness correction can run. Returns `nil` when the face is already
    /// inside the dead band, or too dark to recover without amplifying noise.
    func conditionedFrame(
        from pixelBuffer: CVPixelBuffer,
        faceBoundingBox: CGRect,
        faceMeanLuminance: Double,
        configuration: FacePreprocessConfiguration = .default
    ) -> (image: CGImage, meanLuminance: Double)? {
        guard faceMeanLuminance.isFinite,
              faceMeanLuminance >= configuration.minConditionableMeanLuminance else {
            return nil
        }
        let curve = FaceLuminanceNormalizer.toneCurve(
            forMeanLuminance: faceMeanLuminance,
            configuration: configuration
        )
        guard !curve.isIdentity else { return nil }

        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(.upMirrored)
        let extent = oriented.extent
        guard extent.width >= 32, extent.height >= 32 else { return nil }

        let adjusted = oriented
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": curve.gamma])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: curve.gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: curve.gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: curve.gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        guard let image = ciContext.createCGImage(adjusted, from: extent) else { return nil }

        // Measure the real result instead of trusting the filter colour space, so the lighting gate
        // below judges exactly what Vision scored.
        let topLeft = Self.topLeftRect(faceBoundingBox, width: image.width, height: image.height)
        let measured = Self.sampleMeanLuminance(in: image, topLeftRect: topLeft)
            ?? curve.map(faceMeanLuminance)
        return (image, measured)
    }

    /// Converts a Vision bottom-left normalized box into top-left pixel coordinates.
    static func topLeftRect(_ box: CGRect, width: Int, height: Int) -> CGRect {
        CGRect(
            x: box.minX * CGFloat(width),
            y: (1.0 - box.maxY) * CGFloat(height),
            width: box.width * CGFloat(width),
            height: box.height * CGFloat(height)
        )
    }

    /// Fast mean luminance of a top-left pixel rect (downscaled 8x8 gray render).
    static func sampleMeanLuminance(in image: CGImage, topLeftRect rect: CGRect) -> Double? {
        let steps = 8
        let integral = rect.integral
        guard integral.width >= 2, integral.height >= 2 else { return nil }
        guard let cropped = image.cropping(to: integral) else { return nil }

        var pixels = [UInt8](repeating: 0, count: steps * steps)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: steps,
                height: steps,
                bitsPerComponent: 8,
                bytesPerRow: steps,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: steps, height: steps))
            return true
        }
        guard drawn else { return nil }

        let sum = pixels.reduce(0) { $0 + Int($1) }
        return Double(sum) / Double(pixels.count)
    }

    // MARK: - 2. Mac Ambient Lighting Measurement (Direct ALS with Automatic EXIF Fallback)

    /// Measures ambient lighting by preferring direct read-only hardware ALS lux (`als_hid`),
    /// and automatically falling back to `CMSampleBuffer` EXIF ISO 2720 estimation + 16x16
    /// biplanar Y-plane luminance sampling (`exif_fallback`) whenever ALS is unavailable.
    /// Skips expensive `CMCopyDictionaryOfAttachments` EXIF extraction on frames where direct hardware
    /// ALS succeeds and diagnostic telemetry is not requested.
    func estimateLighting(
        sampleBuffer: CMSampleBuffer,
        pixelBuffer: CVPixelBuffer,
        includeExifWhenALSActive: Bool = false
    ) -> ExposureLightingEstimate {
        let (meanLuma, brightClippedRatio) = Self.sampleLuminance(pixelBuffer: pixelBuffer)
        let sensor = resolvedAmbientLightSensor()
        let alsReading = sensor.readCurrentLux()
        let clamshellClosed = sensor.isClamshellClosed

        var exposureTime: Double?
        var exposureISO: Float?
        var brightnessValue: Double?
        var exifLux: Double?

        // Skip EXIF attachment extraction on hot-path frames whenever direct hardware ALS succeeds
        // and telemetry is disabled; audit snapshots extract EXIF lazily via `extractExifExposure`.
        if alsReading == nil || includeExifWhenALSActive {
            let exif = Self.extractExifExposure(
                from: sampleBuffer,
                defaultAperture: defaultMacLensAperture
            )
            exposureTime = exif.exposureDurationSeconds
            exposureISO = exif.exposureISO
            brightnessValue = exif.brightnessValue
            exifLux = exif.estimatedLux
        }

        let activeLux: Double?
        let source: LightingSignalSource
        let fallbackReason: ALSFallbackReason?
        let serviceDesc: String?

        if let alsReading {
            activeLux = alsReading.lux
            source = .alsDirect
            fallbackReason = nil
            serviceDesc = sensor.serviceDescription
        } else {
            activeLux = exifLux
            source = .exifFallback
            fallbackReason = sensor.unavailableReason ?? .eventReadFailed
            serviceDesc = nil
        }

        logSupplySourceTransitionIfNeeded(
            source: source,
            fallbackReason: fallbackReason,
            activeLux: activeLux,
            exifLux: exifLux,
            meanLuminance: meanLuma,
            serviceDescription: serviceDesc
        )

        return ExposureLightingEstimate(
            estimatedLux: activeLux,
            lightingSource: source,
            fallbackReason: fallbackReason,
            exifEstimatedLux: exifLux,
            alsServiceDescription: serviceDesc,
            alsLevelLux: alsReading?.levelLux,
            alsTimestampTicks: alsReading?.timestampTicks,
            alsIsBuiltIn: alsReading?.isBuiltIn,
            clamshellClosed: clamshellClosed,
            exposureISO: exposureISO,
            exposureDurationSeconds: exposureTime,
            brightnessValue: brightnessValue,
            meanLuminance: meanLuma,
            brightClippedRatio: brightClippedRatio
        )
    }

    private func logSupplySourceTransitionIfNeeded(
        source: LightingSignalSource,
        fallbackReason: ALSFallbackReason?,
        activeLux: Double?,
        exifLux: Double?,
        meanLuminance: Double,
        serviceDescription: String?
    ) {
        guard source != lastLoggedSource || fallbackReason != lastLoggedFallbackReason else {
            return
        }
        let previous = lastLoggedSource?.rawValue ?? "none"
        lastLoggedSource = source
        lastLoggedFallbackReason = fallbackReason

        let activeStr = activeLux.map { String(format: "%.2f", $0) } ?? "nil"
        let exifStr = exifLux.map { String(format: "%.2f", $0) } ?? "nil"
        let lumaStr = String(format: "%.1f", meanLuminance)

        switch source {
        case .alsDirect:
            let svc = serviceDescription ?? "unknown"
            Self.lightingLogger.info(
                "[Lighting] Supply source active: source=\(source.rawValue, privacy: .public) prev=\(previous, privacy: .public) alsLux=\(activeStr, privacy: .public) exifLux=\(exifStr, privacy: .public) meanLuma=\(lumaStr, privacy: .public) service=\(svc, privacy: .public)"
            )
        case .exifFallback:
            let reasonStr = fallbackReason?.rawValue ?? ALSFallbackReason.eventReadFailed.rawValue
            if fallbackReason == .sensorServiceNotFound {
                Self.lightingLogger.info(
                    "[Lighting] Supply source active: source=\(source.rawValue, privacy: .public) prev=\(previous, privacy: .public) reason=\(reasonStr, privacy: .public) exifLux=\(exifStr, privacy: .public) meanLuma=\(lumaStr, privacy: .public)"
                )
            } else {
                Self.lightingLogger.notice(
                    "[Lighting] Supply source active: source=\(source.rawValue, privacy: .public) prev=\(previous, privacy: .public) reason=\(reasonStr, privacy: .public) exifLux=\(exifStr, privacy: .public) meanLuma=\(lumaStr, privacy: .public)"
                )
            }
        }
    }

    /// On-demand EXIF exposure metadata extraction (used during EXIF fallback or lazily when writing
    /// an enrollment audit record, keeping normal 12.5 Hz frames free of attachment dictionary copies).
    static func extractExifExposure(
        from sampleBuffer: CMSampleBuffer,
        defaultAperture: Double = 2.2
    ) -> (
        estimatedLux: Double?,
        exposureISO: Float?,
        exposureDurationSeconds: Double?,
        brightnessValue: Double?
    ) {
        var exposureTime: Double?
        var exposureISO: Float?
        var fNumber: Double?
        var brightnessValue: Double?
        if let exif = extractExifDictionary(from: sampleBuffer) {
            if let t = doubleValue(exif[kCGImagePropertyExifExposureTime as String]), t > 0 {
                exposureTime = t
            }
            if let iso = isoValue(exif[kCGImagePropertyExifISOSpeedRatings as String]), iso > 0 {
                exposureISO = iso
            } else if let iso = isoValue(exif[kCGImagePropertyExifISOSpeed as String]), iso > 0 {
                exposureISO = iso
            }
            if let f = doubleValue(exif[kCGImagePropertyExifFNumber as String]), f > 0 {
                fNumber = f
            }
            if let bv = doubleValue(exif[kCGImagePropertyExifBrightnessValue as String]) {
                brightnessValue = bv
            }
        }
        let lux = computeEstimatedLux(
            exposureTime: exposureTime,
            iso: exposureISO,
            fNumber: fNumber ?? defaultAperture,
            brightnessValue: brightnessValue
        )
        return (lux, exposureISO, exposureTime, brightnessValue)
    }

    /// ISO 2720 incident illuminance approximation from photographic exposure values:
    ///   `EV100 = log2(N^2 / t) - log2(ISO / 100)` (or `BrightnessValue + 5.0`),
    ///   `Lux   = 2.5 * 2^(EV100)` (using standard incident calibration constant `C = 250`).
    static func computeEstimatedLux(
        exposureTime: Double?,
        iso: Float?,
        fNumber: Double = 2.2,
        brightnessValue: Double?
    ) -> Double? {
        if let t = exposureTime, t > 0, let s = iso, s > 0, fNumber > 0 {
            let ev100 = log2((fNumber * fNumber) / t) - log2(Double(s) / 100.0)
            guard ev100.isFinite else { return nil }
            return 2.5 * pow(2.0, ev100)
        }
        if let bv = brightnessValue, bv.isFinite {
            let ev100 = bv + 5.0
            return 2.5 * pow(2.0, ev100)
        }
        return nil
    }

    private static func extractExifDictionary(from sampleBuffer: CMSampleBuffer) -> [String: Any]? {
        if let direct = CMGetAttachment(
            sampleBuffer,
            key: kCGImagePropertyExifDictionary,
            attachmentModeOut: nil
        ) as? [String: Any] {
            return direct
        }

        guard let allAttachments = CMCopyDictionaryOfAttachments(
            allocator: kCFAllocatorDefault,
            target: sampleBuffer,
            attachmentMode: kCMAttachmentMode_ShouldPropagate
        ) as? [String: Any] else {
            return nil
        }

        if let exif = allAttachments[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            return exif
        }
        if let metadata = allAttachments["MetadataDictionary"] as? [String: Any],
           let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            return exif
        }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let num = raw as? NSNumber {
            return num.doubleValue
        }
        if let d = raw as? Double {
            return d
        }
        return nil
    }

    private static func isoValue(_ raw: Any?) -> Float? {
        if let arr = raw as? [NSNumber], let first = arr.first {
            return first.floatValue
        }
        if let num = raw as? NSNumber {
            return num.floatValue
        }
        return nil
    }

    /// Fast 16x16 grid Y-plane luminance sampling normalized to full `[0, 255]` range for both
    /// native video-range (`420v`: `[16, 235]`) and full-range (`420f`: `[0, 255]`) biplanar buffers.
    static func sampleLuminance(pixelBuffer: CVPixelBuffer) -> (mean: Double, brightClippedRatio: Double) {
        sampleYPlaneGrid(
            pixelBuffer: pixelBuffer,
            normalizedRect: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            gridSteps: 16
        ) ?? (128.0, 0.0)
    }

    /// Samples normalized full-range `[0, 255]` Y-plane luminance strictly inside the inner 70% core
    /// of a detected face bounding box (`VNFaceObservation.boundingBox` evaluated under `.upMirrored`).
    /// Converts mirrored bottom-left Vision coordinates back to raw unmirrored top-left pixel buffer coordinates.
    static func sampleFaceLuminance(
        pixelBuffer: CVPixelBuffer,
        mirroredVisionBoundingBox box: CGRect
    ) -> (mean: Double, brightClippedRatio: Double)? {
        guard box.width > 0.01, box.height > 0.01 else { return nil }

        // Vision `.upMirrored` -> raw pixel buffer (unmirrored, top-left origin):
        //   rawMinX = 1 - box.maxX, rawMaxX = 1 - box.minX
        //   rawMinY = 1 - box.maxY, rawMaxY = 1 - box.minY
        let rawMinX = max(0.0, min(1.0, 1.0 - Double(box.maxX)))
        let rawMaxX = max(0.0, min(1.0, 1.0 - Double(box.minX)))
        let rawMinY = max(0.0, min(1.0, 1.0 - Double(box.maxY)))
        let rawMaxY = max(0.0, min(1.0, 1.0 - Double(box.minY)))
        let rawW = rawMaxX - rawMinX
        let rawH = rawMaxY - rawMinY
        guard rawW > 0.005, rawH > 0.005 else { return nil }

        // Inset 15% per edge so we sample facial skin rather than background/hair corners.
        let insetX = rawW * 0.15
        let insetY = rawH * 0.15
        let coreRect = CGRect(
            x: rawMinX + insetX,
            y: rawMinY + insetY,
            width: max(0.001, rawW - insetX * 2.0),
            height: max(0.001, rawH - insetY * 2.0)
        )
        return sampleYPlaneGrid(
            pixelBuffer: pixelBuffer,
            normalizedRect: coreRect,
            gridSteps: 12
        )
    }

    private static func sampleYPlaneGrid(
        pixelBuffer: CVPixelBuffer,
        normalizedRect: CGRect,
        gridSteps: Int
    ) -> (mean: Double, brightClippedRatio: Double)? {
        guard gridSteps > 0,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
            return nil
        }

        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 0, height > 0 else { return nil }

        let xStart = max(0, min(width - 1, Int((Double(normalizedRect.minX) * Double(width)).rounded(.down))))
        let xEnd = max(xStart + 1, min(width, Int((Double(normalizedRect.maxX) * Double(width)).rounded(.up))))
        let yStart = max(0, min(height - 1, Int((Double(normalizedRect.minY) * Double(height)).rounded(.down))))
        let yEnd = max(yStart + 1, min(height, Int((Double(normalizedRect.maxY) * Double(height)).rounded(.up))))
        let xSpan = max(1, xEnd - xStart)
        let ySpan = max(1, yEnd - yStart)

        let isVideoRange = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let brightThreshold = isVideoRange ? 228 : 245

        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        var sum = 0
        var brightCount = 0
        var totalCount = 0

        for iy in 0..<gridSteps {
            let y = min(height - 1, yStart + (iy * ySpan) / gridSteps)
            let row = ptr.advanced(by: y * bytesPerRow)
            for ix in 0..<gridSteps {
                let x = min(width - 1, xStart + (ix * xSpan) / gridSteps)
                let val = Int(row[x])
                sum += val
                if val >= brightThreshold {
                    brightCount += 1
                }
                totalCount += 1
            }
        }

        guard totalCount > 0 else { return nil }
        let rawMean = Double(sum) / Double(totalCount)
        let normalizedMean: Double
        if isVideoRange {
            normalizedMean = max(0.0, min(255.0, (rawMean - 16.0) * (255.0 / 219.0)))
        } else {
            normalizedMean = rawMean
        }
        return (normalizedMean, Double(brightCount) / Double(totalCount))
    }

    // MARK: - 3. Vision Landmark Occlusion & Eye Visibility Evaluator

    /// Evaluates landmark presence, confidence, and frontal Eye Aspect Ratio (`EAR`) while staying
    /// tolerant of oblique cardinal head turns (`|yaw| > 22°`, `pitch > 18°` or `pitch < -8°`).
    static func evaluateOcclusionAndEyes(
        face: VNFaceObservation,
        imageSize: CGSize,
        yawDegrees: Double,
        pitchDegrees: Double,
        minFrontalEyeAspectRatio: Double
    ) -> OcclusionEvaluation {
        guard let landmarks = face.landmarks else {
            // Fail closed when Vision landmark extraction is missing so occluded/eyes-closed frames never slip in.
            return OcclusionEvaluation(isFaceOccluded: true, areEyesClosedOrCovered: true)
        }

        // 1. Landmark confidence & core facial feature presence (nose + mouth).
        let lowLandmarkConfidence = Double(landmarks.confidence) < 0.25
        let noseMissing = (landmarks.nose?.pointCount ?? 0) < 2
        let mouthMissing = (landmarks.outerLips?.pointCount ?? 0) < 2
        let isOccluded = lowLandmarkConfidence || (noseMissing && mouthMissing)

        // 2. Eye region presence + frontal Eye Aspect Ratio (EAR).
        guard let leftEye = landmarks.leftEye, leftEye.pointCount >= 4,
              let rightEye = landmarks.rightEye, rightEye.pointCount >= 4 else {
            return OcclusionEvaluation(isFaceOccluded: isOccluded, areEyesClosedOrCovered: true)
        }

        var eyesClosed = false
        // The EAR gate only makes sense near a frontal / slightly-down head pose. When the user
        // tilts the head up, the camera sees a lowered upper eyelid and a raised lower eyelid, so
        // the visible eye opening shrinks and a wide-open eye scores like a closed one. The old
        // `|pitch| <= 18` window covered the whole upward `north` bucket the enrollment asks for,
        // which blocked that pose. The upward side is therefore excluded.
        if abs(yawDegrees) <= 22.0 && pitchDegrees <= 18.0 && pitchDegrees >= -8.0 {
            let leftEAR = eyeAspectRatio(
                region: leftEye,
                faceBoundingBox: face.boundingBox,
                imageSize: imageSize
            )
            let rightEAR = eyeAspectRatio(
                region: rightEye,
                faceBoundingBox: face.boundingBox,
                imageSize: imageSize
            )
            if leftEAR < minFrontalEyeAspectRatio && rightEAR < minFrontalEyeAspectRatio {
                eyesClosed = true
            }
        }

        return OcclusionEvaluation(isFaceOccluded: isOccluded, areEyesClosedOrCovered: eyesClosed)
    }

    private static func eyeAspectRatio(
        region: VNFaceLandmarkRegion2D,
        faceBoundingBox: CGRect,
        imageSize: CGSize
    ) -> Double {
        let points = region.normalizedPoints
        guard points.count >= 4 else { return 0.0 }

        let scaleX = max(1.0, Double(faceBoundingBox.width * imageSize.width))
        let scaleY = max(1.0, Double(faceBoundingBox.height * imageSize.height))
        let scaled: [(x: Double, y: Double)] = points.map {
            (Double($0.x) * scaleX, Double($0.y) * scaleY)
        }

        // Measure eye length along the corner-to-corner major chord and eye opening perpendicular to it,
        // making EAR invariant to in-plane head roll (`±5°..±45°` tilt cannot inflate closed-eye height).
        var cornerA = scaled[0]
        var cornerB = scaled[1]
        var maxDistSq = -1.0
        for i in 0..<(scaled.count - 1) {
            for j in (i + 1)..<scaled.count {
                let dx = scaled[j].x - scaled[i].x
                let dy = scaled[j].y - scaled[i].y
                let dSq = dx * dx + dy * dy
                if dSq > maxDistSq {
                    maxDistSq = dSq
                    cornerA = scaled[i]
                    cornerB = scaled[j]
                }
            }
        }

        let length = maxDistSq > 0 ? maxDistSq.squareRoot() : 0.0
        guard length > 1.0 else { return 0.0 }
        let nx = -(cornerB.y - cornerA.y) / length
        let ny = (cornerB.x - cornerA.x) / length

        var minProj = Double.greatestFiniteMagnitude
        var maxProj = -Double.greatestFiniteMagnitude
        for p in scaled {
            let proj = (p.x - cornerA.x) * nx + (p.y - cornerA.y) * ny
            if proj < minProj { minProj = proj }
            if proj > maxProj { maxProj = proj }
        }
        return (maxProj - minProj) / length
    }
}
