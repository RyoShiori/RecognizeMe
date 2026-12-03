// SPDX-License-Identifier: GPL-3.0-only
//
//  FacePrintTypes.swift
//  RecognizeMe
//
//  Model-layer FacePrint I/O contracts:
//    - Input:  single-channel grayscale uint8 square crop (`[1, 1, S, S]`, e.g. 112x112 or 256x256)
//    - Output: 512-dim L2-normalized `embedding: [Float]` + scalar `confidence: Float`
//

import Accelerate
import CoreGraphics
import CoreML
import Foundation
import Synchronization

/// Single-channel 8-bit grayscale square image (`[1, 1, side, side]`) aligned for FacePrint inference.
nonisolated struct GrayscaleFaceCrop: Sendable {
    let sideLength: Int
    /// Row-major `sideLength * sideLength` uint8 luminance pixels (`0...255`).
    let pixels: [UInt8]
    /// Whether the crop was produced via 5-point landmark similarity alignment (vs bounding-box fallback).
    let usedFivePointAlignment: Bool

    init(sideLength: Int, pixels: [UInt8], usedFivePointAlignment: Bool) {
        precondition(sideLength > 0 && pixels.count == sideLength * sideLength)
        self.sideLength = sideLength
        self.pixels = pixels
        self.usedFivePointAlignment = usedFivePointAlignment
    }
}

/// FacePrint inference output (`faceprint [1,512]` L2-norm + `confidence [1,1]`).
nonisolated struct FacePrintOutput: Equatable, Sendable {
    static let embeddingDimension = 512

    /// 512-dimensional L2-normalized feature vector (`||embedding||_2 == 1.0`, `eps = 1e-4`).
    let embedding: [Float]
    /// Raw model-emitted quality / feature-magnitude confidence scalar (NOT a calibrated probability).
    let confidence: Float
    /// Inference latency measured on the native Swift harness in milliseconds.
    let inferenceMilliseconds: Double
    /// Identifier of the active provider implementation.
    let providerID: String
}

/// Selectable FacePrint model backend implementations.
nonisolated enum FacePrintProviderKind: String, CaseIterable, Codable, Sendable {
    /// Open-source ArcFace-family CoreML implementation (`AdaFace IR-50` -> MLProgram fp16).
    case coreMLArcFace = "coreml_arcface_ir50"
}

nonisolated enum FacePrintProviderError: Error, Equatable, Sendable {
    case modelResourceMissing(String)
    case modelLoadFailed(String)
    case invalidInputDimensions(expected: Int, actual: Int)
    case predictionFailed(String)
    case invalidEmbeddingDimension(expected: Int, actual: Int)
}

/// Provider protocol implemented by FacePrint inference backends (e.g. `ArcFaceCoreMLProvider`).
nonisolated protocol FacePrintModelProvider: AnyObject, Sendable {
    var kind: FacePrintProviderKind { get }
    var providerIdentifier: String { get }
    /// Expected square side length (`112` for ArcFace IR-50).
    var inputSideLength: Int { get }
    /// Whether this provider is currently runnable on this host/configuration.
    var isAvailable: Bool { get }
    /// Runs native inference on a single-channel uint8 grayscale square crop.
    func extractFacePrint(from crop: GrayscaleFaceCrop) throws -> FacePrintOutput
}

/// Shared L2-normalization and cosine similarity vector math (pure Float32, Accelerate vDSP-accelerated).
nonisolated enum FacePrintVectorMath {
    static let l2NormEpsilon: Float = 1e-4

    /// Returns the L2-normalized copy of `vector` using `max(||v||_2, 1e-4)`.
    static func l2Normalize(_ vector: [Float]) -> (normalized: [Float], rawNorm: Float) {
        let count = vector.count
        guard count > 0 else { return ([], 0) }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(count))
        let norm = sqrtf(sumSq)
        var inv = 1.0 / max(norm, l2NormEpsilon)
        var out = [Float](repeating: 0, count: count)
        vDSP_vsmul(vector, 1, &inv, &out, 1, vDSP_Length(count))
        return (out, norm)
    }

    /// Computes cosine similarity between two equal-length L2-normalized vectors (`[-1, 1]`).
    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        precondition(a.count == b.count && !a.isEmpty)
        let n = vDSP_Length(a.count)
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, n)
        vDSP_svesq(a, 1, &normA, n)
        vDSP_svesq(b, 1, &normB, n)
        let denom = max(sqrtf(normA) * sqrtf(normB), l2NormEpsilon)
        return max(-1.0, min(1.0, dot / denom))
    }

    /// Fast dot-product similarity for two equal-length unit-normalized vectors (`||a|| == ||b|| == 1`).
    static func dotSimilarityUnit(_ a: [Float], _ b: [Float]) -> Float {
        precondition(a.count == b.count && !a.isEmpty)
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return max(-1.0, min(1.0, dot))
    }

    /// Computes `normalize(weightA * a + weightB * b)` using Accelerate `vDSP_vsmsma`.
    static func weightedBlendAndNormalize(
        _ a: [Float],
        weightA: Float,
        _ b: [Float],
        weightB: Float
    ) -> [Float] {
        precondition(a.count == b.count && !a.isEmpty)
        var wa = weightA
        var wb = weightB
        var blended = [Float](repeating: 0, count: a.count)
        vDSP_vsmsma(a, 1, &wa, b, 1, &wb, &blended, 1, vDSP_Length(a.count))
        return l2Normalize(blended).normalized
    }

    /// Aggregates multiple embeddings by element-wise mean followed by L2 normalization.
    static func meanAndNormalize(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first, !first.isEmpty else { return nil }
        let dim = first.count
        let n = vDSP_Length(dim)
        var acc = [Float](repeating: 0, count: dim)
        var validCount = 0
        for vec in vectors where vec.count == dim {
            vDSP_vadd(acc, 1, vec, 1, &acc, 1, n)
            validCount += 1
        }
        guard validCount > 0 else { return nil }
        var invCount = 1.0 / Float(validCount)
        vDSP_vsmul(acc, 1, &invCount, &acc, 1, n)
        return l2Normalize(acc).normalized
    }
}

