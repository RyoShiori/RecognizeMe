// SPDX-License-Identifier: GPL-3.0-only
//
//  AntiSpoofCoreMLProvider.swift
//  RecognizeMe
//
//  Production CoreML 3-port neural PAD provider (`AntiSpoofLiveness.mlmodelc`, Model v1.0.0)
//  and authoritative Apple Vision expanded face cropper strictly matching `REPORT.md §4.3`:
//    - Detector box: Apple Vision largest face (`minFaceWidthPx = 60`)
//    - Expanded square crop: `expansion = 2.00`, `dyRatio = -0.15`, strict clamp inside
//      `[0, W] x [0, H]` with zero padding and NO 5-point landmark rotation alignment
//    - Grayscale conversion: 8-bit Rec.601 luminance (`0.299 R + 0.587 G + 0.114 B`, bit-exact
//      with OpenCV `cv2.COLOR_BGR2GRAY`), resized to `384 x 384`
//    - CoreML input: `facecrop` Float32 `[1, 1, 384, 384]` in raw `[0, 255]` (in-graph MIL
//      applies `/255` only; zero host-side `/255` or ImageNet normalization)
//    - CoreML 3-port output:
//        1. `liveness_score [1, 1]` = raw uncalibrated `clip(0, +inf)(dot(emb, live_center))`
//        2. `embedding [1, 256]`    = L2-normalized 256-d anti-spoofing embedding
//        3. `log_cosine [1, 1]`     = Platt-calibrated bonafide probability in `(0, 1)`
//    - CoreML compute: `.all` compute units (ANE on Apple Silicon; CPU/GPU on Intel).
//    - Fail-closed discipline: any missing manifest/model, CoreML load error, contract violation,
//      or runtime inference failure logs a zero-image JSONL audit event and fails closed.
//

import Accelerate
import AVFoundation
import CoreGraphics
import CoreML
import Foundation
import os
import QuartzCore
import Vision

// MARK: - Deployment Crop Specification (REPORT.md §4.3 — Verbatim Authoritative Contract)

nonisolated enum AntiSpoofCropSpec {
    static let expansion: CGFloat = 2.00     // Locked Apple Vision -> CelebA deployment multiplier
    static let dyRatio: CGFloat = -0.15      // Shift center upward by 0.15 * bh to include forehead/hair
    static let targetSize: Int = 384         // CoreML `facecrop` input: Float32 [1, 1, 384, 384] in [0, 255]
    static let minFaceWidthPx: CGFloat = 60  // Reject tiny/far faces before anti-spoof inference

    /// Convert a Vision `VNFaceObservation.boundingBox` (normalized bottom-left) into a
    /// strictly in-bounds top-left pixel CGRect (zero padding) matching training & Mac OOD validation.
    static func cropRect(visionBoundingBox b: CGRect, imageWidth W: CGFloat, imageHeight H: CGFloat) -> CGRect? {
        let x = b.origin.x * W
        let y = (1.0 - b.origin.y - b.size.height) * H
        let bw = b.size.width * W
        let bh = b.size.height * H
        guard bw >= minFaceWidthPx, bh >= minFaceWidthPx else { return nil }

        let cx = x + bw * 0.5
        let cy = y + bh * (0.5 + dyRatio)
        let side = max(8.0, min(expansion * max(bw, bh), W, H))
        let x1 = min(max(0.0, cx - side * 0.5), W - side)
        let y1 = min(max(0.0, cy - side * 0.5), H - side)
        let ix1 = max(0, Int(x1.rounded()))
        let iy1 = max(0, Int(y1.rounded()))
        let ix2 = min(Int(W), Int((x1 + side).rounded()))
        let iy2 = min(Int(H), Int((y1 + side).rounded()))
        guard ix2 > ix1, iy2 > iy1 else { return nil }
        return CGRect(x: ix1, y: iy1, width: ix2 - ix1, height: iy2 - iy1)
    }
}

// MARK: - Unaligned 384x384 Rec.601 Grayscale Crop Extractor

