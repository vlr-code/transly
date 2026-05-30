import AppKit
import Combine
import OSLog

/// Central state machine. Owns the engine, hotkey, and clipboard watcher; emits
/// `Phase` for the menu-bar icon and any future HUD.
///
/// MVP wiring:
/// * Double-⌘C  → `DoubleCopyDetector` → `translateFromClipboard()`
/// * Hotkey ⌥⌘T → `HotkeyManager`     → `translateFromClipboard()`
/// * `translate` reads `NSPasteboard.general`, calls the engine, surfaces result
///   to whichever popup controller is installed.
@MainActor
final class TranslationCoordinator {

    static let log = Logger(subsystem: "com.mydear.transly", category: "Coordinator")

    enum Phase: Equatable {
        case idle
        case modelLoading(Double)
        case translating
        case error(String)
    }

    let phase = CurrentValueSubject<Phase, Never>(.idle)

    /// Real MLX-Swift backed engine. The mock is kept around for tests but is no
    /// longer wired in by default.
    private(set) var engine: TranslationEngine = MLXTranslationEngine()

    private let hotkey = HotkeyManager()
    private let doubleCopy = DoubleCopyDetector()
    private var isPreparing = false
    private var isModelReady = false
    /// Monotonic counter incremented at the start of every `translate(text:)`.
    /// Each call captures its own generation; when the engine returns we drop
    /// the result if a newer call has since superseded it. This kills the
    /// "stale translation overwrites fresh typing" race the live-typing flow
    /// would otherwise suffer when the user types faster than MLX runs.
    private var translateGeneration: Int = 0
    /// Fired *immediately* when a translation starts (hotkey path). Lets the
    /// window open synchronously with the source already filled in and a
    /// "thinking…" indicator shown — so the UI doesn't appear stuck while
    /// MLX warms up and runs.
    var onTranslationStarted: ((TranslationStart) -> Void)?
    /// Fired when the translation completes. The window controller swaps the
    /// indicator for the final target text.
    var onTranslationReady: ((TranslationResult) -> Void)?

    struct TranslationStart {
        let originalText: String
        let sourceLanguageCode: String
        let targetLanguageCode: String
    }

    struct TranslationResult {
        let originalText: String
        let translatedText: String
        let sourceLanguageCode: String
        let targetLanguageCode: String
        /// True when the translation was triggered externally (hotkey or
        /// double-⌘C) — in that flow the user's clipboard already held the
        /// source phrase, so swapping it for the translation is the expected
        /// DeepL-style behaviour. False when the translation was produced by
        /// live typing in the window: there the clipboard might hold
        /// unrelated content the user is about to paste, and stomping on it
        /// would feel like a bug.
        let shouldAutoCopy: Bool
    }

    func start() {
        // Hotkey path (manual translate) — opt-in via Settings.
        if Settings.shared.manualHotkeyEnabled {
            hotkey.update(combo: Settings.shared.hotkey)
            hotkey.onPress = { [weak self] in self?.triggerFromHotkey() }
            hotkey.start()
        }

        // Double-⌘C path (main trigger)
        if Settings.shared.doubleCopyEnabled {
            doubleCopy.onDoubleCopy = { [weak self] in self?.triggerFromDoubleCopy() }
            doubleCopy.start()
        }

        // Kick off model load in the background. Mock impl finishes in ~half a
        // second; the real MLX engine will stream download progress for the
        // first run and resolve instantly thereafter.
        Task { await self.prepareEngine() }
    }

    func stop() {
        hotkey.stop()
        doubleCopy.stop()
    }

