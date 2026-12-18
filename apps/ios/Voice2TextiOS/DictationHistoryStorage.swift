import Foundation

final class DictationHistoryStorage {
    static let shared = DictationHistoryStorage()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.dictation-history-storage")

    private var baseDirectory: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("DictationHistory")
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var historyURL: URL {
        baseDirectory.appendingPathComponent("history.json")
    }

    private func loadHistoryUnlocked() -> [DictationHistoryItem] {
        guard let data = try? Data(contentsOf: historyURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let items = try? decoder.decode([DictationHistoryItem].self, from: data) else { return [] }
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveHistoryUnlocked(_ items: [DictationHistoryItem]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(items.sorted { $0.createdAt > $1.createdAt })
        try data.write(to: historyURL, options: .atomic)
    }

    func loadHistory() -> [DictationHistoryItem] {
        queue.sync {
            loadHistoryUnlocked()
        }
    }

    func append(text: String, source: DictationHistorySource) throws -> DictationHistoryItem {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }

        let item = try queue.sync {
            try WebDAVLocalDataCoordinator.shared.performWrite {
                let item = DictationHistoryItem(source: source, text: trimmed)
                var items = loadHistoryUnlocked()
                items.insert(item, at: 0)
                try saveHistoryUnlocked(items)
                WebDAVTaskStore.shared.enqueueUploadReconcile()
                return item
            }
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        let url = historyURL
        Task { @MainActor in
            iCloudSyncService.shared.uploadDictationHistoryFile(url)
        }
        return item
    }
}
