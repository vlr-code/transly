import Foundation

/// Supported translation languages. ISO 639-1 codes.
///
/// "auto" is a sentinel meaning "ask the model to figure it out" — only valid as a
/// *source* language; the target must always be explicit.
struct Language: Hashable, Sendable, Codable {
    let code: String
    let displayName: String

    nonisolated static let auto = Language(code: "auto", displayName: "Auto-detect")

    /// English name used in prompts to the LLM (so we don't ship localized prompts).
    /// `auto` returns nil — callers should omit the source-language hint instead.
    /// `nonisolated` so non-main-actor engines can build prompts off the main thread.
    nonisolated var englishName: String? {
        Self.englishNames[code]
    }

    nonisolated private static let englishNames: [String: String] = [
        "ru": "Russian",
        "en": "English",
        "uk": "Ukrainian",
        "es": "Spanish",
        "de": "German",
        "fr": "French",
        "it": "Italian",
        "pt": "Portuguese",
        "pl": "Polish",
        "tr": "Turkish",
        "zh": "Chinese",
        "ja": "Japanese",
        "ko": "Korean",
        "ar": "Arabic",
        "hi": "Hindi"
    ]
}

nonisolated enum LanguageCatalog {
    /// 16 popular languages — same set as Dictly. We surface these in pickers; the
    /// underlying model may know more, but unconstrained menus are noisy.
    static let popular: [Language] = [
        .auto,
        Language(code: "ru", displayName: "Русский"),
        Language(code: "en", displayName: "English"),
        Language(code: "uk", displayName: "Українська"),
        Language(code: "es", displayName: "Español"),
        Language(code: "de", displayName: "Deutsch"),
        Language(code: "fr", displayName: "Français"),
        Language(code: "it", displayName: "Italiano"),
        Language(code: "pt", displayName: "Português"),
        Language(code: "pl", displayName: "Polski"),
        Language(code: "tr", displayName: "Türkçe"),
        Language(code: "zh", displayName: "中文"),
        Language(code: "ja", displayName: "日本語"),
        Language(code: "ko", displayName: "한국어"),
        Language(code: "ar", displayName: "العربية"),
        Language(code: "hi", displayName: "हिन्दी")
    ]

    /// Subset usable as a target — `auto` is excluded.
    static var targetable: [Language] {
        popular.filter { $0.code != "auto" }
    }

    static func language(forCode code: String) -> Language? {
        popular.first { $0.code == code }
    }
}
