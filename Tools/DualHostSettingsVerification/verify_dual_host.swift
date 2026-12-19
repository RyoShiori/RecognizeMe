// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_dual_host.swift
//  RecognizeMe — Dual-Host Settings, IPC Peer Auth, Cross-Host Sync & Uninstall Verification
//
//  Verifies:
//    D1. RecognizeMeIPCPeerVerifier Team ID validation & SecRequirement compilation.
//    D2. Instant cross-host synchronization between Host A (`SettingsViewModel(.prefPane)`)
//        and Host B (`SettingsViewModel(.settingsApp)`) via `settings.json` + `DistributedNotificationCenter`,
//        plus simultaneous `agent-status.json` status snapshot propagation (in an isolated temp `$HOME`).
//    D3. Detached uninstall script completeness (both hosts, user copies, agent, all 4 PKG receipts,
//        preferences/caches/SavedState for both bundle IDs, Vault secure wipe, Keychain purge),
//        `bash -n` syntax validity, and fail-closed rejection of unexpected path layouts.
//    D4. Live kernel-authenticated Unix socket peer verification (`LOCAL_PEERCRED` + `LOCAL_PEERTOKEN`
//        + `SecCodeCopyGuestWithAttributes`):
//        - Authorized same-team `ryo.RecognizeMe.settingsApp` peer -> `.ok`
//        - Same-team wrong bundle ID peer -> `.denied`
//        - Ad-hoc spoofed `ryo.RecognizeMe.settingsApp` peer against Team-signed server -> `.denied`
//

import Darwin
import AppKit
import Foundation
import PreferencePanes
import Security

private nonisolated enum DualHostFailure: Error, CustomStringConvertible {
    case assertion(String)

    var description: String {
        switch self {
        case .assertion(let msg): return msg
        }
    }
}

private nonisolated func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw DualHostFailure.assertion(message)
    }
}

// MARK: - D1: Peer Verifier Requirement Policy

