import Foundation
import Combine
import OSLog

/// Live catalog of translation-capable MLX models. Curated entries from
/// `TranslationModelCatalog.bundled` are always present and shown first; the
/// rest come from a HuggingFace `mlx-community` query at startup and are
/// cached in `UserDefaults` so the list shows instantly on subsequent
/// launches — even offline.
///
/// Unlike Dictly (which queries one repo's tree because all WhisperKit
/// variants live inside `argmaxinc/whisperkit-coreml`), MLX models are each
/// their own repo. We hit `/api/models?author=mlx-community` with a few
/// search filters and parse the returned repo IDs.
@MainActor
final class TranslationModelCatalogService {

    static let shared = TranslationModelCatalogService()

    private static let log = Logger(subsystem: "com.mydear.transly", category: "ModelCatalog")

    let models = CurrentValueSubject<[TranslationModelInfo], Never>(TranslationModelCatalog.bundled)
    let isLoading = CurrentValueSubject<Bool, Never>(false)
    let lastError = CurrentValueSubject<String?, Never>(nil)
    let lastRefreshAt = CurrentValueSubject<Date?, Never>(nil)

    private let cacheKey = "translationCatalog.v1"
    private let cacheDateKey = "translationCatalog.v1.date"
    private var refreshTask: Task<Void, Never>?

    private init() {
        loadFromCache()
        refresh()
    }

