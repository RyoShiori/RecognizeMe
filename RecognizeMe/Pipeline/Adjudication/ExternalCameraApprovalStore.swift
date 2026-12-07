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

    init(identity: CameraDeviceIdentity) {
        uniqueID = identity.uniqueID
        localizedName = identity.localizedName
        manufacturer = identity.manufacturer
        modelID = identity.modelID
        approvedAtISO8601 = RecognizeMeDateFormatting.iso8601String()
    }

    var summary: ExternalCameraApprovalSummary {
        ExternalCameraApprovalSummary(
            localizedName: localizedName,
            manufacturer: manufacturer,
            modelID: modelID,
            approvedAtISO8601: approvedAtISO8601
        )
    }
}

nonisolated enum ExternalCameraApprovalStoreError: Error, Equatable {
    case keychainReadFailed(OSStatus)
    case keychainWriteFailed(OSStatus)
    case keychainDeleteFailed(OSStatus)
    case invalidRecord
    case encodingFailed
}

/// Trust records are read and written only by `RecognizeMe.app`; Settings uses authenticated IPC.
nonisolated struct ExternalCameraApprovalStore: Sendable {
    static let service = "ryo.RecognizeMe.camera.external-approval"
    static let account = "approved-camera.v1"

    private var itemStore: RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(service: Self.service, account: Self.account)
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
