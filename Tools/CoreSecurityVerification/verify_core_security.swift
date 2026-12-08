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
//    S5. FeedbackArbiter cross-checks hardware ALS against face/frame luminance (no stuck-ALS veto
//        on illuminated faces, backlit dark face still caught) and `sampleFaceLuminance` maps
//        `.upMirrored` Vision coordinates accurately onto raw `CVPixelBuffer` Y-plane.
//    S6. IOHIDAmbientLightSensorReader skips `Built-In` ALS when clamshell lid is closed.
//    S7. EnrollmentAuditLog + RecognizeMeDiagnosticExporter strictly allowlist non-secret logs,
//        exclude `Vault/`, reject symlinked log files, and redact `$HOME` paths to `~`.
//

import AVFoundation
import CoreGraphics
import CoreVideo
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
    try RecognizeMeSecureFileIO.writePrivateAtomic(
        Data("{\"detail\":\"path=\(fakeHome)/Applications/RecognizeMe.app\",\"event\":\"test\"}\n".utf8),
        to: agentLogURL
    )
    var statusSnap = RecognizeMeAgentStatusSnapshot()
    statusSnap.appBundlePath = "\(fakeHome)/Applications/RecognizeMe.app"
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
        maxBytesPerLogFile: 1024,
        homeDirectoryPathToRedact: fakeHome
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
        }
    }
    try check(sawEnrollmentAudit, "Exported archive missing logs/enrollment-audit.jsonl (files=\(relativePaths))")
    try check(sawTruncatedTail, "Exported archive missing logs/update-audit.jsonl (files=\(relativePaths))")
    try check(sawSummary, "Exported archive missing diagnostics-summary.json (files=\(relativePaths))")

    print("[PASS] S7: EnrollmentAuditLog & RecognizeMeDiagnosticExporter (O_NOFOLLOW, bounded tail, 0600 zip, zero-Vault, symlink-reject, home-redact) verified.")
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
            try testS5LightingCrossCheckAndFaceLuminance()
            try testS6ClamshellClosedALSFallback()
            try testS7EnrollmentAuditAndDiagnosticExporter(tempRoot: tempRoot)
            print("\nALL CORE SECURITY VERIFICATION CHECKS PASSED (S1-S7).")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
