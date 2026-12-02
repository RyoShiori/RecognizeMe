// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMeApp.swift
//  RecognizeMe
//
//  Resident `LSUIElement` lock-screen unlock agent + menu bar controller:
//    - Window discipline: only one window opens inside `RecognizeMe.app` — the Setup & Enrollment
//      window (`FirstLaunchSetupWindowView`: first-launch onboarding -> `ContentView` enrollment flow).
//    - All settings (agent enable/disable, enrollment & template evolution controls, failure limits,
//      uninstall) live in `RecognizeMe.prefPane` inside macOS System Settings.
//    - Menu bar icon uses the circular face asset rendered as a monochrome template image
//      (`CircularFaceIconRenderer.makeMenuBarTemplateImage()`).
//    - Upgrade finalization: detects version changes via `settings.lastSeenAppVersion`, re-registers
//      `SMAppService.mainApp` once, and cleanly syncs the running agent.
//

import AppKit
import Carbon
import Foundation
import SwiftUI

// MARK: - CLI Options

private nonisolated struct AgentLaunchOptions: Sendable {
    var backgroundOnly: Bool = false
    var openSetupOnLaunch: Bool = false
    var openPasscodeSetupOnLaunch: Bool = false
    var openEnrollmentOnLaunch: Bool = false
    var openAddAlternateOnLaunch: Bool = false
    var checkForUpdatesOnLaunch: Bool = false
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
            case "--open-passcode-setup":
                opts.openPasscodeSetupOnLaunch = true
            case "--open-enrollment":
                opts.openEnrollmentOnLaunch = true
            case "--open-add-alternate":
                opts.openAddAlternateOnLaunch = true
            case "--check-for-updates":
                opts.checkForUpdatesOnLaunch = true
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
final class RecognizeMeAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let options = AgentLaunchOptions.parse(CommandLine.arguments)
    private var agent: LockScreenUnlockAgent?
    #if DEBUG
    private var step0Controller: LockScreenIslandController?
    #endif
    private var captureCoordinator: CaptureCoordinator?
    private var sparkleUpdater: SparkleUpdateController?

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?

    /// The ONLY window `RecognizeMe.app` ever opens (first-launch setup + enrollment flow).
    private var setupWindow: NSWindow?
    private let setupWindowState = SetupWindowState()

    private let commandServer = RecognizeMeCommandServer()
    private var distributedObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Accessory (no Dock icon) policy even if launched directly via executable binary.
        NSApp.setActivationPolicy(.accessory)

        if options.auditSpacesOnly {
            runSpaceAuditCLIAndExit()
            return
        }

        if options.printStatusOnly {
            runStatusCLIAndExit()
            return
        }

        if options.prepareUninstallOnly {
            runPrepareUninstallCLIAndExit()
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
        self.agent = unlockAgent

        // Enrollment coordinator shares the EXACT same `RecognitionPipelineRuntime` & `UnlockAdjudicator`.
        let coordinator = CaptureCoordinator(
            initialStep: .tutorial(ContentView.resolveInitialTutorialPage()),
            language: ContentView.resolveEnvironmentLanguage(),
            pipelineRuntime: runtime
        )
        self.captureCoordinator = coordinator

        unlockAgent.start()
        installMenuBarStatusItem()
        installDistributedIPCObservers()

        // One-shot install/upgrade finalization:
        // registers/re-registers `SMAppService.mainApp` cleanly when version changes or on fresh install.
        performVersionFinalizationIfNeeded(agent: unlockAgent)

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
        updater.start(performInitialBackgroundCheck: !options.checkForUpdatesOnLaunch)

        let launchedAsLoginItem = Self.wasLaunchedAsLoginItem()
        if options.checkForUpdatesOnLaunch {
            updater.checkForUpdatesFromUser()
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
        } else if !options.backgroundOnly && !launchedAsLoginItem {
            Task { @MainActor [weak self] in
                guard let self, let agent = self.agent else { return }
                await agent.refreshReadinessState()
                if self.isInitialSetupComplete(agent: agent) {
                    // Already configured -> open System Settings prefPane (ZERO in-app settings window!).
                    if !RecognizeMeSettingsStore.openPrefPaneInSystemSettings() {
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
        guard !flag, let agent else { return true }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await agent.refreshReadinessState()
            if self.isInitialSetupComplete(agent: agent) {
                if !RecognizeMeSettingsStore.openPrefPaneInSystemSettings() {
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
        captureCoordinator?.shutdown()
        #if DEBUG
        step0Controller?.stop()
        #endif
        agent?.stop()
    }

    // MARK: - One-Shot Install / Upgrade Version Finalization

    private func performVersionFinalizationIfNeeded(agent: LockScreenUnlockAgent) {
        let currentVersion = RecognizeMeSettingsStore.currentBundleVersionString()
        var settings = agent.currentSettings
        guard settings.lastSeenAppVersion != currentVersion else { return }

        let isUpgrade = (settings.lastSeenAppVersion != nil)
        // Fresh PKG install or PKG upgrade -> register/re-register Login Item cleanly via `SMAppService.mainApp`.
        if agent.permissions.loginItemState == .notRegistered || isUpgrade {
            agent.permissions.setLoginItemEnabled(true)
        }
        settings.lastSeenAppVersion = currentVersion
        RecognizeMeSettingsStore.saveSettings(settings, notify: false)
        Task { await agent.refreshReadinessState() }
    }

    private func isInitialSetupComplete(agent: LockScreenUnlockAgent) -> Bool {
        agent.permissions.cameraState.isGranted
            && agent.permissions.isAccessibilityTrusted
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

        _ = commandServer.start { [weak self] envelope in
            guard let self else { return false }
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

    private func handleAuthenticatedIPCEnvelope(_ envelope: RecognizeMeIPCEnvelope) async -> Bool {
        let raw = envelope.command
        let enabledFlag = envelope.extra["enabled"] == "1"
        let rawUserID = envelope.extra["userID"]
        let rawRole = envelope.extra["role"]
        return await handleIPCCommand(raw, enabledFlag: enabledFlag, rawUserID: rawUserID, rawRole: rawRole)
    }

    private func handleIPCCommand(
        _ raw: String,
        enabledFlag: Bool,
        rawUserID: String? = nil,
        rawRole: String? = nil
    ) async -> Bool {
        guard let cmd = RecognizeMeIPC.Command(rawValue: raw), let agent else { return false }
        switch cmd {
        case .openSetup:
            openSetupWindowForCurrentReadiness()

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

        case .rollbackEvolution:
            if let rawUserID, let uid = UUID(uuidString: rawUserID) {
                Task { await agent.rollbackEvolvedTemplateToOriginal(userID: uid) }
            } else {
                Task { await agent.rollbackAllEvolvedTemplatesToOriginal() }
            }

        case .clearTemplates:
            Task { await agent.clearAllEnrolledTemplates() }

        case .clearEscrowSecret:
            Task { await agent.clearEscrowedPasscode() }

        case .resetLockout:
            Task { await agent.resetLockout() }

        case .setLoginItem:
            agent.permissions.setLoginItemEnabled(enabledFlag)
            Task { await agent.refreshReadinessState() }

        case .refreshStatus:
            Task { await agent.refreshReadinessState(forcePublish: true) }

        case .checkForUpdates:
            sparkleUpdater?.checkForUpdatesFromUser()

        case .prepareUninstall:
            setupWindow?.close()
            await agent.prepareForUninstall()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.commandServer.stop()
                NSApp.terminate(nil)
            }
        }
        return true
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
        installMenuBarStatusItem()

        if let audit = ctrl.lastSpaceAudit {
            print("[Step0Probe] Ready PID=\(getpid()) space=\(audit.activeSpaceID.map(String.init) ?? "nil") level=\(options.spaceLevel) staleReclaimed=\(audit.reclaimedLiveSpaceIDs)")
            fflush(stdout)
        }
    }
    #endif

    // MARK: - Menu Bar Status Item (Circular Face Asset as Monochrome Template)

    private func installMenuBarStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = CircularFaceIconRenderer.makeMenuBarTemplateImage(pointSize: 18.0)
            button.image?.accessibilityDescription = L10n.string("app.name")
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
        self.statusMenu = menu
        rebuildMenu(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        if let agent {
            statusItem?.button?.alphaValue = agent.currentSettings.agentEnabled ? 1.0 : 0.45

            let summary: String
            if !agent.currentSettings.agentEnabled {
                summary = L10n.string("menubar.status.disabled")
            } else if isInitialSetupComplete(agent: agent) {
                summary = L10n.string("menubar.status.running")
            } else {
                summary = L10n.string("menubar.status.setupIncomplete")
            }
            menu.addItem(.sectionHeader(title: summary))

            let sysSettingsRow = NSMenuItem(
                title: L10n.string("menubar.openSystemSettings"),
                action: #selector(handleOpenSystemSettings),
                keyEquivalent: ","
            )
            sysSettingsRow.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
            sysSettingsRow.target = self
            menu.addItem(sysSettingsRow)

            let setupRow = NSMenuItem(
                title: L10n.string("menubar.openSetup"),
                action: #selector(handleOpenSetupWindow),
                keyEquivalent: ""
            )
            setupRow.image = NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)
            setupRow.target = self
            menu.addItem(setupRow)

            if agent.canEnrollAlternateFace {
                let altRow = NSMenuItem(
                    title: L10n.string("menubar.setUpAlternateFace"),
                    action: #selector(handleOpenAddAlternateFace),
                    keyEquivalent: ""
                )
                altRow.image = NSImage(systemSymbolName: "person.crop.circle.badge.plus", accessibilityDescription: nil)
                altRow.target = self
                menu.addItem(altRow)
            }

            menu.addItem(.separator())
        }
        #if DEBUG
        if agent == nil, step0Controller != nil {
            menu.addItem(.sectionHeader(title: "Step-0 Probe Active (L\(options.spaceLevel))"))
        }
        #endif

        let quitItem = NSMenuItem(
            title: L10n.format("menubar.quit", L10n.string("app.name")),
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Single Window Management (Setup & Enrollment ONLY — Zero In-App Settings Window)

    @objc private func handleOpenSystemSettings() {
        if !RecognizeMeSettingsStore.openPrefPaneInSystemSettings() {
            openSetupWindowForCurrentReadiness()
        }
    }

    @objc private func handleOpenSetupWindow() {
        openSetupWindowForCurrentReadiness()
    }

    @objc private func handleOpenAddAlternateFace() {
        openAddAlternateFaceWindow()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    private func nextIncompleteOnboardingStage(for agent: LockScreenUnlockAgent) -> SetupWindowStage {
        if !(agent.permissions.cameraState.isGranted && agent.permissions.isAccessibilityTrusted) {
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
            self.captureCoordinator?.prepareEnrollment(target: target)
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
            self.captureCoordinator?.prepareEnrollment(target: target)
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
            self.captureCoordinator?.prepareEnrollment(target: resolvedTarget)
            self.openSetupWindow(stage: .enrollment)
        }
    }

    private func openSetupWindow(stage: SetupWindowStage) {
        guard let agent, let coordinator = captureCoordinator else { return }
        if case .enrollment = stage {
            coordinator.returnToTutorial(.welcome)
        }
        setupWindowState.stage = stage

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
        let baseOrigin = window.frame.origin
        let totalSteps = 20
        let amplitude: CGFloat = 10.0

        Task { @MainActor [weak window] in
            for step in 1...totalSteps {
                guard let window, window.isVisible else { return }
                let progress = Double(step) / Double(totalSteps)
                let decay = 1.0 - progress
                let offset = CGFloat(-sin(progress * .pi * 6.0) * Double(amplitude) * decay)
                window.setFrameOrigin(NSPoint(x: round(baseOrigin.x + offset), y: baseOrigin.y))
                try? await Task.sleep(for: .milliseconds(16))
            }
            window?.setFrameOrigin(baseOrigin)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === setupWindow else { return }
        captureCoordinator?.shutdown()
        if let agent {
            Task { await agent.refreshReadinessState() }
        }
    }

    // MARK: - CLI Utilities (Zero Secrets)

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
            fflush(stdout)
            exit(0)
        }
    }

    private func runStatusCLIAndExit() {
        Task { @MainActor in
            let settings = RecognizeMeSettingsStore.loadSettings()
            let runtime = RecognitionPipelineRuntime()
            await runtime.adjudicator.updateRuntimePolicy(
                maxConsecutiveFailures: settings.maxFailedAttempts,
                driftCosineFloor: settings.templateEvolutionDriftFloor,
                reauthTimeoutSeconds: settings.reauthTimeoutSeconds
            )
            let summary = await runtime.adjudicator.readinessSummary()
            let perms = AgentSystemPermissions()
            let spaces = SkyLightSpaceBridge.shared.enumerateAllSpaces()

            let enrolledFaceEntries: [[String: Any]] = summary.evolutionStatuses.map { evo in
                [
                    "userID": evo.userID.uuidString,
                    "role": evo.faceRole.rawValue,
                    "hasEvolvedTemplate": evo.hasEvolvedTemplate,
                    "evolutionVersion": evo.evolutionVersion,
                    "driftFloorReached": evo.driftFloorReached,
                ]
            }

            var payload: [String: Any] = [
                "pid": getpid(),
                "bundleIdentifier": Bundle.main.bundleIdentifier ?? "unknown",
                "appVersion": RecognizeMeSettingsStore.currentBundleVersionString(),
                "agentEnabled": settings.agentEnabled,
                "delayUnlockAfterLock": settings.delayUnlockAfterLock,
                "maxFailedAttempts": settings.maxFailedAttempts,
                "reauthTimeoutSeconds": settings.reauthTimeoutSeconds,
                "templateEvolutionEnabled": settings.templateEvolutionEnabled,
                "cameraAuthorization": perms.cameraState.rawValue,
                "accessibilityTrusted": perms.isAccessibilityTrusted,
                "loginItemStatus": perms.loginItemState.rawValue,
                "enrolledTemplateCount": summary.enrolledUserCount,
                "enrolledFaces": enrolledFaceEntries,
                "hasEscrowedSecret": summary.hasEscrowedSecret,
                "adjudicatorReadiness": String(describing: summary.readinessState),
                "totalUnlocked": summary.counters.totalUnlocked,
                "totalNoMatch": summary.counters.totalNoMatch,
                "lockoutReauthTimeout": summary.counters.lockoutReauthTimeout,
                "liveSpaceCount": spaces.count,
                "liveDefaultLevelSpaceIDs": spaces.filter { $0.absoluteLevel == LockScreenSpaceManager.defaultAbsoluteLevel }.map(\.spaceID),
                "liveLevel400SpaceIDs": spaces.filter { $0.absoluteLevel == 400 }.map(\.spaceID),
                "configuredDefaultSpaceLevel": LockScreenSpaceManager.defaultAbsoluteLevel,
                "screenLockedNow": LockScreenSessionMonitor.queryCGSessionIsLocked(),
            ]
            if let remaining = summary.reauthRemainingSeconds {
                payload["reauthRemainingSeconds"] = remaining
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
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
        // Wait briefly (bounded 500 ms) so departing instances finish CGS space teardown before we allocate ours.
        let deadline = Date().addingTimeInterval(0.50)
        while Date() < deadline {
            let alive = others.contains { app in
                !app.isTerminated && kill(app.processIdentifier, 0) == 0
            }
            if !alive {
                break
            }
            usleep(25_000)
        }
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
