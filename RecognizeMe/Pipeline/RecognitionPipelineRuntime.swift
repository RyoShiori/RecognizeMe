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

nonisolated final class RecognitionPipelineRuntime: @unchecked Sendable {
    let adjudicator: UnlockAdjudicator
    private let lock = NSLock()
    private var cachedProvider: (any FacePrintModelProvider)?
    private var cachedAntiSpoofProvider: (any AntiSpoofingModelProvider)?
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

    /// Lazily loads and caches the bundled `AntiSpoofLiveness` CoreML 3-port PAD model.
    /// Fails closed (throwing and logging a JSONL audit event) if model or manifest cannot be loaded.
    func resolveAntiSpoofingProvider() throws -> any AntiSpoofingModelProvider {
        lock.lock()
        if let existing = cachedAntiSpoofProvider {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = try AntiSpoofCoreMLProvider(
            bundle: bundle,
            computeUnits: computeUnits,
            auditLogURL: antiSpoofAuditLogURL
        )

        lock.lock()
        if let existing = cachedAntiSpoofProvider {
            lock.unlock()
            return existing
        }
        cachedAntiSpoofProvider = created
        lock.unlock()
        return created
    }

    /// Creates an `EnrollmentSession` bound to the active FacePrint provider and Adjudicator.
    func makeEnrollmentSession() throws -> EnrollmentSession {
        let provider = try resolveProvider()
        return EnrollmentSession(provider: provider, adjudicator: adjudicator)
    }

    /// Creates an `AuthenticationSession` enforcing full Dual-Verdict verification with the
    /// production CoreML neural PAD provider attached (`livenessModelAttached = true`).
    func makeAuthenticationSession(
        antiSpoofingEvaluator: AntiSpoofingEvaluator? = nil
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
            antiSpoofingEvaluator: resolvedEvaluator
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
