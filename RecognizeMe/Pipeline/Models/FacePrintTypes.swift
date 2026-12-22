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
import Metal
import QuartzCore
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
    /// Runs native inference over a batch of grayscale crops (defaults to sequential `extractFacePrint`).
    func extractFacePrints(from crops: [GrayscaleFaceCrop]) throws -> [FacePrintOutput]
}

extension FacePrintModelProvider {
    nonisolated func extractFacePrints(from crops: [GrayscaleFaceCrop]) throws -> [FacePrintOutput] {
        try crops.map { try extractFacePrint(from: $0) }
    }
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
    static func fillGrayscaleInputArray(_ array: MLMultiArray, pixels: [UInt8], sideLength: Int) throws {
        guard array.count == pixels.count, pixels.count == sideLength * sideLength else {
            throw FacePrintProviderError.predictionFailed("Grayscale input does not match the tensor size.")
        }
        try array.withUnsafeMutableBytes { bytes, strides in
            guard strides.count == 4 else {
                throw FacePrintProviderError.predictionFailed("Expected a rank-four grayscale tensor.")
            }
            let rowStride = strides[2]
            let colStride = strides[3]
            let contiguous = colStride == 1 && rowStride == sideLength

            func write<T>(_ type: T.Type, converting: (UInt8) -> T) {
                let dst = bytes.bindMemory(to: type)
                if contiguous {
                    for i in pixels.indices { dst[i] = converting(pixels[i]) }
                } else {
                    for y in 0..<sideLength {
                        for x in 0..<sideLength {
                            dst[y * rowStride + x * colStride] = converting(pixels[y * sideLength + x])
                        }
                    }
                }
            }

            switch array.dataType {
            case .float32:
                let dst = bytes.bindMemory(to: Float.self)
                pixels.withUnsafeBufferPointer { src in
                    guard let input = src.baseAddress, let output = dst.baseAddress else { return }
                    if contiguous {
                        vDSP_vfltu8(input, 1, output, 1, vDSP_Length(pixels.count))
                    } else {
                        for y in 0..<sideLength {
                            vDSP_vfltu8(input + y * sideLength, 1, output + y * rowStride,
                                        vDSP_Stride(colStride), vDSP_Length(sideLength))
                        }
                    }
                }
            case .float16: write(UInt16.self, converting: { HalfPrecision.uint8ToHalfBits[Int($0)] })
            case .int32: write(Int32.self, converting: Int32.init)
            case .double: write(Double.self, converting: Double.init)
            default: throw FacePrintProviderError.predictionFailed("Unsupported grayscale input type.")
            }
        }
    }

    static func readScalarFloat(_ array: MLMultiArray) -> Float? {
        array.count > 0 ? array[0].floatValue : nil
    }

    static func readFloatArray(_ array: MLMultiArray) -> [Float] {
        let count = array.count
        guard count > 0 else { return [] }
        if array.shape.last?.intValue == count && array.strides.last?.intValue == 1 {
            switch array.dataType {
            case .float32:
                return array.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(count)) }
            case .float16:
                return array.withUnsafeBytes { bytes in
                    let halves = bytes.bindMemory(to: UInt16.self)
                    let source = UnsafeBufferPointer(start: halves.baseAddress, count: count)
                    return Array(unsafeUninitializedCapacity: count) { output, initialized in
                        HalfPrecision.decode(source, into: output)
                        initialized = count
                    }
                }
            default: break
            }
        }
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

        func unpack<T>(_ type: T.Type, converting: (T) -> Float) -> [Float] {
            array.withUnsafeBytes { bytes in
                let source = bytes.bindMemory(to: type)
                if isContiguous { return source.prefix(count).map(converting) }
                return (0..<count).map { converting(source[elementOffset($0)]) }
            }
        }

        switch array.dataType {
        case .float32: return unpack(Float.self) { $0 }
        case .float16: return unpack(UInt16.self, converting: HalfPrecision.float(fromHalfBits:))
        case .double: return unpack(Double.self, converting: Float.init)
        case .int32: return unpack(Int32.self, converting: Float.init)
        default: return MLShapedArray<Float>(converting: array).scalars
        }
    }
}

