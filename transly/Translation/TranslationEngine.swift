import Foundation

/// Abstract translation backend. MVP impl will be `MLXTranslationEngine`; this
/// protocol exists so we can also drop in a deterministic mock for tests and run
/// the UI even before MLX-Swift is wired in.
///
/// Implementations must be safe to call from `@MainActor` callers via `await`.
protocol TranslationEngine: Sendable {

    /// Loads the model from disk (downloading via HuggingFace Hub on first use).
    /// Calling twice with the same id is a no-op once the load finishes.
    func prepare(
        modelID: String,
        progress: @Sendable @MainActor @escaping (Double) -> Void
    ) async throws

    /// Translates `text` from `sourceLanguageCode` to `targetLanguageCode`.
    /// Use "auto" as the source to let the model detect.
    /// Returns the final translation as a single string.
    ///
    /// Streaming variant is in the works for iteration 2.
    func translate(
        text: String,
        from sourceLanguageCode: String,
        to targetLanguageCode: String
    ) async throws -> String

    /// Suggest 4-6 alternative ways to render `phrase` (a substring of the
    /// current translation `inFullTranslation`) given the broader context.
    /// Used by the "select a word, see alternatives" UI — DeepL-style.
    ///
    /// `originalSource` is the source text so the model can reason about
    /// what was originally meant. Returned strings are deduplicated and
    /// stripped of numbering / bullets.
    func suggestAlternatives(
        for phrase: String,
        inFullTranslation: String,
        originalSource: String,
        from sourceLanguageCode: String,
        to targetLanguageCode: String
    ) async throws -> [String]

    /// Discards loaded model weights and frees memory.
    func unload() async
}

enum TranslationEngineError: Error, LocalizedError {
    case modelNotLoaded
    case empty
    case cancelled
    case backendUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .modelNotLoaded:           return "Model not loaded."
        case .empty:                    return "No input to translate."
        case .cancelled:                return "Translation cancelled."
        case .backendUnavailable(let m): return m
        }
    }
}

