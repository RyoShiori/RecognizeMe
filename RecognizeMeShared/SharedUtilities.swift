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

// MARK: - Thread-Safe Cached ISO-8601 Date Formatting

nonisolated enum RecognizeMeDateFormatting {
    private static let lock = NSLock()
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        return f
    }()

    static func iso8601String(from date: Date = Date()) -> String {
        lock.withLock {
            formatter.string(from: date)
        }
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

// MARK: - Device-Local Generic-Password Keychain Item Store

/// Reusable CRUD wrapper for local `kSecClassGenericPassword` Keychain items (`kSecAttrSynchronizable = false`).
/// Prefers the SEP-backed macOS Data Protection Keychain (`kSecUseDataProtectionKeychain = true`,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) whenever the binary carries a provisioned
/// `com.apple.application-identifier` entitlement, transparently migrating legacy file-keychain items on read/write
/// and falling back cleanly to code-signature-scoped local file-keychain items on unprofiled builds (`-34018`).
nonisolated struct RecognizeMeKeychainItemStore: Sendable {
    let service: String
    let account: String

    private func makeBaseQuery(dataProtection: Bool) -> [String: Any] {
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

    private func upsertSingleStore(_ data: Data, label: String, dataProtection: Bool) -> OSStatus {
        let matchQuery = makeBaseQuery(dataProtection: dataProtection)
        let updateAttributes: [String: Any] = [
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess || updateStatus != errSecItemNotFound {
            return updateStatus
        }

        var addQuery = matchQuery
        addQuery[kSecAttrLabel as String] = label
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = data
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    static let allRecognizeMeServices: [String] = [
        "ryo.RecognizeMe.adjudicator.escrow",
        "ryo.RecognizeMe.adjudicator.lockout",
        "ryo.RecognizeMe.adjudicator.template-key",
        "ryo.RecognizeMe.capture.sample-key",
        "ryo.RecognizeMe.enrollment-crop-key",
    ]

    /// Purges all items across every `RecognizeMe` Keychain service namespace from both the Data Protection
    /// Keychain and the legacy file-based Keychain (must execute inside `RecognizeMe.app` for ACL ownership).
    static func purgeAllRecognizeMeServices() {
        for svc in allRecognizeMeServices {
            for dataProtection in [true, false] {
                var query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: svc,
                    kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                ]
                if dataProtection {
                    query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
                }
                for _ in 0..<32 {
                    let status = SecItemDelete(query as CFDictionary)
                    if status != errSecSuccess {
                        break
                    }
                }
            }
        }
    }

    private func loadSingleStore(dataProtection: Bool) -> (status: OSStatus, data: Data?) {
        var query = makeBaseQuery(dataProtection: dataProtection)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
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

    private func existsSingleStore(dataProtection: Bool) -> OSStatus {
        var query = makeBaseQuery(dataProtection: dataProtection)
        query[kSecReturnAttributes as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item)
    }

    @discardableResult
    func upsert(_ data: Data, label: String) -> OSStatus {
        let dpStatus = upsertSingleStore(data, label: label, dataProtection: true)
        if dpStatus == errSecSuccess {
            // Purge any stale copy from the legacy file-based Keychain once stored in Data Protection Keychain.
            _ = SecItemDelete(makeBaseQuery(dataProtection: false) as CFDictionary)
            return errSecSuccess
        }
        if dpStatus != errSecMissingEntitlement {
            return dpStatus
        }
        return upsertSingleStore(data, label: label, dataProtection: false)
    }

    func load() -> (status: OSStatus, data: Data?) {
        let dp = loadSingleStore(dataProtection: true)
        if dp.status == errSecSuccess {
            return dp
        }
        if dp.status != errSecMissingEntitlement && dp.status != errSecItemNotFound {
            return dp
        }
        let legacy = loadSingleStore(dataProtection: false)
        if legacy.status == errSecSuccess, let migrated = legacy.data, dp.status == errSecItemNotFound {
            // Entitled build reading a pre-upgrade legacy item -> migrate transparently into Data Protection Keychain.
            if upsertSingleStore(migrated, label: service, dataProtection: true) == errSecSuccess {
                _ = SecItemDelete(makeBaseQuery(dataProtection: false) as CFDictionary)
            }
        }
        return legacy
    }

    func exists() -> Bool {
        let dpStatus = existsSingleStore(dataProtection: true)
        if dpStatus == errSecSuccess {
            return true
        }
        if dpStatus != errSecMissingEntitlement && dpStatus != errSecItemNotFound {
            return false
        }
        return existsSingleStore(dataProtection: false) == errSecSuccess
    }

    @discardableResult
    func delete() -> OSStatus {
        let dpStatus = SecItemDelete(makeBaseQuery(dataProtection: true) as CFDictionary)
        let legacyStatus = SecItemDelete(makeBaseQuery(dataProtection: false) as CFDictionary)
        if dpStatus == errSecSuccess || legacyStatus == errSecSuccess {
            return errSecSuccess
        }
        return dpStatus == errSecMissingEntitlement ? legacyStatus : dpStatus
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
            try data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += n
                }
            }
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

    /// Overwrites a single file's bytes with zeros, flushes to storage, and unlinks it.
    static func securelyDeleteFile(at fileURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 0 {
            let chunkSize = min(size, 64 * 1024)
            let zeros = Data(count: chunkSize)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                try? handle.seek(toOffset: 0)
                var remaining = size
                while remaining > 0 {
                    let toWrite = min(remaining, chunkSize)
                    if toWrite == chunkSize {
                        try? handle.write(contentsOf: zeros)
                    } else {
                        try? handle.write(contentsOf: zeros.prefix(toWrite))
                    }
                    remaining -= toWrite
                }
                try? handle.synchronize()
                try? handle.close()
            }
        }
        try? fm.removeItem(at: fileURL)
    }

    /// Securely wipes every file inside `directoryURL` and removes the directory itself.
    static func securelyDeleteDirectory(at directoryURL: URL) {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.fileSizeKey]) {
            for fileURL in files {
                securelyDeleteFile(at: fileURL)
            }
        }
        try? fm.removeItem(at: directoryURL)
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
        lineData.append(0x0A) // '\n'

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