private nonisolated func testD1PeerVerifierPolicy() throws {
    try check(RecognizeMeIPCPeerVerifier.isValidTeamIdentifier("963SN9ZCQ5"), "Valid 10-char Team ID must be accepted")
    try check(!RecognizeMeIPCPeerVerifier.isValidTeamIdentifier("963sn9zcq5"), "Lowercase Team ID must be rejected")
    try check(!RecognizeMeIPCPeerVerifier.isValidTeamIdentifier("963SN9ZCQ"), "9-char Team ID must be rejected")
    try check(!RecognizeMeIPCPeerVerifier.isValidTeamIdentifier("963SN9ZCQ5\" or true"), "Injected Team ID must be rejected")
    try check(RecognizeMeIPCPeerVerifier.settingsAppRequirementString(forTeamID: "bad") == nil, "Invalid Team ID must fail closed")

    guard let reqStr = RecognizeMeIPCPeerVerifier.settingsAppRequirementString(forTeamID: "963SN9ZCQ5") else {
        throw DualHostFailure.assertion("Expected requirement string for valid Team ID")
    }
    try check(reqStr.contains("anchor apple generic"), "Requirement must anchor on Apple generic CA")
    try check(reqStr.contains("identifier \"ryo.RecognizeMe.settingsApp\""), "Requirement must pin settingsApp bundle ID")
    try check(reqStr.contains("certificate leaf[subject.OU] = \"963SN9ZCQ5\""), "Requirement must pin Team ID OU")

    var parsedReq: SecRequirement?
    let status = SecRequirementCreateWithString(reqStr as CFString, [], &parsedReq)
    try check(status == errSecSuccess && parsedReq != nil, "SecRequirementCreateWithString failed with status \(status)")

    try check(
        RecognizeMeSharedPaths.pkgReceiptIdentifiers.contains("ryo.RecognizeMe.pkg.app")
            && RecognizeMeSharedPaths.pkgReceiptIdentifiers.contains("ryo.RecognizeMe.pkg.prefpane")
            && RecognizeMeSharedPaths.pkgReceiptIdentifiers.contains("ryo.RecognizeMe.pkg.settingsapp"),
        "pkgReceiptIdentifiers must include app, prefpane, and settingsapp"
    )

    // Verify real macOS `/Applications` (`root:admin 0775`) passes canonical parent check,
    // while group-writable/world-writable/symlinked bundle directories fail closed.
    try check(
        RecognizeMeIPCPeerVerifier.isVerifiedRegularDirectory("/Applications", allowedUIDs: [0], allowGroupWritable: true),
        "/Applications must pass canonical parent directory check (root:admin 0775)"
    )

    let fm = FileManager.default
    let permDir = fm.temporaryDirectory.appendingPathComponent("recognizeme-d1-perm-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: permDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: permDir) }

    let strictBundle = permDir.appendingPathComponent("Strict.app", isDirectory: true)
    try fm.createDirectory(at: strictBundle, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: strictBundle.path)
    try check(
        RecognizeMeIPCPeerVerifier.isVerifiedRegularDirectory(strictBundle.path, allowedUIDs: [geteuid()], allowGroupWritable: false),
        "0755 owner directory must pass strict bundle check"
    )
    try check(
        RecognizeMeSettingsStore.resolveSettingsAppBundleURL(installedURL: strictBundle) == strictBundle,
        "resolveSettingsAppBundleURL must accept canonical non-symlink directory"
    )

    let groupWritableBundle = permDir.appendingPathComponent("GroupWritable.app", isDirectory: true)
    try fm.createDirectory(at: groupWritableBundle, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: groupWritableBundle.path)
    try check(
        !RecognizeMeIPCPeerVerifier.isVerifiedRegularDirectory(groupWritableBundle.path, allowedUIDs: [geteuid()], allowGroupWritable: false),
        "0775 bundle directory must be rejected when allowGroupWritable is false"
    )
    try check(
        RecognizeMeIPCPeerVerifier.isVerifiedRegularDirectory(groupWritableBundle.path, allowedUIDs: [geteuid()], allowGroupWritable: true),
        "0775 parent directory must be accepted when allowGroupWritable is true"
    )

    let worldWritableDir = permDir.appendingPathComponent("WorldWritable.app", isDirectory: true)
    try fm.createDirectory(at: worldWritableDir, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: worldWritableDir.path)
    try check(
        !RecognizeMeIPCPeerVerifier.isVerifiedRegularDirectory(worldWritableDir.path, allowedUIDs: [geteuid()], allowGroupWritable: true),
        "0777 world-writable directory must always be rejected"
    )

    let symlinkBundle = permDir.appendingPathComponent("Symlink.app", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkBundle, withDestinationURL: strictBundle)
    try check(
        !RecognizeMeIPCPeerVerifier.isVerifiedRegularDirectory(symlinkBundle.path, allowedUIDs: [geteuid()], allowGroupWritable: true),
        "Symlinked directory must fail isVerifiedRegularDirectory"
    )
    try check(
        RecognizeMeSettingsStore.resolveSettingsAppBundleURL(installedURL: symlinkBundle) == nil,
        "resolveSettingsAppBundleURL must refuse symlink targets"
    )

    for (command, legacyName): (RecognizeMeIPC.Command, String) in [
        (.deleteTemplate, "deleteTemplate"), (.rollbackEvolution, "rollbackEvolution"),
        (.clearEscrowSecret, "clearEscrowSecret"), (.setLoginItem, "setLoginItem"), (.prepareUninstall, "prepareUninstall")
    ] {
        try check(command.rawValue != legacyName && RecognizeMeIPC.Command(received: legacyName) == command
                  && RecognizeMeIPC.Command(received: command.rawValue) == command, "Mutation needs a completion-aware reply")
    }

    // Verify HTTPS URL validation rejects non-HTTPS schemes.
    try check(SettingsViewModel.validatedHTTPSURL(from: "https://huggingface.co/RyouDYFZ/RecognizeMe-AntiSpoofLiveness") != nil, "Valid HTTPS URL must pass")
    try check(SettingsViewModel.validatedHTTPSURL(from: "http://example.com/model") == nil, "Plain HTTP URL must be rejected")
    try check(SettingsViewModel.validatedHTTPSURL(from: "file:///etc/passwd") == nil, "file:// URL must be rejected")
    try check(SettingsViewModel.validatedHTTPSURL(from: "javascript:alert(1)") == nil, "javascript: URL must be rejected")
    try check(SettingsViewModel.validatedHTTPSURL(from: "https:///missing-host") == nil, "Hostless HTTPS URL must be rejected")

    print("[PASS] D1: RecognizeMeIPCPeerVerifier Team ID validation, directory/symlink hardening, HTTPS URL validation, and shared path constants verified.")
}

// MARK: - D2: Live Cross-Host Instant Sync (Host A <-> Host B)

@MainActor
private func waitForCondition(timeout: TimeInterval = 2.0, _ predicate: @MainActor () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() {
            return true
        }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    return predicate()
}

@MainActor
private func testD2CrossHostInstantSync() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("recognizeme-d2-sync-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let settingsURL = tempDir.appendingPathComponent("settings.json")
    let statusURL = tempDir.appendingPathComponent("agent-status.json")
    let vaultURL = tempDir.appendingPathComponent("Vault", isDirectory: true)
    let notifObject = "ryo.RecognizeMe.verifyDualHost.\(UUID().uuidString)"
    let fixtureAgentPID: Int32 = 570
    let isLiveFixture: @MainActor (RecognizeMeAgentStatusSnapshot) -> Bool = {
        $0.isAgentRunning && $0.agentPID == fixtureAgentPID
    }

    let hostA = SettingsViewModel(
        hostKind: .prefPane,
        hostBundle: .main,
        settingsFileURL: settingsURL,
        statusFileURL: statusURL,
        vaultDirectoryURL: vaultURL,
        notificationObject: notifObject,
        isLiveResident: isLiveFixture
    )
    let hostB = SettingsViewModel(
        hostKind: .settingsApp,
        hostBundle: .main,
        settingsFileURL: settingsURL,
        statusFileURL: statusURL,
        vaultDirectoryURL: vaultURL,
        notificationObject: notifObject,
        isLiveResident: isLiveFixture
    )
    hostA.activate()
    hostB.activate()
    defer {
        hostA.deactivate()
        hostB.deactivate()
    }

    // Drain initial activation refresh.
    _ = waitForCondition(timeout: 0.3) { false }

    // 1. Mutate settings in Host A (prefPane) -> Host B (Settings app) must sync immediately (< 1.5s, well below 5s poll).
    hostA.setDelayUnlockAfterLock(false)
    hostA.setUnlockDistance(.close)
    hostA.setEdgeLightEnabled(false)
    hostA.setMaxFailedAttempts(8)
    hostA.setTemplateEvolutionEnabled(false)
    hostA.setReauthTimeout(3600)

    let syncedAToB = waitForCondition(timeout: 2.0) {
        hostB.settings.delayUnlockAfterLock == false
            && hostB.settings.unlockDistance == .close
            && hostB.settings.edgeLightEnabled == false
            && hostB.settings.maxFailedAttempts == 8
            && hostB.settings.templateEvolutionEnabled == false
            && hostB.settings.reauthTimeoutSeconds == 3600
    }
    try check(syncedAToB, "Host B did not immediately sync settings written by Host A (got \(hostB.settings))")

    // 2. Mutate settings in Host B (Settings app) -> Host A (prefPane) must sync immediately.
    hostB.setDelayUnlockAfterLock(true)
    hostB.setUnlockDistance(.any)
    hostB.setEdgeLightEnabled(true)
    hostB.setMaxFailedAttempts(3)
    hostB.setTemplateEvolutionEnabled(true)
    hostB.setReauthTimeout(900)

    let syncedBToA = waitForCondition(timeout: 2.0) {
        hostA.settings.delayUnlockAfterLock == true
            && hostA.settings.unlockDistance == .any
            && hostA.settings.edgeLightEnabled == true
            && hostA.settings.maxFailedAttempts == 3
            && hostA.settings.templateEvolutionEnabled == true
            && hostA.settings.reauthTimeoutSeconds == 900
    }
    try check(syncedBToA, "Host A did not immediately sync settings written by Host B (got \(hostA.settings))")

    // 2b. Manual disk edit to hidden `receivePrereleaseUpdates: true` must NEVER be clobbered
    //     when either settings host mutates an unrelated UI toggle before polling catches up.
    let currentJSON = try String(contentsOf: settingsURL, encoding: .utf8)
    try check(
        currentJSON.contains("\"receivePrereleaseUpdates\" : false"),
        "Saved settings.json must persist receivePrereleaseUpdates=false by default"
    )
    let optedInJSON = currentJSON.replacingOccurrences(
        of: "\"receivePrereleaseUpdates\" : false",
        with: "\"receivePrereleaseUpdates\" : true"
    )
    try optedInJSON.write(to: settingsURL, atomically: true, encoding: .utf8)
    try check(
        RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: settingsURL),
        "External edit to receivePrereleaseUpdates=true must be immediately visible on disk"
    )
    hostA.setEdgeLightEnabled(false)
    let preservedAfterUIWrite = waitForCondition(timeout: 2.0) {
        hostB.settings.edgeLightEnabled == false
            && RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: settingsURL) == true
    }
    try check(
        preservedAfterUIWrite,
        "Settings UI mutation must preserve manually enabled receivePrereleaseUpdates=true on disk"
    )

    // 3. Publish a shared agent status snapshot -> BOTH hosts must reflect identical live state immediately.
    let faceID = UUID()
    let snapshot = RecognizeMeAgentStatusSnapshot(
        appVersion: "1.5.0 (202612109999)",
        agentPID: fixtureAgentPID,
        isAgentRunning: true,
        agentEnabled: true,
        phase: "idle",
        cameraState: "authorized",
        cameraAuthorized: true,
        accessibilityTrusted: true,
        loginItemState: "enabled",
        enrolledUserCount: 1,
        enrolledFaces: [
            EnrolledFaceSlotSnapshot(
                userID: faceID,
                role: .primary,
                createdAtISO8601: "2026-12-10T12:00:00Z",
                confirmedDynamicCount: 2,
                inferredDynamicCount: 1,
                maxDynamicObservations: 40
            )
        ],
        hasEscrowedSecret: true,
        readinessState: "ready",
        hasDynamicObservations: true,
        confirmedDynamicCount: 2,
        inferredDynamicCount: 1
    )
    try check(
        RecognizeMeSettingsStore.saveStatusSnapshot(
            snapshot,
            to: statusURL,
            notify: true,
            notificationObject: notifObject
        ),
        "Failed to save test status snapshot"
    )

    let syncedStatus = waitForCondition(timeout: 2.0) {
        hostA.hasEscrowedSecret && hostB.hasEscrowedSecret
            && hostA.cameraAuthorized && hostB.cameraAuthorized
            && hostA.accessibilityTrusted && hostB.accessibilityTrusted
            && hostA.isLoginItemEnabled && hostB.isLoginItemEnabled
            && hostA.enrolledCount == 1 && hostB.enrolledCount == 1
            && hostA.enrolledFaces == hostB.enrolledFaces
            && hostA.totalDynamicObservationCount == 3 && hostB.totalDynamicObservationCount == 3
    }
    try check(syncedStatus, "Both hosts must immediately reflect the same live agent-status.json state")
    let hosts = [hostA, hostB]
    try check(hosts.allSatisfy { $0.controlPermissionNotice == L10n.string("protectionOverride.unverified") },
              "Legacy snapshots cannot confirm the 27.3 permission scope")

    var controlSnapshot = snapshot
    controlSnapshot.startupPolicyState = "migrationFailed"
    controlSnapshot.readinessState = "lockedOut:system"
    let cases: [(LockScreenControlAccess.Scope, Bool?, Bool, String?)] = [
        (.allApplications, nil, true, nil),
        (.allApplications, nil, false, "protectionOverride.postingDenied"),
        (.limitedApplications, false, true, "protectionOverride.limited"),
        (.limitedApplications, true, true, "protectionOverride.limited"),
        (.noCurrentAccess, false, false, "protectionOverride.noAccess"),
        (.undetermined, nil, true, "protectionOverride.unverified"),
    ]
    for (scope, target, canPost, messageKey) in cases {
        let measurement = LockScreenControlAccess(
            scope: scope, accessibilityTrusted: scope != .noCurrentAccess,
            lockScreenTargetTrusted: target, postEventAccess: canPost
        )
        controlSnapshot.protectionOverride = measurement
        _ = RecognizeMeSettingsStore.saveStatusSnapshot(controlSnapshot, to: statusURL, notify: true, notificationObject: notifObject)
        let expected = messageKey.map { L10n.string($0) }
        try check(waitForCondition(timeout: 2) {
            hosts.allSatisfy { $0.residentControlAccess == measurement && $0.controlPermissionNotice == expected && $0.isLockedOut }
        }, "Both hosts must show \(scope) independently of startup lockout")
    }
    controlSnapshot.isAgentRunning = false
    controlSnapshot.protectionOverride = LockScreenControlAccess(
        scope: .allApplications, accessibilityTrusted: true, lockScreenTargetTrusted: nil, postEventAccess: true
    )
    _ = RecognizeMeSettingsStore.saveStatusSnapshot(controlSnapshot, to: statusURL, notify: true, notificationObject: notifObject)
    try check(waitForCondition(timeout: 2) {
        hosts.allSatisfy { $0.residentControlAccess == nil && $0.controlPermissionNotice != nil }
    }, "A stopped agent's last full grant cannot be displayed as current")

    try check(hosts.allSatisfy { !$0.cameraAuthorized && !$0.accessibilityTrusted && !$0.isLoginItemEnabled },
              "A stopped resident cannot attest to live permissions or login item state")

    var unreadable = snapshot
    unreadable.readinessState = "vaultUnavailable"
    unreadable.startupPolicyState = "ready"
    unreadable.vaultLoadError = "path=Vault/template_*_static.enc domain=NSOSStatusErrorDomain code=-25308 records=1"
    _ = RecognizeMeSettingsStore.saveStatusSnapshot(unreadable, to: statusURL, notify: true, notificationObject: notifObject)
    try check(waitForCondition(timeout: 2) {
        [hostA, hostB].allSatisfy { $0.isVaultUnavailable && !$0.canOfferEnrollment && $0.enrolledFaces.isEmpty }
    }, "Both hosts must show a vault failure and suppress enrollment")

    for host in [hostA, hostB] {
        for result: RecognizeMeIPCResult in [.ok, .resetFailed(.keychain), .resetFailed(.startup), .denied, .replyUnavailable] {
            var pending: CheckedContinuation<RecognizeMeIPCResult, Never>?
            var sentCommand: RecognizeMeIPC.Command?
            host.performLockoutReset { command, _ in
                sentCommand = command
                return await withCheckedContinuation { pending = $0 }
            }
            try check(waitForCondition(timeout: 1) { pending != nil }, "The reset request must reach the agent")
            try check(host.lockoutResetMessage == nil && host.isResettingLockout && sentCommand == .resetLockout,
                      "A pending reset must not show a success banner")
            pending?.resume(returning: result)
            try check(waitForCondition(timeout: 1) { !host.isResettingLockout }, "The verified reply must finish the reset")
            let success = host.lockoutResetMessage == L10n.string("pane.banner.lockoutReset")
            try check(host.lockoutResetMessage != nil && success == (result == .ok), "Incorrect reset banner for \(result)")
        }
    }

    for count in 2...8 {
        var malformed = snapshot
        malformed.enrolledFaces = Array(repeating: snapshot.enrolledFaces[0], count: count)
        let encoded = try JSONEncoder().encode(malformed)
        try check((try? JSONDecoder().decode(RecognizeMeAgentStatusSnapshot.self, from: encoded)) == nil,
                  "Duplicate face IDs must be rejected before reaching either host")
    }
    try FileManager.default.createDirectory(at: vaultURL, withIntermediateDirectories: true)
    for name in ["template_bad.enc", "template_\(faceID)_confirmed_dynamic.enc", "template_\(faceID)_inferred_dynamic.enc"] {
        let artifact = vaultURL.appendingPathComponent(name)
        try Data([0]).write(to: artifact)
        try check(RecognizeMeSettingsStore.probeOfflineVaultSummary(vaultDirectoryURL: vaultURL).isUnavailable,
                  "Malformed or orphaned artifacts cannot look like an empty vault")
        try FileManager.default.removeItem(at: artifact)
    }
    print("[PASS] D2: Instant bidirectional Host A <-> Host B settings sync and shared status propagation verified.")
    try testD6PostUpdateActivationVisibilityProperty()
}

