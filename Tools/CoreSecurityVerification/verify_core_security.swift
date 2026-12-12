// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_core_security.swift
//  RecognizeMe — Automated Core Security & Boundary Regression Suite
//
//  Verifies:
//    S1. LockScreenSessionMonitor rejects spoofed DistributedNotifications (`screenIsLocked`,
//        `screenLockUIIsShown`, `screensaver.didstart`) when WindowServer ground truth is unlocked,
//        while cleanly tracking genuine lock/unlock transitions.
//    S2. RecognizeMeSecureFileIO enforces `0700` on pre-existing `0755` directories, writes `0600`
//        files atomically without `0644` exposure, rejects symlinked directories, and
//        RecognizeMeSecureMemory scrubs writable `CFData` + Swift `Data` buffers.
//    S3. CameraDeviceSelector enforces the physical-camera allowlist, while the enrollment camera
//        selection flow covers built-in priority, explicit consent, cancellation, and revalidation.
//    S4. FeedbackArbiter fails closed (`.lowCaptureQuality`) when Vision `captureQuality` is `nil`.
//    S5. FeedbackArbiter cross-checks hardware ALS against face/frame luminance (no stuck-ALS veto
//        on illuminated faces, backlit dark face still caught) and `sampleFaceLuminance` maps
//        `.upMirrored` Vision coordinates accurately onto raw `CVPixelBuffer` Y-plane.
//    S6. IOHIDAmbientLightSensorReader skips `Built-In` ALS when clamshell lid is closed.
//    S7. EnrollmentAuditLog + RecognizeMeDiagnosticExporter strictly allowlist non-secret logs,
//        exclude `Vault/`, reject symlinked log files, and redact `$HOME` paths to `~`.
//

import AppKit
import AVFoundation
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import Security
import SwiftUI

private nonisolated enum CoreSecurityTestError: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let msg): return msg
        }
    }
}

private nonisolated func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw CoreSecurityTestError.failed(message)
    }
}

private nonisolated final class LockedFlagBox: @unchecked Sendable {
    var isLocked = false
    var isUIShown = false
    var isScreenSaver = false
}

private nonisolated struct TestCameraCandidate: Sendable {
    let uniqueID: String
}

private nonisolated final class CameraSelectionFlowProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var confirmationCount = 0
    private var revalidationCount = 0

    func recordConfirmation() {
        lock.lock()
        confirmationCount += 1
        lock.unlock()
    }

    func recordRevalidation() {
        lock.lock()
        revalidationCount += 1
        lock.unlock()
    }

    func counts() -> (confirmations: Int, revalidations: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (confirmationCount, revalidationCount)
    }
}

@MainActor
private func testS1SessionMonitorSpoofResistance() throws {
    let box = LockedFlagBox()
    let monitor = LockScreenSessionMonitor(
        lockDebounce: 0.01,
        unlockDebounce: 0.01,
        sessionLockedProvider: { box.isLocked },
        lockUIShowingProvider: { box.isUIShown },
        screenSaverRunningProvider: { box.isScreenSaver }
    )
    var snapshots: [LockScreenSessionSnapshot] = []
    monitor.onChange = { snapshots.append($0) }
    monitor.start()
    defer { monitor.stop() }

    let dnc = DistributedNotificationCenter.default()

    // 1. Spoof `com.apple.screenIsLocked` and `com.apple.screensaver.didstart` while unlocked -> MUST stay false.
    dnc.postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
    dnc.postNotificationName(Notification.Name("com.apple.screensaver.didstart"), object: nil, userInfo: nil, deliverImmediately: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))

    try check(!monitor.snapshot.isSessionLocked, "Spoofed screenIsLocked flipped isSessionLocked while unlocked")
    try check(!monitor.snapshot.isLockUIShown, "Spoofed notification flipped isLockUIShown while unlocked")
    try check(!monitor.snapshot.isScreenSaverActive, "Spoofed screensaver.didstart activated saver while unlocked")
    try check(snapshots.isEmpty, "Spoofed notifications must not emit false lock snapshots: \(snapshots)")

    // 2. Genuine lock (`box.isLocked = true`, `box.isUIShown = true`) -> transitions to locked.
    box.isLocked = true
    box.isUIShown = true
    dnc.postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    try check(monitor.snapshot.isSessionLocked && monitor.snapshot.isLockUIShown, "Genuine lock transition failed")

    // 3. Spoof `com.apple.screensaver.didstart` while Lock UI is up and ScreenSaverEngine is NOT running -> MUST ignore.
    dnc.postNotificationName(Notification.Name("com.apple.screensaver.didstart"), object: nil, userInfo: nil, deliverImmediately: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    try check(!monitor.snapshot.isScreenSaverActive && monitor.snapshot.isLockUIShown, "Spoofed screensaver.didstart disabled Lock UI while locked")

    // 4. Genuine unlock -> returns to unlocked.
    box.isLocked = false
    box.isUIShown = false
    dnc.postNotificationName(Notification.Name("com.apple.screenIsUnlocked"), object: nil, userInfo: nil, deliverImmediately: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    try check(!monitor.snapshot.shouldPresentLockIsland, "Genuine unlock transition failed")

    print("[PASS] S1: LockScreenSessionMonitor spoof resistance & WindowServer anchoring verified.")
}

private nonisolated final class MutableSessionLockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _state: CGSessionLockState = .unlocked
    private var _uiConfirmed: Bool = false
    private var _screenSaver: Bool = false
    private var _nowEpoch: TimeInterval = 1_700_000_000.0

    var state: CGSessionLockState {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }

    var uiConfirmed: Bool {
        get { lock.withLock { _uiConfirmed } }
        set { lock.withLock { _uiConfirmed = newValue } }
    }

    var screenSaver: Bool {
        get { lock.withLock { _screenSaver } }
        set { lock.withLock { _screenSaver = newValue } }
    }

    var nowEpoch: TimeInterval {
        get { lock.withLock { _nowEpoch } }
        set { lock.withLock { _nowEpoch = newValue } }
    }
}

@MainActor
private func testS1bSessionMonitorNonImmediateGracePeriod() throws {
    // 1. Pure `evaluateSessionLocked` truth table.
    let t0: TimeInterval = 1_700_000_000.90
    for rawLocked in [false, true] {
        for confirmed in [false, true] {
            for slack: Double in [0, 0.125, 1] {
                for delta: Double in [-2, -0.001, 0, 0.001, 2, 300] {
                    let deadline = t0 + delta
                    let state = CGSessionLockState(rawScreenIsLocked: rawLocked, screenLockedTimeEpoch: deadline)
                    let outcome = LockScreenSessionMonitor.evaluateSessionLock(state: state, nowEpoch: t0,
                        confirmedLockUIShowing: { confirmed }, graceBoundarySlackSeconds: slack)
                    let expectedLock = rawLocked && (confirmed || t0 >= deadline + slack)
                    try check(outcome.isLocked == expectedLock, "Grace boundary mismatch")
                    try check((outcome.graceLockTimeEpoch != nil) == (rawLocked && !expectedLock),
                              "Grace cannot activate a lock presentation")
                }
            }
        }
    }
    try check(
        !LockScreenSessionMonitor.evaluateSessionLocked(
            state: .unlocked,
            nowEpoch: t0,
            confirmedLockUIShowing: { false }
        ),
        "Unlocked state must evaluate to false"
    )
    try check(
        LockScreenSessionMonitor.evaluateSessionLocked(
            state: CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: floor(t0)),
            nowEpoch: t0,
            confirmedLockUIShowing: { false }
        ),
        "Immediate / manual lock (lockedTime <= now) must evaluate to true"
    )
    try check(
        !LockScreenSessionMonitor.evaluateSessionLocked(
            state: CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: floor(t0) + 5.0),
            nowEpoch: t0 + 1.0,
            confirmedLockUIShowing: { false }
        ),
        "5-second grace period (now < lockedTime) must evaluate to false"
    )
    try check(
        !LockScreenSessionMonitor.evaluateSessionLocked(
            state: CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: floor(t0) + Double(Int32.max)),
            nowEpoch: t0 + 7_200.0,
            confirmedLockUIShowing: { false }
        ),
        "'Never' (INT_MAX) delay must remain false even hours after sleep"
    )
    try check(
        LockScreenSessionMonitor.evaluateSessionLocked(
            state: CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: floor(t0) + 300.0),
            nowEpoch: t0 + 1.0,
            confirmedLockUIShowing: { true }
        ),
        "Confirmed Lock UI (screenLockUIIsShowing == 1) must override future lockedTime (NTP skew / manual escalation)"
    )
    try check(
        LockScreenSessionMonitor.evaluateSessionLocked(
            state: CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: nil),
            nowEpoch: t0,
            confirmedLockUIShowing: { false }
        ),
        "Missing CGSSessionScreenLockedTime must fall back cleanly to raw CGSSessionScreenIsLocked"
    )

    // 2. Stateful lid-close + immediate lid-open under non-immediate setting (5 min delay):
    //    `loginwindow` sets CGSSessionScreenIsLocked=true + future CGSSessionScreenLockedTime + posts screenIsLocked,
    //    then lid immediately opens before loginwindow clears CGSSessionScreenIsLocked (No_Lock_UI_Shown).
    let box = MutableSessionLockBox()
    box.nowEpoch = 1_700_001_000.90
    let monitor = LockScreenSessionMonitor(
        lockDebounce: 0.01,
        unlockDebounce: 0.01,
        sessionLockStateProvider: { box.state },
        lockUIShowingProvider: { box.uiConfirmed },
        confirmedLockUIShowingProvider: { box.uiConfirmed },
        screenSaverRunningProvider: { box.screenSaver },
        wallClockEpochProvider: { box.nowEpoch }
    )
    var emissions: [LockScreenSessionSnapshot] = []
    monitor.onChange = { emissions.append($0) }
    monitor.start()
    defer { monitor.stop() }

    let dnc = DistributedNotificationCenter.default()

    // Lid closes with 5-minute password delay -> CGSSessionScreenIsLocked=true, lockedTime=now+300, UI=false.
    box.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: 1_700_001_300.0)
    box.uiConfirmed = false
    dnc.postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    try check(!monitor.snapshot.shouldPresentLockIsland, "Delayed lock at lid close must not present lock state")

    // Lid opens immediately 1.5 s later while CGSSessionScreenIsLocked is still briefly true.
    box.nowEpoch = 1_700_001_002.40
    monitor.recalibrateForWake()
    try check(!monitor.snapshot.shouldPresentLockIsland, "Immediate lid open inside grace period must not present lock state")

    // loginwindow finishes `nullKeybagUnlockForScreenLock` -> `No_Lock_UI_Shown` -> clears CGSSessionScreenIsLocked.
    box.state = .unlocked
    dnc.postNotificationName(Notification.Name("com.apple.screenIsUnlocked"), object: nil, userInfo: nil, deliverImmediately: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    try check(!monitor.snapshot.shouldPresentLockIsland && emissions.isEmpty, "Immediate lid-open in grace period must produce zero lock/unlock transitions: \(emissions)")

    // 3. `tv_usec` 1-second truncation boundary race (5 s setting, closed at .90 -> lockedTime=2005.0, opened at 2005.30 = 4.4 s).
    box.nowEpoch = 1_700_002_000.90
    box.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: 1_700_002_005.0)
    box.uiConfirmed = false
    monitor.recalibrateNow()
    try check(!monitor.snapshot.shouldPresentLockIsland, "5 s delayed lock must stay unlocked at onset")

    box.nowEpoch = 1_700_002_005.30 // Past truncated 2005.0, still < 2006.0 Keybag deadline!
    monitor.recalibrateForWake()
    try check(!monitor.snapshot.shouldPresentLockIsland, "Wake inside 1 s tv_usec truncation boundary with Lock UI down must stay unlocked")

    box.state = .unlocked
    monitor.recalibrateNow()
    try check(emissions.isEmpty, "Boundary-grace wake that cleared must produce zero transitions: \(emissions)")

    // 4. Fast lid-slam boundary wake where Keybag DID lock -> Lock UI shown flips monitor immediately.
    box.nowEpoch = 1_700_003_005.20
    box.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: 1_700_003_005.0)
    box.uiConfirmed = false
    monitor.recalibrateForWake()
    try check(!monitor.snapshot.shouldPresentLockIsland, "Unseen-before-sleep boundary wake with Lock UI down must defer until Lock UI or slack passes")

    box.uiConfirmed = true
    monitor.recalibrateNow()
    try check(
        monitor.snapshot.isSessionLocked && monitor.snapshot.isLockUIShown,
        "Confirmed Lock UI must transition immediately to locked even inside boundary window"
    )

    // Clean unlock reset.
    box.state = .unlocked
    box.uiConfirmed = false
    monitor.recalibrateNow()
    try check(!monitor.snapshot.shouldPresentLockIsland, "Unlock after confirmed lock failed")

    // 5. Wake AFTER grace period expired (`now >= lockedTime + 1.0`) -> activates immediately on wake!
    box.nowEpoch = 1_700_004_000.90
    box.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: 1_700_004_005.0)
    box.uiConfirmed = false
    monitor.recalibrateNow()
    try check(!monitor.snapshot.shouldPresentLockIsland, "Pre-sleep delayed lock must stay unlocked before grace expires")

    box.nowEpoch = 1_700_004_012.00
    monitor.recalibrateForWake()
    try check(
        monitor.snapshot.isSessionLocked && monitor.snapshot.shouldPresentLockIsland,
        "Wake after grace period expired must immediately activate lock state"
    )

    // Clean unlock reset.
    box.state = .unlocked
    box.uiConfirmed = false
    monitor.recalibrateNow()

    // 6. Awake ScreenSaver grace-period expiry timer: transitions automatically once deadline + slack elapses.
    let realTimeBox = MutableSessionLockBox()
    realTimeBox.state = .unlocked
    realTimeBox.uiConfirmed = false
    realTimeBox.screenSaver = true
    let timerMonitor = LockScreenSessionMonitor(
        lockDebounce: 0.01,
        unlockDebounce: 0.01,
        deferInitialQuery: true,
        sessionLockStateProvider: { realTimeBox.state },
        lockUIShowingProvider: { realTimeBox.uiConfirmed },
        confirmedLockUIShowingProvider: { realTimeBox.uiConfirmed },
        screenSaverRunningProvider: { realTimeBox.screenSaver },
        wallClockEpochProvider: { Date().timeIntervalSince1970 }
    )
    timerMonitor.start()
    defer { timerMonitor.stop() }
    // ScreenSaver enters non-immediate grace with `CGSSessionScreenLockedTime` in the future (+0.10 s).
    realTimeBox.state = CGSessionLockState(
        rawScreenIsLocked: true,
        screenLockedTimeEpoch: Date().timeIntervalSince1970 + 0.10
    )
    timerMonitor.recalibrateNow()
    try check(!timerMonitor.snapshot.shouldPresentLockIsland, "Awake grace session must stay unlocked before expiry")
    RunLoop.main.run(until: Date().addingTimeInterval(LockScreenSessionMonitor.delayedLockBoundarySlackSeconds + 0.30))
    try check(
        timerMonitor.snapshot.isSessionLocked && timerMonitor.snapshot.isScreenSaverActive,
        "One-shot grace-expiry timer must transition awake screensaver into locked state once grace elapses"
    )

    print("[PASS] S1b: LockScreenSessionMonitor non-immediate password grace-period & wake-boundary filtering verified.")
}

