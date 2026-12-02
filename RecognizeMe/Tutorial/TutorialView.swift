// SPDX-License-Identifier: GPL-3.0-only
//
//  TutorialView.swift
//  RecognizeMe
//
//  Tutorial view hosting `.welcome` and `.howToSetUp` states with in-place transitions.
//

import SwiftUI

struct TutorialView: View {
    @Binding var page: TutorialPage

    var layoutWidth: TutorialLayoutWidth = .standard
    var language: AppLocaleOverride? = nil
    var isAlternateFace: Bool = false
    var animationDwellDuration: Duration = TutorialLayoutConstants.animationDwellDuration
    var staticAnimationPreviewState: String? = nil
    var animationPackageURL: URL? = nil

    var onCompleteWelcome: () -> Void = {}
    var onCompleteTutorial: () -> Void = {}
    var onCancel: () -> Void = {}

    var body: some View {
        ViewThatFits(in: .vertical) {
            pageContent
            ScrollView(.vertical, showsIndicators: false) {
                pageContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBackground.ignoresSafeArea())
        .clipped()
        .animation(TutorialLayoutConstants.pageTransitionAnimation, value: page)
    }

    // MARK: - Shared Split Layout

    private var pageContent: some View {
        VStack(spacing: 0) {
            tutorialVisualSlot
                .frame(maxWidth: .infinity)
                .frame(height: TutorialLayoutConstants.iconContainerHeight)
                .padding(.top, TutorialLayoutConstants.iconPaddingTop)
                .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)

            VStack(spacing: 0) {
                tutorialContentView

                Spacer(minLength: 0)

                tutorialButtonsView
                    .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
            }
            .id(page)
            .transition(
                .asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)
                )
            )
        }
    }

    @ViewBuilder
    private var tutorialVisualSlot: some View {
        switch page {
        case .welcome:
            FaceGlyphView(
                state: .welcomeResting,
                sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight)
            )
            .transition(.identity)

        case .howToSetUp:
            TutorialAnimationView(
                isAnimated: true,
                height: TutorialLayoutConstants.iconContainerHeight,
                dwellDuration: animationDwellDuration,
                staticPreviewState: staticAnimationPreviewState,
                packageURL: animationPackageURL
            )
            .transition(.identity)
        }
    }

    private var tutorialContentView: some View {
        VStack(alignment: .center, spacing: 0) {
            Text(TutorialStrings.title(for: page, language: language, isAlternate: isAlternateFace))
                .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                .foregroundStyle(titleColor)
                .accessibilityAddTraits(.isHeader)

            Text(TutorialStrings.message(for: page, language: language, isAlternate: isAlternateFace))
                .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                .foregroundStyle(messageColor)
                .padding(.top, TutorialLayoutConstants.titleMessageSpacing)
        }
        .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: layoutWidth.textMaxWidth)
        .padding(.horizontal, layoutWidth.horizontalPadding)
    }

    private var tutorialButtonsView: some View {
        VStack(alignment: .center, spacing: TutorialLayoutConstants.buttonsVerticalSpacing) {
            FullWidthPillButton(
                title: TutorialStrings.primaryButtonTitle(for: page, language: language),
                isProminent: true,
                action: handlePrimaryAction
            )

            if let secondaryTitle = TutorialStrings.secondaryButtonTitle(for: page, language: language) {
                FullWidthPillButton(
                    title: secondaryTitle,
                    isProminent: false,
                    action: onCancel
                )
            }
        }
        .frame(maxWidth: layoutWidth.buttonMaxWidth)
        .padding(.top, TutorialLayoutConstants.buttonsTopPadding)
        .padding(.horizontal, layoutWidth.horizontalPadding)
    }

    // MARK: - Actions

    private func handlePrimaryAction() {
        switch page {
        case .welcome:
            page = .howToSetUp
            onCompleteWelcome()
        case .howToSetUp:
            onCompleteTutorial()
        }
    }

    // MARK: - Semantic Colors

    private var pageBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    private var titleColor: Color {
        #if os(macOS)
        Color(nsColor: .labelColor)
        #else
        Color(uiColor: .label)
        #endif
    }

    private var messageColor: Color {
        #if os(macOS)
        Color(nsColor: .gray)
        #else
        Color(uiColor: .gray)
        #endif
    }
}

#Preview("Welcome — Dark") {
    @Previewable @State var page: TutorialPage = .welcome
    TutorialView(page: $page)
        .frame(
            width: TutorialLayoutConstants.macWindowWidth,
            height: TutorialLayoutConstants.macWindowHeight
        )
        .preferredColorScheme(.dark)
}

#Preview("Welcome — Light") {
    @Previewable @State var page: TutorialPage = .welcome
    TutorialView(page: $page)
        .frame(
            width: TutorialLayoutConstants.macWindowWidth,
            height: TutorialLayoutConstants.macWindowHeight
        )
        .preferredColorScheme(.light)
}

#Preview("How to Set Up — Dark") {
    @Previewable @State var page: TutorialPage = .howToSetUp
    TutorialView(page: $page)
        .frame(
            width: TutorialLayoutConstants.macWindowWidth,
            height: TutorialLayoutConstants.macWindowHeight
        )
        .preferredColorScheme(.dark)
}
