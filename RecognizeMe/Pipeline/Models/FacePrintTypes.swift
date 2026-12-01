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
import Foundation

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