private nonisolated func testS2SecureFileIOAndMemoryScrubbing(tempRoot: URL) throws {
    // 1. Pre-create a directory with loose `0755` permissions and verify `ensurePrivateDirectory` tightens it to `0700`.
    let looseDir = tempRoot.appendingPathComponent("loose_dir", isDirectory: true)
    try FileManager.default.createDirectory(at: looseDir, withIntermediateDirectories: true)
    _ = chmod(looseDir.path, 0o755)

    try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: looseDir)
    var st = stat()
    try check(lstat(looseDir.path, &st) == 0, "lstat failed on looseDir")
    try check((st.st_mode & 0o777) == 0o700, "Expected 0700 directory permissions, got \(String(st.st_mode & 0o777, radix: 8))")

    // 2. Verify `writePrivateAtomic` writes `0600` files cleanly.
    let secretFile = looseDir.appendingPathComponent("state.json")
    try RecognizeMeSecureFileIO.writePrivateAtomic(Data("{\"ok\":true}".utf8), to: secretFile)
    try check(lstat(secretFile.path, &st) == 0, "lstat failed on secretFile")
    try check((st.st_mode & 0o777) == 0o600, "Expected 0600 file permissions, got \(String(st.st_mode & 0o777, radix: 8))")

    // 3. Verify symlinked directory is rejected fail-closed.
    let targetDir = tempRoot.appendingPathComponent("real_target", isDirectory: true)
    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
    let symlinkDir = tempRoot.appendingPathComponent("symlink_dir")
    try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: targetDir)
    var rejectedSymlink = false
    do {
        try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: symlinkDir)
    } catch {
        rejectedSymlink = true
    }
    try check(rejectedSymlink, "ensurePrivateDirectory must reject symlinked directory")

    // 4. Verify `scrubCFDataIfWritable` + `zeroOut` zeroes both `CFData` and Swift `Data`.
    let cfData = CFDataCreate(nil, [0x53, 0x45, 0x43, 0x52], 4)!
    let cfPtr = CFDataGetBytePtr(cfData)!
    var swiftCopy = Data(count: 4)
    swiftCopy.withUnsafeMutableBytes { dst in
        _ = memcpy(dst.baseAddress!, cfPtr, 4)
    }
    RecognizeMeSecureMemory.scrubCFDataIfWritable(cfData)
    try check(cfPtr[0] == 0 && cfPtr[3] == 0, "CFData heap bytes were not scrubbed")
    RecognizeMeSecureMemory.zeroOut(&swiftCopy)
    try check(swiftCopy.isEmpty, "Swift Data was not cleared by zeroOut")

    print("[PASS] S2: RecognizeMeSecureFileIO (0700/0600/no-symlink) & CFData scrubbing verified.")
}

