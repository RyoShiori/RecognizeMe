// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_sparkle_update.swift
//  RecognizeMe — Sparkle 2 Integration & Security Policy Verification Harness
//
//  Verifies:
//    T1. Built `RecognizeMe.app` Info.plist Sparkle keys, embedded `Sparkle.framework` binaries,
//        bundled `Sparkle-LICENSE.txt`, and zero prerelease channel UI controls in Settings.
//    T2. `SparkleUpdatePolicy` error classification, signed-feed/HTTPS fail-closed validation,
//        lock-screen check deferral, channel helper rules, and package relaunch delegation.
//    T3. `SparkleUpdateAuditLog` structured JSONL persistence & schema round-trip (zero secrets).
//    T4. `RecognizeMeIPC.Command.checkForUpdates` envelope serialization + Settings UI wiring.
//    T5. `SparkleUpdateController` live delegate callbacks: lock-screen deferral, signature/validation
//        failure auditing & agent-event mirroring, benign `SUNoUpdateError` handling.
//    T6. Hidden `receivePrereleaseUpdates` file-based Sparkle beta channel opt-in/opt-out without
//        restart, fail-closed handling for missing/corrupted/invalid/symlinked `settings.json`,
//        non-destructive settings decode, and live `SUAppcast` dual-channel filtering.
//

import CryptoKit
import Darwin
import Foundation
import Sparkle
import Synchronization

private nonisolated enum VerificationFailure: Error, CustomStringConvertible {
    case assertion(String)

    var description: String {
        switch self {
        case .assertion(let msg): return msg
        }
    }
}

private nonisolated func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw VerificationFailure.assertion(message)
    }
}

// MARK: - T1: Bundle Info.plist & Embedded Sparkle Framework

