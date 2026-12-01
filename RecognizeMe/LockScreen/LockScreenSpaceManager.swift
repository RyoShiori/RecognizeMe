//
//  LockScreenSpaceManager.swift
//  RecognizeMe
//
//  Idempotent, leak-proof lifecycle manager for the lock-screen CGS space:
//  1. Startup reclaim: reads the persisted space ledger, enumerates live spaces via
//     `CGSCopySpaces(cid, 0xf)`, and destroys any surviving stale space owned by a dead RecognizeMe PID
//     before creating a new space. Never touches system or third-party spaces.
//  2. Idempotent allocation: guarantees at most one active space per manager instance.
//  3. Full exit-path coverage: detaches windows, hides, and destroys the space on `teardown()`,
//     `NSApplication.willTerminateNotification`, POSIX signals (`SIGTERM`/`SIGINT`/`SIGHUP`/`SIGQUIT`),
//     `atexit`, uncaught ObjC exceptions, and `deinit`.
//

import AppKit
import Darwin
import Foundation

/// Persisted record of a RecognizeMe-created CGS space so stale spaces can be reclaimed after `SIGKILL`.
nonisolated struct OwnedSpaceLedgerEntry: Codable, Equatable, Sendable {
    let spaceID: UInt64
    let ownerPID: Int32
    let ownerTag: String
    let absoluteLevel: Int32
    let createdAtEpochSeconds: TimeInterval
}

/// Before/after audit snapshot returned during space preparation & cleanup for automated verification.
nonisolated struct SpaceLifecycleAuditReport: Codable, Equatable, Sendable {
    let timestamp: TimeInterval
    let ownerTag: String
    let configuredLevel: Int32
    let staleLedgerEntriesFound: [OwnedSpaceLedgerEntry]
    let reclaimedLiveSpaceIDs: [UInt64]
    let activeSpaceID: UInt64?
    let liveSpacesBefore: [CGSSpaceInfo]
    let liveSpacesAfter: [CGSSpaceInfo]
}

// MARK: - Process-Wide Emergency Reclaim Registry (atexit / signal / uncaught exception)

private nonisolated final class EmergencySpaceRegistry: @unchecked Sendable {
    static let shared = EmergencySpaceRegistry()

    private let lock = NSLock()
    private var activeEntries: [UInt64: URL] = [:]
    private var hooksInstalled = false

    func register(spaceID: UInt64, ledgerURL: URL) {
        lock.lock()
        activeEntries[spaceID] = ledgerURL
        if !hooksInstalled {
            hooksInstalled = true
            installProcessHooks()
        }
        lock.unlock()
    }

    func unregister(spaceID: UInt64) {
        lock.lock()
        activeEntries.removeValue(forKey: spaceID)
        lock.unlock()
    }

    func emergencyCleanupAll() {
        lock.lock()
        let snapshot = activeEntries
        activeEntries.removeAll()
        lock.unlock()

        let bridge = SkyLightSpaceBridge.shared
        for (spaceID, ledgerURL) in snapshot {
            _ = bridge.hideAndDestroySpace(spaceID)
            LockScreenSpaceLedgerStore.remove(spaceID: spaceID, at: ledgerURL)
        }
    }

    private func installProcessHooks() {
        atexit {
            EmergencySpaceRegistry.shared.emergencyCleanupAll()
        }
        NSSetUncaughtExceptionHandler { _ in
            EmergencySpaceRegistry.shared.emergencyCleanupAll()
        }
    }
}

// MARK: - Atomic On-Disk Ledger Store

private nonisolated enum LockScreenSpaceLedgerStore {
    static func defaultLedgerURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("RecognizeMe", isDirectory: true)
            .appendingPathComponent("lockscreen-space-ledger.json")
    }

    static func load(at url: URL) -> [OwnedSpaceLedgerEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([OwnedSpaceLedgerEntry].self, from: data)) ?? []
    }

    static func save(_ entries: [OwnedSpaceLedgerEntry], at url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func append(_ entry: OwnedSpaceLedgerEntry, at url: URL) {
        var entries = load(at: url).filter { $0.spaceID != entry.spaceID }
        entries.append(entry)
        save(entries, at: url)
    }

    static func remove(spaceID: UInt64, at url: URL) {
        let entries = load(at: url).filter { $0.spaceID != spaceID }
        save(entries, at: url)
    }

    static func remove(spaceIDs: Set<UInt64>, at url: URL) {
        guard !spaceIDs.isEmpty else { return }
        let entries = load(at: url).filter { !spaceIDs.contains($0.spaceID) }
        save(entries, at: url)
    }
}

