// SPDX-License-Identifier: GPL-3.0-only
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
import Synchronization

nonisolated final class RecognitionPipelineRuntime: Sendable {
    /// Each resource has its own lock so the two networks can load in parallel. A failed
    /// construction leaves the slot empty for the next request.
    private final class LazyResource<Value: Sendable>: Sendable {
        private let value = Mutex<Value?>(nil)

        func get(_ create: () throws -> Value) rethrows -> Value {
            try value.withLock { slot in
                if let existing = slot { return existing }
                let created = try create()
                slot = created
                return created
            }
        }
    }

    private struct Cache: Sendable {
        let provider = LazyResource<any FacePrintModelProvider>()
        let antiSpoofProvider = LazyResource<any AntiSpoofingModelProvider>()
        let aligner = LazyResource<FaceAligner>()
    }

    let adjudicator: UnlockAdjudicator
    private let cache = Mutex(Cache())
    private let bundle: Bundle
    private let computeUnits: MLComputeUnits
    private let antiSpoofAuditLogURL: URL

    init(
        adjudicator: UnlockAdjudicator = UnlockAdjudicator(),
        bundle: Bundle = .main,
        computeUnits: MLComputeUnits = .all,
        antiSpoofAuditLogURL: URL = RecognizeMeSharedPaths.antiSpoofAuditLogFileURL
    ) {
        self.adjudicator = adjudicator
        self.bundle = bundle
        self.computeUnits = computeUnits
        self.antiSpoofAuditLogURL = antiSpoofAuditLogURL
    }

    func resolveProvider() throws -> any FacePrintModelProvider {
        try cache.withLock { $0.provider }.get {
            try ArcFaceCoreMLProvider(bundle: bundle, computeUnits: computeUnits)
        }
    }

    func resolveAntiSpoofingProvider() throws -> any AntiSpoofingModelProvider {
        try cache.withLock { $0.antiSpoofProvider }.get {
            try AntiSpoofCoreMLProvider(bundle: bundle, computeUnits: computeUnits,
                                        auditLogURL: antiSpoofAuditLogURL)
        }
    }

    func resolveAligner() -> FaceAligner {
        cache.withLock { $0.aligner }.get { FaceAligner() }
    }

    /// Concurrently preloads both CoreML models (ArcFace + AntiSpoof) off the caller's actor so
    /// lock-onset warm-up completes inside the camera ISP warm-up window.
    func preloadModels() async {
        async let facePrint: Void = Task.detached(priority: .userInitiated) { [self] in
            _ = try? self.resolveProvider()
        }.value
        async let antiSpoof: Void = Task.detached(priority: .userInitiated) { [self] in
            _ = try? self.resolveAntiSpoofingProvider()
        }.value
        _ = await (facePrint, antiSpoof)
    }

    /// Releases cached CoreML models & shared `FaceAligner` when idle/unlocked so the resident daemon
    /// returns to minimal RSS (active sessions hold their own strong references until finished).
    func evictModels() {
        // A load already in flight finishes into its old slot and cannot refill the new cache.
        cache.withLock { $0 = Cache() }
    }

    /// Creates an `EnrollmentSession` bound to the active FacePrint provider and Adjudicator.
    func makeEnrollmentSession() throws -> EnrollmentSession {
        let provider = try resolveProvider()
        return EnrollmentSession(
            provider: provider,
            adjudicator: adjudicator,
            aligner: resolveAligner()
        )
    }

    /// Creates an `AuthenticationSession` enforcing full Dual-Verdict verification with the
    /// production CoreML neural PAD provider attached (`livenessModelAttached = true`).
    func makeAuthenticationSession(
        antiSpoofingEvaluator: AntiSpoofingEvaluator? = nil,
        minFaceSpanRatio: Double = 0.0,
        minDetectionConfidence: Double = FaceProximityGeometry.defaultMinDetectionConfidence,
        maxQuorumInterFrameGapSeconds: TimeInterval = 1.5,
        enableApproachSettleFrame: Bool = false
    ) throws -> AuthenticationSession {
        let provider = try resolveProvider()
        let resolvedEvaluator: AntiSpoofingEvaluator
        if let explicit = antiSpoofingEvaluator {
            resolvedEvaluator = explicit
        } else {
            let livenessProvider = try resolveAntiSpoofingProvider()
            resolvedEvaluator = AntiSpoofingEvaluator(
                modelProvider: livenessProvider,
                auditLogURL: antiSpoofAuditLogURL
            )
        }
        return AuthenticationSession(
            provider: provider,
            adjudicator: adjudicator,
            aligner: resolveAligner(),
            antiSpoofingEvaluator: resolvedEvaluator,
            minFaceSpanRatio: minFaceSpanRatio,
            minDetectionConfidence: minDetectionConfidence,
            maxQuorumInterFrameGapSeconds: maxQuorumInterFrameGapSeconds,
            enableApproachSettleFrame: enableApproachSettleFrame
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
nonisolated final class LazyRuntimeEnrollmentConsumer: FaceEnrollmentSampleConsumer, Sendable {
    private let runtime: RecognitionPipelineRuntime
    private let currentTarget: Mutex<FaceEnrollmentTarget>

    init(
        runtime: RecognitionPipelineRuntime,
        initialTarget: FaceEnrollmentTarget = .newPrimary
    ) {
        self.runtime = runtime
        self.currentTarget = Mutex(initialTarget)
    }

    func setTarget(_ target: FaceEnrollmentTarget) {
        currentTarget.withLock { $0 = target }
    }

    func target() -> FaceEnrollmentTarget {
        currentTarget.withLock { $0 }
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