/// Shared SIMD-accelerated `MLMultiArray` uint8 grayscale input writer and Float32/Float16/Double reader
/// used by both `ArcFaceCoreMLProvider` and `AntiSpoofCoreMLProvider`.
nonisolated enum CoreMLMultiArrayBuffer {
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

    static func fillGrayscaleInputArray(
        _ array: MLMultiArray,
        dataType: MLMultiArrayDataType,
        pixels: [UInt8],
        sideLength: Int,
        rowStride: Int,
        colStride: Int
    ) {
        let isContiguous = (colStride == 1 && rowStride == sideLength)
        let pixelCount = sideLength * sideLength

        array.withUnsafeMutableBytes { rawBuf, _ in
            guard let basePtr = rawBuf.baseAddress else { return }
            switch dataType {
            case .float32:
                let dst = basePtr.assumingMemoryBound(to: Float.self)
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
                let dst = basePtr.assumingMemoryBound(to: UInt16.self)
                uint8ToFloat16Bits.withUnsafeBufferPointer { lut in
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
                let dst = basePtr.assumingMemoryBound(to: Int32.self)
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
                let dst = basePtr.assumingMemoryBound(to: Float.self)
                for i in 0..<pixelCount {
                    dst[i] = Float(pixels[i])
                }
            }
        }
    }

    /// Zero-allocation fast path reading the first scalar element of a `[1]` / `[1, 1]` `MLMultiArray`.
    static func readScalarFloat(_ array: MLMultiArray) -> Float? {
        guard array.count > 0 else { return nil }
        switch array.dataType {
        case .float32:
            return array.withUnsafeBytes { rawBuf -> Float? in
                guard rawBuf.count >= MemoryLayout<Float>.size else { return nil }
                return rawBuf.load(as: Float.self)
            }
        case .float16:
            return array.withUnsafeBytes { rawBuf -> Float? in
                guard rawBuf.count >= MemoryLayout<UInt16>.size else { return nil }
                var half = rawBuf.load(as: UInt16.self)
                var out: Float = 0
                let err: vImage_Error = withUnsafeMutablePointer(to: &half) { srcPtr in
                    withUnsafeMutablePointer(to: &out) { dstPtr in
                        var srcBuf = vImage_Buffer(data: srcPtr, height: 1, width: 1, rowBytes: MemoryLayout<UInt16>.stride)
                        var dstBuf = vImage_Buffer(data: dstPtr, height: 1, width: 1, rowBytes: MemoryLayout<Float>.stride)
                        return vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                    }
                }
                return err == kvImageNoError ? out : array[0].floatValue
            }
        case .double:
            return array.withUnsafeBytes { rawBuf -> Float? in
                guard rawBuf.count >= MemoryLayout<Double>.size else { return nil }
                return Float(rawBuf.load(as: Double.self))
            }
        default:
            return array[0].floatValue
        }
    }

    static func readFloatArray(_ array: MLMultiArray) -> [Float] {
        let count = array.count
        var result = [Float](repeating: 0, count: count)
        guard count > 0 else { return result }

        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let isContiguous: Bool = {
            guard shape.count == strides.count else { return false }
            var expectedStride = 1
            for d in stride(from: shape.count - 1, through: 0, by: -1) {
                let dim = shape[d]
                guard dim > 0 else { return false }
                if dim > 1 {
                    if strides[d] != expectedStride { return false }
                    expectedStride *= dim
                }
            }
            return true
        }()

        @inline(__always)
        func elementOffset(_ linearIndex: Int) -> Int {
            if isContiguous { return linearIndex }
            var rem = linearIndex
            var offset = 0
            for d in stride(from: shape.count - 1, through: 0, by: -1) {
                let dim = max(1, shape[d])
                let coord = rem % dim
                rem /= dim
                offset += coord * strides[d]
            }
            return offset
        }

        switch array.dataType {
        case .float32:
            array.withUnsafeBytes { rawBuf in
                let src = rawBuf.bindMemory(to: Float.self)
                if isContiguous && src.count >= count, let srcBase = src.baseAddress {
                    result.withUnsafeMutableBufferPointer { dst in
                        if let dstBase = dst.baseAddress {
                            memcpy(dstBase, srcBase, count * MemoryLayout<Float>.stride)
                        }
                    }
                } else {
                    for i in 0..<count {
                        let off = elementOffset(i)
                        if off >= 0 && off < src.count { result[i] = src[off] }
                    }
                }
            }
        case .float16:
            var convertedOK = false
            array.withUnsafeBytes { rawBuf in
                let src = rawBuf.bindMemory(to: UInt16.self)
                guard let srcBase = src.baseAddress else { return }
                if isContiguous && src.count >= count {
                    let err = result.withUnsafeMutableBufferPointer { dst -> vImage_Error in
                        var srcBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: srcBase),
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
                    convertedOK = (err == kvImageNoError)
                } else {
                    var packed = [UInt16](repeating: 0, count: count)
                    for i in 0..<count {
                        let off = elementOffset(i)
                        if off >= 0 && off < src.count { packed[i] = src[off] }
                    }
                    let err = packed.withUnsafeMutableBufferPointer { pSrc -> vImage_Error in
                        result.withUnsafeMutableBufferPointer { dst -> vImage_Error in
                            var srcBuf = vImage_Buffer(
                                data: pSrc.baseAddress,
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
                    }
                    convertedOK = (err == kvImageNoError)
                }
            }
            if !convertedOK {
                for i in 0..<count { result[i] = array[elementOffset(i)].floatValue }
            }
        case .double:
            array.withUnsafeBytes { rawBuf in
                let src = rawBuf.bindMemory(to: Double.self)
                if isContiguous && src.count >= count {
                    for i in 0..<count { result[i] = Float(src[i]) }
                } else {
                    for i in 0..<count {
                        let off = elementOffset(i)
                        if off >= 0 && off < src.count { result[i] = Float(src[off]) }
                    }
                }
            }
        default:
            for i in 0..<count { result[i] = array[elementOffset(i)].floatValue }
        }
        return result
    }
}

/// Shared thread-safe CoreML model loader & reusable `[1, 1, side, side]` grayscale input runner
/// shared by `ArcFaceCoreMLProvider` and `AntiSpoofCoreMLProvider`.
nonisolated final class GrayscaleCoreMLModelRunner: @unchecked Sendable {
    private struct InferenceBuffers: @unchecked Sendable {
        let inputArray: MLMultiArray
        let featureProvider: MLDictionaryFeatureProvider
    }

    private struct FeatureProviderBox: @unchecked Sendable {
        let value: MLFeatureProvider
    }

    let model: MLModel
    let inputFeatureName: String
    let inputSideLength: Int
    let expectedInputDataType: MLMultiArrayDataType
    private let buffers: Mutex<InferenceBuffers>
    private let inputRowStride: Int
    private let inputColStride: Int

    static func loadModel(at url: URL, computeUnits: MLComputeUnits) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        let finalURL: URL
        if url.pathExtension == "mlpackage" || url.pathExtension == "mlmodel" {
            finalURL = try MLModel.compileModel(at: url)
        } else {
            finalURL = url
        }
        return try MLModel(contentsOf: finalURL, configuration: config)
    }

    init(
        model: MLModel,
        inputFeatureName: String,
        inputSideLength: Int
    ) throws {
        self.model = model
        self.inputFeatureName = inputFeatureName
        self.inputSideLength = inputSideLength

        let inputDesc = model.modelDescription.inputDescriptionsByName[inputFeatureName]
        let dataType = inputDesc?.multiArrayConstraint?.dataType ?? .float32
        self.expectedInputDataType = dataType

        let shape: [NSNumber] = [1, 1, NSNumber(value: inputSideLength), NSNumber(value: inputSideLength)]
        let arr = try MLMultiArray(shape: shape, dataType: dataType)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            inputFeatureName: MLFeatureValue(multiArray: arr),
        ])
        self.buffers = Mutex(InferenceBuffers(inputArray: arr, featureProvider: provider))
        let strides = arr.strides.map(\.intValue)
        self.inputRowStride = strides.count >= 4 ? strides[2] : inputSideLength
        self.inputColStride = strides.count >= 4 ? strides[3] : 1
    }

    func predict(grayscalePixels: [UInt8]) throws -> MLFeatureProvider {
        try buffers.withLock { buf -> FeatureProviderBox in
            CoreMLMultiArrayBuffer.fillGrayscaleInputArray(
                buf.inputArray,
                dataType: expectedInputDataType,
                pixels: grayscalePixels,
                sideLength: inputSideLength,
                rowStride: inputRowStride,
                colStride: inputColStride
            )
            return FeatureProviderBox(value: try model.prediction(from: buf.featureProvider))
        }.value
    }
}
