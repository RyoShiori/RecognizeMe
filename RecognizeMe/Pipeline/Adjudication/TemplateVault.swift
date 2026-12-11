// SPDX-License-Identifier: GPL-3.0-only
//
//  TemplateVault.swift
//  RecognizeMe
//
//  Isolated encrypted biometric template vault belonging EXCLUSIVELY to the Adjudication module
//  (`RecognizeMe/Pipeline/Adjudication/`).
//
//  TemplateVault v2 storage architecture (three separated encrypted categories, static read-only):
//    1. `static` (`template_<UUID>_static.enc`, key `template.static.<UUID>`):
//         Enrollment 9-bucket means + global centroid. Strictly READ-ONLY for all template
//         evolution paths — enrollment (`aggregateAndSaveTemplate`) and one-time legacy vault
//         migration are the sole writers.
//    2. `confirmedDynamic` (`template_<UUID>_confirmed_dynamic.enc`, key `template.confirmed_dynamic.<UUID>`):
//         Individual 512-d unit observations committed via the authenticated manual-unlock
//         confirmation path (stored individually, NEVER averaged into static bucket means).
//    3. `inferredDynamic` (`template_<UUID>_inferred_dynamic.enc`, key `template.inferred_dynamic.<UUID>`):
//         Individual 512-d unit observations donated on `.certain` face-unlock success when the
//         winning reference is `static` or `confirmedDynamic` (anti-wandering invariant).
//
//  Security & migration invariants:
//    - All three stores use AES-256-GCM, `0600` atomic writes inside `0700` Vault directory, and
//      per-category macOS Keychain symmetric keys with domain-separated AAD.
//    - One-time legacy migration: if a user has legacy v1/v1.1 files (`_evolved.enc`, `_original.enc`,
//      or bare `.enc`) without `_static.enc`, the currently active merged mean (`_evolved ?? _original ?? legacy`)
//      is promoted whole into frozen `_static.enc`, verified readable, and legacy files/keys are securely deleted.
//    - `resetDynamic(userID:)` wipes `confirmedDynamic` and `inferredDynamic` only, NEVER touching `static`.
//    - Zero plaintext templates or images ever touch disk, and raw template embeddings NEVER leave
//      the Adjudication module.
//

import CryptoKit
import Foundation
import Security

// MARK: - Keychain Template Key Store

/// Non-sensitive pointer to a per-template AES-256-GCM key stored in macOS Keychain.
nonisolated struct EnrollmentKeyReference: Codable, Equatable, Hashable, Sendable {
    let service: String
    let account: String
    let algorithm: String

    static let defaultAlgorithm = "AES-256-GCM"
}

nonisolated enum EnrollmentStorageError: Error, Equatable, Sendable {
    case keychainStoreFailed(OSStatus)
    case keychainLoadFailed(OSStatus)
    case encryptionFailed
    case decryptionFailed
}

/// Abstraction over macOS Keychain storage for AES-256-GCM symmetric keys.
nonisolated protocol EnrollmentKeyStore: Sendable {
    func storeKey(_ key: SymmetricKey, for reference: EnrollmentKeyReference) throws
    func loadKey(for reference: EnrollmentKeyReference) throws -> SymmetricKey
    func deleteKey(for reference: EnrollmentKeyReference)
    func keyExists(for reference: EnrollmentKeyReference) -> Bool
}

/// Production macOS Keychain store (`kSecClassGenericPassword`, local device-only, never synced to iCloud).
/// Updates existing items in place (`SecItemUpdate`) before falling back to `SecItemAdd` so transient
/// Keychain errors never delete a working key.
nonisolated struct KeychainEnrollmentKeyStore: EnrollmentKeyStore {
    private let backend: any RecognizeMeKeychainBackend

    init(backend: any RecognizeMeKeychainBackend = SystemRecognizeMeKeychainBackend.shared) {
        self.backend = backend
    }

    private func itemStore(for reference: EnrollmentKeyReference) -> RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(service: reference.service, account: reference.account, backend: backend)
    }

    func storeKey(_ key: SymmetricKey, for reference: EnrollmentKeyReference) throws {
        var keyData = key.withUnsafeBytes { Data($0) }
        defer { RecognizeMeSecureMemory.zeroOut(&keyData) }

        let status = itemStore(for: reference).upsert(keyData, label: "RecognizeMe Template Key")
        guard status == errSecSuccess else {
            throw EnrollmentStorageError.keychainStoreFailed(status)
        }
    }

    func loadKey(for reference: EnrollmentKeyReference) throws -> SymmetricKey {
        let (status, loadedData) = itemStore(for: reference).load()
        guard status == errSecSuccess else {
            throw EnrollmentStorageError.keychainLoadFailed(status)
        }
        guard var keyData = loadedData else { throw EnrollmentStorageError.keychainLoadFailed(errSecDecode) }
        defer { RecognizeMeSecureMemory.zeroOut(&keyData) }
        guard keyData.count == 32 else {
            throw EnrollmentStorageError.keychainLoadFailed(errSecDecode)
        }
        return SymmetricKey(data: keyData)
    }

    func deleteKey(for reference: EnrollmentKeyReference) {
        _ = itemStore(for: reference).delete()
    }

    func keyExists(for reference: EnrollmentKeyReference) -> Bool {
        itemStore(for: reference).exists()
    }
}

