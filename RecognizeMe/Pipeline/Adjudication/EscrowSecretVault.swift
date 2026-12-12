// SPDX-License-Identifier: GPL-3.0-only
//
//  EscrowSecretVault.swift
//  RecognizeMe
//
//  Isolated password / unlock-secret escrow store belonging EXCLUSIVELY to the Adjudication module
//  (`RecognizeMe/Pipeline/Adjudication/`).
//
//  Security discipline:
//    - Password / unlock credentials live strictly in macOS Keychain under the Adjudicator's
//      private service namespace (`ryo.RecognizeMe.adjudicator.escrow`), local device-only
//      (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable = false`).
//    - Matching, Capture, and UI layers have ZERO direct access to this vault.
//

import Foundation
import Security

nonisolated enum EscrowVaultError: Error, Equatable, Sendable {
    case keychainWriteFailed(OSStatus)
    case keychainReadFailed(OSStatus)
    case secretNotConfigured
}

/// Private Keychain escrow store owned solely by `UnlockAdjudicator`.
nonisolated struct EscrowSecretVault: Sendable {
    let service: String
    let account: String
    private let keychainBackend: any RecognizeMeKeychainBackend

    static let defaultService = "ryo.RecognizeMe.adjudicator.escrow"
    static let defaultAccount = "unlock.convenience.escrow.v1"

    init(
        service: String = defaultService,
        account: String = defaultAccount,
        keychainBackend: any RecognizeMeKeychainBackend = SystemRecognizeMeKeychainBackend.shared
    ) {
        self.service = service
        self.account = account
        self.keychainBackend = keychainBackend
    }

    var escrowKeyTag: String {
        "\(service)::\(account)"
    }

    private var itemStore: RecognizeMeKeychainItemStore {
        RecognizeMeKeychainItemStore(service: service, account: account, backend: keychainBackend)
    }

    func storeSecret(_ secretData: Data, label: String = "RecognizeMe Unlock Escrow Secret") throws {
        let status = itemStore.upsert(secretData, label: label)
        guard status == errSecSuccess else {
            throw EscrowVaultError.keychainWriteFailed(status)
        }
    }

    func hasSecret() -> Bool {
        itemStore.exists()
    }

    /// Reads the escrowed secret strictly inside the Adjudication module upon verified unlock.
    func loadSecretInternal() throws -> Data {
        let (status, data) = itemStore.load()
        if status == errSecItemNotFound {
            throw EscrowVaultError.secretNotConfigured
        }
        guard status == errSecSuccess, let data else {
            throw EscrowVaultError.keychainReadFailed(status)
        }
        return data
    }

    func clearSecret() throws {
        try itemStore.deleteIfPresent()
    }
}
