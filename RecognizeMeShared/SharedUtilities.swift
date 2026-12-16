// SPDX-License-Identifier: GPL-3.0-only
//
//  SharedUtilities.swift
//  RecognizeMeShared
//
//  Low-overhead shared formatting, transient buffer scrubbing, Keychain item CRUD,
//  private atomic file I/O, secure file deletion, and bounded asynchronous JSONL
//  logging helpers shared across `RecognizeMe` and `RecognizeMeSettings`.
//

import Darwin
import Foundation
import Security
import Synchronization

// MARK: - Thread-Safe Cached ISO-8601 Date Formatting

nonisolated enum RecognizeMeDateFormatting {
    private static let formatter = Mutex<ISO8601DateFormatter>(ISO8601DateFormatter())

    static func iso8601String(from date: Date = Date()) -> String {
        formatter.withLock { $0.string(from: date) }
    }
}

// MARK: - Continuous Monotonic Clock (Sleep-Inclusive, Immune to Wall-Clock Rollback)

nonisolated enum RecognizeMeMonotonicClock {
    /// Returns continuous monotonic seconds (`CLOCK_MONOTONIC_RAW`, matching `mach_continuous_time`),
    /// which advances during system sleep and is unaffected by wall-clock or NTP adjustments.
    /// Returns `nil` only if the kernel clock call fails; security gates MUST fail closed on `nil`.
    static func continuousSeconds() -> TimeInterval? {
        var ts = timespec()
        guard clock_gettime(CLOCK_MONOTONIC_RAW, &ts) == 0 else {
            return nil
        }
        let seconds = Double(ts.tv_sec) + (Double(ts.tv_nsec) / 1_000_000_000.0)
        guard seconds.isFinite, seconds >= 0.0 else {
            return nil
        }
        return seconds
    }
}

// MARK: - Secure Transient Buffer Scrubbing (memset_s)

nonisolated enum RecognizeMeSecureMemory {
    /// Overwrites every byte of `data` in place with zeros via `memset_s`, then resets `data` to empty.
    static func zeroOut(_ data: inout Data) {
        data.withUnsafeMutableBytes { buf in
            if let ptr = buf.baseAddress, !buf.isEmpty {
                _ = memset_s(ptr, buf.count, 0, buf.count)
            }
        }
        data = Data()
    }

    /// Overwrites every byte of `array` in place with zeros via `memset_s`.
    static func zeroOut<T>(_ array: inout [T], removeAll: Bool = false) {
        array.withUnsafeMutableBytes { buf in
            if let ptr = buf.baseAddress, !buf.isEmpty {
                _ = memset_s(ptr, buf.count, 0, buf.count)
            }
        }
        if removeAll {
            array.removeAll(keepingCapacity: false)
        }
    }

    /// If `cfData` resides in writable task memory, zeroes its backing buffer in place via `memset_s`
    /// so bridged `SecItemCopyMatching` `CFData` allocations never leave plaintext copies after CoW.
    static func scrubCFDataIfWritable(_ cfData: CFData) {
        let length = CFDataGetLength(cfData)
        guard length > 0, let base = CFDataGetBytePtr(cfData) else { return }
        var regionAddr = vm_address_t(UInt(bitPattern: base))
        var regionSize: vm_size_t = 0
        var info = vm_region_basic_info_data_64_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size
        )
        var objectName: mach_port_t = 0
        let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: Int32.self, capacity: Int(count)) { rebound in
                vm_region_64(
                    mach_task_self_,
                    &regionAddr,
                    &regionSize,
                    VM_REGION_BASIC_INFO_64,
                    rebound,
                    &count,
                    &objectName
                )
            }
        }
        guard kr == KERN_SUCCESS, (info.protection & VM_PROT_WRITE) != 0 else { return }
        let endAddr = vm_address_t(UInt(bitPattern: base)) + vm_address_t(length)
        guard endAddr <= regionAddr + regionSize else { return }
        _ = memset_s(UnsafeMutableRawPointer(mutating: base), length, 0, length)
    }

    /// Overwrites every inner array's bytes with zeros via `memset_s` and drops all outer storage.
    static func zeroOutNested<T>(_ slices: inout [[T]]) {
        for idx in slices.indices {
            zeroOut(&slices[idx])
        }
        slices.removeAll(keepingCapacity: false)
    }
}

// MARK: - Device-Local Generic-Password Keychain Item Store & Explicit One-Time Legacy Migration

nonisolated struct RecognizeMeKeychainAccountEntry: Equatable, Hashable, Sendable {
    let account: String
    let label: String?
}

