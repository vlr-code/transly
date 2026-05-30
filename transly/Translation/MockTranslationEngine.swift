import Foundation

/// Stand-in engine used until MLX-Swift is wired up. Simulates load progress and
/// returns a placeholder translation so the entire UI / coordinator flow can be
/// exercised end-to-end without downloading anything.
final class MockTranslationEngine: TranslationEngine {

    func prepare(
        modelID: String,
        progress: @Sendable @MainActor @escaping (Double) -> Void
    ) async throws {
        for step in 0...10 {
            try await Task.sleep(nanoseconds: 50_000_000)
            let p = Double(step) / 10.0
            await MainActor.run { progress(p) }
        }
    }

    func translate(
        text: String,
        from sourceLanguageCode: String,
        to targetLanguageCode: String
    ) async throws -> String {
        guard !text.isEmpty else { throw TranslationEngineError.empty }
        try await Task.sleep(nanoseconds: 200_000_000)
        return "[\(sourceLanguageCode)→\(targetLanguageCode)] \(text)"
    }

    func suggestAlternatives(
        for phrase: String,
        inFullTranslation: String,
        originalSource: String,
        from sourceLanguageCode: String,
        to targetLanguageCode: String
    ) async throws -> [String] {
        try await Task.sleep(nanoseconds: 200_000_000)
        return [
            "alt-A(\(phrase))",
            "alt-B(\(phrase))",
            "alt-C(\(phrase))",
            "alt-D(\(phrase))"
        ]
    }

    func unload() async {}
}