// MARK: - Static Template & Dynamic Observation Schemas

/// Per-bucket aggregated embedding and quality statistics stored inside the read-only `static` template.
nonisolated struct BucketTemplateEntry: Codable, Equatable, Sendable {
    let direction: FacePoseDirection
    /// Mean-aggregated then L2-normalized 512-dim embedding for this pose bucket.
    let aggregatedEmbedding: [Float]
    let sampleCount: Int
    let meanRawQualityScore: Float
    let meanCaptureQuality: Double
    let meanDetectionConfidence: Double
}

/// Legacy v1.1 evolution metadata retained strictly for backwards-compatible decoding during
/// one-time migration to frozen `static`. Never written by TemplateVault v2.
nonisolated struct LegacyTemplateEvolutionMetadata: Codable, Equatable, Sendable {
    let evolutionVersion: Int?
    let totalUpdatesApplied: Int?
    let lastUpdatedAt: Date?
    let lastUpdatedBucket: FacePoseDirection?
    let globalCosineToOriginal: Float?
    let minBucketCosineToOriginal: Float?
    let driftFloorReached: Bool?
    let driftCosineFloor: Float?
}

/// Sealed `static` enrolled identity template — created, stored, decrypted, and compared EXCLUSIVELY
/// inside `RecognizeMe/Pipeline/Adjudication/`. Strictly read-only to all evolution paths.
nonisolated struct SealedIdentityTemplate: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let userID: UUID
    let createdAt: Date
    let providerID: String
    let usedFewerAngles: Bool
    let totalSampleCount: Int
    /// Per-bucket mean+L2-normalized embeddings (`center`, `N`, `E`, `S`, `W`, plus any diagonals).
    let bucketEntries: [BucketTemplateEntry]
    /// Global centroid across all bucket prototypes (L2-normalized) for fallback when pose is unlabeled.
    let globalCentroidEmbedding: [Float]
    /// Always `nil` on TemplateVault v2 static templates; decoded optionally only during legacy migration.
    let evolutionMetadata: LegacyTemplateEvolutionMetadata?
    /// Slot role for this enrolled face (`.primary` or `.alternate`; `nil` on legacy templates).
    let faceRole: EnrolledFaceRole?

    init(
        schemaVersion: Int,
        userID: UUID,
        createdAt: Date,
        providerID: String,
        usedFewerAngles: Bool,
        totalSampleCount: Int,
        bucketEntries: [BucketTemplateEntry],
        globalCentroidEmbedding: [Float],
        evolutionMetadata: LegacyTemplateEvolutionMetadata? = nil,
        faceRole: EnrolledFaceRole? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.userID = userID
        self.createdAt = createdAt
        self.providerID = providerID
        self.usedFewerAngles = usedFewerAngles
        self.totalSampleCount = totalSampleCount
        self.bucketEntries = bucketEntries
        self.globalCentroidEmbedding = globalCentroidEmbedding
        self.evolutionMetadata = evolutionMetadata
        self.faceRole = faceRole
    }

    var countsByDirection: [FacePoseDirection: Int] {
        var map: [FacePoseDirection: Int] = [:]
        for dir in FacePoseDirection.allCases { map[dir] = 0 }
        for entry in bucketEntries { map[entry.direction] = entry.sampleCount }
        return map
    }

    /// Deterministic SHA-256 hex digest of all static bucket embeddings + global centroid
    /// (strictly inside Adjudication; streamed directly into `SHA256` with zero heap copy).
    func embeddingBitwiseSHA256Hex() -> String {
        var hasher = SHA256()
        for entry in bucketEntries.sorted(by: { $0.direction.rawValue < $1.direction.rawValue }) {
            var dirRaw = Int32(entry.direction.rawValue).littleEndian
            withUnsafeBytes(of: &dirRaw) { hasher.update(bufferPointer: $0) }
            for v in entry.aggregatedEmbedding {
                var bits = v.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { hasher.update(bufferPointer: $0) }
            }
        }
        for v in globalCentroidEmbedding {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { hasher.update(bufferPointer: $0) }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Source category for a dynamic observation stored outside the read-only `static` template.
nonisolated enum DynamicObservationSource: String, Codable, Equatable, Hashable, Sendable {
    /// Committed when the user authenticates manually (password / Touch ID) within the confirmation window
    /// following a near-miss face-unlock failure. Participates in matching with unrestricted tier (equal to `static`).
    case confirmedDynamic
    /// Donated on `.certain` face-unlock success when the winning reference is `static` or `confirmedDynamic`.
    /// Prohibited from serving as the winning reference for subsequent donations (anti-wandering invariant).
    case inferredDynamic
}

/// Individual dynamic observation embedding persisted in `TemplateVault v2` (NEVER averaged into static means).
nonisolated struct DynamicFaceObservation: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    /// L2-normalized 512-d unit embedding vector.
    let embedding: [Float]
    let source: DynamicObservationSource
    let poseDirection: FacePoseDirection
    /// FacePrint raw confidence / quality score (`FacePrintOutput.confidence`).
    let facePrintConfidence: Float
    /// Capture-side Vision frame quality (`VNDetectFaceCaptureQualityRequest`, `0...1`).
    let frameQualityScore: Double
    /// Capture-side Vision face detection confidence (`0...1`).
    let detectionConfidence: Double
    let createdAt: Date
    var expiresAt: Date
    var lastMatchedAt: Date?
    var hitCount: Int

    /// Effective timestamp used for LRU eviction when capacity overflows (oldest `lastMatchedAt`, fallback `createdAt`).
    var lruTimestamp: Date {
        lastMatchedAt ?? createdAt
    }

    func isExpired(at now: Date) -> Bool {
        now >= expiresAt
    }
}

/// Encrypted per-category dynamic observation container written to `_confirmed_dynamic.enc` or `_inferred_dynamic.enc`.
nonisolated struct SealedDynamicCategoryStore: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let userID: UUID
    let source: DynamicObservationSource
    let updatedAt: Date
    let observations: [DynamicFaceObservation]
}

