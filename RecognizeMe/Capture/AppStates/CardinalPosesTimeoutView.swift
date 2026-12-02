// SPDX-License-Identifier: GPL-3.0-only
//
//  CardinalPosesTimeoutView.swift
//  RecognizeMe
//
//  Full-page timeout recovery screen shown in the App window after the 60.0 s cardinal
//  timer fires and the Notch Black Panel retracts.
//

import SwiftUI

struct CardinalPosesTimeoutView: View {
    var language: AppLocaleOverride? = nil
    var onTryAgain: () -> Void = {}
    var onContinueWithFewerAngles: () -> Void = {}
    var onCancel: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            FaceGlyphView(
                state: .welcomeResting,
                sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight)
            )
            .frame(maxWidth: .infinity)
            .frame(height: TutorialLayoutConstants.iconContainerHeight)
            .padding(.top, TutorialLayoutConstants.iconPaddingTop)
            .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)

            VStack(alignment: .center, spacing: 0) {
                Text(CaptureStrings.timeoutTitle(language: language))
                    .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)

                Text(CaptureStrings.cardinalTimeoutMessage(language: language))
                    .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                    .foregroundStyle(Color(nsColor: .gray))
                    .padding(.top, 8)
            }
            .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)

            Spacer(minLength: 0)

            VStack(alignment: .center, spacing: 12) {
                FullWidthPillButton(
                    title: CaptureStrings.tryAgainButtonTitle(language: language),
                    isProminent: true,
                    action: onTryAgain
                )

                FullWidthPillButton(
                    title: CaptureStrings.continueWithFewerAnglesButtonTitle(language: language),
                    isProminent: false,
                    action: onContinueWithFewerAngles
                )

                FullWidthPillButton(
                    title: CaptureStrings.cancelButtonTitle(language: language),
                    isProminent: false,
                    action: onCancel
                )
            }
            .padding(.top, 20)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
