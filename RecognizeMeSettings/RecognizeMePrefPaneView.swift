// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMePrefPaneView.swift
//  RecognizeMeSettings (RecognizeMe.prefPane)
//
//  Native macOS System Settings preference pane using SwiftUI's grouped `Form`:
//    1. `Password` section: login password status and Change… / Remove actions.
//    2. `Face Recognition` section: enrolled circular Face slots, Add Face button,
//       toggles, and template evolution controls.
//    3. `Security & Permissions` section: failure limit, idle timeout, and permissions.
//    4. `About` section: View Project, Anti-Spoofing Model (Hugging Face), and About Author links.
//    5. Footer bar: app & anti-spoofing model versions, Check for Updates…, and Uninstall….
//
//  Inner scrolling stays disabled whenever the Form fits inside the ViewBridge pane bounds
//  so System Settings' outer `ScrollView` owns scrolling; it automatically enables only as a
//  safety fallback if dynamic content grows taller than the host-allocated ViewBridge frame.
//

import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class PrefPaneLayoutState {
    var isInnerScrollDisabled: Bool = true
}

struct RecognizeMePrefPaneView: View {
    @Bindable var model: PrefPaneViewModel
    @Bindable var layoutState: PrefPaneLayoutState
    let onMeasuredHeightChange: (CGFloat) -> Void

    private var isUninstallConfirmPresented: Binding<Bool> {
        Binding(
            get: { model.pendingConfirmation == .uninstall },
            set: { presented in
                if !presented && model.pendingConfirmation == .uninstall {
                    model.pendingConfirmation = nil
                }
            }
        )
    }

    private var isDeleteFaceConfirmPresented: Binding<Bool> {
        Binding(
            get: {
                if case .deleteFace = model.pendingConfirmation { return true }
                return false
            },
            set: { presented in
                if !presented, case .deleteFace = model.pendingConfirmation {
                    model.pendingConfirmation = nil
                }
            }
        )
    }

    private var pendingDeleteFace: EnrolledFaceSlotSnapshot? {
        if case .deleteFace(let face) = model.pendingConfirmation {
            return face
        }
        return nil
    }

    private var isClearTemplatesConfirmPresented: Binding<Bool> {
        Binding(
            get: { model.pendingConfirmation == .clearTemplates },
            set: { presented in
                if !presented && model.pendingConfirmation == .clearTemplates {
                    model.pendingConfirmation = nil
                }
            }
        )
    }

    private var isRemovePasswordConfirmPresented: Binding<Bool> {
        Binding(
            get: { model.pendingConfirmation == .removePassword },
            set: { presented in
                if !presented && model.pendingConfirmation == .removePassword {
                    model.pendingConfirmation = nil
                }
            }
        )
    }

