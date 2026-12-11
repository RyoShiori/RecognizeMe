// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMeApp.swift
//  RecognizeMe
//
//  Resident `LSUIElement` lock-screen unlock agent:
//    - Window discipline: only one window opens inside `RecognizeMe.app` — the Setup & Enrollment
//      window (`FirstLaunchSetupWindowView`: first-launch onboarding -> `ContentView` enrollment flow).
//    - All settings (agent enable/disable, enrollment & template evolution controls, failure limits,
//      uninstall) live in the shared settings UI hosted by `RecognizeMe.prefPane` (System Settings)
//      and/or the optional standalone `/Applications/RecognizeMe Settings.app`.
//    - Upgrade finalization: detects version changes via `settings.lastSeenAppVersion`, re-registers
//      `SMAppService.mainApp` once, and cleanly syncs the running agent.
//

import AppKit
import CoreServices
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - CLI Options & Camera Permission Dispatch Types

private nonisolated enum CameraPermissionRequestSource: String, Sendable {
    case prefPane
    case settingsApp
    case cli
    case launchArg = "launch_arg"
    case onboarding
    case ipc

    init(untrusted raw: String?) {
        self = raw.flatMap(Self.init(rawValue:)) ?? .ipc
    }
}

private nonisolated enum CameraPermissionDeniedAction: Sendable {
    case openSystemSettings
    case openSetupWindow
}

private nonisolated struct AgentLaunchOptions: Sendable {
    var backgroundOnly: Bool = false
    var openSetupOnLaunch: Bool = false
    var requestCameraAccessOnLaunch: Bool = false
    var openSettingsIfCameraDeniedOnLaunch: Bool = false
    /// Internal handoff flag bounding CLI -> LaunchServices delegation depth strictly to 1.
    var delegatedFromCLI: Bool = false

    var cameraDeniedAction: CameraPermissionDeniedAction {
        openSettingsIfCameraDeniedOnLaunch ? .openSystemSettings : .openSetupWindow
    }
    var openPasscodeSetupOnLaunch: Bool = false
    var openEnrollmentOnLaunch: Bool = false
    var openAddAlternateOnLaunch: Bool = false
    var checkForUpdatesOnLaunch: Bool = false
    var exportLogsUIOnLaunch: Bool = false
    var exportLogsCLIOnly: Bool = false
    var exportLogsOutputPath: String? = nil
    var reenrollUserIDOnLaunch: UUID? = nil
    var reenrollRoleOnLaunch: EnrolledFaceRole? = nil
    var auditSpacesOnly: Bool = false
    var printStatusOnly: Bool = false
    var prepareUninstallOnly: Bool = false
    #if DEBUG
    var step0ProbeMode: Bool = false
    #endif
    var spaceLevel: Int32 = LockScreenSpaceManager.defaultAbsoluteLevel
    var badgeText: String? = nil
    var maxFailedAttemptsOverride: Int? = nil
    var attemptTimeoutOverride: TimeInterval? = nil
    var reauthTimeoutOverride: TimeInterval? = nil
    var muteAudio: Bool? = nil

    static func parse(_ args: [String], env: [String: String] = ProcessInfo.processInfo.environment) -> AgentLaunchOptions {
        var opts = AgentLaunchOptions()
        #if DEBUG
        if let rawLevel = env["RECOGNIZEME_SPACE_LEVEL"], let parsed = Int32(rawLevel) {
            opts.spaceLevel = parsed
        }
        if let rawBadge = env["RECOGNIZEME_BADGE"], !rawBadge.isEmpty {
            opts.badgeText = rawBadge
        }
        if env["RECOGNIZEME_PAGE"] != nil || env["RECOGNIZEME_DEMO_SCENARIO"] != nil {
            opts.openEnrollmentOnLaunch = true
        }
        #endif

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--background", "--agent-only":
                opts.backgroundOnly = true
            case "--open-setup":
                opts.openSetupOnLaunch = true
            case "--request-camera-access":
                opts.requestCameraAccessOnLaunch = true
            case "--open-settings-if-denied":
                opts.openSettingsIfCameraDeniedOnLaunch = true
            case "--delegated-from-cli":
                opts.delegatedFromCLI = true
            case "--open-passcode-setup":
                opts.openPasscodeSetupOnLaunch = true
            case "--open-enrollment":
                opts.openEnrollmentOnLaunch = true
            case "--open-add-alternate":
                opts.openAddAlternateOnLaunch = true
            case "--check-for-updates":
                opts.checkForUpdatesOnLaunch = true
            case "--export-logs-ui":
                opts.exportLogsUIOnLaunch = true
            case "--export-logs":
                opts.exportLogsCLIOnly = true
                if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
                    opts.exportLogsOutputPath = args[i + 1]
                    i += 1
                }
            case "--output":
                if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
                    opts.exportLogsOutputPath = args[i + 1]
                    i += 1
                }
            case "--open-reenroll-face":
                if i + 1 < args.count, let uid = UUID(uuidString: args[i + 1]) {
                    opts.reenrollUserIDOnLaunch = uid
                    i += 1
                }
            case "--face-role":
                if i + 1 < args.count, let role = EnrolledFaceRole(rawValue: args[i + 1]) {
                    opts.reenrollRoleOnLaunch = role
                    i += 1
                }
            case "--audit-spaces":
                opts.auditSpacesOnly = true
            case "--status":
                opts.printStatusOnly = true
            case "--prepare-uninstall":
                opts.prepareUninstallOnly = true
                opts.backgroundOnly = true
            #if DEBUG
            case "--step0-probe":
                opts.step0ProbeMode = true
                opts.backgroundOnly = true
            case "--space-level":
                if i + 1 < args.count, let val = Int32(args[i + 1]) {
                    opts.spaceLevel = val
                    i += 1
                }
            case "--badge":
                if i + 1 < args.count {
                    opts.badgeText = args[i + 1]
                    i += 1
                }
            case "--max-failures":
                if i + 1 < args.count, let val = Int(args[i + 1]), val >= 1 {
                    opts.maxFailedAttemptsOverride = val
                    i += 1
                }
            case "--attempt-timeout":
                if i + 1 < args.count, let val = TimeInterval(args[i + 1]), val > 0.5 {
                    opts.attemptTimeoutOverride = val
                    i += 1
                }
            case "--reauth-timeout":
                if i + 1 < args.count, let val = TimeInterval(args[i + 1]), val.isFinite, val >= 0 {
                    opts.reauthTimeoutOverride = val
                    i += 1
                }
            case "--mute":
                opts.muteAudio = true
            #endif
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

// MARK: - SwiftUI Entry Point (Delegate-Driven Resident LSUIElement Agent)