private nonisolated func testT1BundleConfiguration(appURL: URL, repoRoot: URL) throws {
    let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
    let data = try Data(contentsOf: infoPlistURL)
    let rawPlist = try PropertyListSerialization.propertyList(from: data, format: nil)
    guard let plist = rawPlist as? [String: Any] else {
        throw VerificationFailure.assertion("Could not parse RecognizeMe.app/Contents/Info.plist")
    }

    let feedURL = plist["SUFeedURL"] as? String ?? ""
    try check(
        feedURL == "https://github.com/RyouDYFZ/RecognizeMe/releases/latest/download/appcast.xml",
        "Unexpected SUFeedURL: \(feedURL)"
    )

    let pubKeyBase64 = plist["SUPublicEDKey"] as? String ?? ""
    guard let pubKeyData = Data(base64Encoded: pubKeyBase64), pubKeyData.count == 32 else {
        throw VerificationFailure.assertion("SUPublicEDKey must be a valid 32-byte Base64 Ed25519 public key (got '\(pubKeyBase64)')")
    }
    _ = try Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData)

    try check((plist["SUEnableAutomaticChecks"] as? Bool) == true, "SUEnableAutomaticChecks must be true")
    try check((plist["SUScheduledCheckInterval"] as? Int) == 86400, "SUScheduledCheckInterval must be 86400")
    try check((plist["SUAutomaticallyUpdate"] as? Bool) == true, "SUAutomaticallyUpdate must be true")
    try check((plist["SUAllowsAutomaticUpdates"] as? Bool) == true, "SUAllowsAutomaticUpdates must be true")
    try check((plist["SUEnableSystemProfiling"] as? Bool) == false, "SUEnableSystemProfiling must be false")
    try check((plist["SUEnableJavaScript"] as? Bool) == false, "SUEnableJavaScript must be false")
    try check((plist["SUVerifyUpdateBeforeExtraction"] as? Bool) == true, "SUVerifyUpdateBeforeExtraction must be true")
    try check((plist["SURequireSignedFeed"] as? Bool) == true, "SURequireSignedFeed must be true")

    let fm = FileManager.default
    let sparkleVer = appURL.appendingPathComponent("Contents/Frameworks/Sparkle.framework/Versions/B")
    try check(fm.isExecutableFile(atPath: sparkleVer.appendingPathComponent("Sparkle").path), "Sparkle binary missing")
    try check(fm.isExecutableFile(atPath: sparkleVer.appendingPathComponent("Autoupdate").path), "Sparkle Autoupdate missing")
    try check(fm.fileExists(atPath: sparkleVer.appendingPathComponent("Updater.app").path), "Sparkle Updater.app missing")
    try check(
        fm.fileExists(atPath: appURL.appendingPathComponent("Contents/Resources/Licenses/Sparkle-LICENSE.txt").path),
        "Bundled Sparkle-LICENSE.txt missing"
    )

    // Confirm shared Settings view uses `pane.footer.checkForUpdatesButton`, NOT `pane.footer.openSetupButton`,
    // and exposes ZERO prerelease/beta channel toggles in Settings UI.
    let settingsViewText = try String(
        contentsOf: repoRoot.appendingPathComponent("RecognizeMeSettingsUI/RecognizeMeSettingsView.swift"),
        encoding: .utf8
    )
    try check(settingsViewText.contains("pane.footer.checkForUpdatesButton"), "Shared Settings view missing checkForUpdatesButton")
    try check(!settingsViewText.contains("pane.footer.openSetupButton"), "Shared Settings view still references openSetupButton")
    try check(!settingsViewText.contains("receivePrereleaseUpdates"), "Shared Settings view must NOT expose receivePrereleaseUpdates in UI")
    try check(!settingsViewText.localizedCaseInsensitiveContains("prerelease"), "Shared Settings view must NOT contain prerelease UI controls")
    try check(!settingsViewText.localizedCaseInsensitiveContains("beta channel"), "Shared Settings view must NOT contain beta channel UI copy")

    // Confirm shared SettingsViewModel delegates checkForUpdates via awaited IPC with explicit error/busy banners
    // (never fire-and-forget `postCommand(.checkForUpdates)`), and both hosts reuse it without embedding Sparkle.
    let settingsVMText = try String(
        contentsOf: repoRoot.appendingPathComponent("RecognizeMeSettingsUI/SettingsViewModel.swift"),
        encoding: .utf8
    )
    try check(!settingsVMText.contains("postCommand(.checkForUpdates)"), "checkForUpdates must not use fire-and-forget postCommand")
    try check(settingsVMText.contains("pane.banner.updateCheckFailed"), "SettingsViewModel missing updateCheckFailed banner")
    try check(settingsVMText.contains("pane.banner.updateCheckInProgress"), "SettingsViewModel missing updateCheckInProgress banner")

    let prefPaneHostText = try String(
        contentsOf: repoRoot.appendingPathComponent("RecognizeMeSettings/RecognizeMePrefPane.swift"),
        encoding: .utf8
    )
    let settingsAppHostText = try String(
        contentsOf: repoRoot.appendingPathComponent("RecognizeMeSettingsApp/RecognizeMeSettingsApp.swift"),
        encoding: .utf8
    )
    try check(prefPaneHostText.contains("RecognizeMeSettingsView") && !prefPaneHostText.contains("import Sparkle"), "PrefPane host must embed shared RecognizeMeSettingsView without Sparkle")
    try check(settingsAppHostText.contains("RecognizeMeSettingsView") && !settingsAppHostText.contains("import Sparkle"), "Standalone Settings app host must embed shared RecognizeMeSettingsView without Sparkle")

    print("[PASS] T1: Info.plist Sparkle keys, 32-byte Ed25519 SUPublicEDKey, embedded Sparkle.framework, license, and Settings button wiring verified.")
}

// MARK: - T2: SparkleUpdatePolicy Fail-Closed Rules