/// Complete three-category in-memory record for one enrolled user inside `UnlockAdjudicator`.
nonisolated struct UserTemplateVaultRecord: Equatable, Sendable {
    let staticTemplate: SealedIdentityTemplate
    var confirmedDynamic: [DynamicFaceObservation]
    var inferredDynamic: [DynamicFaceObservation]
    let migratedFromLegacy: Bool

    var userID: UUID { staticTemplate.userID }
    var totalDynamicCount: Int { confirmedDynamic.count + inferredDynamic.count }
}

nonisolated enum TemplateVaultError: Error, Equatable, Sendable {
    case vaultDirectoryUnavailable
    case insufficientEnrollmentSamples
    case encryptionFailed
    case decryptionFailed
    case templateNotFound
}

/// Safe to export. Paths identify the artifact category without disclosing a home path or face ID.
nonisolated struct VaultLoadFailure: Error, Equatable {
    let path: String
    let domain: String
    let code: Int
    var recordCount: Int?

    init(_ error: Error, path: String) {
        self.path = path
        switch error {
        case EnrollmentStorageError.keychainLoadFailed(let status), EnrollmentStorageError.keychainStoreFailed(let status):
            domain = NSOSStatusErrorDomain
            code = Int(status)
        default:
            let nsError = error as NSError
            domain = nsError.domain
            code = nsError.code
        }
    }

    var diagnostic: String {
        "path=\(path) domain=\(domain) code=\(code) records=\(recordCount.map(String.init) ?? "unknown")"
    }
}

// MARK: - Isolated Three-Category Encrypted Template Vault (TemplateVault v2)