@main
struct RecognizeMeApp: App {
    @NSApplicationDelegateAdaptor(RecognizeMeAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

// MARK: - Resident Agent App Delegate

@MainActor
final class RecognizeMeAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let options = AgentLaunchOptions.parse(CommandLine.arguments)
    private var pipelineRuntime: RecognitionPipelineRuntime?
    private var agent: LockScreenUnlockAgent?
    #if DEBUG
    private var step0Controller: LockScreenIslandController?
    #endif
    private var captureCoordinator: CaptureCoordinator?
    private var sparkleUpdater: SparkleUpdateController?

    /// The ONLY window `RecognizeMe.app` ever opens (first-launch setup + enrollment flow).
    private var setupWindow: NSWindow?
    private let setupWindowState = SetupWindowState()
    private var shakeTask: Task<Void, Never>?
    private var shakeBaseOrigin: NSPoint?

    private let commandServer = RecognizeMeCommandServer()
    private var distributedObservers: [NSObjectProtocol] = []
    private var activeExportSavePanel: NSSavePanel?
    private var isDiagnosticExportRunning: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Accessory (no Dock icon) policy even if launched directly via executable binary.
        NSApp.setActivationPolicy(.accessory)
        installMinimalMainMenu()

        if options.auditSpacesOnly {
            runSpaceAuditCLIAndExit()
            return
        }

        if options.printStatusOnly {
            runStatusCLIAndExit()
            return
        }

        if options.exportLogsCLIOnly {
            runExportLogsCLIAndExit(outputPath: options.exportLogsOutputPath)
            return
        }

        if options.prepareUninstallOnly {
            runPrepareUninstallCLIAndExit()
            return
        }

        // When `--request-camera-access` is invoked directly from a shell/Terminal, delegate once to
        // the LaunchServices-owned app bundle (via IPC or `NSWorkspace.openApplication`) so macOS TCC
        // attributes the Camera prompt to `ryo.RecognizeMe` instead of Terminal. `--delegated-from-cli`
        // bounds delegation depth strictly to 1, preventing recursion on exotic launch environments.
        if options.requestCameraAccessOnLaunch && !options.delegatedFromCLI && Self.isDirectCLILaunch() {
            runRequestCameraAccessCLIAndExit()
            return
        }

        #if DEBUG
        if options.step0ProbeMode {
            terminateCompetingInstances()
            startStep0ProbeMode()
            return
        }
        #endif

        // Guarantee strictly one active lock-screen unlock agent so two builds never race.
        terminateCompetingInstances()

        // Load shared settings persisted by `RecognizeMe.prefPane`.
        let persistedSettings = RecognizeMeSettingsStore.loadSettings()
        let runtime = RecognitionPipelineRuntime()
        let agentConfig = LockScreenUnlockAgentConfiguration(
            spaceAbsoluteLevel: options.spaceLevel,
            diagnosticBadgeText: options.badgeText,
            muteAudio: options.muteAudio,
            maxFailedAttempts: options.maxFailedAttemptsOverride ?? persistedSettings.maxFailedAttempts,
            attemptTimeoutSeconds: options.attemptTimeoutOverride ?? persistedSettings.idleTimeoutSeconds,
            reauthTimeoutSeconds: options.reauthTimeoutOverride ?? persistedSettings.reauthTimeoutSeconds
        )
        let unlockAgent = LockScreenUnlockAgent(
            configuration: agentConfig,
            initialSettings: persistedSettings,
            preserveConfigurationLimits: true,
            pipelineRuntime: runtime
        )
        self.pipelineRuntime = runtime
        self.agent = unlockAgent

        unlockAgent.start()
        installDistributedIPCObservers()

        // Start Sparkle 2 automatic updater (launch check + 24-hour background schedule, silent download).
        let updater = SparkleUpdateController(
            isScreenLockedProvider: { [weak unlockAgent] in
                unlockAgent?.isScreenLocked ?? LockScreenSessionMonitor.queryCGSessionIsLocked()
            },
            onAuditEvent: { [weak unlockAgent] event, detail in
                unlockAgent?.recordExternalAuditEvent(event: event, detail: detail)
            }
        )
        self.sparkleUpdater = updater
        unlockAgent.onScreenUnlocked = { [weak updater] in
            updater?.handleScreenUnlocked()
        }
        updater.start(performInitialBackgroundCheck: !options.checkForUpdatesOnLaunch)

        let launchedFromSparkleRelaunch = SparkleUpdateController.consumeFreshSparkleRelaunchMarker()
        let launchedAsLoginItem = Self.wasLaunchedAsLoginItem()
        let hasExplicitLaunchAction = options.checkForUpdatesOnLaunch
            || options.exportLogsUIOnLaunch
            || options.reenrollUserIDOnLaunch != nil
            || options.openAddAlternateOnLaunch
            || options.openEnrollmentOnLaunch
            || options.openPasscodeSetupOnLaunch
            || options.openSetupOnLaunch
            || options.requestCameraAccessOnLaunch

        if options.checkForUpdatesOnLaunch {
            _ = updater.checkForUpdatesFromUser()
        } else if options.exportLogsUIOnLaunch {
            // Defer save-panel presentation until initial policy & readiness refresh completes
            // so `agent-status.json` is never overwritten with an uninitialized cold-start snapshot.
            Task { @MainActor [weak self] in
                guard let self, let agent = self.agent else { return }
                await agent.waitForPolicyReady()
                await agent.refreshReadinessState()
                self.presentDiagnosticExportSavePanel()
            }
        } else if let reenrollUID = options.reenrollUserIDOnLaunch {
            let role = options.reenrollRoleOnLaunch ?? .primary
            openTargetedEnrollmentWindow(target: .replace(userID: reenrollUID, role: role))
        } else if options.openAddAlternateOnLaunch {
            openAddAlternateFaceWindow()
        } else if options.openEnrollmentOnLaunch {
            openTargetedEnrollmentWindow(target: nil)
        } else if options.openPasscodeSetupOnLaunch {
            openSetupWindow(stage: .passcodePrompt(standalone: true))
        } else if options.openSetupOnLaunch {
            openSetupWindowForCurrentReadiness()
        } else if options.requestCameraAccessOnLaunch {
            handleRequestCameraAccess(
                source: .launchArg,
                deniedAction: options.cameraDeniedAction
            )
        }

        // One-shot install/upgrade finalization runs after `refreshReadinessState()` populates
        // `loginItemState` via `SMAppService.mainApp.status`, then handles default interactive launch routing.
        Task { @MainActor [weak self] in
            guard let self, let agent = self.agent else { return }
            await agent.waitForPolicyReady()
            await agent.refreshReadinessState()
            await self.performVersionFinalizationIfNeeded(agent: agent)
            if !hasExplicitLaunchAction && !self.options.backgroundOnly && !launchedAsLoginItem {
                if self.isInitialSetupComplete(agent: agent) {
                    // Already configured -> keep Sparkle upgrade relaunches quiet (postinstall already
                    // reopens whichever settings host was open before the update); otherwise open the installed settings host.
                    if !launchedFromSparkleRelaunch, !RecognizeMeSettingsStore.openPreferredSettingsHost() {
                        self.openSetupWindow(stage: .enrollment)
                    }
                } else {
                    self.openSetupWindow(stage: self.nextIncompleteOnboardingStage(for: agent))
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Resident LSUIElement agent MUST stay alive after closing the Setup/Enrollment window.
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag {
            setupWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return true
        }
        guard let agent else { return true }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await agent.refreshReadinessState()
            if self.isInitialSetupComplete(agent: agent) {
                if !RecognizeMeSettingsStore.openPreferredSettingsHost() {
                    self.openSetupWindow(stage: .enrollment)
                }
            } else {
                self.openSetupWindow(stage: self.nextIncompleteOnboardingStage(for: agent))
            }
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        sparkleUpdater?.stop()
        commandServer.stop()
        removeDistributedIPCObservers()
        captureCoordinator?.shutdown(reason: "app_terminated")
        #if DEBUG
        step0Controller?.stop()
        #endif
        agent?.stop()
    }

    /// Installs a minimal invisible menu bar for this `.accessory` app so standard macOS keyboard
    /// shortcuts (`⌘W` to close the Setup/Enrollment window and `⌘C`/`⌘V`/`⌘A` in password fields)
    /// always work without exposing `⌘Q` (preventing accidental termination of the resident agent).
    private func installMinimalMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = NSMenu(title: "RecognizeMe")
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - One-Shot Install / Upgrade Version Finalization

    private func performVersionFinalizationIfNeeded(agent: LockScreenUnlockAgent) async {
        let currentVersion = RecognizeMeSettingsStore.currentBundleVersionString()
        var settings = agent.currentSettings
        guard settings.lastSeenAppVersion != currentVersion else { return }

        let isUpgrade = (settings.lastSeenAppVersion != nil)
        // Fresh PKG install or PKG upgrade -> register/re-register Login Item cleanly via `SMAppService.mainApp`.
        if agent.permissions.loginItemState == .notRegistered || isUpgrade {
            agent.permissions.setLoginItemEnabled(true)
        }
        settings.lastSeenAppVersion = currentVersion
        let settingsToSave = settings
        _ = await Task.detached(priority: .utility) {
            RecognizeMeSettingsStore.saveSettings(
                settingsToSave,
                notify: false,
                preserveOnDiskPrereleaseFlag: true
            )
        }.value
        agent.recordFinalizedAppVersion(currentVersion)
        await agent.refreshReadinessState()
    }

    private func isInitialSetupComplete(agent: LockScreenUnlockAgent) -> Bool {
        agent.permissions.cameraState.isGranted
            && agent.permissions.controlAccess.permitsLockScreenControl
            && agent.enrolledUserCount > 0
            && agent.hasEscrowedSecret
    }

    // MARK: - Cross-Process IPC (Authenticated Unix Socket + Settings Reload Notice)

    private func installDistributedIPCObservers() {
        let dnc = DistributedNotificationCenter.default()

        let settingsObs = dnc.addObserver(
            forName: RecognizeMeIPC.settingsDidChangeNotification,
            object: RecognizeMeSharedPaths.appBundleIdentifier,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let agent = self.agent else { return }
                Task { await agent.reloadAndApplySettings() }
            }
        }

        distributedObservers = [settingsObs]

        _ = commandServer.startWithReply { [weak self] envelope in
            guard let self else { return .err }
            return await self.handleAuthenticatedIPCEnvelope(envelope)
        }
    }

    private func removeDistributedIPCObservers() {
        let dnc = DistributedNotificationCenter.default()
        for obs in distributedObservers {
            dnc.removeObserver(obs)
        }
        distributedObservers.removeAll()
    }

    private func handleAuthenticatedIPCEnvelope(_ envelope: RecognizeMeIPCEnvelope) async -> RecognizeMeIPCServerReply {
        let raw = envelope.command
        let enabledFlag = envelope.extra["enabled"] == "1"
        let rawUserID = envelope.extra["userID"]
        let rawRole = envelope.extra["role"]
        let source = CameraPermissionRequestSource(untrusted: envelope.extra["source"])
        let deniedAction: CameraPermissionDeniedAction = (envelope.extra["openSettingsIfDenied"] == "1")
            ? .openSystemSettings
            : .openSetupWindow
        return await handleIPCCommand(
            raw,
            enabledFlag: enabledFlag,
            rawUserID: rawUserID,
            rawRole: rawRole,
            source: source,
            deniedAction: deniedAction
        )
    }

    private func handleIPCCommand(
        _ raw: String,
        enabledFlag: Bool,
        rawUserID: String? = nil,
        rawRole: String? = nil,
        source: CameraPermissionRequestSource = .ipc,
        deniedAction: CameraPermissionDeniedAction = .openSetupWindow
    ) async -> RecognizeMeIPCServerReply {
        // A settings host left open across an upgrade still receives the same password challenge.
        let command = raw == "resetLockout" ? .resetLockout : RecognizeMeIPC.Command(rawValue: raw)
        guard let cmd = command, let agent else { return .err }
        switch cmd {
        case .openSetup:
            openSetupWindowForCurrentReadiness()

        case .requestCameraAccess:
            handleRequestCameraAccess(
                source: source,
                deniedAction: deniedAction
            )

        case .openPasscodeSetup:
            openSetupWindow(stage: .passcodePrompt(standalone: true))

        case .openReenroll:
            if let rawUserID, let uid = UUID(uuidString: rawUserID) {
                let role = rawRole.flatMap(EnrolledFaceRole.init(rawValue:)) ?? .primary
                openTargetedEnrollmentWindow(target: .replace(userID: uid, role: role))
            } else {
                openTargetedEnrollmentWindow(target: nil)
            }

        case .openAddAlternateFace:
            openAddAlternateFaceWindow()

        case .deleteTemplate:
            if let rawUserID, let uid = UUID(uuidString: rawUserID) {
                Task { await agent.removeEnrolledTemplate(userID: uid) }
            }

        case .revokeExternalCameraApproval:
            return await agent.revokeExternalCameraApproval() ? .ok : .err

        case .rollbackEvolution:
            if let rawUserID, let uid = UUID(uuidString: rawUserID) {
                Task { await agent.rollbackEvolvedTemplateToOriginal(userID: uid) }
            } else {
                Task { await agent.rollbackAllEvolvedTemplatesToOriginal() }
            }

        case .clearEscrowSecret:
            Task { await agent.clearEscrowedPasscode() }

        case .resetLockout:
            return await agent.resetLockout()

        case .setLoginItem:
            agent.permissions.setLoginItemEnabled(enabledFlag)
            Task { await agent.refreshReadinessState() }

        case .refreshStatus:
            await agent.refreshReadinessState(forcePublish: true, retryUnavailable: true)

        case .checkForUpdates:
            guard let updater = sparkleUpdater else { return .err }
            switch updater.checkForUpdatesFromUser() {
            case .dispatched:
                return .ok
            case .queuedDuringActiveSession:
                return .busy
            case .deferredWhileLocked, .failed:
                return .err
            }

        case .exportDiagnosticLogs:
            presentDiagnosticExportSavePanel()

        case .prepareUninstall:
            setupWindow?.close()
            await agent.prepareForUninstall()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.commandServer.stop()
                NSApp.terminate(nil)
            }
        }
        return .ok
    }

    #if DEBUG
    // MARK: - Space-Level Probe Mode (`--step0-probe --space-level 400|0`)

    private func startStep0ProbeMode() {
        let badge = options.badgeText ?? "SPACE=\(options.spaceLevel)"
        let config = LockScreenIslandConfiguration(
            spaceAbsoluteLevel: options.spaceLevel,
            attachToCGSSpace: true,
            followSystemLockState: true,
            muteAudio: options.muteAudio,
            diagnosticBadgeText: badge
        )
        let ctrl = LockScreenIslandController(configuration: config)
        ctrl.onSystemLockStateChanged = { [weak ctrl] snapshot in
            print("[Step0Probe] locked=\(snapshot.isSessionLocked) uiShown=\(snapshot.isLockUIShown) spaceLevel=\(config.spaceAbsoluteLevel)")
            fflush(stdout)
            if snapshot.shouldPresentLockIsland {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                    ctrl?.transition(to: .authenticating)
                }
            }
        }
        ctrl.start()
        self.step0Controller = ctrl

        if let audit = ctrl.lastSpaceAudit {
            print("[Step0Probe] Ready PID=\(getpid()) space=\(audit.activeSpaceID.map(String.init) ?? "nil") level=\(options.spaceLevel) staleReclaimed=\(audit.reclaimedLiveSpaceIDs)")
            fflush(stdout)
        }
    }
    #endif