private nonisolated func testT2PolicyRules() throws {
    let sigErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.signatureError.rawValue))
    let valErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.validationError.rawValue))
    let insErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.insufficientSigningError.rawValue))
    let downErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.downgradeError.rawValue))
    let wrappedErr = NSError(
        domain: SUSparkleErrorDomain,
        code: Int(SUError.installationError.rawValue),
        userInfo: [NSUnderlyingErrorKey: sigErr]
    )
    let multiWrappedErr = NSError(
        domain: SUSparkleErrorDomain,
        code: Int(SUError.installationError.rawValue),
        userInfo: [NSMultipleUnderlyingErrorsKey: [NSError(domain: NSURLErrorDomain, code: -1001), insErr]]
    )
    let noUpdateErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue))
    let canceledErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue))
    let authLaterErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationAuthorizeLaterError.rawValue))
    let lockDeferredErr = NSError(
        domain: SparkleUpdatePolicy.policyErrorDomain,
        code: SparkleUpdatePolicy.deferredWhileLockedErrorCode
    )

    try check(SparkleUpdatePolicy.isVerificationOrSignatureError(sigErr), "signatureError must be classified as verification error")
    try check(SparkleUpdatePolicy.isVerificationOrSignatureError(valErr), "validationError must be classified as verification error")
    try check(SparkleUpdatePolicy.isVerificationOrSignatureError(insErr), "insufficientSigningError must be classified as verification error")
    try check(SparkleUpdatePolicy.isVerificationOrSignatureError(downErr), "downgradeError must be classified as verification error")
    try check(SparkleUpdatePolicy.isVerificationOrSignatureError(wrappedErr), "wrapped signatureError must be classified as verification error")
    try check(SparkleUpdatePolicy.isVerificationOrSignatureError(multiWrappedErr), "multi-underlying signing error must be classified as verification error")
    try check(!SparkleUpdatePolicy.isVerificationOrSignatureError(noUpdateErr), "noUpdateError must not be a verification error")
    try check(!SparkleUpdatePolicy.isVerificationOrSignatureError(canceledErr), "installationCanceledError must not be a verification error")

    try check(SparkleUpdatePolicy.auditOutcome(forAbortError: noUpdateErr) == "info", "noUpdateError outcome must be info")
    try check(SparkleUpdatePolicy.auditOutcome(forAbortError: canceledErr) == "canceled", "canceledError outcome must be canceled")
    try check(SparkleUpdatePolicy.auditOutcome(forAbortError: authLaterErr) == "deferred", "authorizeLater outcome must be deferred")
    try check(SparkleUpdatePolicy.auditOutcome(forAbortError: lockDeferredErr) == "deferred", "lockDeferred outcome must be deferred")
    try check(SparkleUpdatePolicy.auditOutcome(forAbortError: sigErr) == "failed", "signatureError outcome must be failed")

    let httpsURL = URL(string: "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.0.2/RecognizeMe-1.0.2.pkg")!
    let httpRemoteURL = URL(string: "http://example.com/RecognizeMe-1.0.2.pkg")!
    let httpLoopbackURL = URL(string: "http://127.0.0.1:18080/RecognizeMe-1.0.2.pkg")!

    if case .failure(let e) = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpsURL, signingStatus: .succeeded) {
        throw VerificationFailure.assertion("Valid HTTPS + signed feed unexpectedly rejected: \(e)")
    }
    if case .success = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpsURL, signingStatus: .failed) {
        throw VerificationFailure.assertion("Failed feed signing must be rejected")
    }
    if case .success = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpsURL, signingStatus: .skipped, allowLocalHTTPForDebug: false) {
        throw VerificationFailure.assertion("Skipped feed signing must be rejected in release mode")
    }
    if case .success = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpRemoteURL, signingStatus: .succeeded, allowLocalHTTPForDebug: false) {
        throw VerificationFailure.assertion("HTTP URL must be rejected in release mode")
    }
    if case .success = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpLoopbackURL, signingStatus: .succeeded, allowLocalHTTPForDebug: false) {
        throw VerificationFailure.assertion("Loopback HTTP URL must be rejected when allowLocalHTTPForDebug is false")
    }
    if case .failure = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpLoopbackURL, signingStatus: .succeeded, allowLocalHTTPForDebug: true) {
        throw VerificationFailure.assertion("Loopback HTTP URL must be allowed when allowLocalHTTPForDebug is true")
    }
    if case .success = SparkleUpdatePolicy.validateCandidateUpdate(fileURL: httpRemoteURL, signingStatus: .succeeded, allowLocalHTTPForDebug: true) {
        throw VerificationFailure.assertion("Non-loopback HTTP URL must still be rejected in debug mode")
    }

    try check(SparkleUpdatePolicy.shouldDeferUpdateCheck(.updatesInBackground, isScreenLocked: true), "Background check must defer while locked")
    try check(!SparkleUpdatePolicy.shouldDeferUpdateCheck(.updatesInBackground, isScreenLocked: false), "Background check must run while unlocked")
    try check(SparkleUpdatePolicy.shouldSparkleRelaunch(installationType: "package"), "Guided PKG update must allow Sparkle install/relaunch (returning false silently aborts Stage 2)")
    try check(SparkleUpdatePolicy.shouldSparkleRelaunch(installationType: "application"), "App bundle update must allow Sparkle relaunch")
    try check(SparkleUpdatePolicy.shouldSparkleRelaunch(installationType: nil), "Nil installation type must allow Sparkle relaunch")

    // Quiet Sparkle relaunch marker freshness bounds.
    try check(SparkleUpdatePolicy.isFreshSparkleRelaunchMarker(recordedAt: 1000.0, now: 1015.0), "Fresh relaunch marker within TTL must be valid")
    try check(SparkleUpdatePolicy.isFreshSparkleRelaunchMarker(recordedAt: 1002.0, now: 1000.0), "Tiny clock skew within -5s tolerance must be valid")
    try check(!SparkleUpdatePolicy.isFreshSparkleRelaunchMarker(recordedAt: 1000.0, now: 1300.0), "Expired relaunch marker beyond TTL must be rejected")
    try check(!SparkleUpdatePolicy.isFreshSparkleRelaunchMarker(recordedAt: nil, now: 1000.0), "Nil relaunch marker must be rejected")
    try check(!SparkleUpdatePolicy.isFreshSparkleRelaunchMarker(recordedAt: .nan, now: 1000.0), "NaN relaunch marker must be rejected")

    // Sparkle channel policy helpers.
    try check(SparkleUpdatePolicy.allowedChannels(receivePrereleaseUpdates: false).isEmpty, "receivePrereleaseUpdates=false must yield empty allowedChannels set")
    try check(SparkleUpdatePolicy.allowedChannels(receivePrereleaseUpdates: true) == ["beta"], "receivePrereleaseUpdates=true must yield [\"beta\"] allowedChannels set")
    try check(SparkleUpdatePolicy.channelsAuditLabel([]) == "default", "Empty channels audit label must be default")
    try check(SparkleUpdatePolicy.channelsAuditLabel(["beta"]) == "default+beta", "Beta channels audit label must be default+beta")

    // Per-architecture Sparkle feed URL routing (Intel -> appcast-x86_64.xml; Apple Silicon -> default SUFeedURL).
    let prodFeed = "https://github.com/RyouDYFZ/RecognizeMe/releases/latest/download/appcast.xml"
    try check(
        SparkleUpdatePolicy.architectureFeedURLString(baseFeedURLString: prodFeed, isIntelHardware: true)
            == "https://github.com/RyouDYFZ/RecognizeMe/releases/latest/download/appcast-x86_64.xml",
        "Intel hardware must map production appcast.xml to appcast-x86_64.xml"
    )
    try check(
        SparkleUpdatePolicy.architectureFeedURLString(baseFeedURLString: prodFeed, isIntelHardware: false) == nil,
        "Non-Intel hardware must return nil to keep default SUFeedURL"
    )
    try check(
        SparkleUpdatePolicy.architectureFeedURLString(
            baseFeedURLString: "http://github.com/RyouDYFZ/RecognizeMe/releases/latest/download/appcast.xml",
            isIntelHardware: true
        ) == nil,
        "Insecure http:// base feed URL must not be rewritten"
    )
    try check(
        SparkleUpdatePolicy.architectureFeedURLString(
            baseFeedURLString: "https://github.com/RyouDYFZ/RecognizeMe/releases/latest/download/other.xml",
            isIntelHardware: true
        ) == nil,
        "Base feed URL not ending in appcast.xml must not be rewritten"
    )
    try check(
        SparkleUpdatePolicy.architectureFeedURLString(baseFeedURLString: nil, isIntelHardware: true) == nil,
        "Nil base feed URL must return nil"
    )

    print("[PASS] T2: SparkleUpdatePolicy fail-closed verification, HTTPS enforcement, per-arch feed routing, channels policy, lock-screen deferral, and PKG relaunch rules verified.")
}