/// Isolated three-category encrypted template store owned solely by `UnlockAdjudicator`.
///
/// Architectural isolation:
///   - `static` (`template_<UUID>_static.enc`) is ONLY written by `aggregateAndSaveTemplate` (enrollment)
///     and one-time legacy migration. No evolution method can write to `static`.
///   - `confirmedDynamic` (`template_<UUID>_confirmed_dynamic.enc`) and `inferredDynamic`
///     (`template_<UUID>_inferred_dynamic.enc`) are stored in separate AES-256-GCM files with distinct
///     Keychain keys and AAD tags.
nonisolated struct TemplateVault: Sendable {
    let vaultDirectoryURL: URL
    let keychainService: String
    private let keyStore: any EnrollmentKeyStore

    static let defaultKeychainService = "ryo.RecognizeMe.adjudicator.template-key"

    init(
        vaultDirectoryURL: URL? = nil,
        keychainService: String = defaultKeychainService,
        keyStore: any EnrollmentKeyStore = KeychainEnrollmentKeyStore()
    ) {
        self.vaultDirectoryURL = vaultDirectoryURL ?? RecognizeMeSharedPaths.vaultDirectoryURL
        self.keychainService = keychainService
        self.keyStore = keyStore
    }

    // MARK: - Enrollment Write Path (Sole Non-Migration Writer of `static`)

    /// Aggregates per-bucket enrollment samples (`mean -> L2 normalize`), seals the read-only `static`
    /// template (`template_<UUID>_static.enc`), clears any prior dynamic observations for this `userID`,
    /// and cleans up any superseded legacy artifacts.
    func aggregateAndSaveTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole = .primary
    ) throws -> SealedIdentityTemplate {
        guard !samples.isEmpty else {
            throw TemplateVaultError.insufficientEnrollmentSamples
        }

        var grouped: [FacePoseDirection: [EnrollmentFeatureSample]] = [:]
        for sample in samples {
            guard sample.embedding.count == FacePrintOutput.embeddingDimension else { continue }
            grouped[sample.direction, default: []].append(sample)
        }

        var entries: [BucketTemplateEntry] = []
        for direction in FacePoseDirection.allCases {
            guard let bucketSamples = grouped[direction], !bucketSamples.isEmpty else { continue }
            guard let meanVec = FacePrintVectorMath.meanAndNormalize(bucketSamples.map(\.embedding)) else {
                continue
            }
            let n = Float(bucketSamples.count)
            let meanRawQ = bucketSamples.reduce(Float(0)) { $0 + $1.rawQualityScore } / n
            let meanCapQ = bucketSamples.reduce(0.0) { $0 + $1.captureQuality } / Double(bucketSamples.count)
            let meanDetC = bucketSamples.reduce(0.0) { $0 + $1.detectionConfidence } / Double(bucketSamples.count)

            entries.append(BucketTemplateEntry(
                direction: direction,
                aggregatedEmbedding: meanVec,
                sampleCount: bucketSamples.count,
                meanRawQualityScore: meanRawQ,
                meanCaptureQuality: meanCapQ,
                meanDetectionConfidence: meanDetC
            ))
        }

        guard !entries.isEmpty,
              let globalCentroid = FacePrintVectorMath.meanAndNormalize(entries.map(\.aggregatedEmbedding)) else {
            throw TemplateVaultError.insufficientEnrollmentSamples
        }

        let template = SealedIdentityTemplate(
            schemaVersion: 3,
            userID: userID,
            createdAt: Date(),
            providerID: providerID,
            usedFewerAngles: usedFewerAngles,
            totalSampleCount: entries.reduce(0) { $0 + $1.sampleCount },
            bucketEntries: entries,
            globalCentroidEmbedding: globalCentroid,
            evolutionMetadata: nil,
            faceRole: faceRole
        )

        try persistEncryptedPayload(
            template,
            fileURL: staticTemplateFileURL(for: userID),
            keyRef: staticKeyReference(for: userID),
            aad: staticTemplateAAD(userID: userID)
        )
        // Re-enrollment establishes a clean baseline: remove prior dynamic observations & any legacy files.
        resetDynamic(userID: userID)
        cleanupLegacyFilesAndKeys(userID: userID)
        return template
    }

    /// Restores a previously sealed `static` template snapshot during transactional enrollment rollback
    /// (e.g., if persisting an external camera Keychain approval fails right after template replacement).
    func restoreStaticTemplate(_ template: SealedIdentityTemplate) throws {
        try persistEncryptedPayload(
            template,
            fileURL: staticTemplateFileURL(for: template.userID),
            keyRef: staticKeyReference(for: template.userID),
            aad: staticTemplateAAD(userID: template.userID)
        )
    }

    // MARK: - Dynamic Observation Persistence (NEVER Touches `static`)

    /// Persists the `confirmedDynamic` observation list for `userID` to its isolated encrypted file.
    /// Deletes the file & key cleanly if `observations` is empty. NEVER touches `static`.
    func saveConfirmedDynamic(
        _ observations: [DynamicFaceObservation],
        for userID: UUID,
        updatedAt: Date = Date()
    ) throws {
        try saveDynamicCategory(
            observations,
            source: .confirmedDynamic,
            for: userID,
            updatedAt: updatedAt
        )
    }

    /// Persists the `inferredDynamic` observation list for `userID` to its isolated encrypted file.
    /// Deletes the file & key cleanly if `observations` is empty. NEVER touches `static`.
    func saveInferredDynamic(
        _ observations: [DynamicFaceObservation],
        for userID: UUID,
        updatedAt: Date = Date()
    ) throws {
        try saveDynamicCategory(
            observations,
            source: .inferredDynamic,
            for: userID,
            updatedAt: updatedAt
        )
    }

    private func saveDynamicCategory(
        _ observations: [DynamicFaceObservation],
        source: DynamicObservationSource,
        for userID: UUID,
        updatedAt: Date
    ) throws {
        let fileURL = dynamicFileURL(for: userID, source: source)
        let keyRef = dynamicKeyReference(for: userID, source: source)
        let aad = dynamicAAD(userID: userID, source: source)

        let filtered = observations.filter {
            $0.source == source && $0.embedding.count == FacePrintOutput.embeddingDimension
        }

        if filtered.isEmpty {
            keyStore.deleteKey(for: keyRef)
            securelyDeleteFile(at: fileURL)
            return
        }

        let payload = SealedDynamicCategoryStore(
            schemaVersion: 2,
            userID: userID,
            source: source,
            updatedAt: updatedAt,
            observations: filtered
        )
        try persistEncryptedPayload(payload, fileURL: fileURL, keyRef: keyRef, aad: aad)
    }

    /// One-click dynamic reset: securely deletes both `confirmedDynamic` and `inferredDynamic`
    /// encrypted files and their Keychain keys. Strictly NEVER touches `static`.
    func resetDynamic(userID: UUID) {
        keyStore.deleteKey(for: dynamicKeyReference(for: userID, source: .confirmedDynamic))
        securelyDeleteFile(at: dynamicFileURL(for: userID, source: .confirmedDynamic))
        keyStore.deleteKey(for: dynamicKeyReference(for: userID, source: .inferredDynamic))
        securelyDeleteFile(at: dynamicFileURL(for: userID, source: .inferredDynamic))
    }

    // MARK: - Loading & One-Time Legacy Migration

    /// Loads all enrolled user records (`static` + `confirmedDynamic` + `inferredDynamic`).
    /// Pass `allowLegacyMigration: false` on strictly read-only / audit paths (`--status`) so
    /// unmigrated legacy v1/v1.1 files never trigger disk or Keychain writes.
    func loadAllUserRecords(allowLegacyMigration: Bool = true) throws(VaultLoadFailure) -> [UserTemplateVaultRecord] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: vaultDirectoryURL, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return []
        } catch {
            throw VaultLoadFailure(error, path: "Vault/")
        }

        var userIDs = Set<UUID>()
        for url in files where url.lastPathComponent.hasPrefix("template_") && url.pathExtension == "enc" {
            guard let uid = Self.extractUserID(fromVaultFilename: url.lastPathComponent) else {
                throw VaultLoadFailure(CocoaError(.fileReadCorruptFile), path: "Vault/template_*.enc")
            }
            userIDs.insert(uid)
        }

        do {
            return try userIDs.sorted(by: { $0.uuidString < $1.uuidString }).map {
                try loadUserRecord(userID: $0, allowLegacyMigration: allowLegacyMigration)
            }
        } catch {
            var failure = error as? VaultLoadFailure ?? VaultLoadFailure(error, path: "Vault/template_*_static.enc")
            failure.recordCount = userIDs.count
            throw failure
        }
    }

    /// Loads a single user's three-category vault record, migrating legacy templates to frozen `static` once if allowed.
    func loadUserRecord(userID: UUID, allowLegacyMigration: Bool = true) throws -> UserTemplateVaultRecord {
        let (staticTemplate, migrated) = try loadOrMigrateStaticTemplate(
            userID: userID,
            allowLegacyMigration: allowLegacyMigration
        )
        let confirmed = try loadDynamicCategory(.confirmedDynamic, userID: userID)
        let inferred = try loadDynamicCategory(.inferredDynamic, userID: userID)
        return UserTemplateVaultRecord(
            staticTemplate: staticTemplate,
            confirmedDynamic: confirmed,
            inferredDynamic: inferred,
            migratedFromLegacy: migrated
        )
    }

    /// Read-only loader for `static` template (runs one-time legacy migration only when allowed and `_static.enc` does not exist).
    func loadStaticTemplate(userID: UUID, allowLegacyMigration: Bool = true) throws -> SealedIdentityTemplate {
        try loadOrMigrateStaticTemplate(userID: userID, allowLegacyMigration: allowLegacyMigration).template
    }

    /// Compatibility helper returning every enrolled user's read-only `static` template.
    func loadAllTemplates() throws -> [SealedIdentityTemplate] {
        try loadAllUserRecords().map(\.staticTemplate)
    }

    /// Compatibility helper returning a single user's read-only `static` template.
    func loadEncryptedTemplate(userID: UUID) throws -> SealedIdentityTemplate {
        try loadStaticTemplate(userID: userID)
    }

    /// Loads one dynamic observation category (`confirmedDynamic` or `inferredDynamic`) for `userID`.
    func loadDynamicCategory(
        _ source: DynamicObservationSource,
        userID: UUID
    ) throws -> [DynamicFaceObservation] {
        let fileURL = dynamicFileURL(for: userID, source: source)
        guard let store = try openEncryptedPayloadIfPresent(
            SealedDynamicCategoryStore.self,
            fileURL: fileURL,
            keyRef: dynamicKeyReference(for: userID, source: source),
            aad: dynamicAAD(userID: userID, source: source)
        ) else { return [] }
        return store.observations.compactMap { obs -> DynamicFaceObservation? in
            guard obs.source == source, obs.embedding.count == FacePrintOutput.embeddingDimension else {
                return nil
            }
            // Enforce unit-norm invariant at the vault load boundary so runtime matching can
            // safely use fast `dotSimilarityUnit` without recomputing vector norms on every frame.
            let (unit, norm) = FacePrintVectorMath.l2Normalize(obs.embedding)
            guard norm > FacePrintVectorMath.l2NormEpsilon else { return nil }
            if abs(norm - 1.0) <= 1e-3 {
                return obs
            }
            return DynamicFaceObservation(
                id: obs.id,
                embedding: unit,
                source: obs.source,
                poseDirection: obs.poseDirection,
                facePrintConfidence: obs.facePrintConfidence,
                frameQualityScore: obs.frameQualityScore,
                detectionConfidence: obs.detectionConfidence,
                createdAt: obs.createdAt,
                expiresAt: obs.expiresAt,
                lastMatchedAt: obs.lastMatchedAt,
                hitCount: obs.hitCount
            )
        }
    }

    /// Permanently deletes an enrolled user's `static`, `confirmedDynamic`, `inferredDynamic`,
    /// and any legacy encrypted files + Keychain keys.
    func deleteTemplate(userID: UUID) {
        resetDynamic(userID: userID)
        keyStore.deleteKey(for: staticKeyReference(for: userID))
        securelyDeleteFile(at: staticTemplateFileURL(for: userID))
        cleanupLegacyFilesAndKeys(userID: userID)
    }

    // MARK: - Immutability Verification Helpers (Strictly Digest-Only)

    /// Returns the SHA-256 hex digest of the raw encrypted bytes of `template_<UUID>_static.enc` on disk.
    /// Used to verify byte-for-byte immutability of the on-disk `static` artifact across evolution runs.
    func staticTemplateFileSHA256Hex(userID: UUID) -> String? {
        let url = staticTemplateFileURL(for: userID)
        guard let bytes = try? Data(contentsOf: url) else { return nil }
        let digest = SHA256.hash(data: bytes)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func staticTemplateFileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_static.enc")
    }

    func dynamicFileURL(for userID: UUID, source: DynamicObservationSource) -> URL {
        switch source {
        case .confirmedDynamic:
            return vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_confirmed_dynamic.enc")
        case .inferredDynamic:
            return vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_inferred_dynamic.enc")
        }
    }

    // MARK: - One-Time Legacy Migration (`v1 / v1.1` -> Frozen `static`)

    private func loadOrMigrateStaticTemplate(
        userID: UUID,
        allowLegacyMigration: Bool
    ) throws -> (template: SealedIdentityTemplate, migratedFromLegacy: Bool) {
        let staticURL = staticTemplateFileURL(for: userID)
        if let tpl = try openEncryptedPayloadIfPresent(
            SealedIdentityTemplate.self,
            fileURL: staticURL,
            keyRef: staticKeyReference(for: userID),
            aad: staticTemplateAAD(userID: userID)
        ) {
            return (tpl, false)
        }

        guard allowLegacyMigration else {
            throw TemplateVaultError.templateNotFound
        }

        // Legacy migration: historical EMA updates merged into the active mean cannot be separated
        // back into individual observations. Promote the currently active legacy mean
        // (evolved, original, then v1 in order of presence) as the new
        // frozen `static` template, verify readability, and securely remove superseded legacy files.
        guard let sourceTemplate = try openLegacyEvolvedTemplate(userID: userID)
            ?? openLegacyOriginalTemplate(userID: userID)
            ?? openLegacyV1Template(userID: userID) else {
            throw TemplateVaultError.templateNotFound
        }

        let frozenStatic = SealedIdentityTemplate(
            schemaVersion: 3,
            userID: sourceTemplate.userID,
            createdAt: sourceTemplate.createdAt,
            providerID: sourceTemplate.providerID,
            usedFewerAngles: sourceTemplate.usedFewerAngles,
            totalSampleCount: sourceTemplate.totalSampleCount,
            bucketEntries: sourceTemplate.bucketEntries,
            globalCentroidEmbedding: sourceTemplate.globalCentroidEmbedding,
            evolutionMetadata: nil,
            faceRole: sourceTemplate.faceRole
        )

        try persistEncryptedPayload(
            frozenStatic,
            fileURL: staticURL,
            keyRef: staticKeyReference(for: userID),
            aad: staticTemplateAAD(userID: userID)
        )

        // Verify the newly written static file decrypts cleanly before removing legacy files/keys.
        let verified: SealedIdentityTemplate = try openEncryptedPayload(
            SealedIdentityTemplate.self,
            fileURL: staticURL,
            keyRef: staticKeyReference(for: userID),
            aad: staticTemplateAAD(userID: userID)
        )
        cleanupLegacyFilesAndKeys(userID: userID)
        return (verified, true)
    }

    private func openLegacyEvolvedTemplate(userID: UUID) throws -> SealedIdentityTemplate? {
        try openEncryptedPayloadIfPresent(
            SealedIdentityTemplate.self,
            fileURL: legacyEvolvedFileURL(for: userID),
            keyRef: legacyEvolvedKeyReference(for: userID),
            aad: legacyEvolvedTemplateAAD(userID: userID)
        )
    }

    private func openLegacyOriginalTemplate(userID: UUID) throws -> SealedIdentityTemplate? {
        try openEncryptedPayloadIfPresent(
            SealedIdentityTemplate.self,
            fileURL: legacyOriginalFileURL(for: userID),
            keyRef: legacyOriginalKeyReference(for: userID),
            aad: legacyOriginalTemplateAAD(userID: userID)
        )
    }

    private func openLegacyV1Template(userID: UUID) throws -> SealedIdentityTemplate? {
        try openEncryptedPayloadIfPresent(
            SealedIdentityTemplate.self,
            fileURL: legacyV1FileURL(for: userID),
            keyRef: legacyOriginalKeyReference(for: userID),
            aad: legacyV1TemplateAAD(userID: userID)
        )
    }

    private func cleanupLegacyFilesAndKeys(userID: UUID) {
        keyStore.deleteKey(for: legacyEvolvedKeyReference(for: userID))
        keyStore.deleteKey(for: legacyOriginalKeyReference(for: userID))
        securelyDeleteFile(at: legacyEvolvedFileURL(for: userID))
        securelyDeleteFile(at: legacyOriginalFileURL(for: userID))
        securelyDeleteFile(at: legacyV1FileURL(for: userID))
    }

    // MARK: - Private Encrypted Persistence

    private func openEncryptedPayload<T: Decodable>(
        _ type: T.Type,
        fileURL: URL,
        keyRef: EnrollmentKeyReference,
        aad: Data
    ) throws -> T {
        guard let value = try openEncryptedPayloadIfPresent(type, fileURL: fileURL, keyRef: keyRef, aad: aad) else {
            throw TemplateVaultError.templateNotFound
        }
        return value
    }

    private func openEncryptedPayloadIfPresent<T: Decodable>(
        _ type: T.Type, fileURL: URL, keyRef: EnrollmentKeyReference, aad: Data
    ) throws -> T? {
        do {
            // A full dynamic category contains 40 × 512 floats. Leave room for legacy JSON encodings.
            let encrypted = try RecognizeMeSecureFileIO.loadBoundedRegularFile(at: fileURL, maxBytes: 8 * 1024 * 1024)
            let key = try keyStore.loadKey(for: keyRef)
            let box = try AES.GCM.SealedBox(combined: encrypted)
            var plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
            defer { RecognizeMeSecureMemory.zeroOut(&plaintext) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(type, from: plaintext)
        } catch POSIXError.ENOENT {
            return nil
        } catch {
            let filename = fileURL.lastPathComponent
            let id = Self.extractUserID(fromVaultFilename: filename)
            let category = id.map { filename.replacingOccurrences(of: $0.uuidString, with: "*") } ?? "template_*.enc"
            throw VaultLoadFailure(error, path: "Vault/" + category)
        }
    }

    private func persistEncryptedPayload<T: Encodable>(
        _ value: T,
        fileURL: URL,
        keyRef: EnrollmentKeyReference,
        aad: Data
    ) throws {
        try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: vaultDirectoryURL)

        // Reuse the existing key when updating an encrypted artifact (AES-GCM generates a fresh
        // random 96-bit nonce per seal) so a write failure never invalidates the prior ciphertext on disk.
        let symmetricKey: SymmetricKey
        let createdNewKey: Bool
        do {
            symmetricKey = try keyStore.loadKey(for: keyRef)
            createdNewKey = false
        } catch EnrollmentStorageError.keychainLoadFailed(errSecItemNotFound) {
            symmetricKey = SymmetricKey(size: .bits256)
            createdNewKey = true
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var plaintext = try encoder.encode(value)
        defer { RecognizeMeSecureMemory.zeroOut(&plaintext) }

        let sealed = try AES.GCM.seal(
            plaintext,
            using: symmetricKey,
            authenticating: aad
        )
        guard let combined = sealed.combined else {
            throw TemplateVaultError.encryptionFailed
        }

        if createdNewKey {
            try keyStore.storeKey(symmetricKey, for: keyRef)
        }

        do {
            try RecognizeMeSecureFileIO.writePrivateAtomic(combined, to: fileURL)
        } catch {
            if createdNewKey {
                keyStore.deleteKey(for: keyRef)
            }
            throw error
        }
    }

    private func securelyDeleteFile(at fileURL: URL) {
        RecognizeMeSecureFileIO.securelyDeleteFile(at: fileURL)
    }

    // MARK: - Filenames, Key References & AAD Tags

    static func extractUserID(fromVaultFilename filename: String) -> UUID? {
        RecognizeMeVaultFileName.parse(filename)?.userID
    }

    private func legacyOriginalFileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_original.enc")
    }

    private func legacyEvolvedFileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_evolved.enc")
    }

    private func legacyV1FileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString).enc")
    }

    private func staticKeyReference(for userID: UUID) -> EnrollmentKeyReference {
        EnrollmentKeyReference(
            service: keychainService,
            account: "template.static.\(userID.uuidString)",
            algorithm: EnrollmentKeyReference.defaultAlgorithm
        )
    }

    private func dynamicKeyReference(
        for userID: UUID,
        source: DynamicObservationSource
    ) -> EnrollmentKeyReference {
        let prefix: String
        switch source {
        case .confirmedDynamic:
            prefix = "template.confirmed_dynamic."
        case .inferredDynamic:
            prefix = "template.inferred_dynamic."
        }
        return EnrollmentKeyReference(
            service: keychainService,
            account: "\(prefix)\(userID.uuidString)",
            algorithm: EnrollmentKeyReference.defaultAlgorithm
        )
    }

    private func legacyOriginalKeyReference(for userID: UUID) -> EnrollmentKeyReference {
        EnrollmentKeyReference(
            service: keychainService,
            account: "template.\(userID.uuidString)",
            algorithm: EnrollmentKeyReference.defaultAlgorithm
        )
    }

    private func legacyEvolvedKeyReference(for userID: UUID) -> EnrollmentKeyReference {
        EnrollmentKeyReference(
            service: keychainService,
            account: "template.evolved.\(userID.uuidString)",
            algorithm: EnrollmentKeyReference.defaultAlgorithm
        )
    }

    private func staticTemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template-static:\(userID.uuidString)".utf8)
    }

    private func dynamicAAD(userID: UUID, source: DynamicObservationSource) -> Data {
        switch source {
        case .confirmedDynamic:
            return Data("RecognizeMe:vault-template-confirmed-dynamic:\(userID.uuidString)".utf8)
        case .inferredDynamic:
            return Data("RecognizeMe:vault-template-inferred-dynamic:\(userID.uuidString)".utf8)
        }
    }

    private func legacyOriginalTemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template-original:\(userID.uuidString)".utf8)
    }

    private func legacyEvolvedTemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template-evolved:\(userID.uuidString)".utf8)
    }

    private func legacyV1TemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template:\(userID.uuidString)".utf8)
    }
}

