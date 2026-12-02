// SPDX-License-Identifier: GPL-3.0-only
//
//  PrefPaneViewModel.swift
//  RecognizeMeSettings (RecognizeMe.prefPane)
//
//  View model for the macOS System Settings preference pane.
//  Reads/writes `~/Library/Application Support/RecognizeMe/settings.json`,
//  observes `agent-status.json` + live agent process state, delegates heavy actions
//  (onboarding/enrollment, SMAppService login item, Keychain escrow writes) to
//  `RecognizeMe.app`, and orchestrates the strict 5-step ordered uninstall with a
//  single administrator authorization prompt.
//

import AppKit
import Foundation
import Observation

enum PrefPaneConfirmation: Equatable {
    case deleteFace(EnrolledFaceSlotSnapshot)
    case clearTemplates
    case removePassword
    case uninstall
}

@MainActor
@Observable
final class PrefPaneViewModel {
    // MARK: - Persisted Settings (Panel Writes -> Agent Reads)

    var settings: RecognizeMeSettings = RecognizeMeSettingsStore.loadSettings()

    // MARK: - Live Agent & Vault Status

    private(set) var status: RecognizeMeAgentStatusSnapshot? = RecognizeMeSettingsStore.loadStatusSnapshot()
    private(set) var offlineVault: VaultOfflineSummary = RecognizeMeSettingsStore.probeOfflineVaultSummary()
    private(set) var isAgentProcessAlive: Bool = RecognizeMeSettingsStore.isMainAppRunning()
    private(set) var antiSpoofModelManifest: AntiSpoofModelManifest? = AntiSpoofModelManifest.loadFromBundleOrInstalledApp(
        primaryBundle: Bundle(for: RecognizeMePrefPane.self)
    )
    var statusBannerMessage: String? = nil
    private(set) var isPerformingUninstall: Bool = false
    var pendingConfirmation: PrefPaneConfirmation? = nil

    @ObservationIgnored nonisolated(unsafe) private var statusObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var pollTimer: Timer?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var followUpTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var isActive: Bool = false
    @ObservationIgnored private var isRefreshing: Bool = false
    @ObservationIgnored private var needsFollowUpRefresh: Bool = false

    deinit {
        if let obs = statusObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        pollTimer?.invalidate()
    }

    // MARK: - Derived Read-Only State

    /// Ordered enrolled face slots (`primary` first, optional `alternate` second).
    /// Prefers live agent snapshots when running and falls back cleanly to on-disk Vault file probing when stopped.
    var enrolledFaces: [EnrolledFaceSlotSnapshot] {
        if isAgentProcessAlive, let status {
            if !status.enrolledFaces.isEmpty {
                return status.enrolledFaces
            }
            if status.enrolledUserCount == 0 {
                return []
            }
        }

        let snapshotByID = Dictionary(uniqueKeysWithValues: (status?.enrolledFaces ?? []).map { ($0.userID, $0) })
        if !offlineVault.enrolledUserIDs.isEmpty {
            let resolved: [EnrolledFaceSlotSnapshot] = offlineVault.enrolledUserIDs.enumerated().map { idx, uid in
                if let snap = snapshotByID[uid] {
                    return snap
                }
                let hasEv = offlineVault.evolvedUserIDs.contains(uid)
                return EnrolledFaceSlotSnapshot(
                    userID: uid,
                    role: idx == 0 ? .primary : .alternate,
                    createdAtISO8601: nil,
                    hasEvolvedTemplate: hasEv,
                    evolutionVersion: hasEv ? max(1, status?.evolutionVersion ?? 1) : 0,
                    globalCosineToOriginal: hasEv ? (status?.globalCosineToOriginal ?? 1.0) : 1.0,
                    minBucketCosineToOriginal: hasEv ? (status?.minBucketCosineToOriginal ?? 1.0) : 1.0,
                    driftFloorReached: hasEv ? (status?.driftFloorReached ?? false) : false,
                    driftCosineFloor: status?.driftCosineFloor ?? settings.templateEvolutionDriftFloor
                )
            }
            return resolved.sorted { lhs, rhs in
                if lhs.role.sortOrder != rhs.role.sortOrder {
                    return lhs.role.sortOrder < rhs.role.sortOrder
                }
                return lhs.userID.uuidString < rhs.userID.uuidString
            }
        }

        return status?.enrolledFaces ?? []
    }

