// SPDX-License-Identifier: GPL-3.0-only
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

    private static func fillInputArray(
        _ array: MLMultiArray,
        dataType: MLMultiArrayDataType,
        pixels: [UInt8],
        sideLength: Int,
        rowStride: Int,
        colStride: Int
    ) {
        CoreMLMultiArrayBuffer.fillGrayscaleInputArray(
            array,
            dataType: dataType,
            pixels: pixels,
            sideLength: sideLength,
            rowStride: rowStride,
            colStride: colStride
        )
    }

    static func readFloatArray(_ array: MLMultiArray) -> [Float] {
        CoreMLMultiArrayBuffer.readFloatArray(array)
    }
}