    // MARK: - Single Window Management (Setup & Enrollment ONLY — Zero In-App Settings Window)

    private func ensureCaptureCoordinator() -> CaptureCoordinator? {
        if let existing = captureCoordinator {
            return existing
        }
        guard let runtime = pipelineRuntime else { return nil }
        let coordinator = CaptureCoordinator(
            initialStep: .tutorial(ContentView.resolveInitialTutorialPage()),
            language: ContentView.resolveEnvironmentLanguage(),
            pipelineRuntime: runtime,
            onStatusRefreshNeeded: { [weak self] in
                guard let agent = self?.agent else { return }
                Task { await agent.refreshReadinessState(forcePublish: true) }
            }
        )
        self.captureCoordinator = coordinator
        return coordinator
    }

    private func nextIncompleteOnboardingStage(for agent: LockScreenUnlockAgent) -> SetupWindowStage {
        if !(agent.permissions.cameraState.isGranted && agent.permissions.controlAccess.permitsLockScreenControl) {
            return .permissions
        }
        if !agent.hasEscrowedSecret {
            return .passcodePrompt(standalone: false)
        }
        return .enrollment
    }

    private func openSetupWindowForCurrentReadiness() {
        guard let agent else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await agent.refreshReadinessState()
            let target: FaceEnrollmentTarget
            if let primary = agent.primaryTemplateEvolutionStatus {
                target = .replace(userID: primary.userID, role: .primary)
            } else {
                target = .newPrimary
            }
            self.ensureCaptureCoordinator()?.prepareEnrollment(target: target)
            self.openSetupWindow(stage: self.nextIncompleteOnboardingStage(for: agent))
        }
    }

    private func openAddAlternateFaceWindow() {
        guard let agent else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await agent.refreshReadinessState()
            let target: FaceEnrollmentTarget
            if agent.enrolledUserCount == 0 {
                target = .newPrimary
            } else if let existingAlt = agent.alternateTemplateEvolutionStatus {
                target = .replace(userID: existingAlt.userID, role: .alternate)
            } else {
                target = .newAlternate
            }
            self.ensureCaptureCoordinator()?.prepareEnrollment(target: target)
            self.openSetupWindow(stage: self.nextIncompleteOnboardingStage(for: agent))
        }
    }

    /// Opens the enrollment flow for a specific face slot (safe in-place replacement on success;
    /// existing templates remain untouched if the user cancels or fails enrollment).
    private func openTargetedEnrollmentWindow(target explicitTarget: FaceEnrollmentTarget?) {
        guard let agent else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await agent.refreshReadinessState()
            let resolvedTarget: FaceEnrollmentTarget
            if let explicitTarget {
                // If replacing a UUID that still exists, keep it; otherwise fall back cleanly by role.
                if let replacingID = explicitTarget.replacingUserID,
                   let match = agent.templateEvolutionStatuses.first(where: { $0.userID == replacingID }) {
                    resolvedTarget = .replace(userID: match.userID, role: match.faceRole)
                } else if explicitTarget.role == .alternate {
                    if let existingAlt = agent.alternateTemplateEvolutionStatus {
                        resolvedTarget = .replace(userID: existingAlt.userID, role: .alternate)
                    } else {
                        resolvedTarget = agent.enrolledUserCount == 0 ? .newPrimary : .newAlternate
                    }
                } else if let existingPrimary = agent.primaryTemplateEvolutionStatus {
                    resolvedTarget = .replace(userID: existingPrimary.userID, role: .primary)
                } else {
                    resolvedTarget = .newPrimary
                }
            } else if let existingPrimary = agent.primaryTemplateEvolutionStatus {
                resolvedTarget = .replace(userID: existingPrimary.userID, role: .primary)
            } else {
                resolvedTarget = .newPrimary
            }
            self.ensureCaptureCoordinator()?.prepareEnrollment(target: resolvedTarget)
            self.openSetupWindow(stage: .enrollment)
        }
    }

    private func openSetupWindow(stage: SetupWindowStage) {
        guard let agent else { return }
        if agent.readinessState == .lockedOut(reason: .system) || agent.vaultLoadFailure != nil,
           RecognizeMeSettingsStore.openPreferredSettingsHost() {
            return
        }
        guard let coordinator = ensureCaptureCoordinator() else { return }
        if case .enrollment = stage {
            coordinator.returnToTutorial(.welcome)
        }
        setupWindowState.stage = stage
        setupWindowState.sessionNonce &+= 1

        if let existing = setupWindow {
            let wasVisible = existing.isVisible
            updateSetupWindowLayout(
                contentSize: stage.defaultContentSize,
                animated: wasVisible
            )
            if !wasVisible {
                existing.center()
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await agent.refreshReadinessState() }
            return
        }

        let root = FirstLaunchSetupWindowView(
            setupState: setupWindowState,
            agent: agent,
            coordinator: coordinator,
            onPreferredWindowSizeChange: { [weak self] contentSize, animated in
                self?.updateSetupWindowLayout(
                    contentSize: contentSize,
                    animated: animated
                )
            },
            onShakeWindow: { [weak self] in
                self?.shakeSetupWindow()
            },
            onCloseWindow: { [weak self] in
                self?.setupWindow?.close()
            }
        )
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: stage.defaultContentSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.string("window.setup.title")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self

        // Assign `setupWindow` BEFORE installing `contentViewController` so initial SwiftUI
        // `onGeometryChange` measurements are never dropped.
        self.setupWindow = window
        window.contentViewController = hosting
        window.setContentSize(stage.defaultContentSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateSetupWindowLayout(
        contentSize: NSSize,
        animated: Bool
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.setupWindow else { return }

            let targetFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
            let currentFrame = window.frame
            if abs(currentFrame.width - targetFrameSize.width) < 0.5 &&
                abs(currentFrame.height - targetFrameSize.height) < 0.5 {
                return
            }

            // Keep window centered around its current midpoint while smoothly morphing between stages.
            self.shakeTask?.cancel()
            self.shakeTask = nil
            self.shakeBaseOrigin = nil
            let newOrigin = NSPoint(
                x: round(currentFrame.midX - targetFrameSize.width * 0.5),
                y: round(currentFrame.midY - targetFrameSize.height * 0.5)
            )
            let targetFrame = NSRect(origin: newOrigin, size: targetFrameSize)
            window.setFrame(targetFrame, display: true, animate: animated && window.isVisible)
        }
    }

    /// Classic macOS authentication horizontal window shake on incorrect password.
    private func shakeSetupWindow() {
        guard let window = setupWindow, window.isVisible else { return }
        shakeTask?.cancel()
        let baseOrigin = shakeBaseOrigin ?? window.frame.origin
        shakeBaseOrigin = baseOrigin
        let totalSteps = 20
        let amplitude: CGFloat = 10.0

        shakeTask = Task { @MainActor [weak self, weak window] in
            defer {
                if let window, window.isVisible {
                    window.setFrameOrigin(baseOrigin)
                }
                if self?.shakeBaseOrigin == baseOrigin {
                    self?.shakeBaseOrigin = nil
                }
            }
            for step in 1...totalSteps {
                guard !Task.isCancelled, let window, window.isVisible else { return }
                let progress = Double(step) / Double(totalSteps)
                let decay = 1.0 - progress
                let offset = CGFloat(-sin(progress * .pi * 6.0) * Double(amplitude) * decay)
                window.setFrameOrigin(NSPoint(x: round(baseOrigin.x + offset), y: baseOrigin.y))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow,
              closingWindow === setupWindow else { return }
        shakeTask?.cancel()
        shakeTask = nil
        shakeBaseOrigin = nil
        captureCoordinator?.shutdown(reason: "window_closed")
        captureCoordinator = nil
        closingWindow.delegate = nil
        closingWindow.contentViewController = nil
        setupWindow = nil
        if let agent {
            if !agent.isScreenLocked {
                pipelineRuntime?.evictModels()
            }
            Task { await agent.refreshReadinessState() }
        }
    }

    private static func recordCameraPermissionAudit(
        agent: LockScreenUnlockAgent,
        source: CameraPermissionRequestSource,
        detail: String
    ) {
        agent.recordExternalAuditEvent(
            event: "camera_permission_requested",
            detail: "source=\(source.rawValue) \(detail)"
        )
    }

    private func handleRequestCameraAccess(
        source: CameraPermissionRequestSource,
        deniedAction: CameraPermissionDeniedAction
    ) {
        guard let agent else { return }

        // Never present interactive TCC dialogs, System Settings, or Setup windows while locked.
        if agent.isScreenLocked || LockScreenSessionMonitor.queryCGSessionIsLocked() {
            Self.recordCameraPermissionAudit(agent: agent, source: source, detail: "skipped=screen_locked")
            return
        }

        let liveBefore = AgentSystemPermissions.currentCameraAuthorization()
        agent.permissions.refresh()
        agent.publishStatusSnapshot(force: true, synchronous: true)

        switch liveBefore {
        case .authorized:
            Self.recordCameraPermissionAudit(agent: agent, source: source, detail: "before=authorized after=authorized granted=true")

        case .notDetermined:
            Task { @MainActor [weak self, weak agent] in
                guard let self, let agent else { return }
                guard !agent.isScreenLocked, !LockScreenSessionMonitor.queryCGSessionIsLocked() else {
                    Self.recordCameraPermissionAudit(agent: agent, source: source, detail: "skipped=screen_locked")
                    return
                }
                if let window = self.setupWindow, window.isVisible {
                    window.makeKeyAndOrderFront(nil)
                }
                let granted = await agent.permissions.requestCameraAccess()
                await agent.refreshReadinessState(forcePublish: true)
                Self.recordCameraPermissionAudit(
                    agent: agent,
                    source: source,
                    detail: "before=notDetermined after=\(agent.permissions.cameraState.rawValue) granted=\(granted)"
                )
            }
            return

        case .denied:
            Self.recordCameraPermissionAudit(agent: agent, source: source, detail: "before=denied after=denied granted=false")
            switch deniedAction {
            case .openSystemSettings:
                agent.permissions.openCameraPrivacySettings()
            case .openSetupWindow:
                openSetupWindow(stage: .permissions)
            }

        case .restricted:
            Self.recordCameraPermissionAudit(agent: agent, source: source, detail: "before=restricted after=restricted granted=false")
            // System Settings > Camera cannot override Screen Time / MDM restrictions; show Setup notice.
            openSetupWindow(stage: .permissions)
        }

        Task { await agent.refreshReadinessState(forcePublish: true) }
    }

    // MARK: - Diagnostic Log Export (UI Save Panel + Headless CLI)

    private func presentDiagnosticExportSavePanel() {
        // Never present interactive save dialogs while the screen is locked.
        if (agent?.isScreenLocked ?? false) || LockScreenSessionMonitor.queryCGSessionIsLocked() {
            return
        }

        if let existingPanel = activeExportSavePanel {
            NSApp.activate(ignoringOtherApps: true)
            existingPanel.makeKeyAndOrderFront(nil)
            return
        }
        guard !isDiagnosticExportRunning else { return }

        let panel = NSSavePanel()
        panel.title = L10n.string("export.panel.title")
        panel.message = L10n.string("export.panel.message")
        panel.prompt = L10n.string("export.panel.saveButton")
        panel.nameFieldStringValue = RecognizeMeDiagnosticExporter.defaultArchiveFilename()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        let reportedSettingMenu = addControlPermissionAccessory(to: panel)

        activeExportSavePanel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeExportSavePanel = nil
                guard response == .OK, let destinationURL = panel.url else { return }
                let selection = (reportedSettingMenu?.selectedItem?.representedObject as? String)
                    .flatMap(DiagnosticPermissionInfo.ReportedTargetSetting.init(rawValue:))
                await self.performDiagnosticExportToURL(destinationURL, revealInFinder: true, reportedSetting: selection)
            }
        }
    }

    /// AX reports effective access. Only the user can see the per-app prompt rule in System Settings.
    private func addControlPermissionAccessory(to panel: NSSavePanel) -> NSPopUpButton? {
        guard #available(macOS 27.3, *), let access = agent?.permissions.refreshControlAccess(),
              access.scope == .limitedApplications || access.scope == .noCurrentAccess else { return nil }
        let label = NSTextField(labelWithString: L10n.string("export.control.targetSetting"))
        let menu = NSPopUpButton()
        menu.setAccessibilityLabel(label.stringValue)
        menu.addItem(withTitle: L10n.string("export.control.unspecified"))
        for setting in DiagnosticPermissionInfo.ReportedTargetSetting.allCases {
            let title: String = switch setting {
            case .notListed: L10n.string("export.control.notListed")
            case .askFirst: L10n.string("export.control.askFirst")
            case .always: L10n.string("export.control.always")
            }
            menu.addItem(withTitle: title)
            menu.lastItem?.representedObject = setting.rawValue
        }
        let stack = NSStackView(views: [label, menu])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.setFrameSize(stack.fittingSize)
        panel.accessoryView = stack
        return menu
    }

    private func loadVerifiedLiveResidentStatusSnapshot() -> RecognizeMeAgentStatusSnapshot? {
        guard let snapshot = RecognizeMeSettingsStore.loadStatusSnapshot(),
              snapshot.agentPID != getpid(),
              RecognizeMeSettingsStore.isLiveAgentSnapshot(snapshot, expectedBundleURL: Bundle.main.bundleURL) else {
            return nil
        }
        return snapshot
    }

    private func makeDiagnosticExportOptions(
        destinationURL: URL, reportedSetting: DiagnosticPermissionInfo.ReportedTargetSetting? = nil
    ) async -> DiagnosticExportOptions {
        let displays = RecognizeMeDiagnosticExporter.captureDisplayDiagnosticsOnMain()
        var permSnapshot: DiagnosticPermissionInfo
        if let agent {
            await agent.permissions.refreshAsync()
            permSnapshot = DiagnosticPermissionInfo(
                cameraAuthorization: agent.permissions.cameraState.rawValue,
                accessibilityTrusted: agent.permissions.controlAccess.accessibilityTrusted,
                loginItemState: agent.permissions.loginItemState.rawValue,
                source: .residentAgent, protectionOverride: agent.permissions.controlAccess
            )
        } else if let liveResident = loadVerifiedLiveResidentStatusSnapshot() {
            permSnapshot = DiagnosticPermissionInfo(
                cameraAuthorization: liveResident.cameraState,
                accessibilityTrusted: liveResident.accessibilityTrusted,
                loginItemState: liveResident.loginItemState,
                source: .residentSnapshot, protectionOverride: liveResident.protectionOverride
            )
        } else {
            let perms = AgentSystemPermissions()
            await perms.refreshAsync()
            permSnapshot = DiagnosticPermissionInfo(
                cameraAuthorization: perms.cameraState.rawValue,
                accessibilityTrusted: perms.controlAccess.accessibilityTrusted,
                loginItemState: perms.loginItemState.rawValue,
                source: .localProcess, protectionOverride: perms.controlAccess
            )
        }
        permSnapshot.userReportedLockScreenAppSetting = reportedSetting
        return DiagnosticExportOptions(
            destinationZipURL: destinationURL,
            displaysSnapshot: displays,
            permissionsSnapshot: permSnapshot
        )
    }

    private func performDiagnosticExportToURL(
        _ destinationURL: URL, revealInFinder: Bool, reportedSetting: DiagnosticPermissionInfo.ReportedTargetSetting? = nil
    ) async {
        guard !isDiagnosticExportRunning else { return }
        isDiagnosticExportRunning = true
        defer { isDiagnosticExportRunning = false }

        let options = await makeDiagnosticExportOptions(destinationURL: destinationURL, reportedSetting: reportedSetting)
        agent?.publishStatusSnapshot(force: true, synchronous: true)
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try RecognizeMeDiagnosticExporter.exportArchive(options: options)
            }.value

            agent?.recordExternalAuditEvent(
                event: "diagnostic_logs_exported",
                detail: "files=\(result.includedFiles.count) bytes=\(result.archiveBytes)"
            )
            if revealInFinder,
               !(agent?.isScreenLocked ?? false),
               !LockScreenSessionMonitor.queryCGSessionIsLocked() {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.exportedPath)])
            }
        } catch {
            guard !(agent?.isScreenLocked ?? false), !LockScreenSessionMonitor.queryCGSessionIsLocked() else {
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string("export.error.title")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L10n.string("export.error.okButton"))
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func runExportLogsCLIAndExit(outputPath: String?) {
        Task { @MainActor in
            let destinationURL: URL
            if let raw = outputPath, !raw.isEmpty {
                let expanded = NSString(string: raw).expandingTildeInPath
                var isDir: ObjCBool = false
                let existsAsDir = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
                if existsAsDir || raw.hasSuffix("/") {
                    destinationURL = URL(fileURLWithPath: expanded, isDirectory: true)
                        .appendingPathComponent(RecognizeMeDiagnosticExporter.defaultArchiveFilename())
                } else {
                    var url = URL(fileURLWithPath: expanded)
                    if url.pathExtension.lowercased() != "zip" {
                        url = url.appendingPathExtension("zip")
                    }
                    destinationURL = url
                }
            } else {
                destinationURL = RecognizeMeDiagnosticExporter.defaultDesktopArchiveURL()
            }

            let exportOptions = await makeDiagnosticExportOptions(destinationURL: destinationURL)

            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try RecognizeMeDiagnosticExporter.exportArchive(options: exportOptions)
                }.value

                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                if let data = try? encoder.encode(result),
                   let json = String(data: data, encoding: .utf8) {
                    print(json)
                }
                fflush(stdout)
                exit(0)
            } catch {
                let payload: [String: String] = ["error": error.localizedDescription]
                if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                   let json = String(data: data, encoding: .utf8) {
                    fputs("\(json)\n", stderr)
                }
                fflush(stderr)
                exit(1)
            }
        }
    }

    // MARK: - CLI Utilities (Zero Secrets)

    private func runRequestCameraAccessCLIAndExit() {
        Task { @MainActor in
            let bundleURL = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL

            if hasRunningMatchingBundleInstance(at: bundleURL) {
                let extra: [String: String] = [
                    "source": CameraPermissionRequestSource.cli.rawValue,
                    "openSettingsIfDenied": options.openSettingsIfCameraDeniedOnLaunch ? "1" : "0",
                ]
                if await RecognizeMeIPC.sendCommandAndWait(.requestCameraAccess, extra: extra, timeoutSeconds: 2.5) {
                    emitCameraRequestCLIResultAndExit(
                        dispatched: true,
                        method: "ipc",
                        bundleURL: bundleURL,
                        snapshot: RecognizeMeSettingsStore.loadStatusSnapshot()
                    )
                }
            }

            guard bundleURL.pathExtension == "app" else {
                emitCameraRequestCLIResultAndExit(
                    dispatched: false,
                    method: "notAnAppBundle",
                    bundleURL: bundleURL,
                    snapshot: nil
                )
            }

            var launchArgs = ["--request-camera-access", "--delegated-from-cli"]
            if options.openSettingsIfCameraDeniedOnLaunch {
                launchArgs.append("--open-settings-if-denied")
            }
            let (launched, snapshot) = await launchAppViaLaunchServicesAndAwaitSnapshot(
                at: bundleURL,
                arguments: launchArgs
            )
            emitCameraRequestCLIResultAndExit(
                dispatched: launched,
                method: launched ? "launchServices" : "launchFailed",
                bundleURL: bundleURL,
                snapshot: snapshot
            )
        }
    }

    private func hasRunningMatchingBundleInstance(at bundleURL: URL) -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let myPID = getpid()
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { app in
            app.processIdentifier != myPID
                && !app.isTerminated
                && app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == bundleURL
        }
    }

    private func launchAppViaLaunchServicesAndAwaitSnapshot(
        at bundleURL: URL,
        arguments: [String]
    ) async -> (launched: Bool, snapshot: RecognizeMeAgentStatusSnapshot?) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = arguments
        cfg.createsNewApplicationInstance = true
        cfg.activates = true
        let launchedApp: NSRunningApplication? = await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg) { app, _ in
                continuation.resume(returning: app)
            }
        }
        guard let launchedPID = launchedApp?.processIdentifier else {
            return (false, nil)
        }

        let deadlineMono = RecognizeMeMonotonicClock.continuousSeconds().map { $0 + 2.5 }
        while let deadline = deadlineMono,
              let nowMono = RecognizeMeMonotonicClock.continuousSeconds(),
              nowMono < deadline {
            if let snap = RecognizeMeSettingsStore.loadStatusSnapshot(),
               snap.agentPID == launchedPID {
                return (true, snap)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return (true, nil)
    }

    private func emitCameraRequestCLIResultAndExit(
        dispatched: Bool,
        method: String,
        bundleURL: URL,
        snapshot: RecognizeMeAgentStatusSnapshot?
    ) -> Never {
        let reportedState = snapshot?.cameraState ?? (dispatched ? "pending" : "unknown")
        var payload: [String: Any] = [
            "dispatched": dispatched,
            "method": method,
            "bundlePath": bundleURL.path,
            "cameraState": reportedState,
        ]
        if reportedState == AgentCameraAuthorizationState.denied.rawValue {
            payload["hint"] = "Camera access is currently denied; run `tccutil reset Camera \(RecognizeMeSharedPaths.appBundleIdentifier)` and retry."
        } else if reportedState == AgentCameraAuthorizationState.restricted.rawValue {
            payload["hint"] = "Camera access is restricted by Screen Time or device management policy."
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            print(json)
        }
        fflush(stdout)
        exit(dispatched ? 0 : 1)
    }

    private func runSpaceAuditCLIAndExit() {
        let spaces = SkyLightSpaceBridge.shared.enumerateAllSpaces()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(spaces), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        fflush(stdout)
        exit(0)
    }

    private func runPrepareUninstallCLIAndExit() {
        terminateCompetingInstances()
        Task { @MainActor in
            let perms = AgentSystemPermissions()
            perms.setLoginItemEnabled(false)
            let runtime = RecognitionPipelineRuntime()
            let ids = await runtime.adjudicator.enrolledUserIDs()
            for id in ids {
                await runtime.adjudicator.removeEnrolledTemplate(userID: id)
            }
            await runtime.adjudicator.clearEscrowedSecret()
            await runtime.adjudicator.clearPersistedLockoutState()
            RecognizeMeKeychainItemStore.purgeAllRecognizeMeServices()
            try? FileManager.default.removeItem(at: RecognizeMeSharedPaths.keychainLegacyMigrationMarkerFileURL)
            fflush(stdout)
            exit(0)
        }
    }

    private nonisolated struct CLIEnrolledFaceEntry: Encodable, Sendable {
        let userID: String
        let role: String
        let hasDynamicObservations: Bool
        let confirmedDynamicCount: Int
        let inferredDynamicCount: Int
        let maxDynamicObservations: Int

        init(from face: EnrolledFaceSlotSnapshot) {
            userID = face.userID.uuidString
            role = face.role.rawValue
            hasDynamicObservations = face.hasDynamicObservations
            confirmedDynamicCount = face.confirmedDynamicCount
            inferredDynamicCount = face.inferredDynamicCount
            maxDynamicObservations = face.maxDynamicObservations
        }

        init(from status: TemplateEvolutionStatus) {
            userID = status.userID.uuidString
            role = status.faceRole.rawValue
            hasDynamicObservations = status.hasDynamicObservations
            confirmedDynamicCount = status.confirmedDynamicCount
            inferredDynamicCount = status.inferredDynamicCount
            maxDynamicObservations = status.maxDynamicObservations
        }
    }

    private nonisolated struct CLIStatusPayload: Encodable, Sendable {
        let pid: Int32
        let statusSource: String
        let residentAgentPID: Int32?
        let residentAgentStatusUpdatedAt: String?
        let residentAgentVersion: String?
        let tccAttributionNote: String?
        let bundleIdentifier: String
        let appVersion: String
        let agentEnabled: Bool
        let delayUnlockAfterLock: Bool
        let unlockDistance: String
        let maxFailedAttempts: Int
        let reauthTimeoutSeconds: TimeInterval
        let reauthRemainingSeconds: TimeInterval?
        let templateEvolutionEnabled: Bool
        let cameraAuthorization: String
        let accessibilityTrusted: Bool
        let protectionOverride: LockScreenControlAccess?
        let loginItemStatus: String
        let enrolledTemplateCount: Int
        let enrolledFaces: [CLIEnrolledFaceEntry]
        let hasEscrowedSecret: Bool
        let adjudicatorReadiness: String
        let startupPolicyState: String?
        let totalUnlocked: UInt64
        let totalNoMatch: UInt64
        let lockoutReauthTimeout: UInt64
        let approvedExternalCamera: ExternalCameraApprovalSummary?
        let cameras: [DiagnosticCameraInfo]
        let liveSpaceCount: Int
        let liveDefaultLevelSpaceIDs: [UInt64]
        let liveLevel400SpaceIDs: [UInt64]
        let configuredDefaultSpaceLevel: Int32
        let screenLockedNow: Bool
    }

    private func runStatusCLIAndExit() {
        Task { @MainActor in
            // Strictly read-only status/audit CLI path: never rewrite legacy fields in `settings.json`
            // and never perform Keychain writes or IPC mutations.
            let settings = RecognizeMeSettingsStore.loadSettings(stripLegacyFields: false)
            let liveResident = loadVerifiedLiveResidentStatusSnapshot()
            let runtime = RecognitionPipelineRuntime(
                adjudicator: UnlockAdjudicator(readOnly: true)
            )
            await runtime.adjudicator.updateRuntimePolicy(
                maxConsecutiveFailures: settings.maxFailedAttempts,
                templateEvolutionEnabled: settings.templateEvolutionEnabled,
                reauthTimeoutSeconds: settings.reauthTimeoutSeconds
            )
            async let summaryTask = runtime.adjudicator.readinessSummary()
            async let camerasTask: [DiagnosticCameraInfo] = Task.detached(priority: .utility) {
                RecognizeMeDiagnosticExporter.collectCameraDiagnostics()
            }.value
            async let localApprovedCameraTask: ExternalCameraApprovalSummary? = liveResident != nil
                ? nil
                : Task.detached(priority: .utility) {
                    (try? ExternalCameraApprovalStore().load())?.summary
                }.value
            async let localLoginItemTask: AgentLoginItemState? = liveResident != nil
                ? nil
                : Task.detached(priority: .utility) {
                    AgentSystemPermissions.currentLoginItemState()
                }.value

            let summary = await summaryTask
            let cameras = await camerasTask
            let localApprovedCameraSummary = await localApprovedCameraTask
            let localLoginItemState = await localLoginItemTask
            let spaces = SkyLightSpaceBridge.shared.enumerateAllSpaces()
            let currentAppVersion = RecognizeMeSettingsStore.currentBundleVersionString()

            let statusSource: String
            let residentAgentPID: Int32?
            let residentAgentStatusUpdatedAt: String?
            let residentAgentVersion: String?
            let tccAttributionNote: String?
            let cameraAuthorization: String
            let accessibilityTrusted: Bool
            let protectionOverride: LockScreenControlAccess?
            let loginItemStatus: String
            let enrolledTemplateCount: Int
            let enrolledFaces: [CLIEnrolledFaceEntry]
            let hasEscrowedSecret: Bool
            let adjudicatorReadiness: String
            let totalUnlocked: UInt64
            let totalNoMatch: UInt64
            let approvedExternalCamera: ExternalCameraApprovalSummary?

            if let liveResident {
                statusSource = "residentAgentSnapshot"
                residentAgentPID = liveResident.agentPID
                residentAgentStatusUpdatedAt = liveResident.updatedAtISO8601
                residentAgentVersion = (!liveResident.appVersion.isEmpty && liveResident.appVersion != currentAppVersion)
                    ? liveResident.appVersion
                    : nil
                tccAttributionNote = nil
                cameraAuthorization = liveResident.cameraState
                protectionOverride = liveResident.protectionOverride
                accessibilityTrusted = liveResident.accessibilityTrusted
                loginItemStatus = liveResident.loginItemState
                enrolledTemplateCount = liveResident.enrolledUserCount
                enrolledFaces = liveResident.enrolledFaces.map(CLIEnrolledFaceEntry.init(from:))
                hasEscrowedSecret = liveResident.hasEscrowedSecret
                adjudicatorReadiness = liveResident.readinessState
                totalUnlocked = liveResident.totalUnlocked
                totalNoMatch = liveResident.totalNoMatch
                approvedExternalCamera = liveResident.approvedExternalCamera
            } else {
                statusSource = "localProcess"
                residentAgentPID = nil
                residentAgentStatusUpdatedAt = nil
                residentAgentVersion = nil
                tccAttributionNote = Self.isDirectCLILaunch()
                    ? "Direct CLI invocation without a running LaunchServices RecognizeMe.app instance inherits the parent terminal's TCC permissions."
                    : nil
                cameraAuthorization = AgentSystemPermissions.currentCameraAuthorization().rawValue
                let controlAccess = AgentSystemPermissions.currentControlAccess()
                protectionOverride = controlAccess
                accessibilityTrusted = controlAccess.accessibilityTrusted
                loginItemStatus = (localLoginItemState ?? .notRegistered).rawValue
                enrolledTemplateCount = summary.enrolledUserCount
                enrolledFaces = summary.evolutionStatuses.map(CLIEnrolledFaceEntry.init(from:))
                hasEscrowedSecret = summary.hasEscrowedSecret
                adjudicatorReadiness = String(describing: summary.readinessState)
                totalUnlocked = summary.counters.totalUnlocked
                totalNoMatch = summary.counters.totalNoMatch
                approvedExternalCamera = localApprovedCameraSummary
            }

            let payload = CLIStatusPayload(
                pid: getpid(),
                statusSource: statusSource,
                residentAgentPID: residentAgentPID,
                residentAgentStatusUpdatedAt: residentAgentStatusUpdatedAt,
                residentAgentVersion: residentAgentVersion,
                tccAttributionNote: tccAttributionNote,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
                appVersion: currentAppVersion,
                agentEnabled: settings.agentEnabled,
                delayUnlockAfterLock: settings.delayUnlockAfterLock,
                unlockDistance: settings.unlockDistance.rawValue,
                maxFailedAttempts: settings.maxFailedAttempts,
                reauthTimeoutSeconds: settings.reauthTimeoutSeconds,
                reauthRemainingSeconds: summary.reauthRemainingSeconds,
                templateEvolutionEnabled: settings.templateEvolutionEnabled,
                cameraAuthorization: cameraAuthorization,
                accessibilityTrusted: accessibilityTrusted,
                protectionOverride: protectionOverride,
                loginItemStatus: loginItemStatus,
                enrolledTemplateCount: enrolledTemplateCount,
                enrolledFaces: enrolledFaces,
                hasEscrowedSecret: hasEscrowedSecret,
                adjudicatorReadiness: adjudicatorReadiness,
                startupPolicyState: liveResident?.startupPolicyState,
                totalUnlocked: totalUnlocked,
                totalNoMatch: totalNoMatch,
                lockoutReauthTimeout: summary.counters.lockoutReauthTimeout,
                approvedExternalCamera: approvedExternalCamera,
                cameras: cameras,
                liveSpaceCount: spaces.count,
                liveDefaultLevelSpaceIDs: spaces.filter { $0.absoluteLevel == LockScreenSpaceManager.defaultAbsoluteLevel }.map(\.spaceID),
                liveLevel400SpaceIDs: spaces.filter { $0.absoluteLevel == 400 }.map(\.spaceID),
                configuredDefaultSpaceLevel: LockScreenSpaceManager.defaultAbsoluteLevel,
                screenLockedNow: LockScreenSessionMonitor.queryCGSessionIsLocked()
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(payload),
               let json = String(data: data, encoding: .utf8) {
                print(json)
            }
            fflush(stdout)
            exit(0)
        }
    }

    private func terminateCompetingInstances() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let myPID = getpid()
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        guard !others.isEmpty else { return }
        for app in others {
            app.terminate()
        }
        // Wait briefly (bounded 500 ms monotonic) so departing instances finish CGS space teardown before we allocate ours.
        let deadlineMono = RecognizeMeMonotonicClock.continuousSeconds().map { $0 + 0.50 }
        while let deadline = deadlineMono,
              let nowMono = RecognizeMeMonotonicClock.continuousSeconds(),
              nowMono < deadline {
            let alive = others.contains { app in
                !app.isTerminated && kill(app.processIdentifier, 0) == 0
            }
            if !alive {
                break
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.025))
        }
    }

    private static func isDirectCLILaunch() -> Bool {
        if getppid() != 1 || isatty(STDIN_FILENO) != 0 || isatty(STDOUT_FILENO) != 0 {
            return true
        }
        let env = ProcessInfo.processInfo.environment
        if let xpcService = env["XPC_SERVICE_NAME"], xpcService.hasPrefix("application.") {
            return false
        }
        return env["TERM"] != nil || env["TERM_PROGRAM"] != nil
    }

    private static func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication,
              let prop = event.paramDescriptor(forKeyword: keyAEPropData) else {
            return false
        }
        return prop.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
