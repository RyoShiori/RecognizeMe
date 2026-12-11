// SPDX-License-Identifier: GPL-3.0-only
//
//  SettingsViewModel.swift
//  RecognizeMeSettingsUI
//
//  Shared view model for RecognizeMe's dual settings hosts:
//    - Host A: `RecognizeMe.prefPane` (macOS System Settings)
//    - Host B: `/Applications/RecognizeMe Settings.app` (standalone settings app)
//
//  Reads/writes `~/Library/Application Support/RecognizeMe/settings.json`,
//  observes both `agent-status.json` (`statusDidUpdateNotification`) and
//  `settings.json` (`settingsDidChangeNotification`) for instant cross-host sync,
//  delegates heavy actions (onboarding/enrollment, SMAppService login item,
//  Keychain escrow writes, Sparkle updates, diagnostic export) to `RecognizeMe.app`,
//  and orchestrates clean ordered uninstallation removing both hosts, any user
//  prefPane copy, the agent, encrypted templates, Keychain credentials, and PKG receipts.
//

import AppKit
import Foundation
import Observation
import os

enum SettingsHostKind: String, Equatable, Sendable {
    case prefPane
    case settingsApp
}

enum SettingsConfirmation: Equatable {
    case deleteFace(EnrolledFaceSlotSnapshot)
    case removePassword
    case uninstall
}