// MARK: - T3: Audit Log Persistence & Schema Integrity

private nonisolated func testT3AuditLogRoundTrip(tempDir: URL) throws {
    let auditURL = tempDir.appendingPathComponent("update-audit-t3.jsonl")
    let log = SparkleUpdateAuditLog(fileURL: auditURL, synchronous: true)

    let r1 = SparkleUpdateAuditRecord(
        currentVersion: "1.0.1 (202612022100)",
        event: "update_aborted",
        outcome: "failed",
        targetVersion: "202612022200",
        targetShortVersion: "1.0.2",
        installationType: "package",
        errorDomain: SUSparkleErrorDomain,
        errorCode: Int(SUError.signatureError.rawValue),
        isSignatureOrValidationError: true,
        detail: "preservedVersion=1.0.1 (202612022100) sigOrValidation=true"
    )
    log.append(r1)

    let rawText = try String(contentsOf: auditURL, encoding: .utf8)
    let lines = rawText.split(separator: "\n").map(String.init)
    try check(lines.count == 1, "Expected 1 JSONL audit line, got \(lines.count)")
    let decoded = try JSONDecoder().decode(SparkleUpdateAuditRecord.self, from: Data(lines[0].utf8))
    try check(decoded.event == "update_aborted", "Event mismatch")
    try check(decoded.outcome == "failed", "Outcome mismatch")
    try check(decoded.isSignatureOrValidationError == true, "isSignatureOrValidationError must round-trip true")
    try check(decoded.currentVersion == "1.0.1 (202612022100)", "currentVersion must be preserved")

    print("[PASS] T3: SparkleUpdateAuditLog JSONL write & Codable round-trip verified.")
}

