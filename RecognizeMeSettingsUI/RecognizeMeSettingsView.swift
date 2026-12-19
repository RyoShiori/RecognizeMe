// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMeSettingsView.swift
//  RecognizeMeSettingsUI
//
//  Single-source-of-truth native macOS Settings view shared by BOTH settings hosts:
//    - Host A: `RecognizeMe.prefPane` inside macOS System Settings
//    - Host B: `/Applications/RecognizeMe Settings.app` standalone window
//
//  Grouped `Form` sections (identical across both hosts):
//    1. `Password` section: login password status and Change… / Remove actions.
//    2. `Face Recognition` section: enrolled circular Face slots, Add Face button,
//       toggles, and template evolution controls.
//    3. `Security & Permissions` section: failure limit, reauthentication, and permissions.
//    4. `About` section: View Project, Anti-Spoofing Model (Hugging Face), About Author, Diagnostics.
//    5. Footer bar: app & anti-spoofing model versions, Check for Updates…, and Uninstall….
//

import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class SettingsLayoutState {
    var isInnerScrollDisabled: Bool
    @ObservationIgnored var onMeasuredHeightChange: ((CGFloat) -> Void)?

    init(isInnerScrollDisabled: Bool = true) {
        self.isInnerScrollDisabled = isInnerScrollDisabled
    }
}

struct RecognizeMeSettingsView: View {
    @Bindable var model: SettingsViewModel
    let layoutState: SettingsLayoutState

    private var pendingDeleteFace: EnrolledFaceSlotSnapshot? {
        if case .deleteFace(let face) = model.pendingConfirmation {
            return face
        }
        return nil
    }

    var body: some View {
        Form {
            if let activationNotice = model.activationNotice,
               let message = model.activationNoticeMessage {
                ActivationNoticeSectionView(model: model, notice: activationNotice, message: message)
            }
            PasswordSectionView(model: model)
            FaceRecognitionSectionView(model: model)
            SecurityPermissionsSectionView(model: model)
            AboutSectionView(model: model)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollDisabled(layoutState.isInnerScrollDisabled)
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentSize.height
        } action: { _, newHeight in
            layoutState.onMeasuredHeightChange?(newHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.clear)
        .alert(
            L10n.string("pane.dialog.uninstall.title"),
            isPresented: $model.isUninstallConfirmPresented
        ) {
            Button(
                model.uninstallConfirmButtonTitle,
                role: .destructive
            ) {
                model.executeOrderedUninstall()
            }
            Button(L10n.string("pane.dialog.cancelButton"), role: .cancel) {}
        } message: {
            Text(model.uninstallConfirmMessage)
        }
        .alert(
            deleteFaceDialogTitle,
            isPresented: $model.isDeleteFaceConfirmPresented
        ) {
            if let face = pendingDeleteFace {
                Button(deleteFaceDialogButtonTitle(for: face), role: .destructive) {
                    model.deleteFace(face)
                }
            }
            Button(L10n.string("pane.dialog.cancelButton"), role: .cancel) {}
        } message: {
            Text(deleteFaceDialogMessage)
        }
        .alert(
            L10n.string("pane.dialog.removePassword.title"),
            isPresented: $model.isRemovePasswordConfirmPresented
        ) {
            Button(L10n.string("pane.dialog.removePassword.confirmButton"), role: .destructive) {
                model.clearEscrowSecret()
            }
            Button(L10n.string("pane.dialog.cancelButton"), role: .cancel) {}
        } message: {
            Text(L10n.string("pane.dialog.removePassword.message"))
        }
    }

    // MARK: - Confirmation Dialog Copy Helpers

    private var deleteFaceDialogTitle: String {
        guard let face = pendingDeleteFace else {
            return L10n.string("pane.dialog.removeFace.fallbackTitle")
        }
        switch face.role {
        case .primary:
            return L10n.string("pane.dialog.removeFace.primaryTitle")
        case .alternate:
            return L10n.string("pane.dialog.removeFace.alternateTitle")
        }
    }

    private func deleteFaceDialogButtonTitle(for face: EnrolledFaceSlotSnapshot) -> String {
        switch face.role {
        case .primary:
            return L10n.string("pane.dialog.removeFace.primaryConfirmButton")
        case .alternate:
            return L10n.string("pane.dialog.removeFace.alternateConfirmButton")
        }
    }

    private var deleteFaceDialogMessage: String {
        guard let face = pendingDeleteFace else {
            return L10n.string("pane.dialog.removeTemplates.message")
        }
        switch face.role {
        case .alternate:
            return L10n.string("pane.dialog.removeFace.alternateMessage")
        case .primary:
            if model.enrolledCount > 1 {
                return L10n.string("pane.dialog.removeFace.primaryPromotesAlternateMessage")
            }
            return L10n.string("pane.dialog.removeTemplates.message")
        }
    }
}

// MARK: - Section 0: Post-Update / Recovery Activation Notice

private struct ActivationNoticeSectionView: View {
    let model: SettingsViewModel
    let notice: SettingsViewModel.ActivationNotice
    let message: String

