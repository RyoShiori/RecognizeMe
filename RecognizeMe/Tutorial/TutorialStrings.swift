//
//  TutorialStrings.swift
//  RecognizeMe
//
//  Enrollment tutorial string facade backed strictly by `RecognizeMeShared/Localizable.xcstrings`.
//  Passing `language == nil` (default) follows the macOS system language automatically;
//  passing an explicit `Language` (or setting `RECOGNIZEME_LOCALE`) overrides for previews/tests.
//

import Foundation

enum TutorialStrings {

    enum Language: String, CaseIterable, Sendable {
        case english = "en"
        case chineseSimplified = "zh_CN"

        var localeOverride: AppLocaleOverride {
            switch self {
            case .english: return .english
            case .chineseSimplified: return .chineseSimplified
            }
        }
    }

    // MARK: - Title

    static func title(
        for page: TutorialPage,
        language: Language? = nil,
        isAlternate: Bool = false
    ) -> String {
        let override = language?.localeOverride
        switch page {
        case .welcome:
            return L10n.string(
                isAlternate ? "enroll.tutorial.welcome.alternateTitle" : "enroll.tutorial.welcome.title",
                localeOverride: override
            )

        case .howToSetUp:
            return L10n.string("enroll.tutorial.howToSetUp.title", localeOverride: override)
        }
    }

    // MARK: - Message

    static func message(
        for page: TutorialPage,
        language: Language? = nil,
        isAlternate: Bool = false
    ) -> String {
        let override = language?.localeOverride
        switch page {
        case .welcome:
            return L10n.string(
                isAlternate ? "enroll.tutorial.welcome.alternateMessage" : "enroll.tutorial.welcome.message",
                localeOverride: override
            )

        case .howToSetUp:
            return L10n.string("enroll.tutorial.howToSetUp.message", localeOverride: override)
        }
    }

    // MARK: - Primary Button

    static func primaryButtonTitle(for page: TutorialPage, language: Language? = nil) -> String {
        let override = language?.localeOverride
        switch page {
        case .welcome:
            return L10n.string("enroll.tutorial.welcome.primaryButton", localeOverride: override)

        case .howToSetUp:
            return L10n.string("enroll.tutorial.howToSetUp.primaryButton", localeOverride: override)
        }
    }

    // MARK: - Secondary Button

    static func secondaryButtonTitle(for page: TutorialPage, language: Language? = nil) -> String? {
        let override = language?.localeOverride
        switch page {
        case .welcome:
            return L10n.string("enroll.tutorial.welcome.secondaryButton", localeOverride: override)

        case .howToSetUp:
            return nil
        }
    }
}
