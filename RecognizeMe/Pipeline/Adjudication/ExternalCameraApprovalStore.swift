// SPDX-License-Identifier: GPL-3.0-only
//
//  ExternalCameraApprovalStore.swift
//  RecognizeMe
//
//  App-owned device-local trust record for the physical external camera selected at enrollment.
//

import Foundation
import Security

nonisolated struct ExternalCameraApprovalRecord: Codable, Equatable, Sendable {
    let uniqueID: String
    let localizedName: String
    let manufacturer: String?
    let modelID: String
    let approvedAtISO8601: String

    init(
        uniqueID: String,
        localizedName: String,
        manufacturer: String? = nil,
        modelID: String,
        approvedAtISO8601: String = RecognizeMeDateFormatting.iso8601String()
    ) {
        self.uniqueID = uniqueID
        self.localizedName = localizedName
        self.manufacturer = ExternalCameraMatchIdentity.normalizedManufacturer(manufacturer)
        self.modelID = modelID
        self.approvedAtISO8601 = approvedAtISO8601
    }

    private enum CodingKeys: String, CodingKey {
        case uniqueID, localizedName, manufacturer, modelID, approvedAtISO8601
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let uniqueID = try container.decode(String.self, forKey: .uniqueID)
        let localizedName = try container.decode(String.self, forKey: .localizedName)
        let manufacturer = try container.decodeIfPresent(String.self, forKey: .manufacturer)
        let modelID = try container.decode(String.self, forKey: .modelID)
        let approvedAtISO8601 = try container.decode(String.self, forKey: .approvedAtISO8601)
        self.init(
            uniqueID: uniqueID,
            localizedName: localizedName,
            manufacturer: manufacturer,
            modelID: modelID,
            approvedAtISO8601: approvedAtISO8601
        )
    }

    init(identity: CameraDeviceIdentity) {
        self.init(
            uniqueID: identity.uniqueID,
            localizedName: identity.localizedName,
            manufacturer: identity.manufacturer,
            modelID: identity.modelID
        )
    }

    var matchIdentity: ExternalCameraMatchIdentity {
        ExternalCameraMatchIdentity(
            uniqueID: uniqueID,
            modelID: modelID,
            manufacturer: manufacturer
        )
    }

    var summary: ExternalCameraApprovalSummary {
        ExternalCameraApprovalSummary(
            localizedName: localizedName,
            manufacturer: manufacturer,
            modelID: modelID,
            approvedAtISO8601: approvedAtISO8601
        )
    }

    var sanitizedModelID: String {
        CameraDeviceIdentity.sanitizeAuditToken(modelID)
    }

    var uniqueIDAuditHash: String {
        CameraDeviceIdentity.auditHash(forUniqueID: uniqueID)
    }
}

nonisolated enum ExternalCameraApprovalStoreError: Error, Equatable, Sendable {
    case keychainReadFailed(OSStatus)
    case keychainWriteFailed(OSStatus)
    case keychainDeleteFailed(OSStatus)
    case invalidRecord
    case encodingFailed
}

/// Trust records are read and written only by `RecognizeMe.app`; Settings uses authenticated IPC.
/// Supports injecting `RecognizeMeKeychainBackend` (matching `EscrowSecretVault` and `TemplateVault`)
/// so automated verification suites run strictly against in-memory mocks without touching system Keychain.
nonisolated struct ExternalCameraApprovalStore: Sendable {
    static let defaultService = "ryo.RecognizeMe.camera.external-approval"
    static let defaultAccount = "approved-camera.v1"
    static let service = defaultService
    static let account = defaultAccount

    let service: String
    let account: String
    private let keychainBackend: any RecognizeMeKeychainBackend

    init(
        service: String = defaultService,
        account: String = defaultAccount,
        keychainBackend: any RecognizeMeKeychainBackend = SystemRecognizeMeKeychainBackend.shared
    ) {
        self.service = service
        self.account = account
        self.keychainBackend = keychainBackend
    }

    private var itemStore: RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(
            service: service,
            account: account,
            backend: keychainBackend
        )
    }

    func load() throws -> ExternalCameraApprovalRecord? {
        let result = itemStore.load()
        if result.status == errSecItemNotFound {
            return nil
        }
        guard result.status == errSecSuccess, let data = result.data else {
            throw ExternalCameraApprovalStoreError.keychainReadFailed(result.status)
        }
        guard let record = try? JSONDecoder().decode(ExternalCameraApprovalRecord.self, from: data),
              !record.uniqueID.isEmpty,
              !record.localizedName.isEmpty else {
            throw ExternalCameraApprovalStoreError.invalidRecord
        }
        return record
    }

    func save(_ record: ExternalCameraApprovalRecord) throws {
        guard !record.uniqueID.isEmpty, !record.localizedName.isEmpty else {
            throw ExternalCameraApprovalStoreError.invalidRecord
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(record)
        } catch {
            throw ExternalCameraApprovalStoreError.encodingFailed
        }
        let status = itemStore.upsert(data, label: "RecognizeMe Approved External Camera")
        guard status == errSecSuccess else {
            throw ExternalCameraApprovalStoreError.keychainWriteFailed(status)
        }
    }

    func revoke() throws {
        let status = itemStore.delete()
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ExternalCameraApprovalStoreError.keychainDeleteFailed(status)
        }
    }
}