/// Opt-in warmup contract for Core ML providers so lock-onset preload and background
/// compute-cache warmup can initialize backend execution plans without recording audit events.
nonisolated protocol CoreMLPrewarmable: AnyObject, Sendable {
    @discardableResult
    func prewarm() throws -> Double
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

    private struct FeatureProviderBatchBox: @unchecked Sendable {
        let values: [MLFeatureProvider]
    }

    let model: MLModel
    let inputSideLength: Int
    private let inputFeatureName: String
    private let inputDataType: MLMultiArrayDataType
    private let buffers: Mutex<InferenceBuffers>

    static func loadModel(at url: URL, computeUnits: MLComputeUnits) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        if let preferredMetalDevice = HostPlatform.preferredCoreMLMetalDevice() {
            config.preferredMetalDevice = preferredMetalDevice
        }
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
        self.inputSideLength = inputSideLength
        self.inputFeatureName = inputFeatureName

        let inputDesc = model.modelDescription.inputDescriptionsByName[inputFeatureName]
        let dataType = inputDesc?.multiArrayConstraint?.dataType ?? .float32
        self.inputDataType = dataType

        let shape: [NSNumber] = [1, 1, NSNumber(value: inputSideLength), NSNumber(value: inputSideLength)]
        let arr = try MLMultiArray(shape: shape, dataType: dataType)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            inputFeatureName: MLFeatureValue(multiArray: arr),
        ])
        self.buffers = Mutex(InferenceBuffers(inputArray: arr, featureProvider: provider))
    }

    func predict(grayscalePixels: [UInt8]) throws -> MLFeatureProvider {
        try buffers.withLock { buf -> FeatureProviderBox in
            try CoreMLMultiArrayBuffer.fillGrayscaleInputArray(buf.inputArray, pixels: grayscalePixels, sideLength: inputSideLength)
            return FeatureProviderBox(value: try model.prediction(from: buf.featureProvider))
        }.value
    }

    /// Runs a throwaway zero-frame prediction to initialize backend execution plans and OS
    /// Core ML / Metal shader caches before live authentication frames arrive.
    @discardableResult
    func warmUp() throws -> Double {
        let start = CACurrentMediaTime()
        _ = try predict(grayscalePixels: [UInt8](repeating: 0, count: inputSideLength * inputSideLength))
        return (CACurrentMediaTime() - start) * 1000.0
    }

    /// Executes a batch of `[1, 1, side, side]` crops via CoreML `predictions(fromBatch:)` for
    /// bit-identical outputs with pipelined ANE/GPU dispatch (~1.8x faster for 25-crop enrollment).
    func predictBatch(grayscalePixelBatches: [[UInt8]]) throws -> [MLFeatureProvider] {
        guard !grayscalePixelBatches.isEmpty else { return [] }
        if grayscalePixelBatches.count == 1 {
            return [try predict(grayscalePixels: grayscalePixelBatches[0])]
        }
        let shape: [NSNumber] = [1, 1, NSNumber(value: inputSideLength), NSNumber(value: inputSideLength)]
        var providers: [MLFeatureProvider] = []
        providers.reserveCapacity(grayscalePixelBatches.count)
        for pixels in grayscalePixelBatches {
            let arr = try MLMultiArray(shape: shape, dataType: inputDataType)
            try CoreMLMultiArrayBuffer.fillGrayscaleInputArray(arr, pixels: pixels, sideLength: inputSideLength)
            providers.append(try MLDictionaryFeatureProvider(dictionary: [
                inputFeatureName: MLFeatureValue(multiArray: arr),
            ]))
        }
        let batchInput = MLArrayBatchProvider(array: providers)
        return try buffers.withLock { _ -> FeatureProviderBatchBox in
            let batchOut = try model.predictions(fromBatch: batchInput)
            var results: [MLFeatureProvider] = []
            results.reserveCapacity(batchOut.count)
            for idx in 0..<batchOut.count {
                results.append(batchOut.features(at: idx))
            }
            return FeatureProviderBatchBox(values: results)
        }.values
    }
}
