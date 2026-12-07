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
//    S3. CameraDeviceSelector prioritizes built-in cameras, requires explicit per-device approval
//        for physical external cameras, and rejects virtual / Continuity cameras.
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

    let physicalUVCAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: false,
        transportType: 0x75736220,
        plugInBundleID: "com.apple.cmio.DAL.UVC",
        modelID: "UVC Webcam",
        localizedName: "Logitech Webcam"
    )
    try check(physicalUVCAllowed, "Physical third-party UVC camera backed by Apple's CMIO plug-in must be eligible")

    let virtualCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: false,
        transportType: 0x76697274,
        plugInBundleID: "com.apple.cmio.DAL.VirtualCamera",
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
        modelID: "External Camera",
        localizedName: "External Camera"
    )
    try check(!thirdPartyCMIOAllowed, "Third-party CMIO plug-ins must remain rejected")

    let suspendedCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: true,
        isSuspended: true,
        transportType: 0x75736220,
        plugInBundleID: "com.apple.cmio.DAL.UVC",
        modelID: "UVC Webcam",
        localizedName: "USB Webcam"
    )
    try check(!suspendedCameraAllowed, "Suspended external cameras must be rejected")

    let disconnectedCameraAllowed = CameraDeviceSelector.isUsableExternalCamera(
        deviceType: .external,
        isConnected: false,
        isSuspended: false,
        transportType: 0x75736220,
        plugInBundleID: "com.apple.cmio.DAL.UVC",
        modelID: "UVC Webcam",
        localizedName: "USB Webcam"
    )
    try check(!disconnectedCameraAllowed, "Disconnected external cameras must be rejected")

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
    print("[PASS] S3: built-in priority, external consent, UVC eligibility & virtual-camera rejection verified.")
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
