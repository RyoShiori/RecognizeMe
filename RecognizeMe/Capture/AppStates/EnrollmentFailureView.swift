// SPDX-License-Identifier: GPL-3.0-only
//
//  EnrollmentFailureView.swift
//  RecognizeMe
//
//  Full-page failure recovery screen shown in the App window when camera startup fails,
//  permission is denied, or verification times out, after the Notch Black Panel retracts.
//

import SwiftUI

struct EnrollmentFailureView: View {
    let reason: EnrollmentFailureReason
    var showsCameraIcon: Bool = false
    var language: AppLocaleOverride? = nil
    var onTryAgain: () -> Void = {}
    var onCancel: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            if showsCameraIcon {
                Image(systemName: "camera.fill")
                    .font(.system(size: 72, weight: .regular))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .frame(maxWidth: .infinity)
                    .frame(height: TutorialLayoutConstants.iconContainerHeight)
                    .padding(.top, TutorialLayoutConstants.iconPaddingTop)
                    .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)
                    .accessibilityHidden(true)
            } else {
                FaceGlyphView(
                    state: .welcomeResting,
                    sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight)
                )
                .frame(maxWidth: .infinity)
                .frame(height: TutorialLayoutConstants.iconContainerHeight)
                .padding(.top, TutorialLayoutConstants.iconPaddingTop)
                .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)
            }

            VStack(alignment: .center, spacing: 0) {
                Text(CaptureStrings.failureTitle(reason: reason, language: language))
                    .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)

                Text(CaptureStrings.failureMessage(reason: reason, language: language))
                    .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                    .foregroundStyle(Color(nsColor: .gray))
                    .padding(.top, 8)

                if reason == .cameraPermissionDenied {
                    Text(CaptureStrings.cameraPermissionHint(language: language))
                        .font(.system(size: 13.0, weight: .regular))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.top, 14)
                }
            }
            .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)

            Spacer(minLength: 0)

            VStack(alignment: .center, spacing: TutorialLayoutConstants.buttonsVerticalSpacing) {
                FullWidthPillButton(
                    title: CaptureStrings.tryAgainButtonTitle(language: language),
                    isProminent: true,
                    action: onTryAgain
                )

                FullWidthPillButton(
                    title: CaptureStrings.cancelButtonTitle(language: language),
                    isProminent: false,
                    action: onCancel
                )
            }
            .padding(.top, TutorialLayoutConstants.buttonsTopPadding)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
