import Foundation
import Combine

/// User preferences, persisted in `UserDefaults`. Single source of truth for the
/// rest of the app — controllers `sink` on `didChange` and apply.
@MainActor
final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard
    let didChange = PassthroughSubject<Void, Never>()

    private enum Keys {
        static let didCompleteOnboarding = "didCompleteOnboarding"
        static let hotkeyData            = "hotkey.data.v1"
        static let doubleCopyEnabled     = "trigger.doubleCopy.enabled"
        static let manualHotkeyEnabled   = "trigger.manualHotkey.enabled"
        static let popupSourceMode       = "trigger.sourceMode"
        static let sourceLanguage        = "translation.sourceLanguage"
        static let targetLanguage        = "translation.targetLanguage"
        static let modelID               = "translation.modelID"
        static let fontSize              = "ui.fontSize"
        static let hfEndpoint            = "download.hfEndpoint"
    }

    /// HuggingFace Hub endpoint. Default is the main site; users on networks
    /// where `huggingface.co` is flaky (intermittent TLS resets — common from
    /// some regions) can switch to a mirror like `hf-mirror.com`.
    var hfEndpoint: String {
        get { defaults.string(forKey: Keys.hfEndpoint) ?? "https://huggingface.co" }
        set { defaults.set(newValue, forKey: Keys.hfEndpoint); didChange.send() }
    }

    /// Font size (in points) for source and target text in the HUD. Both
    /// blocks use the *same* size — the user asked for visual parity over
    /// the spec's 17/22 hierarchy.
    var fontSize: Int {
        get {
            let raw = defaults.integer(forKey: Keys.fontSize)
            return raw == 0 ? 17 : raw
        }
        set { defaults.set(newValue, forKey: Keys.fontSize); didChange.send() }
    }

    /// How the popup-translate flow figures out *what* to translate when the
    /// trigger fires.
    enum PopupSourceMode: String, Sendable {
        /// Read whatever's currently on the pasteboard. User is responsible for
        /// copying first (this is what double-⌘C does naturally).
        case clipboard
        /// Synthesize a ⌘C ourselves to grab the current selection from the
        /// frontmost app, then restore the prior clipboard contents afterwards.
        /// More magical but flakier in apps that don't honor ⌘C uniformly.
        case selection
    }

    var didCompleteOnboarding: Bool {
        get { defaults.bool(forKey: Keys.didCompleteOnboarding) }
        set { defaults.set(newValue, forKey: Keys.didCompleteOnboarding); didChange.send() }
    }

    /// "Manual" hotkey — fires the same translation flow without requiring the
    /// double-⌘C gesture. Useful as a fallback in apps where ⌘C doesn't work.
    var hotkey: KeyCombo {
        get {
            if let data = defaults.data(forKey: Keys.hotkeyData),
               let combo = try? JSONDecoder().decode(KeyCombo.self, from: data) {
                return combo
            }
            return .defaultHotkey
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Keys.hotkeyData)
                didChange.send()
            }
        }
    }

    /// Is the double-⌘C trigger active? Requires Accessibility permission to work.
    var doubleCopyEnabled: Bool {
        get { (defaults.object(forKey: Keys.doubleCopyEnabled) as? Bool) ?? true }
        set { defaults.set(newValue, forKey: Keys.doubleCopyEnabled); didChange.send() }
    }

    /// Is the manual hotkey active? Some users rely only on double-⌘C and
    /// don't want a global key combo grabbing their shortcut.
    var manualHotkeyEnabled: Bool {
        get { (defaults.object(forKey: Keys.manualHotkeyEnabled) as? Bool) ?? true }
        set { defaults.set(newValue, forKey: Keys.manualHotkeyEnabled); didChange.send() }
    }

    var popupSourceMode: PopupSourceMode {
        get { PopupSourceMode(rawValue: defaults.string(forKey: Keys.popupSourceMode) ?? "")
                ?? .clipboard }
        set { defaults.set(newValue.rawValue, forKey: Keys.popupSourceMode); didChange.send() }
    }

    /// ISO 639-1 code, or "auto" for model auto-detect. Defaults to auto.
    var sourceLanguage: String {
        get { defaults.string(forKey: Keys.sourceLanguage) ?? "auto" }
        set { defaults.set(newValue, forKey: Keys.sourceLanguage); didChange.send() }
    }

    /// Target language for popup translation. On first launch we pick a
    /// sensible default based on the user's system language — anything OTHER
    /// than their primary language, so the very first ⌘C ⌘C produces a
    /// useful result without configuration. After first save the user's
    /// chosen value sticks in UserDefaults.
    var targetLanguage: String {
        get {
            if let stored = defaults.string(forKey: Keys.targetLanguage) {
                return stored
            }
            let system = Locale.current.language.languageCode?.identifier ?? "en"
            // English speakers default to Russian; everyone else defaults to
            // English (the most common second language across our other
            // supported locales: ru / uk / es / de / fr / it / pt / pl / tr /
            // zh / ja / ko / ar / hi).
            return system == "en" ? "ru" : "en"
        }
        set { defaults.set(newValue, forKey: Keys.targetLanguage); didChange.send() }
    }

    var modelID: String {
        get { defaults.string(forKey: Keys.modelID) ?? TranslationModelCatalog.defaultModelID }
        set { defaults.set(newValue, forKey: Keys.modelID); didChange.send() }
    }
}
