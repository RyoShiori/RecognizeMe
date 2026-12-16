// SPDX-License-Identifier: GPL-3.0-only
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
import Synchronization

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

private nonisolated final class EmergencySpaceRegistry: Sendable {
    private struct RegistryState: @unchecked Sendable {
        var activeEntries: [UInt64: URL] = [:]
        var hooksInstalled = false
        var signalSources: [DispatchSourceSignal] = []
    }

    static let shared = EmergencySpaceRegistry()

    private let state = Mutex<RegistryState>(RegistryState())

    func register(spaceID: UInt64, ledgerURL: URL) {
        state.withLock { s in
            s.activeEntries[spaceID] = ledgerURL
            if !s.hooksInstalled {
                s.hooksInstalled = true
                Self.installProcessHooks(into: &s.signalSources)
            }
        }
    }

    func unregister(spaceID: UInt64) {
        state.withLock { _ = $0.activeEntries.removeValue(forKey: spaceID) }
    }

    func emergencyCleanupAll() {
        let snapshot: [UInt64: URL] = state.withLock { s in
            let current = s.activeEntries
            s.activeEntries.removeAll()
            return current
        }

        let bridge = SkyLightSpaceBridge.shared
        for (spaceID, ledgerURL) in snapshot {
            _ = bridge.hideAndDestroySpace(spaceID)
            LockScreenSpaceLedgerStore.remove(spaceID: spaceID, at: ledgerURL)
        }
    }

    private static func installProcessHooks(into signalSources: inout [DispatchSourceSignal]) {
        atexit {
            EmergencySpaceRegistry.shared.emergencyCleanupAll()
        }
        NSSetUncaughtExceptionHandler { _ in
            EmergencySpaceRegistry.shared.emergencyCleanupAll()
        }

        let handledSignals: [Int32] = [SIGTERM, SIGINT, SIGHUP, SIGQUIT]
        for sig in handledSignals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    if let app = NSApp, app.isRunning {
                        app.terminate(nil)
                    } else {
                        EmergencySpaceRegistry.shared.emergencyCleanupAll()
                        exit(0)
                    }
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

// MARK: - Atomic On-Disk Ledger Store (Process + Advisory Flock Synchronized)

private nonisolated enum LockScreenSpaceLedgerStore {
    private static let mutex = Mutex<Void>(())

    static func defaultLedgerURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("RecognizeMe", isDirectory: true)
            .appendingPathComponent("lockscreen-space-ledger.json")
    }

    private static func ensurePrivateDir(_ dir: URL) {
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var st = stat()
        if lstat(dir.path, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFDIR,
           st.st_uid == getuid(),
           (st.st_mode & 0o777) != 0o700 {
            _ = chmod(dir.path, 0o700)
        }
    }

    private static func withExclusiveLedgerLock<R: Sendable>(
        at url: URL,
        _ body: ([OwnedSpaceLedgerEntry]) -> ([OwnedSpaceLedgerEntry]?, R)
    ) -> R {
        mutex.withLock { _ in
            let dir = url.deletingLastPathComponent()
            ensurePrivateDir(dir)

            let lockPath = url.path + ".lock"
            let lockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            if lockFD >= 0 {
                _ = flock(lockFD, LOCK_EX)
            }
            defer {
                if lockFD >= 0 {
                    _ = flock(lockFD, LOCK_UN)
                    close(lockFD)
                }
            }

            let current: [OwnedSpaceLedgerEntry]
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([OwnedSpaceLedgerEntry].self, from: data) {
                current = decoded
            } else {
                current = []
            }

            let (updated, result) = body(current)
            if let updated, let encoded = try? JSONEncoder().encode(updated) {
                let tmpPath = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)").path
                let tmpFD = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                if tmpFD >= 0 {
                    let wroteAll = encoded.withUnsafeBytes { buf -> Bool in
                        guard let base = buf.baseAddress else { return true }
                        var offset = 0
                        while offset < buf.count {
                            let n = write(tmpFD, base.advanced(by: offset), buf.count - offset)
                            if n < 0 {
                                if errno == EINTR { continue }
                                return false
                            }
                            offset += n
                        }
                        return true
                    }
                    _ = fchmod(tmpFD, 0o600)
                    close(tmpFD)
                    if wroteAll {
                        if rename(tmpPath, url.path) != 0 {
                            unlink(tmpPath)
                        }
                    } else {
                        unlink(tmpPath)
                    }
                }
            }
            return result
        }
    }

    static func load(at url: URL) -> [OwnedSpaceLedgerEntry] {
        withExclusiveLedgerLock(at: url) { current in
            (nil, current)
        }
    }

    static func append(_ entry: OwnedSpaceLedgerEntry, at url: URL) {
        withExclusiveLedgerLock(at: url) { current in
            var next = current.filter { $0.spaceID != entry.spaceID }
            next.append(entry)
            return (next, ())
        }
    }

    static func remove(spaceID: UInt64, at url: URL) {
        withExclusiveLedgerLock(at: url) { current in
            let next = current.filter { $0.spaceID != spaceID }
            return (next.count == current.count ? nil : next, ())
        }
    }

    static func remove(spaceIDs: Set<UInt64>, at url: URL) {
        guard !spaceIDs.isEmpty else { return }
        withExclusiveLedgerLock(at: url) { current in
            let next = current.filter { !spaceIDs.contains($0.spaceID) }
            return (next.count == current.count ? nil : next, ())
        }
    }
}

// MARK: - LockScreenSpaceManager

@MainActor
final class LockScreenSpaceManager {
    /// Default lock-screen absolute space level (`401`).
    /// Empirically verified on macOS 27.3 (`SkyLight.framework` `kSLSSpaceAbsoluteLevel*` constants):
    ///   - `0`: Default desktop
    ///   - `300`: `kSLSSpaceAbsoluteLevelScreenLock` (`com.apple.loginUI`, screensaver `299`)
    ///   - `400`: `kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock` (Notification Center / Alcove)
    ///   - `401`: RecognizeMe lock-screen island (strictly above ScreenLock 300 & NC/Alcove 400)
    ///   - `500`: BootProgress, `600`: VoiceOver, `750`: AssessmentMode
    ///   - `800`: `kSLSSpaceAbsoluteLevelPrivacyIndicator` (system camera/mic indicator dot — MUST remain above 401)
    ///   - `1000`: ShieldWindow
    nonisolated static let defaultAbsoluteLevel: Int32 = 401

    let absoluteLevel: Int32
    let ownerTag: String
    let ledgerURL: URL

    private let bridge: SkyLightSpaceBridge
    private(set) var activeSpaceID: UInt64?
    private(set) var lastFailure: IslandPresentationFailure?
    private var attachedWindowNumbers: Set<Int> = []
    nonisolated(unsafe) private var terminationObserver: NSObjectProtocol?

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
        let bootEpoch = Self.systemBootTimeEpochSeconds()
        let existingLedger = LockScreenSpaceLedgerStore.load(at: ledgerURL)

        var staleEntries: [OwnedSpaceLedgerEntry] = []
        var reclaimedIDs: [UInt64] = []
        var deadLedgerIDs: Set<UInt64> = []

        for entry in existingLedger where entry.ownerTag == ownerTag {
            // Skip our own currently active space.
            if entry.spaceID == activeSpaceID && entry.ownerPID == currentPID {
                continue
            }
            // Pre-reboot entries cannot correspond to any surviving CGS space in the current boot session;
            // purge them from the ledger without touching live spaces whose IDs WindowServer may have reused.
            if let bootEpoch, entry.createdAtEpochSeconds < (bootEpoch - 1.0) {
                staleEntries.append(entry)
                deadLedgerIDs.insert(entry.spaceID)
                continue
            }
            // Only reclaim entries whose owning RecognizeMe process is no longer alive (guards against PID reuse).
            let ownerStillRunning = (entry.ownerPID != currentPID) && Self.isRecognizeMeOwnerProcess(entry.ownerPID)
            guard !ownerStillRunning else { continue }

            staleEntries.append(entry)
            deadLedgerIDs.insert(entry.spaceID)

            // Safety check: only destroy if the space is still live AND matches both custom type == 3
            // and the exact recorded `absoluteLevel` (never touch Dock, Notification Center, ScreenLock 400, etc.).
            if let liveInfo = liveByID[entry.spaceID],
               liveInfo.type == 3,
               liveInfo.absoluteLevel == entry.absoluteLevel {
                if bridge.hideAndDestroySpace(entry.spaceID) {
                    reclaimedIDs.append(entry.spaceID)
                }
            }
        }
        LockScreenSpaceLedgerStore.remove(spaceIDs: deadLedgerIDs, at: ledgerURL)

        // Reuse active space if still alive and configured at our exact level,
        // re-asserting `CGSShowSpaces` in case WindowServer hid it while off-console.
        if let currentSpace = activeSpaceID,
           let liveInfo = bridge.info(for: currentSpace),
           liveInfo.type == 3,
           liveInfo.absoluteLevel == absoluteLevel {
            bridge.showSpace(currentSpace)
            lastFailure = nil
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
        if !bridge.isAvailable {
            lastFailure = IslandPresentationFailure(
                category: .cgsSpace,
                code: .cgsSkylightSymbolsUnavailable,
                detail: "level=\(absoluteLevel)"
            )
        } else if let created = bridge.createAndShowSpace(absoluteLevel: absoluteLevel) {
            activeSpaceID = created
            lastFailure = nil
            let record = OwnedSpaceLedgerEntry(
                spaceID: created,
                ownerPID: currentPID,
                ownerTag: ownerTag,
                absoluteLevel: absoluteLevel,
                createdAtEpochSeconds: Date().timeIntervalSince1970
            )
            LockScreenSpaceLedgerStore.append(record, at: ledgerURL)
            EmergencySpaceRegistry.shared.register(spaceID: created, ledgerURL: ledgerURL)
        } else {
            lastFailure = IslandPresentationFailure(
                category: .cgsSpace,
                code: .cgsSpaceCreateFailed,
                detail: "level=\(absoluteLevel) reclaimed=\(reclaimedIDs.count)"
            )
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

    /// Attaches one or more `NSWindow` instances to our lock-screen space (re-validating,
    /// re-showing, or recreating the space if WindowServer hid or invalidated it across console switches).
    @discardableResult
    func attach(windows: [NSWindow]) -> Bool {
        lastFailure = nil
        guard !windows.isEmpty else {
            lastFailure = IslandPresentationFailure(
                category: .panel,
                code: .panelInvalidWindowNumber,
                detail: "windows=0"
            )
            return false
        }
        guard bridge.isAvailable else {
            lastFailure = IslandPresentationFailure(
                category: .cgsSpace,
                code: .cgsSkylightSymbolsUnavailable,
                detail: "level=\(absoluteLevel)"
            )
            return false
        }
        if let currentSpace = activeSpaceID,
           let liveInfo = bridge.info(for: currentSpace),
           liveInfo.type == 3,
           liveInfo.absoluteLevel == absoluteLevel {
            bridge.showSpace(currentSpace)
        } else {
            _ = prepareSpace()
        }
        guard let spaceID = activeSpaceID else {
            if lastFailure == nil {
                lastFailure = IslandPresentationFailure(
                    category: .cgsSpace,
                    code: .cgsSpaceCreateFailed,
                    detail: "level=\(absoluteLevel)"
                )
            }
            return false
        }
        let numbers = windows.map(\.windowNumber)
        guard numbers.allSatisfy({ $0 > 0 }) else {
            lastFailure = IslandPresentationFailure(
                category: .panel,
                code: .panelInvalidWindowNumber,
                detail: "windowCount=\(windows.count) validCount=\(numbers.filter { $0 > 0 }.count)"
            )
            return false
        }
        bridge.attachWindows(numbers, to: spaceID)
        if bridge.canQueryWindowSpaces {
            let allAttached = numbers.allSatisfy { bridge.spacesForWindow($0).contains(spaceID) }
            if !allAttached {
                // WindowServer may have invalidated/orphaned the space across console handover;
                // destroy and recreate it once before failing closed.
                _ = bridge.hideAndDestroySpace(spaceID)
                EmergencySpaceRegistry.shared.unregister(spaceID: spaceID)
                LockScreenSpaceLedgerStore.remove(spaceID: spaceID, at: ledgerURL)
                activeSpaceID = nil
                attachedWindowNumbers.removeAll()

                _ = prepareSpace()
                guard let recoveredSpaceID = activeSpaceID else {
                    if lastFailure == nil {
                        lastFailure = IslandPresentationFailure(
                            category: .cgsSpace,
                            code: .cgsSpaceCreateFailed,
                            detail: "recreateAfterMembershipMiss=true level=\(absoluteLevel)"
                        )
                    }
                    return false
                }
                bridge.attachWindows(numbers, to: recoveredSpaceID)
                let recoveredAttached = numbers.allSatisfy { bridge.spacesForWindow($0).contains(recoveredSpaceID) }
                guard recoveredAttached else {
                    lastFailure = IslandPresentationFailure(
                        category: .cgsSpace,
                        code: .cgsWindowSpaceMembershipInvalid,
                        detail: "spaceID=\(recoveredSpaceID) level=\(absoluteLevel) windowCount=\(numbers.count)"
                    )
                    return false
                }
            }
        }
        attachedWindowNumbers.formUnion(numbers)
        return true
    }

    /// Attaches windows to the already-active lock-screen space strictly WITHOUT creating a new space.
    /// Used by sibling overlays (e.g., Lock-Screen Edge Light) sharing the Island's space lifecycle.
    @discardableResult
    func attachIfSpaceExists(windows: [NSWindow]) -> Bool {
        guard let spaceID = activeSpaceID,
              let liveInfo = bridge.info(for: spaceID),
              liveInfo.type == 3,
              liveInfo.absoluteLevel == absoluteLevel else {
            return false
        }
        bridge.showSpace(spaceID)
        let numbers = windows.map(\.windowNumber).filter { $0 > 0 }
        guard !numbers.isEmpty else { return false }
        bridge.attachWindows(numbers, to: spaceID)
        attachedWindowNumbers.formUnion(numbers)
        return true
    }

    /// Returns whether `windowNumber` is currently tracked as attached to the active space.
    func isWindowAttached(_ windowNumber: Int) -> Bool {
        windowNumber > 0 && attachedWindowNumbers.contains(windowNumber)
    }

    /// Count of window numbers currently attached to the active space.
    var attachedWindowCount: Int {
        attachedWindowNumbers.count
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

    /// Returns all live WindowServer spaces currently containing `windowNumber`.
    func spacesForWindow(_ windowNumber: Int) -> [UInt64] {
        bridge.spacesForWindow(windowNumber)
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
    }

    private func cancelLifecycleObservers() {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
            terminationObserver = nil
        }
    }

    /// Queries `kern.boottime` to identify stale ledger entries written prior to the last macOS reboot.
    nonisolated static func systemBootTimeEpochSeconds() -> TimeInterval? {
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boottime, &size, nil, 0) == 0,
              boottime.tv_sec > 0 else {
            return nil
        }
        return TimeInterval(boottime.tv_sec) + TimeInterval(boottime.tv_usec) / 1_000_000.0
    }

    /// Returns `true` iff `pid` is alive under our UID AND its executable is a `RecognizeMe` / driver binary,
    /// preventing leaked CGS spaces when macOS recycles a crashed PID to an unrelated system/user process.
    nonisolated static func isRecognizeMeOwnerProcess(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        var pathBuffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return false }
        let clampedLength = min(Int(length), pathBuffer.count)
        let nulIndex = pathBuffer[..<clampedLength].firstIndex(of: 0) ?? clampedLength
        let execPath = String(decoding: pathBuffer[..<nulIndex], as: UTF8.self)
        let execName = URL(fileURLWithPath: execPath).lastPathComponent
        return execName == "RecognizeMe" || execName.hasPrefix("LockScreenIsland")
    }
}
