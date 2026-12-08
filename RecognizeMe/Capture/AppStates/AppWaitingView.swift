// SPDX-License-Identifier: GPL-3.0-only
//
//  AppWaitingView.swift
//  RecognizeMe
//
//  App window state while the Notch Black Panel is expanded for live face capture:
//    - Window stays in place (never hidden or closed)
//    - Upper glyph & status text stay calmly dimmed while the Cancel button remains interactive
//    - Provides an explicit Cancel exit alongside the Notch close button and Esc/⌘. shortcuts
//

import SwiftUI

struct AppWaitingView: View {
    var language: AppLocaleOverride? = nil
    var canCancel: Bool = true
    var onCancel: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Spacer(minLength: 0)

                FaceGlyphView(
                    state: .welcomeResting,
                    sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight)
                )
                .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)

                Text(CaptureStrings.waitingStatus(language: language))
                    .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .medium))
                    .foregroundStyle(Color(nsColor: .labelColor).opacity(0.76))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(0.74)
            .saturation(0.45)

            FullWidthPillButton(
                title: CaptureStrings.cancelButtonTitle(language: language),
                isProminent: false,
                action: onCancel
            )
            .disabled(!canCancel)
            .opacity(canCancel ? 1.0 : 0.45)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview("Waiting — Light") {
    AppWaitingView(language: .english)
        .frame(width: TutorialLayoutConstants.macWindowWidth, height: TutorialLayoutConstants.macWindowHeight)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(Color.black.opacity(0.08))
        .preferredColorScheme(.light)
}

#Preview("Waiting — Dark (zh_CN)") {
    AppWaitingView(language: .chineseSimplified)
        .frame(width: TutorialLayoutConstants.macWindowWidth, height: TutorialLayoutConstants.macWindowHeight)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(Color.black.opacity(0.32))
        .preferredColorScheme(.dark)
}