nonisolated enum AntiSpoofCropExtractor {
    private static let srgbColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Detects the largest face using native Apple Vision `VNDetectFaceRectanglesRequest`.
    static func detectLargestFace(in image: CGImage) -> VNFaceObservation? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil,
              let faces = request.results,
              !faces.isEmpty else {
            return nil
        }
        return faces.max(by: {
            ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
        })
    }

    /// Extracts an unaligned square Rec.601 8-bit grayscale crop (`384 x 384`) strictly inside
    /// `cropRectTopLeft` (top-left pixel coordinates) with zero padding and NO landmark rotation.
    static func extractGrayscaleCrop(
        from image: CGImage,
        cropRectTopLeft: CGRect,
        targetSideLength: Int = AntiSpoofCropSpec.targetSize
    ) -> GrayscaleFaceCrop? {
        guard targetSideLength > 0,
              cropRectTopLeft.width >= 1,
              cropRectTopLeft.height >= 1,
              let cropped = image.cropping(to: cropRectTopLeft) else {
            return nil
        }

        let side = targetSideLength
        let bytesPerRow = side * 4
        var rgbx = [UInt8](repeating: 0, count: side * bytesPerRow)

        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn: Bool = rgbx.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: srgbColorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }

        // Bit-exact Rec.601 luminance matching OpenCV `cv2.COLOR_BGR2GRAY` via Accelerate vImage
        // SIMD (NEON on arm64, SSE/AVX on x86_64), verified bit-exact at runtime:
        // Y = (9798 * R + 19235 * G + 3735 * B + 16384) >> 15 (divisor 32768, post_bias 16384).
        let gray: [UInt8]
        if Self.isVImageRec601BitExact,
           let simdGray = Self.rec601LumaVImage(rgbx: rgbx, side: side, bytesPerRow: bytesPerRow) {
            gray = simdGray
        } else {
            gray = Self.rec601LumaScalar(rgbx: rgbx, side: side, bytesPerRow: bytesPerRow)
        }

        return GrayscaleFaceCrop(
            sideLength: side,
            pixels: gray,
            usedFivePointAlignment: false
        )
    }

    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "AntiSpoofCropExtractor")

    /// One-time runtime verification confirming that `vImageMatrixMultiply_ARGB8888ToPlanar8`
    /// produces bit-identical Rec.601 luma bytes to the reference scalar formula on this host CPU.
    static let isVImageRec601BitExact: Bool = {
        let side = 64
        let bytesPerRow = side * 4
        let pixelCount = side * side
        var tile = [UInt8](repeating: 0, count: pixelCount * 4)
        for i in 0..<pixelCount {
            let offset = i * 4
            tile[offset] = UInt8(i & 255)
            tile[offset + 1] = UInt8((i * 7 + 13) & 255)
            tile[offset + 2] = UInt8((i * 31 + 101) & 255)
            tile[offset + 3] = 255
        }
        let scalar = rec601LumaScalar(rgbx: tile, side: side, bytesPerRow: bytesPerRow)
        if let simd = rec601LumaVImage(rgbx: tile, side: side, bytesPerRow: bytesPerRow),
           simd == scalar {
            return true
        }
        logger.notice("[AntiSpoof] vImage Rec.601 luminance differed from scalar reference; using scalar fallback.")
        return false
    }()

    /// Reference scalar Rec.601 luminance matching OpenCV `cv2.COLOR_BGR2GRAY`:
    /// `Y = (9798 * R + 19235 * G + 3735 * B + 16384) >> 15`.
    static func rec601LumaScalar(rgbx: [UInt8], side: Int, bytesPerRow: Int) -> [UInt8] {
        var gray = [UInt8](repeating: 0, count: side * side)
        rgbx.withUnsafeBufferPointer { src in
            gray.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for y in 0..<side {
                    let rowStart = y * bytesPerRow
                    let dstRowStart = y * side
                    for x in 0..<side {
                        let srcIdx = rowStart + x * 4
                        let r = Int(s[srcIdx])
                        let g = Int(s[srcIdx + 1])
                        let b = Int(s[srcIdx + 2])
                        d[dstRowStart + x] = UInt8((9798 * r + 19235 * g + 3735 * b + 16384) >> 15)
                    }
                }
            }
        }
        return gray
    }

    /// SIMD Rec.601 luminance via `vImageMatrixMultiply_ARGB8888ToPlanar8` (NEON on arm64,
    /// SSE/AVX on x86_64). Returns `nil` if `vImage` reports an error.
    static func rec601LumaVImage(rgbx: [UInt8], side: Int, bytesPerRow: Int) -> [UInt8]? {
        var gray = [UInt8](repeating: 0, count: side * side)
        var rec601Matrix: [Int16] = [9798, 19235, 3735, 0]
        let simdError: vImage_Error = rgbx.withUnsafeBytes { srcBuf in
            gray.withUnsafeMutableBytes { dstBuf in
                guard let srcPtr = srcBuf.baseAddress, let dstPtr = dstBuf.baseAddress else {
                    return kvImageNullPointerArgument
                }
                var srcVImage = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr),
                    height: vImagePixelCount(side),
                    width: vImagePixelCount(side),
                    rowBytes: bytesPerRow
                )
                var dstVImage = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(side),
                    width: vImagePixelCount(side),
                    rowBytes: side
                )
                return vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &srcVImage,
                    &dstVImage,
                    &rec601Matrix,
                    32768,
                    nil,
                    16384,
                    vImage_Flags(kvImageNoFlags)
                )
            }
        }
        return simdError == kvImageNoError ? gray : nil
    }

    /// Convenience wrapper computing `AntiSpoofCropSpec.cropRect` from `visionBoundingBox` and
    /// extracting the `384 x 384` Rec.601 grayscale crop in one call.
    static func extractGrayscaleCrop(
        from image: CGImage,
        visionBoundingBox: CGRect,
        targetSideLength: Int = AntiSpoofCropSpec.targetSize
    ) -> GrayscaleFaceCrop? {
        guard let rect = AntiSpoofCropSpec.cropRect(
            visionBoundingBox: visionBoundingBox,
            imageWidth: CGFloat(image.width),
            imageHeight: CGFloat(image.height)
        ) else {
            return nil
        }
        return extractGrayscaleCrop(
            from: image,
            cropRectTopLeft: rect,
            targetSideLength: targetSideLength
        )
    }

    /// Computes zero-image scalar diagnostics (luminance mean/std, Laplacian sharpness, active
    /// macOS camera Video Effects flags) for audit logging (~0.1 ms, stride-2 sampled).
    static func computeDiagnostics(
        imageWidth: Int,
        imageHeight: Int,
        visionBoundingBox: CGRect,
        crop: GrayscaleFaceCrop
    ) -> AntiSpoofFrameDiagnostics {
        let s = crop.sideLength
        let p = crop.pixels
        var sum = 0.0
        var sumSq = 0.0
        var lapSum = 0.0
        var lapSumSq = 0.0
        var count = 0.0
        if s >= 4 {
            var y = 1
            while y < s - 1 {
                let row = y * s
                var x = 1
                while x < s - 1 {
                    let idx = row + x
                    let v = Double(p[idx])
                    sum += v
                    sumSq += v * v
                    let lap = Double(p[idx - s]) + Double(p[idx + s]) + Double(p[idx - 1]) + Double(p[idx + 1]) - 4.0 * v
                    lapSum += lap
                    lapSumSq += lap * lap
                    count += 1.0
                    x += 2
                }
                y += 2
            }
        }
        let mean = count > 0 ? sum / count : 0.0
        let variance = count > 0 ? max(0.0, (sumSq / count) - mean * mean) : 0.0
        let lapMean = count > 0 ? lapSum / count : 0.0
        let lapVar = count > 0 ? max(0.0, (lapSumSq / count) - lapMean * lapMean) : 0.0

        return AntiSpoofFrameDiagnostics(
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            faceWidthPx: Int((visionBoundingBox.width * CGFloat(imageWidth)).rounded()),
            faceHeightPx: Int((visionBoundingBox.height * CGFloat(imageHeight)).rounded()),
            cropMeanGray: Float(mean),
            cropStdGray: Float(sqrt(variance)),
            cropLaplacianVar: Float(lapVar),
            portraitEffectEnabled: AVCaptureDevice.isPortraitEffectEnabled,
            centerStageEnabled: AVCaptureDevice.isCenterStageEnabled,
            studioLightEnabled: AVCaptureDevice.isStudioLightEnabled
        )
    }
}

