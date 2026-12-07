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
        "com.apple.cmio.videodriverkithostextension",
        "com.apple.cmio.DAL.VDC-4",
        "com.apple.cmio.ContinuityCaptureAgent",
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

    print("[PASS] S3b: engine enrollment selection, consent cancellation, and post-consent revalidation verified.")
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
    @MainActor
    static func main() async {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("recognizeme-core-sec-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            try testS1SessionMonitorSpoofResistance()
            try testS2SecureFileIOAndMemoryScrubbing(tempRoot: tempRoot)
            try testS3CameraSelectorAlignment()
            try await testS3EnrollmentCameraSelectionFlow()
            try testS4FeedbackArbiterFailClosedQuality()
            print("\nALL CORE SECURITY VERIFICATION CHECKS PASSED (S1-S4).")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
