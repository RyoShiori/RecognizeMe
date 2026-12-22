// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenEdgeLightBrightnessController.swift
//  RecognizeMe
//
//  Temporarily boosts the built-in display brightness to maximum (1.0) on a silky 60 Hz S-curve
//  synchronized with Edge Light's GPU fade-in, and smoothly restores the user's pre-boost
//  brightness as soon as Edge Light extinguishes (all 6 turn-off conditions, display sleep,
//  unlock, or clean/crash shutdown).
//

import CoreGraphics
import Darwin
import Foundation
import QuartzCore

/// Protocol abstracting macOS display brightness control for deterministic testing without flashing hardware.
@MainActor
protocol DisplayBrightnessControlling: AnyObject {
    var isAvailable: Bool { get }
    func canChangeBrightness(for displayID: CGDirectDisplayID) -> Bool
    func getBrightness(for displayID: CGDirectDisplayID) -> Float?
    @discardableResult
    func setBrightness(_ value: Float, for displayID: CGDirectDisplayID, smooth: Bool) -> Bool
}

/// Process-lifetime symbol cache for `DisplayServices.framework` (loaded once; zero `dlopen` refcount leaks).
private nonisolated final class DisplayServicesSymbols: @unchecked Sendable {
    typealias CanChangeFn = @convention(c) (CGDirectDisplayID) -> Bool
    typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    typealias SetBrightnessSmoothFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    static let shared = DisplayServicesSymbols()

    private let handle: UnsafeMutableRawPointer?
    let canChangeFn: CanChangeFn?
    let getBrightnessFn: GetBrightnessFn?
    let setBrightnessFn: SetBrightnessFn?
    let setBrightnessSmoothFn: SetBrightnessSmoothFn?

    private init() {
        let opened = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW | RTLD_LOCAL)
        self.handle = opened
        if let opened {
            canChangeFn = dlsym(opened, "DisplayServicesCanChangeBrightness").map { unsafeBitCast($0, to: CanChangeFn.self) }
            getBrightnessFn = dlsym(opened, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightnessFn.self) }
            setBrightnessFn = dlsym(opened, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightnessFn.self) }
            setBrightnessSmoothFn = dlsym(opened, "DisplayServicesSetBrightnessSmooth").map { unsafeBitCast($0, to: SetBrightnessSmoothFn.self) }
        } else {
            canChangeFn = nil
            getBrightnessFn = nil
            setBrightnessFn = nil
            setBrightnessSmoothFn = nil
        }
    }
}

/// Live macOS display brightness driver backed by `DisplayServices.framework`.
/// If private framework symbols are absent on a given host or OS version, `isAvailable`
/// evaluates to `false` and Edge Light operates without display brightness boost.
@MainActor
final class SystemDisplayBrightnessDriver: DisplayBrightnessControlling {
    private let symbols: DisplayServicesSymbols

    var isAvailable: Bool {
        symbols.getBrightnessFn != nil && (symbols.setBrightnessFn != nil || symbols.setBrightnessSmoothFn != nil)
    }

    init() {
        self.symbols = DisplayServicesSymbols.shared
    }

    func canChangeBrightness(for displayID: CGDirectDisplayID) -> Bool {
        guard isAvailable else { return false }
        if let canChangeFn = symbols.canChangeFn {
            return canChangeFn(displayID)
        }
        return true
    }

    func getBrightness(for displayID: CGDirectDisplayID) -> Float? {
        guard let getBrightnessFn = symbols.getBrightnessFn else { return nil }
        var current: Float = -1.0
        guard getBrightnessFn(displayID, &current) == 0,
              current.isFinite,
              current >= 0.0,
              current <= 1.0 else {
            return nil
        }
        return current
    }