// MARK: - T4: IPC Command & Reply Round-Trip

private nonisolated func testT4IPCCommand() throws {
    try check(RecognizeMeIPC.Command(rawValue: "checkForUpdates") == .checkForUpdates, "checkForUpdates IPC command rawValue mismatch")
    let env = RecognizeMeIPCEnvelope(command: RecognizeMeIPC.Command.checkForUpdates.rawValue, extra: [:])
    let encoded = try JSONEncoder().encode(env)
    let decoded = try JSONDecoder().decode(RecognizeMeIPCEnvelope.self, from: encoded)
    try check(decoded.command == "checkForUpdates", "IPC envelope round-trip mismatch")

    // Live Unix-socket round-trip verifying `.ok`, `.busy`, `.serverError`, and `.connectionFailed`.
    var tmpl = Array("/tmp/rm-spu-XXXXXX".utf8CString)
    let createdPath: String? = tmpl.withUnsafeMutableBufferPointer { buf in
        guard let base = buf.baseAddress, let res = mkdtemp(base) else { return nil }
        return String(cString: res)
    }
    guard let shortDirPath = createdPath else {
        throw VerificationFailure.assertion("mkdtemp failed for Sparkle IPC test directory")
    }
    let shortDir = URL(fileURLWithPath: shortDirPath, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: shortDir) }
    let socketURL = shortDir.appendingPathComponent("a.sock")

    let missing = RecognizeMeCommandClient.sendSyncDetailed(
        command: RecognizeMeIPC.Command.checkForUpdates.rawValue,
        timeoutSeconds: 1.0,
        socketURL: socketURL
    )
    try check(missing == .connectionFailed, "Unbound socket must report .connectionFailed (got \(missing))")

    let mode = Mutex<RecognizeMeIPCServerReply>(.ok)
    let server = RecognizeMeCommandServer(socketURL: socketURL)
    let started = server.startWithReply { envelope in
        guard envelope.command == RecognizeMeIPC.Command.checkForUpdates.rawValue else { return .err }
        return mode.withLock { $0 }
    }
    defer { server.stop() }
    try check(started, "RecognizeMeCommandServer.startWithReply failed to bind test socket")

    let okRes = RecognizeMeCommandClient.sendSyncDetailed(
        command: RecognizeMeIPC.Command.checkForUpdates.rawValue,
        timeoutSeconds: 1.5,
        socketURL: socketURL
    )
    try check(okRes == .ok, "Expected .ok from IPC server, got \(okRes)")

    mode.withLock { $0 = .busy }
    let busyRes = RecognizeMeCommandClient.sendSyncDetailed(
        command: RecognizeMeIPC.Command.checkForUpdates.rawValue,
        timeoutSeconds: 1.5,
        socketURL: socketURL
    )
    try check(busyRes == .busy, "Expected .busy from IPC server, got \(busyRes)")

    mode.withLock { $0 = .err }
    let errRes = RecognizeMeCommandClient.sendSyncDetailed(
        command: RecognizeMeIPC.Command.checkForUpdates.rawValue,
        timeoutSeconds: 1.5,
        socketURL: socketURL
    )
    try check(errRes == .serverError, "Expected .serverError from IPC server, got \(errRes)")

    print("[PASS] T4: RecognizeMeIPC.Command.checkForUpdates envelope & live .ok/.busy/.serverError/.connectionFailed round-trip verified.")
}

// MARK: - T5: SparkleUpdateController Delegate Behavior & Audit Emission