private nonisolated func testS3CameraSelectorAlignment() throws {
    let builtInPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: "built-in-id",
        externalUniqueID: "uvc-id",
        approvedExternalUniqueID: nil,
        allowsConfirmation: true
    )
    try check(builtInPlan == .builtIn, "Built-in camera must take priority without requesting external-camera confirmation")

    let externalPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: nil,
        externalUniqueID: "uvc-id",
        approvedExternalUniqueID: nil,
        allowsConfirmation: true
    )
    try check(externalPlan == .confirmationRequired("uvc-id"), "Unapproved external camera must require confirmation")
    try check(
        CameraDeviceSelector.selectedExternalUniqueID(for: externalPlan, userConfirmed: true) == "uvc-id",
        "Accepted external-camera confirmation did not select the camera"
    )
    try check(
        CameraDeviceSelector.selectedExternalUniqueID(for: externalPlan, userConfirmed: false) == nil,
        "Rejected external-camera confirmation must fail closed"
    )
    try check(
        CameraDeviceSelector.selectionPlan(
            builtInUniqueID: nil,
            externalUniqueID: nil,
            approvedExternalUniqueID: nil,
            allowsConfirmation: true
        ) == .unavailable,
        "No cameras must produce unavailable"
    )
    try check(
        CameraDeviceSelector.selectionPlan(
            builtInUniqueID: nil,
            externalUniqueID: "uvc-id",
            approvedExternalUniqueID: nil,
            allowsConfirmation: false
        ) == .unavailable,
        "Lock-screen policy must not use an unapproved external camera"
    )
    try check(
        CameraDeviceSelector.selectionPlan(
            builtInUniqueID: nil,
            externalUniqueID: "uvc-id",
            approvedExternalUniqueID: "uvc-id",
            allowsConfirmation: false
        ) == .approvedExternal("uvc-id"),
        "Lock-screen policy must use the exact previously approved camera"
    )

    let confirmedExternal = CameraDeviceIdentity(
        uniqueID: "external-uvc-01",
        localizedName: "USB camera",
        modelID: "UVC model",
        source: .external
    )
    var consentFlow = ExternalCameraConsentFlow()
    consentFlow.recordSelection(confirmedExternal)
    try check(
        consentFlow.approvalIdentity(enrollmentSucceeded: true) == nil,
        "External camera selection without explicit consent must not create approval"
    )
    consentFlow.confirm(confirmedExternal)
    try check(
        consentFlow.approvalIdentity(enrollmentSucceeded: false) == nil,
        "Cancelled or failed enrollment must not create external camera approval"
    )
    try check(
        consentFlow.approvalIdentity(enrollmentSucceeded: true) == confirmedExternal,
        "Approval may be committed only after confirmed external enrollment succeeds"
    )
    consentFlow.recordSelection(
        CameraDeviceIdentity(
            uniqueID: "built-in-id",
            localizedName: "Built-in camera",
            modelID: "Mac camera",
            source: .builtIn
        )
    )
    try check(
        consentFlow.approvalIdentity(enrollmentSucceeded: true) == nil,
        "A built-in camera selected after consent must not persist external approval"
    )

    let physicalUVCAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: false,
        transportType: 0x75736220,
        plugInBundleID: "com.apple.cmio.uvcassistantextension",
        hasValidPluginSignature: true,
        modelID: "UVC Webcam",
        localizedName: "Logitech Webcam"
    )
    try check(physicalUVCAllowed, "Physical third-party UVC camera backed by Apple's CMIO plug-in must be eligible")
    try check(
        CameraDeviceSelector.hasValidExternalPlugInSignature(bundleID: "com.apple.cmio.uvcassistantextension"),
        "The installed Apple UVC Assistant extension must pass its code-signing requirement"
    )
    try check(
        CameraDeviceSelector.isUsableExternalCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            modelID: "Apple Studio Display Camera",
            localizedName: "Studio Display Camera"
        ),
        "Apple external-display UVC cameras must remain eligible after explicit approval"
    )
    try check(
        !CameraDeviceSelector.isAllowedExternalPlugIn(
            bundleID: "com.apple.cmio.uvcassistantextension",
            hasValidAppleSignature: false
        ),
        "The UVC extension identifier alone is not sufficient without Apple signature validation"
    )

    let virtualCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: false,
        transportType: 0x76697274,
        plugInBundleID: "com.apple.cmio.uvcassistantextension",
        hasValidPluginSignature: true,
        modelID: "Virtual Camera",
        localizedName: "Virtual Camera"
    )
    try check(!virtualCameraAllowed, "Virtual transport / naming must be rejected")

    let continuityCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .continuityCamera,
        isConnected: true,
        isSuspended: false,
        transportType: 0,
        plugInBundleID: "com.apple.cmio.ContinuityCaptureAgent",
        hasValidPluginSignature: false,
        modelID: "Continuity Camera",
        localizedName: "iPhone Camera"
    )
    try check(!continuityCameraAllowed, "Continuity Camera must be rejected")

    let thirdPartyCMIOAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: false,
        transportType: 0x75736220,
        plugInBundleID: "com.example.virtualcamera",
        hasValidPluginSignature: false,
        modelID: "External Camera",
        localizedName: "External Camera"
    )
    try check(!thirdPartyCMIOAllowed, "Non-allowlisted third-party CMIO plug-ins must remain rejected")

    let suspendedCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: true,
        transportType: 0x75736220,
        plugInBundleID: "com.apple.cmio.uvcassistantextension",
        hasValidPluginSignature: true,
        modelID: "UVC Webcam",
        localizedName: "USB Webcam"
    )
    try check(!suspendedCameraAllowed, "Suspended external cameras must be rejected")

    let disconnectedCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: false,
        isSuspended: false,
        transportType: 0x75736220,
        plugInBundleID: "com.apple.cmio.uvcassistantextension",
        hasValidPluginSignature: true,
        modelID: "UVC Webcam",
        localizedName: "USB Webcam"
    )
    try check(!disconnectedCameraAllowed, "Disconnected external cameras must be rejected")

    for bypassBundleID in [
        "com.apple.cmio.DAL.iOSScreenCapture",
        "com.apple.cmio.iOSScreenCaptureAssistant",
        "com.apple.cmio.videodriverkithostextension",
        "com.apple.cmio.ContinuityCaptureAgent",
        "com.apple.cmio.LaunchCMIOUserExtensionsAgent",
    ] {
        try check(
            !CameraDeviceSelector.isAllowedExternalPlugIn(
                bundleID: bypassBundleID,
                hasValidAppleSignature: true
            ),
            "Known virtual/screen-capture CMIO identifier \(bypassBundleID) must not be allowlisted"
        )
        try check(
            !CameraDeviceSelector.isUsableExternalCamera(
                deviceType: .external,
                isConnected: true,
                isSuspended: false,
                transportType: 0x75736220,
                plugInBundleID: bypassBundleID,
                hasValidPluginSignature: true,
                modelID: "External Camera",
                localizedName: "External Camera"
            ),
            "Known virtual/screen-capture CMIO identifier \(bypassBundleID) must be rejected"
        )
    }

    // Maintainer Ruling 2: `com.apple.cmio.DAL.VDC-4` is Apple's traditional UVC/display DAL plug-in
    // (NOT a virtual/screen-capture plug-in) and Apple first-party external display cameras (`Apple Inc.`)
    // remain directly usable without extra consent or re-enrollment.
    try check(
        CameraDeviceSelector.isAllowedExternalPlugIn(
            bundleID: "com.apple.cmio.DAL.VDC-4",
            hasValidAppleSignature: true
        ),
        "Apple-signed com.apple.cmio.DAL.VDC-4 must be recognized as a physical UVC/display DAL plug-in"
    )
    try check(
        !CameraDeviceSelector.isAllowedExternalPlugIn(
            bundleID: "com.apple.cmio.DAL.VDC-4",
            hasValidAppleSignature: false
        ),
        "com.apple.cmio.DAL.VDC-4 must still require valid Apple code signature"
    )
    try check(
        CameraDeviceSelector.hasValidExternalPlugInSignature(bundleID: "com.apple.cmio.DAL.VDC-4"),
        "The installed Apple VDC.plugin (com.apple.cmio.DAL.VDC-4) must pass its Apple code-signing check"
    )
    // Verify per-process signature cache consistency.
    try check(
        CameraDeviceSelector.hasValidExternalPlugInSignature(bundleID: "com.apple.cmio.uvcassistantextension")
            && CameraDeviceSelector.hasValidExternalPlugInSignature(bundleID: "com.apple.cmio.DAL.VDC-4"),
        "Cached Apple plug-in signature checks must remain consistent"
    )
    try check(
        !CameraDeviceSelector.isVirtualCamera(
            transportType: 0x75736220,
            deviceType: .external,
            plugInBundleID: "com.apple.cmio.DAL.VDC-4",
            modelID: "Apple Studio Display Camera",
            localizedName: "Studio Display Camera"
        ),
        "com.apple.cmio.DAL.VDC-4 physical display camera must not be classified as virtual"
    )

    try check(
        CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Apple Studio Display Camera",
            localizedName: "Studio Display Camera"
        ),
        "Apple Studio Display camera (UVC extension, Apple Inc.) must be exempt from external consent"
    )
    try check(
        CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cmio.DAL.VDC-4",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Apple Thunderbolt Display Camera",
            localizedName: "Display iSight"
        ),
        "Legacy Apple display camera backed by VDC-4 (Apple Inc.) must be exempt from external consent"
    )
    try check(
        !CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            manufacturer: "Logitech",
            modelID: "C920",
            localizedName: "HD Pro Webcam C920"
        ),
        "Third-party external camera must NOT qualify for Apple display consent exemption"
    )
    try check(
        !CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x76697274,
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Studio Display Camera",
            localizedName: "Studio Display Camera"
        ),
        "Virtual transport must remain rejected even if manufacturer claims Apple Inc."
    )
    try check(
        !CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x626c7565, // Bluetooth ('blue')
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Studio Display Camera",
            localizedName: "Studio Display Camera"
        )
        && !CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x61697270, // AirPlay ('airp')
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Studio Display Camera",
            localizedName: "Studio Display Camera"
        ),
        "Bluetooth and AirPlay transports must be rejected for Apple external display cameras"
    )
    try check(
        !CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cmio.DAL.iOSScreenCapture",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Screen Capture",
            localizedName: "Screen Capture"
        ),
        "Screen-capture plug-in must remain rejected even if manufacturer claims Apple Inc."
    )
    try check(
        CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cameracaptured",
            hasValidPluginSignature: true,
            manufacturer: "Apple Inc.",
            modelID: "Apple Display Camera",
            localizedName: "Apple Display Camera"
        ) && !CameraDeviceSelector.isUsableAppleDisplayCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x75736220,
            plugInBundleID: "com.apple.cameracaptured",
            hasValidPluginSignature: false,
            manufacturer: "Apple Inc.",
            modelID: "Apple Display Camera",
            localizedName: "Apple Display Camera"
        ),
        "Apple display camera backed by built-in capture daemon must require valid Apple code signature"
    )

    // Built-in Mac camera policy across Apple Silicon ISP generations (Issue #12 regression guard):
    // M1/M2/M3 H13 ISP (`com.apple.appleh13camerad`), H16 ISP (`com.apple.appleh16camerad`),
    // Exclaves (`com.apple.cameracaptured`), future H-series daemons, and legacy `AppleCamera` DAL.
    for builtInPlugInID in [
        "com.apple.appleh13camerad",
        "com.apple.appleh16camerad",
        "com.apple.cameracaptured",
        "com.apple.appleh17camerad",
        "com.apple.cameraispd",
        "com.apple.cmio.DAL.AppleCamera",
    ] {
        try check(
            CameraDeviceSelector.isUsableBuiltInCamera(
                deviceType: .builtInWideAngleCamera,
                isConnected: true,
                isSuspended: false,
                transportType: CameraDeviceSelector.builtInTransportType,
                plugInBundleID: builtInPlugInID,
                hasValidPluginSignature: true,
                modelID: "FaceTime HD Camera",
                localizedName: "FaceTime HD Camera"
            ),
            "Built-in Mac camera backed by Apple provider \(builtInPlugInID) must be accepted"
        )
        try check(
            !CameraDeviceSelector.isUsableBuiltInCamera(
                deviceType: .builtInWideAngleCamera,
                isConnected: true,
                isSuspended: false,
                transportType: CameraDeviceSelector.builtInTransportType,
                plugInBundleID: builtInPlugInID,
                hasValidPluginSignature: false,
                modelID: "FaceTime HD Camera",
                localizedName: "FaceTime HD Camera"
            ),
            "Built-in Mac camera provider \(builtInPlugInID) must require valid Apple code signature"
        )
    }

    // Real system binary signature verification for Apple's built-in camera daemons on macOS.
    try check(
        CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.cameracaptured")
            && CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.appleh13camerad")
            && CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.appleh16camerad"),
        "Installed Apple built-in camera system binaries must pass Apple code-signature verification"
    )
    try check(
        !CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.appleh999camerad")
            && CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.appleh13camerad")
            && !CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.cmio.uvcassistantextension")
            && !CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.cmio.DAL.VDC-4")
            && !CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.cmio.ContinuityCaptureAgent")
            && !CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.apple.appleh../evilcamerad")
            && !CameraDeviceSelector.hasValidBuiltInPlugInSignature(bundleID: "com.example.virtualcamera"),
        "Non-existent H-series, external UVC/VDC-4, Continuity, malformed, and third-party bundle IDs must fail built-in signature check"
    )

    // Strict Apple Silicon H-series built-in daemon pattern checks (zero path-traversal surface).
    try check(
        CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh13camerad")
            && CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh16camerad")
            && CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh17camerad"),
        "Valid Apple Silicon H-series camera daemon bundle IDs must match"
    )
    try check(
        !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.applehcamerad")
            && !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh0camerad")
            && !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh013camerad")
            && !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh1234camerad")
            && !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh13/../camerad")
            && !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.apple.appleh1a3camerad")
            && !CameraDeviceSelector.isAppleSiliconBuiltInCameraDaemonBundleID("com.evil.appleh13camerad"),
        "Malformed, leading-zero, or non-Apple H-series camera daemon bundle IDs must be rejected"
    )

    // Built-in path must still fail closed on UVC, VDC-4, Continuity, DriverKit, UserExtensions, clamshell, virtual, and external devices.
    for rejectedBuiltInPlugIn in [
        "com.apple.cmio.uvcassistantextension",
        "com.apple.cmio.DAL.VDC-4",
        "com.apple.cmio.ContinuityCaptureAgent",
        "com.apple.cmio.iOSScreenCaptureAssistant",
        "com.apple.cmio.DAL.iOSScreenCapture",
        "com.apple.cmio.videodriverkithostextension",
        "com.apple.cmio.LaunchCMIOUserExtensionsAgent",
        "com.obsproject.obs-studio.mac-camera-extension",
    ] {
        try check(
            !CameraDeviceSelector.isUsableBuiltInCamera(
                deviceType: .builtInWideAngleCamera,
                isConnected: true,
                isSuspended: false,
                transportType: CameraDeviceSelector.builtInTransportType,
                plugInBundleID: rejectedBuiltInPlugIn,
                hasValidPluginSignature: true,
                modelID: "Camera",
                localizedName: "Camera"
            ),
            "Non-built-in or disallowed plug-in \(rejectedBuiltInPlugIn) must be rejected by built-in camera policy"
        )
    }
    try check(
        !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: true,
            isSuspended: true,
            transportType: CameraDeviceSelector.builtInTransportType,
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: false,
            isSuspended: false,
            transportType: CameraDeviceSelector.builtInTransportType,
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: CameraDeviceSelector.builtInTransportType,
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: true,
            isSuspended: false,
            transportType: 0x76697274,
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: true,
            isSuspended: false,
            transportType: 0x77696669, // Wi-Fi
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: true,
            isSuspended: false,
            transportType: 0x626c7565, // Bluetooth
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: true,
            isSuspended: false,
            transportType: 0x61697270, // AirPlay
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "FaceTime HD Camera",
            localizedName: "FaceTime HD Camera"
        ) && !CameraDeviceSelector.isUsableBuiltInCamera(
            deviceType: .builtInWideAngleCamera,
            isConnected: true,
            isSuspended: false,
            transportType: CameraDeviceSelector.builtInTransportType,
            plugInBundleID: "com.apple.appleh13camerad",
            hasValidPluginSignature: true,
            modelID: "Virtual ISP",
            localizedName: "Virtual Camera"
        ),
        "Suspended (clamshell), disconnected, external-typed, non-physical-transport, and virtual-named built-in cameras must be rejected"
    )

    // Continuity Camera detection for diagnostic PII redaction must catch both `.continuityCamera`
    // and `.external` devices backed by `com.apple.cmio.ContinuityCaptureAgent`.
    try check(
        CameraDeviceSelector.isContinuityCamera(deviceType: .continuityCamera, plugInBundleID: nil)
            && CameraDeviceSelector.isContinuityCamera(
                deviceType: .external,
                plugInBundleID: "com.apple.cmio.ContinuityCaptureAgent"
            )
            && !CameraDeviceSelector.isContinuityCamera(
                deviceType: .builtInWideAngleCamera,
                plugInBundleID: "com.apple.appleh13camerad"
            ),
        "Continuity Camera classification must detect both deviceType and ContinuityCaptureAgent plug-in"
    )

    // Item 14: Approval identity re-verification compares uniqueID, modelID, and manufacturer.
    let approvedMatch = ExternalCameraMatchIdentity(
        uniqueID: "uvc-001",
        modelID: "UVC-Cam-Pro",
        manufacturer: "Logitech"
    )
    let exactMatchPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: nil,
        appleDisplayUniqueID: nil,
        externalCandidate: ExternalCameraMatchIdentity(uniqueID: "uvc-001", modelID: "UVC-Cam-Pro", manufacturer: "Logitech"),
        approvedExternalCamera: approvedMatch,
        allowsConfirmation: false
    )
    try check(exactMatchPlan == .approvedExternal("uvc-001"), "Exact (uniqueID, modelID, manufacturer) match must be approved")

    let wrongModelPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: nil,
        appleDisplayUniqueID: nil,
        externalCandidate: ExternalCameraMatchIdentity(uniqueID: "uvc-001", modelID: "Cloned-Model", manufacturer: "Logitech"),
        approvedExternalCamera: approvedMatch,
        allowsConfirmation: false
    )
    try check(wrongModelPlan == .unavailable, "Mismatched modelID with same uniqueID must fail closed on lock screen")

    let wrongMfgPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: nil,
        appleDisplayUniqueID: nil,
        externalCandidate: ExternalCameraMatchIdentity(uniqueID: "uvc-001", modelID: "UVC-Cam-Pro", manufacturer: "OtherVendor"),
        approvedExternalCamera: approvedMatch,
        allowsConfirmation: true
    )
    try check(wrongMfgPlan == .confirmationRequired("uvc-001"), "Mismatched manufacturer with same uniqueID must require fresh confirmation")

    let appleDisplayPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: nil,
        appleDisplayUniqueID: "apple-studio-display-1",
        externalCandidate: ExternalCameraMatchIdentity(uniqueID: "uvc-001", modelID: "UVC-Cam-Pro", manufacturer: "Logitech"),
        approvedExternalCamera: nil,
        allowsConfirmation: false
    )
    try check(appleDisplayPlan == .appleDisplay, "Apple display camera must be selected on lock screen without approval")

    let builtInBeatsDisplayPlan = CameraDeviceSelector.selectionPlan(
        builtInUniqueID: "built-in-1",
        appleDisplayUniqueID: "apple-studio-display-1",
        externalCandidate: nil,
        approvedExternalCamera: nil,
        allowsConfirmation: false
    )
    try check(builtInBeatsDisplayPlan == .builtIn, "Built-in camera must retain highest priority over Apple external display")

    var mismatchConsentFlow = ExternalCameraConsentFlow()
    mismatchConsentFlow.confirm(CameraDeviceIdentity(uniqueID: "uvc-001", localizedName: "Cam", manufacturer: "Logitech", modelID: "Model-A", source: .external))
    mismatchConsentFlow.recordSelection(CameraDeviceIdentity(uniqueID: "uvc-001", localizedName: "Cam", manufacturer: "Logitech", modelID: "Model-B", source: .external))
    try check(
        mismatchConsentFlow.approvalIdentity(enrollmentSucceeded: true) == nil,
        "ExternalCameraConsentFlow must reject approval if selected modelID differs from confirmed modelID"
    )

    try check(
        !CameraDeviceSelector.isUsableExternalCamera(
            deviceType: .external,
            isConnected: true,
            isSuspended: false,
            transportType: 0x77696669,
            plugInBundleID: "com.apple.cmio.uvcassistantextension",
            hasValidPluginSignature: true,
            modelID: "Wireless Camera",
            localizedName: "Wireless Camera"
        ),
        "Non-physical wireless transport must be rejected"
    )

    let discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
        mediaType: .video,
        position: .unspecified
    )
    for dev in discovery.devices {
        if let bundleID = CameraDeviceSelector.cmioPlugInBundleID(for: dev.uniqueID),
           !bundleID.hasPrefix("com.apple.") {
            try check(CameraDeviceSelector.isVirtualCamera(dev), "Third-party CMIO plug-in \(bundleID) must be classified as virtual")
            try check(!CameraDeviceSelector.isUsableExternalCamera(dev), "Third-party CMIO plug-in \(bundleID) must be rejected")
        }
        if dev.deviceType == .continuityCamera {
            try check(!CameraDeviceSelector.isUsableExternalCamera(dev), "Continuity Camera device must be rejected")
        }
    }
    print("[PASS] S3: built-in priority, external consent, signed physical UVC allowlist & virtual-camera rejection verified.")
}

