// SPDX-License-Identifier: GPL-3.0-only
//
//  Localization.swift
//  RecognizeMeShared
//
//  Single-source-of-truth String Catalog lookup shared by BOTH `RecognizeMe.app`
//  and `RecognizeMe.prefPane`.
//
//  Bundle discipline:
//    `Bundle(for: BundleAnchor.self)` resolves to `RecognizeMe.app` inside the app
//    and to `RecognizeMe.prefPane` inside macOS System Settings (`legacyLoader`),
//    preventing `Bundle.main` lookups from hitting System Settings' own bundle.
//

import Foundation
import Synchronization

/// Explicit locale override used only by SwiftUI previews and `RECOGNIZEME_LOCALE`
/// verification scenarios. Normal runtime uses `nil` to follow macOS system language.
nonisolated struct AppLocaleOverride: Equatable, Hashable, Sendable {
    let identifier: String

    static let english = AppLocaleOverride(identifier: "en")
    static let chineseSimplified = AppLocaleOverride(identifier: "zh-Hans")

    init(identifier: String) {
        self.identifier = identifier
    }

    init?(environmentValue raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-")
        switch normalized.lowercased() {
        case "zh", "zh-cn", "zh-hans":
            self.identifier = "zh-Hans"
        case "zh-tw", "zh-hant":
            self.identifier = "zh-Hant"
        case "zh-hk":
            self.identifier = "zh-HK"
        case "no":
            self.identifier = "nb"
        default:
            self.identifier = normalized
        }
    }

    var locale: Locale {
        Locale(identifier: identifier)
    }
}

nonisolated enum L10n {
    private final class BundleAnchor {}

    private static let tableName = "Localizable"
    private static let missingValueSentinel = "\u{0000}__RECOGNIZEME_L10N_MISS__\u{0000}"

    /// The code-signed bundle owning the compiled `Localizable.strings` / `Localizable.loctable`
    /// for the current target (`RecognizeMe.app` or `RecognizeMe.prefPane`).
    static let bundle: Bundle = Bundle(for: BundleAnchor.self)
    private static let bundleDescription: LocalizedStringResource.BundleDescription = .forClass(BundleAnchor.self)

    /// Optional process-wide override from `RECOGNIZEME_LOCALE` (Debug builds only).
    static let environmentLocaleOverride: AppLocaleOverride? = {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["RECOGNIZEME_LOCALE"], !raw.isEmpty else {
            return nil
        }
        return AppLocaleOverride(environmentValue: raw)
        #else
        return nil
        #endif
    }()

    private static let supportedLocalizations: [String] = {
        var seen = Set<String>()
        return bundle.localizations.filter { $0 != "Base" && seen.insert($0).inserted }
    }()
    private static let cachedPreferredLocale = Mutex<Locale?>(nil)
    private static let localeChangeObserverInstalled: Bool = {
        NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            cachedPreferredLocale.withLock { $0 = nil }
        }
        return true
    }()

    /// Resolves a String Catalog key from `Localizable.xcstrings`.
    static func string(
        _ key: String,
        localeOverride: AppLocaleOverride? = nil
    ) -> String {
        let targetLocale = resolvedTargetLocale(override: localeOverride)
        return string(key, locale: targetLocale)
    }

    /// Resolves a format String Catalog key and interpolates positional C-style arguments.
    static func format(
        _ key: String,
        localeOverride: AppLocaleOverride? = nil,
        _ arguments: CVarArg...
    ) -> String {
        let targetLocale = resolvedTargetLocale(override: localeOverride)
        let template = string(key, locale: targetLocale)
        return String(format: template, locale: targetLocale, arguments: arguments)
    }

    private static func string(_ key: String, locale targetLocale: Locale) -> String {
        let resource = LocalizedStringResource(
            String.LocalizationValue(stringLiteral: key),
            table: tableName,
            locale: targetLocale,
            bundle: bundleDescription
        )
        let primary = String(localized: resource)
        if primary != key && !primary.isEmpty {
            return primary
        }
        // Sealed in-bundle fallback via matched `.lproj` (then `en.lproj`) — never leaves `L10n.bundle`.
        return lookupInOwnLproj(key, locale: targetLocale) ?? primary
    }

    private static func lookupInOwnLproj(_ key: String, locale targetLocale: Locale) -> String? {
        var candidateLocs: [String] = []
        if !supportedLocalizations.isEmpty {
            let matched = Bundle.preferredLocalizations(
                from: supportedLocalizations,
                forPreferences: [targetLocale.identifier]
            )
            for loc in matched where !candidateLocs.contains(loc) {
                candidateLocs.append(loc)
            }
        }
        for fallback in [targetLocale.identifier, "en"] where !candidateLocs.contains(fallback) {
            candidateLocs.append(fallback)
        }

        for loc in candidateLocs {
            guard let lprojPath = bundle.path(forResource: loc, ofType: "lproj"),
                  let lprojBundle = Bundle(path: lprojPath) else {
                continue
            }
            let value = lprojBundle.localizedString(
                forKey: key,
                value: missingValueSentinel,
                table: tableName
            )
            if value != missingValueSentinel && value != key && !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func resolvedTargetLocale(override: AppLocaleOverride?) -> Locale {
        if let effectiveOverride = override ?? environmentLocaleOverride {
            return effectiveOverride.locale
        }
        return preferredTargetLocale()
    }

    /// Resolves and caches the active user locale via Apple's BCP-47 bundle negotiation so both
    /// `RecognizeMe.app` and `RecognizeMe.prefPane` match macOS's preferred UI language without
    /// re-running `Bundle.preferredLocalizations` on every string lookup.
    private static func preferredTargetLocale() -> Locale {
        _ = localeChangeObserverInstalled
        if let cached = cachedPreferredLocale.withLock({ $0 }) {
            return cached
        }
        let resolved: Locale
        if !supportedLocalizations.isEmpty,
           let matched = Bundle.preferredLocalizations(
               from: supportedLocalizations,
               forPreferences: Locale.preferredLanguages
           ).first {
            resolved = Locale(identifier: matched)
        } else {
            resolved = Locale.autoupdatingCurrent
        }
        cachedPreferredLocale.withLock { $0 = resolved }
        return resolved
    }
}