@MainActor
private func testD6PostUpdateActivationVisibilityProperty() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("recognizeme-d6-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let settingsURL = tempDir.appendingPathComponent("settings.json")
    let statusURL = tempDir.appendingPathComponent("agent-status.json")
    let vaultURL = tempDir.appendingPathComponent("Vault", isDirectory: true)
    let notifObject = "ryo.RecognizeMe.d6.\(UUID().uuidString)"
    let livePID: Int32 = 88422
    let faceID = UUID()

    let hostA = SettingsViewModel(
        hostKind: .prefPane,
        settingsFileURL: settingsURL,
        statusFileURL: statusURL,
        vaultDirectoryURL: vaultURL,
        notificationObject: notifObject,
        isLiveResident: { $0.isAgentRunning && $0.agentPID == livePID }
    )
    let hostB = SettingsViewModel(
        hostKind: .settingsApp,
        settingsFileURL: settingsURL,
        statusFileURL: statusURL,
        vaultDirectoryURL: vaultURL,
        notificationObject: notifObject,
        isLiveResident: { $0.isAgentRunning && $0.agentPID == livePID }
    )
    hostA.activate()
    hostB.activate()
    defer {
        hostA.deactivate()
        hostB.deactivate()
    }

    _ = RecognizeMeSettingsStore.saveSettings(
        RecognizeMeSettings(agentEnabled: true),
        to: settingsURL,
        notify: false
    )

    let readinessStates = [
        "ready",
        "disabled",
        "vaultUnavailable",
        "noEnrolledTemplate",
        "noEscrowedSecret",
        "lockedOut:reauthTimeout",
        "lockedOut:system",
        "lockedOut:consecutiveFailures",
        "lockedOut:spoofSuspected",
        "lockedOut:passcode",
    ]
    var checkedCases = 0
    for agentRunning in [false, true] {
        for readiness in readinessStates {
            for escrowErr in [nil, "escrowSecretUnavailable"] {
                let faces: [EnrolledFaceSlotSnapshot] = readiness == "noEnrolledTemplate" ? [] : [
                    EnrolledFaceSlotSnapshot(userID: faceID, role: .primary, createdAtISO8601: "2026-12-13T00:00:00Z")
                ]
                let hasEscrow = (readiness != "noEscrowedSecret")
                let snap = RecognizeMeAgentStatusSnapshot(
                    appVersion: "1.7.1 (202612130001)",
                    agentPID: livePID,
                    isAgentRunning: agentRunning,
                    agentEnabled: true,
                    phase: agentRunning ? "standbyUnlocked" : "stopped",
                    cameraState: "authorized",
                    cameraAuthorized: true,
                    accessibilityTrusted: true,
                    protectionOverride: LockScreenControlAccess(
                        scope: .allApplications,
                        accessibilityTrusted: true,
                        lockScreenTargetTrusted: nil,
                        postEventAccess: true
                    ),
                    loginItemState: "enabled",
                    enrolledUserCount: faces.count,
                    enrolledFaces: faces,
                    hasEscrowedSecret: hasEscrow,
                    readinessState: readiness,
                    startupPolicyState: "ready",
                    vaultLoadError: readiness == "vaultUnavailable" ? "path=Vault/ code=-25308" : nil,
                    escrowReadError: escrowErr
                )
                _ = RecognizeMeSettingsStore.saveStatusSnapshot(
                    snap, to: statusURL, notify: true, notificationObject: notifObject
                )
                let synced = waitForCondition(timeout: 2.0) {
                    hostA.isAgentProcessAlive == agentRunning
                        && hostB.isAgentProcessAlive == agentRunning
                        && hostA.status?.readinessState == readiness
                        && hostB.status?.readinessState == readiness
                        && hostA.status?.escrowReadError == escrowErr
                        && hostB.status?.escrowReadError == escrowErr
                }
                try check(synced, "D6 hosts failed to converge for running=\(agentRunning) readiness=\(readiness) escrowErr=\(String(describing: escrowErr))")

                let canUnlockOnNextLock = agentRunning
                    && readiness == "ready"
                    && escrowErr == nil
                    && hasEscrow
                    && !faces.isEmpty

                for (label, host) in [("prefPane", hostA), ("settingsApp", hostB)] {
                    let explicitlySignaled = (host.activationNotice != nil && host.activationNoticeMessage != nil)
                        || !host.hasEscrowedSecret
                        || host.enrolledCount == 0
                        || !host.cameraAuthorized
                        || host.controlPermissionNotice != nil
                    if !canUnlockOnNextLock {
                        try check(
                            explicitlySignaled,
                            "D6 VIOLATION on \(label): silently unavailable for running=\(agentRunning) readiness=\(readiness) escrowErr=\(String(describing: escrowErr))"
                        )
                    } else {
                        try check(
                            host.activationNotice == nil && host.hasEscrowedSecret && host.enrolledCount == 1,
                            "D6 VIOLATION on \(label): spurious activation warning when fully ready"
                        )
                    }
                    if !agentRunning {
                        try check(
                            !host.hasEscrowedSecret && !host.isLockedOut && host.activationNotice == .agentStopped,
                            "D6 VIOLATION on \(label): stopped agent must not show stale escrow/lockout and must show .agentStopped"
                        )
                    }
                }
                try check(
                    hostA.activationNotice == hostB.activationNotice,
                    "D6 host parity violation: prefPane=\(String(describing: hostA.activationNotice)) vs settingsApp=\(String(describing: hostB.activationNotice))"
                )
                checkedCases += 1
            }
        }
    }
    print("[PASS] D6: Post-update activation visibility invariant verified across \(checkedCases) state combinations on both Settings hosts (0 silent-unavailable states).")

    // D7: macOS 27.3 permission morphology & guidance parity across both Settings hosts.
    let morphologyCases: [(LockScreenControlAccess, Bool, String?, String)] = [
        (LockScreenControlAccess(scope: .allApplications, accessibilityTrusted: true, lockScreenTargetTrusted: nil, postEventAccess: true),
         true, nil, "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .allApplications, accessibilityTrusted: true, lockScreenTargetTrusted: nil, postEventAccess: false),
         false, "protectionOverride.postingDenied", "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .allApplications, accessibilityTrusted: false, lockScreenTargetTrusted: nil, postEventAccess: true),
         false, "protectionOverride.unverified", "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .limitedApplications, accessibilityTrusted: true, lockScreenTargetTrusted: true, postEventAccess: true),
         false, "protectionOverride.limited", "protectionOverride.limitedAskFirstUnverifiable"),
        (LockScreenControlAccess(scope: .limitedApplications, accessibilityTrusted: true, lockScreenTargetTrusted: false, postEventAccess: true),
         false, "protectionOverride.limited", "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .limitedApplications, accessibilityTrusted: true, lockScreenTargetTrusted: true, postEventAccess: false),
         false, "protectionOverride.postingDenied", "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .noCurrentAccess, accessibilityTrusted: false, lockScreenTargetTrusted: false, postEventAccess: false),
         false, "protectionOverride.noAccess", "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .undetermined, accessibilityTrusted: false, lockScreenTargetTrusted: nil, postEventAccess: true),
         false, "protectionOverride.unverified", "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .legacyAccessibility, accessibilityTrusted: true, lockScreenTargetTrusted: nil, postEventAccess: nil),
         true, nil, "protectionOverride.guidance"),
        (LockScreenControlAccess(scope: .legacyAccessibility, accessibilityTrusted: false, lockScreenTargetTrusted: nil, postEventAccess: nil),
         false, "protectionOverride.noAccess", "protectionOverride.guidance"),
    ]
    for (access, expectedTrusted, expectedNoticeKey, expectedGuidanceKey) in morphologyCases {
        let snap = RecognizeMeAgentStatusSnapshot(
            appVersion: "1.7.1 (202612130001)",
            agentPID: livePID,
            isAgentRunning: true,
            agentEnabled: true,
            phase: "standbyUnlocked",
            cameraState: "authorized",
            cameraAuthorized: true,
            accessibilityTrusted: true, // even if stale wire bool is true, protectionOverride must gate it fail-closed!
            protectionOverride: access,
            loginItemState: "enabled",
            enrolledUserCount: 1,
            enrolledFaces: [EnrolledFaceSlotSnapshot(userID: faceID, role: .primary, createdAtISO8601: "2026-12-13T00:00:00Z")],
            hasEscrowedSecret: true,
            readinessState: "ready",
            startupPolicyState: "ready"
        )
        _ = RecognizeMeSettingsStore.saveStatusSnapshot(snap, to: statusURL, notify: true, notificationObject: notifObject)
        let expectedNotice = expectedNoticeKey.map { L10n.string($0) }
        let expectedGuidance = L10n.string(expectedGuidanceKey)
        let matched = waitForCondition(timeout: 2.0) {
            [hostA, hostB].allSatisfy {
                $0.residentControlAccess == access
                    && $0.accessibilityTrusted == expectedTrusted
                    && $0.controlPermissionNotice == expectedNotice
                    && $0.controlPermissionGuidance == expectedGuidance
            }
        }
        try check(matched, "D7 mismatch for morphology \(access.morphology) (\(access))")
    }
    print("[PASS] D7: macOS 27.3 permission morphology, Ask-First guidance, and fail-closed gating verified across \(morphologyCases.count) cases on both Settings hosts.")

    // D8: Dual-host settings read/write parity, lastSeenAppVersion preservation, O_NOFOLLOW status read,
    // and prerelease channel corruption fail-closed property tests.
    let upgradedSettings = RecognizeMeSettings(
        agentEnabled: true,
        maxFailedAttempts: 7,
        reauthTimeoutSeconds: 1800,
        receivePrereleaseUpdates: true,
        lastSeenAppVersion: "1.8.0 (202612140001)"
    )
    try check(
        RecognizeMeSettingsStore.saveSettings(upgradedSettings, to: settingsURL, notify: false),
        "D8 failed to seed upgraded settings.json"
    )
    // Mutate an unrelated toggle on Host A BEFORE it has polled the disk update -> MUST preserve BOTH
    // `receivePrereleaseUpdates == true` AND `lastSeenAppVersion == "1.8.0 (202612140001)"`!
    hostA.setEdgeLightEnabled(false)
    let preservedDiskMetadata = waitForCondition(timeout: 2.0) {
        let onDisk = RecognizeMeSettingsStore.loadSettings(from: settingsURL, stripLegacyFields: false)
        return onDisk.edgeLightEnabled == false
            && onDisk.receivePrereleaseUpdates == true
            && onDisk.lastSeenAppVersion == "1.8.0 (202612140001)"
            && hostB.settings.edgeLightEnabled == false
            && hostB.settings.lastSeenAppVersion == "1.8.0 (202612140001)"
    }
    try check(preservedDiskMetadata, "D8 VIOLATION: Settings UI write clobbered on-disk lastSeenAppVersion or receivePrereleaseUpdates")

    // Status snapshot loader MUST reject symlinks and oversized payloads (O_NOFOLLOW + 256 KB bound).
    let symlinkStatusURL = tempDir.appendingPathComponent("symlink-status.json")
    try? FileManager.default.removeItem(at: symlinkStatusURL)
    try FileManager.default.createSymbolicLink(at: symlinkStatusURL, withDestinationURL: statusURL)
    try check(
        RecognizeMeSettingsStore.loadStatusSnapshot(from: symlinkStatusURL) == nil,
        "D8 VIOLATION: loadStatusSnapshot followed symlink"
    )
    let oversizedStatusURL = tempDir.appendingPathComponent("oversized-status.json")
    try Data(repeating: 0x20, count: 300 * 1024).write(to: oversizedStatusURL)
    try check(
        RecognizeMeSettingsStore.loadStatusSnapshot(from: oversizedStatusURL) == nil,
        "D8 VIOLATION: loadStatusSnapshot accepted oversized (>256 KB) file"
    )

    // Prerelease channel key fail-closed property matrix (missing / corrupt / wrong types / symlink => false).
    let corruptPayloads: [String] = [
        "",
        "{",
        "{}",
        "{\"receivePrereleaseUpdates\": null}",
        "{\"receivePrereleaseUpdates\": \"true\"}",
        "{\"receivePrereleaseUpdates\": 1}",
        "{\"receivePrereleaseUpdates\": [true]}",
        "{\"receivePrereleaseUpdates\": {\"enabled\": true}}",
        "not json at all",
    ]
    let prereleaseProbeURL = tempDir.appendingPathComponent("prerelease-probe.json")
    try check(
        !RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: prereleaseProbeURL),
        "D8 VIOLATION: missing settings.json must return false for receivePrereleaseUpdates"
    )
    for payload in corruptPayloads {
        try Data(payload.utf8).write(to: prereleaseProbeURL, options: .atomic)
        try check(
            !RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: prereleaseProbeURL),
            "D8 VIOLATION: corrupt/non-bool prerelease payload must fail closed to false: \(payload)"
        )
    }
    let validTrueURL = tempDir.appendingPathComponent("prerelease-true.json")
    try Data("{\"receivePrereleaseUpdates\": true}".utf8).write(to: validTrueURL)
    let symlinkPrereleaseURL = tempDir.appendingPathComponent("prerelease-symlink.json")
    try FileManager.default.createSymbolicLink(at: symlinkPrereleaseURL, withDestinationURL: validTrueURL)
    try check(
        !RecognizeMeSettingsStore.loadReceivePrereleaseUpdates(from: symlinkPrereleaseURL),
        "D8 VIOLATION: symlinked settings.json must fail closed to false"
    )

    // Boundary/out-of-range sanitization parity across Host A & Host B (retaining legacy `idleTimeoutSeconds` key for backwards-compatible decode tolerance).
    let boundarySettings: [(maxFail: Int, reauth: TimeInterval)] = [
        (-5, -100),
        (0, 0),
        (1, 60),
        (5, 2700),
        (10, 14400),
        (99, 999999),
    ]
    for (idx, b) in boundarySettings.enumerated() {
        let raw = "{\"maxFailedAttempts\":\(b.maxFail),\"idleTimeoutSeconds\":120,\"reauthTimeoutSeconds\":\(b.reauth),\"agentEnabled\":true,\"edgeLightEnabled\":\(idx % 2 == 0)}"
        try Data(raw.utf8).write(to: settingsURL, options: .atomic)
        RecognizeMeIPC.postSettingsDidChange(object: notifObject)
        let expected = RecognizeMeSettingsStore.loadSettings(from: settingsURL, stripLegacyFields: false)
        let converged = waitForCondition(timeout: 2.0) {
            hostA.settings.isContentEquivalent(to: expected)
                && hostB.settings.isContentEquivalent(to: expected)
        }
        try check(converged, "D8 hosts diverged on boundary case \(b)")
        try check(
            hostA.maxFailedAttemptsSetting == hostB.maxFailedAttemptsSetting
                && hostA.reauthTimeoutBucket == hostB.reauthTimeoutBucket,
            "D8 picker parity diverged on boundary case \(b)"
        )
    }
    print("[PASS] D8: Dual-host settings read/write parity, lastSeenAppVersion preservation, O_NOFOLLOW status read, and \(corruptPayloads.count + 2) prerelease fail-closed cases verified.")
}