// MARK: - LockScreenSpaceManager

@MainActor
final class LockScreenSpaceManager {
    /// Default lock-screen absolute space level (`401`, strictly above level-400 lock-screen overlays
    /// such as `NotificationCenterAtScreenLock` / third-party notch apps like Alcove so our opaque
    /// backdrop at `CGShieldingWindowLevel()` sits above any level-400 foreground at `+1` instead of
    /// interleaving lock icons, while remaining below BootProgress `500` and VoiceOver `600`).
    nonisolated static let defaultAbsoluteLevel: Int32 = 401

    let absoluteLevel: Int32
    let ownerTag: String
    let ledgerURL: URL

    private let bridge: SkyLightSpaceBridge
    private(set) var activeSpaceID: UInt64?
    private var attachedWindowNumbers: Set<Int> = []
    nonisolated(unsafe) private var terminationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var signalSources: [DispatchSourceSignal] = []
    nonisolated(unsafe) private var interceptedSignals: [Int32] = []

    init(
        absoluteLevel: Int32 = LockScreenSpaceManager.defaultAbsoluteLevel,
        ownerTag: String = "ryo.RecognizeMe.lockScreenIsland",
        ledgerURL: URL? = nil,
        bridge: SkyLightSpaceBridge = .shared
    ) {
        self.absoluteLevel = absoluteLevel
        self.ownerTag = ownerTag
        self.ledgerURL = ledgerURL ?? LockScreenSpaceLedgerStore.defaultLedgerURL()
        self.bridge = bridge
        installLifecycleObservers()
    }

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        for source in signalSources {
            source.cancel()
        }
        for sig in interceptedSignals {
            signal(sig, SIG_DFL)
        }
        if let sid = activeSpaceID {
            let winNums = Array(attachedWindowNumbers)
            if !winNums.isEmpty {
                bridge.detachWindows(winNums, from: sid)
            }
            _ = bridge.hideAndDestroySpace(sid)
            EmergencySpaceRegistry.shared.unregister(spaceID: sid)
            LockScreenSpaceLedgerStore.remove(spaceID: sid, at: ledgerURL)
        }
    }

    /// Reclaims any stale RecognizeMe-owned spaces from prior crashed/killed runs, then idempotently
    /// ensures exactly one live CGS space exists at `absoluteLevel`.
    @discardableResult
    func prepareSpace() -> SpaceLifecycleAuditReport {
        let liveBefore = bridge.enumerateAllSpaces()
        let liveByID = Dictionary(liveBefore.map { ($0.spaceID, $0) }, uniquingKeysWith: { first, _ in first })

        let currentPID = getpid()
        let existingLedger = LockScreenSpaceLedgerStore.load(at: ledgerURL)

        var staleEntries: [OwnedSpaceLedgerEntry] = []
        var reclaimedIDs: [UInt64] = []
        var deadLedgerIDs: Set<UInt64> = []

        for entry in existingLedger where entry.ownerTag == ownerTag {
            // Skip our own currently active space.
            if entry.spaceID == activeSpaceID && entry.ownerPID == currentPID {
                continue
            }
            // Only reclaim entries whose owning PID is no longer alive (or same PID leftover).
            let ownerStillRunning = (entry.ownerPID != currentPID) && Self.isProcessAlive(entry.ownerPID)
            guard !ownerStillRunning else { continue }

            staleEntries.append(entry)
            deadLedgerIDs.insert(entry.spaceID)

            // Safety check: only destroy if the space is still live AND has custom space type == 3.
            // This guarantees we never destroy a recycled user desktop (type 0) or managed fullscreen (type 4).
            if let liveInfo = liveByID[entry.spaceID], liveInfo.type == 3 {
                if bridge.hideAndDestroySpace(entry.spaceID) {
                    reclaimedIDs.append(entry.spaceID)
                }
            }
        }
        LockScreenSpaceLedgerStore.remove(spaceIDs: deadLedgerIDs, at: ledgerURL)

        // Reuse active space if still alive and configured at our exact level.
        if let currentSpace = activeSpaceID,
           let liveInfo = bridge.info(for: currentSpace),
           liveInfo.type == 3,
           liveInfo.absoluteLevel == absoluteLevel {
            let liveAfter = bridge.enumerateAllSpaces()
            return SpaceLifecycleAuditReport(
                timestamp: Date().timeIntervalSince1970,
                ownerTag: ownerTag,
                configuredLevel: absoluteLevel,
                staleLedgerEntriesFound: staleEntries,
                reclaimedLiveSpaceIDs: reclaimedIDs,
                activeSpaceID: currentSpace,
                liveSpacesBefore: liveBefore,
                liveSpacesAfter: liveAfter
            )
        }

        // Destroy stale local reference if level drifted or half-alive.
        if let oldSpace = activeSpaceID {
            _ = bridge.hideAndDestroySpace(oldSpace)
            EmergencySpaceRegistry.shared.unregister(spaceID: oldSpace)
            LockScreenSpaceLedgerStore.remove(spaceID: oldSpace, at: ledgerURL)
            activeSpaceID = nil
        }

        // Allocate single new space and persist immediately BEFORE returning.
        if let created = bridge.createAndShowSpace(absoluteLevel: absoluteLevel) {
            activeSpaceID = created
            let record = OwnedSpaceLedgerEntry(
                spaceID: created,
                ownerPID: currentPID,
                ownerTag: ownerTag,
                absoluteLevel: absoluteLevel,
                createdAtEpochSeconds: Date().timeIntervalSince1970
            )
            LockScreenSpaceLedgerStore.append(record, at: ledgerURL)
            EmergencySpaceRegistry.shared.register(spaceID: created, ledgerURL: ledgerURL)
        }

        let liveAfter = bridge.enumerateAllSpaces()
        return SpaceLifecycleAuditReport(
            timestamp: Date().timeIntervalSince1970,
            ownerTag: ownerTag,
            configuredLevel: absoluteLevel,
            staleLedgerEntriesFound: staleEntries,
            reclaimedLiveSpaceIDs: reclaimedIDs,
            activeSpaceID: activeSpaceID,
            liveSpacesBefore: liveBefore,
            liveSpacesAfter: liveAfter
        )
    }

    /// Attaches one or more `NSWindow` instances to our lock-screen space (auto-creating the space if needed).
    @discardableResult
    func attach(windows: [NSWindow]) -> Bool {
        if activeSpaceID == nil {
            _ = prepareSpace()
        }
        guard let spaceID = activeSpaceID else { return false }
        let numbers = windows.map(\.windowNumber).filter { $0 > 0 }
        guard !numbers.isEmpty else { return false }
        bridge.attachWindows(numbers, to: spaceID)
        attachedWindowNumbers.formUnion(numbers)
        return true
    }

    /// Detaches specific windows from our lock-screen space without destroying the space.
    func detach(windows: [NSWindow]) {
        guard let spaceID = activeSpaceID else { return }
        let numbers = windows.map(\.windowNumber).filter { $0 > 0 }
        guard !numbers.isEmpty else { return }
        bridge.detachWindows(numbers, from: spaceID)
        attachedWindowNumbers.subtract(numbers)
    }

    /// Detaches all windows and destroys the space cleanly, updating the on-disk ledger.
    @discardableResult
    func teardown() -> [CGSSpaceInfo] {
        if let sid = activeSpaceID {
            let nums = Array(attachedWindowNumbers)
            if !nums.isEmpty {
                bridge.detachWindows(nums, from: sid)
            }
            attachedWindowNumbers.removeAll()
            _ = bridge.hideAndDestroySpace(sid)
            EmergencySpaceRegistry.shared.unregister(spaceID: sid)
            LockScreenSpaceLedgerStore.remove(spaceID: sid, at: ledgerURL)
            activeSpaceID = nil
        }
        cancelLifecycleObservers()
        return bridge.enumerateAllSpaces()
    }

    /// Current live spaces snapshot for verification tooling.
    func enumerateLiveSpaces() -> [CGSSpaceInfo] {
        bridge.enumerateAllSpaces()
    }

    // MARK: - Private Lifecycle & Signal Handling

    private func installLifecycleObservers() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.teardown()
            }
        }

        let handledSignals: [Int32] = [SIGTERM, SIGINT, SIGHUP, SIGQUIT]
        for sig in handledSignals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    if let app = NSApp, app.isRunning {
                        // Route through NSApplication termination so applicationWillTerminate
                        // cleanly stops the camera, agent, IPC server, and CGS space.
                        app.terminate(nil)
                    } else {
                        _ = self?.teardown()
                        exit(0)
                    }
                }
            }
            source.resume()
            signalSources.append(source)
            interceptedSignals.append(sig)
        }
    }

    private func cancelLifecycleObservers() {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
            terminationObserver = nil
        }
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
        for sig in interceptedSignals {
            signal(sig, SIG_DFL)
        }
        interceptedSignals.removeAll()
    }

    private nonisolated static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}
