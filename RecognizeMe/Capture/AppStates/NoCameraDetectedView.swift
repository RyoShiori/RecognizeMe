// SPDX-License-Identifier: GPL-3.0-only
//
//  NoCameraDetectedView.swift
//  RecognizeMe
//
//  Recovery screen shown when no supported camera is available.
//

import SwiftUI

struct NoCameraDetectedView: View {
    var language: AppLocaleOverride? = nil
    var onTryAgain: () -> Void = {}
    var onCancel: () -> Void = {}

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

            VStack(alignment: .center, spacing: 0) {
                Text(CaptureStrings.failureTitle(reason: .noCameraDetected, language: language))
                    .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)

                Text(CaptureStrings.failureMessage(reason: .noCameraDetected, language: language))
                    .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                    .foregroundStyle(Color(nsColor: .gray))
                    .padding(.top, TutorialLayoutConstants.titleMessageSpacing)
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