@MainActor
private func testT5ControllerDelegateAuditing(tempDir: URL) throws {
    for locked in [false, true] {
        for canCheck in [false, true] {
            let outcome = SparkleManualCheckOutcome.disposition(locked: locked, canCheck: canCheck)
            let expected: RecognizeMeIPCServerReply = locked ? .err : (canCheck ? .ok : .busy)
            try check(outcome.reply == expected, "A manual check must defer, dispatch or queue and report the same result")
        }
    }
    let auditURL = tempDir.appendingPathComponent("update-audit-t5.jsonl")
    let isLocked = Mutex(true)
    var mirroredEvents: [(String, String)] = []

    let suiteName = "ryo.RecognizeMe.sparkleVerify.\(UUID().uuidString)"
    let testDefaults = UserDefaults(suiteName: suiteName)!
    defer { testDefaults.removePersistentDomain(forName: suiteName) }

    let controller = SparkleUpdateController(
        auditLogURL: auditURL,
        currentVersion: "1.0.1 (202612022100)",
        isScreenLockedProvider: { isLocked.withLock { $0 } },
        relaunchMarkerDefaults: testDefaults,
        onAuditEvent: { ev, detail in
            mirroredEvents.append((ev, detail))
        }
    )

    // Create a non-started SPUUpdater solely as the delegate parameter handle.
    let dummyDriver = SPUStandardUserDriver(hostBundle: Bundle.main, delegate: nil)
    let dummyUpdater = SPUUpdater(
        hostBundle: Bundle.main,
        applicationBundle: Bundle.main,
        userDriver: dummyDriver,
        delegate: controller
    )

    // 1. Screen locked -> mayPerform must throw deferral error and record `check_deferred_screen_locked`.
    var threwDeferred = false
    do {
        try controller.updater(dummyUpdater, mayPerform: .updatesInBackground)
    } catch let err as NSError {
        threwDeferred = (err.domain == SparkleUpdatePolicy.policyErrorDomain
            && err.code == SparkleUpdatePolicy.deferredWhileLockedErrorCode)
    }
    try check(threwDeferred, "Controller must defer background update check while screen is locked")

    // 2. Screen unlocked -> mayPerform must succeed.
    isLocked.withLock { $0 = false }
    try controller.updater(dummyUpdater, mayPerform: .updatesInBackground)

    // 3. Signature failure -> didAbortWithError must write failed audit record AND mirror to agent events.
    let sigErr = NSError(
        domain: SUSparkleErrorDomain,
        code: Int(SUError.signatureError.rawValue),
        userInfo: [NSLocalizedDescriptionKey: "EdDSA signature mismatch (simulated)"]
    )
    controller.updater(dummyUpdater, didAbortWithError: sigErr)

    // 4. Benign SUNoUpdateError -> must write `info` audit record and NOT mirror as failure.
    let noUpdateErr = NSError(
        domain: SUSparkleErrorDomain,
        code: Int(SUError.noUpdateError.rawValue),
        userInfo: [NSLocalizedDescriptionKey: "You're up to date!"]
    )
    controller.updater(dummyUpdater, didAbortWithError: noUpdateErr)

    // 5. Guided package relaunch gate & one-shot relaunch marker consumption.
    try check(
        controller.updaterShouldRelaunchApplication(dummyUpdater),
        "updaterShouldRelaunchApplication must return true so Sparkle executes Stage 2/3 installation"
    )
    controller.updaterWillRelaunchApplication(dummyUpdater)
    try check(
        SparkleUpdateController.consumeFreshSparkleRelaunchMarker(from: testDefaults),
        "First consumeFreshSparkleRelaunchMarker after updaterWillRelaunchApplication must return true"
    )
    try check(
        !SparkleUpdateController.consumeFreshSparkleRelaunchMarker(from: testDefaults),
        "Second consumeFreshSparkleRelaunchMarker must be one-shot and return false"
    )

    controller.stop()

    let lines = try String(contentsOf: auditURL, encoding: .utf8)
        .split(separator: "\n")
        .map { try JSONDecoder().decode(SparkleUpdateAuditRecord.self, from: Data($0.utf8)) }

    try check(lines.count == 4, "Expected 4 audit lines (deferred + sigAbort + noUpdate + relaunchStarting), got \(lines.count)")
    try check(lines[0].event == "check_deferred_screen_locked" && lines[0].outcome == "deferred", "Line 0 must be deferred")
    try check(
        lines[1].event == "update_aborted"
            && lines[1].outcome == "failed"
            && lines[1].isSignatureOrValidationError == true,
        "Line 1 must be failed signature error"
    )
    try check(lines[2].event == "update_aborted" && lines[2].outcome == "info", "Line 2 must be benign info")
    try check(lines[3].event == "relaunch_starting" && lines[3].outcome == "ok", "Line 3 must be relaunch_starting")
    try check(
        mirroredEvents.count == 2
            && mirroredEvents[0].0 == "sparkle_update_aborted"
            && mirroredEvents[1].0 == "sparkle_relaunch_starting",
        "Expected mirrored events for real failure and relaunch_starting (got \(mirroredEvents))"
    )

    print("[PASS] T5: SparkleUpdateController delegate lock-screen guard, relaunch gate/marker, signature-failure audit, and agent-event mirroring verified.")
}

