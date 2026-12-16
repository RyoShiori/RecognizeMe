// SPDX-License-Identifier: GPL-3.0-only
//
//  InMemoryKeychainBackend.swift
//  RecognizeMe Test Support
//
//  Thread-safe in-memory `RecognizeMeKeychainBackend` mock for standalone verification suites.
//  Ensures verification binaries NEVER read, write, or delete items in the real macOS Keychain.
//

import Foundation
import Security

nonisolated final class InMemoryKeychainBackend: RecognizeMeKeychainBackend, @unchecked Sendable {
    struct Key: Hashable, Equatable {
        let service: String
        let account: String
    }

    struct StoredItem: Equatable {
        let data: Data
        let label: String
    }

    struct Snapshot: Equatable {
        let dpItems: [Key: StoredItem]
        let legacyItems: [Key: StoredItem]
    }

    private let lock = NSLock()
    private var dpItems: [Key: StoredItem] = [:]
    private var legacyItems: [Key: StoredItem] = [:]

    var simulateMissingEntitlement: Bool = false
    /// Models an unprofiled binary whose upfront entitlement check reports Data Protection unavailable
    /// (`isDataProtectionAvailableOnProcess == false`), unifying reads, writes, and migration onto legacy login Keychain.
    var simulateUnentitledProcess: Bool = false
    var failDPUpsert: Bool = false
    var failDPLoad: Bool = false
    var failDPDelete: Bool = false
    var corruptDPVerifyRead: Bool = false
    var failLegacyDelete: Bool = false
    var failLegacyUpsert: Bool = false

    var isDataProtectionAvailableOnProcess: Bool {
        lock.withLock { !simulateUnentitledProcess }
    }

    private var _dpLoadCount = 0
    private var _legacyLoadCount = 0
    private var _dpExistsCount = 0
    private var _legacyExistsCount = 0
    private var _dpUpsertCount = 0
    private var _legacyUpsertCount = 0
    private var _dpDeleteCount = 0
    private var _legacyDeleteCount = 0
    private var _listAccountsCount = 0

    var totalWriteOps: Int {
        lock.withLock { _dpUpsertCount + _legacyUpsertCount + _dpDeleteCount + _legacyDeleteCount }
    }

    var totalReadOps: Int {
        lock.withLock { _dpLoadCount + _legacyLoadCount + _dpExistsCount + _legacyExistsCount + _listAccountsCount }
    }

    var totalOps: Int {
        totalWriteOps + totalReadOps
    }

    func seed(service: String, account: String, data: Data, label: String, dataProtection: Bool) {
        lock.withLock {
            let key = Key(service: service, account: account)
            if dataProtection {
                dpItems[key] = StoredItem(data: data, label: label)
            } else {
                legacyItems[key] = StoredItem(data: data, label: label)
            }
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(dpItems: dpItems, legacyItems: legacyItems) }
    }

    func resetCounters() {
        lock.withLock {
            _dpLoadCount = 0
            _legacyLoadCount = 0
            _dpExistsCount = 0
            _legacyExistsCount = 0
            _dpUpsertCount = 0
            _legacyUpsertCount = 0
            _dpDeleteCount = 0
            _legacyDeleteCount = 0
            _listAccountsCount = 0
        }
    }

    func loadData(service: String, account: String, dataProtection: Bool) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            if dataProtection {
                if simulateUnentitledProcess { return (errSecMissingEntitlement, nil) }
                _dpLoadCount += 1
                if simulateMissingEntitlement { return (errSecMissingEntitlement, nil) }
                if failDPLoad { return (errSecAuthFailed, nil) }
                guard let item = dpItems[Key(service: service, account: account)] else {
                    return (errSecItemNotFound, nil)
                }
                if corruptDPVerifyRead {
                    return (errSecSuccess, Data("CORRUPTED".utf8))
                }
                return (errSecSuccess, item.data)
            } else {
                _legacyLoadCount += 1
                guard let item = legacyItems[Key(service: service, account: account)] else {
                    return (errSecItemNotFound, nil)
                }
                return (errSecSuccess, item.data)
            }
        }
    }

    func exists(service: String, account: String, dataProtection: Bool) -> OSStatus {
        lock.withLock {
            if dataProtection {
                if simulateUnentitledProcess { return errSecMissingEntitlement }
                _dpExistsCount += 1
                if simulateMissingEntitlement { return errSecMissingEntitlement }
                return dpItems[Key(service: service, account: account)] != nil ? errSecSuccess : errSecItemNotFound
            } else {
                _legacyExistsCount += 1
                return legacyItems[Key(service: service, account: account)] != nil ? errSecSuccess : errSecItemNotFound
            }
        }
    }

    func upsert(service: String, account: String, data: Data, label: String, dataProtection: Bool) -> OSStatus {
        lock.withLock {
            if dataProtection {
                if simulateUnentitledProcess { return errSecMissingEntitlement }
                _dpUpsertCount += 1
                if simulateMissingEntitlement { return errSecMissingEntitlement }
                if failDPUpsert { return errSecAuthFailed }
                dpItems[Key(service: service, account: account)] = StoredItem(data: data, label: label)
                return errSecSuccess
            } else {
                _legacyUpsertCount += 1
                if failLegacyUpsert { return errSecAuthFailed }
                legacyItems[Key(service: service, account: account)] = StoredItem(data: data, label: label)
                return errSecSuccess
            }
        }
    }

    func delete(service: String, account: String, dataProtection: Bool) -> OSStatus {
        lock.withLock {
            if dataProtection {
                if simulateUnentitledProcess { return errSecMissingEntitlement }
                _dpDeleteCount += 1
                if simulateMissingEntitlement { return errSecMissingEntitlement }
                if failDPDelete { return errSecAuthFailed }
                return dpItems.removeValue(forKey: Key(service: service, account: account)) != nil
                    ? errSecSuccess
                    : errSecItemNotFound
            } else {
                _legacyDeleteCount += 1
                if failLegacyDelete { return errSecAuthFailed }
                return legacyItems.removeValue(forKey: Key(service: service, account: account)) != nil
                    ? errSecSuccess
                    : errSecItemNotFound
            }
        }
    }

    func listAccounts(service: String, dataProtection: Bool) -> (status: OSStatus, entries: [RecognizeMeKeychainAccountEntry]) {
        lock.withLock {
            if dataProtection && simulateUnentitledProcess {
                return (errSecMissingEntitlement, [])
            }
            _listAccountsCount += 1
            if dataProtection && simulateMissingEntitlement {
                return (errSecMissingEntitlement, [])
            }
            let map = dataProtection ? dpItems : legacyItems
            let entries = map
                .filter { $0.key.service == service }
                .sorted { $0.key.account < $1.key.account }
                .map { RecognizeMeKeychainAccountEntry(account: $0.key.account, label: $0.value.label) }
            return (errSecSuccess, entries)
        }
    }
}
