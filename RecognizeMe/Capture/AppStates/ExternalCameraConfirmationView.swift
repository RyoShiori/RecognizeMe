// SPDX-License-Identifier: GPL-3.0-only
//
//  ExternalCameraConfirmationView.swift
//  RecognizeMe
//
//  In-app consent screen shown before using a physical external camera.
//

import SwiftUI

struct ExternalCameraConfirmationView: View {
    let isSaving: Bool
    let saveFailed: Bool
    let language: AppLocaleOverride?
    let onUseCamera: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "camera.fill")
                .font(.system(size: 72, weight: .regular))
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(maxWidth: .infinity)
                .frame(height: TutorialLayoutConstants.iconContainerHeight)
                .padding(.top, TutorialLayoutConstants.iconPaddingTop)
                .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                Text(CaptureStrings.externalCameraConfirmationTitle(language: language))
                    .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)

                Text(
                    saveFailed
                        ? CaptureStrings.externalCameraApprovalSaveError(language: language)
                        : CaptureStrings.externalCameraConfirmationMessage(language: language)
                )
                .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                .foregroundStyle(Color(nsColor: .gray))
                .padding(.top, TutorialLayoutConstants.titleMessageSpacing)
            }
            .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)

            Spacer(minLength: 0)

            VStack(alignment: .center, spacing: TutorialLayoutConstants.buttonsVerticalSpacing) {
                FullWidthPillButton(
                    title: CaptureStrings.externalCameraContinueButton(language: language),
                    isProminent: true,
                    prominentColor: .red,
                    action: onUseCamera
                )
                .disabled(isSaving)
                .accessibilityHint(CaptureStrings.externalCameraUseButton(language: language))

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