    @discardableResult
    func setBrightness(_ value: Float, for displayID: CGDirectDisplayID, smooth: Bool) -> Bool {
        _ = smooth
        guard value.isFinite else { return false }
        let clamped = min(1.0, max(0.0, value))
        // Empirical macOS 27.3 check: `DisplayServicesSetBrightnessSmooth` can silently no-op
        // while `DisplayServicesSetBrightness` applies deterministically in ~0.006 ms (smoothness is driven
        // by our synchronized 60 Hz S-curve ramp in `LockScreenEdgeLightBrightnessController`).
        if let setBrightnessFn = symbols.setBrightnessFn, setBrightnessFn(displayID, clamped) == 0 {
            return true
        }
        if let setBrightnessSmoothFn = symbols.setBrightnessSmoothFn, setBrightnessSmoothFn(displayID, clamped) == 0 {
            return true
        }
        return false
    }
}

/// Snapshot persisted to disk (0600) only while brightness is actively boosted, allowing crash recovery
/// on next launch if the process is ever terminated abruptly (`SIGKILL`) before restoring brightness.
private nonisolated struct EdgeLightBrightnessRecoveryRecord: Codable, Equatable, Sendable {
    let pid: Int32
    let displayID: UInt32
    let savedBrightness: Float
    let recordedAtEpochSeconds: Double
}

/// Coordinates temporary maximum display brightness during Edge Light illumination with silky S-curve ramping
/// and guaranteed restore.
@MainActor
final class LockScreenEdgeLightBrightnessController {
    static let targetBoostBrightness: Float = 1.0
    static let alreadyMaximumTolerance: Float = 0.995

    private static let maxRecoveryLedgerBytes: Int = 4096

    private let driver: any DisplayBrightnessControlling
    private let recoveryLedgerURL: URL?
    private let monotonicTime: @MainActor () -> TimeInterval
    private let rampFrameSleep: @MainActor () async -> Void

    /// Original pre-boost brightness while Edge Light is actively boosted.
    private var savedBaseline: (displayID: CGDirectDisplayID, brightness: Float)?
    /// Original pre-boost brightness retained while a smooth `0.38 s` restore ramp is still mid-flight,
    /// preventing rapid hide -> show reversal from clobbering the user's true baseline with a mid-ramp value.
    private var pendingRestoreBaseline: (displayID: CGDirectDisplayID, brightness: Float)?
    private var rampTask: Task<Void, Never>?
    private var rampGeneration: UInt64 = 0

    var isBoosted: Bool {
        savedBaseline != nil
    }

    var isRamping: Bool {
        rampTask != nil
    }

    var savedBrightness: Float? {
        savedBaseline?.brightness
    }

    /// Smoothstep S-curve (`3u^2 - 2u^3`) mapping normalized progress `u` in `[0, 1]` to eased progress.
    static func smoothstepProgress(_ u: Double) -> Double {
        let clamped = u.isFinite ? min(1.0, max(0.0, u)) : 1.0
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }

    init(
        driver: any DisplayBrightnessControlling = SystemDisplayBrightnessDriver(),
        recoveryLedgerURL: URL? = nil,
        monotonicTime: @escaping @MainActor () -> TimeInterval = { CACurrentMediaTime() },
        rampFrameSleep: @escaping @MainActor () async -> Void = {
            try? await Task.sleep(for: .milliseconds(16), tolerance: .milliseconds(1))
        }
    ) {
        self.driver = driver
        self.recoveryLedgerURL = recoveryLedgerURL
        self.monotonicTime = monotonicTime
        self.rampFrameSleep = rampFrameSleep
    }

