// SPDX-License-Identifier: GPL-3.0-only
//
//  TutorialStrings.swift
//  RecognizeMe
//
//  Enrollment tutorial string facade backed strictly by `RecognizeMeShared/Localizable.xcstrings`.
//  Passing `language == nil` (default) follows the macOS system language automatically;
//  passing an explicit `AppLocaleOverride` (or setting `RECOGNIZEME_LOCALE`) overrides for previews/tests.
//

import Foundation

enum TutorialStrings {

    // MARK: - Title

    static func title(
        for page: TutorialPage,
        language: AppLocaleOverride? = nil,
        isAlternate: Bool = false
    ) -> String {
        switch page {
        case .welcome:
            return L10n.string(
                isAlternate ? "enroll.tutorial.welcome.alternateTitle" : "enroll.tutorial.welcome.title",
                localeOverride: language
            )

        case .howToSetUp:
            return L10n.string("enroll.tutorial.howToSetUp.title", localeOverride: language)
        }
    }

    // MARK: - Message

    static func message(
        for page: TutorialPage,
        language: AppLocaleOverride? = nil,
        isAlternate: Bool = false
    ) -> String {
        switch page {
        case .welcome:
            return L10n.string(
                isAlternate ? "enroll.tutorial.welcome.alternateMessage" : "enroll.tutorial.welcome.message",
                localeOverride: language
            )

        case .howToSetUp:
            return L10n.string("enroll.tutorial.howToSetUp.message", localeOverride: language)
        }
    }

    // MARK: - Primary Button

    static func primaryButtonTitle(for page: TutorialPage, language: AppLocaleOverride? = nil) -> String {
        switch page {
        case .welcome:
            return L10n.string("enroll.tutorial.welcome.primaryButton", localeOverride: language)

        case .howToSetUp:
            return L10n.string("enroll.tutorial.howToSetUp.primaryButton", localeOverride: language)
        }
    }

    // MARK: - Secondary Button

    static func secondaryButtonTitle(for page: TutorialPage, language: AppLocaleOverride? = nil) -> String? {
        switch page {
        case .welcome:
            return L10n.string("enroll.tutorial.welcome.secondaryButton", localeOverride: language)

        case .howToSetUp:
            return nil
        }
    }
}