    func refresh() {
        refreshTask?.cancel()
        isLoading.send(true)
        lastError.send(nil)
        let endpoint = Settings.shared.hfEndpoint
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let remote = try await Self.fetchModels(endpoint: endpoint)
                if Task.isCancelled { return }
                self.merge(remote)
                self.isLoading.send(false)
                self.lastRefreshAt.send(Date())
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                Self.log.error("Catalog refresh failed: \(error.localizedDescription, privacy: .public)")
                self.lastError.send(error.localizedDescription)
                self.isLoading.send(false)
            }
        }
    }

    private func merge(_ remote: [TranslationModelInfo]) {
        // Curated entries are always pinned at the top in the order they're
        // declared in `TranslationModelCatalog.bundled` — these are the picks
        // we vouch for. Everything from the API comes after, sorted by tier
        // then by size, with duplicates already merged.
        let curated = TranslationModelCatalog.bundled
        let curatedIDs = Set(curated.map(\.id))
        let extras = remote.filter { !curatedIDs.contains($0.id) }
            .sorted { lhs, rhs in
                let lt = Self.tierOrder(lhs.tier)
                let rt = Self.tierOrder(rhs.tier)
                if lt != rt { return lt < rt }
                return lhs.approximateSizeMB < rhs.approximateSizeMB
            }
        let combined = curated + extras
        models.send(combined)
        saveToCache(extras)   // only cache the extras; curated lives in code
    }

    private static func tierOrder(_ t: TranslationModelInfo.Tier) -> Int {
        switch t {
        case .small:  return 0
        case .medium: return 1
        case .large:  return 2
        }
    }

    // MARK: - Cache

    private func loadFromCache() {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let cached = try? JSONDecoder().decode([TranslationModelInfo].self, from: data)
        else { return }
        let curated = TranslationModelCatalog.bundled
        let curatedIDs = Set(curated.map(\.id))
        let extras = cached.filter { !curatedIDs.contains($0.id) }
        models.send(curated + extras)
        if let date = UserDefaults.standard.object(forKey: cacheDateKey) as? Date {
            lastRefreshAt.send(date)
        }
    }

    private func saveToCache(_ extras: [TranslationModelInfo]) {
        guard let data = try? JSONEncoder().encode(extras) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey)
        UserDefaults.standard.set(Date(), forKey: cacheDateKey)
    }

    // MARK: - HF fetch

    /// We fire several search-scoped requests (HF's `search` param is a
    /// substring match) and union the results. This covers both `-Instruct-`
    /// and `-it-` naming, and includes "chat" variants.
    private static let searchQueries = ["Instruct-4bit", "it-4bit", "chat-4bit"]

    private static func fetchModels(endpoint: String) async throws -> [TranslationModelInfo] {
        var collected: [String: TranslationModelInfo] = [:]
        for query in searchQueries {
            let urlString = "\(endpoint)/api/models?author=mlx-community&search=\(query)&limit=200&sort=downloads&direction=-1"
            guard let url = URL(string: urlString) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 20
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let page = try JSONDecoder().decode([HFModel].self, from: data)
            for entry in page {
                guard let info = parse(entry) else { continue }
                collected[info.id] = info
            }
        }
        log.info("Catalog fetched \(collected.count, privacy: .public) translation-capable models")
        return Array(collected.values)
    }

    private static func parse(_ hf: HFModel) -> TranslationModelInfo? {
        let id = hf.id
        let lower = id.lowercased()

        // Must be 4-bit MLX quant and an instruct/chat tune.
        guard lower.contains("-4bit") || lower.contains("4bit") else { return nil }
        let isInstruct = lower.contains("instruct") || lower.contains("-it-") || lower.hasSuffix("-it") || lower.contains("chat")
        guard isInstruct else { return nil }

        // Exclude specialised variants that aren't good translators.
        let excludes = ["coder", "math", "vision", "audio", "embed", "dpo", "abliterated", "uncensored"]
        if excludes.contains(where: { lower.contains($0) }) { return nil }

        // Family allow-list — keeps results to known translators.
        let families = ["qwen", "gemma", "llama", "mistral", "phi"]
        guard families.contains(where: { lower.contains($0) }) else { return nil }

        // Extract parameter count (e.g. "3B", "1.5B").
        guard let paramB = extractParameterCount(from: id) else { return nil }
        // Tiny < 1B are too weak for translation; >14B are too heavy for most Macs.
        guard paramB >= 1.0, paramB <= 14.5 else { return nil }

        let sizeMB = approxSizeMB(paramB: paramB)
        let tier: TranslationModelInfo.Tier =
            sizeMB < 2000 ? .small :
            sizeMB < 5000 ? .medium : .large

        return TranslationModelInfo(
            id: id,
            displayName: deriveDisplayName(from: id),
            approximateSizeMB: sizeMB,
            tier: tier,
            notes: ""
        )
    }

    private static func extractParameterCount(from id: String) -> Double? {
        // "Qwen2.5-3B-Instruct-4bit" → 3.0
        // "Qwen2.5-1.5B-Instruct-4bit" → 1.5
        guard let range = id.range(of: #"(\d+(?:\.\d+)?)B(?![a-z])"#,
                                   options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let s = id[range]
        return Double(s.dropLast())   // drop "B"
    }

    private static func approxSizeMB(paramB: Double) -> Int {
        // 4-bit quant ≈ 0.55 GB per 1B params + ~50 MB overhead (tokenizer/config).
        Int((paramB * 600.0).rounded() + 50)
    }

    /// Turn "mlx-community/Qwen2.5-3B-Instruct-4bit" into "Qwen 2.5 · 3B Instruct".
    private static func deriveDisplayName(from id: String) -> String {
        let trimmed = id.split(separator: "/").last.map(String.init) ?? id
        var s = trimmed
            .replacingOccurrences(of: "-4bit", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-Instruct", with: " Instruct", options: .caseInsensitive)
            .replacingOccurrences(of: "-instruct", with: " Instruct", options: .caseInsensitive)
            .replacingOccurrences(of: "-it", with: " IT", options: .caseInsensitive)
            .replacingOccurrences(of: "-chat", with: " Chat", options: .caseInsensitive)
            .replacingOccurrences(of: "Meta-", with: "")
        // Insert a space + dot between family and version: "Qwen2.5-3B" → "Qwen 2.5 · 3B"
        if let m = s.range(of: #"^([A-Za-z]+)(\d[\d.]*)-"#, options: .regularExpression) {
            let head = s[m]
            if let split = head.firstIndex(where: { $0.isNumber }) {
                let family = head[head.startIndex..<split]
                let version = head[split..<head.index(before: head.endIndex)]
                s = "\(family) \(version) · " + s[m.upperBound...]
            }
        }
        return s.replacingOccurrences(of: "-", with: " ")
                .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - HF response shape

    private struct HFModel: Decodable {
        let id: String
        let downloads: Int?
    }
}