    /// Ask the engine for alternative renderings of `phrase` — used by the
    /// "select a word in the translation, see alternatives" popover. Returns
    /// an empty array on any error rather than throwing; popover UI is a
    /// non-essential nicety and shouldn't surface stack traces.
    func suggestAlternatives(
        for phrase: String,
        inFullTranslation: String,
        originalSource: String
    ) async -> [String] {
        guard isModelReady else { return [] }
        do {
            return try await engine.suggestAlternatives(
                for: phrase,
                inFullTranslation: inFullTranslation,
                originalSource: originalSource,
                from: Settings.shared.sourceLanguage,
                to: Settings.shared.targetLanguage
            )
        } catch {
            Self.log.error("Alternatives failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    func applySettingsChanged() {
        if Settings.shared.manualHotkeyEnabled {
            hotkey.update(combo: Settings.shared.hotkey)
            hotkey.onPress = { [weak self] in self?.triggerFromHotkey() }
            hotkey.start()
        } else {
            hotkey.stop()
        }
        if Settings.shared.doubleCopyEnabled {
            doubleCopy.onDoubleCopy = { [weak self] in self?.triggerFromDoubleCopy() }
            doubleCopy.start()
        } else {
            doubleCopy.stop()
        }
    }

    /// Unload the current model and reload it from disk / network. Used after
    /// the user changes the model ID, the download mirror, or clicks "Reload
    /// model" in Settings — both scenarios where the cached engine state no
    /// longer matches the user's intent.
    func reloadEngine() {
        Task {
            await engine.unload()
            isModelReady = false
            await self.prepareEngine()
        }
    }

    // MARK: - Engine lifecycle

    private func prepareEngine() async {
        guard !isPreparing, !isModelReady else { return }
        isPreparing = true
        phase.send(.modelLoading(0))
        do {
            try await engine.prepare(modelID: Settings.shared.modelID) { [weak self] p in
                self?.phase.send(.modelLoading(p))
            }
            isModelReady = true
            phase.send(.idle)
        } catch {
            phase.send(.error(error.localizedDescription))
        }
        isPreparing = false
    }

    // MARK: - Trigger paths

    private func triggerFromHotkey() {
        Self.log.info("Translate triggered via hotkey")
        Task { await translateFromClipboard() }
    }

    private func triggerFromDoubleCopy() {
        Self.log.info("Translate triggered via double-⌘C")
        // Give the second ⌘C a beat to update the pasteboard before we read it.
        Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            await translateFromClipboard()
        }
    }

    private func translateFromClipboard() async {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            Self.log.info("Clipboard empty — nothing to translate")
            return
        }
        await translate(text: text, announceStart: true)
    }

    /// Public entry point for the main window's debounced live translation.
    /// The `announceStart` flag controls whether `onTranslationStarted` fires —
    /// hotkey/double-⌘C trigger paths set it `true` (so the window opens
    /// immediately with dots); live typing in the window keeps it `false`
    /// (the window is already open, nothing new to announce).
    func translate(text: String, announceStart: Bool = false) async {
        guard !text.isEmpty else { return }
        let source = Settings.shared.sourceLanguage
        let target = Settings.shared.targetLanguage

        translateGeneration += 1
        let myGeneration = translateGeneration
        Self.log.info("Translate gen=\(myGeneration, privacy: .public) announceStart=\(announceStart, privacy: .public) chars=\(text.count, privacy: .public)")

        if announceStart {
            onTranslationStarted?(TranslationStart(
                originalText: text,
                sourceLanguageCode: source,
                targetLanguageCode: target
            ))
        }

        if !isModelReady {
            await prepareEngine()
            guard isModelReady else { return }
            // While we were loading the engine, the user may have started another
            // translation. Drop ours if so.
            guard myGeneration == translateGeneration else { return }
        }
        phase.send(.translating)
        do {
            let result = try await engine.translate(
                text: text,
                from: source,
                to: target
            )
            // A newer translate(text:) call superseded us while the engine ran.
            // Discard our (stale) result rather than letting it overwrite the
            // freshest one's output.
            guard myGeneration == translateGeneration else { return }
            phase.send(.idle)
            let payload = TranslationResult(
                originalText: text,
                translatedText: result,
                sourceLanguageCode: source,
                targetLanguageCode: target,
                shouldAutoCopy: announceStart
            )
            onTranslationReady?(payload)
        } catch {
            guard myGeneration == translateGeneration else { return }
            phase.send(.error(error.localizedDescription))
        }
    }
}
