import Combine
import Foundation

/// A translation model the user can pick. Sizes/IDs match the `mlx-community`
/// repos on HuggingFace — these are exactly the strings we'll pass to MLX-Swift's
/// `Hub` loader.
///
/// Iteration 1 ships a hardcoded curated list; iteration 2 will introduce a live
/// catalog service (à la Dictly's `ModelCatalogService`) that pulls available
/// quantizations from the HF API.
struct TranslationModelInfo: Identifiable, Hashable, Sendable, Codable {
    let id: String                  // HF repo id, e.g. "mlx-community/Qwen2.5-3B-Instruct-4bit"
    let displayName: String
    let approximateSizeMB: Int
    let tier: Tier
    let notes: String

    enum Tier: String, Sendable, Codable {
        case small      // <= 2 GB, fast on any Mac
        case medium     // 2-4 GB, balanced
        case large      // 4 GB+, highest quality
    }

    /// Local on-disk folder for this model under `Application Support`.
    /// Same layout used by HF Hub: `repo_id` flattened with `_` instead of `/`.
    func localFolder(in base: URL) -> URL {
        let safe = id.replacingOccurrences(of: "/", with: "_")
        return base.appendingPathComponent(safe, isDirectory: true)
    }
}

// MARK: - Grading

nonisolated extension TranslationModelInfo {
    /// Translation-quality grade 1-5. Combines parameter count with a family
    /// quality factor: at the same size Qwen and Llama-3 outperform Phi
    /// (reasoning-focused) and small Mistral variants on multilingual tasks.
    /// Empirical, based on community translation benchmarks and our own
    /// testing on RU / DE / ZH pairs.
    var qualityGrade: Int {
        let lower = id.lowercased()
        let params = Self.parameterCountB(from: id) ?? 0
        switch true {
        case lower.contains("qwen"):
            if params < 1.0   { return 1 }
            if params < 2.0   { return 2 }
            if params < 5.0   { return 3 }
            if params < 10.0  { return 4 }
            return 5
        case lower.contains("gemma"):
            if params < 3.0   { return 2 }
            if params < 10.0  { return 4 }
            return 4
        case lower.contains("llama-3.2") || lower.contains("llama3.2"):
            if params < 2.0   { return 1 }
            if params < 4.0   { return 2 }
            return 3
        case lower.contains("llama-3.1") || lower.contains("llama3.1"):
            if params < 8.0   { return 3 }
            return 4
        case lower.contains("llama"):
            if params < 4.0   { return 2 }
            return 3
        case lower.contains("phi"):
            // Phi is reasoning-tuned, comparatively weak on multilingual.
            return 2
        case lower.contains("mistral"):
            if params < 7.0   { return 2 }
            return 3
        default:
            if params < 2.0   { return 1 }
            if params < 4.0   { return 2 }
            if params < 8.0   { return 3 }
            return 4
        }
    }

    /// Speed grade 1-5 — how fast inference feels on a recent M-series Mac.
    /// Mostly a function of size; smaller = snappier. 5 = instant, 1 = slow.
    var speedGrade: Int {
        switch approximateSizeMB {
        case ..<1000:    return 5
        case ..<2000:    return 4
        case ..<3500:    return 3
        case ..<5500:    return 2
        default:         return 1
        }
    }

    /// Recommended physical RAM (GB) to load and run this model comfortably.
    /// Rule of thumb: 4-bit MLX model needs roughly the same RAM as its disk
    /// size, plus 4 GB OS headroom. We round up to the nearest sensible
    /// shipping configuration (8 / 16 / 24 / 32 / 64 GB).
    var recommendedRAMGB: Int {
        let modelGB = Double(approximateSizeMB) / 1024.0
        let total   = modelGB * 1.4 + 4.0   // a little slack for context
        switch total {
        case ..<8.0:   return 8
        case ..<16.0:  return 16
        case ..<24.0:  return 24
        case ..<32.0:  return 32
        default:       return 64
        }
    }

    /// Human-readable speed label.
    var speedLabel: String {
        switch speedGrade {
        case 5: return "Instant"
        case 4: return "Fast"
        case 3: return "Balanced"
        case 2: return "Heavy"
        default: return "Slow"
        }
    }

    /// Extract the `B`-count from an HF repo id ("Qwen2.5-3B-Instruct-4bit" → 3.0).
    /// Returns nil when the id doesn't contain a recognisable parameter token.
    nonisolated static func parameterCountB(from id: String) -> Double? {
        guard let range = id.range(of: #"(\d+(?:\.\d+)?)B(?![a-z])"#,
                                   options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        return Double(id[range].dropLast())
    }
}

nonisolated enum TranslationModelCatalog {
    /// Curated picks — always shown at the top of the list, in this order.
    /// The live catalog service appends anything else `mlx-community` has on
    /// HuggingFace below these. Sizes are approximate (4-bit MLX quant).
    static let bundled: [TranslationModelInfo] = [
        TranslationModelInfo(
            id: "mlx-community/Qwen2.5-3B-Instruct-4bit",
            displayName: "Qwen 2.5 · 3B Instruct (recommended)",
            approximateSizeMB: 1900,
            tier: .medium,
            notes: "Balanced speed/quality. Strong multilingual coverage."
        ),
        TranslationModelInfo(
            id: "mlx-community/Qwen2.5-1.5B-Instruct-4bit",
            displayName: "Qwen 2.5 · 1.5B Instruct",
            approximateSizeMB: 950,
            tier: .small,
            notes: "Quick lookups, modest quality."
        ),
        TranslationModelInfo(
            id: "mlx-community/Qwen2.5-7B-Instruct-4bit",
            displayName: "Qwen 2.5 · 7B Instruct (high quality)",
            approximateSizeMB: 4200,
            tier: .large,
            notes: "Quality close to DeepL. Needs more RAM."
        ),
        TranslationModelInfo(
            id: "mlx-community/Qwen2.5-14B-Instruct-4bit",
            displayName: "Qwen 2.5 · 14B Instruct (maximum)",
            approximateSizeMB: 8500,
            tier: .large,
            notes: "Best translation. Heavy — only for M-series Macs with ≥16 GB."
        ),
        TranslationModelInfo(
            id: "mlx-community/gemma-2-2b-it-4bit",
            displayName: "Gemma 2 · 2B (fast)",
            approximateSizeMB: 1500,
            tier: .small,
            notes: "Fastest. Good for older Macs."
        ),
        TranslationModelInfo(
            id: "mlx-community/gemma-2-9b-it-4bit",
            displayName: "Gemma 2 · 9B",
            approximateSizeMB: 5400,
            tier: .large,
            notes: "Google's 9B — strong on European languages."
        ),
        TranslationModelInfo(
            id: "mlx-community/Llama-3.2-1B-Instruct-4bit",
            displayName: "Llama 3.2 · 1B",
            approximateSizeMB: 700,
            tier: .small,
            notes: "Smallest viable option. Tiny footprint."
        ),
        TranslationModelInfo(
            id: "mlx-community/Llama-3.2-3B-Instruct-4bit",
            displayName: "Llama 3.2 · 3B",
            approximateSizeMB: 1900,
            tier: .medium,
            notes: "Meta's 3B — alternative to Qwen 3B."
        ),
        TranslationModelInfo(
            id: "mlx-community/Meta-Llama-3.1-8B-Instruct-4bit",
            displayName: "Llama 3.1 · 8B",
            approximateSizeMB: 4800,
            tier: .large,
            notes: "Solid 8B alternative to Qwen 7B."
        ),
        TranslationModelInfo(
            id: "mlx-community/Phi-3.5-mini-instruct-4bit",
            displayName: "Phi 3.5 · mini",
            approximateSizeMB: 2200,
            tier: .medium,
            notes: "Microsoft's reasoning-focused 3.8B."
        ),
        TranslationModelInfo(
            id: "mlx-community/Mistral-7B-Instruct-v0.3-4bit",
            displayName: "Mistral 7B Instruct v0.3",
            approximateSizeMB: 4200,
            tier: .large,
            notes: "Mistral's classic, recently refreshed."
        )
    ]

    static let defaultModelID = "mlx-community/Qwen2.5-3B-Instruct-4bit"

    /// Search across the live catalog (curated + fetched).
    @MainActor
    static func info(for id: String) -> TranslationModelInfo? {
        TranslationModelCatalogService.shared.models.value.first { $0.id == id }
    }

    /// Best curated model the user's Mac can comfortably run. Empirically
    /// translation needs a 7B+ model to handle idiom, multi-clause sentences,
    /// and rare vocabulary well — anything smaller hallucinates on
    /// non-trivial input. So we recommend by simple RAM tiers:
    ///
    ///   • ≥ 22 GB → Qwen 2.5 14B (best)
    ///   • ≥ 14 GB → Qwen 2.5 7B  (baseline good translation)
    ///   • < 14 GB → Qwen 2.5 3B  (best we can do with limited RAM)
    nonisolated static func recommendedForCurrentMac() -> TranslationModelInfo? {
        let physGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        let id: String
        if physGB >= 22 {
            id = "mlx-community/Qwen2.5-14B-Instruct-4bit"
        } else if physGB >= 14 {
            id = "mlx-community/Qwen2.5-7B-Instruct-4bit"
        } else {
            id = "mlx-community/Qwen2.5-3B-Instruct-4bit"
        }
        return bundled.first { $0.id == id }
    }
}
