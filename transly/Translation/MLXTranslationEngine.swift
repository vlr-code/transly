import Foundation
import OSLog
import Hub
import MLX
import MLXLLM
import MLXLMCommon

/// Real translation backend. Loads an instruction-tuned LLM (Qwen / Gemma / Llama
/// 4-bit quantizations from the `mlx-community` HF org) via `MLXLMCommon`'s
/// streamlined API.
///
/// The actor isolates the mutable `container` reference and serializes the
/// `prepare`/`translate`/`unload` lifecycle.
///
/// First-load gotchas we handle here:
///   * **Flaky TLS** — `huggingface.co` intermittently returns `errSSLClosedNoNotify`
///     during the snapshot download (common on some ISPs). We retry up to
///     `maxRetries` times with exponential backoff.
///   * **Mirror support** — users on networks where the main host is unreliable
///     can set `Settings.hfEndpoint` to e.g. `https://hf-mirror.com` and we pass
///     that through to `HubApi(endpoint:)`.
actor MLXTranslationEngine: TranslationEngine {

    nonisolated private static let log = Logger(subsystem: "com.mydear.transly", category: "MLXEngine")
    nonisolated private static let maxRetries = 3

    private var container: ModelContainer?
    private var loadedModelID: String?
    private var loadedEndpoint: String?

    func prepare(
        modelID: String,
        progress: @Sendable @MainActor @escaping (Double) -> Void
    ) async throws {
        let endpoint = await MainActor.run { Settings.shared.hfEndpoint }
        if container != nil, loadedModelID == modelID, loadedEndpoint == endpoint {
            Self.log.info("MLX model \(modelID, privacy: .public) already resident — no-op")
            return
        }

        // Surface cache state in the log so the user can verify each launch
        // whether the network is being hit (cache MISS) or the model is just
        // being loaded from disk (cache HIT). The on-disk byte count tells us
        // whether a previous run actually finished downloading or got
        // interrupted halfway.
        let cached = await MainActor.run { ModelManager.isDownloaded(modelID) }
        let usage  = await MainActor.run { ModelManager.diskUsageBytes(for: modelID) ?? 0 }
        Self.log.info("Preparing \(modelID, privacy: .public) — cache=\(cached ? "HIT" : "MISS", privacy: .public), bytes=\(usage, privacy: .public), endpoint=\(endpoint, privacy: .public)")
        let started = Date()

        let hub = HubApi(endpoint: endpoint)

        var lastError: Error?
        for attempt in 0..<Self.maxRetries {
            do {
                let newContainer = try await loadModelContainer(hub: hub, id: modelID) { p in
                    let fraction = p.fractionCompleted
                    Task { @MainActor in progress(fraction) }
                }
                container = newContainer
                loadedModelID = modelID
                loadedEndpoint = endpoint
                // Bound MLX's internal Metal-buffer cache. By default it grows
                // unbounded — each generation hangs onto its KVCache + working
                // tensors and the resident set climbs by ~50-200 MB per
                // translation, eating multiple GB after a session of normal
                // use. 256 MB is plenty for one in-flight translation and
                // forces MLX to recycle buffers between calls.
                MLX.GPU.set(cacheLimit: 256 * 1024 * 1024)
                await MainActor.run { progress(1.0) }
                let elapsed = Date().timeIntervalSince(started)
                Self.log.info("MLX model ready in \(elapsed, format: .fixed(precision: 2), privacy: .public)s (cache=\(cached ? "HIT" : "MISS", privacy: .public))")
                return
            } catch {
                lastError = error
                // Distinguish transient vs permanent. URLError codes we retry:
                //   -1200  SSL connection failed
                //   -1005  network connection lost
                //   -1001  timed out
                //   -1009  not connected to internet (only worth one retry)
                let nserr = error as NSError
                let retriable: Bool
                if nserr.domain == NSURLErrorDomain {
                    retriable = [-1200, -1005, -1001].contains(nserr.code)
                } else {
                    retriable = false
                }
                Self.log.error("Load attempt \(attempt + 1, privacy: .public) failed (\(nserr.code, privacy: .public)) — retriable=\(retriable, privacy: .public)")
                guard retriable, attempt < Self.maxRetries - 1 else { break }
                let delaySeconds: Double = pow(2.0, Double(attempt)) * 1.5   // 1.5s, 3s, 6s
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
        }
        throw lastError ?? TranslationEngineError.backendUnavailable("Unknown load failure")
    }

    func translate(
        text: String,
        from sourceLanguageCode: String,
        to targetLanguageCode: String
    ) async throws -> String {
        guard let container else { throw TranslationEngineError.modelNotLoaded }
        guard !text.isEmpty else { throw TranslationEngineError.empty }

        // Fresh ChatSession per translation: ChatSession.respond overwrites its
        // message buffer with just the new user message, so a long-lived session
        // would forget the system instructions after the first call. Reusing
        // the same `container` keeps the model weights resident in memory.
        //
        // Temperature 0 (greedy decoding) — translation is a deterministic
        // task. Stochastic sampling at higher temps tends to drift into
        // "creative" output (synonyms, paraphrases, definitions), which is
        // exactly what users complain about.
        let session = ChatSession(
            container,
            instructions: TranslationPrompt.system,
            generateParameters: GenerateParameters(
                maxTokens: 2048,
                temperature: 0.0
            )
        )
        let userPrompt = TranslationPrompt.user(
            text: text,
            sourceCode: sourceLanguageCode,
            targetCode: targetLanguageCode
        )
        let raw = try await session.respond(to: userPrompt)
        // Release Metal buffers held for this generation. MLX's allocator
        // pools them by default; without an explicit clear the resident
        // set climbs ~50-200 MB per translation.
        MLX.GPU.clearCache()
        let cleaned = Self.sanitize(raw, originalText: text)
        // Sanity-check the script. If the model drifted into the wrong
        // alphabet (e.g. emitted Korean Hangul when we asked for Russian
        // Cyrillic), log a warning so the symptom is visible in Console —
        // the prompt has anti-drift rules but small models occasionally
        // ignore them on short inputs.
        if let warning = Self.scriptDriftWarning(output: cleaned, targetCode: targetLanguageCode) {
            Self.log.warning("\(warning, privacy: .public)")
        }
        return cleaned
    }

    /// If the output's dominant script disagrees with the target language,
    /// build a human-readable warning. Returns nil when the output looks
    /// plausibly correct. The check is heuristic, not strict — Russian
    /// translations legitimately contain ASCII punctuation, brand names,
    /// numerals, etc., so we look at LETTER characters only and require
    /// 50 %+ of them to be in the expected script.
    nonisolated private static func scriptDriftWarning(output: String, targetCode: String) -> String? {
        guard let expected = expectedScript(for: targetCode) else { return nil }
        var matching = 0
        var letters = 0
        for scalar in output.unicodeScalars where scalar.properties.isAlphabetic {
            letters += 1
            if expected.contains(where: { $0.contains(scalar.value) }) { matching += 1 }
        }
        guard letters >= 2 else { return nil }   // single letter outputs aren't informative
        let ratio = Double(matching) / Double(letters)
        guard ratio < 0.5 else { return nil }
        return "Script drift: target=\(targetCode) got \(letters) alpha chars but only \(matching) in expected script — output=\(output.prefix(60))"
    }

    /// Allowed Unicode ranges for each ISO-639-1 target language. Built around
    /// the alphabets we ship in the LanguageCatalog. Returns nil for codes we
    /// don't have a check for (then we just trust the model).
    nonisolated private static func expectedScript(for code: String) -> [ClosedRange<UInt32>]? {
        switch code {
        // Cyrillic block + Cyrillic supplement.
        case "ru", "uk":
            return [0x0400...0x04FF, 0x0500...0x052F]
        // Basic Latin + Latin Extended (covers diacritics).
        case "en", "es", "de", "fr", "it", "pt", "pl", "tr":
            return [0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F]
        // Han / Hiragana / Katakana.
        case "zh":
            return [0x4E00...0x9FFF, 0x3400...0x4DBF]
        case "ja":
            return [0x3040...0x309F, 0x30A0...0x30FF, 0x4E00...0x9FFF]
        case "ko":
            return [0xAC00...0xD7A3, 0x1100...0x11FF, 0x3130...0x318F]
        case "ar":
            return [0x0600...0x06FF, 0x0750...0x077F]
        case "hi":
            return [0x0900...0x097F]
        default:
            return nil
        }
    }

    /// Best-effort cleanup of model leftovers. Even with the strict prompt,
    /// 3B Qwen on long / mixed-language inputs sometimes emits:
    ///   <broken translation>
    ///   Перевод:
    ///   <same broken translation>
    /// or repeats the answer twice with a multilingual "label:" header
    /// between the copies. We aggressively clean those up before the user
    /// sees them.
    nonisolated private static func sanitize(_ raw: String, originalText: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Remove `<<<` / `>>>` delimiters the model sometimes echoes back.
        s = s.replacingOccurrences(of: "<<<", with: "")
             .replacingOccurrences(of: ">>>", with: "")
             .trimmingCharacters(in: .whitespacesAndNewlines)

        // Multilingual "Translation:" labels. If any of these appears
        // anywhere in the output, slice off everything up to and including
        // the LAST occurrence — the model dropped a header mid-reply, and
        // the actual translation is what follows it.
        let labelMarkers = [
            "Translation:", "translation:",
            "Output:", "output:",
            "Перевод:", "Переклад:",         // Russian, Ukrainian
            "Übersetzung:",                  // German
            "Traducción:",                   // Spanish
            "Traduction:",                   // French
            "Traduzione:",                   // Italian
            "Tradução:",                     // Portuguese
            "Tłumaczenie:",                  // Polish
            "Çeviri:",                       // Turkish
            "翻译:", "翻譯:", "翻訳:",         // Chinese (simp/trad), Japanese
            "번역:",                          // Korean
            "ترجمة:",                        // Arabic
            "अनुवाद:"                          // Hindi
        ]
        for marker in labelMarkers {
            if let last = s.range(of: marker, options: [.backwards]) {
                s = String(s[last.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Conversational openings still sometimes survive.
        let openings = [
            "Here is the translation:", "Here's the translation:",
            "Sure!", "Sure,", "Of course!", "Of course,"
        ]
        for p in openings {
            if s.hasPrefix(p) {
                s = String(s.dropFirst(p.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // De-duplicate verbatim paragraph blocks. Splits on blank lines —
        // "translation\n\ntranslation" collapses to a single copy. Order
        // preserved so the first occurrence wins.
        let paragraphs = s.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if paragraphs.count >= 2 {
            var seen = Set<String>()
            var unique: [String] = []
            for p in paragraphs where seen.insert(p).inserted {
                unique.append(p)
            }
            s = unique.joined(separator: "\n\n")
        }

        // "List of alternatives" failure mode. For short inputs Qwen 3B
        // occasionally returns several candidates on separate lines:
        //   hi
        //   привет
        //   здарова
        //   ohlolo
        // Heuristic: when the output has many more non-empty lines than the
        // input, the model is brainstorming instead of translating. Take
        // the first line that isn't an echo of the source and isn't longer
        // than 3× the source — that's almost always the real translation.
        let outputLines = s.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let sourceLines = originalText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let lowerSource = originalText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if outputLines.count >= 3, outputLines.count > sourceLines.count + 1 {
            let maxLen = max(40, originalText.count * 3)
            for line in outputLines {
                let lower = line.lowercased()
                if lower == lowerSource { continue }    // echo of source
                if line.count > maxLen { continue }     // far too long for a single translation
                s = line
                break
            }
        }

        // If the result is wrapped in matching quotes (and the source wasn't),
        // unwrap one level.
        let originalQuoted = originalText.hasPrefix("\"") && originalText.hasSuffix("\"")
        if !originalQuoted, s.count >= 2,
           s.hasPrefix("\""), s.hasSuffix("\"") {
            s = String(s.dropFirst().dropLast())
                 .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    func suggestAlternatives(
        for phrase: String,
        inFullTranslation fullTranslation: String,
        originalSource: String,
        from sourceLanguageCode: String,
        to targetLanguageCode: String
    ) async throws -> [String] {
        guard let container else { throw TranslationEngineError.modelNotLoaded }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.empty }

        let prompt = TranslationPrompt.alternativesUser(
            phrase: trimmed,
            fullTranslation: fullTranslation,
            originalSource: originalSource,
            sourceCode: sourceLanguageCode,
            targetCode: targetLanguageCode
        )

        // Retry cascade. Each attempt is an independent ChatSession with a
        // different (temperature, topP, filter strictness) tuple. The model
        // sometimes outputs only morphological variants on the first roll;
        // when that happens the strict filter rejects everything and the
        // user gets "No alternatives suggested" — so we widen the sampling
        // distribution on retry and, as a last resort, relax our own filter
        // before giving up.
        //
        //   pass 1 — balanced (0.7 temp, top-p 1.0)         · strict filter
        //   pass 2 — high variety (1.0 temp, top-p 0.95)    · strict filter
        //   pass 3 — focused beam (0.5 temp, top-p 0.5)     · loose filter
        let passes: [(temperature: Float, topP: Float, strict: Bool, label: String)] = [
            (0.7,  1.0,  true,  "balanced"),
            (1.0,  0.95, true,  "hot"),
            (0.5,  0.5,  false, "focused-loose")
        ]

        for (i, p) in passes.enumerated() {
            let session = ChatSession(
                container,
                instructions: TranslationPrompt.alternativesSystem,
                generateParameters: GenerateParameters(
                    maxTokens: 512,
                    temperature: p.temperature,
                    topP: p.topP
                )
            )
            let raw = try await session.respond(to: prompt)
            // Release Metal buffers from this pass before potentially
            // running another (or returning). Without this, three retry
            // passes leave triple the working set lying around in the cache.
            MLX.GPU.clearCache()
            let parsed = Self.parseAlternatives(
                raw,
                excluding: trimmed,
                limit: 6,
                strictMorphology: p.strict
            )
            if !parsed.isEmpty {
                if i > 0 {
                    Self.log.info("Alternatives succeeded on pass \(i + 1, privacy: .public) (\(p.label, privacy: .public))")
                }
                return parsed
            }
            Self.log.warning("Alternatives pass \(i + 1, privacy: .public) (\(p.label, privacy: .public)) returned 0 — retrying")
        }
        return []
    }

    /// Pull a clean alternatives list out of the model's raw output. Drops:
    ///   * numbering / bullets / surrounding quotes the model adds despite
    ///     the system prompt saying no
    ///   * duplicates
    ///   * the original phrase itself
    ///   * anything that *contains* the original word — catches the common
    ///     "Бесплатное" → "Бесплатное программное" failure mode where the
    ///     model treats "alternative" as "longer phrase with this word in it"
    ///   * anything dramatically longer than the selection (≥ 2× the source
    ///     word count + 1), which is almost always the model padding with
    ///     context words
    nonisolated private static func parseAlternatives(
        _ raw: String,
        excluding original: String,
        limit: Int,
        strictMorphology: Bool = true
    ) -> [String] {
        var alternatives: [String] = []
        var seen = Set<String>()
        let trimmedOriginal = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercasedOriginal = trimmedOriginal.lowercased()
        let originalWordCount = trimmedOriginal
            .split(whereSeparator: { $0.isWhitespace })
            .count
        // Allow some growth so very short single words can still get
        // two-word idiomatic alternatives, but cap aggressively for short
        // selections.
        let maxWordCount = max(originalWordCount * 2, originalWordCount + 1)

        for rawLine in raw.split(whereSeparator: \.isNewline) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // Strip "1.", "1)", "- ", "* ", "• " prefixes.
            if let r = line.range(of: #"^\s*\d+[.)\]]\s*"#, options: .regularExpression) {
                line.removeSubrange(r)
            }
            while let prefix = line.first, "-*•·—".contains(prefix) {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.count >= 2,
               (line.hasPrefix("\"") && line.hasSuffix("\"")) ||
               (line.hasPrefix("'") && line.hasSuffix("'")) {
                line = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
            }
            while let last = line.last, ",;".contains(last) {
                line.removeLast()
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            let lower = line.lowercased()
            if lower == lowercasedOriginal { continue }

            // Reject "Бесплатное программное"-style appendages. For short
            // selections (1-2 words) we use a whole-word check so that e.g.
            // English "love" still allows "lovely" as a true alternative
            // (different word), but "free" → "free software" gets rejected
            // (the word "free" reappears as a standalone token).
            let altWordsSet = Set(
                lower.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
                    .map(String.init)
            )
            if originalWordCount <= 2 {
                let origWordsSet = Set(
                    lowercasedOriginal
                        .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
                        .map(String.init)
                )
                if !altWordsSet.isDisjoint(with: origWordsSet) { continue }
            } else {
                // Longer selections: only reject if the alt contains the
                // whole original verbatim (clearly didn't rephrase at all).
                if lower.contains(lowercasedOriginal) { continue }
            }

            // Morphological-variant filter. The word-disjoint check above
            // rejects "Бесплатное программное" but NOT "Бесплатный" (a
            // different gender form of the same lemma — different string,
            // same meaning, useless as a synonym). Catch those by checking
            // the longest common prefix between every alt-word and every
            // orig-word: if one shares 70%+ of its leading characters with
            // the original word (and that prefix is ≥5 chars), it's almost
            // certainly the same lemma in a different inflection.
            //
            // 5-char minimum is the safety belt against false positives on
            // short English words (e.g. "go"/"good"/"goal" coincidentally
            // share short prefixes). Languages whose morphology lives in
            // suffixes — all Slavic, all Germanic, most Romance — fall
            // into the > 5-char regime naturally.
            //
            // The final retry pass calls us with `strictMorphology = false`
            // — if we got there it's because every previous attempt came
            // back empty, and *some* synonyms (even slightly-related ones)
            // beat showing the user "No alternatives suggested".
            if strictMorphology, originalWordCount <= 2 {
                let origWords = lowercasedOriginal
                    .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
                    .map(String.init)
                var rejectedAsMorph = false
                for altWord in altWordsSet where altWord.count >= 5 {
                    for origWord in origWords where origWord.count >= 5 {
                        let shared = altWord.commonPrefix(with: origWord)
                        let baseLen = min(altWord.count, origWord.count)
                        let ratio = Double(shared.count) / Double(baseLen)
                        if shared.count >= 5 && ratio >= 0.7 {
                            rejectedAsMorph = true
                            break
                        }
                    }
                    if rejectedAsMorph { break }
                }
                if rejectedAsMorph { continue }
            }

            // Length sanity — short selections shouldn't grow into sentences.
            let wordCount = line.split(whereSeparator: { $0.isWhitespace }).count
            if wordCount > maxWordCount { continue }

            if !seen.insert(lower).inserted { continue }
            alternatives.append(line)
            if alternatives.count >= limit { break }
        }
        return alternatives
    }

    func unload() async {
        container = nil
        loadedModelID = nil
        loadedEndpoint = nil
    }
}