/// Exercise the actual principal class and SwiftUI form through offscreen AppKit hosting.
@MainActor
private func testPreferencePaneVisibility() throws {
    _ = NSApplication.shared
    let pane = RecognizeMePrefPane(bundle: .main)
    let view = pane.loadMainView()
    let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { pane.willUnselect(); pane.didUnselect(); window.close() }
    func hasVisibleDocument(_ view: NSView) -> Bool {
        guard !view.isHidden else { return false }
        if let scroll = view as? NSScrollView, let doc = scroll.documentView,
           doc.bounds.width > 0, doc.bounds.height >= 200, !doc.isHidden { return true }
        return view.subviews.contains(where: hasVisibleDocument)
    }
    for width: CGFloat in [500, 508, 582, 500] {
        pane.willSelect()
        pane.didUnselect()  // delayed callback from the previous selection
        let root = pane.loadMainView()
        window.contentView = root
        window.setContentSize(NSSize(width: width, height: root.intrinsicContentSize.height))
        root.layoutSubtreeIfNeeded()
        try check(root === view && root.bounds.width > 0 && root.bounds.height >= 420 && hasVisibleDocument(root),
                  "The preference pane must keep its hosted form on reselection at width \(width)")
        window.contentView = nil
        pane.willUnselect()
        pane.didUnselect()
    }
    print("[PASS] Preference pane keeps a visible form through detach, resize and delayed deselection.")
}

