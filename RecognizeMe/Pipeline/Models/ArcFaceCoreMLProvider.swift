//
//  ArcFaceCoreMLProvider.swift
//  RecognizeMe
//
//  Default production FacePrint provider: native Swift CoreML harness (`MLModel`, `.all` compute
//  units -> Apple Silicon ANE + GPU + CPU) executing open-source ArcFace-family `AdaFace IR-50`
//  converted to MLProgram fp16 (`FacePrintArcFace.mlmodelc`).
//
//  FacePrint I/O contract:
//    - Input:  `facecrop`: uint8 `[1, 1, 112, 112]` (single-channel grayscale square; tiled 1->3
//              and normalized `(x/255 - 0.5)/0.5` inside the CoreML graph)
//    - Output: `faceprint`: fp16/fp32 `[1, 512]` L2-normalized embedding
//              `confidence`: fp16/fp32 `[1, 1]` raw feature-magnitude quality score
//
//  IMPORTANT: Always executes via native Swift `MLModel` (never Python `coremltools`) so macOS
//  ANE compilation caches and hardware dispatch behave identically to production runtime.
//

import Accelerate
import CoreML
import Foundation
import QuartzCore

nonisolated final class ArcFaceCoreMLProvider: FacePrintModelProvider, @unchecked Sendable {
    let kind: FacePrintProviderKind = .coreMLArcFace
    let providerIdentifier: String = "coreml.adaface_ir50_webface4m_fp16"
    let inputSideLength: Int = 112

    private let model: MLModel
    private let inputFeatureName: String
    private let embeddingFeatureName: String
    private let confidenceFeatureName: String
    private let expectedInputDataType: MLMultiArrayDataType
    private let predictLock = NSLock()
    private let reusableInputArray: MLMultiArray
    private let reusableFeatureProvider: MLDictionaryFeatureProvider
    private let inputRowStride: Int
    private let inputColStride: Int

    var isAvailable: Bool { true }

    /// Loads the compiled CoreML model (`FacePrintArcFace.mlmodelc` or `.mlpackage`) using
    /// `.all` compute units so Apple Silicon ANE acceleration is enabled natively.
    init(
        modelURL: URL? = nil,
        bundle: Bundle = .main,
        computeUnits: MLComputeUnits = .all,
        inputFeatureName: String = "facecrop",
        embeddingFeatureName: String = "faceprint",
        confidenceFeatureName: String = "confidence"
    ) throws {
        let resolvedURL: URL
        if let explicit = modelURL {
            resolvedURL = explicit
        } else if let compiled = bundle.url(forResource: "FacePrintArcFace", withExtension: "mlmodelc", subdirectory: "Models")
                    ?? bundle.url(forResource: "FacePrintArcFace", withExtension: "mlmodelc") {
            resolvedURL = compiled
        } else if let pkg = bundle.url(forResource: "FacePrintArcFace", withExtension: "mlpackage", subdirectory: "Models")
                    ?? bundle.url(forResource: "FacePrintArcFace", withExtension: "mlpackage") {
            resolvedURL = try MLModel.compileModel(at: pkg)
        } else {
            throw FacePrintProviderError.modelResourceMissing("FacePrintArcFace.mlmodelc / .mlpackage not found in bundle.")
        }

        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        do {
            let finalURL: URL
            if resolvedURL.pathExtension == "mlpackage" || resolvedURL.pathExtension == "mlmodel" {
                finalURL = try MLModel.compileModel(at: resolvedURL)
            } else {
                finalURL = resolvedURL
            }
            self.model = try MLModel(contentsOf: finalURL, configuration: config)
        } catch {
            throw FacePrintProviderError.modelLoadFailed("\(error.localizedDescription)")
        }

        self.inputFeatureName = inputFeatureName
        self.embeddingFeatureName = embeddingFeatureName
        self.confidenceFeatureName = confidenceFeatureName

        let inputDesc = self.model.modelDescription.inputDescriptionsByName[inputFeatureName]
        let dataType = inputDesc?.multiArrayConstraint?.dataType ?? .float32
        self.expectedInputDataType = dataType

        let shape: [NSNumber] = [1, 1, NSNumber(value: inputSideLength), NSNumber(value: inputSideLength)]
        do {
            let arr = try MLMultiArray(shape: shape, dataType: dataType)
            self.reusableInputArray = arr
            self.reusableFeatureProvider = try MLDictionaryFeatureProvider(dictionary: [
                inputFeatureName: MLFeatureValue(multiArray: arr),
            ])
            let strides = arr.strides.map(\.intValue)
            self.inputRowStride = strides.count >= 4 ? strides[2] : inputSideLength
            self.inputColStride = strides.count >= 4 ? strides[3] : 1
        } catch {
            throw FacePrintProviderError.modelLoadFailed("Reusable MLMultiArray allocation failed: \(error.localizedDescription)")
        }
    }

    func extractFacePrint(from crop: GrayscaleFaceCrop) throws -> FacePrintOutput {
        guard crop.sideLength == inputSideLength else {
            throw FacePrintProviderError.invalidInputDimensions(
                expected: inputSideLength,
                actual: crop.sideLength
            )
        }

        let startTime = CACurrentMediaTime()

        let output: MLFeatureProvider = try predictLock.withLock {
            Self.fillInputArray(
                reusableInputArray,
                dataType: expectedInputDataType,
                pixels: crop.pixels,
                sideLength: inputSideLength,
                rowStride: inputRowStride,
                colStride: inputColStride
            )
            do {
                return try model.prediction(from: reusableFeatureProvider)
            } catch {
                throw FacePrintProviderError.predictionFailed("CoreML prediction failed: \(error.localizedDescription)")
            }
        }

        guard let embArray = output.featureValue(for: embeddingFeatureName)?.multiArrayValue else {
            throw FacePrintProviderError.predictionFailed("Missing output tensor '\(embeddingFeatureName)'.")
        }

        let rawEmbedding = Self.readFloatArray(embArray)
        guard rawEmbedding.count == FacePrintOutput.embeddingDimension else {
            throw FacePrintProviderError.invalidEmbeddingDimension(
                expected: FacePrintOutput.embeddingDimension,
                actual: rawEmbedding.count
            )
        }

        // Guarantee strict L2 normalization (`||v||_2 == 1.0`, `eps = 1e-4`).
        let (normalizedEmbedding, rawNorm) = FacePrintVectorMath.l2Normalize(rawEmbedding)

        let confidence: Float
        if let confArray = output.featureValue(for: confidenceFeatureName)?.multiArrayValue,
           let firstConf = Self.readFloatArray(confArray).first,
           firstConf.isFinite {
            confidence = firstConf
        } else {
            confidence = rawNorm
        }

        let elapsedMs = (CACurrentMediaTime() - startTime) * 1000.0
        return FacePrintOutput(
            embedding: normalizedEmbedding,
            confidence: confidence,
            inferenceMilliseconds: elapsedMs,
            providerID: providerIdentifier
        )
    }

    private static let uint8ToFloat16Bits: [UInt16] = {
        var floats = (0..<256).map(Float.init)
        var halfs = [UInt16](repeating: 0, count: 256)
        floats.withUnsafeMutableBufferPointer { srcPtr in
            halfs.withUnsafeMutableBufferPointer { dstPtr in
                var srcBuf = vImage_Buffer(
                    data: srcPtr.baseAddress,
                    height: 1,
                    width: 256,
                    rowBytes: 256 * MemoryLayout<Float>.stride
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr.baseAddress,
                    height: 1,
                    width: 256,
                    rowBytes: 256 * MemoryLayout<UInt16>.stride
                )
                _ = vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
            }
        }
        return halfs
    }()

    private static func fillInputArray(
        _ array: MLMultiArray,
        dataType: MLMultiArrayDataType,
        pixels: [UInt8],
        sideLength: Int,
        rowStride: Int,
        colStride: Int
    ) {
        let isContiguous = (colStride == 1 && rowStride == sideLength)
        let pixelCount = sideLength * sideLength

        switch dataType {
        case .float32:
            let dst = array.dataPointer.assumingMemoryBound(to: Float.self)
            if isContiguous {
                pixels.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    vDSP_vfltu8(base, 1, dst, 1, vDSP_Length(pixelCount))
                }
            } else {
                pixels.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    for y in 0..<sideLength {
                        let srcRow = base.advanced(by: y * sideLength)
                        let dstRow = dst.advanced(by: y * rowStride)
                        vDSP_vfltu8(srcRow, 1, dstRow, vDSP_Stride(colStride), vDSP_Length(sideLength))
                    }
                }
            }
        case .float16:
            let dst = array.dataPointer.assumingMemoryBound(to: UInt16.self)
            Self.uint8ToFloat16Bits.withUnsafeBufferPointer { lut in
                guard let lutBase = lut.baseAddress, lut.count == 256 else { return }
                if isContiguous {
                    for i in 0..<pixelCount {
                        dst[i] = lutBase[Int(pixels[i])]
                    }
                } else {
                    for y in 0..<sideLength {
                        let srcOff = y * sideLength
                        let dstOff = y * rowStride
                        for x in 0..<sideLength {
                            dst[dstOff + x * colStride] = lutBase[Int(pixels[srcOff + x])]
                        }
                    }
                }
            }
        case .int32:
            let dst = array.dataPointer.assumingMemoryBound(to: Int32.self)
            if isContiguous {
                for i in 0..<pixelCount {
                    dst[i] = Int32(pixels[i])
                }
            } else {
                for y in 0..<sideLength {
                    let srcOff = y * sideLength
                    let dstOff = y * rowStride
                    for x in 0..<sideLength {
                        dst[dstOff + x * colStride] = Int32(pixels[srcOff + x])
                    }
                }
            }
        default:
            let dst = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<pixelCount {
                dst[i] = Float(pixels[i])
            }
        }
    }

    private static func readFloatArray(_ array: MLMultiArray) -> [Float] {
        let count = array.count
        var result = [Float](repeating: 0, count: count)
        guard count > 0 else { return result }
        switch array.dataType {
        case .float32:
            let src = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { result[i] = src[i] }
        case .float16:
            let err: vImage_Error = result.withUnsafeMutableBufferPointer { dst in
                var srcBuf = vImage_Buffer(
                    data: array.dataPointer,
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.stride
                )
                var dstBuf = vImage_Buffer(
                    data: dst.baseAddress,
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.stride
                )
                return vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
            }
            if err != kvImageNoError {
                for i in 0..<count { result[i] = array[i].floatValue }
            }
        case .double:
            let src = array.dataPointer.assumingMemoryBound(to: Double.self)
            for i in 0..<count { result[i] = Float(src[i]) }
        default:
            for i in 0..<count { result[i] = array[i].floatValue }
        }
        return result
    }
}