/// Shared prompt template. Tuned through trial and error on Qwen 2.5 / Gemma 2
/// / Llama 3.x — those models are general-purpose chat tunes, not translation
/// specialists, so they happily emit "Translation:" prefixes, dictionary-style
/// definitions ("bank (financial) / bank (river)"), or chatty preambles
/// ("Sure! Here you go:") unless the prompt explicitly forbids it.
///
/// The system message uses negative constraints (NEVER do X) which these
/// models respect more reliably than positive ones ("output only..."). The
/// user message wraps the source in `<<<` / `>>>` delimiters so the model
/// can't confuse instructions with content.
///
/// `nonisolated` so the MLX engine (its own actor) can read these without
/// hopping to the main actor.
nonisolated enum TranslationPrompt {
    static let system = """
    You are a translation engine. Translate text between <<< and >>> markers into the target language.

    Strict rules — violating any of these is a failure:
    - Output ONLY the translation. Nothing else.
    - Output the translation EXACTLY ONCE. NEVER repeat your output, never give a "version 1 / version 2", never restate the answer.
    - NEVER produce a LIST of candidate translations. If the source is a single line, your output is ALSO a single line. One input line → exactly one output line. Do not list alternatives, do not write each translation on its own line.
    - The output MUST be in the requested target language. NEVER switch to a different language. EVERY word, including names you don't know, must be rendered in the target language's script.
    - NEVER mix scripts. Russian uses ONLY Cyrillic. Chinese uses ONLY Han characters. Japanese uses Hiragana / Katakana / Kanji. Korean uses ONLY Hangul. Etc.
    - If part of the source is in a language you can't translate, transliterate it into the target language's script — DO NOT leave it verbatim in its original script in your output.
    - NEVER include the markers <<< or >>> in your output.
    - NEVER add labels — no "Translation:", "Перевод:", "翻译:", "Übersetzung:", "Output:", "Sure", "Here is", or any other prefix / header in any language.
    - NEVER add quotation marks around the output unless the source had them.
    - NEVER explain, define, or list alternative translations.
    - NEVER add parenthetical context, part-of-speech labels, or notes.
    - For a single word, output the single most natural direct translation.
    - Preserve line breaks, punctuation, and capitalization from the source.
    - If the source is already in the target language, output it unchanged.
    """

    static func user(text: String, sourceCode: String, targetCode: String) -> String {
        let targetLang = LanguageCatalog.language(forCode: targetCode)
        let targetEnglish = targetLang?.englishName ?? targetCode
        // Use the native name (Русский, 中文, 한국어) inside the prompt — putting
        // characters from the target script directly into the model's context
        // is the strongest anchor we have for keeping the output in-script.
        // Small models (Qwen 3B / Gemma 2B) reliably drift into Chinese when
        // asked to translate isolated English words *without* this hint.
        let targetNative = targetLang?.displayName ?? targetEnglish

        let directive: String
        if sourceCode == "auto" {
            directive = "Translate the following text into \(targetEnglish) (\(targetNative)). The entire output MUST be in \(targetEnglish)."
        } else {
            let sourceEnglish = Language(code: sourceCode, displayName: "").englishName ?? sourceCode
            directive = "Translate the following text from \(sourceEnglish) into \(targetEnglish) (\(targetNative)). The entire output MUST be in \(targetEnglish)."
        }
        return "\(directive)\n\n<<<\n\(text)\n>>>"
    }

    // MARK: - Alternatives

    static let alternativesSystem = """
    You are a synonym engine. The user selects a phrase inside an existing translation and asks for SYNONYMS — different words or short expressions with a similar meaning that could replace the selected phrase one-to-one.

    THIS IS A DROP-IN REPLACEMENT TASK
    Each alternative will literally substitute for the selected phrase inside the existing translation. You are NOT rewriting the surrounding sentence. You are NOT adding context words. You are NOT picking longer phrases that *include* the original word.

    CRITICAL DEFINITION
    An "alternative" is a DIFFERENT word (or short expression) with similar meaning to the selected one. A synonym. A register shift. A more precise or more general word.

    ✓ COUNTS:
      - A true synonym in the same part of speech and grammatical form
      - More formal or more casual word with the same meaning
      - A more precise or more general single word
      - An idiomatic rephrase of the same idea, similar length

    ✗ Does NOT count and MUST be excluded:
      - The same word with extra context words appended (selected "free" → "free software" is WRONG: it just appends context)
      - The same word in a different grammatical form — inflections, declensions, conjugations, plurals, diminutives are NOT alternatives
      - A different part of speech (selected adjective → adjective, not adverb)
      - The original phrase itself, its substring, or its superstring
      - Punctuation, spacing, or capitalisation tweaks

    EXAMPLE (illustrating the rules in English — apply the SAME logic in whatever target language the user asks for)
    Source sentence: "The car was fast."
    Selected phrase inside the translation: the word that translates "fast" (an adjective)

    CORRECT alternatives (true drop-in synonyms, same part of speech, same form):
    quick
    rapid
    speedy
    swift
    brisk

    WRONG output (do NOT do this):
    fast car      ← appends a context word from the surrounding sentence
    faster        ← different grammatical form of the same word (comparative)
    quickly       ← different part of speech (adverb instead of adjective)
    very fast     ← reuses the original word and just adds a modifier

    HARD RULES
    - Context fit: every alternative MUST make grammatical AND semantic sense when substituted into the surrounding sentence the user provides. The user will show you the containing sentence with the selection wrapped in «». Read the rest of the sentence, then pick alternatives that fit the meaning in *that* sentence — not generic dictionary synonyms.
    - Disambiguate by context: if the selected word has multiple senses (e.g. English "bank" = riverbank vs financial institution), choose alternatives matching the sense used in the sentence. Ignore senses that don't fit.
    - Length: each alternative must have a similar word count to the selected phrase. If the user selected ONE word, output ONE word per line.
    - Do NOT include the original word, its stem, or any morphological variant of it.
    - Preserve the grammatical case, number, gender, tense, and part of speech of the selection.
    - Output ONLY the alternatives, one per line. 4 to 6 lines.
    - No numbering, no bullets, no commentary, no quotation marks.
    - Every alternative MUST be in the target language and use its script only.
    """

    static func alternativesUser(
        phrase: String,
        fullTranslation: String,
        originalSource: String,
        sourceCode: String,
        targetCode: String
    ) -> String {
        let targetLang = LanguageCatalog.language(forCode: targetCode)
        let targetEnglish = targetLang?.englishName ?? targetCode
        let targetNative = targetLang?.displayName ?? targetEnglish
        let sourceEnglish: String
        if sourceCode == "auto" {
            sourceEnglish = "the source language"
        } else {
            sourceEnglish = Language(code: sourceCode, displayName: "").englishName ?? sourceCode
        }

        // Pull out the single sentence containing the selection and mark the
        // selection inside it with «» brackets. Models pay much more attention
        // to a focused sentence with a visible "here it is" pointer than to a
        // 5-line paragraph they have to scan.
        let containingSentence = sentenceContaining(phrase: phrase, in: fullTranslation)
        let markedSentence = sentenceWithSelectionMarked(phrase: phrase, in: containingSentence)

        return """
        Source (\(sourceEnglish)):
        \(originalSource)

        Full translation (\(targetEnglish) / \(targetNative)):
        \(fullTranslation)

        The sentence containing the selected phrase (selection wrapped in «»):
        \(markedSentence)

        Selected phrase: "\(phrase)"

        List 4-6 drop-in alternatives for the selected phrase. Each MUST be a single-phrase replacement that fits both grammatically AND semantically inside the sentence above. Output each alternative on its own line, in \(targetEnglish), with no numbering or commentary.
        """
    }

    // MARK: - Helpers

    /// Find the sentence that contains `phrase` inside `fullText`. We split
    /// on sentence-ending punctuation (`.`, `!`, `?`, `…`) and on line
    /// breaks, then pick whichever segment contains the phrase. Fallback to
    /// the entire text if the phrase doesn't appear (e.g. it got renamed
    /// by punctuation normalisation along the way).
    nonisolated static func sentenceContaining(phrase: String, in fullText: String) -> String {
        let trimmedPhrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhrase.isEmpty, !fullText.isEmpty else { return fullText }

        // Build a regex that splits on sentence delimiters while keeping the
        // text on each side. Simpler: walk the string, accumulate, emit at
        // each delimiter.
        let delimiters: Set<Character> = [".", "!", "?", "\u{2026}", "\n"]
        var sentences: [String] = []
        var buffer = ""
        for ch in fullText {
            buffer.append(ch)
            if delimiters.contains(ch) {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { sentences.append(trimmed) }
                buffer = ""
            }
        }
        let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { sentences.append(tail) }

        // Pick the sentence containing the phrase. Case-insensitive match so
        // we still locate it if the user selected with different casing.
        let lowerPhrase = trimmedPhrase.lowercased()
        for s in sentences where s.lowercased().contains(lowerPhrase) {
            return s
        }
        return fullText
    }

    /// Wrap the first case-insensitive occurrence of `phrase` inside
    /// `sentence` with French quotation marks «», so the model can see at a
    /// glance which part of the sentence the user is replacing. Falls back
    /// to the unmodified sentence if no match.
    nonisolated static func sentenceWithSelectionMarked(phrase: String, in sentence: String) -> String {
        let ns = sentence as NSString
        let r = ns.range(of: phrase, options: .caseInsensitive)
        guard r.location != NSNotFound else { return sentence }
        let prefix = ns.substring(to: r.location)
        let match  = ns.substring(with: r)
        let suffix = ns.substring(from: NSMaxRange(r))
        return "\(prefix)«\(match)»\(suffix)"
    }
}
