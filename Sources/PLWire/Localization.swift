import Foundation

public enum PLL10n {
    /// Looks up a localized string by semantic key in `bundle` (defaults to `.main`),
    /// returning `fallback` (English) when running without an `.app` resource bundle.
    public static func string(_ key: String, fallback: String, bundle: Bundle = .main) -> String {
        bundle.localizedString(forKey: key, value: fallback, table: nil)
    }

    /// Formats a localized template (including `.stringsdict` plural rules) using a locale
    /// whose language matches the bundle's active localization so plural categories (`one`/`other`)
    /// stay accurate even when the user's region/format locale differs from the app language.
    /// Pass `Int64` for `%lld` arguments so `.stringsdict` `NSStringFormatValueTypeKey = lld` matches.
    public static func format(
        _ key: String,
        fallback: String,
        bundle: Bundle = .main,
        locale: Locale = .autoupdatingCurrent,
        _ args: CVarArg...
    ) -> String {
        format(key, fallback: fallback, bundle: bundle, locale: locale, arguments: args)
    }

    public static func format(
        _ key: String,
        fallback: String,
        bundle: Bundle = .main,
        locale: Locale = .autoupdatingCurrent,
        arguments: [CVarArg]
    ) -> String {
        let template = bundle.localizedString(forKey: key, value: fallback, table: nil)
        let formatLocale = pluralLocale(for: bundle, base: locale)
        return String(format: template, locale: formatLocale, arguments: arguments)
    }

    private static func pluralLocale(for bundle: Bundle, base locale: Locale) -> Locale {
        guard let preferred = bundle.preferredLocalizations.first, !preferred.isEmpty else {
            return locale
        }
        var components = Locale.Components(locale: locale)
        let targetLanguage = Locale.Language.Components(identifier: preferred)
        if let code = targetLanguage.languageCode {
            components.languageComponents.languageCode = code
            components.languageComponents.script = targetLanguage.script
        }
        return Locale(components: components)
    }
}
