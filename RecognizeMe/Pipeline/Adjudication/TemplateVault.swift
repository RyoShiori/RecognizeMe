// SPDX-License-Identifier: GPL-3.0-only
//
//  TemplateVault.swift
//  RecognizeMe
//
//  Isolated encrypted biometric template vault belonging EXCLUSIVELY to the Adjudication module
//  (`RecognizeMe/Pipeline/Adjudication/`).
//
//  Security & versioning invariants:
//    - Dual-version encrypted storage:
//        1. Immutable original enrolled baseline (`template_<UUID>_original.enc`, key `template.<UUID>`,
//           with seamless legacy fallback reading `template_<UUID>.enc`). NEVER modified by evolution!
//        2. Separately versioned evolved template (`template_<UUID>_evolved.enc`, key `template.evolved.<UUID>`)
//           created & incremented only when all post-unlock evolution gates pass and anti-drift cosine
//           similarity to the immutable original stays `>= 0.85`.
//    - One-click rollback securely zero-overwrites and deletes `template_<UUID>_evolved.enc` + its Keychain key,
//      restoring the active template to the exact immutable original bit-for-bit.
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

    static let defaultService = "ryo.RecognizeMe.enrollment-crop-key"
    static let defaultAlgorithm = "AES-256-GCM"

    static func make(enrollmentID: UUID, service: String = defaultService) -> EnrollmentKeyReference {
        EnrollmentKeyReference(
            service: service,
            account: "enrollment.\(enrollmentID.uuidString)",
            algorithm: defaultAlgorithm
        )
    }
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
    init() {}

    private func itemStore(for reference: EnrollmentKeyReference) -> RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(service: reference.service, account: reference.account)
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
        guard status == errSecSuccess, var keyData = loadedData else {
            throw EnrollmentStorageError.keychainLoadFailed(status)
        }
        defer { RecognizeMeSecureMemory.zeroOut(&keyData) }
        guard keyData.count == 32 else {
            throw EnrollmentStorageError.keychainLoadFailed(status)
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

/// Per-bucket aggregated embedding and quality statistics stored inside the encrypted template.
nonisolated struct BucketTemplateEntry: Codable, Equatable, Sendable {
    let direction: FacePoseDirection
    /// Mean-aggregated then L2-normalized 512-dim embedding for this pose bucket.
    let aggregatedEmbedding: [Float]
    let sampleCount: Int
    let meanRawQualityScore: Float
    let meanCaptureQuality: Double
    let meanDetectionConfidence: Double
}

/// Versioned evolution metadata embedded inside an evolved `SealedIdentityTemplate`.
nonisolated struct TemplateEvolutionMetadata: Codable, Equatable, Sendable {
    let evolutionVersion: Int
    let totalUpdatesApplied: Int
    let lastUpdatedAt: Date?
    let lastUpdatedBucket: FacePoseDirection?
    let globalCosineToOriginal: Float
    let minBucketCosineToOriginal: Float
    let driftFloorReached: Bool
    let driftCosineFloor: Float

    static func originalBaseline(driftFloor: Float = 0.85) -> TemplateEvolutionMetadata {
        TemplateEvolutionMetadata(
            evolutionVersion: 0,
            totalUpdatesApplied: 0,
            lastUpdatedAt: nil,
            lastUpdatedBucket: nil,
            globalCosineToOriginal: 1.0,
            minBucketCosineToOriginal: 1.0,
            driftFloorReached: false,
            driftCosineFloor: driftFloor
        )
    }
}

/// Sealed enrolled identity template — created, stored, decrypted, and compared EXCLUSIVELY
/// inside `RecognizeMe/Pipeline/Adjudication/`.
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
    /// Evolution metadata (`nil` or `evolutionVersion == 0` on immutable original templates).
    let evolutionMetadata: TemplateEvolutionMetadata?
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
        evolutionMetadata: TemplateEvolutionMetadata? = nil,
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

    /// Deterministic SHA-256 hex digest of all bucket embeddings + global centroid (strictly inside Adjudication;
    /// used to verify exact bitwise equality on rollback without ever exposing raw embeddings!).
    func embeddingBitwiseSHA256Hex() -> String {
        var data = Data()
        for entry in bucketEntries.sorted(by: { $0.direction.rawValue < $1.direction.rawValue }) {
            var dirRaw = Int32(entry.direction.rawValue).littleEndian
            withUnsafeBytes(of: &dirRaw) { data.append(contentsOf: $0) }
            for v in entry.aggregatedEmbedding {
                var bits = v.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
        }
        for v in globalCentroidEmbedding {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Pair of immutable original template and optional versioned evolved template for one user.
nonisolated struct DualVersionTemplateRecord: Equatable, Sendable {
    let original: SealedIdentityTemplate
    let evolved: SealedIdentityTemplate?

    var userID: UUID { original.userID }
    var active: SealedIdentityTemplate { evolved ?? original }
}

nonisolated enum TemplateVaultError: Error, Equatable, Sendable {
    case vaultDirectoryUnavailable
    case insufficientEnrollmentSamples
    case encryptionFailed
    case decryptionFailed
    case templateNotFound
}

/// Isolated dual-version encrypted template store owned solely by `UnlockAdjudicator`.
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

    /// Aggregates per-bucket samples (`mean -> L2 normalize`), encrypts the immutable original baseline
    /// (`template_<UUID>_original.enc`), and removes any prior evolved artifact for this `userID`.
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

        // Group samples by pose bucket and compute mean + L2-normalized embedding per bucket.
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
            schemaVersion: 2,
            userID: userID,
            createdAt: Date(),
            providerID: providerID,
            usedFewerAngles: usedFewerAngles,
            totalSampleCount: entries.reduce(0) { $0 + $1.sampleCount },
            bucketEntries: entries,
            globalCentroidEmbedding: globalCentroid,
            evolutionMetadata: .originalBaseline(),
            faceRole: faceRole
        )

        try persistEncrypted(
            template,
            fileURL: originalTemplateFileURL(for: userID),
            keyRef: originalKeyReference(for: userID),
            aad: originalTemplateAAD(userID: userID)
        )
        // Clean up superseded evolved and v1 legacy artifacts only after the new original template is safely persisted.
        deleteEvolvedTemplateOnly(userID: userID)
        securelyDeleteFile(at: legacyTemplateFileURL(for: userID))
        return template
    }

    /// Persists a separately versioned evolved template (`template_<UUID>_evolved.enc`) with its own
    /// AES-256-GCM key and AAD, leaving `template_<UUID>_original.enc` completely untouched.
    func saveEvolvedTemplate(_ template: SealedIdentityTemplate) throws {
        try persistEncrypted(
            template,
            fileURL: evolvedTemplateFileURL(for: template.userID),
            keyRef: evolvedKeyReference(for: template.userID),
            aad: evolvedTemplateAAD(userID: template.userID)
        )
    }

    /// Loads all enrolled users as `(original, evolved?)` pairs, transparently supporting both
    /// v2 dual-version files (`template_<UUID>_original.enc`) and v1 legacy files (`template_<UUID>.enc`).
    func loadAllTemplatePairs() -> [DualVersionTemplateRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: vaultDirectoryURL, includingPropertiesForKeys: nil) else {
            return []
        }

        var userIDs = Set<UUID>()
        for url in files where url.lastPathComponent.hasPrefix("template_") && url.pathExtension == "enc" {
            let stem = url.deletingPathExtension().lastPathComponent
            let strippedPrefix = String(stem.dropFirst("template_".count))
            let uuidCandidate: String
            if strippedPrefix.hasSuffix("_original") {
                uuidCandidate = String(strippedPrefix.dropLast("_original".count))
            } else if strippedPrefix.hasSuffix("_evolved") {
                uuidCandidate = String(strippedPrefix.dropLast("_evolved".count))
            } else {
                uuidCandidate = strippedPrefix
            }
            if let uid = UUID(uuidString: uuidCandidate) {
                userIDs.insert(uid)
            }
        }

        var loaded: [DualVersionTemplateRecord] = []
        for uid in userIDs {
            if let pair = try? loadTemplatePair(userID: uid) {
                loaded.append(pair)
            }
        }
        return loaded
    }

    /// Returns the currently active template (`evolved ?? original`) for every enrolled user.
    func loadAllTemplates() -> [SealedIdentityTemplate] {
        loadAllTemplatePairs().map(\.active)
    }

    func loadTemplatePair(userID: UUID) throws -> DualVersionTemplateRecord {
        let original = try loadOriginalTemplate(userID: userID)
        let evolved = try? loadEvolvedTemplate(userID: userID)
        return DualVersionTemplateRecord(original: original, evolved: evolved)
    }

    func loadOriginalTemplate(userID: UUID) throws -> SealedIdentityTemplate {
        let origURL = originalTemplateFileURL(for: userID)
        if FileManager.default.fileExists(atPath: origURL.path) {
            return try openEncrypted(
                fileURL: origURL,
                keyRef: originalKeyReference(for: userID),
                aad: originalTemplateAAD(userID: userID)
            )
        }

        // Seamless backwards compatibility with v1 `template_<UUID>.enc` enrollments.
        let legacyURL = legacyTemplateFileURL(for: userID)
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            return try openEncrypted(
                fileURL: legacyURL,
                keyRef: originalKeyReference(for: userID),
                aad: legacyTemplateAAD(userID: userID)
            )
        }

        throw TemplateVaultError.templateNotFound
    }

    func loadEvolvedTemplate(userID: UUID) throws -> SealedIdentityTemplate {
        let evolvedURL = evolvedTemplateFileURL(for: userID)
        guard FileManager.default.fileExists(atPath: evolvedURL.path) else {
            throw TemplateVaultError.templateNotFound
        }
        return try openEncrypted(
            fileURL: evolvedURL,
            keyRef: evolvedKeyReference(for: userID),
            aad: evolvedTemplateAAD(userID: userID)
        )
    }

    func loadEncryptedTemplate(userID: UUID) throws -> SealedIdentityTemplate {
        try loadTemplatePair(userID: userID).active
    }

    /// One-click rollback: securely deletes the evolved artifact & its Keychain key and returns
    /// the untouched immutable original template directly from disk (guaranteed bitwise identical).
    func rollbackToOriginal(userID: UUID) throws -> SealedIdentityTemplate {
        let original = try loadOriginalTemplate(userID: userID)
        deleteEvolvedTemplateOnly(userID: userID)
        return original
    }

    func deleteEvolvedTemplateOnly(userID: UUID) {
        keyStore.deleteKey(for: evolvedKeyReference(for: userID))
        securelyDeleteFile(at: evolvedTemplateFileURL(for: userID))
    }

    func deleteTemplate(userID: UUID) {
        deleteEvolvedTemplateOnly(userID: userID)
        keyStore.deleteKey(for: originalKeyReference(for: userID))
        securelyDeleteFile(at: originalTemplateFileURL(for: userID))
        securelyDeleteFile(at: legacyTemplateFileURL(for: userID))
    }

    // MARK: - Private Encrypted Persistence

    private func openEncrypted(
        fileURL: URL,
        keyRef: EnrollmentKeyReference,
        aad: Data
    ) throws -> SealedIdentityTemplate {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw TemplateVaultError.templateNotFound
        }
        let key = try keyStore.loadKey(for: keyRef)
        let encrypted = try Data(contentsOf: fileURL)
        let box = try AES.GCM.SealedBox(combined: encrypted)
        let plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SealedIdentityTemplate.self, from: plaintext)
    }

    private func persistEncrypted(
        _ template: SealedIdentityTemplate,
        fileURL: URL,
        keyRef: EnrollmentKeyReference,
        aad: Data
    ) throws {
        try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: vaultDirectoryURL)

        // Reuse the existing key when updating an encrypted artifact (AES-GCM generates a fresh
        // random 96-bit nonce per seal) so a write failure never invalidates the prior ciphertext on disk.
        let symmetricKey: SymmetricKey
        let createdNewKey: Bool
        if let existingKey = try? keyStore.loadKey(for: keyRef) {
            symmetricKey = existingKey
            createdNewKey = false
        } else {
            symmetricKey = SymmetricKey(size: .bits256)
            createdNewKey = true
        }

        // Encode and seal strictly in memory BEFORE modifying Keychain or disk.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(template)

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

    private func originalTemplateFileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_original.enc")
    }

    private func evolvedTemplateFileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString)_evolved.enc")
    }

    private func legacyTemplateFileURL(for userID: UUID) -> URL {
        vaultDirectoryURL.appendingPathComponent("template_\(userID.uuidString).enc")
    }

    private func originalKeyReference(for userID: UUID) -> EnrollmentKeyReference {
        EnrollmentKeyReference(
            service: keychainService,
            account: "template.\(userID.uuidString)",
            algorithm: EnrollmentKeyReference.defaultAlgorithm
        )
    }

    private func evolvedKeyReference(for userID: UUID) -> EnrollmentKeyReference {
        EnrollmentKeyReference(
            service: keychainService,
            account: "template.evolved.\(userID.uuidString)",
            algorithm: EnrollmentKeyReference.defaultAlgorithm
        )
    }

    private func originalTemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template-original:\(userID.uuidString)".utf8)
    }

    private func evolvedTemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template-evolved:\(userID.uuidString)".utf8)
    }

    private func legacyTemplateAAD(userID: UUID) -> Data {
        Data("RecognizeMe:vault-template:\(userID.uuidString)".utf8)
    }
}

// MARK: - Privacy-Preserving Evolution Audit Log (Zero Images, Zero Embeddings)

nonisolated struct TemplateEvolutionAuditLog: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? RecognizeMeSharedPaths.templateEvolutionAuditLogFileURL
    }

    func append(_ record: TemplateEvolutionAuditRecord) {
        RecognizeMeJSONLLogger.appendSync(record, to: fileURL, sortedKeys: true)
    }

    func readRecentRecords(limit: Int = 50) -> [TemplateEvolutionAuditRecord] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n").suffix(max(1, limit))
        let decoder = JSONDecoder()
        return lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(TemplateEvolutionAuditRecord.self, from: data)
        }
    }
}
