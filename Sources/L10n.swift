import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english, russian

    var id: String { rawValue }

    /// Each language is named in itself so it can be found whatever the current language is.
    var title: String {
        switch self {
        case .system: return L("Как в системе", "System")
        case .english: return "English"
        case .russian: return "Русский"
        }
    }
}

/// The interface is Russian or English: as chosen in Settings, or by the first preferred system language.
enum L10n {
    static let languageKey = "language"

    private static let systemIsRussian: Bool = {
        let first = Locale.preferredLanguages.first?.lowercased() ?? "en"
        return first.hasPrefix("ru")
    }()

    static var isRussian: Bool {
        switch AppLanguage(rawValue: UserDefaults.standard.string(forKey: languageKey) ?? "") ?? .system {
        case .russian: return true
        case .english: return false
        case .system: return systemIsRussian
        }
    }
}

/// Picks the Russian or English variant of a user-visible string.
func L(_ russian: String, _ english: String) -> String {
    L10n.isRussian ? russian : english
}