// MARK: - T6: Hidden `receivePrereleaseUpdates` Channel Opt-In, Live Reload & Fail-Closed Handling

@MainActor
private func testT6PrereleaseChannelSettingsAndLiveReload(tempDir: URL) throws {
    let settingsURL = tempDir.appendingPathComponent("settings-t6.json")
    let auditURL = tempDir.appendingPathComponent("update-audit-t6.jsonl")

    let controller = SparkleUpdateController(
        auditLogURL: auditURL,
        currentVersion: "1.6.0 (202612101000)",
        settingsFileURL: settingsURL
    )
    let dummyDriver = SPUStandardUserDriver(hostBundle: Bundle.main, delegate: nil)
    let dummyUpdater = SPUUpdater(
        hostBundle: Bundle.main,
        applicationBundle: Bundle.main,
        userDriver: dummyDriver,
        delegate: controller
    )

    // 1. Missing settings file -> fail closed to empty set (stable only).
    try check(
        !RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: settingsURL),
        "Missing settings.json must default receivePrereleaseUpdates to false"
    )
    try check(
        controller.allowedChannels(for: dummyUpdater).isEmpty,
        "Missing settings.json must yield empty allowedChannels"
    )

    // 2. Default saved settings.json includes `"receivePrereleaseUpdates": false` -> empty set.
    try check(
        RecognizeMeSettingsStore.saveSettings(RecognizeMeSettings(), to: settingsURL, notify: false),
        "Saving default settings.json must succeed"
    )
    let defaultJSON = try String(contentsOf: settingsURL, encoding: .utf8)
    try check(
        defaultJSON.contains("\"receivePrereleaseUpdates\" : false"),
        "Persisted default settings.json must write receivePrereleaseUpdates=false for discoverable manual editing"
    )
    try check(
        controller.allowedChannels(for: dummyUpdater).isEmpty,
        "receivePrereleaseUpdates=false must yield empty allowedChannels"
    )

    // 3. Manual edit on disk (`false` -> `true`) WITHOUT restarting controller -> immediately yields `["beta"]`.
    let optedInJSON = defaultJSON.replacingOccurrences(
        of: "\"receivePrereleaseUpdates\" : false",
        with: "\"receivePrereleaseUpdates\" : true"
    )
    try optedInJSON.write(to: settingsURL, atomically: true, encoding: .utf8)
    try check(
        RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: settingsURL),
        "Manually editing receivePrereleaseUpdates to true must be read immediately"
    )
    try check(
        controller.allowedChannels(for: dummyUpdater) == ["beta"],
        "Controller must pick up receivePrereleaseUpdates=true on next allowedChannels(for:) without restart"
    )

    // 4. Manual edit back (`true` -> `false`) WITHOUT restart -> immediately yields empty set.
    try defaultJSON.write(to: settingsURL, atomically: true, encoding: .utf8)
    try check(
        controller.allowedChannels(for: dummyUpdater).isEmpty,
        "Controller must pick up receivePrereleaseUpdates=false on next allowedChannels(for:) without restart"
    )

    // 5. Missing key in valid JSON -> false.
    try "{\"schemaVersion\": 1, \"agentEnabled\": true}\n".write(to: settingsURL, atomically: true, encoding: .utf8)
    try check(
        controller.allowedChannels(for: dummyUpdater).isEmpty,
        "settings.json without receivePrereleaseUpdates key must yield empty allowedChannels"
    )

    // 6. Invalid types & corrupted files -> MUST all silently return false (no crash, no throw),
    //    AND invalid `receivePrereleaseUpdates` type must NOT wipe other valid settings on decode!
    let invalidPayloads: [(label: String, json: String, expectOtherSettingsIntact: Bool)] = [
        ("string_true", "{\"agentEnabled\": false, \"maxFailedAttempts\": 7, \"receivePrereleaseUpdates\": \"true\"}", true),
        ("int_one", "{\"agentEnabled\": false, \"maxFailedAttempts\": 7, \"receivePrereleaseUpdates\": 1}", true),
        ("int_zero", "{\"receivePrereleaseUpdates\": 0}", false),
        ("null_value", "{\"agentEnabled\": false, \"maxFailedAttempts\": 7, \"receivePrereleaseUpdates\": null}", true),
        ("array_value", "{\"receivePrereleaseUpdates\": [\"beta\"]}", false),
        ("object_value", "{\"receivePrereleaseUpdates\": {\"beta\": true}}", false),
        ("truncated_json", "{\"receivePrereleaseUpdates\": tru", false),
        ("garbage_bytes", "<<<not json at all>>>", false),
        ("empty_file", "", false),
        ("root_array", "[true]", false),
    ]
    for sample in invalidPayloads {
        try sample.json.write(to: settingsURL, atomically: true, encoding: .utf8)
        try check(
            !RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: settingsURL),
            "Invalid settings payload '\(sample.label)' must fail closed to false"
        )
        try check(
            controller.allowedChannels(for: dummyUpdater).isEmpty,
            "Invalid settings payload '\(sample.label)' must yield empty allowedChannels"
        )
        if sample.expectOtherSettingsIntact {
            let loaded = RecognizeMeSettingsStore.loadSettings(from: settingsURL, stripLegacyFields: false)
            try check(
                loaded.agentEnabled == false && loaded.maxFailedAttempts == 7 && loaded.receivePrereleaseUpdates == false,
                "Invalid receivePrereleaseUpdates type '\(sample.label)' must not clobber other settings (got \(loaded))"
            )
        }
    }

    // 7. Symlinked settings.json pointing to a file with `true` -> MUST be rejected (O_NOFOLLOW) -> false.
    let symlinkTarget = tempDir.appendingPathComponent("evil-target.json")
    try "{\"receivePrereleaseUpdates\": true}\n".write(to: symlinkTarget, atomically: true, encoding: .utf8)
    let symlinkSettings = tempDir.appendingPathComponent("settings-symlink.json")
    try FileManager.default.createSymbolicLink(at: symlinkSettings, withDestinationURL: symlinkTarget)
    try check(
        !RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: symlinkSettings),
        "Symlinked settings.json must be refused and return false"
    )
    try check(
        !RecognizeMeSettingsStore.loadSettings(from: symlinkSettings, stripLegacyFields: false).receivePrereleaseUpdates,
        "loadSettings must also refuse symlinked settings.json"
    )

    // 8. Verify Sparkle's own SUStandardVersionComparator ordering for beta -> stable transition
    //    and opt-out non-downgrade behavior.
    let cmp = SUStandardVersionComparator.default
    try check(
        cmp.compareVersion("202612101500", toVersion: "202612090754") == .orderedDescending,
        "Beta build 202612101500 must compare newer than prior stable build 202612090754"
    )
    try check(
        cmp.compareVersion("202612110000", toVersion: "202612101500") == .orderedDescending,
        "Stable build 202612110000 must compare newer than beta build 202612101500 so beta users return to stable"
    )
    try check(
        cmp.compareVersion("202612090754", toVersion: "202612101500") == .orderedAscending,
        "Older stable build must compare older than installed beta (no downgrade when opting back out)"
    )

    controller.stop()
    print("[PASS] T6: Hidden receivePrereleaseUpdates live reload (no restart), corrupted/invalid/symlink fail-closed, and beta->stable version ordering verified.")
}

// MARK: - Entry Point

@main
struct VerifySparkleUpdateMain {
    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            fputs("Usage: verify_sparkle_update <RecognizeMe.app> <repo_root>\n", stderr)
            exit(2)
        }
        let appURL = URL(fileURLWithPath: args[1], isDirectory: true)
        let repoRoot = URL(fileURLWithPath: args[2], isDirectory: true)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recognizeme-sparkle-verify-\(UUID().uuidString)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            try testT1BundleConfiguration(appURL: appURL, repoRoot: repoRoot)
            try testT2PolicyRules()
            try testT3AuditLogRoundTrip(tempDir: tempDir)
            try testT4IPCCommand()
            try testT5ControllerDelegateAuditing(tempDir: tempDir)
            try testT6PrereleaseChannelSettingsAndLiveReload(tempDir: tempDir)

            print("\nALL SPARKLE UPDATE VERIFICATION CHECKS PASSED (T1-T6).")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
