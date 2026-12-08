// SPDX-License-Identifier: GPL-3.0-only
//
//  ExternalCameraConfirmationView.swift
//  RecognizeMe
//
//  In-app consent screen shown before using a physical external camera.
//

import SwiftUI

struct ExternalCameraConfirmationView: View {
    /// Resolved copy bundle used by standalone layout verification outside `.app` bundles.
    struct Copy: Equatable, Sendable {
        let title: String
        let message: String
        let securityWarning: String
        let useButtonTitle: String
        let cancelButtonTitle: String
    }

    let identity: CameraDeviceIdentity?
    let language: AppLocaleOverride?
    let onUseCamera: () -> Void
    let onCancel: () -> Void
    var copyOverride: Copy? = nil

    private static let horizontalPadding: CGFloat = 36.0
    private static let sectionSpacing: CGFloat = 12.0

    private var resolvedCopy: Copy {
        copyOverride ?? Copy(
            title: CaptureStrings.externalCameraConfirmationTitle(language: language),
            message: CaptureStrings.externalCameraConfirmationMessage(language: language),
            securityWarning: CaptureStrings.externalCameraSecurityWarning(language: language),
            useButtonTitle: CaptureStrings.externalCameraUseButton(language: language),
            cancelButtonTitle: CaptureStrings.externalCameraCancelButton(language: language)
        )
    }

    var body: some View {
        let copy = resolvedCopy
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 40, weight: .regular))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .padding(.top, 24)
                        .padding(.bottom, 10)
                        .accessibilityHidden(true)

                    Text(copy.title)
                        .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .accessibilityAddTraits(.isHeader)

                    if let identity {
                        VStack(spacing: 2) {
                            Text(identity.localizedName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .labelColor))
                            if let manufacturer = identity.manufacturer,
                               manufacturer != identity.localizedName {
                                Text(manufacturer)
                                    .font(.system(size: 12, weight: .regular))
                                    .foregroundStyle(Color.secondary)
                            }
                            if !identity.modelID.isEmpty,
                               identity.modelID != identity.localizedName,
                               identity.modelID != identity.manufacturer {
                                Text(identity.modelID)
                                    .font(.system(size: 12, weight: .regular))
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.25))
                        )
                        .padding(.top, Self.sectionSpacing)
                        .textSelection(.enabled)
                    }

                    Text(copy.message)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.top, Self.sectionSpacing)

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)

                        Text(copy.securityWarning)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.orange.opacity(0.11))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
                    )
                    .padding(.top, Self.sectionSpacing)
                    .padding(.bottom, 8)
                }
                .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Self.horizontalPadding)
            }
            .scrollIndicators(.visible)

            VStack(alignment: .center, spacing: 12) {
                FullWidthPillButton(
                    title: copy.useButtonTitle,
                    isProminent: true,
                    action: onUseCamera
                )

                FullWidthPillButton(
                    title: copy.cancelButtonTitle,
                    isProminent: false,
                    action: onCancel
                )
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 16)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).ignoresSafeArea())
        .clipped()
    }
}