@MainActor
private func testS3EnrollmentCameraSelectionFlow() async throws {
    func resolve(
        initial: EnrollmentCameraCandidates<TestCameraCandidate>,
        approvedID: String? = nil,
        userAccepted: Bool = true,
        revalidated: EnrollmentCameraCandidates<TestCameraCandidate>,
        probe: CameraSelectionFlowProbe
    ) async -> EnrollmentCameraSelection<TestCameraCandidate> {
        await EnrollmentCameraSelectionFlow.resolve(
            candidates: initial,
            approvedExternalUniqueID: approvedID,
            uniqueID: { $0.uniqueID },
            confirmExternal: { _ in
                probe.recordConfirmation()
                return userAccepted
            },
            revalidate: { _ in
                probe.recordRevalidation()
                return revalidated
            }
        )
    }

    let builtIn = TestCameraCandidate(uniqueID: "built-in-id")
    let external = TestCameraCandidate(uniqueID: "external-uvc-id")

    let builtInProbe = CameraSelectionFlowProbe()
    let builtInSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: builtIn, external: external),
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: nil),
        probe: builtInProbe
    )
    guard case .builtIn(let selectedBuiltIn) = builtInSelection else {
        throw CoreSecurityTestError.failed("Engine selection flow did not prefer the available built-in camera")
    }
    try check(selectedBuiltIn.uniqueID == builtIn.uniqueID, "Built-in selection returned the wrong device")
    let builtInCounts = builtInProbe.counts()
    try check(
        builtInCounts.confirmations == 0 && builtInCounts.revalidations == 0,
        "Built-in camera selection must not prompt or re-enumerate"
    )

    let acceptedProbe = CameraSelectionFlowProbe()
    let acceptedSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: nil, external: external),
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: external),
        probe: acceptedProbe
    )
    guard case .external(let acceptedCamera, let acceptedID) = acceptedSelection else {
        throw CoreSecurityTestError.failed("Accepted external camera was not selected by the engine flow")
    }
    try check(
        acceptedCamera.uniqueID == external.uniqueID && acceptedID == external.uniqueID,
        "Accepted external selection must retain the revalidated camera identity"
    )
    let acceptedCounts = acceptedProbe.counts()
    try check(
        acceptedCounts.confirmations == 1 && acceptedCounts.revalidations == 1,
        "External camera must be confirmed once and revalidated after confirmation"
    )

    let rejectedProbe = CameraSelectionFlowProbe()
    let rejectedSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: nil, external: external),
        userAccepted: false,
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: external),
        probe: rejectedProbe
    )
    guard case .cancelled = rejectedSelection else {
        throw CoreSecurityTestError.failed("Declined external-camera consent must cancel enrollment")
    }
    let rejectedCounts = rejectedProbe.counts()
    try check(
        rejectedCounts.confirmations == 1 && rejectedCounts.revalidations == 0,
        "Declined consent must not re-enumerate or select an external camera"
    )

    let noConfirmationSelection = await EnrollmentCameraSelectionFlow.resolve(
        candidates: EnrollmentCameraCandidates(builtIn: nil, external: external),
        approvedExternalUniqueID: nil,
        uniqueID: { $0.uniqueID },
        confirmExternal: nil,
        revalidate: { _ in
            EnrollmentCameraCandidates(builtIn: nil, external: external)
        }
    )
    guard case .unavailable = noConfirmationSelection else {
        throw CoreSecurityTestError.failed("Unapproved external camera without a consent handler must fail closed")
    }

    let noCameraProbe = CameraSelectionFlowProbe()
    let noCameraSelection = await resolve(
        initial: EnrollmentCameraCandidates<TestCameraCandidate>(builtIn: nil, external: nil),
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: nil),
        probe: noCameraProbe
    )
    guard case .noCamera = noCameraSelection else {
        throw CoreSecurityTestError.failed("An empty discovery result must report no camera")
    }

    let removedProbe = CameraSelectionFlowProbe()
    let removedSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: nil, external: external),
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: nil),
        probe: removedProbe
    )
    guard case .unavailable = removedSelection else {
        throw CoreSecurityTestError.failed("An external camera removed during consent must fail unavailable")
    }

    let replacementCamera = TestCameraCandidate(uniqueID: "different-uvc-id")
    let replacedProbe = CameraSelectionFlowProbe()
    let replacedSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: nil, external: external),
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: replacementCamera),
        probe: replacedProbe
    )
    guard case .unavailable = replacedSelection else {
        throw CoreSecurityTestError.failed("A different external device after consent must not be selected")
    }

    let builtInAppearedProbe = CameraSelectionFlowProbe()
    let builtInAppearedSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: nil, external: external),
        revalidated: EnrollmentCameraCandidates(builtIn: builtIn, external: nil),
        probe: builtInAppearedProbe
    )
    guard case .builtIn(let lateBuiltIn) = builtInAppearedSelection else {
        throw CoreSecurityTestError.failed("A built-in camera appearing during consent must take priority")
    }
    try check(lateBuiltIn.uniqueID == builtIn.uniqueID, "Revalidation returned the wrong newly available built-in camera")

    let approvedProbe = CameraSelectionFlowProbe()
    let approvedSelection = await resolve(
        initial: EnrollmentCameraCandidates(builtIn: nil, external: external),
        approvedID: external.uniqueID,
        revalidated: EnrollmentCameraCandidates(builtIn: nil, external: nil),
        probe: approvedProbe
    )
    guard case .external(let previouslyApprovedCamera, let previouslyApprovedID) = approvedSelection else {
        throw CoreSecurityTestError.failed("Previously approved external camera was not selected")
    }
    try check(
        previouslyApprovedCamera.uniqueID == external.uniqueID && previouslyApprovedID == external.uniqueID,
        "Previously approved external selection must preserve its approved identity"
    )
    let approvedCounts = approvedProbe.counts()
    try check(
        approvedCounts.confirmations == 0 && approvedCounts.revalidations == 0,
        "Previously approved camera must not prompt during enrollment"
    )

    // Apple display exemption & full (uniqueID, modelID, manufacturer) revalidation flow.
    struct FullTestCameraCandidate: Sendable {
        let matchIdentity: ExternalCameraMatchIdentity
    }
    let appleDisplayCand = FullTestCameraCandidate(
        matchIdentity: ExternalCameraMatchIdentity(uniqueID: "studio-display-1", modelID: "Apple Studio Display", manufacturer: "Apple Inc.")
    )
    let extA = FullTestCameraCandidate(
        matchIdentity: ExternalCameraMatchIdentity(uniqueID: "usb-cam-1", modelID: "C920", manufacturer: "Logitech")
    )
    let extSpoofedModel = FullTestCameraCandidate(
        matchIdentity: ExternalCameraMatchIdentity(uniqueID: "usb-cam-1", modelID: "Spoofed-C920", manufacturer: "Logitech")
    )

    let displayProbe = CameraSelectionFlowProbe()
    let displaySelection = await EnrollmentCameraSelectionFlow.resolve(
        candidates: EnrollmentCameraCandidates(builtIn: nil, appleDisplay: appleDisplayCand, external: extA),
        approvedExternalCamera: nil,
        matchIdentity: { $0.matchIdentity },
        confirmExternal: { _ in
            displayProbe.recordConfirmation()
            return true
        },
        revalidate: { _ in
            displayProbe.recordRevalidation()
            return EnrollmentCameraCandidates(builtIn: nil, appleDisplay: nil, external: nil)
        }
    )
    guard case .appleDisplay(let chosenDisplay) = displaySelection else {
        throw CoreSecurityTestError.failed("Apple display camera must be selected directly without confirmation")
    }
    try check(chosenDisplay.matchIdentity == appleDisplayCand.matchIdentity, "Wrong Apple display selected")
    try check(displayProbe.counts().confirmations == 0 && displayProbe.counts().revalidations == 0, "Apple display must not prompt or revalidate")

    let modelSwapSelection = await EnrollmentCameraSelectionFlow.resolve(
        candidates: EnrollmentCameraCandidates(builtIn: nil, appleDisplay: nil, external: extA),
        approvedExternalCamera: nil,
        matchIdentity: { $0.matchIdentity },
        confirmExternal: { _ in true },
        revalidate: { _ in
            EnrollmentCameraCandidates(builtIn: nil, appleDisplay: nil, external: extSpoofedModel)
        }
    )
    guard case .unavailable = modelSwapSelection else {
        throw CoreSecurityTestError.failed("Post-consent revalidation must reject a device whose modelID changed despite identical uniqueID")
    }

    let mfgMismatchApprovedSelection = await EnrollmentCameraSelectionFlow.resolve(
        candidates: EnrollmentCameraCandidates(builtIn: nil, appleDisplay: nil, external: extA),
        approvedExternalCamera: ExternalCameraMatchIdentity(uniqueID: "usb-cam-1", modelID: "C920", manufacturer: "DifferentMfg"),
        matchIdentity: { $0.matchIdentity },
        confirmExternal: nil,
        revalidate: { _ in EnrollmentCameraCandidates(builtIn: nil, appleDisplay: nil, external: nil) }
    )
    guard case .unavailable = mfgMismatchApprovedSelection else {
        throw CoreSecurityTestError.failed("Previously approved record with mismatched manufacturer must not auto-approve")
    }

    print("[PASS] S3b: engine enrollment selection, Apple display exemption, full identity revalidation & consent cancellation verified.")
}