/// Low-level Keychain store abstraction enabling deterministic, zero-real-Keychain verification
/// of pure-read behavior, write counts, and one-time Data Protection Keychain migration.
nonisolated protocol RecognizeMeKeychainBackend: Sendable {
    /// Whether the current binary's code-signing entitlements authorize the macOS Data Protection Keychain.
    var isDataProtectionAvailableOnProcess: Bool { get }
    func loadData(service: String, account: String, dataProtection: Bool) -> (status: OSStatus, data: Data?)
    func exists(service: String, account: String, dataProtection: Bool) -> OSStatus
    func upsert(service: String, account: String, data: Data, label: String, dataProtection: Bool) -> OSStatus
    func delete(service: String, account: String, dataProtection: Bool) -> OSStatus
    func listAccounts(service: String, dataProtection: Bool) -> (status: OSStatus, entries: [RecognizeMeKeychainAccountEntry])
    func purgeStaleLegacyDuplicate(service: String, account: String)
}

extension RecognizeMeKeychainBackend {
    nonisolated var isDataProtectionAvailableOnProcess: Bool { true }

    nonisolated func purgeStaleLegacyDuplicate(service: String, account: String) {
        _ = delete(service: service, account: account, dataProtection: false)
    }
}

/// Read-only diagnostic summary distinguishing whether a Keychain miss/failure consulted
/// both stores (confirming the item is genuinely absent) or only a single store.
nonisolated enum RecognizeMeKeychainLookupDiagnostic: Equatable, Sendable {
    /// Both Data Protection Keychain and legacy login Keychain are accounted for and neither holds the item
    /// (e.g., DP unentitled `-34018` + legacy `-25300`, or entitled DP `-25300` + read-only legacy probe `-25300`).
    case checkedBothStoresAbsent(dpStatus: OSStatus, legacyStatus: OSStatus)
    /// Only one store was authoritative/queried when the miss or error occurred
    /// (e.g., entitled DP `-25300` while an unmigrated legacy item exists, or a single-store error like `-25308`).
    case checkedSingleStoreMissed(queriedStore: String, alternateStoreState: String)

    var logToken: String {
        switch self {
        case .checkedBothStoresAbsent(let dpStatus, let legacyStatus):
            return "both_stores_absent(dp=\(dpStatus),legacy=\(legacyStatus))"
        case .checkedSingleStoreMissed(let queriedStore, let alternateStoreState):
            return "single_store_missed(queried=\(queriedStore),alt=\(alternateStoreState))"
        }
    }
}

