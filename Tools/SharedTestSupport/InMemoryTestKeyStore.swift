// SPDX-License-Identifier: GPL-3.0-only
//
//  InMemoryTestKeyStore.swift
//  RecognizeMe — Shared Isolated In-Memory KeyStore for Verification Harnesses
//
//  Replaces live macOS Keychain access in standalone CLI harnesses so automated
//  tests never read, modify, or prompt for the user's real Keychain items.
//

import CryptoKit
import Foundation
import Security

nonisolated final class InMemoryTestKeyStore: EnrollmentKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: SymmetricKey] = [:]

    private func mapKey(_ ref: EnrollmentKeyReference) -> String {
        "\(ref.service)::\(ref.account)"
    }

    func storeKey(_ key: SymmetricKey, for reference: EnrollmentKeyReference) throws {
        lock.withLock { keys[mapKey(reference)] = key }
    }

    func loadKey(for reference: EnrollmentKeyReference) throws -> SymmetricKey {
        try lock.withLock {
            guard let k = keys[mapKey(reference)] else {
                throw EnrollmentStorageError.keychainLoadFailed(errSecItemNotFound)
            }
            return k
        }
    }

    func deleteKey(for reference: EnrollmentKeyReference) {
        lock.withLock { _ = keys.removeValue(forKey: mapKey(reference)) }
    }

    func keyExists(for reference: EnrollmentKeyReference) -> Bool {
        lock.withLock { keys[mapKey(reference)] != nil }
    }
}