    var body: some View {
        Section {
            LabeledContent {
                switch notice {
                case .agentStopped:
                    Button(L10n.string("pane.activation.startAgentButton")) {
                        model.startResidentAgent()
                    }
                    .fixedSize()
                case .vaultUnavailable:
                    Button(L10n.string("enroll.action.tryAgain")) {
                        model.retryVaultLoad()
                    }
                    .disabled(model.isRetryingVault)
                    .fixedSize()
                case .lockedOut:
                    Button(L10n.string("pane.security.lockoutResetButton")) {
                        model.resetLockout()
                    }
                    .disabled(model.isResettingLockout)
                    .fixedSize()
                case .escrowReadFailed:
                    Button(L10n.string("pane.password.changeButton")) {
                        model.openPasscodeSetup()
                    }
                    .fixedSize()
                case .calibrationUnavailable:
                    EmptyView()
                }
            } label: {
                Label {
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }
}

// MARK: - Section 1: Password

private struct PasswordSectionView: View {
    let model: SettingsViewModel

    private var passwordRowDescription: String {
        if model.hasEscrowedSecret {
            return L10n.string("pane.password.statusSaved")
        }
        return L10n.string("pane.password.statusNotSaved")
    }

    var body: some View {
        Section {
            LabeledContent {
                HStack(spacing: 8) {
                    if model.hasEscrowedSecret {
                        Button(L10n.string("pane.password.changeButton")) {
                            model.openPasscodeSetup()
                        }
                        .fixedSize()
                        Button(L10n.string("pane.password.removeButton")) {
                            model.pendingConfirmation = .removePassword
                        }
                        .fixedSize()
                    } else {
                        Button(L10n.string("pane.password.setUpButton")) {
                            model.openPasscodeSetup()
                        }
                        .fixedSize()
                    }
                }
            } label: {
                if model.hasEscrowedSecret {
                    Text(passwordRowDescription)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Label {
                        Text(passwordRowDescription)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text(L10n.string("pane.password.sectionTitle"))
        }
    }
}

// MARK: - Section 2: Face Recognition

private struct FaceRecognitionSectionView: View {
    @Bindable var model: SettingsViewModel

    private var faceSectionSubtitle: String {
        if model.enrolledCount > RecognizeMeSharedPaths.maxEnrolledFaces {
            return L10n.format("pane.face.subtitleDuplicate", Int64(model.enrolledCount))
        }
        return L10n.string("pane.face.subtitle")
    }

    private func faceSlotTitle(for role: EnrolledFaceRole) -> String {
        switch role {
        case .primary:
            return L10n.string("pane.face.primarySlotTitle")
        case .alternate:
            return L10n.string("pane.face.alternateSlotTitle")
        }
    }

    private func evolutionRowLabel(for face: EnrolledFaceSlotSnapshot) -> String {
        if model.enrolledFaces.count <= 1 {
            return L10n.string("pane.face.evolvedTemplateLabel")
        }
        switch face.role {
        case .primary:
            return L10n.string("pane.face.primaryEvolutionLabel")
        case .alternate:
            return L10n.string("pane.face.alternateEvolutionLabel")
        }
    }

    var body: some View {
        Section {
            Toggle(
                L10n.string("pane.face.unlockToggle"),
                isOn: $model.agentEnabledSetting
            )

            Toggle(isOn: $model.delayUnlockAfterLockSetting) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("pane.face.delayUnlockToggle"))
                    Text(L10n.string("pane.face.delayUnlockSubtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!model.settings.agentEnabled)

            Picker(selection: $model.unlockDistanceSetting) {
                Text(L10n.string("pane.face.unlockDistanceClose")).tag(UnlockDistancePreset.close)
                Text(L10n.string("pane.face.unlockDistanceNormal")).tag(UnlockDistancePreset.normal)
                Text(L10n.string("pane.face.unlockDistanceAny")).tag(UnlockDistancePreset.any)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("pane.face.unlockDistanceLabel"))
                    Text(L10n.string("pane.face.unlockDistanceSubtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!model.settings.agentEnabled)

            Toggle(isOn: $model.edgeLightEnabledSetting) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("pane.face.edgeLightToggle"))
                    Text(L10n.string("pane.face.edgeLightSubtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!model.settings.agentEnabled)

            if model.loginItemState == "requiresApproval" {
                LabeledContent {
                    HStack(spacing: 8) {
                        Button(L10n.string("pane.face.openLoginItemsButton")) {
                            model.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                        .fixedSize()

                        Toggle(
                            L10n.string("pane.face.loginItemToggle"),
                            isOn: $model.loginItemEnabledSetting
                        )
                        .labelsHidden()
                    }
                } label: {
                    Text(L10n.string("pane.face.loginItemToggle"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Toggle(
                    L10n.string("pane.face.loginItemToggle"),
                    isOn: $model.loginItemEnabledSetting
                )
            }

            Toggle(
                L10n.string("pane.face.evolutionToggle"),
                isOn: $model.templateEvolutionEnabledSetting
            )

            if let approvedCamera = model.status?.approvedExternalCamera {
                LabeledContent {
                    Button(L10n.string("pane.password.removeButton"), role: .destructive) {
                        model.revokeExternalCameraApproval()
                    }
                    .disabled(model.isRevokingExternalCameraApproval)
                    .fixedSize()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.string("pane.face.externalCameraApproval"))
                        Text(approvedCamera.localizedName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let manufacturer = approvedCamera.manufacturer,
                           manufacturer != approvedCamera.localizedName {
                            Text(manufacturer)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if !model.dynamicFaces.isEmpty {
                ForEach(model.dynamicFaces) { face in
                    LabeledContent {
                        HStack(spacing: 8) {
                            Text(verbatim: "\(face.totalDynamicCount)/\(face.maxDynamicObservations)")
                                .foregroundStyle(Color.secondary)
                                .fixedSize()

                            Button(L10n.string("pane.face.restoreOriginalButton")) {
                                model.rollbackEvolution(for: face.userID)
                            }
                            .fixedSize()
                        }
                    } label: {
                        Text(evolutionRowLabel(for: face))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if model.hasDynamicObservations {
                LabeledContent {
                    HStack(spacing: 8) {
                        if model.totalDynamicObservationCount > 0 {
                            Text(verbatim: "\(model.totalDynamicObservationCount)/\(model.maxDynamicObservations)")
                                .foregroundStyle(Color.secondary)
                                .fixedSize()
                        }

                        Button(L10n.string("pane.face.restoreOriginalButton")) {
                            model.rollbackEvolution()
                        }
                        .fixedSize()
                    }
                } label: {
                    Text(L10n.string("pane.face.evolvedTemplateLabel"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("pane.face.sectionTitle"))

                Text(model.isVaultUnavailable ? L10n.string("pane.face.vaultUnavailable") : faceSectionSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // Centered circular Face slots (Primary + optional Alternate) + translucent "+" button directly on canvas
                HStack(alignment: .top, spacing: 32) {
                    Spacer(minLength: 0)

                    if model.isVaultUnavailable {
                        Button(L10n.string("enroll.action.tryAgain")) { model.retryVaultLoad() }
                            .disabled(model.isRetryingVault)
                    }

                    ForEach(model.enrolledFaces.prefix(RecognizeMeSharedPaths.maxEnrolledFaces)) { face in
                        let isAlternate = (face.role == .alternate)
                        EnrolledFaceSlotView(
                            title: faceSlotTitle(for: face.role),
                            helpText: L10n.string("pane.face.slotHelp"),
                            removeHelpText: isAlternate
                                ? L10n.string("pane.face.removeAlternateHelp")
                                : L10n.string("pane.face.removePrimaryHelp"),
                            onReenroll: { model.openReenrollFace(face) },
                            onRequestDelete: { model.pendingConfirmation = .deleteFace(face) }
                        )
                        .contextMenu {
                            Button(
                                isAlternate
                                    ? L10n.string("pane.face.reenrollAlternateMenu")
                                    : L10n.string("pane.face.reenrollPrimaryMenu")
                            ) {
                                model.openReenrollFace(face)
                            }
                            if face.hasDynamicObservations {
                                Button(L10n.string("pane.face.restoreOriginalMenu")) {
                                    model.rollbackEvolution(for: face.userID)
                                }
                            }
                            Divider()
                            Button(
                                isAlternate
                                    ? L10n.string("pane.face.removeAlternateMenu")
                                    : L10n.string("pane.face.removePrimaryMenu"),
                                role: .destructive
                            ) {
                                model.pendingConfirmation = .deleteFace(face)
                            }
                        }
                    }

                    if model.canOfferEnrollment && model.enrolledCount == 0 {
                        AddFaceSlotView(
                            title: L10n.string("pane.face.addFace"),
                            action: { model.openSetupWindow() }
                        )
                    } else if model.canOfferEnrollment && model.canAddAlternateFace {
                        AddFaceSlotView(
                            title: L10n.string("pane.face.addAlternateFace"),
                            action: { model.openAddAlternateFace() }
                        )
                    }

                    Spacer(minLength: 0)
                }
                .padding(.top, 14)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textCase(nil)
        }
    }
}

// MARK: - Section 3: Security & Permissions

private struct SecurityPermissionsSectionView: View {
    @Bindable var model: SettingsViewModel

    var body: some View {
        Section {
            Picker(
                L10n.string("pane.security.maxFailuresLabel"),
                selection: $model.maxFailedAttemptsSetting
            ) {
                ForEach(1...10, id: \.self) { count in
                    Text(L10n.format("pane.security.maxFailuresOption", Int64(count))).tag(count)
                }
            }

            if model.isLockedOut {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(model.lockoutReasonText)
                            .foregroundStyle(Color.orange)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L10n.string("pane.security.lockoutResetButton")) {
                            model.resetLockout()
                        }
                        .disabled(model.isResettingLockout)
                        .fixedSize()
                    }
                } label: {
                    Text(L10n.string("pane.security.lockoutLabel"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let message = model.lockoutResetMessage {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker(selection: $model.reauthTimeoutBucket) {
                Text(L10n.string("pane.security.reauthTimeoutOff")).tag(TimeInterval(0))
                Text(L10n.string("pane.security.reauthTimeout15Min")).tag(TimeInterval(900))
                Text(L10n.string("pane.security.reauthTimeout30Min")).tag(TimeInterval(1800))
                Text(L10n.string("pane.security.reauthTimeout45Min")).tag(TimeInterval(2700))
                Text(L10n.string("pane.security.reauthTimeout1Hour")).tag(TimeInterval(3600))
                Text(L10n.string("pane.security.reauthTimeout4Hours")).tag(TimeInterval(14400))
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("pane.security.reauthTimeoutLabel"))
                    Text(L10n.string("pane.security.reauthTimeoutSubtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if #available(macOS 27.3, *) {
                LabeledContent(L10n.string("setup.permissions.camera.title")) {
                    if model.cameraAuthorized {
                        Text(L10n.string("setup.permissions.statusAllowed")).foregroundStyle(.secondary)
                    } else {
                        Button(L10n.string("pane.security.cameraButton")) { model.requestOrOpenCameraPermission() }
                    }
                }
                LabeledContent {
                    if model.controlPermissionNotice == nil {
                        Text(L10n.string("setup.permissions.statusAllowed")).foregroundStyle(.secondary)
                    } else {
                        Button(L10n.string("setup.accessibility.openSettingsButton")) {
                            model.openAccessibilityPrivacySettings()
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.string("protectionOverride.title"))
                        if let message = model.controlPermissionNotice {
                            Text(message)
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(model.controlPermissionGuidance)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } else {
                LabeledContent {
                    HStack(spacing: 8) {
                        if model.cameraAuthorized && model.accessibilityTrusted {
                            Text(L10n.string("pane.security.permissionsGranted"))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            if !model.cameraAuthorized {
                                Button(L10n.string("pane.security.cameraButton")) {
                                    model.requestOrOpenCameraPermission()
                                }
                                .fixedSize()
                            }
                            if !model.accessibilityTrusted {
                                Button(L10n.string("pane.security.accessibilityButton")) {
                                    model.openAccessibilityPrivacySettings()
                                }
                                .fixedSize()
                            }
                        }
                    }
                } label: {
                    Text(L10n.string("pane.security.permissionsLabel"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.string("pane.security.sectionTitle"))

                Text(L10n.string("pane.security.subtitle"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textCase(nil)
        }
    }
}

// MARK: - Section 4: About & Footer

private struct AboutSectionView: View {
    let model: SettingsViewModel

    var body: some View {
        Section {
            SettingsExternalLinkRow(
                title: L10n.string("pane.about.viewProject"),
                displayLabel: SettingsViewModel.projectRepositoryDisplayLabel,
                destinationURL: SettingsViewModel.projectRepositoryURL,
                copyLinkTitle: L10n.string("pane.about.copyLink"),
                onOpen: { model.openProjectRepository() },
                onCopyLink: { model.copyLinkToPasteboard(SettingsViewModel.projectRepositoryURL) }
            )

            SettingsExternalLinkRow(
                title: L10n.string("pane.security.antiSpoofModelLabel"),
                displayLabel: model.antiSpoofModelRepositoryDisplayLabel,
                destinationURL: model.antiSpoofModelRepositoryURL,
                copyLinkTitle: L10n.string("pane.about.copyLink"),
                onOpen: { model.openAntiSpoofModelRepository() },
                onCopyLink: { model.copyLinkToPasteboard(model.antiSpoofModelRepositoryURL) }
            )

            SettingsExternalLinkRow(
                title: L10n.string("pane.about.aboutAuthor"),
                displayLabel: SettingsViewModel.authorProfileDisplayLabel,
                destinationURL: SettingsViewModel.authorProfileURL,
                copyLinkTitle: L10n.string("pane.about.copyLink"),
                onOpen: { model.openAuthorProfile() },
                onCopyLink: { model.copyLinkToPasteboard(SettingsViewModel.authorProfileURL) }
            )

            LabeledContent {
                Button(L10n.string("pane.about.exportLogsButton")) {
                    model.exportDiagnosticLogs()
                }
                .disabled(model.isPerformingUninstall || model.isExportingDiagnostics)
                .fixedSize()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("pane.about.diagnosticsLabel"))
                    Text(L10n.string("pane.about.diagnosticsSubtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text(L10n.string("pane.about.sectionTitle"))
        } footer: {
            SettingsFooterView(model: model)
        }
    }
}

private struct SettingsFooterView: View {
    let model: SettingsViewModel

    private var actionButtons: some View {
        HStack(spacing: 8) {
            Button(L10n.string("pane.footer.checkForUpdatesButton")) {
                model.checkForUpdates()
            }
            .disabled(model.isPerformingUninstall || model.isCheckingForUpdates)
            .fixedSize()

            Button(L10n.string("pane.footer.uninstallButton"), role: .destructive) {
                model.pendingConfirmation = .uninstall
            }
            .disabled(model.isPerformingUninstall)
            .fixedSize()
        }
    }

    @ViewBuilder
    private func versionMetadata(wraps: Bool) -> some View {
        let appVersion = Text(L10n.format("pane.footer.version", model.appVersionDisplay))
            .font(.caption)
            .foregroundStyle(.tertiary)
        let modelVersion = Text(L10n.format("pane.footer.antiSpoofModelVersion", model.antiSpoofModelVersionDisplay))
            .font(.caption)
            .foregroundStyle(model.isAntiSpoofModelManifestLoaded ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.orange))

        if wraps {
            VStack(alignment: .leading, spacing: 2) {
                appVersion.fixedSize(horizontal: false, vertical: true)
                modelVersion.fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                appVersion.lineLimit(1)
                modelVersion.lineLimit(1)
            }
            .fixedSize()
        }
    }

    var body: some View {
        // Clean boxless footer bar directly on the settings canvas.
        // Uses `ViewThatFits` so compact locales keep metadata and buttons side-by-side while
        // verbose locales (e.g. Russian, German, French) place action buttons on their own full-width
        // row so neither buttons nor version strings truncate at 500 pt width.
        VStack(alignment: .leading, spacing: 8) {
            if let banner = model.statusBannerMessage {
                Text(banner)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 0) {
                    versionMetadata(wraps: false)
                    Spacer(minLength: 12)
                    actionButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        actionButtons
                    }

                    versionMetadata(wraps: true)
                }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Isolated Leaf Hover Slots (Never Invalidate Root Form Layout)

private struct EnrolledFaceSlotView: View {
    let title: String
    let helpText: String
    let removeHelpText: String
    let onReenroll: () -> Void
    let onRequestDelete: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .topTrailing) {
                CircularFaceVectorView(size: 38, tint: Color.primary.opacity(0.75), strokeWeightScale: 0.92)
                    .equatable()
                    .frame(width: 40, height: 40)

                if isHovered {
                    Button(action: onRequestDelete) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .offset(x: 4, y: -4)
                    .help(removeHelpText)
                }
            }

            Text(title)
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.88))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(perform: onReenroll)
        .help(helpText)
    }
}

private struct AddFaceSlotView: View {
    let title: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                ZStack {
                    Circle()
                        .fill(Color.primary.opacity(isHovered ? 0.22 : 0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.85))
                }

                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.88))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct SettingsExternalLinkRow: View {
    let title: String
    let displayLabel: String
    let destinationURL: String
    let copyLinkTitle: String
    let onOpen: () -> Void
    let onCopyLink: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(.primary)
                    .layoutPriority(1)

                Spacer(minLength: 12)

                HStack(spacing: 5) {
                    Text(displayLabel)
                        .foregroundStyle(isHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isHovered ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SettingsExternalLinkButtonStyle())
        .pointerStyle(.link)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button(copyLinkTitle, action: onCopyLink)
        }
        .help(destinationURL)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isLink)
    }
}

private struct SettingsExternalLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1.0)
    }
}