@MainActor
@Observable
final class SettingsViewModel {
    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "Settings")
    private static let settingsSaveQueue = DispatchQueue(
        label: "ryo.RecognizeMe.settingsSave",
        qos: .userInitiated
    )

    @ObservationIgnored let hostKind: SettingsHostKind
    @ObservationIgnored let hostBundle: Bundle
    @ObservationIgnored private let settingsFileURL: URL
    @ObservationIgnored private let statusFileURL: URL
    @ObservationIgnored private let vaultDirectoryURL: URL
    @ObservationIgnored private let isLiveResident: @MainActor (RecognizeMeAgentStatusSnapshot) -> Bool
    @ObservationIgnored private let notificationObject: String

    // MARK: - Persisted Settings (Shared Hosts Write -> Agent & Peer Host Read)

    var settings: RecognizeMeSettings

    // MARK: - Live Agent & Vault Status

    private(set) var status: RecognizeMeAgentStatusSnapshot?
    private(set) var residentControlAccess: LockScreenControlAccess?
    private(set) var offlineVault: VaultOfflineSummary
    private(set) var isAgentProcessAlive: Bool = RecognizeMeSettingsStore.isMainAppRunning()
    private(set) var enrolledFaces: [EnrolledFaceSlotSnapshot] = []
    private(set) var dynamicFaces: [EnrolledFaceSlotSnapshot] = []
    private(set) var antiSpoofModelManifest: AntiSpoofModelManifest?
    var statusBannerMessage: String? = nil
    private(set) var lockoutResetMessage: String?
    private(set) var isResettingLockout = false
    private(set) var isRetryingVault = false
    private(set) var isPerformingUninstall: Bool = false
    private(set) var isRevokingExternalCameraApproval: Bool = false
    private(set) var isExportingDiagnostics: Bool = false
    private(set) var isCheckingForUpdates: Bool = false
    var pendingConfirmation: SettingsConfirmation? = nil

    @ObservationIgnored nonisolated(unsafe) private var statusObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var settingsObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var pollTimer: Timer?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var cameraPermissionTask: Task<Void, Never>?
    @ObservationIgnored private var followUpTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var isActive: Bool = false
    @ObservationIgnored private var isRefreshing: Bool = false
    @ObservationIgnored private var needsFollowUpRefresh: Bool = false
    @ObservationIgnored private var pendingSettingsWriteGeneration: UInt64 = 0
    @ObservationIgnored private var completedSettingsWriteGeneration: UInt64 = 0
    @ObservationIgnored private var deferredRefreshAfterLocalWrite: Bool = false
    @ObservationIgnored private var lastManifestAppPath: String? = nil
    @ObservationIgnored private var updateCheckGeneration: UInt64 = 0

    init(
        hostKind: SettingsHostKind,
        hostBundle: Bundle? = nil,
        settingsFileURL: URL = RecognizeMeSharedPaths.settingsFileURL,
        statusFileURL: URL = RecognizeMeSharedPaths.statusFileURL,
        vaultDirectoryURL: URL = RecognizeMeSharedPaths.vaultDirectoryURL,
        notificationObject: String = RecognizeMeSharedPaths.appBundleIdentifier,
        isLiveResident: @escaping @MainActor (RecognizeMeAgentStatusSnapshot) -> Bool = {
            RecognizeMeSettingsStore.isLiveAgentSnapshot($0)
        }
    ) {
        let resolvedBundle = hostBundle ?? Bundle(for: SettingsViewModel.self)
        let initialSettings = RecognizeMeSettingsStore.loadSettings(from: settingsFileURL)
        let initialStatus = RecognizeMeSettingsStore.loadStatusSnapshot(from: statusFileURL)
        let initialVault = RecognizeMeSettingsStore.probeOfflineVaultSummary(vaultDirectoryURL: vaultDirectoryURL)
        self.hostKind = hostKind
        self.hostBundle = resolvedBundle
        self.settingsFileURL = settingsFileURL
        self.statusFileURL = statusFileURL
        self.vaultDirectoryURL = vaultDirectoryURL
        self.isLiveResident = isLiveResident
        self.notificationObject = notificationObject
        self.settings = initialSettings
        self.status = initialStatus
        self.offlineVault = initialVault
        self.lastManifestAppPath = initialStatus?.appBundlePath
        self.antiSpoofModelManifest = AntiSpoofModelManifest.loadFromBundleOrInstalledApp(
            primaryBundle: resolvedBundle,
            lastReportedAppPath: initialStatus?.appBundlePath
        )
        updateControlAccess(from: initialStatus)
        recomputeDerivedFaces()
    }

    deinit {
        let dnc = DistributedNotificationCenter.default()
        if let obs = statusObserver {
            dnc.removeObserver(obs)
        }
        if let obs = settingsObserver {
            dnc.removeObserver(obs)
        }
        pollTimer?.invalidate()
    }

    // MARK: - Direct Bindings for Grouped Form Controls

    var agentEnabledSetting: Bool {
        get { settings.agentEnabled }
        set { setAgentEnabled(newValue) }
    }

    var delayUnlockAfterLockSetting: Bool {
        get { settings.delayUnlockAfterLock }
        set { setDelayUnlockAfterLock(newValue) }
    }

    var unlockDistanceSetting: UnlockDistancePreset {
        get { settings.unlockDistance }
        set { setUnlockDistance(newValue) }
    }

    var edgeLightEnabledSetting: Bool {
        get { settings.edgeLightEnabled }
        set { setEdgeLightEnabled(newValue) }
    }

    var loginItemEnabledSetting: Bool {
        get { isLoginItemEnabled }
        set { setLoginItemEnabled(newValue) }
    }

    var templateEvolutionEnabledSetting: Bool {
        get { settings.templateEvolutionEnabled }
        set { setTemplateEvolutionEnabled(newValue) }
    }

    var maxFailedAttemptsSetting: Int {
        get { min(10, max(1, settings.maxFailedAttempts)) }
        set { setMaxFailedAttempts(newValue) }
    }

    var reauthTimeoutBucket: TimeInterval {
        get {
            let value = settings.reauthTimeoutSeconds
            guard value.isFinite, value > 0 else { return 0 }
            let presets = RecognizeMeSettings.reauthTimeoutPresetSeconds.filter { $0 > 0 }
            return presets.min(by: { abs($0 - value) < abs($1 - value) }) ?? 2700
        }
        set { setReauthTimeout(newValue) }
    }

    var idleTimeoutBucket: TimeInterval {
        get {
            let value = settings.idleTimeoutSeconds
            if value <= 90 { return 60 }
            if value >= 210 { return 300 }
            return 120
        }
        set { setIdleTimeout(newValue) }
    }

    var isUninstallConfirmPresented: Bool {
        get { pendingConfirmation == .uninstall }
        set {
            if !newValue && pendingConfirmation == .uninstall {
                pendingConfirmation = nil
            }
        }
    }

    var isDeleteFaceConfirmPresented: Bool {
        get {
            if case .deleteFace = pendingConfirmation { return true }
            return false
        }
        set {
            if !newValue, case .deleteFace = pendingConfirmation {
                pendingConfirmation = nil
            }
        }
    }

    var isRemovePasswordConfirmPresented: Bool {
        get { pendingConfirmation == .removePassword }
        set {
            if !newValue && pendingConfirmation == .removePassword {
                pendingConfirmation = nil
            }
        }
    }

    // MARK: - Host-Accurate Uninstall Dialog Copy

    var uninstallConfirmButtonTitle: String {
        switch hostKind {
        case .prefPane:
            return L10n.string("pane.dialog.uninstall.confirmButton")
        case .settingsApp:
            return L10n.string("pane.dialog.uninstall.appConfirmButton")
        }
    }

    var uninstallConfirmMessage: String {
        switch hostKind {
        case .prefPane:
            return L10n.string("pane.dialog.uninstall.message")
        case .settingsApp:
            return L10n.string("pane.dialog.uninstall.appMessage")
        }
    }

    private var uninstallPreparingBannerText: String {
        switch hostKind {
        case .prefPane:
            return L10n.string("pane.banner.uninstallPreparing")
        case .settingsApp:
            return L10n.string("pane.banner.uninstallAppPreparing")
        }
    }

    // MARK: - Derived Read-Only State

    /// Recomputes cached `enrolledFaces` and `dynamicFaces` whenever `status`, `offlineVault`, or
    /// `isAgentProcessAlive` changes so SwiftUI body passes never re-sort or build dictionaries.
    private func recomputeDerivedFaces() {
        let computed: [EnrolledFaceSlotSnapshot]
        if isVaultUnavailable {
            computed = []
        } else if isAgentProcessAlive, let status {
            if !status.enrolledFaces.isEmpty {
                computed = status.enrolledFaces
            } else if status.enrolledUserCount == 0 {
                computed = []
            } else {
                computed = fallbackEnrolledFaces(status: status)
            }
        } else {
            computed = fallbackEnrolledFaces(status: status)
        }

        if enrolledFaces != computed {
            enrolledFaces = computed
        }
        let dyn = computed.filter(\.hasDynamicObservations)
        if dynamicFaces != dyn {
            dynamicFaces = dyn
        }
    }

    private func fallbackEnrolledFaces(status: RecognizeMeAgentStatusSnapshot?) -> [EnrolledFaceSlotSnapshot] {
        let snapshotByID = Dictionary(uniqueKeysWithValues: (status?.enrolledFaces ?? []).map { ($0.userID, $0) })
        if !offlineVault.enrolledUserIDs.isEmpty {
            let resolved: [EnrolledFaceSlotSnapshot] = offlineVault.enrolledUserIDs.enumerated().map { idx, uid in
                if let snap = snapshotByID[uid] {
                    return snap
                }
                let hasDynamic = offlineVault.dynamicUserIDs.contains(uid)
                let singleEnrolledUser = (offlineVault.enrolledUserIDs.count == 1)
                let fallbackConfirmed = hasDynamic
                    ? (singleEnrolledUser ? max(1, status?.confirmedDynamicCount ?? 1) : 1)
                    : 0
                let fallbackInferred = (hasDynamic && singleEnrolledUser)
                    ? (status?.inferredDynamicCount ?? 0)
                    : 0
                return EnrolledFaceSlotSnapshot(
                    userID: uid,
                    role: idx == 0 ? .primary : .alternate,
                    createdAtISO8601: nil,
                    confirmedDynamicCount: fallbackConfirmed,
                    inferredDynamicCount: fallbackInferred,
                    maxDynamicObservations: status?.maxDynamicObservations ?? EnrolledFaceSlotSnapshot.defaultMaxDynamicObservations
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

    var hasDynamicObservations: Bool {
        if !dynamicFaces.isEmpty {
            return true
        }
        if isAgentProcessAlive, let status {
            return status.hasDynamicObservations
        }
        return offlineVault.hasDynamicFile || (status?.hasDynamicObservations ?? false)
    }

    var totalDynamicObservationCount: Int {
        if !dynamicFaces.isEmpty {
            return dynamicFaces.reduce(0) { $0 + $1.totalDynamicCount }
        }
        return status?.totalDynamicCount ?? 0
    }

    var maxDynamicObservations: Int {
        dynamicFaces.first?.maxDynamicObservations
            ?? status?.maxDynamicObservations
            ?? EnrolledFaceSlotSnapshot.defaultMaxDynamicObservations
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

    var controlPermissionNotice: String? {
        switch residentControlAccess?.scope {
        case .allApplications:
            return residentControlAccess?.permitsLockScreenControl == true ? nil : L10n.string("protectionOverride.postingDenied")
        case .limitedApplications:
            return L10n.string("protectionOverride.limited")
        case .noCurrentAccess:
            return L10n.string("protectionOverride.noAccess")
        default:
            return L10n.string("protectionOverride.unverified")
        }
    }

    private func updateControlAccess(from snapshot: RecognizeMeAgentStatusSnapshot?) {
        let access = snapshot.flatMap { isLiveResident($0) ? $0.protectionOverride : nil }
        if residentControlAccess != access { residentControlAccess = access }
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

    var isVaultUnavailable: Bool {
        status?.vaultLoadError != nil || status?.readinessState == "vaultUnavailable"
            || (!isAgentProcessAlive && offlineVault.isUnavailable)
    }

    var canOfferEnrollment: Bool {
        !isVaultUnavailable && status?.readinessState != "lockedOut:system"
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
            return status?.startupPolicyState == "ready"
                ? L10n.string("pane.security.keychainUnavailable")
                : L10n.string("pane.security.lockoutReason.system")
        case "reauthTimeout":
            return L10n.string("pane.security.lockoutReason.reauthTimeout")
        case "passcode":
            return L10n.string("pane.security.lockoutReason.passcode")
        default:
            return code
        }
    }

    var appVersionDisplay: String {
        if isAgentProcessAlive, let v = status?.appVersion, !v.isEmpty {
            return v
        }
        return RecognizeMeSettingsStore.currentBundleVersionString(bundle: hostBundle)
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
        guard !isActive else { return }
        isActive = true
        startObserving()
        refreshNow()
    }

    func deactivate() {
        isActive = false
        isRevokingExternalCameraApproval = false
        pendingConfirmation = nil
        stopObserving()
    }

    func startObserving() {
        let dnc = DistributedNotificationCenter.default()
        if statusObserver == nil {
            statusObserver = dnc.addObserver(
                forName: RecognizeMeIPC.statusDidUpdateNotification,
                object: notificationObject,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    self.refreshNow()
                }
            }
        }

        // Observe `settingsDidChangeNotification` directly so edits made in one host
        // (System Settings prefPane or standalone Settings app) reflect immediately in the other,
        // even when the background agent is stopped or the change does not mutate `agent-status.json`.
        if settingsObserver == nil {
            settingsObserver = dnc.addObserver(
                forName: RecognizeMeIPC.settingsDidChangeNotification,
                object: notificationObject,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    if self.completedSettingsWriteGeneration < self.pendingSettingsWriteGeneration {
                        self.deferredRefreshAfterLocalWrite = true
                        return
                    }
                    self.refreshNow()
                }
            }
        }

        // Live state changes arrive immediately via `statusDidUpdateNotification` and
        // `settingsDidChangeNotification`; this low-frequency timer only catches process
        // termination / external vault changes without burning CPU.
        if pollTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    self.refreshNow()
                }
            }
            timer.tolerance = 1.0
            pollTimer = timer
        }
    }

    func stopObserving() {
        let dnc = DistributedNotificationCenter.default()
        if let obs = statusObserver {
            dnc.removeObserver(obs)
            statusObserver = nil
        }
        if let obs = settingsObserver {
            dnc.removeObserver(obs)
            settingsObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil

        refreshTask?.cancel()
        refreshTask = nil
        cameraPermissionTask?.cancel()
        cameraPermissionTask = nil
        isRefreshing = false
        needsFollowUpRefresh = false
        deferredRefreshAfterLocalWrite = false

        for task in followUpTasks {
            task.cancel()
        }
        followUpTasks.removeAll()
        isExportingDiagnostics = false
        updateCheckGeneration &+= 1
        isCheckingForUpdates = false
    }

    /// Coalesced off-main disk refresh that updates `@Observable` properties only while the host
    /// is active and values actually changed (preventing SwiftUI layout passes during ViewBridge teardown).
    func refreshNow() {
        guard isActive else { return }
        if isRefreshing {
            needsFollowUpRefresh = true
            return
        }
        isRefreshing = true
        needsFollowUpRefresh = false

        let writeGenAtStart = pendingSettingsWriteGeneration
        let primaryBundle = hostBundle
        let settingsURL = settingsFileURL
        let statusURL = statusFileURL
        let vaultURL = vaultDirectoryURL

        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let existingManifest = self.antiSpoofModelManifest
            let existingManifestAppPath = self.lastManifestAppPath
            let alive = RecognizeMeSettingsStore.isMainAppRunning()
            let loaded = await Task.detached(priority: .utility) {
                let loadedStatus = RecognizeMeSettingsStore.loadStatusSnapshot(from: statusURL)
                let loadedSettings = RecognizeMeSettingsStore.loadSettings(from: settingsURL)
                let hasAuthoritativeLiveFaces = alive
                    && loadedStatus != nil
                    && (!(loadedStatus?.enrolledFaces.isEmpty ?? true) || loadedStatus?.enrolledUserCount == 0)
                let loadedOfflineVault: VaultOfflineSummary? = hasAuthoritativeLiveFaces
                    ? nil
                    : RecognizeMeSettingsStore.probeOfflineVaultSummary(vaultDirectoryURL: vaultURL)
                let needsManifestLoad = (existingManifest == nil) || (loadedStatus?.appBundlePath != existingManifestAppPath)
                let loadedManifest: AntiSpoofModelManifest? = needsManifestLoad
                    ? AntiSpoofModelManifest.loadFromBundleOrInstalledApp(
                        primaryBundle: primaryBundle,
                        lastReportedAppPath: loadedStatus?.appBundlePath
                    )
                    : existingManifest
                return (
                    settings: loadedSettings,
                    status: loadedStatus,
                    offlineVault: loadedOfflineVault,
                    antiSpoofManifest: loadedManifest,
                    manifestAppPath: loadedStatus?.appBundlePath
                )
            }.value

            guard !Task.isCancelled, self.isActive else {
                self.isRefreshing = false
                self.needsFollowUpRefresh = false
                return
            }

            if self.pendingSettingsWriteGeneration == writeGenAtStart
                && self.completedSettingsWriteGeneration == self.pendingSettingsWriteGeneration {
                if !self.settings.isContentEquivalent(to: loaded.settings) {
                    self.settings = loaded.settings
                }
            } else {
                self.deferredRefreshAfterLocalWrite = true
            }

            var facesInputChanged = false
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
                facesInputChanged = true
            }
            self.updateControlAccess(from: loaded.status)
            if let loadedOffline = loaded.offlineVault, self.offlineVault != loadedOffline {
                self.offlineVault = loadedOffline
                facesInputChanged = true
            }
            self.lastManifestAppPath = loaded.manifestAppPath
            if self.antiSpoofModelManifest != loaded.antiSpoofManifest {
                self.antiSpoofModelManifest = loaded.antiSpoofManifest
            }
            if self.isAgentProcessAlive != alive {
                self.isAgentProcessAlive = alive
                facesInputChanged = true
            }
            if facesInputChanged {
                self.recomputeDerivedFaces()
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

    // MARK: - Settings Mutations (Serialized Off-Main Atomic Writes to `settings.json`)

    private func persistSettings(_ updated: RecognizeMeSettings) {
        pendingSettingsWriteGeneration &+= 1
        let writeGeneration = pendingSettingsWriteGeneration
        let settingsURL = settingsFileURL
        let notifObject = notificationObject
        Self.settingsSaveQueue.async { [weak self] in
            let saved = RecognizeMeSettingsStore.saveSettings(
                updated,
                to: settingsURL,
                notify: true,
                notificationObject: notifObject,
                preserveOnDiskPrereleaseFlag: true
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                if writeGeneration > self.completedSettingsWriteGeneration {
                    self.completedSettingsWriteGeneration = writeGeneration
                }
                if !saved {
                    self.deferredRefreshAfterLocalWrite = true
                }
                if self.completedSettingsWriteGeneration == self.pendingSettingsWriteGeneration
                    && self.deferredRefreshAfterLocalWrite
                    && self.isActive {
                    self.deferredRefreshAfterLocalWrite = false
                    self.refreshNow()
                }
            }
        }
    }

    func setAgentEnabled(_ enabled: Bool) {
        settings.agentEnabled = enabled
        persistSettings(settings)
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
        persistSettings(settings)
    }

    func setUnlockDistance(_ preset: UnlockDistancePreset) {
        guard settings.unlockDistance != preset else { return }
        settings.unlockDistance = preset
        persistSettings(settings)
    }

    func setEdgeLightEnabled(_ enabled: Bool) {
        guard settings.edgeLightEnabled != enabled else { return }
        settings.edgeLightEnabled = enabled
        persistSettings(settings)
    }

    func setLoginItemEnabled(_ enabled: Bool) {
        sendOrLaunchAgentCommand(.setLoginItem, extra: ["enabled": enabled ? "1" : "0"])
    }

    func setMaxFailedAttempts(_ attempts: Int) {
        let clamped = max(1, min(10, attempts))
        guard settings.maxFailedAttempts != clamped else { return }
        settings.maxFailedAttempts = clamped
        persistSettings(settings)
    }

    func setTemplateEvolutionEnabled(_ enabled: Bool) {
        guard settings.templateEvolutionEnabled != enabled else { return }
        settings.templateEvolutionEnabled = enabled
        persistSettings(settings)
    }

    func setIdleTimeout(_ seconds: TimeInterval) {
        let clamped = max(30, min(600, seconds))
        guard settings.idleTimeoutSeconds != clamped else { return }
        settings.idleTimeoutSeconds = clamped
        persistSettings(settings)
    }

    func setReauthTimeout(_ seconds: TimeInterval) {
        let clean: TimeInterval = (seconds.isFinite && seconds > 0) ? max(60, min(86400, seconds)) : 0
        guard settings.reauthTimeoutSeconds != clean else { return }
        settings.reauthTimeoutSeconds = clean
        persistSettings(settings)
    }

    // MARK: - App Window & Vault Actions

    func openSetupWindow() {
        openAppWindowOrCommand(.openSetup, launchArguments: ["--open-setup"])
    }

    /// Always delegates Sparkle update checks to the resident `RecognizeMe.app` process
    /// (neither `RecognizeMe.prefPane` nor `RecognizeMe Settings.app` hosts an updater).
    func checkForUpdates() {
        guard !isPerformingUninstall, !isCheckingForUpdates else { return }
        statusBannerMessage = nil
        isCheckingForUpdates = true
        updateCheckGeneration &+= 1
        let generation = updateCheckGeneration

        guard RecognizeMeSettingsStore.isMainAppRunning() else {
            launchAppForUpdateCheck(generation: generation)
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // Retry briefly on fast `.connectionFailed` (e.g., resident agent just launched and
            // is still binding `agent.sock`), bounded by a total retry budget so a wedged agent
            // fails promptly instead of holding the button disabled across multiple read timeouts.
            let retryDeadline = ContinuousClock.now + .milliseconds(2200)
            retryLoop: for attempt in 0..<6 {
                if attempt > 0 {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard !Task.isCancelled, self.updateCheckGeneration == generation else { return }
                guard RecognizeMeSettingsStore.isMainAppRunning() else {
                    self.launchAppForUpdateCheck(generation: generation)
                    return
                }
                let result = await RecognizeMeIPC.sendCommandAndWaitResult(
                    .checkForUpdates,
                    timeoutSeconds: 2.5
                )
                guard !Task.isCancelled, self.updateCheckGeneration == generation else { return }
                switch result {
                case .ok:
                    self.finishUpdateCheck(generation: generation, banner: nil)
                    return
                case .busy:
                    self.finishUpdateCheck(
                        generation: generation,
                        banner: L10n.string("pane.banner.updateCheckInProgress")
                    )
                    return
                case .serverError, .denied, .replyUnavailable, .resetFailed:
                    self.finishUpdateCheck(
                        generation: generation,
                        banner: L10n.string("pane.banner.updateCheckFailed")
                    )
                    return
                case .connectionFailed:
                    if ContinuousClock.now >= retryDeadline {
                        break retryLoop
                    }
                }
            }

            guard RecognizeMeSettingsStore.isMainAppRunning() else {
                self.launchAppForUpdateCheck(generation: generation)
                return
            }
            self.finishUpdateCheck(
                generation: generation,
                banner: L10n.string("pane.banner.updateCheckFailed")
            )
        }
        trackFollowUpTask(task)
    }

    private func finishUpdateCheck(generation: UInt64, banner: String?) {
        guard updateCheckGeneration == generation else { return }
        isCheckingForUpdates = false
        if isActive {
            statusBannerMessage = banner
        }
    }

    private func launchAppForUpdateCheck(generation: UInt64) {
        guard updateCheckGeneration == generation else { return }
        guard isActive else {
            finishUpdateCheck(generation: generation, banner: nil)
            return
        }
        RecognizeMeSettingsStore.launchMainApp(
            arguments: ["--background", "--check-for-updates"],
            activates: true,
            lastReportedPath: status?.appBundlePath
        ) { [weak self] ok in
            Task { @MainActor [weak self] in
                guard let self, self.updateCheckGeneration == generation else { return }
                if !ok {
                    self.finishUpdateCheck(
                        generation: generation,
                        banner: L10n.string("pane.banner.appNotFound")
                    )
                    return
                }
                self.finishUpdateCheck(generation: generation, banner: nil)
                guard self.isActive else { return }
                let refreshTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled, let self, self.isActive else { return }
                    self.refreshNow()
                }
                self.trackFollowUpTask(refreshTask)
            }
        }
    }

    func exportDiagnosticLogs() {
        guard !isPerformingUninstall, !isExportingDiagnostics else { return }
        statusBannerMessage = nil
        isExportingDiagnostics = true

        func launchExportUI() {
            RecognizeMeSettingsStore.launchMainApp(
                arguments: ["--background", "--export-logs-ui"],
                lastReportedPath: status?.appBundlePath
            ) { [weak self] ok in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isActive && !ok {
                        self.statusBannerMessage = L10n.string("pane.banner.appNotFound")
                    }
                    self.isExportingDiagnostics = false
                }
            }
        }

        if RecognizeMeSettingsStore.isMainAppRunning() {
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                let delivered = await RecognizeMeIPC.sendCommandAndWait(
                    .exportDiagnosticLogs,
                    timeoutSeconds: 2.0
                )
                guard !Task.isCancelled else { return }
                if !delivered && self.isActive {
                    launchExportUI()
                    return
                }
                self.isExportingDiagnostics = false
            }
            trackFollowUpTask(task)
        } else {
            launchExportUI()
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

    func revokeExternalCameraApproval() {
        guard !isRevokingExternalCameraApproval else { return }
        isRevokingExternalCameraApproval = true
        statusBannerMessage = nil
        let task = Task { @MainActor in
            defer { isRevokingExternalCameraApproval = false }
            let result = await sendToResidentAgent(.revokeExternalCameraApproval, timeout: 2)
            guard isActive, !Task.isCancelled else { return }
            if result == .ok {
                refreshNow()
            } else {
                statusBannerMessage = L10n.string("pane.banner.externalCameraApprovalRevokeFailed")
            }
        }
        trackFollowUpTask(task)
    }

    /// A cold launch may need a moment to bind the socket. Only retry failures before delivery.
    private func sendToResidentAgent(
        _ command: RecognizeMeIPC.Command, timeout: TimeInterval
    ) async -> RecognizeMeIPCResult {
        let coldLaunch = !RecognizeMeSettingsStore.isMainAppRunning()
        if coldLaunch {
            let launched = await withCheckedContinuation { continuation in
                RecognizeMeSettingsStore.launchMainApp(arguments: ["--background"], lastReportedPath: status?.appBundlePath) {
                    continuation.resume(returning: $0)
                }
            }
            guard launched else { return .connectionFailed }
        }
        let attempts = coldLaunch ? 15 : 1
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
            guard isActive, !Task.isCancelled else { return .connectionFailed }
            let result = await RecognizeMeIPC.sendCommandAndWaitResult(command, timeoutSeconds: timeout)
            if !result.isRetryableConnectionFailure { return result }
        }
        return .connectionFailed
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

    func clearEscrowSecret() {
        pendingConfirmation = nil
        sendOrLaunchAgentCommand(
            .clearEscrowSecret,
            runningBanner: L10n.string("pane.banner.passwordRemoved")
        )
    }

    func resetLockout() {
        performLockoutReset(using: sendToResidentAgent)
    }

    func performLockoutReset(using send: @escaping @MainActor (RecognizeMeIPC.Command, TimeInterval) async -> RecognizeMeIPCResult) {
        guard !isResettingLockout else { return }
        isResettingLockout = true
        lockoutResetMessage = nil
        Self.logger.notice("reset_attempted host=\(self.hostKind.rawValue, privacy: .public)")
        let task = Task { @MainActor in
            defer { isResettingLockout = false }
            let result = await send(.resetLockout, 90)
            Self.logger.notice("reset_result host=\(self.hostKind.rawValue, privacy: .public) result=\(String(describing: result), privacy: .public)")
            guard isActive, !Task.isCancelled else { return }
            switch result {
            case .ok:
                lockoutResetMessage = L10n.string("pane.banner.lockoutReset")
            case .resetFailed(.password):
                lockoutResetMessage = L10n.string("pane.security.lockoutReason.passcode")
            case .resetFailed(.startup):
                lockoutResetMessage = L10n.string("pane.security.lockoutReason.system")
            case .resetFailed(.keychain):
                lockoutResetMessage = L10n.string("setup.escrow.writeFailed")
            case .resetFailed(.vault):
                lockoutResetMessage = L10n.string("pane.face.vaultUnavailable")
            default:
                lockoutResetMessage = L10n.string("pane.banner.resetUnconfirmed")
            }
            refreshNow()
        }
        trackFollowUpTask(task)
    }

    func retryVaultLoad() {
        guard !isRetryingVault else { return }
        isRetryingVault = true
        let task = Task { @MainActor in
            defer { isRetryingVault = false }
            let result = await sendToResidentAgent(.refreshStatus, timeout: 10)
            guard isActive, !Task.isCancelled else { return }
            if result != .ok { statusBannerMessage = L10n.string("pane.banner.resetUnconfirmed") }
            refreshNow()
        }
        trackFollowUpTask(task)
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

    /// Delegates camera permission handling to `RecognizeMe.app` so `notDetermined` triggers the
    /// native macOS Camera TCC prompt (System Settings > Camera has no `+` or drag-and-drop),
    /// while genuinely `denied` opens System Settings > Privacy & Security > Camera.
    func requestOrOpenCameraPermission() {
        statusBannerMessage = nil
        cameraPermissionTask?.cancel()
        cameraPermissionTask = nil
        let sourceValue = hostKind.rawValue
        if RecognizeMeSettingsStore.isMainAppRunning() {
            cameraPermissionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let delivered = await RecognizeMeIPC.sendCommandAndWait(
                    .requestCameraAccess,
                    extra: [
                        "source": sourceValue,
                        "openSettingsIfDenied": "1",
                    ],
                    timeoutSeconds: 2.0
                )
                guard !Task.isCancelled else { return }
                self.cameraPermissionTask = nil
                guard self.isActive else { return }
                if !delivered {
                    self.openCameraPrivacySettings()
                }
                self.refreshNow()
            }
        } else {
            RecognizeMeSettingsStore.launchMainApp(
                arguments: ["--request-camera-access", "--open-settings-if-denied"],
                lastReportedPath: status?.appBundlePath
            ) { [weak self] ok in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    if !ok {
                        self.openCameraPrivacySettings()
                    }
                    self.refreshNow()
                }
            }
        }
    }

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

    static let projectRepositoryURL = "https://github.com/RyoShiori/RecognizeMe"
    static let projectRepositoryDisplayLabel = "RecognizeMe"
    static let defaultAntiSpoofModelRepositoryURL = "https://huggingface.co/RyoShiori/RecognizeMe-AntiSpoofLiveness"
    static let defaultAntiSpoofModelRepositoryDisplayLabel = "RecognizeMe-AntiSpoofLiveness"
    static let authorProfileURL = "https://github.com/RyoShiori"
    static let authorProfileDisplayLabel = "RyoShiori"

    var antiSpoofModelRepositoryURL: String {
        if let repo = antiSpoofModelManifest?.repository?.trimmingCharacters(in: .whitespacesAndNewlines),
           let validated = Self.validatedHTTPSURL(from: repo) {
            return validated.absoluteString
        }
        return Self.defaultAntiSpoofModelRepositoryURL
    }

    var antiSpoofModelRepositoryDisplayLabel: String {
        if let url = Self.validatedHTTPSURL(from: antiSpoofModelRepositoryURL),
           !url.lastPathComponent.isEmpty,
           url.lastPathComponent != "/" {
            return url.lastPathComponent
        }
        return Self.defaultAntiSpoofModelRepositoryDisplayLabel
    }

    func openProjectRepository() {
        openHTTPSURL(Self.projectRepositoryURL)
    }

    func openAntiSpoofModelRepository() {
        openHTTPSURL(antiSpoofModelRepositoryURL)
    }

    func openAuthorProfile() {
        openHTTPSURL(Self.authorProfileURL)
    }

    func copyLinkToPasteboard(_ rawURL: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(rawURL, forType: .string)
    }

    nonisolated static func validatedHTTPSURL(from raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private func openHTTPSURL(_ raw: String) {
        if let url = Self.validatedHTTPSURL(from: raw) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Strict 5-Step Ordered Uninstall (Single Admin Authorization, Dual-Host Cleanup)

    /// Executes the ordered uninstall sequence cleanly from either settings host:
    ///   1. Stop agent & unregister Login Item (`SMAppService.mainApp`)
    ///   2. Quit both `RecognizeMe Settings.app` and `System Settings` (if open) before deleting
    ///      `/Library/PreferencePanes/RecognizeMe.prefPane` and `/Applications/RecognizeMe Settings.app`
    ///   3. Delete `/Applications/RecognizeMe.app`
    ///   4. Delete all user-scoped copies, encrypted face templates, preferences/caches, and Keychain credentials
    ///   5. `pkgutil --forget` all RecognizeMe receipts (core app, prefPane, settingsApp, legacy)
    /// Requires a single administrator password prompt.
    func executeOrderedUninstall() {
        guard !isPerformingUninstall else { return }
        pendingConfirmation = nil
        isPerformingUninstall = true
        statusBannerMessage = uninstallPreparingBannerText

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

            // Launch a detached self-cleaning bash runner so quitting System Settings or
            // `RecognizeMe Settings.app` in Step 2 never aborts Steps 2-5, and Steps 2-5
            // complete under ONE single admin authorization.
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
        let appURL = RecognizeMeSharedPaths.installedAppURL
        let executableURL = appURL.appendingPathComponent("Contents/MacOS/RecognizeMe")
        guard RecognizeMeSecureFileIO.isNonSymlinkDirectory(at: appURL),
              RecognizeMeSecureFileIO.isNonSymlinkRegularFile(at: executableURL),
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            return
        }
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
                    let deadlineMono = RecognizeMeMonotonicClock.continuousSeconds().map { $0 + timeoutSeconds }
                    while proc.isRunning,
                          let deadline = deadlineMono,
                          let nowMono = RecognizeMeMonotonicClock.continuousSeconds(),
                          nowMono < deadline {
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

    nonisolated static func buildDetachedUninstallScriptContent(
        userName: String = NSUserName(),
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        appSupportDir: String = RecognizeMeSharedPaths.applicationSupportDirectory.path,
        userPrefPane: String = RecognizeMeSharedPaths.userPrefPaneURL.path,
        userSettingsApp: String = RecognizeMeSharedPaths.userSettingsAppURL.path,
        adminPrompt: String = L10n.string("pane.uninstall.adminPrompt"),
        notificationTitle: String = L10n.string("pane.uninstall.notificationTitle"),
        notificationBody: String = L10n.string("pane.uninstall.notificationBody")
    ) throws -> String {
        guard !userName.isEmpty,
              !userName.contains("\n"),
              !userName.contains("\r"),
              !homeDir.contains("\n"),
              !homeDir.contains("\r"),
              homeDir.hasPrefix("/"), homeDir != "/",
              appSupportDir.hasPrefix(homeDir + "/"),
              appSupportDir.hasSuffix("/Library/Application Support/RecognizeMe"),
              userPrefPane.hasPrefix(homeDir + "/"),
              userPrefPane.hasSuffix("/Library/PreferencePanes/RecognizeMe.prefPane"),
              userSettingsApp.hasPrefix(homeDir + "/"),
              userSettingsApp.hasSuffix("/Applications/RecognizeMe Settings.app") else {
            throw NSError(
                domain: "ryo.RecognizeMe.uninstall",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to uninstall with unexpected path layout."]
            )
        }

        let heredocMarker = "EOF_ADMIN_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let qUser = shellSingleQuoteEscape(userName)
        let qHome = shellSingleQuoteEscape(homeDir)
        let qAppSupport = shellSingleQuoteEscape(appSupportDir)
        let qUserPrefPane = shellSingleQuoteEscape(userPrefPane)
        let qUserSettingsApp = shellSingleQuoteEscape(userSettingsApp)
        let qSettingsAppProcess = shellSingleQuoteEscape(RecognizeMeSharedPaths.settingsAppProcessName)
        let qInstalledApp = shellSingleQuoteEscape(RecognizeMeSharedPaths.installedAppURL.path)
        let qInstalledSettingsApp = shellSingleQuoteEscape(RecognizeMeSharedPaths.installedSettingsAppURL.path)
        let qSystemPrefPane = shellSingleQuoteEscape(RecognizeMeSharedPaths.systemPrefPaneURL.path)
        let qAppBundleID = shellSingleQuoteEscape(RecognizeMeSharedPaths.appBundleIdentifier)
        let qSettingsAppBundleID = shellSingleQuoteEscape(RecognizeMeSharedPaths.settingsAppBundleIdentifier)
        let qPrompt = shellSingleQuoteEscape(adminPrompt)
        let qNotifTitle = shellSingleQuoteEscape(notificationTitle)
        let qNotifBody = shellSingleQuoteEscape(notificationBody)
        let pkgReceiptArgs = RecognizeMeSharedPaths.pkgReceiptIdentifiers
            .map { "'\(shellSingleQuoteEscape($0))'" }
            .joined(separator: " ")
        let keychainServiceArgs = RecognizeMeKeychainItemStore.allRecognizeMeServices
            .map { "'\(shellSingleQuoteEscape($0))'" }
            .joined(separator: " ")

        // Single shell payload executed once with administrator privileges (Steps 1-5 strictly in order).
        // All user-derived paths are embedded strictly inside single-quoted literals with zero shell interpolation.
        return """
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
        SETTINGS_APP_PROC='\(qSettingsAppProcess)'

        has_user_proc() {
            local proc_name="$1"
            if [ -n "$TARGET_USER" ]; then
                /usr/bin/pgrep -u "$TARGET_USER" -x "$proc_name" >/dev/null 2>&1
            else
                /usr/bin/pgrep -x "$proc_name" >/dev/null 2>&1
            fi
        }

        signal_user_proc() {
            local sig="$1"
            local proc_name="$2"
            if [ -n "$TARGET_USER" ]; then
                /usr/bin/pkill "$sig" -u "$TARGET_USER" -x "$proc_name" >/dev/null 2>&1 || true
            else
                /usr/bin/pkill "$sig" -x "$proc_name" >/dev/null 2>&1 || true
            fi
        }

        # Step 1 (belt-and-suspenders): ensure current user's RecognizeMe agent is completely stopped.
        if has_user_proc "RecognizeMe"; then
            signal_user_proc "-TERM" "RecognizeMe"
            for _ in 1 2 3 4 5 6 7 8; do
                has_user_proc "RecognizeMe" || break
                /bin/sleep 0.2
            done
            signal_user_proc "-KILL" "RecognizeMe"
        fi

        # Step 2a: Quit RecognizeMe Settings.app BEFORE removing bundles so the active host exits cleanly.
        if has_user_proc "$SETTINGS_APP_PROC"; then
            signal_user_proc "-TERM" "$SETTINGS_APP_PROC"
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                has_user_proc "$SETTINGS_APP_PROC" || break
                /bin/sleep 0.25
            done
            if has_user_proc "$SETTINGS_APP_PROC"; then
                signal_user_proc "-KILL" "$SETTINGS_APP_PROC"
            fi
        fi

        # Step 2b: Quit System Settings (only if currently open) and flush legacy prefPane loaders
        # BEFORE removing RecognizeMe.prefPane so the active pane is never pulled out mid-render.
        if has_user_proc "System Settings"; then
            /usr/bin/osascript -e 'tell application "System Settings" to quit' >/dev/null 2>&1 || true
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                has_user_proc "System Settings" || break
                /bin/sleep 0.25
            done
            if has_user_proc "System Settings"; then
                signal_user_proc "-KILL" "System Settings"
            fi
        fi
        for LOADER in "legacyLoader-arm64" "legacyLoader-x86_64" "LegacySettingsExtension"; do
            if has_user_proc "$LOADER"; then
                signal_user_proc "-KILL" "$LOADER"
            fi
        done

        # Single administrator authorization block strictly restricted to root-owned system paths
        # (NEVER traverses or deletes paths inside unprivileged `$HOME`, eliminating symlink TOCTOU / CWE-59).
        read -r -d '' ADMIN_CMD <<'\(heredocMarker)' || true
        set -u
        TARGET_USER='\(qUser)'
        SETTINGS_APP_PROC='\(qSettingsAppProcess)'

        # 1. Final check: no RecognizeMe agent or standalone settings host alive
        if [ -n "$TARGET_USER" ]; then
            /usr/bin/pkill -KILL -u "$TARGET_USER" -x RecognizeMe >/dev/null 2>&1 || true
            /usr/bin/pkill -KILL -u "$TARGET_USER" -x "$SETTINGS_APP_PROC" >/dev/null 2>&1 || true
        else
            /usr/bin/pkill -KILL -x RecognizeMe >/dev/null 2>&1 || true
            /usr/bin/pkill -KILL -x "$SETTINGS_APP_PROC" >/dev/null 2>&1 || true
        fi

        # 2. Remove system-wide prefPane, standalone Settings app, and core RecognizeMe.app
        /bin/rm -rf '\(qSystemPrefPane)'
        /bin/rm -rf '\(qInstalledSettingsApp)'
        /bin/rm -rf '\(qInstalledApp)'

        # 3. Forget all installer package receipts
        for PKG_ID in \(pkgReceiptArgs); do
            /usr/sbin/pkgutil --forget "$PKG_ID" >/dev/null 2>&1 || true
        done
        \(heredocMarker)

        export RM_UNINSTALL_CMD="$ADMIN_CMD"
        if /usr/bin/osascript -e 'do shell script (system attribute "RM_UNINSTALL_CMD") with prompt (system attribute "RM_UNINSTALL_PROMPT") with administrator privileges' >/dev/null 2>&1; then
            # Step 4: Clean user-scoped `$HOME` files & Keychain items strictly as the unprivileged user.
            TARGET_HOME='\(qHome)'
            APP_SUPPORT_DIR='\(qAppSupport)'
            USER_PREFPANE='\(qUserPrefPane)'
            USER_SETTINGS_APP='\(qUserSettingsApp)'

            for USER_BUNDLE in "$USER_PREFPANE" "$USER_SETTINGS_APP"; do
                if [ -n "$USER_BUNDLE" ] && [ "$USER_BUNDLE" != "/" ]; then
                    if [ -L "$USER_BUNDLE" ]; then
                        /bin/rm -f "$USER_BUNDLE"
                    elif [ -e "$USER_BUNDLE" ]; then
                        /bin/rm -rf "$USER_BUNDLE"
                    fi
                fi
            done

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
                /bin/rm -fP "$TARGET_HOME/Library/Preferences/\(qAppBundleID).plist" >/dev/null 2>&1 || true
                /bin/rm -fP "$TARGET_HOME/Library/Preferences/\(qSettingsAppBundleID).plist" >/dev/null 2>&1 || true
            fi

            if [ -n "$TARGET_HOME" ] && [ "$TARGET_HOME" != "/" ]; then
                for CACHE_REL in \
                    "Library/Caches/\(qAppBundleID)" \
                    "Library/HTTPStorages/\(qAppBundleID)" \
                    "Library/Saved Application State/\(qAppBundleID).savedState" \
                    "Library/Caches/\(qSettingsAppBundleID)" \
                    "Library/HTTPStorages/\(qSettingsAppBundleID)" \
                    "Library/Saved Application State/\(qSettingsAppBundleID).savedState"; do
                    CACHE_PATH="$TARGET_HOME/$CACHE_REL"
                    if [ -L "$CACHE_PATH" ]; then
                        /bin/rm -f "$CACHE_PATH" >/dev/null 2>&1 || true
                    elif [ -d "$CACHE_PATH" ]; then
                        /bin/rm -rf "$CACHE_PATH" >/dev/null 2>&1 || true
                    fi
                done
            fi

            for SVC in \(keychainServiceArgs); do
                for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
                    /usr/bin/security delete-generic-password -s "$SVC" >/dev/null 2>&1 || break
                done
            done

            /usr/bin/osascript -e 'display notification (system attribute "RM_UNINSTALL_NOTIF_BODY") with title (system attribute "RM_UNINSTALL_NOTIF_TITLE")' >/dev/null 2>&1 || true
        fi
        """
    }

    nonisolated static func writeDetachedUninstallScript(
        in directoryURL: URL = FileManager.default.temporaryDirectory,
        scriptContent: String? = nil
    ) throws -> URL {
        let finalScript = try scriptContent ?? buildDetachedUninstallScriptContent()
        let scriptURL = directoryURL.appendingPathComponent("recognizeme-uninstall-\(UUID().uuidString).sh")
        try RecognizeMeSecureFileIO.writePrivateExecutableScript(finalScript, to: scriptURL)
        return scriptURL
    }

    private nonisolated static func shellSingleQuoteEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "'", with: "'\\''")
    }
}
