import Foundation

struct HistoryItem: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let text: String
    let isPolished: Bool

    init(text: String, isPolished: Bool) {
        self.init(id: UUID(), timestamp: Date(), text: text, isPolished: isPolished)
    }

    init(id: UUID, timestamp: Date, text: String, isPolished: Bool) {
        self.id = id
        self.timestamp = timestamp
        self.text = text
        self.isPolished = isPolished
    }
}

/// Write surface AppState uses (tests inject an in-memory store so parallel suites never share the
/// singleton or the persisted history).
protocol TranscriptionHistoryWriting: AnyObject {
    func add(_ text: String, isPolished: Bool)
    func upsert(id: UUID, timestamp: Date, text: String, isPolished: Bool)
}

final class TranscriptionHistory: TranscriptionHistoryWriting {
    static let shared = TranscriptionHistory()

    private let key = "transcriptionHistory"
    private let maxItems = 100

    private(set) var items: [HistoryItem] = []

    var onChanged: (() -> Void)?

    private init() {
        load()
    }

    func add(_ text: String, isPolished: Bool) {
        let item = HistoryItem(text: text, isPolished: isPolished)
        items.insert(item, at: 0)
        if items.count > maxItems {
            items = Array(items.prefix(maxItems))
        }
        save()
        onChanged?()
    }

    /// Persist progressively inserted stream output as one segment-level history item.
    func upsert(id: UUID, timestamp: Date, text: String, isPolished: Bool) {
        let item = HistoryItem(
            id: id,
            timestamp: timestamp,
            text: text,
            isPolished: isPolished
        )
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index] = item
        } else {
            items.insert(item, at: 0)
            if items.count > maxItems {
                items = Array(items.prefix(maxItems))
            }
        }
        save()
        onChanged?()
    }

    func clear() {
        items = []
        save()
        onChanged?()
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        save()
        onChanged?()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([HistoryItem].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