private nonisolated func testS5ExternalCameraKeychainStoreAndIPC() async throws {
    // Generate every combination of backend availability and delete faults.
    for legacyOnly in [false, true] {
        for dpFailure in [false, true] {
            for legacyFailure in [false, true] {
                let backend = InMemoryKeychainBackend()
                backend.simulateMissingEntitlement = legacyOnly
                backend.failDPDelete = dpFailure
                backend.failLegacyDelete = legacyFailure
                let store = RecognizeMeKeychainItemStore(service: "fixture", account: "test", backend: backend)
                for dp in [false, true] where !dp || !legacyOnly {
                    backend.seed(service: "fixture", account: "test", data: Data([1]), label: "fixture", dataProtection: dp)
                }
                let succeeded = (try? store.deleteIfPresent()) != nil
                try check(succeeded == (!legacyFailure && (legacyOnly || !dpFailure)), "Delete acknowledged a partial result")
                backend.failDPDelete = false
                backend.failLegacyDelete = false
                try store.deleteIfPresent()
                try store.deleteIfPresent()
                let remaining = backend.snapshot()
                try check(remaining.dpItems.isEmpty && remaining.legacyItems.isEmpty, "Retry must remove both copies")
            }
        }
    }

    // 1. Mock Keychain store CRUD, error propagation, and Data Protection fallback (ZERO real Keychain touches).
    let mockBackend = InMemoryKeychainBackend()
    let store = ExternalCameraApprovalStore(keychainBackend: mockBackend)
    let emptyLoaded = try store.load()
    try check(emptyLoaded == nil, "Empty mock Keychain must return nil approval record")

    let camIdentity = CameraDeviceIdentity(
        uniqueID: "USB-VID046D-PID082D-SN123456",
        localizedName: "HD Pro Webcam C920",
        manufacturer: "Logitech",
        modelID: "UVC Camera VendorID_1133 ProductID_2093",
        source: .external
    )
    let record = ExternalCameraApprovalRecord(identity: camIdentity)
    try store.save(record)
    let loaded = try store.load()
    try check(loaded == record, "ExternalCameraApprovalStore save/load round-trip mismatch")
    try check(loaded?.matchIdentity == camIdentity.matchIdentity, "Stored matchIdentity must preserve uniqueID, modelID, and manufacturer")
    try check(
        !camIdentity.auditSummary.contains(camIdentity.uniqueID)
            && camIdentity.auditSummary.contains("modelID=")
            && camIdentity.auditSummary.contains("uidHash="),
        "Audit summary must include sanitized modelID + hashed uniqueID without leaking raw uniqueID"
    )
    let sanitizedControl = CameraDeviceIdentity.sanitizeAuditToken("Cam\u{0007}\u{001B}\nModel\tX", maxLength: 10)
    try check(
        sanitizedControl == "Cam___Mode",
        "sanitizeAuditToken must scrub control characters and respect maxLength, got \(sanitizedControl)"
    )

    // Decoding persisted JSON must also normalize `manufacturer` whitespace.
    let unnormalizedJSON = #"{"uniqueID":"u1","localizedName":"Cam","manufacturer":"  Logitech  ","modelID":"m1","approvedAtISO8601":"2026-12-08T00:00:00Z"}"#
    let decodedNormalized = try JSONDecoder().decode(ExternalCameraApprovalRecord.self, from: Data(unnormalizedJSON.utf8))
    try check(
        decodedNormalized.manufacturer == "Logitech",
        "ExternalCameraApprovalRecord JSON decode must normalize manufacturer whitespace"
    )
    let blankMfgJSON = #"{"uniqueID":"u1","localizedName":"Cam","manufacturer":"   ","modelID":"m1","approvedAtISO8601":"2026-12-08T00:00:00Z"}"#
    let decodedBlankMfg = try JSONDecoder().decode(ExternalCameraApprovalRecord.self, from: Data(blankMfgJSON.utf8))
    try check(
        decodedBlankMfg.manufacturer == nil,
        "ExternalCameraApprovalRecord JSON decode must normalize blank manufacturer to nil"
    )

    // Data Protection Keychain delete failure must NOT be masked by a stale legacy delete succeeding.
    mockBackend.seed(
        service: ExternalCameraApprovalStore.defaultService,
        account: ExternalCameraApprovalStore.defaultAccount,
        data: try JSONEncoder().encode(record),
        label: "Legacy Duplicate",
        dataProtection: false
    )
    mockBackend.failDPDelete = true
    var dpDeleteErrorSurfaced = false
    do { try store.revoke() }
    catch ExternalCameraApprovalStoreError.keychainDeleteFailed { dpDeleteErrorSurfaced = true }
    mockBackend.failDPDelete = false
    try check(
        dpDeleteErrorSurfaced,
        "Data Protection Keychain delete failure must not be masked when legacy Keychain delete succeeds"
    )
    try store.save(record)

    // Fail-closed on write / read / corrupted payload / empty uniqueID.
    mockBackend.failDPUpsert = true
    var writeFailed = false
    do { try store.save(record) }
    catch ExternalCameraApprovalStoreError.keychainWriteFailed { writeFailed = true }
    try check(writeFailed, "Keychain upsert failure must throw .keychainWriteFailed")
    mockBackend.failDPUpsert = false

    mockBackend.failDPLoad = true
    var readFailed = false
    do { _ = try store.load() }
    catch ExternalCameraApprovalStoreError.keychainReadFailed { readFailed = true }
    try check(readFailed, "Keychain load failure must throw .keychainReadFailed")
    mockBackend.failDPLoad = false

    mockBackend.seed(
        service: ExternalCameraApprovalStore.defaultService,
        account: ExternalCameraApprovalStore.defaultAccount,
        data: Data("{not-valid-json".utf8),
        label: "Corrupt",
        dataProtection: true
    )
    var invalidRecordThrown = false
    do { _ = try store.load() }
    catch ExternalCameraApprovalStoreError.invalidRecord { invalidRecordThrown = true }
    try check(invalidRecordThrown, "Corrupted Keychain approval payload must fail closed with .invalidRecord")

    // Unprofiled build fallback (`errSecMissingEntitlement` -> legacy slot).
    mockBackend.simulateMissingEntitlement = true
    try store.save(record)
    let legacyLoaded = try store.load()
    try check(legacyLoaded == record, "Fallback legacy Keychain slot must round-trip when DP entitlement is missing")
    try store.revoke()
    let afterLegacyRevoke = try store.load()
    try check(afterLegacyRevoke == nil, "Revoking approval must clear legacy slot cleanly")
    mockBackend.simulateMissingEntitlement = false
    try store.save(record)

    // 2. Authenticated Unix domain socket IPC revocation + detailed result codes (Item 15 & Item 16).
    let sockDir = URL(fileURLWithPath: "/tmp/rm-cs-\(getpid())-\(UInt32.random(in: 1000...9999))", isDirectory: true)
    try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: sockDir)
    defer { try? FileManager.default.removeItem(at: sockDir) }
    let socketURL = sockDir.appendingPathComponent("a.sock")

    let missingResult = await RecognizeMeCommandClient.sendAndWaitDetailed(
        command: RecognizeMeIPC.Command.revokeExternalCameraApproval.rawValue,
        timeoutSeconds: 0.5,
        socketURL: socketURL
    )
    try check(
        missingResult == .connectionFailed && missingResult.isRetryableConnectionFailure,
        "Unbound IPC socket must report retryable .connectionFailed, got \(missingResult)"
    )

    let server = RecognizeMeCommandServer(socketURL: socketURL)
    let started = server.startWithReply { envelope in
        if envelope.command == RecognizeMeIPC.Command.resetLockout.rawValue {
            return .resetFailed(.keychain)
        }
        guard envelope.command == RecognizeMeIPC.Command.revokeExternalCameraApproval.rawValue else {
            return .err
        }
        do {
            try store.revoke()
            return .ok
        } catch {
            return .err
        }
    }
    defer { server.stop() }
    try check(started, "RecognizeMeCommandServer failed to bind test socket at \(socketURL.path)")

    let resetResult = await RecognizeMeCommandClient.sendAndWaitDetailed(
        command: RecognizeMeIPC.Command.resetLockout.rawValue, socketURL: socketURL
    )
    try check(resetResult == .resetFailed(.keychain), "A failed reset must carry the agent's result over IPC")

    let revokeOK = await RecognizeMeCommandClient.sendAndWaitDetailed(
        command: RecognizeMeIPC.Command.revokeExternalCameraApproval.rawValue,
        timeoutSeconds: 1.5,
        socketURL: socketURL
    )
    try check(revokeOK == .ok, "Authenticated IPC revocation must succeed with .ok, got \(revokeOK)")
    let afterIPCRevoke = try store.load()
    try check(afterIPCRevoke == nil, "IPC revokeExternalCameraApproval must remove approval record from mock Keychain")

    // Explicit server failure (`err\n`) MUST return `.serverError` (`!isRetryableConnectionFailure`) so PrefPane stops immediately.
    mockBackend.failDPDelete = true
    let revokeServerErr = await RecognizeMeCommandClient.sendAndWaitDetailed(
        command: RecognizeMeIPC.Command.revokeExternalCameraApproval.rawValue,
        timeoutSeconds: 1.5,
        socketURL: socketURL
    )
    mockBackend.failDPDelete = false
    try check(
        revokeServerErr == .serverError && !revokeServerErr.isRetryableConnectionFailure,
        "Explicit server err reply must return non-retryable .serverError, got \(revokeServerErr)"
    )

    let unknownCmdErr = await RecognizeMeCommandClient.sendAndWaitDetailed(
        command: "unknownCommand",
        timeoutSeconds: 1.5,
        socketURL: socketURL
    )
    try check(
        unknownCmdErr == .serverError && !unknownCmdErr.isRetryableConnectionFailure,
        "Unknown IPC command must return non-retryable .serverError, got \(unknownCmdErr)"
    )

    print("[PASS] S8: ExternalCameraApprovalStore (mock Keychain) & authenticated IPC revocation/error codes verified.")
}

