import Foundation
import Combine
import Hub
import OSLog

/// Downloads model files (config + tokenizer + safetensors weights) from a
/// HuggingFace endpoint into the local cache. Independent from MLX loading
/// so the user can stage models in the background without committing memory.
///
/// Per-model state is published via Combine — the model list view subscribes
/// and re-renders rows when any state changes.
@MainActor
final class ModelDownloader {

    static let shared = ModelDownloader()

    enum State: Equatable {
        case idle               // nothing happening
        case downloading(Double)
        case ready              // present on disk
        case error(String)
    }

    /// Per-model state — keyed by HF repo id.
    let states = CurrentValueSubject<[String: State], Never>([:])

    private static let log = Logger(subsystem: "com.mydear.transly", category: "Downloader")
    private var inFlight: [String: Task<Void, Never>] = [:]

    private init() {
        // Seed from disk so every model that's already downloaded reads `ready`
        // immediately on app launch.
        var initial: [String: State] = [:]
        for id in ModelManager.downloadedIDs() {
            initial[id] = .ready
        }
        states.send(initial)
    }

    /// Idempotent kickoff. Calling twice for the same id while a download is
    /// in flight is a no-op.
    func startDownload(modelID: String) {
        if inFlight[modelID] != nil { return }
        if ModelManager.isDownloaded(modelID) {
            update(modelID, .ready)
            return
        }
        update(modelID, .downloading(0))
        let endpoint = Settings.shared.hfEndpoint
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(modelID: modelID, endpoint: endpoint)
        }
        inFlight[modelID] = task
    }

    func cancelDownload(modelID: String) {
        inFlight[modelID]?.cancel()
        inFlight[modelID] = nil
        // Restore the right idle state based on whether files were partially written.
        update(modelID, ModelManager.isDownloaded(modelID) ? .ready : .idle)
    }

    /// Refresh disk-derived state for one model — call after delete / external
    /// changes.
    func refresh(modelID: String) {
        if inFlight[modelID] != nil { return }
        update(modelID, ModelManager.isDownloaded(modelID) ? .ready : .idle)
    }

    func state(for modelID: String) -> State {
        states.value[modelID] ?? .idle
    }

    // MARK: - Internals

    private func update(_ modelID: String, _ state: State) {
        var snapshot = states.value
        snapshot[modelID] = state
        states.send(snapshot)
    }

    private func run(modelID: String, endpoint: String) async {
        let hub = HubApi(endpoint: endpoint)
        let repo = Hub.Repo(id: modelID)
        let patterns = ["*.safetensors", "*.json", "*.txt", "tokenizer.model"]
        Self.log.info("Downloading \(modelID, privacy: .public) via \(endpoint, privacy: .public)")

        do {
            _ = try await hub.snapshot(from: repo, matching: patterns) { progress in
                let fraction = progress.fractionCompleted
                Task { @MainActor [weak self] in
                    self?.update(modelID, .downloading(fraction))
                }
            }
            await MainActor.run { [weak self] in
                self?.update(modelID, .ready)
                self?.inFlight[modelID] = nil
                Self.log.info("Downloaded \(modelID, privacy: .public)")
            }
        } catch is CancellationError {
            await MainActor.run { [weak self] in self?.inFlight[modelID] = nil }
        } catch {
            let msg = (error as NSError).localizedDescription
            Self.log.error("Download failed for \(modelID, privacy: .public): \(msg, privacy: .public)")
            await MainActor.run { [weak self] in
                self?.update(modelID, .error(msg))
                self?.inFlight[modelID] = nil
            }
        }
    }
}
