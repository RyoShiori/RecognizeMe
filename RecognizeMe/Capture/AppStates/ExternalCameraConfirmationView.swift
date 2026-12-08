// SPDX-License-Identifier: GPL-3.0-only
//
//  ExternalCameraConfirmationView.swift
//  RecognizeMe
//
//  In-app consent screen shown before using a physical external camera,
//  matching the Onboarding enrollment flow visual language and `FullWidthPillButton` controls.
//

import SwiftUI

struct ExternalCameraConfirmationView: View {
    /// Resolved copy bundle used by standalone layout verification outside `.app` bundles.
    struct Copy: Equatable, Sendable {
        let title: String
        let message: String
        let useButtonTitle: String
        let cancelButtonTitle: String
    }

    let identity: CameraDeviceIdentity?
    let language: AppLocaleOverride?
    let onUseCamera: () -> Void
    let onCancel: () -> Void
    var copyOverride: Copy? = nil

    @Environment(\.colorScheme) private var colorScheme

    private static let paragraphSpacing: CGFloat = 10.0

    private var resolvedCopy: Copy {
        copyOverride ?? Copy(
            title: CaptureStrings.externalCameraConfirmationTitle(language: language),
            message: CaptureStrings.externalCameraConfirmationMessage(language: language),
            useButtonTitle: CaptureStrings.externalCameraUseButton(language: language),
            cancelButtonTitle: CaptureStrings.externalCameraCancelButton(language: language)
        )
    }

    /// Visible device-card lines: strictly device name + optional manufacturer (never technical IDs).
    var displayedDeviceLines: [String] {
        guard let identity else { return [] }
        var lines = [identity.localizedName]
        if let manufacturer = identity.manufacturer,
           manufacturer != identity.localizedName {
            lines.append(manufacturer)
        }
        return lines
    }

    private var paragraphs: [String] {
        resolvedCopy.message
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        let copy = resolvedCopy
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 56, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 84)
                        .padding(.top, 24)
                        .padding(.bottom, 12)
                        .accessibilityHidden(true)

                    Text(copy.title)
                        .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)

                    if !displayedDeviceLines.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(displayedDeviceLines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: index == 0 ? 13.5 : 12, weight: index == 0 ? .semibold : .regular))
                                    .foregroundStyle(index == 0 ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.75)
                        )
                        .padding(.top, 18)
                    }

                    VStack(alignment: .leading, spacing: Self.paragraphSpacing) {
                        ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph)
                                .font(.body)
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 16)
                    .padding(.bottom, 8)
                }
                .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            }
            .scrollIndicators(.visible)
            .scrollBounceBehavior(.basedOnSize)

            VStack(alignment: .center, spacing: TutorialLayoutConstants.buttonsVerticalSpacing) {
                FullWidthPillButton(
                    title: copy.useButtonTitle,
                    isProminent: true,
                    action: onUseCamera
                )
                .keyboardShortcut(.defaultAction)

                FullWidthPillButton(
                    title: copy.cancelButtonTitle,
                    isProminent: false,
                    action: onCancel
                )
                .keyboardShortcut(.cancelAction)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, TutorialLayoutConstants.buttonsTopPadding)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).ignoresSafeArea())
        .clipped()
    }
}