    /// Default production ledger location inside RecognizeMe's private `0700` support directory.
    static func defaultRecoveryLedgerURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("RecognizeMe", isDirectory: true)
            .appendingPathComponent("edgelight-brightness-restore.json", isDirectory: false)
    }

    /// Checks on agent startup whether a previous dead PID left a boosted display un-restored and restores it.
    /// Hardened against symlinks (`O_NOFOLLOW`), non-regular files, cross-UID files, oversized payloads, and NaN/Inf.
    @discardableResult
    func reclaimStaleBoostIfNeeded() -> Float? {
        guard let url = recoveryLedgerURL else { return nil }
        switch readRecoveryLedgerSafely(at: url) {
        case .missing, .rejectedUntrusted:
            // Never touch or delete untrusted symlinks / foreign-owned paths.
            return nil
        case .corrupted:
            removeRecoveryLedger()
            return nil
        case .valid(let record):
            // Only reclaim if the owning PID is no longer alive (avoid racing a live process).
            let myPID = getpid()
            if record.pid != myPID && record.pid > 0 && kill(record.pid, 0) == 0 {
                return nil
            }
            let clamped = min(1.0, max(0.0, record.savedBrightness))
            let displayID = CGDirectDisplayID(record.displayID)
            if driver.canChangeBrightness(for: displayID) {
                _ = driver.setBrightness(clamped, for: displayID, smooth: false)
            }
            removeRecoveryLedger()
            return clamped
        }
    }

    /// Boosts `displayID` brightness to `1.0` if not already boosted and not already at maximum.
    /// When `animated` is true, ramps gently on a 60 Hz S-curve (`0.42 s`) synchronized with Edge Light's fade-in.
    /// If a smooth restore ramp is still mid-flight on the same display, reclaims the TRUE original pre-boost
    /// baseline so rapid hide -> show cycling never corrupts the user's brightness.
    /// Returns the captured pre-boost brightness when a new boost starts, or `nil` if already boosted/max/unsupported.
    @discardableResult
    func boostToMaximumIfNeeded(
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        animated: Bool = true
    ) -> Float? {
        // Idempotent: never overwrite `savedBaseline` while already boosted.
        if savedBaseline != nil {
            return nil
        }

        // If a smooth restore ramp is still settling from a just-extinguished Edge Light:
        // - Same display: preserve its TRUE original brightness and ramp smoothly from the live level back to 1.0.
        // - Different display: finish restoring the old display synchronously before boosting the new one.
        var inheritedBaseline: Float?
        if let pending = pendingRestoreBaseline {
            cancelActiveRamp()
            pendingRestoreBaseline = nil
            if pending.displayID == displayID {
                inheritedBaseline = pending.brightness
            } else {
                _ = driver.setBrightness(pending.brightness, for: pending.displayID, smooth: false)
                removeRecoveryLedger()
            }
        }

        guard driver.isAvailable,
              driver.canChangeBrightness(for: displayID),
              let liveCurrent = driver.getBrightness(for: displayID) else {
            if let inheritedBaseline {
                // Display became unavailable mid-reversal: restore synchronously and clear ledger.
                _ = driver.setBrightness(inheritedBaseline, for: displayID, smooth: false)
                removeRecoveryLedger()
            }
            return nil
        }

        let trueBaseline = inheritedBaseline ?? liveCurrent
        // Already at max brightness (and not reclaiming an in-flight restore) -> no boost or restore needed.
        if inheritedBaseline == nil && trueBaseline >= Self.alreadyMaximumTolerance {
            return nil
        }

        savedBaseline = (displayID: displayID, brightness: trueBaseline)
        writeRecoveryLedger(displayID: displayID, savedBrightness: trueBaseline)

        if !animated {
            cancelActiveRamp()
            let applied = driver.setBrightness(Self.targetBoostBrightness, for: displayID, smooth: false)
            if !applied {
                savedBaseline = nil
                removeRecoveryLedger()
                return nil
            }
            return trueBaseline
        }

        startSmoothBrightnessRamp(
            displayID: displayID,
            from: liveCurrent,
            to: Self.targetBoostBrightness,
            duration: LockScreenEdgeLightSpec.brightnessRampUpDurationSeconds,
            clearLedgerOnFinish: false
        )
        return trueBaseline
    }

    /// Restores the saved pre-boost brightness.
    /// When `animated` is true, glides smoothly on a 60 Hz S-curve (`0.38 s`) back to `savedBrightness`
    /// so eyes never suffer an abrupt dark snap, retaining `pendingRestoreBaseline` and the crash-recovery
    /// ledger until settled.
    /// When `animated` is false (e.g. process shutdown / sleep), cancels any in-flight ramp (including a
    /// pending smooth restore) and restores synchronously.
    @discardableResult
    func restoreIfNeeded(animated: Bool) -> Float? {
        if !animated {
            guard let target = savedBaseline ?? pendingRestoreBaseline else {
                return nil
            }
            savedBaseline = nil
            pendingRestoreBaseline = nil
            cancelActiveRamp()
            removeRecoveryLedger()
            _ = driver.setBrightness(target.brightness, for: target.displayID, smooth: false)
            return target.brightness
        }

        guard let saved = savedBaseline else {
            return nil
        }
        savedBaseline = nil

        let startLevel = driver.getBrightness(for: saved.displayID) ?? Self.targetBoostBrightness
        if abs(startLevel - saved.brightness) < 0.005 {
            pendingRestoreBaseline = nil
            cancelActiveRamp()
            removeRecoveryLedger()
            _ = driver.setBrightness(saved.brightness, for: saved.displayID, smooth: false)
            return saved.brightness
        }

        pendingRestoreBaseline = saved
        startSmoothBrightnessRamp(
            displayID: saved.displayID,
            from: startLevel,
            to: saved.brightness,
            duration: LockScreenEdgeLightSpec.brightnessRampDownDurationSeconds,
            clearLedgerOnFinish: true
        )
        return saved.brightness
    }

    /// Synchronous emergency restore used during shutdown, sleep, or deallocation so any boosted state
    /// or in-flight smooth restore settles immediately before process exit or display sleep.
    func forceFinishPendingRestoreSynchronously() {
        if let target = savedBaseline ?? pendingRestoreBaseline {
            savedBaseline = nil
            pendingRestoreBaseline = nil
            cancelActiveRamp()
            removeRecoveryLedger()
            _ = driver.setBrightness(target.brightness, for: target.displayID, smooth: false)
            return
        }
        // Defensive fallback if a ramp task somehow remained without in-memory baseline.
        if rampTask != nil {
            cancelActiveRamp()
            if let url = recoveryLedgerURL,
               case .valid(let record) = readRecoveryLedgerSafely(at: url) {
                let displayID = CGDirectDisplayID(record.displayID)
                let clamped = min(1.0, max(0.0, record.savedBrightness))
                if driver.canChangeBrightness(for: displayID) {
                    _ = driver.setBrightness(clamped, for: displayID, smooth: false)
                }
                removeRecoveryLedger()
            }
        }
    }

    // MARK: - Smooth 60 Hz S-Curve Brightness Ramp (~0.006 ms per step, Zero GPU Work)

    private func cancelActiveRamp() {
        rampGeneration &+= 1
        rampTask?.cancel()
        rampTask = nil
    }

    private func startSmoothBrightnessRamp(
        displayID: CGDirectDisplayID,
        from startValue: Float,
        to endValue: Float,
        duration: TimeInterval,
        clearLedgerOnFinish: Bool
    ) {
        cancelActiveRamp()
        let gen = rampGeneration
        let clampedStart = startValue.isFinite ? min(1.0, max(0.0, startValue)) : 0.5
        let clampedEnd = endValue.isFinite ? min(1.0, max(0.0, endValue)) : 0.5
        let totalDuration = max(0.016, duration)
        let frameSleep = rampFrameSleep

        rampTask = Task { @MainActor [weak self] in
            var t0: TimeInterval?
            while !Task.isCancelled {
                let finished: Bool = {
                    guard let self, self.rampGeneration == gen else { return true }
                    let now = self.monotonicTime()
                    let startTime: TimeInterval
                    if let existing = t0 {
                        startTime = existing
                    } else {
                        t0 = now
                        startTime = now
                    }
                    let elapsed = now - startTime
                    let u = elapsed.isFinite ? min(1.0, max(0.0, elapsed / totalDuration)) : 1.0
                    // Smoothstep S-curve (`3u^2 - 2u^3`): gentle acceleration and soft landing for dark-adapted eyes.
                    let eased = Self.smoothstepProgress(u)
                    let value = clampedStart + Float(eased) * (clampedEnd - clampedStart)
                    _ = self.driver.setBrightness(value, for: displayID, smooth: false)
                    if u >= 1.0 {
                        if clearLedgerOnFinish {
                            self.pendingRestoreBaseline = nil
                            self.removeRecoveryLedger()
                        }
                        self.rampTask = nil
                        return true
                    }
                    return false
                }()
                if finished { return }
                await frameSleep()
            }
        }
    }

    // MARK: - Crash-Recovery Ledger (0600, O_NOFOLLOW, Bounded Read, Zero Secrets)

    private enum LedgerReadOutcome {
        case missing
        case rejectedUntrusted
        case corrupted
        case valid(EdgeLightBrightnessRecoveryRecord)
    }

    private func readRecoveryLedgerSafely(at url: URL) -> LedgerReadOutcome {
        let path = url.path
        var lst = stat()
        guard lstat(path, &lst) == 0 else {
            return errno == ENOENT ? .missing : .rejectedUntrusted
        }
        // Reject symlinks, FIFOs, directories, or files owned by another user before opening.
        guard (lst.st_mode & S_IFMT) == S_IFREG, lst.st_uid == getuid() else {
            return .rejectedUntrusted
        }

        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            return errno == ENOENT ? .missing : .rejectedUntrusted
        }
        defer { close(fd) }

        var fst = stat()
        guard fstat(fd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFREG,
              fst.st_uid == getuid() else {
            return .rejectedUntrusted
        }
        guard fst.st_size > 0, fst.st_size <= off_t(Self.maxRecoveryLedgerBytes) else {
            return .corrupted
        }

        let expectedBytes = Int(fst.st_size)
        var buffer = Data(count: expectedBytes)
        let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            var total = 0
            while total < expectedBytes {
                let n = read(fd, base.advanced(by: total), expectedBytes - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        guard bytesRead > 0 else { return .corrupted }
        if bytesRead < expectedBytes {
            buffer.removeSubrange(bytesRead..<expectedBytes)
        }

        guard let record = try? JSONDecoder().decode(EdgeLightBrightnessRecoveryRecord.self, from: buffer),
              record.displayID != 0,
              record.savedBrightness.isFinite,
              record.savedBrightness >= 0.0,
              record.savedBrightness <= 1.0,
              record.recordedAtEpochSeconds.isFinite else {
            return .corrupted
        }
        return .valid(record)
    }

    private func writeRecoveryLedger(displayID: CGDirectDisplayID, savedBrightness: Float) {
        guard let url = recoveryLedgerURL,
              displayID != 0,
              savedBrightness.isFinite else {
            return
        }
        let record = EdgeLightBrightnessRecoveryRecord(
            pid: getpid(),
            displayID: UInt32(displayID),
            savedBrightness: min(1.0, max(0.0, savedBrightness)),
            recordedAtEpochSeconds: Date().timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? RecognizeMeSecureFileIO.writePrivateAtomic(data, to: url)
    }

    private func removeRecoveryLedger() {
        guard let url = recoveryLedgerURL else { return }
        let path = url.path
        var lst = stat()
        // Only unlink a regular file owned by current UID (never follow symlinks or remove directories).
        guard lstat(path, &lst) == 0,
              (lst.st_mode & S_IFMT) == S_IFREG,
              lst.st_uid == getuid() else {
            return
        }
        _ = unlink(path)
    }
}