    var enrolledCount: Int {
        if !enrolledFaces.isEmpty {
            return enrolledFaces.count
        }
        if isAgentProcessAlive, let status {
            return status.enrolledUserCount
        }
        return max(offlineVault.enrolledUserCount, status?.enrolledUserCount ?? 0)
    }

    var canAddAlternateFace: Bool {
        enrolledCount > 0 && enrolledCount < RecognizeMeSharedPaths.maxEnrolledFaces
    }

    var evolvedFaces: [EnrolledFaceSlotSnapshot] {
        enrolledFaces.filter(\.hasEvolvedTemplate)
    }

    var hasEvolvedTemplate: Bool {
        if !evolvedFaces.isEmpty {
            return true
        }
        if isAgentProcessAlive, let status {
            return status.hasEvolvedTemplate
        }
        return offlineVault.hasEvolvedFile || (status?.hasEvolvedTemplate ?? false)
    }

    var evolutionVersion: Int {
        if let maxV = evolvedFaces.map(\.evolutionVersion).max() {
            return maxV
        }
        return status?.evolutionVersion ?? 0
    }

    var globalCosineToOriginal: Float {
        if let minCos = evolvedFaces.map(\.globalCosineToOriginal).min() {
            return minCos
        }
        return status?.globalCosineToOriginal ?? 1.0
    }

    var driftFloorReached: Bool {
        if evolvedFaces.contains(where: \.driftFloorReached) {
            return true
        }
        return status?.driftFloorReached ?? false
    }

    var hasEscrowedSecret: Bool {
        status?.hasEscrowedSecret ?? false
    }

    var cameraAuthorized: Bool {
        status?.cameraAuthorized ?? false
    }

    var accessibilityTrusted: Bool {
        status?.accessibilityTrusted ?? false
    }

    var loginItemState: String {
        status?.loginItemState ?? "notRegistered"
    }

    var isLoginItemEnabled: Bool {
        loginItemState == "enabled"
    }

    var isLockedOut: Bool {
        (status?.readinessState ?? "").hasPrefix("lockedOut:")
    }

    var lockoutReasonText: String {
        let raw = status?.readinessState ?? ""
        guard raw.hasPrefix("lockedOut:") else { return "" }
        let code = String(raw.dropFirst("lockedOut:".count))
        switch code {
        case "consecutiveFailures":
            return L10n.string("pane.security.lockoutReason.consecutiveFailures")
        case "spoofSuspected":
            return L10n.string("pane.security.lockoutReason.spoofSuspected")
        case "system":
            return L10n.string("pane.security.lockoutReason.system")
        case "reauthTimeout":
            return L10n.string("pane.security.lockoutReason.reauthTimeout")
        case "passcode":
            return L10n.string("pane.security.lockoutReason.passcode")
        default:
            return code
        }
    }

    var appVersionDisplay: String {
        if let v = status?.appVersion, !v.isEmpty {
            return v
        }
        return RecognizeMeSettingsStore.currentBundleVersionString(bundle: Bundle(for: RecognizeMePrefPane.self))
    }

    var isAntiSpoofModelManifestLoaded: Bool {
        antiSpoofModelManifest != nil
    }

    /// Displays the bundled anti-spoofing model version read directly from `manifest.json` (e.g. `v1.0.0`).
    /// Never hardcodes a model version string.
    var antiSpoofModelVersionDisplay: String {
        if let version = antiSpoofModelManifest?.displayVersionString, !version.isEmpty {
            return version
        }
        return L10n.string("pane.security.antiSpoofModelUnavailable")
    }

    // MARK: - Lifecycle & Observation

    func activate() {
        isActive = true
        startObserving()
        refreshNow()
    }

    func deactivate() {
        isActive = false
        pendingConfirmation = nil
        stopObserving()
    }

    func startObserving() {
        guard statusObserver == nil else { return }
        statusObserver = DistributedNotificationCenter.default().addObserver(
            forName: RecognizeMeIPC.statusDidUpdateNotification,
            object: RecognizeMeSharedPaths.appBundleIdentifier,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.refreshNow()
            }
        }

