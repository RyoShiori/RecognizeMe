// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_evolution.swift
//  RecognizeMe TemplateVault v2 Dynamic Observation Verification Suite (T0-T10)
//
//  End-to-end automated verification covering all 10 acceptance items + legacy vault migration:
//    T0: Legacy v1.1 (`_original.enc` + `_evolved.enc`) migration -> frozen `_static.enc` + cleanup
//    T1: Near-miss failure (`[0.35, 0.518)`) + manual unlock within 30 s -> `confirmedDynamic <= 3`
//        with diversity down-selection, `static` bytes unchanged, and Lighting-B re-probe now unlocks!
//    T2: Far failure (`< 0.35`) + manual unlock -> zero persistence
//    T3: Buffer containing an already-unlockable frame (`>= 0.518`) mixed with valid near-miss frames
//        -> `>= 0.518` frame discarded, remaining valid frames committed
//    T4: Failure with no unlock / confirmation timeout (`> 30 s`) -> RAM buffer destroyed, zero
//        persistence, only `confirmation_discarded` audit recorded
//    T5: Failed anti-spoof OR 2+ faces in frame -> entire update window invalidated, zero persistence
//    T6: `.certain` unlock success -> `inferredDynamic <= 1` per session (throttle); winning reference
//        is `inferredDynamic` -> zero donation (anti-wandering invariant)
//    T7: TTL expiration removes observations (30 d confirmed / 14 d inferred); winning-reference hit
//        extends `expiresAt` by `+TTL/2`, strictly capped at 90 days from `createdAt`
//    T8: Capacity overflow (`> 40` shared): deletes expired first, then LRU by oldest `lastMatchedAt`
//    T9: `resetDynamic` wipes both dynamic categories with `static` hash unchanged; disabling evolution
//        master switch causes zero writes on both paths and opens no RAM buffer
//   T10: End-to-end static immutability (raw file SHA-256 + embedding SHA-256 unchanged across entire
//        suite) + all 7 required audit events logged with zero embedding leakage
//

import CryptoKit
import Foundation

private nonisolated final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var monotonic: TimeInterval

    init(start: Date = Date(timeIntervalSince1970: 1_796_000_000), monotonicStart: TimeInterval = 1_000_000.0) {
        self.current = start
        self.monotonic = monotonicStart
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func monotonicNow() -> TimeInterval {
        lock.withLock { monotonic }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
            if seconds > 0.0 {
                monotonic += seconds
            }
        }
    }

    func set(_ date: Date) {
        lock.withLock {
            let delta = date.timeIntervalSince(current)
            if delta > 0.0 {
                monotonic += delta
            }
            current = date
        }
    }
}

private nonisolated final class AuditEventCollector: @unchecked Sendable {
    struct Entry: Codable, Sendable {
        let timestampISO8601: String
        let event: String
        let detail: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    let logFileURL: URL

    init(logFileURL: URL) {
        self.logFileURL = logFileURL
    }

    func record(event: String, detail: String) {
        let entry = Entry(
            timestampISO8601: RecognizeMeDateFormatting.iso8601String(),
            event: event,
            detail: detail
        )
        lock.withLock {
            entries.append(entry)
        }
        RecognizeMeJSONLLogger.appendSync(entry, to: logFileURL, sortedKeys: true)
    }

    func allEntries() -> [Entry] {
        lock.withLock { entries }
    }

    func count(of event: String) -> Int {
        lock.withLock { entries.filter { $0.event == event }.count }
    }
}

private nonisolated struct TestCheckResult {
    let name: String
    let passed: Bool
    let detail: String
}

private nonisolated enum VectorFactory {
    static let dim = FacePrintOutput.embeddingDimension

    static func basis(_ index: Int) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[index % dim] = 1.0
        return v
    }

    /// Returns a unit vector with exact cosine `targetCosine` against `anchor` along orthogonal axis `orthoAxis`.
    static func shifted(from anchor: [Float], orthoAxis: Int, targetCosine: Float) -> [Float] {
        let clamped = max(-0.99999, min(0.99999, targetCosine))
        let orth = basis(orthoAxis)
        // Gram-Schmidt orthogonalize `orth` against `anchor`
        let proj = FacePrintVectorMath.cosineSimilarity(orth, anchor)
        var perp = [Float](repeating: 0, count: dim)
        for i in 0..<dim {
            perp[i] = orth[i] - proj * anchor[i]
        }
        let (perpUnit, _) = FacePrintVectorMath.l2Normalize(perp)
        let sinTerm = sqrt(max(0.0, 1.0 - clamped * clamped))
        var out = [Float](repeating: 0, count: dim)
        for i in 0..<dim {
            out[i] = clamped * anchor[i] + sinTerm * perpUnit[i]
        }
        let (unit, _) = FacePrintVectorMath.l2Normalize(out)
        return unit
    }

    /// Returns a unit vector with exact cosine `targetCosine` against `anchor` along an arbitrary direction vector.
    static func shifted(from anchor: [Float], toward direction: [Float], targetCosine: Float) -> [Float] {
        let clamped = max(-0.999, min(0.999, targetCosine))
        let proj = FacePrintVectorMath.cosineSimilarity(direction, anchor)
        var perp = [Float](repeating: 0, count: dim)
        for i in 0..<dim {
            perp[i] = direction[i] - proj * anchor[i]
        }
        let (perpUnit, _) = FacePrintVectorMath.l2Normalize(perp)
        let sinTerm = sqrt(max(0.0, 1.0 - clamped * clamped))
        var out = [Float](repeating: 0, count: dim)
        for i in 0..<dim {
            out[i] = clamped * anchor[i] + sinTerm * perpUnit[i]
        }
        let (unit, _) = FacePrintVectorMath.l2Normalize(out)
        return unit
    }
}

