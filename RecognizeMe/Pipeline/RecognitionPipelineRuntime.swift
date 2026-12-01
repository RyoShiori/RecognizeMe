//
//  RecognitionPipelineRuntime.swift
//  RecognizeMe
//
//  Top-level runtime coordinator wiring the Face Capture Engine (`FaceCaptureEngine`) to the
//  Dual-Verdict Recognition Pipeline:
//    - Owns the isolated `UnlockAdjudicator` (encrypted `TemplateVault` + Keychain `EscrowSecretVault`
//      + private self-calibrated `ProbabilityCalibrator`)
//    - Lazily loads `ArcFaceCoreMLProvider` (CoreML fp16 on Apple Silicon ANE)
//    - Produces `EnrollmentSession` (`FaceEnrollmentSampleConsumer` bridging directly
//      to `FaceCaptureEngine` so in-memory enrollment crops are discarded upon template creation)
//      and `AuthenticationSession` (full Dual-Verdict unlock resolution).
//
//  Lazy initialization: creating `RecognitionPipelineRuntime` does NOT spin up the camera or load
//  CoreML weights until an enrollment or authentication session actually needs them (preserving
//  Page 1 zero-camera / instant launch).
//

import CoreML
import Foundation

nonisolated final class RecognitionPipelineRuntime: @unchecked Sendable {
    let adjudicator: UnlockAdjudicator
    private let lock = NSLock()
    private var cachedProvider: (any FacePrintModelProvider)?
    private let bundle: Bundle
    private let computeUnits: MLComputeUnits

    init(
        adjudicator: UnlockAdjudicator = UnlockAdjudicator(),
        bundle: Bundle = .main,
        computeUnits: MLComputeUnits = .all
    ) {
        self.adjudicator = adjudicator
        self.bundle = bundle
        self.computeUnits = computeUnits
    }

    func resolveProvider() throws -> any FacePrintModelProvider {
        lock.lock()
        if let existing = cachedProvider {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = try ArcFaceCoreMLProvider(
            bundle: bundle,
            computeUnits: computeUnits
        )

        lock.lock()
        if let existing = cachedProvider {
            lock.unlock()
            return existing
        }
        cachedProvider = created
        lock.unlock()
        return created
    }

    /// Creates an `EnrollmentSession` bound to the active FacePrint provider and Adjudicator.
    func makeEnrollmentSession() throws -> EnrollmentSession {
        let provider = try resolveProvider()
        return EnrollmentSession(provider: provider, adjudicator: adjudicator)
    }

    /// Creates an `AuthenticationSession` enforcing full Dual-Verdict verification.
    func makeAuthenticationSession(
        antiSpoofingEvaluator: AntiSpoofingEvaluator = AntiSpoofingEvaluator()
    ) throws -> AuthenticationSession {
        let provider = try resolveProvider()
        return AuthenticationSession(
            provider: provider,
            adjudicator: adjudicator,
            antiSpoofingEvaluator: antiSpoofingEvaluator
        )
    }

    /// Returns a lazy `FaceEnrollmentSampleConsumer` wrapper for `FaceCaptureEngine` so CoreML
    /// weights are loaded only when an enrollment batch actually finishes capture (preserving
    /// zero overhead on Page 1 Tutorial).
    func makeLazyEnrollmentConsumer(
        initialTarget: FaceEnrollmentTarget = .newPrimary
    ) -> LazyRuntimeEnrollmentConsumer {
        LazyRuntimeEnrollmentConsumer(runtime: self, initialTarget: initialTarget)
    }
}

/// Defers loading `FacePrintArcFace.mlmodelc` until `consumeEnrollmentBatch` runs, ensuring
/// zero model/ANE load during Page 1 tutorial while guaranteeing encrypted template persistence
/// from transient in-memory face crops once enrollment finishes.
nonisolated final class LazyRuntimeEnrollmentConsumer: FaceEnrollmentSampleConsumer, @unchecked Sendable {
    private let runtime: RecognitionPipelineRuntime
    private let targetLock = NSLock()
    private var currentTarget: FaceEnrollmentTarget

    init(
        runtime: RecognitionPipelineRuntime,
        initialTarget: FaceEnrollmentTarget = .newPrimary
    ) {
        self.runtime = runtime
        self.currentTarget = initialTarget
    }

    func setTarget(_ target: FaceEnrollmentTarget) {
        targetLock.withLock {
            currentTarget = target
        }
    }

    func target() -> FaceEnrollmentTarget {
        targetLock.withLock { currentTarget }
    }

    func consumeEnrollmentBatch(_ batch: EnrollmentSampleBatch) async -> Bool {
        let runtime = self.runtime
        let target = self.target()
        return await Task.detached(priority: .userInitiated) {
            guard let session = try? runtime.makeEnrollmentSession() else {
                return false
            }
            return await session.consumeEnrollmentBatch(batch, target: target)
        }.value
    }
}
