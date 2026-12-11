// SPDX-License-Identifier: GPL-3.0-only
//
//  FirstLaunchSetupView.swift
//  RecognizeMe
//
//  The single window `RecognizeMe.app` opens for onboarding and enrollment:
//    1. `.permissions`: Native macOS `Form(.grouped)` permissions step (Camera + Accessibility;
//       Login Item appears dynamically only when macOS requires user approval in Login Items).
//    2. `.passcodePrompt(standalone:)`: Native macOS System Settings centered password sheet
//       with App Icon, `Form(.grouped)` User Name + Password rows, local `OpenDirectory`
//       password verification, and horizontal window shake on mismatch.
//    3. `.enrollment`: In-place transition to the `ContentView` enrollment flow
//       (`TutorialView` -> Notch Capture -> `EnrollmentCompleteView`).
//

import AppKit
import OpenDirectory
import SwiftUI

// MARK: - Window Stage & Sizing State

enum SetupWindowStage: Equatable {
    /// Step 1 of first-launch setup: Camera & Accessibility permissions.
    case permissions
    /// Step 2 of first-launch setup (`standalone == false`) or standalone System Settings
    /// "Set Up… / Change…" prompt (`standalone == true`).
    case passcodePrompt(standalone: Bool)
    /// Face enrollment flow (`ContentView`).
    case enrollment

    var contentWidth: CGFloat {
        switch self {
        case .permissions:
            return 500
        case .passcodePrompt:
            return 460
        case .enrollment:
            return TutorialLayoutConstants.macWindowWidth
        }
    }

    var defaultContentSize: NSSize {
        switch self {
        case .permissions:
            return NSSize(width: contentWidth, height: 420)
        case .passcodePrompt:
            return NSSize(width: contentWidth, height: 356)
        case .enrollment:
            return NSSize(
                width: TutorialLayoutConstants.macWindowWidth,
                height: TutorialLayoutConstants.macWindowHeight
            )
        }
    }
}

@MainActor
@Observable
final class SetupWindowState {
    var stage: SetupWindowStage = .permissions
    var sessionNonce: UInt64 = 0
}

// MARK: - Offline Local macOS Login Password Verifier (OpenDirectory)

nonisolated enum LocalPasswordVerificationResult: Equatable, Sendable {
    case verified
    case incorrectPassword
    case verificationUnavailable
}

nonisolated enum LocalLoginPasswordVerifier {
    /// Verifies `password` offline against the current macOS user's authentication record
    /// via `OpenDirectory` (`kODNodeTypeAuthentication` first, then `kODNodeTypeLocalNodes`).
    static func verifyCurrentUserPassword(_ password: String) -> LocalPasswordVerificationResult {
        let username = NSUserName()
        let session = ODSession.default()
        let nodeTypes: [ODNodeType] = [
            ODNodeType(kODNodeTypeAuthentication),
            ODNodeType(kODNodeTypeLocalNodes),
        ]

        for nodeType in nodeTypes {
            guard let node = try? ODNode(session: session, type: nodeType),
                  let record = try? node.record(
                      withRecordType: kODRecordTypeUsers,
                      name: username,
                      attributes: nil
                  ) else {
                continue
            }
            do {
                try record.verifyPassword(password)
                return .verified
            } catch let error as NSError {
                if error.domain == ODFrameworkErrorDomain,
                   (5000..<5500).contains(error.code) {
                    return .incorrectPassword
                }
                continue
            }
        }
        return .verificationUnavailable
    }
}

// MARK: - Root Single-Window Container

struct FirstLaunchSetupWindowView: View {
    @Bindable var setupState: SetupWindowState
    @Bindable var agent: LockScreenUnlockAgent
    @Bindable var coordinator: CaptureCoordinator

    let onPreferredWindowSizeChange: (NSSize, Bool) -> Void
    let onShakeWindow: () -> Void
    let onCloseWindow: () -> Void

    private var stageBackgroundColor: Color {
        switch setupState.stage {
        case .enrollment:
            return Color(nsColor: .textBackgroundColor)
        case .permissions, .passcodePrompt:
            return Color(nsColor: .windowBackgroundColor)
        }
    }