/// Production Security.framework Keychain backend with upfront entitlement inspection and per-process
/// caching of `-34018` (`errSecMissingEntitlement`) so unprofiled / ad-hoc builds deterministically
/// unify reads, writes, deletes, and migration checks onto the login file-based Keychain from process start,
/// plus per-item legacy-cleanup tracking to avoid redundant file-keychain `SecItemDelete` IPC on writes.
nonisolated final class SystemRecognizeMeKeychainBackend: RecognizeMeKeychainBackend, Sendable {
    static let shared = SystemRecognizeMeKeychainBackend()

    private struct ItemKey: Hashable, Sendable {
        let service: String
        let account: String
    }

    private let cachedDataProtectionSupport: Mutex<Bool?>
    private let cleanedLegacyKeys = Mutex<Set<ItemKey>>([])

    /// Evaluates whether a binary's code-signing entitlements authorize the macOS Data Protection Keychain.
    /// `secd` grants Data Protection Keychain access only when at least one non-empty access group is declared
    /// via `com.apple.application-identifier`, `application-identifier`, or `keychain-access-groups`.
    static func hasDataProtectionKeychainEntitlement(
        entitlementValueProvider: (String) -> Any?
    ) -> Bool {
        for key in ["com.apple.application-identifier", "application-identifier"] {
            if let value = entitlementValueProvider(key) as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        if let groups = entitlementValueProvider("keychain-access-groups") as? [String],
           groups.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        return false
    }

    static func currentProcessHasDataProtectionKeychainEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else {
            return false
        }
        return hasDataProtectionKeychainEntitlement { key in
            SecTaskCopyValueForEntitlement(task, key as CFString, nil)
        }
    }

    init(
        hasDataProtectionEntitlement: Bool = SystemRecognizeMeKeychainBackend.currentProcessHasDataProtectionKeychainEntitlement()
    ) {
        self.cachedDataProtectionSupport = Mutex<Bool?>(hasDataProtectionEntitlement ? nil : false)
    }

    var shouldTryDataProtectionKeychain: Bool {
        cachedDataProtectionSupport.withLock { $0 != false }
    }

    var isDataProtectionAvailableOnProcess: Bool {
        shouldTryDataProtectionKeychain
    }

    /// Updates cached Data Protection Keychain capability from a Security.framework result.
    /// Note: on macOS 27.3 unprofiled builds, `SecItemCopyMatching(DP=true)` returns `-25300`
    /// (`errSecItemNotFound`) while `SecItemAdd(DP=true)` returns `-34018` (`errSecMissingEntitlement`).
    /// Never promote `cachedDataProtectionSupport` to `true` on `errSecItemNotFound`.
    func recordDataProtectionProbeStatus(_ status: OSStatus) {
        if status == errSecMissingEntitlement {
            cachedDataProtectionSupport.withLock { $0 = false }
        } else if status == errSecSuccess {
            cachedDataProtectionSupport.withLock {
                if $0 == nil {
                    $0 = true
                }
            }
        }
    }

    private func makeBaseQuery(service: String, account: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        }
        return query
    }

    func loadData(service: String, account: String, dataProtection: Bool) -> (status: OSStatus, data: Data?) {
        if dataProtection && !shouldTryDataProtectionKeychain {
            return (errSecMissingEntitlement, nil)
        }
        var query = makeBaseQuery(service: service, account: account, dataProtection: dataProtection)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if dataProtection {
            recordDataProtectionProbeStatus(status)
        }
        guard status == errSecSuccess, let rawItem = item, CFGetTypeID(rawItem) == CFDataGetTypeID() else {
            return (status, nil)
        }
        let cfData = rawItem as! CFData
        let length = CFDataGetLength(cfData)
        var ownedCopy = Data(count: max(0, length))
        if length > 0, let src = CFDataGetBytePtr(cfData) {
            ownedCopy.withUnsafeMutableBytes { dst in
                if let dstBase = dst.baseAddress {
                    memcpy(dstBase, src, length)
                }
            }
        }
        RecognizeMeSecureMemory.scrubCFDataIfWritable(cfData)
        return (status, ownedCopy)
    }

    func exists(service: String, account: String, dataProtection: Bool) -> OSStatus {
        if dataProtection && !shouldTryDataProtectionKeychain {
            return errSecMissingEntitlement
        }
        var query = makeBaseQuery(service: service, account: account, dataProtection: dataProtection)
        query[kSecReturnAttributes as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if dataProtection {
            recordDataProtectionProbeStatus(status)
        }
        return status
    }

    func upsert(service: String, account: String, data: Data, label: String, dataProtection: Bool) -> OSStatus {
        if dataProtection && !shouldTryDataProtectionKeychain {
            return errSecMissingEntitlement
        }
        let matchQuery = makeBaseQuery(service: service, account: account, dataProtection: dataProtection)
        let updateAttributes: [String: Any] = [
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus != errSecItemNotFound {
            if dataProtection {
                recordDataProtectionProbeStatus(updateStatus)
            } else if updateStatus == errSecSuccess {
                _ = cleanedLegacyKeys.withLock { $0.remove(ItemKey(service: service, account: account)) }
            }
            return updateStatus
        }

        var addQuery = matchQuery
        addQuery[kSecAttrLabel as String] = label
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if dataProtection {
            recordDataProtectionProbeStatus(addStatus)
        } else if addStatus == errSecSuccess {
            _ = cleanedLegacyKeys.withLock { $0.remove(ItemKey(service: service, account: account)) }
        }
        return addStatus
    }

    func purgeStaleLegacyDuplicate(service: String, account: String) {
        let key = ItemKey(service: service, account: account)
        let alreadyCleaned = cleanedLegacyKeys.withLock { $0.contains(key) }
        guard !alreadyCleaned else { return }
        let status = delete(service: service, account: account, dataProtection: false)
        if status == errSecSuccess || status == errSecItemNotFound {
            _ = cleanedLegacyKeys.withLock { $0.insert(key) }
        }
    }

    func delete(service: String, account: String, dataProtection: Bool) -> OSStatus {
        if dataProtection && !shouldTryDataProtectionKeychain {
            return errSecMissingEntitlement
        }
        let status = SecItemDelete(makeBaseQuery(service: service, account: account, dataProtection: dataProtection) as CFDictionary)
        if dataProtection {
            recordDataProtectionProbeStatus(status)
        }
        return status
    }

    func listAccounts(service: String, dataProtection: Bool) -> (status: OSStatus, entries: [RecognizeMeKeychainAccountEntry]) {
        if dataProtection && !shouldTryDataProtectionKeychain {
            return (errSecMissingEntitlement, [])
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if dataProtection {
            recordDataProtectionProbeStatus(status)
        }
        if status == errSecItemNotFound {
            return (errSecSuccess, [])
        }
        guard status == errSecSuccess, let rawResult = result else {
            return (status, [])
        }
        let dicts: [[String: Any]]
        if let arr = rawResult as? [[String: Any]] {
            dicts = arr
        } else if let single = rawResult as? [String: Any] {
            dicts = [single]
        } else {
            return (errSecDecode, [])
        }
        var entries: [RecognizeMeKeychainAccountEntry] = []
        var seen = Set<String>()
        for dict in dicts {
            guard let account = dict[kSecAttrAccount as String] as? String, !account.isEmpty else {
                continue
            }
            if seen.insert(account).inserted {
                let label = dict[kSecAttrLabel as String] as? String
                entries.append(RecognizeMeKeychainAccountEntry(account: account, label: label))
            }
        }
        return (errSecSuccess, entries)
    }

    func purgeService(_ service: String, dataProtection: Bool) throws {
        if dataProtection && !shouldTryDataProtectionKeychain {
            return
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        }
        while true {
            let status = SecItemDelete(query as CFDictionary)
            if dataProtection { recordDataProtectionProbeStatus(status) }
            if status == errSecItemNotFound || (dataProtection && status == errSecMissingEntitlement) { return }
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
    }
}

/// Reusable CRUD wrapper for local `kSecClassGenericPassword` Keychain items (`kSecAttrSynchronizable = false`).
/// Prefers the SEP-backed macOS Data Protection Keychain (`kSecUseDataProtectionKeychain = true`,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) whenever the binary carries a provisioned
/// `com.apple.application-identifier` entitlement, and falls back to local file-keychain storage
/// strictly when `-34018` (`errSecMissingEntitlement`) indicates an unprofiled/ad-hoc build.
///
/// Read paths (`load()` and `exists()`) are strictly read-only: they NEVER trigger implicit legacy
/// migration or perform Keychain writes/deletes. Legacy file-keychain migration runs exclusively via
/// `RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(...)` during explicit startup/upgrade.
nonisolated struct RecognizeMeKeychainItemStore: Sendable {
    let service: String
    let account: String
    private let backend: any RecognizeMeKeychainBackend

    init(
        service: String,
        account: String,
        backend: any RecognizeMeKeychainBackend = SystemRecognizeMeKeychainBackend.shared
    ) {
        self.service = service
        self.account = account
        self.backend = backend
    }

    static let allRecognizeMeServices: [String] = [
        "ryo.RecognizeMe.adjudicator.escrow",
        "ryo.RecognizeMe.adjudicator.lockout",
        "ryo.RecognizeMe.adjudicator.template-key",
        "ryo.RecognizeMe.capture.sample-key",
        "ryo.RecognizeMe.enrollment-crop-key",
        "ryo.RecognizeMe.camera.external-approval",
    ]

    /// Purges all items across every `RecognizeMe` Keychain service namespace from both the Data Protection
    /// Keychain and the legacy file-based Keychain (must execute inside `RecognizeMe.app` for ACL ownership).
    static func purgeAllRecognizeMeServices() throws {
        let system = SystemRecognizeMeKeychainBackend.shared
        let stores: [Bool] = system.shouldTryDataProtectionKeychain ? [true, false] : [false]
        for svc in allRecognizeMeServices {
            for dataProtection in stores {
                try system.purgeService(svc, dataProtection: dataProtection)
            }
        }
    }

    @discardableResult
    func upsert(_ data: Data, label: String) -> OSStatus {
        let dpStatus = backend.upsert(
            service: service,
            account: account,
            data: data,
            label: label,
            dataProtection: true
        )
        if dpStatus == errSecSuccess {
            // Purge any stale duplicate from the legacy file-based Keychain once stored in Data Protection Keychain.
            backend.purgeStaleLegacyDuplicate(service: service, account: account)
            return errSecSuccess
        }
        if dpStatus == errSecMissingEntitlement {
            return backend.upsert(
                service: service,
                account: account,
                data: data,
                label: label,
                dataProtection: false
            )
        }
        return dpStatus
    }

    /// Strictly read-only item lookup (ZERO writes, ZERO deletes, ZERO implicit legacy migration).
    /// On entitled Data Protection builds, an absent Data Protection record returns `(errSecItemNotFound, nil)`
    /// without consulting or migrating legacy file-keychain items so downstream security gates fail closed.
    func load() -> (status: OSStatus, data: Data?) {
        let dp = backend.loadData(service: service, account: account, dataProtection: true)
        if dp.status == errSecMissingEntitlement {
            return backend.loadData(service: service, account: account, dataProtection: false)
        }
        return dp
    }

    /// Strictly read-only item lookup returning a non-secret store-scope diagnostic on failure
    /// so logs distinguish "checked both stores and item truly absent" from "checked only one store and missed".
    /// Preserves fail-closed T22 semantics: never returns or migrates legacy data on entitled DP builds.
    func loadWithDiagnostics() -> (status: OSStatus, data: Data?, diagnostic: RecognizeMeKeychainLookupDiagnostic?) {
        let dp = backend.loadData(service: service, account: account, dataProtection: true)
        if dp.status == errSecSuccess {
            return (dp.status, dp.data, nil)
        }
        if dp.status == errSecMissingEntitlement {
            let legacy = backend.loadData(service: service, account: account, dataProtection: false)
            if legacy.status == errSecSuccess {
                return (legacy.status, legacy.data, nil)
            }
            if legacy.status == errSecItemNotFound {
                return (
                    legacy.status,
                    nil,
                    .checkedBothStoresAbsent(dpStatus: errSecMissingEntitlement, legacyStatus: errSecItemNotFound)
                )
            }
            return (
                legacy.status,
                nil,
                .checkedSingleStoreMissed(queriedStore: "legacy", alternateStoreState: "dp_unentitled")
            )
        }
        if dp.status == errSecItemNotFound {
            let legacyProbe = backend.exists(service: service, account: account, dataProtection: false)
            if legacyProbe == errSecItemNotFound {
                return (
                    errSecItemNotFound,
                    nil,
                    .checkedBothStoresAbsent(dpStatus: errSecItemNotFound, legacyStatus: errSecItemNotFound)
                )
            }
            if legacyProbe == errSecSuccess {
                return (
                    errSecItemNotFound,
                    nil,
                    .checkedSingleStoreMissed(queriedStore: "dp", alternateStoreState: "legacy_present_unmigrated")
                )
            }
            return (
                errSecItemNotFound,
                nil,
                .checkedSingleStoreMissed(queriedStore: "dp", alternateStoreState: "legacy_status_\(legacyProbe)")
            )
        }
        return (
            dp.status,
            nil,
            .checkedSingleStoreMissed(queriedStore: "dp", alternateStoreState: "not_queried")
        )
    }

    /// Strictly read-only existence check (ZERO writes, ZERO implicit migration).
    func exists() -> Bool {
        let dpStatus = backend.exists(service: service, account: account, dataProtection: true)
        if dpStatus == errSecMissingEntitlement {
            return backend.exists(service: service, account: account, dataProtection: false) == errSecSuccess
        }
        return dpStatus == errSecSuccess
    }

    @discardableResult
    func delete() -> OSStatus {
        let dpStatus = backend.delete(service: service, account: account, dataProtection: true)
        let legacyStatus = backend.delete(service: service, account: account, dataProtection: false)
        if dpStatus != errSecSuccess && dpStatus != errSecItemNotFound && dpStatus != errSecMissingEntitlement {
            return dpStatus
        }
        if legacyStatus != errSecSuccess && legacyStatus != errSecItemNotFound {
            return legacyStatus
        }
        return dpStatus == errSecSuccess || legacyStatus == errSecSuccess ? errSecSuccess : errSecItemNotFound
    }

    func deleteIfPresent() throws {
        let status = delete()
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

nonisolated enum KeychainLegacyMigrationOutcome: Equatable, Sendable {
    case alreadyCompleted
    case skippedDataProtectionUnavailable
    case completed(migratedItemCount: Int, cleanedStaleLegacyCount: Int)
    case failed(failedItemCount: Int)
}

nonisolated struct KeychainMigrationMarkerRecord: Codable, Equatable, Sendable {
    /// Schema v2 invalidates stale v1 markers that unprofiled v1.7.0/v1.7.1 builds could write
    /// when `SecItemCopyMatching(DP=true)` returned `-25300` instead of `-34018`.
    static let currentSchemaVersion: Int = 2

    let schemaVersion: Int
    let completedAtISO8601: String
    let migratedItemCount: Int
    let cleanedStaleLegacyCount: Int
}

/// Explicit, one-time legacy file-keychain -> Data Protection Keychain migrator.
///
/// Security invariants:
///   1. Executes ONLY in explicit resident-agent startup/upgrade contexts (NEVER on `load()` or `--status`).
///   2. Persists a `0600` completion marker once all services finish cleanly so subsequent runs perform zero
///      Keychain operations.
///   3. Fail-closed on any item write, verification, or cleanup failure: rolls back any partial Data Protection
///      Keychain write so no half-migrated state can pass, leaves the marker unwritten, and lets downstream
///      reads observe "no record" (`errSecItemNotFound`) -> manual unlock required.
nonisolated enum RecognizeMeKeychainLegacyMigrator {
    private static let migrationLock = Mutex<Void>(())
    private static let maxMarkerFileBytes: Int = 16 * 1024

    static func hasCompletedMigration(markerFileURL: URL) -> Bool {
        guard let data = readPrivateRegularFile(at: markerFileURL, maxBytes: maxMarkerFileBytes),
              let record = try? JSONDecoder().decode(KeychainMigrationMarkerRecord.self, from: data) else {
            return false
        }
        return record.schemaVersion >= KeychainMigrationMarkerRecord.currentSchemaVersion
    }

    private static func removeStaleMigrationMarkerIfPresent(at markerFileURL: URL) {
        var st = stat()
        guard lstat(markerFileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        try? FileManager.default.removeItem(at: markerFileURL)
    }

    private static func readPrivateRegularFile(at fileURL: URL, maxBytes: Int) -> Data? {
        guard let data = RecognizeMeSecureFileIO.readBoundedRegularFile(
            at: fileURL,
            maxBytes: maxBytes,
            requireCurrentUserOwner: true
        ), !data.isEmpty else {
            return nil
        }
        return data
    }

    @discardableResult
    static func migrateOnceIfNeeded(
        markerFileURL: URL,
        services: [String] = RecognizeMeKeychainItemStore.allRecognizeMeServices,
        backend: any RecognizeMeKeychainBackend = SystemRecognizeMeKeychainBackend.shared
    ) -> KeychainLegacyMigrationOutcome {
        migrationLock.withLock { _ in
            migrateOnceIfNeededLocked(
                markerFileURL: markerFileURL,
                services: services,
                backend: backend
            )
        }
    }

    private static func migrateOnceIfNeededLocked(
        markerFileURL: URL,
        services: [String],
        backend: any RecognizeMeKeychainBackend
    ) -> KeychainLegacyMigrationOutcome {
        // When the binary lacks Data Protection Keychain entitlements, never trust or retain
        // a migration marker (including stale v1 markers written by unprofiled v1.7.0/v1.7.1 builds).
        if !backend.isDataProtectionAvailableOnProcess {
            removeStaleMigrationMarkerIfPresent(at: markerFileURL)
            return .skippedDataProtectionUnavailable
        }

        if hasCompletedMigration(markerFileURL: markerFileURL) {
            return .alreadyCompleted
        }

        // Read-only probe to confirm Data Protection Keychain is entitled on this binary before touching legacy items.
        let probeService = services.first ?? "ryo.RecognizeMe.adjudicator.lockout"
        let probeStatus = backend.exists(
            service: probeService,
            account: "__recognizeme.dp.probe__",
            dataProtection: true
        )
        if probeStatus == errSecMissingEntitlement {
            removeStaleMigrationMarkerIfPresent(at: markerFileURL)
            return .skippedDataProtectionUnavailable
        }
        guard probeStatus == errSecSuccess || probeStatus == errSecItemNotFound else {
            return .failed(failedItemCount: 1)
        }

        var migratedCount = 0
        var cleanedStaleCount = 0
        var failedCount = 0

        for service in services {
            let (listStatus, entries) = backend.listAccounts(service: service, dataProtection: false)
            guard listStatus == errSecSuccess else {
                failedCount += 1
                continue
            }

            for entry in entries {
                let dpExistsStatus = backend.exists(
                    service: service,
                    account: entry.account,
                    dataProtection: true
                )
                if dpExistsStatus == errSecSuccess {
                    // Confirm authoritative Data Protection item is actually readable & non-empty before
                    // deleting the legacy backup copy so a corrupted/unreadable DP record never causes data loss.
                    var existingDP = backend.loadData(
                        service: service,
                        account: entry.account,
                        dataProtection: true
                    )
                    var existingDPData = existingDP.data ?? Data()
                    existingDP.data = nil // drop refcount to 1 so `memset_s` zeroes in place without CoW
                    defer { RecognizeMeSecureMemory.zeroOut(&existingDPData) }
                    guard existingDP.status == errSecSuccess, !existingDPData.isEmpty else {
                        failedCount += 1
                        continue
                    }

                    let delStatus = backend.delete(
                        service: service,
                        account: entry.account,
                        dataProtection: false
                    )
                    if delStatus == errSecSuccess || delStatus == errSecItemNotFound {
                        cleanedStaleCount += 1
                    } else {
                        failedCount += 1
                    }
                    continue
                }
                guard dpExistsStatus == errSecItemNotFound else {
                    failedCount += 1
                    continue
                }

                var legacyLoaded = backend.loadData(
                    service: service,
                    account: entry.account,
                    dataProtection: false
                )
                guard legacyLoaded.status == errSecSuccess, var secretData = legacyLoaded.data else {
                    if var stray = legacyLoaded.data {
                        legacyLoaded.data = nil
                        RecognizeMeSecureMemory.zeroOut(&stray)
                    }
                    failedCount += 1
                    continue
                }
                legacyLoaded.data = nil // drop refcount to 1 so `memset_s` zeroes the real buffer in place
                defer { RecognizeMeSecureMemory.zeroOut(&secretData) }

                let upsertStatus = backend.upsert(
                    service: service,
                    account: entry.account,
                    data: secretData,
                    label: entry.label ?? service,
                    dataProtection: true
                )
                guard upsertStatus == errSecSuccess else {
                    failedCount += 1
                    continue
                }

                // Verify round-trip readability in Data Protection Keychain before deleting legacy copy.
                var verifyLoaded = backend.loadData(
                    service: service,
                    account: entry.account,
                    dataProtection: true
                )
                var verifiedData = verifyLoaded.data ?? Data()
                verifyLoaded.data = nil // drop refcount to 1 so `memset_s` zeroes the real buffer in place
                defer { RecognizeMeSecureMemory.zeroOut(&verifiedData) }
                guard verifyLoaded.status == errSecSuccess, verifiedData == secretData else {
                    // Fail closed: remove partial/unverified DP entry so no half-migrated state can pass.
                    _ = backend.delete(service: service, account: entry.account, dataProtection: true)
                    failedCount += 1
                    continue
                }

                let deleteLegacyStatus = backend.delete(
                    service: service,
                    account: entry.account,
                    dataProtection: false
                )
                guard deleteLegacyStatus == errSecSuccess || deleteLegacyStatus == errSecItemNotFound else {
                    // Fail closed: roll back newly written DP entry so half-migrated dual-copy state never passes.
                    _ = backend.delete(service: service, account: entry.account, dataProtection: true)
                    failedCount += 1
                    continue
                }

                migratedCount += 1
            }
        }

        guard failedCount == 0 else {
            return .failed(failedItemCount: failedCount)
        }

        let marker = KeychainMigrationMarkerRecord(
            schemaVersion: KeychainMigrationMarkerRecord.currentSchemaVersion,
            completedAtISO8601: RecognizeMeDateFormatting.iso8601String(),
            migratedItemCount: migratedCount,
            cleanedStaleLegacyCount: cleanedStaleCount
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let markerData = try? encoder.encode(marker),
              (try? RecognizeMeSecureFileIO.writePrivateAtomic(markerData, to: markerFileURL)) != nil else {
            return .failed(failedItemCount: 1)
        }

        return .completed(
            migratedItemCount: migratedCount,
            cleanedStaleLegacyCount: cleanedStaleCount
        )
    }
}

// MARK: - Private Atomic File I/O & Secure File Deletion (Zero-Overwrite + Remove)

nonisolated enum RecognizeMeSecureFileIO {
    /// Creates `directoryURL` (including intermediates) and enforces owner-only `0o700` permissions
    /// even when the directory already existed with looser default permissions (e.g. `0o755`).
    static func ensurePrivateDirectory(at directoryURL: URL) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = directoryURL.path
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw POSIXError(.ENOTDIR)
        }
        guard st.st_uid == getuid() else {
            throw POSIXError(.EACCES)
        }
        if (st.st_mode & 0o777) != 0o700 {
            guard chmod(path, 0o700) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            }
        }
    }

    /// Writes all bytes in `data` to `fd`, retrying `EINTR` and failing closed on zero-byte/short writes.
    static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard n > 0 else { throw POSIXError(.EIO) }
                written += n
            }
        }
    }

    /// Atomically writes `data` to `fileURL` inside an owner-only (`0o700`) parent directory via an
    /// exclusively-created `0o600` temporary sibling file (`O_CREAT | O_EXCL | O_NOFOLLOW`) + `rename`,
    /// eliminating any transient `0o644` umask exposure window.
    static func writePrivateAtomic(_ data: Data, to fileURL: URL) throws {
        let dirURL = fileURL.deletingLastPathComponent()
        try ensurePrivateDirectory(at: dirURL)

        let tmpURL = dirURL.appendingPathComponent(".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)")
        let tmpPath = tmpURL.path
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        do {
            try writeAll(fd: fd, data: data)
            _ = fchmod(fd, 0o600)
            if fsync(fd) != 0 {
                // Ignore ENOTSUP on virtual/tmpfs mounts; surface real I/O errors.
                if errno != ENOTSUP {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            close(fd)
        } catch {
            close(fd)
            unlink(tmpPath)
            throw error
        }

        if rename(tmpPath, fileURL.path) != 0 {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            unlink(tmpPath)
            throw err
        }
    }

    /// Returns `true` iff `url` exists on disk as a real directory (never following a symlink).
    static func isNonSymlinkDirectory(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Atomically opens `fileURL` with `O_RDONLY | O_NOFOLLOW | O_CLOEXEC`, confirms `S_IFREG`
    /// (and optional current-user ownership) via `fstat`, and reads at most `maxBytes` bytes.
    /// Returns `nil` for missing files, symlinks, non-regular files, oversized files, or I/O errors.
    static func readBoundedRegularFile(
        at fileURL: URL,
        maxBytes: Int,
        requireCurrentUserOwner: Bool = false
    ) -> Data? {
        try? loadBoundedRegularFile(at: fileURL, maxBytes: maxBytes, requireCurrentUserOwner: requireCurrentUserOwner)
    }

    static func loadBoundedRegularFile(
        at fileURL: URL,
        maxBytes: Int,
        requireCurrentUserOwner: Bool = false
    ) throws -> Data {
        guard maxBytes > 0 else { throw POSIXError(.EINVAL) }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EFTYPE) }
        guard !requireCurrentUserOwner || st.st_uid == getuid() else { throw POSIXError(.EACCES) }
        guard (0...Int64(maxBytes)).contains(st.st_size) else { throw POSIXError(.EFBIG) }

        let initialCapacity = Int(st.st_size)
        if initialCapacity == 0 {
            return Data()
        }

        var buffer = Data()
        buffer.reserveCapacity(initialCapacity)
        var chunk = [UInt8](repeating: 0, count: min(16 * 1024, maxBytes))
        while buffer.count < maxBytes {
            let toRead = min(chunk.count, maxBytes - buffer.count)
            let n = read(fd, &chunk, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if n == 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
        }
        if buffer.count == maxBytes {
            // Probe 1 extra byte to fail closed if the file grew past `maxBytes` during read.
            var probe: UInt8 = 0
            while true {
                let extra = read(fd, &probe, 1)
                if extra < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard extra == 0 else { throw POSIXError(.EFBIG) }
                break
            }
        }
        return buffer
    }

    /// Exclusively creates a `0o700` executable script file (`O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW`)
    /// with zero default-umask exposure window and zero symlink-follow risk (CWE-377 / CWE-59).
    static func writePrivateExecutableScript(_ content: String, to fileURL: URL) throws {
        let data = Data(content.utf8)
        let path = fileURL.path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            try writeAll(fd: fd, data: data)
            guard fchmod(fd, 0o700) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            }
            close(fd)
        } catch {
            close(fd)
            unlink(path)
            throw error
        }
    }

    /// Overwrites a single file's bytes with zeros, flushes to storage, and unlinks it.
    static func securelyDeleteFile(at fileURL: URL) throws {
        let fd = open(fileURL.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EFTYPE) }
        if info.st_size > 0 {
            let zeros = Data(count: Int(min(info.st_size, 64 * 1024)))
            var remaining = info.st_size
            while remaining > 0 {
                let count = min(Int64(zeros.count), remaining)
                try handle.write(contentsOf: zeros.prefix(Int(count)))
                remaining -= count
            }
            try handle.synchronize()
        }
        try handle.close()
        guard unlink(fileURL.path) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

// MARK: - Bounded JSONL File Appender (Off-Main Friendly)

nonisolated enum RecognizeMeJSONLLogger {
    private static let ioQueue = DispatchQueue(label: "ryo.RecognizeMe.jsonlLogger", qos: .utility)

    /// Encodes `entry` and appends it as a newline-delimited JSON line asynchronously on a background utility queue.
    /// When the log file exceeds `maxFileBytes`, trims it to keep only the most recent half of its lines.
    static func appendAsync<T: Encodable & Sendable>(
        _ entry: T,
        to fileURL: URL,
        maxFileBytes: Int = 512 * 1024,
        sortedKeys: Bool = false
    ) {
        ioQueue.async {
            appendSync(entry, to: fileURL, maxFileBytes: maxFileBytes, sortedKeys: sortedKeys)
        }
    }

    /// Blocks until all previously enqueued asynchronous JSONL writes have completed.
    static func flush() {
        ioQueue.sync {}
    }

    /// Synchronous JSONL append (used by audit logs whose callers read back immediately in tests).
    static func appendSync<T: Encodable>(
        _ entry: T,
        to fileURL: URL,
        maxFileBytes: Int = 512 * 1024,
        sortedKeys: Bool = false
    ) {
        let encoder = JSONEncoder()
        if sortedKeys {
            encoder.outputFormatting = [.sortedKeys]
        }
        guard var lineData = try? encoder.encode(entry) else { return }
        lineData.append(0x0A)

        let fm = FileManager.default
        try? RecognizeMeSecureFileIO.ensurePrivateDirectory(at: fileURL.deletingLastPathComponent())

        if fm.fileExists(atPath: fileURL.path) {
            if maxFileBytes > 0,
               let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               size > maxFileBytes {
                trimJSONLFile(at: fileURL, targetBytes: maxFileBytes / 2)
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
                try? handle.close()
            }
        } else {
            try? RecognizeMeSecureFileIO.writePrivateAtomic(lineData, to: fileURL)
        }
    }

    private static func trimJSONLFile(at fileURL: URL, targetBytes: Int) {
        guard let data = try? Data(contentsOf: fileURL), data.count > targetBytes else { return }
        let startOffset = data.count - targetBytes
        // Advance to the next newline so we keep strictly complete JSONL lines.
        let newlineByte: UInt8 = 0x0A
        let sliceStart: Int
        if let nlIndex = data[startOffset...].firstIndex(of: newlineByte), nlIndex + 1 < data.count {
            sliceStart = nlIndex + 1
        } else {
            sliceStart = startOffset
        }
        let trimmed = Data(data[sliceStart...])
        try? RecognizeMeSecureFileIO.writePrivateAtomic(trimmed, to: fileURL)
    }
}
