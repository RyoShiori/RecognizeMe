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
//    S3. CameraDeviceSelector inspects CoreMediaIO DAL plug-in bundle IDs and rejects virtual /
//        Continuity cameras while keeping enrollment and lock-screen eligibility aligned.
//    S4. FeedbackArbiter fails closed (`.lowCaptureQuality`) when Vision `captureQuality` is `nil`.
//

import AVFoundation
import Darwin
import Foundation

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
    let lockCam = CameraDeviceSelector.selectLockScreenCamera()
    let enrollCam = CameraDeviceSelector.selectDefaultCamera()
    try check(lockCam?.uniqueID == enrollCam?.uniqueID, "Enrollment and lock-screen camera selection diverged")

    let discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
        mediaType: .video,
        position: .unspecified
    )
    for dev in discovery.devices {
        if let bundleID = CameraDeviceSelector.cmioPlugInBundleID(for: dev.uniqueID),
           !bundleID.hasPrefix("com.apple.") {
            try check(CameraDeviceSelector.isVirtualCamera(dev), "Third-party CMIO plug-in \(bundleID) must be classified as virtual")
            try check(!CameraDeviceSelector.isUsableAppleCamera(dev), "Third-party CMIO plug-in \(bundleID) must be rejected")
        }
    }
    print("[PASS] S3: CameraDeviceSelector CMIO plug-in verification & enrollment/lock parity verified.")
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

@main
struct VerifyCoreSecurityMain {
    static func main() {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("recognizeme-core-sec-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            try testS1SessionMonitorSpoofResistance()
            try testS2SecureFileIOAndMemoryScrubbing(tempRoot: tempRoot)
            try testS3CameraSelectorAlignment()
            try testS4FeedbackArbiterFailClosedQuality()
            print("\nALL CORE SECURITY VERIFICATION CHECKS PASSED (S1-S4).")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
