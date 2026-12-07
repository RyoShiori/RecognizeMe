// SPDX-License-Identifier: GPL-3.0-only
//
//  ExternalCameraConfirmationView.swift
//  RecognizeMe
//
//  In-app consent screen shown before using a physical external camera.
//

import SwiftUI

struct ExternalCameraConfirmationView: View {
    let identity: CameraDeviceIdentity?
    let language: AppLocaleOverride?
    let onUseCamera: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 72, weight: .regular))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .frame(maxWidth: .infinity)
                        .frame(height: TutorialLayoutConstants.iconContainerHeight)
                        .padding(.top, TutorialLayoutConstants.iconPaddingTop)
                        .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)
                        .accessibilityHidden(true)

                    Text(CaptureStrings.externalCameraConfirmationTitle(language: language))
                        .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .accessibilityAddTraits(.isHeader)

                    if let identity {
                        VStack(spacing: 3) {
                            Text(identity.localizedName)
                                .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .semibold))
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
                        .padding(.top, TutorialLayoutConstants.titleMessageSpacing)
                        .textSelection(.enabled)
                    }

                    Text(CaptureStrings.externalCameraConfirmationMessage(language: language))
                        .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                        .foregroundStyle(Color(nsColor: .gray))
                        .padding(.top, TutorialLayoutConstants.titleMessageSpacing)

                    Text(CaptureStrings.externalCameraSecurityWarning(language: language))
                        .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.top, TutorialLayoutConstants.titleMessageSpacing)
                }
                .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            }
            .scrollIndicators(.hidden)

            VStack(alignment: .center, spacing: TutorialLayoutConstants.buttonsVerticalSpacing) {
                FullWidthPillButton(
                    title: CaptureStrings.externalCameraUseButton(language: language),
                    isProminent: true,
                    action: onUseCamera
                )

                FullWidthPillButton(
                    title: CaptureStrings.externalCameraCancelButton(language: language),
                    isProminent: false,
                    action: onCancel
                )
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