// MARK: - Zero-Image Fail-Closed Audit Log

nonisolated struct AntiSpoofAuditEvent: Codable, Equatable, Sendable {
    let timestampISO8601: String
    let event: String
    let modelVersion: String?
    let detail: String
}

nonisolated enum AntiSpoofAuditLog {
    /// Appends a secret-free, zero-image JSONL audit event synchronously so fail-closed events
    /// are durably recorded even if the process exits immediately after rejecting unlock.
    static func record(
        event: String,
        modelVersion: String? = nil,
        detail: String,
        fileURL: URL = RecognizeMeSharedPaths.antiSpoofAuditLogFileURL
    ) {
        let entry = AntiSpoofAuditEvent(
            timestampISO8601: RecognizeMeDateFormatting.iso8601String(),
            event: event,
            modelVersion: modelVersion,
            detail: detail
        )
        RecognizeMeJSONLLogger.appendSync(entry, to: fileURL, sortedKeys: true)
    }
}

// MARK: - Typed Provider Errors

nonisolated enum AntiSpoofProviderError: Error, LocalizedError, Equatable, Sendable {
    case manifestMissingOrInvalid(String)
    case modelResourceMissing(String)
    case modelLoadFailed(String)
    case invalidModelContract(String)
    case invalidInputDimensions(expected: Int, actual: Int)
    case predictionFailed(String)
    case invalidOutputTensor(String)

    var errorDescription: String? {
        switch self {
        case .manifestMissingOrInvalid(let msg): return "AntiSpoof manifest error: \(msg)"
        case .modelResourceMissing(let msg): return "AntiSpoof model missing: \(msg)"
        case .modelLoadFailed(let msg): return "AntiSpoof model load failed: \(msg)"
        case .invalidModelContract(let msg): return "AntiSpoof model contract invalid: \(msg)"
        case .invalidInputDimensions(let exp, let act): return "AntiSpoof invalid input side \(act) (expected \(exp))"
        case .predictionFailed(let msg): return "AntiSpoof prediction failed: \(msg)"
        case .invalidOutputTensor(let msg): return "AntiSpoof invalid output tensor: \(msg)"
        }
    }
}