@MainActor
private func testS6ExternalCameraConfirmationFirstScreenVisibility(xcstringsPath: String?) throws {
    _ = NSApplication.shared

    let sampleIdentity = CameraDeviceIdentity(
        uniqueID: "USB-046D-082D-TEST",
        localizedName: "Logitech Brio 4K Ultra HD Stream Edition",
        manufacturer: "Logitech Inc.",
        modelID: "UVC Camera VendorID_1133 ProductID_2142",
        source: .external
    )

    let expectedEnglishMessage =
        "No built-in camera was found.\n\n"
        + "An external camera may not recognize your face as reliably as a built-in camera. "
        + "Another device can also copy its identity. Use only a camera you trust."

    struct LocalizedCopy {
        let lang: String
        let title: String
        let message: String
        let useButton: String
        let cancelButton: String
    }

    var casesToCheck: [LocalizedCopy] = []
    if let xcstringsPath {
        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: xcstringsPath)),
              let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
              let strings = root["strings"] as? [String: Any] else {
            throw CoreSecurityTestError.failed("Failed to parse Localizable.xcstrings at \(xcstringsPath)")
        }
        func value(_ key: String, _ lang: String) -> String? {
            guard let entry = strings[key] as? [String: Any],
                  let locs = entry["localizations"] as? [String: Any],
                  let loc = locs[lang] as? [String: Any],
                  let unit = loc["stringUnit"] as? [String: Any] else {
                return nil
            }
            return unit["value"] as? String
        }
        guard let titleEntry = strings["camera.external.confirm.title"] as? [String: Any],
              let locs = titleEntry["localizations"] as? [String: Any] else {
            throw CoreSecurityTestError.failed("Missing camera.external.confirm.title localizations in \(xcstringsPath)")
        }
        for lang in locs.keys.sorted() {
            guard let t = value("camera.external.confirm.title", lang),
                  let m = value("camera.external.confirm.message", lang),
                  let u = value("camera.external.confirm.use", lang),
                  let c = value("enroll.action.cancel", lang) else {
                throw CoreSecurityTestError.failed("Incomplete external-camera confirmation strings for locale \(lang)")
            }
            if lang == "en" {
                try check(
                    m == expectedEnglishMessage,
                    "English camera.external.confirm.message must match design brief verbatim, got: \(m)"
                )
            }
            casesToCheck.append(LocalizedCopy(lang: lang, title: t, message: m, useButton: u, cancelButton: c))
        }
        try check(casesToCheck.count >= 40, "Expected at least 40 locales in S6 layout check, got \(casesToCheck.count)")
    } else {
        casesToCheck.append(LocalizedCopy(
            lang: "en",
            title: "External Camera Detected",
            message: expectedEnglishMessage,
            useButton: "Use Camera",
            cancelButton: "Cancel"
        ))
    }

    func findFirstScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findFirstScrollView(in: sub) { return found }
        }
        return nil
    }

    // Verify device card exposes ONLY name + manufacturer (never technical modelID / VendorID / ProductID).
    let inspectView = ExternalCameraConfirmationView(
        identity: sampleIdentity,
        language: nil,
        onUseCamera: {},
        onCancel: {}
    )
    try check(
        inspectView.displayedDeviceLines == [sampleIdentity.localizedName, "Logitech Inc."],
        "ExternalCameraConfirmationView must display strictly name + manufacturer (no modelID/VendorID/ProductID), got \(inspectView.displayedDeviceLines)"
    )

    let windowSize = NSSize(
        width: TutorialLayoutConstants.macWindowWidth,
        height: TutorialLayoutConstants.macWindowHeight
    )
    let renderDir = ProcessInfo.processInfo.environment["RECOGNIZEME_RENDER_CONFIRM_DIR"]
    var worstOverflow: CGFloat = -.greatestFiniteMagnitude
    var worstLang = ""
    var overflowingLangs: [(String, CGFloat, CGFloat)] = []

    for item in casesToCheck {
        let makeView: (ColorScheme?) -> AnyView = { scheme in
            let base = ExternalCameraConfirmationView(
                identity: sampleIdentity,
                language: AppLocaleOverride(identifier: item.lang),
                onUseCamera: {},
                onCancel: {},
                copyOverride: ExternalCameraConfirmationView.Copy(
                    title: item.title,
                    message: item.message,
                    useButtonTitle: item.useButton,
                    cancelButtonTitle: item.cancelButton
                )
            )
            .frame(width: windowSize.width, height: windowSize.height)
            if let scheme {
                return AnyView(
                    base
                        .preferredColorScheme(scheme)
                        .environment(\.controlActiveState, .key)
                )
            }
            return AnyView(base)
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let hosting = NSHostingView(rootView: makeView(nil))
        hosting.frame = NSRect(origin: .zero, size: windowSize)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        hosting.layoutSubtreeIfNeeded()

        guard let scrollView = findFirstScrollView(in: hosting),
              let docView = scrollView.documentView else {
            throw CoreSecurityTestError.failed("ExternalCameraConfirmationView missing NSScrollView for locale \(item.lang)")
        }
        let viewportHeight = scrollView.contentView.bounds.height
        let docHeight = docView.frame.height
        let overflow = docHeight - viewportHeight
        if overflow > worstOverflow {
            worstOverflow = overflow
            worstLang = item.lang
        }
        if overflow > 1.0 {
            overflowingLangs.append((item.lang, docHeight, viewportHeight))
        }

        if let renderDir, ["en", "de"].contains(item.lang) {
            let outDirURL = URL(fileURLWithPath: renderDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
            let modes: [(name: String, appearance: NSAppearance.Name, scheme: ColorScheme)] = [
                ("light", .aqua, .light),
                ("dark", .darkAqua, .dark),
            ]
            for mode in modes {
                let renderWindow = NSWindow(
                    contentRect: NSRect(origin: .zero, size: windowSize),
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                renderWindow.titleVisibility = .hidden
                renderWindow.titlebarAppearsTransparent = true
                let appAppearance = NSAppearance(named: mode.appearance)
                renderWindow.appearance = appAppearance
                let renderHost = NSHostingView(rootView: makeView(mode.scheme))
                renderHost.appearance = appAppearance
                renderHost.frame = NSRect(origin: .zero, size: windowSize)
                renderWindow.contentView = renderHost
                renderWindow.center()
                renderWindow.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)
                RunLoop.main.run(until: Date().addingTimeInterval(0.35))
                let outFile = outDirURL.appendingPathComponent("confirm-\(item.lang)-\(mode.name).png").path
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-o", "-l", "\(renderWindow.windowNumber)", outFile]
                try? proc.run()
                proc.waitUntilExit()
                renderWindow.orderOut(nil)
            }
        }
    }

    try check(
        overflowingLangs.isEmpty,
        "ExternalCameraConfirmationView overflowed 416x560 first screen: \(overflowingLangs.map { "\($0.0): doc=\(Int($0.1)) > view=\(Int($0.2))" }.joined(separator: ", "))"
    )
    print(String(
        format: "[PASS] S9: ExternalCameraConfirmationView fits 416x560 Onboarding window across %d locales (max doc-viewport delta=%.1f pt in %@).",
        casesToCheck.count,
        worstOverflow,
        worstLang
    ))
}

private nonisolated func testS4FeedbackArbiterFailClosedQuality() throws {
    let arbiter = FeedbackArbiter(configuration: .defaultMac)
    let nilQualityMetrics = FrameGateMetrics(
        timestamp: 1.0,
        validFaceCount: 1,
        visibleFaceCenter: CGPoint(x: 0.5, y: 0.5),
        faceSpan: 0.40,
        pitchDegrees: 0.0,
        yawDegrees: 0.0,
        isExtremePose: false,
        isFaceOccluded: false,
        areEyesClosedOrCovered: false,
        captureQuality: nil,
        estimatedLux: 120.0,
        lightingSource: .alsDirect,
        meanLuminance: 128.0,
        brightClippedRatio: 0.0
    )
    let fault = arbiter.evaluateRawFault(for: nilQualityMetrics)
    try check(fault == .lowCaptureQuality, "Missing captureQuality (nil) must fail closed with .lowCaptureQuality, got \(String(describing: fault))")
    print("[PASS] S4: FeedbackArbiter fail-closed quality gate verified.")
}

private nonisolated func testS5LightingCrossCheckAndFaceLuminance() throws {
    let arbiter = FeedbackArbiter(configuration: .defaultMac)

    func makeMetrics(
        timestamp: TimeInterval,
        lux: Double?,
        source: LightingSignalSource = .alsDirect,
        meanLuma: Double,
        faceLuma: Double? = nil
    ) -> FrameGateMetrics {
        FrameGateMetrics(
            timestamp: timestamp,
            validFaceCount: 1,
            visibleFaceCenter: CGPoint(x: 0.5, y: 0.5),
            faceSpan: 0.40,
            pitchDegrees: 0.0,
            yawDegrees: 0.0,
            isExtremePose: false,
            isFaceOccluded: false,
            areEyesClosedOrCovered: false,
            captureQuality: 0.65,
            estimatedLux: lux,
            lightingSource: source,
            meanLuminance: meanLuma,
            brightClippedRatio: 0.0,
            faceMeanLuminance: faceLuma
        )
    }

    // 1. Stuck/shaded ALS (0 lx) + dark room background (meanLuma=35) + well-lit face (phone/screen light, faceLuma=95)
    //    MUST NOT be vetoed as `.sceneTooDark`.
    let litFaceResult = arbiter.process(makeMetrics(timestamp: 1.0, lux: 0.0, meanLuma: 35.0, faceLuma: 95.0))
    try check(litFaceResult.isQualifiedFrame && litFaceResult.rawFrameFault == nil,
              "Well-lit face (faceLuma=95) must not be vetoed by ALS=0 lx, got \(String(describing: litFaceResult.rawFrameFault))")

    // 2. Truly dark scene (ALS=2 lx, faceLuma=40 < 58) MUST trigger `.sceneTooDark`.
    arbiter.reset()
    let dark1 = arbiter.process(makeMetrics(timestamp: 1.0, lux: 2.0, meanLuma: 38.0, faceLuma: 40.0))
    let dark2 = arbiter.process(makeMetrics(timestamp: 1.4, lux: 2.0, meanLuma: 38.0, faceLuma: 40.0))
    try check(dark1.rawFrameFault == .sceneTooDark && dark2.displayedFeedback == .sceneTooDark,
              "Truly dark face with low ALS must trigger .sceneTooDark")

    // 3. ALS hysteresis stays active for marginal faceLuma=42 at 18 lx (< 24 lx exit),
    //    and clears immediately once the face becomes clearly illuminated (faceLuma=85) or ALS >= 24 lx.
    let stillDark = arbiter.process(makeMetrics(timestamp: 1.8, lux: 18.0, meanLuma: 42.0, faceLuma: 42.0))
    try check(stillDark.displayedFeedback == .sceneTooDark, "Hysteresis should hold .sceneTooDark at 18 lx for dim face")
    let phoneIlluminated = arbiter.process(makeMetrics(timestamp: 2.0, lux: 5.0, meanLuma: 42.0, faceLuma: 85.0))
    try check(phoneIlluminated.isQualifiedFrame && phoneIlluminated.displayedFeedback == nil,
              "Illuminating the face (faceLuma=85) must clear .sceneTooDark immediately even when ALS stays at 5 lx")

    // 4. Backlit dark face in bright room (ALS=300 lx, whole frame=160, faceLuma=20 < 26) MUST trigger `.sceneTooDark`.
    arbiter.reset()
    let backlit = arbiter.evaluateRawFault(for: makeMetrics(timestamp: 3.0, lux: 300.0, meanLuma: 160.0, faceLuma: 20.0))
    try check(backlit == .sceneTooDark, "Backlit dark face (faceLuma=20) must trigger .sceneTooDark, got \(String(describing: backlit))")

    // 5. Verify `FaceCropExtractor.sampleFaceLuminance` coordinate transform (`.upMirrored` -> raw Y plane).
    var pb: CVPixelBuffer?
    let width = 100
    let height = 100
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        nil,
        &pb
    )
    try check(status == kCVReturnSuccess && pb != nil, "Failed to allocate test CVPixelBuffer")
    let pixelBuffer = pb!
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)!.assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    // Fill entire frame with video-range black (Y = 16).
    for y in 0..<height {
        memset(base.advanced(by: y * bpr), 16, width)
    }
    // Paint raw top-right quadrant (x: 60..<90, y: 10..<40) bright (Y = 200).
    // Under `.upMirrored` with bottom-left Vision coordinates, this maps to x: 0.10..0.40, y: 0.60..0.90.
    for y in 10..<40 {
        for x in 60..<90 {
            base[y * bpr + x] = 200
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    let mirroredFaceBox = CGRect(x: 0.10, y: 0.60, width: 0.30, height: 0.30)
    let sampledFace = FaceCropExtractor.sampleFaceLuminance(
        pixelBuffer: pixelBuffer,
        mirroredVisionBoundingBox: mirroredFaceBox
    )
    try check(sampledFace != nil && sampledFace!.mean > 200.0,
              "Expected bright mirrored face luminance > 200, got \(String(describing: sampledFace?.mean))")

    let darkBox = CGRect(x: 0.60, y: 0.10, width: 0.30, height: 0.30)
    let sampledDark = FaceCropExtractor.sampleFaceLuminance(
        pixelBuffer: pixelBuffer,
        mirroredVisionBoundingBox: darkBox
    )
    try check(sampledDark != nil && sampledDark!.mean < 5.0,
              "Expected dark region luminance < 5, got \(String(describing: sampledDark?.mean))")

    print("[PASS] S5: FeedbackArbiter ALS/face-luminance cross-check & mirrored face Y-sampling verified.")
}

private nonisolated func testS6ClamshellClosedALSFallback() throws {
    let reader = IOHIDAmbientLightSensorReader(clamshellStateProvider: { true })
    try check(reader.isClamshellClosed == true, "Expected injected clamshellStateProvider to report closed")
    if let reading = reader.readCurrentLux() {
        try check(!reading.isBuiltIn, "Built-in ALS must never be returned while clamshell lid is closed")
    } else if let reason = reader.unavailableReason {
        try check(
            reason == .clamshellClosed || reason == .sensorServiceNotFound || reason == .eventReadFailed,
            "Unexpected unavailableReason under clamshell-closed state: \(reason)"
        )
    }
    print("[PASS] S6: IOHIDAmbientLightSensorReader clamshell-closed built-in ALS guard verified.")
}

private nonisolated func testS7EnrollmentAuditAndDiagnosticExporter(tempRoot: URL) throws {
    let fakeSupport = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
    let fakeVault = fakeSupport.appendingPathComponent("Vault", isDirectory: true)
    try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: fakeSupport)
    try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: fakeVault)

    // 1. Write fake encrypted template inside Vault/ (MUST NEVER appear in exported archive).
    let fakeTemplateURL = fakeVault.appendingPathComponent("template_\(UUID().uuidString)_static.enc")
    try RecognizeMeSecureFileIO.writePrivateAtomic(Data("SENSITIVE_VAULT_BYTES".utf8), to: fakeTemplateURL)

    // 2. Write enrollment audit records via EnrollmentAuditLog.
    let enrollLogURL = fakeSupport.appendingPathComponent("enrollment-audit.jsonl")
    let enrollLog = EnrollmentAuditLog(fileURL: enrollLogURL, synchronousWrites: true)
    enrollLog.append(EnrollmentAuditRecord(
        sessionID: "test-session-1",
        event: "feedback_changed",
        feedback: "sceneTooDark",
        rawFault: "sceneTooDark",
        lightingSource: "als_hid",
        alsIsBuiltIn: true,
        clamshellClosed: false,
        estimatedLux: 0.0,
        alsLevelLux: 0,
        exifEstimatedLux: 120.5,
        meanLuminance: 42.0,
        faceMeanLuminance: 95.0,
        validFaceCount: 1,
        captureQuality: 0.72,
        elapsedMs: 420
    ))

    // 3. Write allowlisted log & status files containing a synthetic user home path to verify redaction.
    let fakeHome = "/Users/synthetic-privacy-user"
    let agentLogURL = fakeSupport.appendingPathComponent("agent-events.jsonl")
    let recoveryEvents = ["lockout_engaged", "reset_attempted", "reset_result", "vault_load_failed"]
    let eventLines = recoveryEvents.map { "{\"detail\":\"path=\(fakeHome)/Applications/RecognizeMe.app\",\"event\":\"\($0)\"}" }
    try RecognizeMeSecureFileIO.writePrivateAtomic(
        Data((eventLines.joined(separator: "\n") + "\n").utf8),
        to: agentLogURL
    )
    var statusSnap = RecognizeMeAgentStatusSnapshot()
    statusSnap.appBundlePath = "\(fakeHome)/Applications/RecognizeMe.app"
    statusSnap.startupPolicyState = "ready"
    statusSnap.readinessState = "vaultUnavailable"
    statusSnap.vaultLoadError = "path=Vault/template_*_static.enc domain=NSOSStatusErrorDomain code=-25308 records=1"
    let measuredControl = LockScreenControlAccess(
        scope: .limitedApplications, accessibilityTrusted: true, lockScreenTargetTrusted: false, postEventAccess: true
    )
    statusSnap.accessibilityTrusted = true
    statusSnap.protectionOverride = measuredControl
    let statusData = try JSONEncoder().encode(statusSnap)
    try RecognizeMeSecureFileIO.writePrivateAtomic(statusData, to: fakeSupport.appendingPathComponent("agent-status.json"))

    let settingsData = try JSONEncoder().encode(RecognizeMeSettings())
    try RecognizeMeSecureFileIO.writePrivateAtomic(settingsData, to: fakeSupport.appendingPathComponent("settings.json"))

    // 4. Plant a symlinked allowlisted filename -> MUST be rejected cleanly.
    let secretTarget = tempRoot.appendingPathComponent("outside-secret.txt")
    try Data("SYMLINK_LEAK_PAYLOAD".utf8).write(to: secretTarget)
    try FileManager.default.createSymbolicLink(
        at: fakeSupport.appendingPathComponent("anti-spoof-audit.jsonl"),
        withDestinationURL: secretTarget
    )

    // 4b. Plant an oversized log file (> maxBytesPerLogFile) to confirm bounded tail read keeps newest lines.
    var bigLines = ""
    for i in 0..<80 {
        bigLines += "{\"seq\":\(i),\"msg\":\"\(String(repeating: "x", count: 40))\"}\n"
    }
    try RecognizeMeSecureFileIO.writePrivateAtomic(
        Data(bigLines.utf8),
        to: fakeSupport.appendingPathComponent("update-audit.jsonl")
    )

    // 5. Reject pre-existing symlink at destinationZipURL fail-closed.
    let symlinkDest = tempRoot.appendingPathComponent("evil-dest.zip")
    try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: secretTarget)
    var rejectedDestSymlink = false
    do {
        _ = try RecognizeMeDiagnosticExporter.exportArchive(options: DiagnosticExportOptions(
            appSupportDirectory: fakeSupport,
            destinationZipURL: symlinkDest,
            includeOSLog: false,
            includeHardwareProbes: false,
            homeDirectoryPathToRedact: fakeHome
        ))
    } catch {
        rejectedDestSymlink = true
    }
    try check(rejectedDestSymlink, "Exporter must reject pre-existing symlink at destinationZipURL")

    // 5b. Reject symlinked appSupportDirectory fail-closed (no files read through directory symlink).
    let symlinkSupport = tempRoot.appendingPathComponent("AppSupportSymlink")
    try FileManager.default.createSymbolicLink(at: symlinkSupport, withDestinationURL: fakeSupport)
    let symlinkSupportZip = tempRoot.appendingPathComponent("symlink-support-test.zip")
    let symlinkSupportResult = try RecognizeMeDiagnosticExporter.exportArchive(options: DiagnosticExportOptions(
        appSupportDirectory: symlinkSupport,
        destinationZipURL: symlinkSupportZip,
        includeOSLog: false,
        includeHardwareProbes: false,
        homeDirectoryPathToRedact: fakeHome
    ))
    try check(
        symlinkSupportResult.skippedFiles.contains { $0.contains("symlink_or_non_directory_rejected") },
        "Symlinked appSupportDirectory must be rejected: \(symlinkSupportResult.skippedFiles)"
    )
    try check(
        !symlinkSupportResult.includedFiles.contains { $0.relativePath.hasPrefix("logs/") },
        "No files from logs/ may be included when appSupportDirectory is a symlink"
    )

    // 6. Export archive with a small maxBytesPerLogFile cap to verify tail truncation + 0600 permissions.
    let outZipURL = tempRoot.appendingPathComponent("RecognizeMe-Diagnostics-Test.zip")
    let result = try RecognizeMeDiagnosticExporter.exportArchive(options: DiagnosticExportOptions(
        appSupportDirectory: fakeSupport,
        destinationZipURL: outZipURL,
        includeOSLog: false,
        includeHardwareProbes: false,
        maxBytesPerLogFile: max(1024, statusData.count),
        homeDirectoryPathToRedact: fakeHome,
        permissionsSnapshot: DiagnosticPermissionInfo(
            cameraAuthorization: "authorized", accessibilityTrusted: true, loginItemState: "enabled",
            source: .residentAgent, protectionOverride: measuredControl, userReportedLockScreenAppSetting: .askFirst
        )
    ))
    try check(FileManager.default.fileExists(atPath: outZipURL.path) && result.archiveBytes > 0,
              "Exported zip archive missing or empty")
    var zipStat = stat()
    try check(lstat(outZipURL.path, &zipStat) == 0 && (zipStat.st_mode & 0o777) == 0o600,
              "Exported zip must have 0600 permissions, got \(String(zipStat.st_mode & 0o777, radix: 8))")
    try check(result.skippedFiles.contains { $0.contains("anti-spoof-audit.jsonl") && $0.contains("symlink_rejected") },
              "Symlinked log file was not explicitly rejected: \(result.skippedFiles)")
    try check(result.skippedFiles.contains { $0.contains("update-audit.jsonl") && $0.contains("truncated_to_tail") },
              "Oversized update-audit.jsonl should record tail truncation: \(result.skippedFiles)")

    // 7. Extract archive with `/usr/bin/ditto -x -k` and audit every extracted file.
    let extractedDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)
    try FileManager.default.createDirectory(at: extractedDir, withIntermediateDirectories: true)
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    unzip.arguments = ["-x", "-k", outZipURL.path, extractedDir.path]
    try unzip.run()
    unzip.waitUntilExit()
    try check(unzip.terminationStatus == 0, "Failed to extract diagnostic zip archive")

    let enumerator = FileManager.default.enumerator(at: extractedDir, includingPropertiesForKeys: [.isRegularFileKey])!
    var relativePaths: [String] = []
    var sawEnrollmentAudit = false
    var sawSummary = false
    var sawTruncatedTail = false
    for case let fileURL as URL in enumerator {
        let isFile = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        guard isFile else { continue }
        let rel = fileURL.path.replacingOccurrences(of: extractedDir.path + "/", with: "")
        relativePaths.append(rel)
        try check(!rel.contains("Vault") && !rel.hasSuffix(".enc"), "Vault material leaked into archive: \(rel)")
        try check(!rel.hasSuffix("anti-spoof-audit.jsonl"), "Symlinked file leaked into archive: \(rel)")

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        try check(!content.contains("SENSITIVE_VAULT_BYTES"), "Vault content leaked in \(rel)")
        try check(!content.contains("SYMLINK_LEAK_PAYLOAD"), "Symlink target leaked in \(rel)")
        try check(!content.contains(fakeHome), "Unredacted home directory path found in \(rel)")

        if rel.hasSuffix("logs/enrollment-audit.jsonl") {
            sawEnrollmentAudit = true
            try check(content.contains("\"faceMeanLuminance\":95"), "Enrollment audit missing faceMeanLuminance")
            try check(content.contains("\"event\":\"feedback_changed\""), "Enrollment audit missing feedback_changed")
        }
        if rel.hasSuffix("logs/update-audit.jsonl") {
            sawTruncatedTail = true
            try check(content.contains("\"seq\":79"), "Bounded tail read must retain newest line (seq:79)")
            try check(!content.contains("\"seq\":0"), "Bounded tail read must drop oldest line (seq:0)")
        }
        if rel.hasSuffix("diagnostics-summary.json") {
            sawSummary = true
            try check(content.contains("~/Applications/RecognizeMe.app"), "Expected redacted home path in summary")
            let summary = try JSONDecoder().decode(DiagnosticEnvironmentSummary.self, from: Data(content.utf8))
            try check(summary.agentStatus?.startupPolicyState == "ready"
                      && summary.agentStatus?.vaultLoadError == statusSnap.vaultLoadError,
                      "The diagnostic summary must preserve startup and vault failure details")
            try check(summary.agentStatus?.protectionOverride == measuredControl
                      && summary.permissions?.source == .residentAgent
                      && summary.permissions?.protectionOverride == measuredControl
                      && summary.permissions?.userReportedLockScreenAppSetting == .askFirst
                      && summary.permissions?.protectionOverride?.permitsLockScreenControl == false,
                      "Export must distinguish measured scope from the user-reported per-app rule")
        }
        if rel.hasSuffix("logs/agent-events.jsonl") {
            try check(recoveryEvents.allSatisfy(content.contains), "Recovery events missing from exported log")
        }
    }
    try check(relativePaths.contains { $0.hasSuffix("/agent-events.jsonl") }, "Exported archive missing recovery events")
    try check(sawEnrollmentAudit, "Exported archive missing logs/enrollment-audit.jsonl (files=\(relativePaths))")
    try check(sawTruncatedTail, "Exported archive missing logs/update-audit.jsonl (files=\(relativePaths))")
    try check(sawSummary, "Exported archive missing diagnostics-summary.json (files=\(relativePaths))")

    print("[PASS] S7: EnrollmentAuditLog & RecognizeMeDiagnosticExporter (O_NOFOLLOW, bounded tail, 0600 zip, zero-Vault, symlink-reject, home-redact) verified.")
}

@main
struct VerifyCoreSecurityMain {
    @MainActor
    static func main() async {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("recognizeme-core-sec-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let xcstringsPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : nil
            try testS1SessionMonitorSpoofResistance()
            try testS1bSessionMonitorNonImmediateGracePeriod()
            try testS2SecureFileIOAndMemoryScrubbing(tempRoot: tempRoot)
            try testS3CameraSelectorAlignment()
            try await testS3EnrollmentCameraSelectionFlow()
            try testS4FeedbackArbiterFailClosedQuality()
            try testS5LightingCrossCheckAndFaceLuminance()
            try testS6ClamshellClosedALSFallback()
            try testS7EnrollmentAuditAndDiagnosticExporter(tempRoot: tempRoot)
            try await testS5ExternalCameraKeychainStoreAndIPC()
            try testS6ExternalCameraConfirmationFirstScreenVisibility(xcstringsPath: xcstringsPath)
            print("\nALL CORE SECURITY VERIFICATION CHECKS PASSED (S1-S9).")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