        // Live state changes arrive immediately via `statusDidUpdateNotification`; this low-frequency
        // timer only catches process termination / external vault changes without burning CPU.
        let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.refreshNow()
            }
        }
        timer.tolerance = 1.0
        pollTimer = timer
    }

    func stopObserving() {
        if let obs = statusObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            statusObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil

        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        needsFollowUpRefresh = false

        for task in followUpTasks {
            task.cancel()
        }
        followUpTasks.removeAll()
    }

    /// Coalesced off-main disk refresh that updates `@Observable` properties only while the pane
    /// is active and values actually changed (preventing SwiftUI layout passes during ViewBridge teardown).
    func refreshNow() {
        guard isActive else { return }
        if isRefreshing {
            needsFollowUpRefresh = true
            return
        }
        isRefreshing = true
        needsFollowUpRefresh = false

        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let prefPaneBundle = Bundle(for: RecognizeMePrefPane.self)
            let loaded = await Task.detached(priority: .utility) {
                let loadedStatus = RecognizeMeSettingsStore.loadStatusSnapshot()
                return (
                    settings: RecognizeMeSettingsStore.loadSettings(),
                    status: loadedStatus,
                    offlineVault: RecognizeMeSettingsStore.probeOfflineVaultSummary(),
                    antiSpoofManifest: AntiSpoofModelManifest.loadFromBundleOrInstalledApp(
                        primaryBundle: prefPaneBundle,
                        lastReportedAppPath: loadedStatus?.appBundlePath
                    )
                )
            }.value

            guard !Task.isCancelled, self.isActive else {
                self.isRefreshing = false
                self.needsFollowUpRefresh = false
                return
            }

            if self.settings != loaded.settings {
                self.settings = loaded.settings
            }
            let statusChanged: Bool
            switch (self.status, loaded.status) {
            case (nil, nil):
                statusChanged = false
            case (let lhs?, let rhs?):
                statusChanged = !lhs.isContentEquivalent(to: rhs)
            default:
                statusChanged = true
            }
            if statusChanged {
                self.status = loaded.status
            }
            if self.offlineVault != loaded.offlineVault {
                self.offlineVault = loaded.offlineVault
            }
            if self.antiSpoofModelManifest != loaded.antiSpoofManifest {
                self.antiSpoofModelManifest = loaded.antiSpoofManifest
            }
            let alive = RecognizeMeSettingsStore.isMainAppRunning()
            if self.isAgentProcessAlive != alive {
                self.isAgentProcessAlive = alive
            }

            self.isRefreshing = false
            if self.needsFollowUpRefresh && self.isActive {
                self.needsFollowUpRefresh = false
                self.refreshNow()
            }
        }
    }

    func requestAgentStatusRefresh(skipLocalReload: Bool = false) {
        guard isActive else { return }
        if RecognizeMeSettingsStore.isMainAppRunning() {
            RecognizeMeIPC.postCommand(.refreshStatus)
        }
        if !skipLocalReload {
            refreshNow()
        }
    }

    // MARK: - Settings Mutations (Written Atomically to `settings.json`)

    func setAgentEnabled(_ enabled: Bool) {
        settings.agentEnabled = enabled
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
        statusBannerMessage = nil

        if enabled && !RecognizeMeSettingsStore.isMainAppRunning() {
            RecognizeMeSettingsStore.launchMainApp(
                arguments: ["--background"],
                lastReportedPath: status?.appBundlePath
            ) { [weak self] ok in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    if !ok {
                        self.statusBannerMessage = L10n.string("pane.banner.appNotFound")
                    }
                    let task = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled, let self, self.isActive else { return }
                        self.refreshNow()
                    }
                    self.trackFollowUpTask(task)
                }
            }
        }
    }

    func setDelayUnlockAfterLock(_ enabled: Bool) {
        guard settings.delayUnlockAfterLock != enabled else { return }
        settings.delayUnlockAfterLock = enabled
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
    }

    func setLoginItemEnabled(_ enabled: Bool) {
        sendOrLaunchAgentCommand(.setLoginItem, extra: ["enabled": enabled ? "1" : "0"])
    }

    func setMaxFailedAttempts(_ attempts: Int) {
        let clamped = max(1, min(10, attempts))
        guard settings.maxFailedAttempts != clamped else { return }
        settings.maxFailedAttempts = clamped
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
    }

    func setTemplateEvolutionEnabled(_ enabled: Bool) {
        guard settings.templateEvolutionEnabled != enabled else { return }
        settings.templateEvolutionEnabled = enabled
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
    }

    func setDriftFloor(_ floor: Float) {
        let clamped = max(0.75, min(0.95, floor))
        guard settings.templateEvolutionDriftFloor != clamped else { return }
        settings.templateEvolutionDriftFloor = clamped
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
    }

    func setIdleTimeout(_ seconds: TimeInterval) {
        let clamped = max(30, min(600, seconds))
        guard settings.idleTimeoutSeconds != clamped else { return }
        settings.idleTimeoutSeconds = clamped
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
    }

    func setReauthTimeout(_ seconds: TimeInterval) {
        let clean: TimeInterval = (seconds.isFinite && seconds > 0) ? max(60, min(86400, seconds)) : 0
        guard settings.reauthTimeoutSeconds != clean else { return }
        settings.reauthTimeoutSeconds = clean
        RecognizeMeSettingsStore.saveSettings(settings, notify: true)
    }

    // MARK: - App Window & Vault Actions

    func openSetupWindow() {
        openAppWindowOrCommand(.openSetup, launchArguments: ["--open-setup"])
    }

    func checkForUpdates() {
        statusBannerMessage = nil
        if RecognizeMeSettingsStore.isMainAppRunning() {
            RecognizeMeIPC.postCommand(.checkForUpdates)
        } else {
            RecognizeMeSettingsStore.launchMainApp(
                arguments: ["--background", "--check-for-updates"],
                lastReportedPath: status?.appBundlePath
            ) { [weak self] ok in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    if !ok {
                        self.statusBannerMessage = L10n.string("pane.banner.appNotFound")
                    }
                }
            }
        }
    }

    func openPasscodeSetup() {
        openAppWindowOrCommand(.openPasscodeSetup, launchArguments: ["--open-passcode-setup"])
    }

    func openAddAlternateFace() {
        openAppWindowOrCommand(.openAddAlternateFace, launchArguments: ["--open-add-alternate"])
    }

    func openReenrollFace(_ face: EnrolledFaceSlotSnapshot) {
        openAppWindowOrCommand(
            .openReenroll,
            extra: [
                "userID": face.userID.uuidString,
                "role": face.role.rawValue,
            ],
            launchArguments: [
                "--open-reenroll-face", face.userID.uuidString,
                "--face-role", face.role.rawValue,
            ]
        )
    }

    func openReenroll() {
        if let primary = enrolledFaces.first(where: { $0.role == .primary }) ?? enrolledFaces.first {
            openReenrollFace(primary)
        } else {
            openAppWindowOrCommand(.openReenroll, launchArguments: ["--open-enrollment"])
        }
    }

    func deleteFace(_ face: EnrolledFaceSlotSnapshot) {
        pendingConfirmation = nil
        let isAlternate = (face.role == .alternate)
        let hasOtherFace = enrolledCount > 1
        let runningMsg: String
        if isAlternate {
            runningMsg = L10n.string("pane.banner.alternateFaceRemoved")
        } else if hasOtherFace {
            runningMsg = L10n.string("pane.banner.primaryFaceRemovedPromoted")
        } else {
            runningMsg = L10n.string("pane.banner.faceTemplateRemoved")
        }
        sendOrLaunchAgentCommand(
            .deleteTemplate,
            extra: ["userID": face.userID.uuidString],
            runningBanner: runningMsg,
            launchingBanner: L10n.string("pane.banner.faceTemplateRemoving")
        )
    }

    func rollbackEvolution(for userID: UUID? = nil) {
        let extra: [String: String] = userID.map { ["userID": $0.uuidString] } ?? [:]
        sendOrLaunchAgentCommand(
            .rollbackEvolution,
            extra: extra,
            runningBanner: L10n.string("pane.banner.templateRestored"),
            launchingBanner: L10n.string("pane.banner.templateRestoring")
        )
    }

    func clearTemplates() {
        pendingConfirmation = nil
        sendOrLaunchAgentCommand(
            .clearTemplates,
            runningBanner: L10n.string("pane.banner.templatesRemoved"),
            launchingBanner: L10n.string("pane.banner.templatesRemoving")
        )
    }

    func clearEscrowSecret() {
        pendingConfirmation = nil
        sendOrLaunchAgentCommand(
            .clearEscrowSecret,
            runningBanner: L10n.string("pane.banner.passwordRemoved")
        )
    }

    func resetLockout() {
        sendOrLaunchAgentCommand(
            .resetLockout,
            runningBanner: L10n.string("pane.banner.lockoutReset")
        )
    }

    private func openAppWindowOrCommand(
        _ command: RecognizeMeIPC.Command,
        extra: [String: String] = [:],
        launchArguments: [String]
    ) {
        if RecognizeMeSettingsStore.isMainAppRunning() {
            RecognizeMeIPC.postCommand(command, extra: extra)
        } else {
            RecognizeMeSettingsStore.launchMainApp(
                arguments: launchArguments,
                lastReportedPath: status?.appBundlePath
            )
        }
    }

    private func sendOrLaunchAgentCommand(
        _ command: RecognizeMeIPC.Command,
        extra: [String: String] = [:],
        runningBanner: String? = nil,
        launchingBanner: String? = nil
    ) {
        if RecognizeMeSettingsStore.isMainAppRunning() {
            RecognizeMeIPC.postCommand(command, extra: extra)
            if let runningBanner {
                statusBannerMessage = runningBanner
            }
        } else {
            RecognizeMeSettingsStore.launchMainApp(
                arguments: ["--background"],
                lastReportedPath: status?.appBundlePath
            ) { [weak self] ok in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard ok else {
                        if self.isActive {
                            self.statusBannerMessage = L10n.string("pane.banner.appNotFound")
                        }
                        return
                    }
                    let task = Task { @MainActor [weak self] in
                        // Retry briefly until the newly launched agent binds `agent.sock` (up to ~3 s).
                        for attempt in 0..<15 {
                            if attempt > 0 {
                                try? await Task.sleep(for: .milliseconds(200))
                            } else {
                                try? await Task.sleep(for: .milliseconds(250))
                            }
                            guard !Task.isCancelled else { return }
                            let delivered = await RecognizeMeIPC.sendCommandAndWait(
                                command,
                                extra: extra,
                                timeoutSeconds: 0.6
                            )
                            if delivered {
                                guard let self, self.isActive else { return }
                                if let runningBanner {
                                    self.statusBannerMessage = runningBanner
                                }
                                self.refreshNow()
                                return
                            }
                        }
                    }
                    self.trackFollowUpTask(task)
                }
            }
            if let launchingBanner {
                statusBannerMessage = launchingBanner
            }
        }
    }

    private func trackFollowUpTask(_ task: Task<Void, Never>) {
        followUpTasks.removeAll { $0.isCancelled }
        followUpTasks.append(task)
    }

    // MARK: - System Settings Privacy Deep Links

    func openCameraPrivacySettings() {
        RecognizeMeSystemSettingsURLs.open(RecognizeMeSystemSettingsURLs.privacyCamera)
    }

    func openAccessibilityPrivacySettings() {
        RecognizeMeSystemSettingsURLs.open(RecognizeMeSystemSettingsURLs.privacyAccessibility)
    }

    func openLoginItemsSettings() {
        RecognizeMeSystemSettingsURLs.open(RecognizeMeSystemSettingsURLs.loginItems)
    }

    // MARK: - Project & Author Links

    static let projectRepositoryURL = "https://github.com/RyouDYFZ/RecognizeMe"
    static let projectRepositoryDisplayLabel = "RecognizeMe"
    static let defaultAntiSpoofModelRepositoryURL = "https://huggingface.co/RyouDYFZ/RecognizeMe-AntiSpoofLiveness"
    static let defaultAntiSpoofModelRepositoryDisplayLabel = "RecognizeMe-AntiSpoofLiveness"
    static let authorProfileURL = "https://github.com/RyouDYFZ"
    static let authorProfileDisplayLabel = "RyouDYFZ"

    var antiSpoofModelRepositoryURL: String {
        if let repo = antiSpoofModelManifest?.repository?.trimmingCharacters(in: .whitespacesAndNewlines),
           !repo.isEmpty {
            return repo
        }
        return Self.defaultAntiSpoofModelRepositoryURL
    }

    var antiSpoofModelRepositoryDisplayLabel: String {
        if let url = URL(string: antiSpoofModelRepositoryURL),
           !url.lastPathComponent.isEmpty,
           url.lastPathComponent != "/" {
            return url.lastPathComponent
        }
        return Self.defaultAntiSpoofModelRepositoryDisplayLabel
    }

    func openProjectRepository() {
        openURL(Self.projectRepositoryURL)
    }

    func openAntiSpoofModelRepository() {
        openURL(antiSpoofModelRepositoryURL)
    }

    func openAuthorProfile() {
        openURL(Self.authorProfileURL)
    }

    func copyLinkToPasteboard(_ rawURL: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(rawURL, forType: .string)
    }

    private func openURL(_ raw: String) {
        if let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Strict 5-Step Ordered Uninstall (Single Admin Authorization)

    /// Executes the 5-step uninstall sequence:
    ///   1. Stop agent & unregister Login Item (`SMAppService.mainApp`)
    ///   2. Quit System Settings & delete `RecognizeMe.prefPane`
    ///   3. Delete `/Applications/RecognizeMe.app`
    ///   4. Delete all encrypted face templates & Keychain credentials
    ///   5. `pkgutil --forget` all RecognizeMe receipts
    /// Requires a single administrator password prompt.
    func executeOrderedUninstall() {
        guard !isPerformingUninstall else { return }
        pendingConfirmation = nil
        isPerformingUninstall = true
        statusBannerMessage = L10n.string("pane.banner.uninstallPreparing")

        Task { @MainActor [weak self] in
            guard let self else { return }
            // Step 1: Instruct RecognizeMe.app to stop agent, unregister SMAppService login item,
            // and purge app-owned Keychain entries before bundle removal (even if the agent is stopped).
            var preparedViaIPC = false
            if RecognizeMeSettingsStore.isMainAppRunning() {
                preparedViaIPC = await self.requestAppPrepareUninstallAndWait(timeoutSeconds: 2.5)
            }
            if !preparedViaIPC {
                await Self.runHeadlessAppPrepareUninstall(timeoutSeconds: 4.0)
            }

            // Launch a detached self-cleaning bash runner so quitting System Settings in Step 2
            // never aborts Steps 2-5, and Steps 2-5 complete under ONE single admin authorization.
            do {
                let scriptURL = try Self.writeDetachedUninstallScript()
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
                proc.arguments = ["/bin/bash", scriptURL.path]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try proc.run()
            } catch {
                self.isPerformingUninstall = false
                self.statusBannerMessage = L10n.format(
                    "pane.banner.uninstallScriptFailed",
                    error.localizedDescription
                )
            }
        }
    }

    private func requestAppPrepareUninstallAndWait(timeoutSeconds: TimeInterval) async -> Bool {
        await RecognizeMeIPC.sendCommandAndWait(.prepareUninstall, timeoutSeconds: timeoutSeconds)
    }

    private static func runHeadlessAppPrepareUninstall(timeoutSeconds: TimeInterval) async {
        let executableURL = RecognizeMeSharedPaths.installedAppURL
            .appendingPathComponent("Contents/MacOS/RecognizeMe")
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = executableURL
                proc.arguments = ["--prepare-uninstall"]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    let deadline = Date().addingTimeInterval(timeoutSeconds)
                    while proc.isRunning && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    if proc.isRunning {
                        proc.terminate()
                    }
                } catch {
                    // Best-effort pre-cleanup; detached script still runs below.
                }
                continuation.resume()
            }
        }
    }

    private static func writeDetachedUninstallScript() throws -> URL {
        let userName = NSUserName()
        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        let appSupportDir = RecognizeMeSharedPaths.applicationSupportDirectory.path
        let userPrefPane = RecognizeMeSharedPaths.userPrefPaneURL.path

        guard !userName.isEmpty,
              homeDir.hasPrefix("/"), homeDir != "/",
              appSupportDir.hasPrefix(homeDir + "/"),
              appSupportDir.hasSuffix("/Library/Application Support/RecognizeMe"),
              userPrefPane.hasPrefix(homeDir + "/"),
              userPrefPane.hasSuffix("/Library/PreferencePanes/RecognizeMe.prefPane") else {
            throw NSError(
                domain: "ryo.RecognizeMe.uninstall",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to uninstall with unexpected path layout."]
            )
        }

        let tmpDir = FileManager.default.temporaryDirectory
        let scriptURL = tmpDir.appendingPathComponent("recognizeme-uninstall-\(UUID().uuidString).sh")
        let heredocMarker = "EOF_ADMIN_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let adminPrompt = L10n.string("pane.uninstall.adminPrompt")
        let notificationTitle = L10n.string("pane.uninstall.notificationTitle")
        let notificationBody = L10n.string("pane.uninstall.notificationBody")

        let qUser = shellSingleQuoteEscape(userName)
        let qHome = shellSingleQuoteEscape(homeDir)
        let qAppSupport = shellSingleQuoteEscape(appSupportDir)
        let qUserPrefPane = shellSingleQuoteEscape(userPrefPane)
        let qPrompt = shellSingleQuoteEscape(adminPrompt)
        let qNotifTitle = shellSingleQuoteEscape(notificationTitle)
        let qNotifBody = shellSingleQuoteEscape(notificationBody)

        // Single shell payload executed once with administrator privileges (Steps 1-5 strictly in order).
        // All user-derived paths are embedded strictly inside single-quoted literals with zero shell interpolation.
        let finalScript = """
        #!/bin/bash
        set -u
        SCRIPT_SELF="$0"
        export RM_UNINSTALL_PROMPT='\(qPrompt)'
        export RM_UNINSTALL_NOTIF_TITLE='\(qNotifTitle)'
        export RM_UNINSTALL_NOTIF_BODY='\(qNotifBody)'

        cleanup_self() {
            rm -f "$SCRIPT_SELF"
        }
        trap cleanup_self EXIT

        TARGET_USER='\(qUser)'

        # Step 1 (belt-and-suspenders): ensure current user's RecognizeMe agent is completely stopped.
        if [ -n "$TARGET_USER" ]; then
            /usr/bin/pkill -u "$TARGET_USER" -x RecognizeMe >/dev/null 2>&1 || true
        else
            /usr/bin/pkill -x RecognizeMe >/dev/null 2>&1 || true
        fi

        # Step 2a: Quit System Settings BEFORE removing RecognizeMe.prefPane so the active pane is never pulled out mid-render.
        /usr/bin/osascript -e 'tell application "System Settings" to quit' >/dev/null 2>&1 || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            if [ -n "$TARGET_USER" ]; then
                if ! /usr/bin/pgrep -u "$TARGET_USER" -x "System Settings" >/dev/null 2>&1; then
                    break
                fi
            elif ! /usr/bin/pgrep -x "System Settings" >/dev/null 2>&1; then
                break
            fi
            /bin/sleep 0.25
        done
        if [ -n "$TARGET_USER" ]; then
            if /usr/bin/pgrep -u "$TARGET_USER" -x "System Settings" >/dev/null 2>&1; then
                /usr/bin/pkill -KILL -u "$TARGET_USER" -x "System Settings" >/dev/null 2>&1 || true
            fi
            for LOADER in "legacyLoader-arm64" "legacyLoader-x86_64" "LegacySettingsExtension"; do
                /usr/bin/pkill -KILL -u "$TARGET_USER" -x "$LOADER" >/dev/null 2>&1 || true
            done
        else
            if /usr/bin/pgrep -x "System Settings" >/dev/null 2>&1; then
                /usr/bin/pkill -KILL -x "System Settings" >/dev/null 2>&1 || true
            fi
            for LOADER in "legacyLoader-arm64" "legacyLoader-x86_64" "LegacySettingsExtension"; do
                /usr/bin/pkill -KILL -x "$LOADER" >/dev/null 2>&1 || true
            done
        fi

        # Single administrator authorization block strictly restricted to root-owned system paths
        # (NEVER traverses or deletes paths inside unprivileged `$HOME`, eliminating symlink TOCTOU / CWE-59).
        read -r -d '' ADMIN_CMD <<'\(heredocMarker)' || true
        set -u
        TARGET_USER='\(qUser)'

        # 1. Final check: no RecognizeMe process alive
        if [ -n "$TARGET_USER" ]; then
            /usr/bin/pkill -u "$TARGET_USER" -x RecognizeMe >/dev/null 2>&1 || true
        else
            /usr/bin/pkill -x RecognizeMe >/dev/null 2>&1 || true
        fi

        # 2. Remove system-wide prefPane & RecognizeMe.app
        /bin/rm -rf "/Library/PreferencePanes/RecognizeMe.prefPane"
        /bin/rm -rf "/Applications/RecognizeMe.app"

        # 3. Forget all installer package receipts
        for PKG_ID in "ryo.RecognizeMe.pkg.app" "ryo.RecognizeMe.pkg.prefpane" "ryo.RecognizeMe.pkg"; do
            /usr/sbin/pkgutil --forget "$PKG_ID" >/dev/null 2>&1 || true
        done
        \(heredocMarker)

        export RM_UNINSTALL_CMD="$ADMIN_CMD"
        if /usr/bin/osascript -e 'do shell script (system attribute "RM_UNINSTALL_CMD") with prompt (system attribute "RM_UNINSTALL_PROMPT") with administrator privileges' >/dev/null 2>&1; then
            # Step 4: Clean user-scoped `$HOME` files & Keychain items strictly as the unprivileged user.
            TARGET_HOME='\(qHome)'
            APP_SUPPORT_DIR='\(qAppSupport)'
            USER_PREFPANE='\(qUserPrefPane)'

            if [ -n "$USER_PREFPANE" ] && [ "$USER_PREFPANE" != "/" ]; then
                if [ -L "$USER_PREFPANE" ]; then
                    /bin/rm -f "$USER_PREFPANE"
                else
                    /bin/rm -rf "$USER_PREFPANE"
                fi
            fi

            if [ -n "$APP_SUPPORT_DIR" ] && [ "$APP_SUPPORT_DIR" != "/" ]; then
                if [ -L "$APP_SUPPORT_DIR" ]; then
                    /bin/rm -f "$APP_SUPPORT_DIR"
                else
                    if [ ! -L "$APP_SUPPORT_DIR/Vault" ] && [ -d "$APP_SUPPORT_DIR/Vault" ]; then
                        /usr/bin/find -P "$APP_SUPPORT_DIR/Vault" -type f -exec /bin/rm -fP {} + >/dev/null 2>&1 || true
                    fi
                    /bin/rm -rf "$APP_SUPPORT_DIR"
                fi
            fi

            if [ -n "$TARGET_HOME" ] && [ "$TARGET_HOME" != "/" ] && [ ! -L "$TARGET_HOME/Library/Preferences" ]; then
                /bin/rm -fP "$TARGET_HOME/Library/Preferences/ryo.RecognizeMe.plist" >/dev/null 2>&1 || true
            fi

            if [ -n "$TARGET_HOME" ] && [ "$TARGET_HOME" != "/" ]; then
                for CACHE_REL in "Library/Caches/ryo.RecognizeMe" "Library/HTTPStorages/ryo.RecognizeMe"; do
                    CACHE_PATH="$TARGET_HOME/$CACHE_REL"
                    if [ -L "$CACHE_PATH" ]; then
                        /bin/rm -f "$CACHE_PATH" >/dev/null 2>&1 || true
                    elif [ -d "$CACHE_PATH" ]; then
                        /bin/rm -rf "$CACHE_PATH" >/dev/null 2>&1 || true
                    fi
                done
            fi

            for SVC in "ryo.RecognizeMe.adjudicator.escrow" "ryo.RecognizeMe.adjudicator.lockout" "ryo.RecognizeMe.adjudicator.template-key" "ryo.RecognizeMe.capture.sample-key" "ryo.RecognizeMe.enrollment-crop-key"; do
                for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
                    /usr/bin/security delete-generic-password -s "$SVC" >/dev/null 2>&1 || break
                done
            done

            /usr/bin/osascript -e 'display notification (system attribute "RM_UNINSTALL_NOTIF_BODY") with title (system attribute "RM_UNINSTALL_NOTIF_TITLE")' >/dev/null 2>&1 || true
        fi
        """

        try finalScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private static func shellSingleQuoteEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "'", with: "'\\''")
    }
}