    var body: some View {
        ZStack {
            switch setupState.stage {
            case .permissions:
                FirstLaunchPermissionsView(
                    agent: agent,
                    windowWidth: SetupWindowStage.permissions.contentWidth,
                    onMeasuredContentSize: { targetSize in
                        onPreferredWindowSizeChange(targetSize, true)
                    },
                    onContinue: {
                        proceedFromPermissions()
                    },
                    onCancel: {
                        onCloseWindow()
                    }
                )
                .id(setupState.sessionNonce)
                .transition(.opacity)

            case .passcodePrompt(let standalone):
                NativePasscodePromptView(
                    agent: agent,
                    standalone: standalone,
                    windowWidth: SetupWindowStage.passcodePrompt(standalone: standalone).contentWidth,
                    onMeasuredContentSize: { targetSize in
                        onPreferredWindowSizeChange(targetSize, true)
                    },
                    onShakeWindow: onShakeWindow,
                    onCancel: {
                        onCloseWindow()
                    },
                    onSuccess: {
                        if standalone {
                            onCloseWindow()
                        } else {
                            transitionToEnrollment()
                        }
                    }
                )
                .id(setupState.sessionNonce)
                .transition(.opacity)

            case .enrollment:
                if agent.vaultLoadFailure != nil {
                    VStack(spacing: 12) {
                        Label(L10n.string("pane.face.vaultUnavailable"), systemImage: "exclamationmark.triangle")
                        Button(L10n.string("enroll.action.tryAgain")) {
                            Task {
                                await agent.refreshReadinessState(retryUnavailable: true)
                                if agent.vaultLoadFailure == nil, agent.enrolledUserCount > 0 {
                                    onCloseWindow()
                                    _ = RecognizeMeSettingsStore.openPreferredSettingsHost()
                                }
                            }
                        }
                    }
                    .padding()
                } else {
                    ContentView(coordinator: coordinator)
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(stageBackgroundColor.ignoresSafeArea())
        .onChange(of: setupState.stage) { _, newStage in
            onPreferredWindowSizeChange(newStage.defaultContentSize, true)
        }
        .onChange(of: coordinator.step) { _, newStep in
            if case .completed = newStep {
                Task { await agent.refreshReadinessState() }
            }
        }
    }

    private func proceedFromPermissions() {
        if agent.hasEscrowedSecret {
            transitionToEnrollment()
        } else {
            withAnimation(.easeInOut(duration: 0.22)) {
                setupState.stage = .passcodePrompt(standalone: false)
            }
        }
    }

    private func transitionToEnrollment() {
        coordinator.returnToTutorial(.welcome)
        withAnimation(.easeInOut(duration: 0.25)) {
            setupState.stage = .enrollment
        }
    }
}

// MARK: - Step 1: Native macOS Permissions Setup (`Form(.grouped)`)

private struct FirstLaunchPermissionsView: View {
    @Bindable var agent: LockScreenUnlockAgent
    let windowWidth: CGFloat
    let onMeasuredContentSize: (NSSize) -> Void
    let onContinue: () -> Void
    let onCancel: () -> Void

    @State private var showFinderHelper: Bool = false
    @State private var didCopyCameraResetCommand: Bool = false
    @State private var copyFeedbackTask: Task<Void, Never>? = nil
    @State private var didPromptAccessibilityOnce: Bool = false
    @State private var didAutoAdvance: Bool = false
    @State private var isViewVisible: Bool = false
    @State private var startedIncomplete: Bool = false
    @State private var measuredFormHeight: CGFloat = 152

    private var hasPermissionFooterHelper: Bool {
        agent.permissions.cameraState == .restricted
            || agent.permissions.cameraState == .denied
            || showsLegacyFinderHint
    }

    private var cameraReady: Bool {
        agent.permissions.cameraState.isGranted
    }

    private var accessibilityReady: Bool {
        agent.permissions.controlAccess.permitsLockScreenControl
    }

    private var showsLegacyFinderHint: Bool {
        if #available(macOS 27.3, *) { return false }
        return showFinderHelper && !accessibilityReady
    }

    private var requiresLoginItemApproval: Bool {
        agent.permissions.loginItemState == .requiresApproval
    }

    private var permissionsReady: Bool {
        cameraReady && accessibilityReady
    }

    private var shouldPollReadiness: Bool {
        isViewVisible && (!permissionsReady || requiresLoginItemApproval)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                NativeAppIconView(size: 64)

                Text(L10n.string("setup.permissions.title"))
                    .font(.system(size: 20, weight: .bold))
                    .multilineTextAlignment(.center)

                Text(L10n.string("setup.permissions.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
            }
            .padding(.top, 36)
            .padding(.bottom, 8)
            .padding(.horizontal, 28)

            Form {
                Section {
                    cameraRow
                    accessibilityRow
                    if requiresLoginItemApproval {
                        loginItemApprovalRow
                    }
                } footer: {
                    if hasPermissionFooterHelper {
                        VStack(alignment: .leading, spacing: 6) {
                            if agent.permissions.cameraState == .restricted {
                                Text(L10n.string("setup.permissions.camera.restrictedHint"))
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if agent.permissions.cameraState == .denied {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(L10n.string("setup.permissions.camera.deniedRecoveryHint"))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button(
                                        didCopyCameraResetCommand
                                            ? L10n.string("setup.permissions.camera.copiedResetCommandButton")
                                            : L10n.string("setup.permissions.camera.copyResetCommandButton")
                                    ) {
                                        copyCameraResetCommand()
                                    }
                                    .buttonStyle(.link)
                                }
                            }

                            if showsLegacyFinderHint {
                                HStack(spacing: 2) {
                                    Text(L10n.string("setup.permissions.accessibility.finderHintPrefix"))
                                        .foregroundStyle(.secondary)
                                    Button(L10n.string("setup.permissions.accessibility.revealInFinderLink")) {
                                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                                    }
                                    .buttonStyle(.link)
                                    Text(L10n.string("setup.permissions.accessibility.finderHintSuffix"))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .font(.system(size: 11.5))
                        .padding(.top, 2)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentSize.height
            } action: { _, newHeight in
                let clamped = max(120, ceil(newHeight))
                if abs(clamped - measuredFormHeight) >= 1 {
                    measuredFormHeight = clamped
                }
            }
            .frame(height: measuredFormHeight)

            Spacer(minLength: 8)

            Divider()

            HStack {
                Button(L10n.string("pane.dialog.cancelButton")) {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(L10n.string("setup.common.continueButton")) {
                    onContinue()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!permissionsReady)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: windowWidth)
        .onGeometryChange(for: CGFloat.self) { proxy in
            ceil(proxy.size.height)
        } action: { _, totalHeight in
            guard totalHeight >= 300 else { return }
            onMeasuredContentSize(NSSize(width: windowWidth, height: totalHeight))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            isViewVisible = true
            didAutoAdvance = false
            startedIncomplete = !permissionsReady
            Task {
                await agent.refreshReadinessState()
                if !permissionsReady {
                    startedIncomplete = true
                }
                checkAutoAdvanceIfAppropriate()
            }
        }
        .onDisappear {
            isViewVisible = false
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
        .task(id: shouldPollReadiness) {
            guard shouldPollReadiness else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { break }
                await agent.refreshReadinessState()
                checkAutoAdvanceIfAppropriate()
            }
        }
        .onChange(of: agent.permissions.cameraState) { _, newState in
            if newState != .denied {
                didCopyCameraResetCommand = false
                copyFeedbackTask?.cancel()
                copyFeedbackTask = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard isViewVisible else { return }
            Task {
                await agent.refreshReadinessState()
                checkAutoAdvanceIfAppropriate()
            }
        }
    }

    private func checkAutoAdvanceIfAppropriate() {
        guard isViewVisible, startedIncomplete, !didAutoAdvance, permissionsReady, !requiresLoginItemApproval else {
            return
        }
        didAutoAdvance = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard isViewVisible, permissionsReady else { return }
            onContinue()
        }
    }

    // MARK: - Grouped Permission Rows

    private var cameraRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "camera")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string("setup.permissions.camera.title"))
                    .font(.system(size: 13, weight: .medium))
                Text(L10n.string("setup.permissions.camera.subtitle"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 14)

            if cameraReady {
                allowedStatusLabel
            } else if agent.permissions.cameraState == .notDetermined {
                Button(L10n.string("setup.permissions.camera.allowButton")) {
                    Task {
                        let granted = await agent.permissions.requestCameraAccess()
                        await agent.refreshReadinessState(forcePublish: true)
                        agent.recordExternalAuditEvent(
                            event: "camera_permission_requested",
                            detail: "source=onboarding before=notDetermined after=\(agent.permissions.cameraState.rawValue) granted=\(granted)"
                        )
                        checkAutoAdvanceIfAppropriate()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(agent.permissions.isRequestingCameraAccess)
            } else {
                Button(L10n.string("setup.accessibility.openSettingsButton")) {
                    agent.permissions.openCameraPrivacySettings()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 3)
    }

    private var accessibilityRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "accessibility")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string(controlPermissionTitleKey))
                    .font(.system(size: 13, weight: .medium))
                Text(L10n.string(controlPermissionSubtitleKey))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 14)

            if accessibilityReady {
                allowedStatusLabel
            } else {
                Button(L10n.string("setup.accessibility.openSettingsButton")) {
                    if !didPromptAccessibilityOnce {
                        didPromptAccessibilityOnce = true
                        agent.permissions.requestAccessibilityPrompt()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(120))
                            agent.permissions.openAccessibilityPrivacySettings()
                        }
                    } else {
                        agent.permissions.openAccessibilityPrivacySettings()
                    }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showFinderHelper = true
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 3)
    }

    private var controlPermissionTitleKey: String {
        if #available(macOS 27.3, *) { return "protectionOverride.title" }
        return "setup.permissions.accessibility.title"
    }

    private var controlPermissionSubtitleKey: String {
        if #available(macOS 27.3, *) { return "protectionOverride.guidance" }
        return "setup.permissions.accessibility.subtitle"
    }

    private var loginItemApprovalRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "power")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.string("setup.permissions.loginItem.title"))
                    .font(.system(size: 13, weight: .medium))
                Text(L10n.string("setup.permissions.loginItem.subtitle"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 14)

            Button(L10n.string("setup.accessibility.openSettingsButton")) {
                agent.permissions.openLoginItemsSettings()
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 3)
    }

    private func copyCameraResetCommand() {
        let cmd = "tccutil reset Camera \(RecognizeMeSharedPaths.appBundleIdentifier)"
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(cmd, forType: .string)
        didCopyCameraResetCommand = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            didCopyCameraResetCommand = false
            copyFeedbackTask = nil
        }
    }

    private var allowedStatusLabel: some View {
        Label(L10n.string("setup.permissions.statusAllowed"), systemImage: "checkmark.circle.fill")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.green)
            .labelStyle(.titleAndIcon)
    }
}

// MARK: - Step 2 / Standalone: Native macOS Password Sheet

private struct NativePasscodePromptView: View {
    @Bindable var agent: LockScreenUnlockAgent
    let standalone: Bool
    let windowWidth: CGFloat
    let onMeasuredContentSize: (NSSize) -> Void
    let onShakeWindow: () -> Void
    let onCancel: () -> Void
    let onSuccess: () -> Void

    private enum PasswordFocusField: Hashable {
        case primary
        case confirm
    }

    @State private var passcodeDraft: String = ""
    @State private var passcodeConfirmDraft: String = ""
    @State private var requiresUnverifiedConfirmation: Bool = false
    @State private var isVerifying: Bool = false
    @State private var errorMessage: String? = nil
    @State private var warningMessage: String? = nil
    @State private var measuredFormHeight: CGFloat = 126
    @FocusState private var focusedField: PasswordFocusField?

    private var displayUserName: String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? NSUserName() : full
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                NativeAppIconView(size: 60)

                Text(L10n.string("setup.password.title"))
                    .font(.system(size: 19, weight: .bold))
                    .multilineTextAlignment(.center)

                Text(L10n.string("setup.password.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 404)
            }
            .padding(.top, 36)
            .padding(.horizontal, 28)
            .padding(.bottom, 6)

            Form {
                Section {
                    LabeledContent(L10n.string("setup.password.sheetUsernameLabel")) {
                        Text(displayUserName)
                            .foregroundStyle(.secondary)
                    }

                    SecureField(
                        L10n.string("setup.password.sheetPasswordLabel"),
                        text: $passcodeDraft,
                        prompt: Text(L10n.string("setup.password.prompt"))
                    )
                    .focused($focusedField, equals: .primary)
                    .disabled(isVerifying)
                    .onChange(of: passcodeDraft) { _, _ in
                        if requiresUnverifiedConfirmation {
                            passcodeConfirmDraft = ""
                            errorMessage = nil
                        }
                    }
                    .onSubmit {
                        if requiresUnverifiedConfirmation && passcodeConfirmDraft.isEmpty {
                            focusedField = .confirm
                        } else {
                            submitPassword()
                        }
                    }

                    if requiresUnverifiedConfirmation {
                        SecureField(
                            L10n.string("setup.password.confirmFieldLabel"),
                            text: $passcodeConfirmDraft,
                            prompt: Text(L10n.string("setup.password.prompt"))
                        )
                        .focused($focusedField, equals: .confirm)
                        .disabled(isVerifying)
                        .onSubmit { submitPassword() }
                    }
                } footer: {
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .padding(.top, 2)
                            .transition(.opacity)
                    } else if let warningMessage {
                        Label(warningMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                            .padding(.top, 2)
                            .transition(.opacity)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden)
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentSize.height
            } action: { _, newHeight in
                let clamped = max(108, ceil(newHeight))
                if abs(clamped - measuredFormHeight) >= 1 {
                    measuredFormHeight = clamped
                }
            }
            .frame(height: measuredFormHeight)

            Spacer(minLength: 6)

            Divider()

            HStack(spacing: 10) {
                Spacer()

                if isVerifying {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 4)
                }

                Button(L10n.string("pane.dialog.cancelButton")) {
                    passcodeDraft = ""
                    passcodeConfirmDraft = ""
                    requiresUnverifiedConfirmation = false
                    onCancel()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .disabled(isVerifying)

                Button(standalone ? L10n.string("setup.common.saveButton") : L10n.string("setup.common.continueButton")) {
                    submitPassword()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(passcodeDraft.isEmpty || (requiresUnverifiedConfirmation && passcodeConfirmDraft.isEmpty) || isVerifying)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: windowWidth)
        .onGeometryChange(for: CGFloat.self) { proxy in
            ceil(proxy.size.height)
        } action: { _, totalHeight in
            guard totalHeight >= 280 else { return }
            onMeasuredContentSize(NSSize(width: windowWidth, height: totalHeight))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            passcodeDraft = ""
            passcodeConfirmDraft = ""
            requiresUnverifiedConfirmation = false
            errorMessage = nil
            warningMessage = nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                focusedField = .primary
            }
        }
        .onDisappear {
            passcodeDraft = ""
            passcodeConfirmDraft = ""
        }
    }

    private func submitPassword() {
        let draft = passcodeDraft
        guard !draft.isEmpty, !isVerifying else { return }

        if requiresUnverifiedConfirmation {
            guard !passcodeConfirmDraft.isEmpty else {
                focusedField = .confirm
                return
            }
            guard draft == passcodeConfirmDraft else {
                passcodeConfirmDraft = ""
                withAnimation(.easeInOut(duration: 0.16)) {
                    errorMessage = L10n.string("setup.password.confirmMismatchError")
                }
                onShakeWindow()
                focusedField = .confirm
                return
            }
        }

        isVerifying = true
        errorMessage = nil

        Task { @MainActor in
            let verification = await Task.detached(priority: .userInitiated) {
                LocalLoginPasswordVerifier.verifyCurrentUserPassword(draft)
            }.value

            switch verification {
            case .incorrectPassword:
                passcodeDraft = ""
                passcodeConfirmDraft = ""
                requiresUnverifiedConfirmation = false
                warningMessage = nil
                isVerifying = false
                withAnimation(.easeInOut(duration: 0.16)) {
                    errorMessage = L10n.string("setup.password.incorrectError")
                }
                onShakeWindow()
                focusedField = .primary

            case .verificationUnavailable where !requiresUnverifiedConfirmation:
                isVerifying = false
                withAnimation(.easeInOut(duration: 0.16)) {
                    requiresUnverifiedConfirmation = true
                    warningMessage = L10n.string("setup.password.verifyUnavailableConfirmMessage")
                }
                focusedField = .confirm

            case .verified, .verificationUnavailable:
                do {
                    try await agent.saveEscrowedPasscode(draft)
                    passcodeDraft = ""
                    passcodeConfirmDraft = ""
                    requiresUnverifiedConfirmation = false
                    warningMessage = nil
                    isVerifying = false
                    onSuccess()
                } catch {
                    passcodeDraft = ""
                    passcodeConfirmDraft = ""
                    isVerifying = false
                    withAnimation(.easeInOut(duration: 0.16)) {
                        errorMessage = L10n.string("setup.escrow.writeFailed")
                    }
                    onShakeWindow()
                    focusedField = .primary
                }
            }
        }
    }
}

// MARK: - Native App Icon View (Uses Compiled `RecognizeMe.icon`)

private struct NativeAppIconView: View {
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
