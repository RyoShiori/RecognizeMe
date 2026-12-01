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

    /// Overwrites every inner array's bytes with zeros via `memset_s` and drops all outer storage.
    static func zeroOutNested<T>(_ slices: inout [[T]]) {
        for idx in slices.indices {
            zeroOut(&slices[idx])
        }
        slices.removeAll(keepingCapacity: false)
    }
}

// MARK: - Device-Local Generic-Password Keychain Item Store

/// Reusable CRUD wrapper for local device-only (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
/// `kSecAttrSynchronizable = false`) `kSecClassGenericPassword` Keychain items.
/// Updates existing items in place (`SecItemUpdate`) before falling back to `SecItemAdd` so a
/// transient Keychain failure never deletes an existing secret or key.
nonisolated struct RecognizeMeKeychainItemStore: Sendable {
    let service: String
    let account: String

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    @discardableResult
    func upsert(_ data: Data, label: String) -> OSStatus {
        let matchQuery = baseQuery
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

    func load() -> (status: OSStatus, data: Data?) {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return (status, nil)
        }
        return (status, data)
    }

    func exists() -> Bool {
        var query = baseQuery
        query[kSecReturnAttributes as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    @discardableResult
    func delete() -> OSStatus {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

// MARK: - Private Atomic File I/O & Secure File Deletion (Zero-Overwrite + Remove)

nonisolated enum RecognizeMeSecureFileIO {
    /// Creates `directoryURL` (including intermediates) with owner-only `0o700` permissions if absent.
    static func ensurePrivateDirectory(at directoryURL: URL) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    /// Atomically writes `data` to `fileURL` inside an owner-only (`0o700`) parent directory and applies `0o600`.
    static func writePrivateAtomic(_ data: Data, to fileURL: URL) throws {
        try ensurePrivateDirectory(at: fileURL.deletingLastPathComponent())
        try data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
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
