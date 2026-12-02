// SPDX-License-Identifier: GPL-3.0-only
//
//  EnrollmentCompleteView.swift
//  RecognizeMe
//
//  App window completion state shown after the Notch Black Panel completes its checkmark
//  animation and retracts back into the notch.
//

import SwiftUI

struct EnrollmentCompleteView: View {
    let usedFewerAngles: Bool
    var language: AppLocaleOverride? = nil
    var isAlternateFace: Bool = false
    var onDone: () -> Void = {}
    var onSetUpAgain: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            FaceGlyphView(
                state: FaceGlyphState(
                    highlightedCardinals: Set(FaceGlyphCardinal.allCases),
                    showsOuterGuides: true
                ),
                sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight),
                tintColor: CapturePalette.adaptiveSuccessGreen
            )
            .frame(maxWidth: .infinity)
            .frame(height: TutorialLayoutConstants.iconContainerHeight)
            .padding(.top, TutorialLayoutConstants.iconPaddingTop)
            .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)

            VStack(alignment: .center, spacing: 0) {
                Text(CaptureStrings.completedTitle(language: language, isAlternate: isAlternateFace))
                    .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)

                Text(CaptureStrings.completedMessage(usedFewerAngles: usedFewerAngles, language: language, isAlternate: isAlternateFace))
                    .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                    .foregroundStyle(Color(nsColor: .gray))
                    .padding(.top, 8)
            }
            .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)

            Spacer(minLength: 0)

            VStack(alignment: .center, spacing: TutorialLayoutConstants.buttonsVerticalSpacing) {
                FullWidthPillButton(
                    title: CaptureStrings.doneButtonTitle(language: language),
                    isProminent: true,
                    action: onDone
                )

                FullWidthPillButton(
                    title: CaptureStrings.setUpAgainButtonTitle(language: language),
                    isProminent: false,
                    action: onSetUpAgain
                )
            }
            .padding(.top, TutorialLayoutConstants.buttonsTopPadding)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