// MARK: - Native Swift CoreML 3-Port PAD Provider

nonisolated final class AntiSpoofCoreMLProvider: AntiSpoofingModelProvider, CoreMLPrewarmable, @unchecked Sendable {
    static let expectedEmbeddingDimension: Int = 256
    static let inputFeatureName: String = "facecrop"
    static let livenessScoreFeatureName: String = "liveness_score"
    static let embeddingFeatureName: String = "embedding"
    static let logCosineFeatureName: String = "log_cosine"

    let manifest: AntiSpoofModelManifest
    let modelIdentifier: String
    let modelVersion: String
    let deploymentThreshold: Float
    let inputSideLength: Int = AntiSpoofCropSpec.targetSize
    let auditLogURL: URL

    private let runner: GrayscaleCoreMLModelRunner

    var isAvailable: Bool { true }

    /// Loads `AntiSpoofLiveness.mlmodelc` (or compiles `.mlpackage`) and its paired `manifest.json`.
    /// Fails closed and writes a structured JSONL audit event on any missing resource, invalid
    /// manifest, contract mismatch, or CoreML load error.
    init(
        modelURL: URL? = nil,
        manifestURL: URL? = nil,
        bundle: Bundle = .main,
        computeUnits: MLComputeUnits = .all,
        auditLogURL: URL = RecognizeMeSharedPaths.antiSpoofAuditLogFileURL
    ) throws {
        self.auditLogURL = auditLogURL

        // 1. Load & validate bundled manifest.json (source of truth for version & threshold τ).
        let loadedManifest: AntiSpoofModelManifest
        do {
            if let explicitManifest = manifestURL {
                loadedManifest = try AntiSpoofModelManifest.load(fromFileURL: explicitManifest)
            } else if let fromBundle = AntiSpoofModelManifest.load(from: bundle) {
                loadedManifest = fromBundle
            } else {
                throw AntiSpoofProviderError.manifestMissingOrInvalid("manifest.json not found in bundle.")
            }
        } catch let err as AntiSpoofProviderError {
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        } catch {
            let err = AntiSpoofProviderError.manifestMissingOrInvalid(error.localizedDescription)
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        }

        let tau = loadedManifest.deploymentThreshold.threshold
        guard tau == AntiSpoofModelManifest.defaultDeploymentThreshold,
              loadedManifest.deploymentThreshold.port == Self.logCosineFeatureName else {
            let err = AntiSpoofProviderError.manifestMissingOrInvalid(
                "Expected log_cosine at the calibrated deployment threshold in manifest.json."
            )
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                modelVersion: loadedManifest.modelVersion,
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        }

        self.manifest = loadedManifest
        self.modelVersion = loadedManifest.modelVersion
        self.deploymentThreshold = tau
        self.modelIdentifier = "coreml.\(loadedManifest.modelName.lowercased())_v\(loadedManifest.modelVersion)"

        // 2. Locate compiled `.mlmodelc` (or `.mlpackage` fallback for standalone test harnesses).
        let resolvedURL: URL
        if let explicitModel = modelURL {
            resolvedURL = explicitModel
        } else if let compiled =
            bundle.url(forResource: "AntiSpoofLiveness", withExtension: "mlmodelc")
            ?? bundle.url(forResource: "AntiSpoofLiveness", withExtension: "mlmodelc", subdirectory: "Models") {
            resolvedURL = compiled
        } else if let pkg =
            bundle.url(forResource: "AntiSpoofLiveness", withExtension: "mlpackage")
            ?? bundle.url(forResource: "AntiSpoofLiveness", withExtension: "mlpackage", subdirectory: "Models") {
            resolvedURL = pkg
        } else {
            let err = AntiSpoofProviderError.modelResourceMissing(
                "AntiSpoofLiveness.mlmodelc / .mlpackage not found in bundle."
            )
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                modelVersion: loadedManifest.modelVersion,
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        }

        // 3. Load CoreML model with `.all` compute units (ANE + GPU + CPU on Apple Silicon; GPU + CPU on Intel).
        let loadedModel: MLModel
        do {
            loadedModel = try GrayscaleCoreMLModelRunner.loadModel(at: resolvedURL, computeUnits: computeUnits)
        } catch {
            let err = AntiSpoofProviderError.modelLoadFailed(error.localizedDescription)
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                modelVersion: loadedManifest.modelVersion,
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        }

        // 4. Verify 1-input / 3-port Duo-aligned output contract.
        let inputs = loadedModel.modelDescription.inputDescriptionsByName
        let outputs = loadedModel.modelDescription.outputDescriptionsByName
        guard inputs[Self.inputFeatureName] != nil,
              outputs[Self.livenessScoreFeatureName] != nil,
              outputs[Self.embeddingFeatureName] != nil,
              outputs[Self.logCosineFeatureName] != nil else {
            let err = AntiSpoofProviderError.invalidModelContract(
                "Expected input '\(Self.inputFeatureName)' and 3 outputs '\(Self.livenessScoreFeatureName)', '\(Self.embeddingFeatureName)', '\(Self.logCosineFeatureName)'."
            )
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                modelVersion: loadedManifest.modelVersion,
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        }

        do {
            self.runner = try GrayscaleCoreMLModelRunner(
                model: loadedModel,
                inputFeatureName: Self.inputFeatureName,
                inputSideLength: inputSideLength
            )
        } catch {
            let err = AntiSpoofProviderError.modelLoadFailed(
                "Reusable MLMultiArray allocation failed: \(error.localizedDescription)"
            )
            AntiSpoofAuditLog.record(
                event: "pad_model_load_failed",
                modelVersion: loadedManifest.modelVersion,
                detail: err.localizedDescription,
                fileURL: auditLogURL
            )
            throw err
        }
    }

    /// Warms the underlying Core ML execution plan directly without running `evaluateLiveness`
    /// or writing PAD audit log records.
    @discardableResult
    func prewarm() throws -> Double {
        try runner.warmUp()
    }

    func evaluateLiveness(
        grayscaleCrop384: GrayscaleFaceCrop,
        landmarks: FivePointFaceLandmarks?
    ) throws -> AntiSpoofModelOutput {
        _ = landmarks
        guard grayscaleCrop384.sideLength == inputSideLength else {
            throw AntiSpoofProviderError.invalidInputDimensions(
                expected: inputSideLength,
                actual: grayscaleCrop384.sideLength
            )
        }

        // Raw [0, 255] grayscale values written directly as Float32; MIL graph performs `/255` ONLY.
        let output: MLFeatureProvider
        do {
            output = try runner.predict(grayscalePixels: grayscaleCrop384.pixels)
        } catch {
            throw AntiSpoofProviderError.predictionFailed(error.localizedDescription)
        }

        guard let scoreArray = output.featureValue(for: Self.livenessScoreFeatureName)?.multiArrayValue,
              let rawScore = CoreMLMultiArrayBuffer.readScalarFloat(scoreArray),
              rawScore.isFinite else {
            throw AntiSpoofProviderError.invalidOutputTensor("Invalid or non-finite '\(Self.livenessScoreFeatureName)'.")
        }

        guard let embArray = output.featureValue(for: Self.embeddingFeatureName)?.multiArrayValue else {
            throw AntiSpoofProviderError.invalidOutputTensor("Missing output tensor '\(Self.embeddingFeatureName)'.")
        }
        let embedding = CoreMLMultiArrayBuffer.readFloatArray(embArray)
        guard embedding.count == Self.expectedEmbeddingDimension,
              embedding.allSatisfy(\.isFinite) else {
            throw AntiSpoofProviderError.invalidOutputTensor(
                "Invalid '\(Self.embeddingFeatureName)' count=\(embedding.count) (expected \(Self.expectedEmbeddingDimension))."
            )
        }

        guard let probArray = output.featureValue(for: Self.logCosineFeatureName)?.multiArrayValue,
              let logCosine = CoreMLMultiArrayBuffer.readScalarFloat(probArray),
              logCosine.isFinite,
              logCosine >= 0.0,
              logCosine <= 1.0 else {
            throw AntiSpoofProviderError.invalidOutputTensor("Invalid or out-of-range '\(Self.logCosineFeatureName)'.")
        }

        return AntiSpoofModelOutput(
            livenessScore: rawScore,
            logCosine: logCosine,
            embedding256: embedding
        )
    }
}
