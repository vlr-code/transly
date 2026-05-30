import AppKit
import Foundation
import OSLog

/// On-disk knowledge of the HuggingFace model cache used by MLX-Swift.
///
/// `MLXLMCommon`'s `loadModelContainer` defers downloads to swift-transformers'
/// `HubApi`, which puts everything under `~/Documents/huggingface/models/<id>`.
/// We touch the filesystem directly to check "is X downloaded", compute disk
/// usage, and delete on demand — there's no public Hub API for that yet.
@MainActor
enum ModelManager {

    private static let log = Logger(subsystem: "com.mydear.transly", category: "ModelManager")

    /// Root for all downloaded models.
    static var cacheRoot: URL {
        let docs = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        return docs
            .appendingPathComponent("huggingface")
            .appendingPathComponent("models")
    }

    /// Local folder for a given HF repo id, e.g. `mlx-community/Qwen2.5-3B-Instruct-4bit`.
    static func cacheURL(for modelID: String) -> URL {
        var url = cacheRoot
        for segment in modelID.split(separator: "/") {
            url.appendPathComponent(String(segment))
        }
        return url
    }

    /// True when the repo has at least one `.safetensors` weight file *and* a
    /// `config.json`. We use both because the downloader writes config.json
    /// first; a partial download has the config but no weights.
    static func isDownloaded(_ modelID: String) -> Bool {
        let folder = cacheURL(for: modelID)
        let fm = FileManager.default
        let configExists = fm.fileExists(atPath: folder.appendingPathComponent("config.json").path)
        guard configExists else { return false }
        guard let entries = try? fm.contentsOfDirectory(atPath: folder.path) else { return false }
        return entries.contains { $0.hasSuffix(".safetensors") }
    }

    /// Sum of all file sizes inside the model folder. Nil if folder doesn't exist.
    static func diskUsageBytes(for modelID: String) -> Int64? {
        let folder = cacheURL(for: modelID)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        var total: Int64 = 0
        if let it = FileManager.default.enumerator(at: folder,
                                                    includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in it {
                if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    static func delete(_ modelID: String) throws {
        let folder = cacheURL(for: modelID)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
        log.info("Deleted model \(modelID, privacy: .public)")
    }

    static func reveal(_ modelID: String) {
        let url = cacheURL(for: modelID)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(cacheRoot)
        }
    }

    /// IDs of all locally-downloaded models. Walks the cache root recursively
    /// (it's nested by org/repo).
    static func downloadedIDs() -> Set<String> {
        var ids: Set<String> = []
        let fm = FileManager.default
        guard let orgs = try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
        else { return ids }
        for org in orgs where !org.lastPathComponent.hasPrefix(".") {
            guard let repos = try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: nil)
            else { continue }
            for repo in repos where !repo.lastPathComponent.hasPrefix(".") {
                let id = org.lastPathComponent + "/" + repo.lastPathComponent
                if isDownloaded(id) { ids.insert(id) }
            }
        }
        return ids
    }
}