// MARK: - Privacy-Preserving Evolution Audit Log (Zero Images, Zero Embeddings)

nonisolated struct TemplateEvolutionAuditLog: Sendable {
    let fileURL: URL
    /// Production defaults to asynchronous background writes (`false`) so lock-screen adjudication
    /// never blocks on JSONL disk I/O; verification suites pass `true` for immediate read-back.
    let synchronous: Bool

    init(fileURL: URL? = nil, synchronous: Bool = false) {
        self.fileURL = fileURL ?? RecognizeMeSharedPaths.templateEvolutionAuditLogFileURL
        self.synchronous = synchronous
    }

    func append(_ record: TemplateEvolutionAuditRecord) {
        if synchronous {
            RecognizeMeJSONLLogger.appendSync(record, to: fileURL, sortedKeys: true)
        } else {
            RecognizeMeJSONLLogger.appendAsync(record, to: fileURL, sortedKeys: true)
        }
    }

    func appendBatch(_ records: [TemplateEvolutionAuditRecord]) {
        if synchronous {
            RecognizeMeJSONLLogger.appendBatchSync(records, to: fileURL, sortedKeys: true)
        } else {
            RecognizeMeJSONLLogger.appendBatchAsync(records, to: fileURL, sortedKeys: true)
        }
    }

    func readRecentRecords(limit: Int = 50) -> [TemplateEvolutionAuditRecord] {
        if !synchronous {
            RecognizeMeJSONLLogger.flush()
        }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n").suffix(max(1, limit))
        let decoder = JSONDecoder()
        return lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(TemplateEvolutionAuditRecord.self, from: data)
        }
    }
}