    var body: some View {
        Form {
            // MARK: - Section 1: Password
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if model.hasEscrowedSecret {
                            Button(L10n.string("pane.password.changeButton")) {
                                model.openPasscodeSetup()
                            }
                            Button(L10n.string("pane.password.removeButton")) {
                                model.pendingConfirmation = .removePassword
                            }
                        } else {
                            Button(L10n.string("pane.password.setUpButton")) {
                                model.openPasscodeSetup()
                            }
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

            // MARK: - Section 2: Face Recognition
            Section {
                Toggle(
                    L10n.string("pane.face.unlockToggle"),
                    isOn: Binding(
                        get: { model.settings.agentEnabled },
                        set: { model.setAgentEnabled($0) }
                    )
                )

                Toggle(
                    isOn: Binding(
                        get: { model.settings.delayUnlockAfterLock },
                        set: { model.setDelayUnlockAfterLock($0) }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.string("pane.face.delayUnlockToggle"))
                        Text(L10n.string("pane.face.delayUnlockSubtitle"))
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

                            Toggle(
                                L10n.string("pane.face.loginItemToggle"),
                                isOn: Binding(
                                    get: { model.isLoginItemEnabled },
                                    set: { model.setLoginItemEnabled($0) }
                                )
                            )
                            .labelsHidden()
                        }
                    } label: {
                        Text(L10n.string("pane.face.loginItemToggle"))
                    }
                } else {
                    Toggle(
                        L10n.string("pane.face.loginItemToggle"),
                        isOn: Binding(
                            get: { model.isLoginItemEnabled },
                            set: { model.setLoginItemEnabled($0) }
                        )
                    )
                }

                Toggle(
                    L10n.string("pane.face.evolutionToggle"),
                    isOn: Binding(
                        get: { model.settings.templateEvolutionEnabled },
                        set: { model.setTemplateEvolutionEnabled($0) }
                    )
                )

                Picker(
                    L10n.string("pane.face.driftFloorLabel"),
                    selection: Binding(
                        get: { roundedFloorBucket(model.settings.templateEvolutionDriftFloor) },
                        set: { model.setDriftFloor($0) }
                    )
                ) {
                    Text(L10n.string("pane.face.driftFloorRelaxed")).tag(Float(0.80))
                    Text(L10n.string("pane.face.driftFloorRecommended")).tag(Float(0.85))
                    Text(L10n.string("pane.face.driftFloorStrict")).tag(Float(0.90))
                }
                .disabled(!model.settings.templateEvolutionEnabled)

                if !model.evolvedFaces.isEmpty {
                    ForEach(model.evolvedFaces) { face in
                        LabeledContent(evolutionRowLabel(for: face)) {
                            HStack(spacing: 8) {
                                Text(L10n.format(
                                    "pane.face.evolvedTemplateValue",
                                    Int64(face.evolutionVersion),
                                    Double(face.globalCosineToOriginal)
                                ))
                                .foregroundStyle(face.driftFloorReached ? Color.orange : Color.secondary)

                                Button(L10n.string("pane.face.restoreOriginalButton")) {
                                    model.rollbackEvolution(for: face.userID)
                                }
                            }
                        }
                    }
                } else if model.hasEvolvedTemplate {
                    LabeledContent(L10n.string("pane.face.evolvedTemplateLabel")) {
                        HStack(spacing: 8) {
                            Text(L10n.format(
                                "pane.face.evolvedTemplateValue",
                                Int64(model.evolutionVersion),
                                Double(model.globalCosineToOriginal)
                            ))
                            .foregroundStyle(model.driftFloorReached ? Color.orange : Color.secondary)

                            Button(L10n.string("pane.face.restoreOriginalButton")) {
                                model.rollbackEvolution()
                            }
                        }
                    }
                }
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.string("pane.face.sectionTitle"))

                    Text(faceSectionSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Centered circular Face slots (Primary + optional Alternate) + translucent "+" button directly on canvas
                    HStack(alignment: .top, spacing: 44) {
                        Spacer(minLength: 0)

                        ForEach(Array(model.enrolledFaces.prefix(RecognizeMeSharedPaths.maxEnrolledFaces))) { face in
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
                                if face.hasEvolvedTemplate {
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

                        if model.enrolledCount == 0 {
                            AddFaceSlotView(
                                title: L10n.string("pane.face.addFace"),
                                action: { model.openSetupWindow() }
                            )
                        } else if model.canAddAlternateFace {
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

            // MARK: - Section 3: Security & Permissions
            Section {
                Picker(
                    L10n.string("pane.security.maxFailuresLabel"),
                    selection: Binding(
                        get: { min(10, max(1, model.settings.maxFailedAttempts)) },
                        set: { model.setMaxFailedAttempts($0) }
                    )
                ) {
                    ForEach(1...10, id: \.self) { count in
                        Text(L10n.format("pane.security.maxFailuresOption", Int64(count))).tag(count)
                    }
                }

                if model.isLockedOut {
                    LabeledContent(L10n.string("pane.security.lockoutLabel")) {
                        HStack(spacing: 8) {
                            Text(model.lockoutReasonText)
                                .foregroundStyle(Color.orange)
                            Button(L10n.string("pane.security.lockoutResetButton")) {
                                model.resetLockout()
                            }
                        }
                    }
                }

                Picker(
                    selection: Binding(
                        get: { roundedReauthTimeoutBucket(model.settings.reauthTimeoutSeconds) },
                        set: { model.setReauthTimeout($0) }
                    )
                ) {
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

                Picker(
                    L10n.string("pane.security.idleTimeoutLabel"),
                    selection: Binding(
                        get: { roundedTimeoutBucket(model.settings.idleTimeoutSeconds) },
                        set: { model.setIdleTimeout($0) }
                    )
                ) {
                    Text(L10n.string("pane.security.idleTimeout1Min")).tag(TimeInterval(60))
                    Text(L10n.string("pane.security.idleTimeout2Min")).tag(TimeInterval(120))
                    Text(L10n.string("pane.security.idleTimeout5Min")).tag(TimeInterval(300))
                }

                LabeledContent(L10n.string("pane.security.permissionsLabel")) {
                    HStack(spacing: 8) {
                        if model.cameraAuthorized && model.accessibilityTrusted {
                            Text(L10n.string("pane.security.permissionsGranted"))
                                .foregroundStyle(.secondary)
                        } else {
                            if !model.cameraAuthorized {
                                Button(L10n.string("pane.security.cameraButton")) {
                                    model.openCameraPrivacySettings()
                                }
                            }
                            if !model.accessibilityTrusted {
                                Button(L10n.string("pane.security.accessibilityButton")) {
                                    model.openAccessibilityPrivacySettings()
                                }
                            }
                        }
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

            // MARK: - Section 4: About
            Section {
                SettingsExternalLinkRow(
                    title: L10n.string("pane.about.viewProject"),
                    displayLabel: PrefPaneViewModel.projectRepositoryDisplayLabel,
                    destinationURL: PrefPaneViewModel.projectRepositoryURL,
                    copyLinkTitle: L10n.string("pane.about.copyLink"),
                    onOpen: { model.openProjectRepository() },
                    onCopyLink: { model.copyLinkToPasteboard(PrefPaneViewModel.projectRepositoryURL) }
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
                    displayLabel: PrefPaneViewModel.authorProfileDisplayLabel,
                    destinationURL: PrefPaneViewModel.authorProfileURL,
                    copyLinkTitle: L10n.string("pane.about.copyLink"),
                    onOpen: { model.openAuthorProfile() },
                    onCopyLink: { model.copyLinkToPasteboard(PrefPaneViewModel.authorProfileURL) }
                )
            } header: {
                Text(L10n.string("pane.about.sectionTitle"))
            } footer: {
                // Clean boxless footer bar directly on the System Settings canvas
                VStack(alignment: .leading, spacing: 8) {
                    if let banner = model.statusBannerMessage {
                        Text(banner)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Text(L10n.format("pane.footer.version", model.appVersionDisplay))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)

                            Text(L10n.format("pane.footer.antiSpoofModelVersion", model.antiSpoofModelVersionDisplay))
                                .font(.caption)
                                .foregroundStyle(model.isAntiSpoofModelManifestLoaded ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.orange))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 12)

                        Button(L10n.string("pane.footer.checkForUpdatesButton")) {
                            model.checkForUpdates()
                        }
                        .disabled(model.isPerformingUninstall)

                        Button(L10n.string("pane.footer.uninstallButton"), role: .destructive) {
                            model.pendingConfirmation = .uninstall
                        }
                        .disabled(model.isPerformingUninstall)
                    }
                    .padding(.top, 8)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollDisabled(layoutState.isInnerScrollDisabled)
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentSize.height
        } action: { _, newHeight in
            onMeasuredHeightChange(newHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.clear)
        .alert(
            L10n.string("pane.dialog.uninstall.title"),
            isPresented: isUninstallConfirmPresented
        ) {
            Button(
                L10n.string("pane.dialog.uninstall.confirmButton"),
                role: .destructive
            ) {
                model.executeOrderedUninstall()
            }
            Button(L10n.string("pane.dialog.cancelButton"), role: .cancel) {}
        } message: {
            Text(L10n.string("pane.dialog.uninstall.message"))
        }
        .alert(
            deleteFaceDialogTitle,
            isPresented: isDeleteFaceConfirmPresented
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
            L10n.string("pane.dialog.removeTemplates.title"),
            isPresented: isClearTemplatesConfirmPresented
        ) {
            Button(L10n.string("pane.dialog.removeTemplates.confirmButton"), role: .destructive) {
                model.clearTemplates()
            }
            Button(L10n.string("pane.dialog.cancelButton"), role: .cancel) {}
        } message: {
            Text(L10n.string("pane.dialog.removeTemplates.message"))
        }
        .alert(
            L10n.string("pane.dialog.removePassword.title"),
            isPresented: isRemovePasswordConfirmPresented
        ) {
            Button(L10n.string("pane.dialog.removePassword.confirmButton"), role: .destructive) {
                model.clearEscrowSecret()
            }
            Button(L10n.string("pane.dialog.cancelButton"), role: .cancel) {}
        } message: {
            Text(L10n.string("pane.dialog.removePassword.message"))
        }
    }

    // MARK: - Copy & Value Helpers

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

    private var passwordRowDescription: String {
        if model.hasEscrowedSecret {
            return L10n.string("pane.password.statusSaved")
        }
        return L10n.string("pane.password.statusNotSaved")
    }

    private var faceSectionSubtitle: String {
        if model.enrolledCount > RecognizeMeSharedPaths.maxEnrolledFaces {
            return L10n.format("pane.face.subtitleDuplicate", Int64(model.enrolledCount))
        }
        return L10n.string("pane.face.subtitle")
    }

    private func roundedFloorBucket(_ value: Float) -> Float {
        if value <= 0.825 { return 0.80 }
        if value >= 0.875 { return 0.90 }
        return 0.85
    }

    private func roundedTimeoutBucket(_ value: TimeInterval) -> TimeInterval {
        if value <= 90 { return 60 }
        if value >= 210 { return 300 }
        return 120
    }

    private func roundedReauthTimeoutBucket(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite, value > 0 else { return 0 }
        let presets: [TimeInterval] = [900, 1800, 2700, 3600, 14400]
        return presets.min(by: { abs($0 - value) < abs($1 - value) }) ?? 2700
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