private nonisolated enum TemplateEvolutionVerificationRunner {
    static func runAll(workDir: URL, lutURL: URL) async -> Int32 {
        var results: [TestCheckResult] = []
        func record(_ name: String, _ passed: Bool, _ detail: String) {
            results.append(TestCheckResult(name: name, passed: passed, detail: detail))
            print("[\(passed ? "PASS" : "FAIL")] \(name) — \(detail)")
        }

        guard let calibrator = ProbabilityCalibrator.loadFromBundle(fileURL: lutURL) else {
            print("[FAIL] Setup — Could not load calibration_lut.json from \(lutURL.path)")
            return 1
        }
        let unlockThreshold = calibrator.document.tierThresholds.certainMinCosine
        print("Loaded calibration_lut.json: certainMinCosine=\(unlockThreshold), quorumFrames=\(calibrator.document.quorumFrames)")

        // =========================================================================
        // T0: Legacy v1.1 (`_original.enc` + `_evolved.enc`) Migration -> Frozen `static`
        // =========================================================================
        do {
            let legacyVaultDir = workDir.appendingPathComponent("t0_legacy_vault", isDirectory: true)
            let legacyKeyStore = InMemoryTestKeyStore()
            let legacyService = "ryo.RecognizeMe.test.t0.migration"
            let legacyUserID = UUID()
            try? RecognizeMeSecureFileIO.ensurePrivateDirectory(at: legacyVaultDir)

            let origVec = VectorFactory.basis(10)
            let evolvedVec = VectorFactory.shifted(from: origVec, orthoAxis: 11, targetCosine: 0.90)

            let origTemplate = SealedIdentityTemplate(
                schemaVersion: 2,
                userID: legacyUserID,
                createdAt: Date(timeIntervalSince1970: 1_795_000_000),
                providerID: "adaface-test",
                usedFewerAngles: false,
                totalSampleCount: 5,
                bucketEntries: [
                    BucketTemplateEntry(
                        direction: .center,
                        aggregatedEmbedding: origVec,
                        sampleCount: 5,
                        meanRawQualityScore: 0.85,
                        meanCaptureQuality: 0.82,
                        meanDetectionConfidence: 0.96
                    )
                ],
                globalCentroidEmbedding: origVec,
                evolutionMetadata: nil,
                faceRole: .primary
            )
            let evolvedTemplate = SealedIdentityTemplate(
                schemaVersion: 2,
                userID: legacyUserID,
                createdAt: Date(timeIntervalSince1970: 1_795_000_000),
                providerID: "adaface-test",
                usedFewerAngles: false,
                totalSampleCount: 9,
                bucketEntries: [
                    BucketTemplateEntry(
                        direction: .center,
                        aggregatedEmbedding: evolvedVec,
                        sampleCount: 9,
                        meanRawQualityScore: 0.86,
                        meanCaptureQuality: 0.84,
                        meanDetectionConfidence: 0.97
                    )
                ],
                globalCentroidEmbedding: evolvedVec,
                evolutionMetadata: LegacyTemplateEvolutionMetadata(
                    evolutionVersion: 4,
                    totalUpdatesApplied: 4,
                    lastUpdatedAt: Date(timeIntervalSince1970: 1_795_500_000),
                    lastUpdatedBucket: .center,
                    globalCosineToOriginal: 0.90,
                    minBucketCosineToOriginal: 0.90,
                    driftFloorReached: false,
                    driftCosineFloor: 0.85
                ),
                faceRole: .primary
            )

            // Seal legacy `_original.enc` and `_evolved.enc` using legacy v1.1 key accounts & AADs.
            func sealLegacy(_ tpl: SealedIdentityTemplate, suffix: String, accountPrefix: String, aadPrefix: String) throws {
                let key = SymmetricKey(size: .bits256)
                let keyRef = EnrollmentKeyReference(
                    service: legacyService,
                    account: "\(accountPrefix)\(legacyUserID.uuidString)",
                    algorithm: EnrollmentKeyReference.defaultAlgorithm
                )
                try legacyKeyStore.storeKey(key, for: keyRef)
                let enc = JSONEncoder()
                enc.dateEncodingStrategy = .iso8601
                enc.outputFormatting = [.sortedKeys]
                let pt = try enc.encode(tpl)
                let sealed = try AES.GCM.seal(pt, using: key, authenticating: Data("\(aadPrefix)\(legacyUserID.uuidString)".utf8))
                let url = legacyVaultDir.appendingPathComponent("template_\(legacyUserID.uuidString)\(suffix).enc")
                try RecognizeMeSecureFileIO.writePrivateAtomic(sealed.combined!, to: url)
            }

            try? sealLegacy(origTemplate, suffix: "_original", accountPrefix: "template.", aadPrefix: "RecognizeMe:vault-template-original:")
            try? sealLegacy(evolvedTemplate, suffix: "_evolved", accountPrefix: "template.evolved.", aadPrefix: "RecognizeMe:vault-template-evolved:")

            let migrationVault = TemplateVault(
                vaultDirectoryURL: legacyVaultDir,
                keychainService: legacyService,
                keyStore: legacyKeyStore
            )
            let firstLoad = try migrationVault.loadAllUserRecords()
            let staticHashAfterFirst = migrationVault.staticTemplateFileSHA256Hex(userID: legacyUserID)
            let secondLoad = try migrationVault.loadAllUserRecords()
            let staticHashAfterSecond = migrationVault.staticTemplateFileSHA256Hex(userID: legacyUserID)

            let fm = FileManager.default
            let origExists = fm.fileExists(atPath: legacyVaultDir.appendingPathComponent("template_\(legacyUserID.uuidString)_original.enc").path)
            let evolvedExists = fm.fileExists(atPath: legacyVaultDir.appendingPathComponent("template_\(legacyUserID.uuidString)_evolved.enc").path)
            let staticExists = fm.fileExists(atPath: migrationVault.staticTemplateFileURL(for: legacyUserID).path)

            let ok = firstLoad.count == 1
                && firstLoad[0].migratedFromLegacy == true
                && firstLoad[0].staticTemplate.embeddingBitwiseSHA256Hex() == evolvedTemplate.embeddingBitwiseSHA256Hex()
                && firstLoad[0].staticTemplate.evolutionMetadata == nil
                && firstLoad[0].confirmedDynamic.isEmpty
                && firstLoad[0].inferredDynamic.isEmpty
                && staticExists && !origExists && !evolvedExists
                && secondLoad.count == 1
                && secondLoad[0].migratedFromLegacy == false
                && staticHashAfterFirst != nil
                && staticHashAfterFirst == staticHashAfterSecond
            record(
                "T0 Legacy v1.1 Vault Migration -> Frozen Static",
                ok,
                "migrated=\(firstLoad.first?.migratedFromLegacy ?? false) activeMeanPromoted=\(firstLoad.first?.staticTemplate.embeddingBitwiseSHA256Hex() == evolvedTemplate.embeddingBitwiseSHA256Hex()) legacyCleaned=\(!origExists && !evolvedExists) idempotent=\(staticHashAfterFirst == staticHashAfterSecond)"
            )
        } catch {
            record("T0 Legacy vault migration", false, String(describing: error))
        }

        // =========================================================================
        // Shared Main Harness for Acceptance Criteria T1-T10
        // =========================================================================
        let clock = TestClock()
        let vaultDir = workDir.appendingPathComponent("main_vault", isDirectory: true)
        let keyStore = InMemoryTestKeyStore()
        let vault = TemplateVault(
            vaultDirectoryURL: vaultDir,
            keychainService: "ryo.RecognizeMe.test.evolution.v2",
            keyStore: keyStore
        )
        let escrowService = "ryo.RecognizeMe.test.evolution.escrow.\(UUID().uuidString)"
        let mockKeychain = InMemoryKeychainBackend()
        let escrowVault = EscrowSecretVault(
            service: escrowService,
            account: "escrow",
            keychainBackend: mockKeychain
        )
        defer { try? escrowVault.clearSecret() }
        do {
            try escrowVault.storeSecret(Data("test-passcode-v2".utf8), label: "Test Escrow")
        } catch {
            record("Setup Escrow", false, "Failed to store test escrow: \(error)")
            return 1
        }

        let evolutionAuditLog = TemplateEvolutionAuditLog(
            fileURL: workDir.appendingPathComponent("template-evolution-audit.jsonl"),
            synchronous: true
        )
        let agentEventsCollector = AuditEventCollector(
            logFileURL: workDir.appendingPathComponent("agent-events.jsonl")
        )

        let policy = TemplateEvolutionPolicy()
        let adjudicator = UnlockAdjudicator(
            templateVault: vault,
            escrowVault: escrowVault,
            calibrator: calibrator,
            maxConsecutiveFailures: 100, // keep tests focused on evolution rather than failure lockout
            evolutionPolicy: policy,
            auditLog: evolutionAuditLog,
            auditEventSink: { event, detail in
                agentEventsCollector.record(event: event, detail: detail)
            },
            persistLockoutState: false,
            reauthPolicy: .disabled,
            nowProvider: { clock.now() },
            monotonicNowProvider: { clock.monotonicNow() }
        )

        // Enroll static baseline template (5 core pose buckets around Lighting A anchor `e0`).
        // All buckets share a tight Lighting-A cluster around `e0` (cos >= 0.96 to e0), so
        // orthogonal axes `10..400` have cleanly controlled cosine against EVERY static bucket!
        let userID = UUID()
        let anchorA = VectorFactory.basis(0)
        var enrollSamples: [EnrollmentFeatureSample] = []
        let enrollBuckets: [(FacePoseDirection, Int)] = [
            (.center, 1), (.north, 2), (.east, 3), (.south, 4), (.west, 5)
        ]
        for (dir, axis) in enrollBuckets {
            let bucketVec = VectorFactory.shifted(from: anchorA, orthoAxis: axis, targetCosine: 0.98)
            for _ in 0..<5 {
                enrollSamples.append(EnrollmentFeatureSample(
                    direction: dir,
                    embedding: bucketVec,
                    rawQualityScore: 0.88,
                    captureQuality: 0.85,
                    detectionConfidence: 0.96
                ))
            }
        }
        do {
            _ = try await adjudicator.registerEnrolledTemplate(
                userID: userID,
                samples: enrollSamples,
                providerID: "adaface-v2-test",
                usedFewerAngles: false,
                faceRole: .primary
            )
        } catch {
            record("Setup Static Enrollment", false, "Enrollment failed: \(error)")
            return 1
        }

        guard let initialStaticEmbeddingHash = await adjudicator.staticTemplateBitwiseDigestHex(userID: userID),
              let initialStaticFileHash = await adjudicator.staticTemplateFileSHA256Hex(userID: userID) else {
            record("Setup Static Digests", false, "Missing static digests after enrollment")
            return 1
        }

        // Helper: run one complete multi-frame authentication attempt.
        struct FrameSpec {
            let embedding: [Float]
            let pose: FacePoseDirection?
            let rawQuality: Float
            let detConf: Double?
            let capQuality: Double?
            let isExtremePose: Bool
            let antiSpoofFramePassed: Bool
            let perFrameLivePassed: Bool?
            let faceCount: Int
            let cameraSource: CameraSourceKind

            init(
                embedding: [Float],
                pose: FacePoseDirection? = .center,
                rawQuality: Float = 0.82,
                detConf: Double? = 0.95,
                capQuality: Double? = 0.80,
                isExtremePose: Bool = false,
                antiSpoofFramePassed: Bool = true,
                perFrameLivePassed: Bool? = true,
                faceCount: Int = 1,
                cameraSource: CameraSourceKind = .builtIn
            ) {
                self.embedding = embedding
                self.pose = pose
                self.rawQuality = rawQuality
                self.detConf = detConf
                self.capQuality = capQuality
                self.isExtremePose = isExtremePose
                self.antiSpoofFramePassed = antiSpoofFramePassed
                self.perFrameLivePassed = perFrameLivePassed
                self.faceCount = faceCount
                self.cameraSource = cameraSource
            }
        }

        func runAttempt(
            on adj: UnlockAdjudicator = adjudicator,
            frames: [FrameSpec],
            antiSpoofingVerified: Bool = true,
            spoofSuspected: Bool = false
        ) async -> (opID: UUID, outcome: OperationOutcome, lastTier: UserIdentityConfidence) {
            let opID = UUID()
            try! await adj.beginAuthenticationOperation(operationID: opID)
            var lastTier: UserIdentityConfidence = .unknown
            for (idx, f) in frames.enumerated() {
                let resp = try! await adj.submitProbeFrame(AdjudicationProbeFrame(
                    operationID: opID,
                    frameIndex: idx,
                    timestamp: clock.now().timeIntervalSince1970 + Double(idx) * 0.05,
                    embedding: f.embedding,
                    rawQualityScore: f.rawQuality,
                    poseDirection: f.pose,
                    antiSpoofingFramePassed: f.antiSpoofFramePassed,
                    detectionConfidence: f.detConf,
                    captureQuality: f.capQuality,
                    isExtremePose: f.isExtremePose,
                    detectedFaceCount: f.faceCount,
                    perFrameLivenessPassed: f.perFrameLivePassed,
                    cameraSource: f.cameraSource
                ))
                lastTier = resp.discreteConfidence
            }
            let res = await adj.finalizeOperation(
                operationID: opID,
                antiSpoofingVerified: antiSpoofingVerified,
                spoofSuspected: spoofSuspected
            )
            let outcome: OperationOutcome
            switch res {
            case .success(let o): outcome = o
            case .failure(let err): fatalError("Unexpected finalize failure: \(err)")
            }
            return (opID, outcome, lastTier)
        }

        // =========================================================================
        // T1 (Brief §7.1): Near-miss `[0.35, 0.518)` + manual unlock within 30 s ->
        //   confirmedDynamic <= 3 (diversity down-selection), static bytes unchanged,
        //   AND Lighting B re-probe now unlocks `.certain`!
        // =========================================================================
        do {
            await adjudicator.beginLockSession(sessionID: UUID())

            // Construct 5 near-miss Lighting-B vectors (`cos ~0.44` to static, all in `[0.35, 0.518)`):
            //   - Cluster 1 (near-duplicates around axis 20): high-quality (0.94) + 2 lower-quality (0.62, 0.60)
            //   - Diverse variation 2 (axis 21) and variation 3 (axis 22)
            let lightB1 = VectorFactory.shifted(from: anchorA, orthoAxis: 20, targetCosine: 0.44)
            let lightB1DupLow1 = VectorFactory.shifted(from: lightB1, orthoAxis: 23, targetCosine: 0.9995)
            let lightB1DupLow2 = VectorFactory.shifted(from: lightB1, orthoAxis: 24, targetCosine: 0.9995)
            let lightB2 = VectorFactory.shifted(from: anchorA, orthoAxis: 21, targetCosine: 0.43)
            let lightB3 = VectorFactory.shifted(from: anchorA, orthoAxis: 22, targetCosine: 0.42)

            let attempt1 = await runAttempt(frames: [
                FrameSpec(embedding: lightB1DupLow1, rawQuality: 0.62, detConf: 0.70, capQuality: 0.55),
                FrameSpec(embedding: lightB1, rawQuality: 0.94, detConf: 0.99, capQuality: 0.95),
                FrameSpec(embedding: lightB1DupLow2, rawQuality: 0.60, detConf: 0.68, capQuality: 0.52),
            ])
            let attempt2 = await runAttempt(frames: [
                FrameSpec(embedding: lightB2, rawQuality: 0.80, detConf: 0.90, capQuality: 0.80),
                FrameSpec(embedding: lightB3, rawQuality: 0.79, detConf: 0.89, capQuality: 0.78),
                FrameSpec(embedding: lightB1DupLow1, rawQuality: 0.58, detConf: 0.65, capQuality: 0.50),
            ])

            let beforeConfirmStatus = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })
            let bufferedCountBeforeConfirm = await adjudicator.pendingConfirmationCandidateCountForVerification()

            // Manual password / Touch ID unlock 25 seconds later (within 30 s window).
            clock.advance(by: 25.0)
            let commitOutcome = await adjudicator.confirmPendingUpdateWindow()

            let afterConfirmStatus = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })
            let obsMeta = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
            let hasPendingAfter = await adjudicator.hasPendingConfirmationWindowForVerification()
            let staticFileHashAfterT1 = await adjudicator.staticTemplateFileSHA256Hex(userID: userID)
            let staticEmbedHashAfterT1 = await adjudicator.staticTemplateBitwiseDigestHex(userID: userID)

            // Verify diversity down-selection picked 3 frames including the highest-quality B1 (0.94) + B2 (0.80) + B3 (0.79).
            let chosenRawQualities = obsMeta.map(\.facePrintConfidence).sorted()
            let expectedDiversityOK = obsMeta.count == 3
                && obsMeta.allSatisfy({ $0.source == .confirmedDynamic })
                && abs(chosenRawQualities[0] - 0.79) < 0.01
                && abs(chosenRawQualities[1] - 0.80) < 0.01
                && abs(chosenRawQualities[2] - 0.94) < 0.01

            // Verify encrypted persistence on disk (`0600`) survives reload into a fresh UnlockAdjudicator,
            // AND verify Lighting-B probe `lightB1` now unlocks `.certain`!
            let confirmedFileURL = vault.dynamicFileURL(for: userID, source: .confirmedDynamic)
            let attrs = try? FileManager.default.attributesOfItem(atPath: confirmedFileURL.path)
            let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? -1

            let reloadedAdj = UnlockAdjudicator(
                templateVault: vault,
                escrowVault: escrowVault,
                calibrator: calibrator,
                maxConsecutiveFailures: 100,
                evolutionPolicy: policy,
                auditLog: evolutionAuditLog,
                persistLockoutState: false,
                reauthPolicy: .disabled,
                nowProvider: { clock.now() },
                monotonicNowProvider: { clock.monotonicNow() }
            )
            let lightBRetry = await runAttempt(
                on: reloadedAdj,
                frames: [
                    FrameSpec(embedding: lightB1),
                    FrameSpec(embedding: lightB1),
                    FrameSpec(embedding: lightB1),
                ]
            )

            var committedCount = 0
            if case .committed(_, _, let n, _) = commitOutcome { committedCount = n }

            let ok = !attempt1.outcome.isUnlocked
                && !attempt2.outcome.isUnlocked
                && (beforeConfirmStatus?.confirmedDynamicCount == 0)
                && bufferedCountBeforeConfirm == 6
                && committedCount == 3
                && (afterConfirmStatus?.confirmedDynamicCount == 3)
                && (afterConfirmStatus?.inferredDynamicCount == 0)
                && !hasPendingAfter
                && expectedDiversityOK
                && perms == 0o600
                && lightBRetry.outcome.isUnlocked
                && lightBRetry.lastTier == .certain
                && staticFileHashAfterT1 == initialStaticFileHash
                && staticEmbedHashAfterT1 == initialStaticEmbeddingHash
            record(
                "T1 Near-Miss + Manual Unlock (30 s) -> confirmedDynamic <= 3 & Lighting-B Recovers",
                ok,
                "buffered=\(bufferedCountBeforeConfirm) committed=\(committedCount) qualities=\(chosenRawQualities) perms=\(String(perms, radix: 8)) lightBUnlocked=\(lightBRetry.outcome.isUnlocked) staticUnchanged=\(staticFileHashAfterT1 == initialStaticFileHash)"
            )
        }

        // =========================================================================
        // T2 (Brief §7.2): Far failure (`< 0.35`) + manual unlock -> zero persistence
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            await adjudicator.beginLockSession(sessionID: UUID())

            let farVec1 = VectorFactory.shifted(from: anchorA, orthoAxis: 30, targetCosine: 0.20)
            let farVec2 = VectorFactory.shifted(from: anchorA, orthoAxis: 31, targetCosine: 0.25)
            let farVec3 = VectorFactory.shifted(from: anchorA, orthoAxis: 32, targetCosine: 0.34) // strictly < 0.35!

            let farAttempt = await runAttempt(frames: [
                FrameSpec(embedding: farVec1),
                FrameSpec(embedding: farVec2),
                FrameSpec(embedding: farVec3),
            ])
            clock.advance(by: 10.0)
            let confirmOutcome = await adjudicator.confirmPendingUpdateWindow()
            let status = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })
            let staticFileHash = await adjudicator.staticTemplateFileSHA256Hex(userID: userID)

            let ok = !farAttempt.outcome.isUnlocked
                && confirmOutcome == .noPendingWindow
                && (status?.confirmedDynamicCount == 0)
                && (status?.inferredDynamicCount == 0)
                && staticFileHash == initialStaticFileHash
            record(
                "T2 Far Failure (< 0.35) + Manual Unlock -> Zero Persistence",
                ok,
                "confirmOutcome=\(confirmOutcome) confirmed=\(status?.confirmedDynamicCount ?? -1) staticUnchanged=\(staticFileHash == initialStaticFileHash)"
            )
        }

        // =========================================================================
        // T3 (Brief §7.3): Buffer contains already-unlockable frame (`>= 0.518`) ->
        //   that frame discarded (`scoreAboveUnlockThreshold`), other valid frames committed
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            await adjudicator.beginLockSession(sessionID: UUID())

            // Frame 0: cosine 0.62 (>= 0.518 -> MUST be discarded!).
            // Frames 1 & 2: cosine 0.42 & 0.41 (in `[0.35, 0.518)` -> valid near-miss!).
            // Session mean = (0.62 + 0.42 + 0.41) / 3 = 0.483 < 0.518 -> `.noMatch`.
            let aboveUnlockVec = VectorFactory.shifted(from: anchorA, orthoAxis: 40, targetCosine: 0.62)
            let validNear1 = VectorFactory.shifted(from: anchorA, orthoAxis: 41, targetCosine: 0.42)
            let validNear2 = VectorFactory.shifted(from: anchorA, orthoAxis: 42, targetCosine: 0.41)

            let mixedAttempt = await runAttempt(frames: [
                FrameSpec(embedding: aboveUnlockVec, rawQuality: 0.99, detConf: 0.99, capQuality: 0.99),
                FrameSpec(embedding: validNear1, rawQuality: 0.81, detConf: 0.91, capQuality: 0.81),
                FrameSpec(embedding: validNear2, rawQuality: 0.82, detConf: 0.92, capQuality: 0.82),
            ])
            clock.advance(by: 12.0)
            let confirmOutcome = await adjudicator.confirmPendingUpdateWindow()
            let obsMeta = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
            let hasAboveUnlockFrame = obsMeta.contains(where: { abs($0.facePrintConfidence - 0.99) < 0.005 })

            var committedCount = 0
            if case .committed(_, _, let n, _) = confirmOutcome { committedCount = n }

            let ok = !mixedAttempt.outcome.isUnlocked
                && committedCount == 2
                && obsMeta.count == 2
                && !hasAboveUnlockFrame
            record(
                "T3 Mixed Buffer Discards >= 0.518 Frame, Commits Valid Near-Miss Frames",
                ok,
                "committed=\(committedCount) storedQualities=\(obsMeta.map(\.facePrintConfidence)) discardedAboveUnlock=\(!hasAboveUnlockFrame)"
            )
        }

        // =========================================================================
        // T4 (Brief §7.4): Failure with no unlock / timeout (`> 30 s`) ->
        //   RAM buffer destroyed, zero persistence, only `confirmation_discarded` logged
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            await adjudicator.beginLockSession(sessionID: UUID())

            let nearVec = VectorFactory.shifted(from: anchorA, orthoAxis: 50, targetCosine: 0.44)
            let discardsBefore = agentEventsCollector.count(of: "confirmation_discarded")

            _ = await runAttempt(frames: [
                FrameSpec(embedding: nearVec),
                FrameSpec(embedding: nearVec),
                FrameSpec(embedding: nearVec),
            ])
            let bufferedBeforeTimeout = await adjudicator.pendingConfirmationCandidateCountForVerification()

            // Advance clock beyond 30 s confirmation window.
            clock.advance(by: 31.0)
            let lateOutcome = await adjudicator.confirmPendingUpdateWindow()
            let statusAfterLate = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })
            let hasPendingAfterLate = await adjudicator.hasPendingConfirmationWindowForVerification()
            let discardsAfterLate = agentEventsCollector.count(of: "confirmation_discarded")

            // Also verify autonomous timer expiry when NO unlock ever happens (using a short 1 s window).
            var shortPolicy = TemplateEvolutionPolicy()
            shortPolicy.confirmationWindowSeconds = 1.0
            let timerVaultDir = workDir.appendingPathComponent("t4_timer_vault", isDirectory: true)
            let timerVault = TemplateVault(
                vaultDirectoryURL: timerVaultDir,
                keychainService: "ryo.RecognizeMe.test.t4.timer",
                keyStore: InMemoryTestKeyStore()
            )
            let timerEvents = AuditEventCollector(logFileURL: workDir.appendingPathComponent("t4-timer-events.jsonl"))
            let timerAdj = UnlockAdjudicator(
                templateVault: timerVault,
                escrowVault: escrowVault,
                calibrator: calibrator,
                maxConsecutiveFailures: 100,
                evolutionPolicy: shortPolicy,
                auditLog: evolutionAuditLog,
                auditEventSink: { ev, det in timerEvents.record(event: ev, detail: det) },
                persistLockoutState: false,
                reauthPolicy: .disabled
            )
            _ = try? await timerAdj.registerEnrolledTemplate(
                userID: userID,
                samples: enrollSamples,
                providerID: "adaface-v2-test",
                usedFewerAngles: false,
                faceRole: .primary
            )
            _ = await runAttempt(
                on: timerAdj,
                frames: [
                    FrameSpec(embedding: nearVec),
                    FrameSpec(embedding: nearVec),
                    FrameSpec(embedding: nearVec),
                ]
            )
            let pendingRightAfterFail = await timerAdj.hasPendingConfirmationWindowForVerification()
            try? await Task.sleep(for: .milliseconds(1250))
            let pendingAfterRealTimeout = await timerAdj.hasPendingConfirmationWindowForVerification()
            let timerStatus = await timerAdj.templateEvolutionStatuses().first(where: { $0.userID == userID })
            let timerDiscardedCount = timerEvents.count(of: "confirmation_discarded")

            let ok = bufferedBeforeTimeout == 3
                && lateOutcome == .discarded(reason: "confirmation_window_expired")
                && !hasPendingAfterLate
                && (statusAfterLate?.confirmedDynamicCount == 0)
                && discardsAfterLate > discardsBefore
                && pendingRightAfterFail
                && !pendingAfterRealTimeout
                && (timerStatus?.confirmedDynamicCount == 0)
                && timerDiscardedCount >= 1
            record(
                "T4 No Unlock / Timeout (> 30 s) -> RAM Destroyed, Zero Persistence, Audit Only",
                ok,
                "lateOutcome=\(lateOutcome) autoTimerDestroyed=\(pendingRightAfterFail && !pendingAfterRealTimeout) timerDiscarded=\(timerDiscardedCount)"
            )
        }

        // =========================================================================
        // T5 (Brief §7.5): Failed anti-spoof OR 2+ faces -> ENTIRE window invalidated
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            let nearVec = VectorFactory.shifted(from: anchorA, orthoAxis: 60, targetCosine: 0.45)

            // 5a: Session fails PAD (`antiSpoofingVerified = false, spoofSuspected = true`)
            await adjudicator.beginLockSession(sessionID: UUID())
            let padFailAttempt = await runAttempt(
                frames: [
                    FrameSpec(embedding: nearVec, antiSpoofFramePassed: true, perFrameLivePassed: true),
                    FrameSpec(embedding: nearVec, antiSpoofFramePassed: true, perFrameLivePassed: true),
                    FrameSpec(embedding: nearVec, antiSpoofFramePassed: false, perFrameLivePassed: false),
                ],
                antiSpoofingVerified: false,
                spoofSuspected: true
            )
            clock.advance(by: 5.0)
            let padConfirm = await adjudicator.confirmPendingUpdateWindow()
            let statusAfterPad = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            // 5b: Session fails anti-spoof unverified (`antiSpoofingVerified = false, spoofSuspected = false`)
            await adjudicator.beginLockSession(sessionID: UUID())
            _ = await runAttempt(
                frames: [
                    FrameSpec(embedding: nearVec),
                    FrameSpec(embedding: nearVec),
                    FrameSpec(embedding: nearVec),
                ],
                antiSpoofingVerified: false,
                spoofSuspected: false
            )
            clock.advance(by: 5.0)
            let unverifiedPadConfirm = await adjudicator.confirmPendingUpdateWindow()

            // 5c: 2+ faces appear on Frame 2 AFTER 2 clean single-person frames -> ENTIRE window invalidated!
            await adjudicator.beginLockSession(sessionID: UUID())
            let multiFaceAttempt = await runAttempt(
                frames: [
                    FrameSpec(embedding: nearVec, faceCount: 1),
                    FrameSpec(embedding: nearVec, faceCount: 1),
                    FrameSpec(embedding: nearVec, faceCount: 2),
                ],
                antiSpoofingVerified: true,
                spoofSuspected: false
            )
            clock.advance(by: 5.0)
            let multiFaceConfirm = await adjudicator.confirmPendingUpdateWindow()
            let statusAfterMulti = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            let ok = !padFailAttempt.outcome.isUnlocked
                && padConfirm == .noPendingWindow
                && unverifiedPadConfirm == .noPendingWindow
                && (statusAfterPad?.confirmedDynamicCount == 0)
                && !multiFaceAttempt.outcome.isUnlocked
                && multiFaceConfirm == .noPendingWindow
                && (statusAfterMulti?.confirmedDynamicCount == 0)
            record(
                "T5 Anti-Spoof Failure / 2+ Faces -> Entire Window Invalidated, Zero Persistence",
                ok,
                "padConfirm=\(padConfirm) unverifiedPadConfirm=\(unverifiedPadConfirm) multiFaceConfirm=\(multiFaceConfirm) confirmed=\(statusAfterMulti?.confirmedDynamicCount ?? -1)"
            )
        }

        // =========================================================================
        // T6 (Brief §7.6): `.certain` success -> `inferredDynamic <= 1` per session;
        //   winning reference is `inferredDynamic` -> ZERO donation (anti-wandering)
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)

            // 6a: Session 1 — `.certain` unlock against `static` donates 1 observation;
            //     second unlock attempt inside the SAME session is throttled (`<= 1`).
            let session1 = UUID()
            await adjudicator.beginLockSession(sessionID: session1)
            let strongStaticProbe = VectorFactory.shifted(from: anchorA, orthoAxis: 70, targetCosine: 0.72)
            let strongStaticProbe2 = VectorFactory.shifted(from: anchorA, orthoAxis: 71, targetCosine: 0.76)

            let u1 = await runAttempt(frames: [
                FrameSpec(embedding: strongStaticProbe),
                FrameSpec(embedding: strongStaticProbe),
                FrameSpec(embedding: strongStaticProbe),
            ])
            var donatedFirst = false
            if case .unlocked(let receipt1, _) = u1.outcome {
                let d1 = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: u1.opID,
                    receipt: receipt1,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .donated = d1 { donatedFirst = true }
            }

            let u1Second = await runAttempt(frames: [
                FrameSpec(embedding: strongStaticProbe2),
                FrameSpec(embedding: strongStaticProbe2),
                FrameSpec(embedding: strongStaticProbe2),
            ])
            var throttledSecond = false
            if case .unlocked(let receipt2, _) = u1Second.outcome {
                let d2 = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: u1Second.opID,
                    receipt: receipt2,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .skipped(let reason) = d2, reason == "donation_session_throttle" {
                    throttledSecond = true
                }
            }
            let statusAfterS1 = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            // 6b: Anti-wandering test:
            //   1. Commit a `confirmedDynamic` observation `C_bridge` (`cos(static, C_bridge) = 0.44`).
            //   2. Session 2: probe `V_inf` with `cos(C_bridge, V_inf) = 0.72` (wins via `confirmedDynamic`!)
            //      and `cos(static, V_inf) < 0.35` -> unlocks & donates `V_inf` into `inferredDynamic`!
            //   3. Session 3: probe `V_gen2` with `cos(V_inf, V_gen2) = 0.85` (wins via `inferredDynamic`!),
            //      while `cos(static, V_gen2) < 0.25` and `cos(C_bridge, V_gen2) < 0.45` -> unlocks,
            //      AND donation MUST be rejected (`winning_reference_inferred_dynamic`) -> ZERO second-gen donation!
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            let cBridge = VectorFactory.shifted(from: anchorA, orthoAxis: 80, targetCosine: 0.44)
            await adjudicator.beginLockSession(sessionID: UUID())
            _ = await runAttempt(frames: [
                FrameSpec(embedding: cBridge),
                FrameSpec(embedding: cBridge),
                FrameSpec(embedding: cBridge),
            ])
            clock.advance(by: 5.0)
            _ = await adjudicator.confirmPendingUpdateWindow()

            let vInf = VectorFactory.shifted(from: cBridge, orthoAxis: 81, targetCosine: 0.72)
            await adjudicator.beginLockSession(sessionID: UUID())
            let uFromConfirmed = await runAttempt(frames: [
                FrameSpec(embedding: vInf),
                FrameSpec(embedding: vInf),
                FrameSpec(embedding: vInf),
            ])
            var donatedFromConfirmed = false
            if case .unlocked(let rC, _) = uFromConfirmed.outcome {
                let dC = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: uFromConfirmed.opID,
                    receipt: rC,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .donated = dC { donatedFromConfirmed = true }
            }
            let inferredBeforeGen2 = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })?.inferredDynamicCount ?? -1

            // Build `vGen2` close to `vInf` (`0.85`), far from both `anchorA` and `cBridge` (`< 0.45`).
            let vGen2 = VectorFactory.shifted(from: vInf, orthoAxis: 82, targetCosine: 0.85)
            let evalGen2 = await adjudicator.evaluateBestSimilarityForVerification(
                userID: userID,
                poseDirection: .center,
                probeEmbedding: vGen2
            )
            await adjudicator.beginLockSession(sessionID: UUID())
            let uFromInferred = await runAttempt(frames: [
                FrameSpec(embedding: vGen2),
                FrameSpec(embedding: vGen2),
                FrameSpec(embedding: vGen2),
            ])
            var blockedInferredDonation = false
            if case .unlocked(let rI, _) = uFromInferred.outcome {
                let dI = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: uFromInferred.opID,
                    receipt: rI,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .skipped(let reason) = dI, reason == "winning_reference_inferred_dynamic" {
                    blockedInferredDonation = true
                }
            }
            let inferredAfterGen2 = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })?.inferredDynamicCount ?? -1

            let ok = donatedFirst
                && throttledSecond
                && (statusAfterS1?.inferredDynamicCount == 1)
                && donatedFromConfirmed
                && inferredBeforeGen2 == 1
                && evalGen2?.matchedCategory == "inferredDynamic"
                && uFromInferred.outcome.isUnlocked
                && blockedInferredDonation
                && inferredAfterGen2 == 1
            record(
                "T6 Donation Throttle (<=1/session) & Anti-Wandering (inferredDynamic Winner -> 0 Donation)",
                ok,
                "donatedFirst=\(donatedFirst) throttled=\(throttledSecond) gen2Winner=\(evalGen2?.matchedCategory ?? "nil") blockedGen2=\(blockedInferredDonation) inferredCount=\(inferredAfterGen2)"
            )
        }

        // =========================================================================
        // T7 (Brief §7.7): TTL expiration removes observations; hit renewal extends
        //   `+TTL/2` and strictly caps total lifetime at 90 days from `createdAt`
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            let t0 = clock.now()
            let day: TimeInterval = 86_400.0

            // Create exactly 1 confirmedDynamic (`30d` TTL) and 1 inferredDynamic (`14d` TTL) at `t0`.
            // Pad quorum with 2 far frames (`< 0.35`) so the confirmation buffer holds exactly 1 candidate.
            let cVec = VectorFactory.shifted(from: anchorA, orthoAxis: 90, targetCosine: 0.44)
            let farPadT7 = VectorFactory.shifted(from: anchorA, orthoAxis: 451, targetCosine: 0.15)
            await adjudicator.beginLockSession(sessionID: UUID())
            _ = await runAttempt(frames: [
                FrameSpec(embedding: cVec),
                FrameSpec(embedding: farPadT7),
                FrameSpec(embedding: farPadT7),
            ])
            _ = await adjudicator.confirmPendingUpdateWindow()

            let iVec = VectorFactory.shifted(from: anchorA, orthoAxis: 91, targetCosine: 0.72)
            await adjudicator.beginLockSession(sessionID: UUID())
            let uDonate = await runAttempt(frames: [
                FrameSpec(embedding: iVec),
                FrameSpec(embedding: iVec),
                FrameSpec(embedding: iVec),
            ])
            if case .unlocked(let r, _) = uDonate.outcome {
                _ = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: uDonate.opID,
                    receipt: r,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
            }

            let metaT0 = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
            let cMeta0 = metaT0.first(where: { $0.source == .confirmedDynamic })
            let iMeta0 = metaT0.first(where: { $0.source == .inferredDynamic })
            let initialTTLsOK = (cMeta0 != nil && abs(cMeta0!.expiresAt.timeIntervalSince(cMeta0!.createdAt) - 30.0 * day) < 2.0)
                && (iMeta0 != nil && abs(iMeta0!.expiresAt.timeIntervalSince(iMeta0!.createdAt) - 14.0 * day) < 2.0)

            // Advance +15 days -> `inferredDynamic` (14d) expires and is purged; `confirmedDynamic` (30d) survives!
            clock.set(t0.addingTimeInterval(15.0 * day))
            let purgedAtDay15 = await adjudicator.purgeExpiredDynamicObservations()
            let statusDay15 = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            // Match `cVec` once at Day 15 -> winning reference is `confirmedDynamic`, so expiresAt extends +15d -> t0 + 45d!
            await adjudicator.beginLockSession(sessionID: UUID())
            let hit1 = await runAttempt(frames: [
                FrameSpec(embedding: cVec),
                FrameSpec(embedding: cVec),
                FrameSpec(embedding: cVec),
            ])
            let cMetaAfterHit1 = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
                .first(where: { $0.source == .confirmedDynamic })
            let extendedTo45Days = cMetaAfterHit1.map {
                $0.hitCount == 1 && abs($0.expiresAt.timeIntervalSince($0.createdAt) - 45.0 * day) < 2.0
            } ?? false

            // Repeated hits (6 more times) must extend up to `createdAt + 90d` and NEVER exceed 90 days!
            for extraHit in 1...6 {
                clock.set(t0.addingTimeInterval(Double(15 + extraHit * 10) * day))
                await adjudicator.beginLockSession(sessionID: UUID())
                _ = await runAttempt(frames: [
                    FrameSpec(embedding: cVec),
                    FrameSpec(embedding: cVec),
                    FrameSpec(embedding: cVec),
                ])
            }
            await adjudicator.flushPendingDynamicRenewals()
            let persistedConfirmedAfterMaxHits = (try? vault.loadDynamicCategory(.confirmedDynamic, userID: userID))?.first
            let persistedHitRenewalOK = persistedConfirmedAfterMaxHits.map {
                $0.hitCount == 7 && abs($0.expiresAt.timeIntervalSince($0.createdAt) - 90.0 * day) < 2.0
            } ?? false
            let cMetaAfterMaxHits = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
                .first(where: { $0.source == .confirmedDynamic })
            let cappedAt90Days = (cMetaAfterMaxHits.map {
                $0.hitCount == 7 && abs($0.expiresAt.timeIntervalSince($0.createdAt) - 90.0 * day) < 2.0
            } ?? false) && persistedHitRenewalOK

            // Advance past Day 90 (`90d + 10s`): observation is expired -> no longer matches, and cleaner deletes it!
            clock.set(t0.addingTimeInterval(90.0 * day + 10.0))
            let after90Attempt = await runAttempt(frames: [
                FrameSpec(embedding: cVec),
                FrameSpec(embedding: cVec),
                FrameSpec(embedding: cVec),
            ])
            let purgedAtDay90 = await adjudicator.purgeExpiredDynamicObservations()
            let statusDay90 = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            let ok = initialTTLsOK
                && purgedAtDay15 == 1
                && (statusDay15?.confirmedDynamicCount == 1)
                && (statusDay15?.inferredDynamicCount == 0)
                && hit1.outcome.isUnlocked
                && extendedTo45Days
                && cappedAt90Days
                && !after90Attempt.outcome.isUnlocked
                && purgedAtDay90 == 1
                && (statusDay90?.totalDynamicCount == 0)
            record(
                "T7 TTL Expiration (30d/14d) + Hit Renewal (+TTL/2, Strictly Capped at 90d)",
                ok,
                "initialTTLsOK=\(initialTTLsOK) purgedDay15=\(purgedAtDay15) hit1Ext45d=\(extendedTo45Days) cap90d=\(cappedAt90Days) expiredNoMatch=\(!after90Attempt.outcome.isUnlocked) purgedDay90=\(purgedAtDay90)"
            )
        }

        // =========================================================================
        // T8 (Brief §7.8): Capacity overflow (`> 40` shared): deletes expired FIRST,
        //   then LRU by oldest `lastMatchedAt` (order explicitly verified)
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)
            let baseTime = clock.now()
            let day: TimeInterval = 86_400.0

            // 1. At Day 0: donate 2 `inferredDynamic` observations (`E1, E2`, TTL 14d -> expire at Day 14).
            var expiredIDs = Set<UUID>()
            for idx in 0..<2 {
                clock.set(baseTime.addingTimeInterval(Double(idx) * 60.0))
                await adjudicator.beginLockSession(sessionID: UUID())
                let v = VectorFactory.shifted(from: anchorA, orthoAxis: 120 + idx, targetCosine: 0.72)
                let u = await runAttempt(frames: [
                    FrameSpec(embedding: v),
                    FrameSpec(embedding: v),
                    FrameSpec(embedding: v),
                ])
                if case .unlocked(let r, _) = u.outcome,
                   case .donated(_, _, let obsID) = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: u.opID,
                    receipt: r,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                   ) {
                    expiredIDs.insert(obsID)
                }
            }

            // 2. At Day 2: commit 3 `confirmedDynamic` observations (`C_hit`, `C_lru1`, `C_lru2`)
            //    with distinct orthogonal vectors so we can hit `C_hit` later and verify `C_lru1`/`C_lru2` evict first!
            clock.set(baseTime.addingTimeInterval(2.0 * day))
            let vecHit = VectorFactory.shifted(from: anchorA, orthoAxis: 130, targetCosine: 0.44)
            let vecLRU1 = VectorFactory.shifted(from: anchorA, orthoAxis: 131, targetCosine: 0.44)
            let vecLRU2 = VectorFactory.shifted(from: anchorA, orthoAxis: 132, targetCosine: 0.44)

            // Commit each in its own 10-second-apart step (1 valid candidate + 2 far pads -> exact 1 observation)
            // so `createdAt` is strictly ordered:
            //   vecLRU1 (oldest) < vecHit (middle, will be hit at Day 15!) < vecLRU2 (3rd)
            let farPadT8 = VectorFactory.shifted(from: anchorA, orthoAxis: 452, targetCosine: 0.15)
            var idLRU1: UUID?
            var idHit: UUID?
            var idLRU2: UUID?
            for (offsetSec, vec, tag) in [(0.0, vecLRU1, 0), (10.0, vecHit, 1), (20.0, vecLRU2, 2)] {
                clock.set(baseTime.addingTimeInterval(2.0 * day + offsetSec))
                await adjudicator.beginLockSession(sessionID: UUID())
                let beforeIDs = Set((await adjudicator.dynamicObservationMetadataForVerification(userID: userID)).map(\.id))
                _ = await runAttempt(frames: [
                    FrameSpec(embedding: vec),
                    FrameSpec(embedding: farPadT8),
                    FrameSpec(embedding: farPadT8),
                ])
                _ = await adjudicator.confirmPendingUpdateWindow()
                let afterIDs = Set((await adjudicator.dynamicObservationMetadataForVerification(userID: userID)).map(\.id))
                let created = afterIDs.subtracting(beforeIDs)
                if tag == 0 { idLRU1 = created.first }
                if tag == 1 { idHit = created.first }
                if tag == 2 { idLRU2 = created.first }
            }

            // 3. Fill remaining 35 observations at Days 4..13 so total reaches exactly 40 (2 inferred + 38 confirmed).
            //    Use distinct axes `140...174` (cosine 0.44 to anchorA, orthogonal to previous axes).
            var fillAxis = 140
            while (await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })?.totalDynamicCount ?? 0) < 40 {
                let currentCount = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })?.totalDynamicCount ?? 0
                let needed = min(3, 40 - currentCount)
                clock.set(baseTime.addingTimeInterval(4.0 * day + Double(fillAxis - 140) * 3600.0))
                await adjudicator.beginLockSession(sessionID: UUID())
                var batch: [FrameSpec] = []
                for k in 0..<needed {
                    let v = VectorFactory.shifted(from: anchorA, orthoAxis: fillAxis + k, targetCosine: 0.44)
                    batch.append(FrameSpec(embedding: v))
                }
                while batch.count < 3 {
                    // Pad with far vector (< 0.35) so quorum reaches 3 without adding extra candidates!
                    let far = VectorFactory.shifted(from: anchorA, orthoAxis: 450, targetCosine: 0.15)
                    batch.append(FrameSpec(embedding: far))
                }
                fillAxis += needed
                _ = await runAttempt(frames: batch)
                _ = await adjudicator.confirmPendingUpdateWindow()
            }

            let countAtCap = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })?.totalDynamicCount ?? -1

            // 4. Advance to Day 15:
            //    - `E1, E2` (Day 0, TTL 14d) are NOW EXPIRED!
            //    - `C_lru1` (Day 2, 0s), `C_hit` (Day 2, 10s), `C_lru2` (Day 2, 20s) are LIVE!
            //    - Hit `vecHit` at Day 15 so `C_hit.lastMatchedAt = Day 15` (no longer LRU!).
            clock.set(baseTime.addingTimeInterval(15.0 * day))
            await adjudicator.beginLockSession(sessionID: UUID())
            let hitCheck = await runAttempt(frames: [
                FrameSpec(embedding: vecHit),
                FrameSpec(embedding: vecHit),
                FrameSpec(embedding: vecHit),
            ])

            // 5. At Day 15 + 1 min: commit 3 new `confirmedDynamic` observations (40 + 3 = 43 -> overflow by 3):
            //    - First MUST delete the 2 expired (`E1, E2`) -> leaves 41
            //    - Then MUST evict the single oldest LRU live observation -> MUST be `idLRU1` (Day 2, 0s)!
            //    - `idHit` (recently matched at Day 15) AND `idLRU2` (Day 2, 20s) MUST survive!
            clock.set(baseTime.addingTimeInterval(15.0 * day + 60.0))
            let expEventsBefore = agentEventsCollector.count(of: "observation_expired")
            let evictEventsBefore = agentEventsCollector.count(of: "observation_evicted")
            await adjudicator.beginLockSession(sessionID: UUID())
            let newV1 = VectorFactory.shifted(from: anchorA, orthoAxis: 220, targetCosine: 0.44)
            let newV2 = VectorFactory.shifted(from: anchorA, orthoAxis: 221, targetCosine: 0.44)
            let newV3 = VectorFactory.shifted(from: anchorA, orthoAxis: 222, targetCosine: 0.44)
            _ = await runAttempt(frames: [
                FrameSpec(embedding: newV1),
                FrameSpec(embedding: newV2),
                FrameSpec(embedding: newV3),
            ])
            _ = await adjudicator.confirmPendingUpdateWindow()

            let finalMeta = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
            let finalIDs = Set(finalMeta.map(\.id))
            let expEventsAfter = agentEventsCollector.count(of: "observation_expired")
            let evictEventsAfter = agentEventsCollector.count(of: "observation_evicted")

            let expiredRemoved = expiredIDs.count == 2 && expiredIDs.isDisjoint(with: finalIDs)
            let lru1Evicted = idLRU1.map { !finalIDs.contains($0) } ?? false
            let hitSurvived = idHit.map { finalIDs.contains($0) } ?? false
            let lru2Survived = idLRU2.map { finalIDs.contains($0) } ?? false

            let ok = countAtCap == 40
                && hitCheck.outcome.isUnlocked
                && finalMeta.count == 40
                && expiredRemoved
                && lru1Evicted
                && hitSurvived
                && lru2Survived
                && expEventsAfter > expEventsBefore
                && evictEventsAfter > evictEventsBefore
            record(
                "T8 Capacity Overflow (>40): Expired Deleted First, Then LRU by Oldest lastMatchedAt",
                ok,
                "atCap=\(countAtCap) afterOverflow=\(finalMeta.count) expiredRemoved=\(expiredRemoved) lru1Evicted=\(lru1Evicted) hitSurvived=\(hitSurvived) lru2Survived=\(lru2Survived)"
            )
        }

        // =========================================================================
        // T9 (Brief §7.9): `resetDynamic` wipes both categories with `static` hash
        //   unchanged; disabling master switch causes zero writes & opens no buffer
        // =========================================================================
        do {
            // Add 1 inferred observation too so BOTH confirmed & inferred are non-zero before resetDynamic.
            await adjudicator.beginLockSession(sessionID: UUID())
            let strongV = VectorFactory.shifted(from: anchorA, orthoAxis: 250, targetCosine: 0.72)
            let uPrep = await runAttempt(frames: [
                FrameSpec(embedding: strongV),
                FrameSpec(embedding: strongV),
                FrameSpec(embedding: strongV),
            ])
            if case .unlocked(let r, _) = uPrep.outcome {
                _ = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: uPrep.opID,
                    receipt: r,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
            }
            let statusBeforeReset = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })
            let hadBothCategories = (statusBeforeReset?.confirmedDynamicCount ?? 0) > 0
                && (statusBeforeReset?.inferredDynamicCount ?? 0) > 0

            let resetStatus = try? await adjudicator.resetDynamicObservations(userID: userID)
            let staticFileAfterReset = await adjudicator.staticTemplateFileSHA256Hex(userID: userID)
            let staticEmbedAfterReset = await adjudicator.staticTemplateBitwiseDigestHex(userID: userID)
            let confirmedDiskExists = FileManager.default.fileExists(atPath: vault.dynamicFileURL(for: userID, source: .confirmedDynamic).path)
            let inferredDiskExists = FileManager.default.fileExists(atPath: vault.dynamicFileURL(for: userID, source: .inferredDynamic).path)

            // Disable evolution master switch -> neither path writes AND no RAM update window opens!
            await adjudicator.updateRuntimePolicy(maxConsecutiveFailures: 100, templateEvolutionEnabled: false)
            await adjudicator.beginLockSession(sessionID: UUID())

            let opDisabledFail = UUID()
            try! await adjudicator.beginAuthenticationOperation(operationID: opDisabledFail)
            let windowOpenedWhileDisabled = await adjudicator.activeOperationUpdateWindowOpenForVerification(operationID: opDisabledFail)
            let nearV = VectorFactory.shifted(from: anchorA, orthoAxis: 260, targetCosine: 0.44)
            for idx in 0..<3 {
                _ = try! await adjudicator.submitProbeFrame(AdjudicationProbeFrame(
                    operationID: opDisabledFail,
                    frameIndex: idx,
                    timestamp: clock.now().timeIntervalSince1970 + Double(idx) * 0.05,
                    embedding: nearV,
                    rawQualityScore: 0.85,
                    poseDirection: .center,
                    antiSpoofingFramePassed: true,
                    detectionConfidence: 0.95,
                    captureQuality: 0.85,
                    isExtremePose: false,
                    detectedFaceCount: 1,
                    perFrameLivenessPassed: true
                ))
            }
            _ = await adjudicator.finalizeOperation(operationID: opDisabledFail, antiSpoofingVerified: true, spoofSuspected: false)
            let disabledConfirm = await adjudicator.confirmPendingUpdateWindow()

            let uDisabledSuccess = await runAttempt(frames: [
                FrameSpec(embedding: strongV),
                FrameSpec(embedding: strongV),
                FrameSpec(embedding: strongV),
            ])
            var disabledDonateSkipped = false
            if case .unlocked(let rD, _) = uDisabledSuccess.outcome {
                let dOut = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: uDisabledSuccess.opID,
                    receipt: rD,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .skipped = dOut { disabledDonateSkipped = true }
            }
            let statusAfterDisabled = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            // Re-enable master switch for hygiene.
            await adjudicator.updateRuntimePolicy(maxConsecutiveFailures: 100, templateEvolutionEnabled: true)

            let ok = hadBothCategories
                && (resetStatus?.totalDynamicCount == 0)
                && !confirmedDiskExists && !inferredDiskExists
                && staticFileAfterReset == initialStaticFileHash
                && staticEmbedAfterReset == initialStaticEmbeddingHash
                && !windowOpenedWhileDisabled
                && disabledConfirm == .noPendingWindow
                && disabledDonateSkipped
                && (statusAfterDisabled?.totalDynamicCount == 0)
            record(
                "T9 resetDynamic Clears Dynamic Only + Master Switch Off Blocks Both Paths & Buffers",
                ok,
                "hadBoth=\(hadBothCategories) resetZero=\(resetStatus?.totalDynamicCount == 0) filesRemoved=\(!confirmedDiskExists && !inferredDiskExists) noBufferWhenOff=\(!windowOpenedWhileDisabled) zeroWritesWhenOff=\(statusAfterDisabled?.totalDynamicCount == 0)"
            )
        }

        // =========================================================================
        // T10 (Brief §7.10): End-to-end static hash unchanged + all 7 audit events
        //   recorded with ZERO embedding leakage
        // =========================================================================
        do {
            let finalStaticFileHash = await adjudicator.staticTemplateFileSHA256Hex(userID: userID)
            let finalStaticEmbeddingHash = await adjudicator.staticTemplateBitwiseDigestHex(userID: userID)

            let requiredEvents = [
                "update_window_opened",
                "confirmation_committed",
                "confirmation_discarded",
                "donation_added",
                "observation_expired",
                "observation_evicted",
                "dynamic_reset",
            ]
            let missingEvents = requiredEvents.filter { agentEventsCollector.count(of: $0) == 0 }

            let agentLogText = (try? String(contentsOf: agentEventsCollector.logFileURL, encoding: .utf8)) ?? ""
            let evoLogText = (try? String(contentsOf: evolutionAuditLog.fileURL, encoding: .utf8)) ?? ""
            let combinedLogs = agentLogText + "\n" + evoLogText
            let lines = combinedLogs.split(separator: "\n")
            let maxLineLength = lines.map(\.count).max() ?? 0
            // 512 floats serialized would exceed 3,000+ chars per line and contain `"embedding"`
            let zeroEmbeddingLeak = !combinedLogs.contains("\"embedding\"")
                && !combinedLogs.contains("unitEmbedding")
                && maxLineLength < 1024

            let ok = finalStaticFileHash == initialStaticFileHash
                && finalStaticEmbeddingHash == initialStaticEmbeddingHash
                && missingEvents.isEmpty
                && zeroEmbeddingLeak
            record(
                "T10 End-to-End Static Hash Immutability + All 7 Audit Events (Zero Embedding Leak)",
                ok,
                "staticFileUnchanged=\(finalStaticFileHash == initialStaticFileHash) staticEmbedUnchanged=\(finalStaticEmbeddingHash == initialStaticEmbeddingHash) missingEvents=\(missingEvents) maxLogLine=\(maxLineLength) zeroEmbeddingLeak=\(zeroEmbeddingLeak)"
            )
        }

        // =========================================================================
        // T11 (Maintainer Ruling 1): External camera unlocks NEVER write or renew
        //   `inferredDynamic`, while manual confirmation (`confirmedDynamic`) stays active
        // =========================================================================
        do {
            _ = try? await adjudicator.resetDynamicObservations(userID: userID)

            // 11a: External camera `.certain` unlock succeeds, but `inferredDynamic` donation is skipped.
            await adjudicator.beginLockSession(sessionID: UUID())
            let extStrongProbe = VectorFactory.shifted(from: anchorA, orthoAxis: 210, targetCosine: 0.78)
            let extUnlock = await runAttempt(frames: [
                FrameSpec(embedding: extStrongProbe, cameraSource: .external),
                FrameSpec(embedding: extStrongProbe, cameraSource: .external),
                FrameSpec(embedding: extStrongProbe, cameraSource: .external),
            ])
            var extDonationSkipped = false
            if case .unlocked(let receipt, _) = extUnlock.outcome {
                let d = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: extUnlock.opID,
                    receipt: receipt,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .skipped(let reason) = d, reason == "external_camera_source" {
                    extDonationSkipped = true
                }
            }
            let statusAfterExtUnlock = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            // 11b: Apple display `.certain` unlock also skips `inferredDynamic` donation.
            await adjudicator.beginLockSession(sessionID: UUID())
            let dispUnlock = await runAttempt(frames: [
                FrameSpec(embedding: extStrongProbe, cameraSource: .appleDisplay),
                FrameSpec(embedding: extStrongProbe, cameraSource: .appleDisplay),
                FrameSpec(embedding: extStrongProbe, cameraSource: .appleDisplay),
            ])
            var dispDonationSkipped = false
            if case .unlocked(let receipt, _) = dispUnlock.outcome {
                let d = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: dispUnlock.opID,
                    receipt: receipt,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .skipped(let reason) = d, reason == "external_camera_source" {
                    dispDonationSkipped = true
                }
            }
            let statusAfterDispUnlock = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            // 11c: Seed an `inferredDynamic` via built-in unlock, then unlock via external camera matching that
            //      `inferredDynamic` -> external unlock MUST NOT renew/mutate its `hitCount` or `expiresAt`!
            await adjudicator.beginLockSession(sessionID: UUID())
            let builtInInfProbe = VectorFactory.shifted(from: anchorA, orthoAxis: 211, targetCosine: 0.62)
            let builtInUnlock = await runAttempt(frames: [
                FrameSpec(embedding: builtInInfProbe, cameraSource: .builtIn),
                FrameSpec(embedding: builtInInfProbe, cameraSource: .builtIn),
                FrameSpec(embedding: builtInInfProbe, cameraSource: .builtIn),
            ])
            var seededInferred = false
            if case .unlocked(let rBuiltIn, _) = builtInUnlock.outcome {
                let dBuiltIn = await adjudicator.commitTemplateEvolutionUpdate(
                    operationID: builtInUnlock.opID,
                    receipt: rBuiltIn,
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                if case .donated = dBuiltIn { seededInferred = true }
            }
            let metaBeforeExtMatch = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
                .first(where: { $0.source == .inferredDynamic })

            clock.advance(by: 3600.0)
            await adjudicator.beginLockSession(sessionID: UUID())
            let extMatchingInf = VectorFactory.shifted(from: builtInInfProbe, orthoAxis: 212, targetCosine: 0.92)
            let extInfUnlock = await runAttempt(frames: [
                FrameSpec(embedding: extMatchingInf, cameraSource: .external),
                FrameSpec(embedding: extMatchingInf, cameraSource: .external),
                FrameSpec(embedding: extMatchingInf, cameraSource: .external),
            ])
            await adjudicator.flushPendingDynamicRenewals()
            let metaAfterExtMatch = await adjudicator.dynamicObservationMetadataForVerification(userID: userID)
                .first(where: { $0.source == .inferredDynamic })
            let inferredNotRenewedByExternal = (metaBeforeExtMatch != nil)
                && (metaAfterExtMatch?.hitCount == metaBeforeExtMatch?.hitCount)
                && (metaAfterExtMatch?.expiresAt == metaBeforeExtMatch?.expiresAt)

            // 11d: External camera near-miss failure + manual password/Touch ID unlock STILL commits `confirmedDynamic`!
            await adjudicator.beginLockSession(sessionID: UUID())
            let extGrayProbe = VectorFactory.shifted(from: anchorA, orthoAxis: 213, targetCosine: 0.44)
            let extGrayFail = await runAttempt(frames: [
                FrameSpec(embedding: extGrayProbe, cameraSource: .external),
                FrameSpec(embedding: extGrayProbe, cameraSource: .external),
                FrameSpec(embedding: extGrayProbe, cameraSource: .external),
            ])
            clock.advance(by: 5.0)
            let extConfirmCommit = await adjudicator.confirmPendingUpdateWindow()
            var extConfirmedCommitted = false
            if case .committed(_, _, let count, _) = extConfirmCommit, count >= 1 {
                extConfirmedCommitted = true
            }
            let statusAfterExtConfirm = await adjudicator.templateEvolutionStatuses().first(where: { $0.userID == userID })

            let ok = extUnlock.outcome.isUnlocked
                && extDonationSkipped
                && (statusAfterExtUnlock?.inferredDynamicCount == 0)
                && dispUnlock.outcome.isUnlocked
                && dispDonationSkipped
                && (statusAfterDispUnlock?.inferredDynamicCount == 0)
                && seededInferred
                && extInfUnlock.outcome.isUnlocked
                && inferredNotRenewedByExternal
                && !extGrayFail.outcome.isUnlocked
                && extConfirmedCommitted
                && (statusAfterExtConfirm?.confirmedDynamicCount ?? 0) >= 1
            record(
                "T11 External Camera Disables inferredDynamic Donation & Renewal While Keeping confirmedDynamic",
                ok,
                "extSkip=\(extDonationSkipped) dispSkip=\(dispDonationSkipped) noRenew=\(inferredNotRenewedByExternal) extConfirmed=\(extConfirmedCommitted) counts=(c:\(statusAfterExtConfirm?.confirmedDynamicCount ?? -1),i:\(statusAfterExtConfirm?.inferredDynamicCount ?? -1))"
            )
        }

        let passedCount = results.filter(\.passed).count
        let failedCount = results.count - passedCount
        print("\n=== TemplateVault v2 Evolution Verification Summary: \(passedCount)/\(results.count) PASSED (\(failedCount) FAILED) ===")
        return failedCount == 0 ? 0 : 1
    }
}

@main
struct VerifyEvolutionMain {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            fputs("Usage: verify_evolution <workDir> <calibration_lut.json>\n", stderr)
            exit(2)
        }
        let workDir = URL(fileURLWithPath: args[1], isDirectory: true)
        let lutURL = URL(fileURLWithPath: args[2])
        let code = await TemplateEvolutionVerificationRunner.runAll(workDir: workDir, lutURL: lutURL)
        exit(code)
    }
}