// MARK: - D3: Detached Uninstall Script Completeness & Safety

private nonisolated func testD3UninstallScriptCompleteness() throws {
    let fakeHome = "/Users/recognizeme-test"
    let script = try SettingsViewModel.buildDetachedUninstallScriptContent(
        userName: "recognizeme-test",
        homeDir: fakeHome,
        appSupportDir: "\(fakeHome)/Library/Application Support/RecognizeMe",
        userPrefPane: "\(fakeHome)/Library/PreferencePanes/RecognizeMe.prefPane",
        userSettingsApp: "\(fakeHome)/Applications/RecognizeMe Settings.app",
        adminPrompt: "Admin password required",
        notificationTitle: "Uninstalled",
        notificationBody: "Removed"
    )

    // Verify exclusive 0o700 script creation (zero 0644 umask window, rejects pre-existing symlinks)
    // and bash syntax validity using `/bin/bash -n`.
    let scriptDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("verify-uninstall-dir-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scriptDir) }

    let tmpURL = try SettingsViewModel.writeDetachedUninstallScript(in: scriptDir, scriptContent: script)
    var scriptStat = stat()
    try check(lstat(tmpURL.path, &scriptStat) == 0, "lstat failed on generated uninstall script")
    try check((scriptStat.st_mode & S_IFMT) == S_IFREG, "Generated uninstall script must be a regular file")
    try check((scriptStat.st_mode & 0o777) == 0o700, "Generated uninstall script must have strict 0o700 permissions (got \(String(scriptStat.st_mode & 0o777, radix: 8)))")

    let symlinkScriptTarget = scriptDir.appendingPathComponent("existing-symlink.sh")
    try FileManager.default.createSymbolicLink(at: symlinkScriptTarget, withDestinationURL: tmpURL)
    var rejectedSymlinkWrite = false
    do {
        try RecognizeMeSecureFileIO.writePrivateExecutableScript("#!/bin/bash\n", to: symlinkScriptTarget)
    } catch {
        rejectedSymlinkWrite = true
    }
    try check(rejectedSymlinkWrite, "writePrivateExecutableScript must refuse to overwrite an existing symlink (O_EXCL | O_NOFOLLOW)")

    let bashCheck = Process()
    bashCheck.executableURL = URL(fileURLWithPath: "/bin/bash")
    bashCheck.arguments = ["-n", tmpURL.path]
    try bashCheck.run()
    bashCheck.waitUntilExit()
    try check(bashCheck.terminationStatus == 0, "Generated uninstall script failed `bash -n` syntax check")

    let requiredFragments = [
        "/Library/PreferencePanes/RecognizeMe.prefPane",
        "/Applications/RecognizeMe Settings.app",
        "/Applications/RecognizeMe.app",
        "ryo.RecognizeMe.pkg.app",
        "ryo.RecognizeMe.pkg.prefpane",
        "ryo.RecognizeMe.pkg.settingsapp",
        "ryo.RecognizeMe.pkg",
        "SETTINGS_APP_PROC='RecognizeMe Settings'",
        "USER_PREFPANE='\(fakeHome)/Library/PreferencePanes/RecognizeMe.prefPane'",
        "USER_SETTINGS_APP='\(fakeHome)/Applications/RecognizeMe Settings.app'",
        "ryo.RecognizeMe.plist",
        "ryo.RecognizeMe.settingsApp.plist",
        "Library/Caches/ryo.RecognizeMe.settingsApp",
        "Library/HTTPStorages/ryo.RecognizeMe.settingsApp",
        "Library/Saved Application State/ryo.RecognizeMe.settingsApp.savedState",
        "if has_user_proc \"System Settings\"; then",
    ]
    for fragment in requiredFragments {
        try check(script.contains(fragment), "Uninstall script missing required cleanup fragment: \(fragment)")
    }

    // Fail-closed path & newline injection validation check.
    var rejectedBadPath = false
    do {
        _ = try SettingsViewModel.buildDetachedUninstallScriptContent(
            userName: "test",
            homeDir: "/",
            appSupportDir: "/Library/Application Support/RecognizeMe",
            userPrefPane: "/Library/PreferencePanes/RecognizeMe.prefPane",
            userSettingsApp: "/Applications/RecognizeMe Settings.app",
            adminPrompt: "p",
            notificationTitle: "t",
            notificationBody: "b"
        )
    } catch {
        rejectedBadPath = true
    }
    try check(rejectedBadPath, "Uninstall script builder must fail closed on root/unexpected home path")

    var rejectedNewlineUser = false
    do {
        _ = try SettingsViewModel.buildDetachedUninstallScriptContent(
            userName: "test\nrm -rf /",
            homeDir: fakeHome,
            appSupportDir: "\(fakeHome)/Library/Application Support/RecognizeMe",
            userPrefPane: "\(fakeHome)/Library/PreferencePanes/RecognizeMe.prefPane",
            userSettingsApp: "\(fakeHome)/Applications/RecognizeMe Settings.app",
            adminPrompt: "p",
            notificationTitle: "t",
            notificationBody: "b"
        )
    } catch {
        rejectedNewlineUser = true
    }
    try check(rejectedNewlineUser, "Uninstall script builder must reject newline-injected usernames")

    print("[PASS] D3: Detached dual-host uninstall script syntax, 0o700 exclusive creation, complete cleanup coverage, and path guards verified.")
}

// MARK: - D4: Live Kernel-Authenticated Unix Socket Server / Client Probe Mode

private nonisolated func runIPCProbeServer(socketPath: String) throws {
    let socketURL = URL(fileURLWithPath: socketPath)
    let server = RecognizeMeCommandServer(socketURL: socketURL)
    let started = server.startWithReply { envelope in
        envelope.command == RecognizeMeIPC.Command.refreshStatus.rawValue ? .ok : .err
    }
    try check(started, "IPC probe server failed to bind \(socketPath)")
    defer { server.stop() }

    print("IPC_SERVER_READY")
    fflush(stdout)

    let deadline = Date().addingTimeInterval(15.0)
    let stopMarker = socketURL.deletingLastPathComponent().appendingPathComponent("stop.flag")
    while Date() < deadline && !FileManager.default.fileExists(atPath: stopMarker.path) {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
}

private nonisolated func runIPCProbeClient(socketPath: String) -> Int32 {
    let socketURL = URL(fileURLWithPath: socketPath)
    let res = RecognizeMeCommandClient.sendSyncDetailed(
        command: RecognizeMeIPC.Command.refreshStatus.rawValue,
        timeoutSeconds: 2.0,
        socketURL: socketURL
    )
    print("IPC_CLIENT_RESULT=\(res)")
    fflush(stdout)
    return 0
}

@main
struct VerifyDualHostMain {
    static func main() {
        let args = CommandLine.arguments
        if args.count >= 3 && args[1] == "--ipc-server" {
            do {
                try runIPCProbeServer(socketPath: args[2])
                exit(0)
            } catch {
                fputs("IPC_SERVER_FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
        if args.count >= 3 && args[1] == "--ipc-client" {
            exit(runIPCProbeClient(socketPath: args[2]))
        }

        do {
            try testD1PeerVerifierPolicy()
            try testD2CrossHostInstantSync()
            try testD3UninstallScriptCompleteness()
            try testPreferencePaneVisibility()
            print("\nALL DUAL-HOST SWIFT VERIFICATION CHECKS PASSED (D1-D3).")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
