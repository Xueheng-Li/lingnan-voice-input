import Foundation

enum DictationHistorySource: String, Codable, CaseIterable {
    case homeDictation
    case keyboardDictation

    var displayName: String {
        switch self {
        case .homeDictation:
            return "语音输入"
        case .keyboardDictation:
            return "键盘输入"
        }
    }
}

struct DictationHistoryItem: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    let createdAt: Date
    let source: DictationHistorySource
    let text: String

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        source: DictationHistorySource,
        text: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.source = source
        self.text = text
    }
}
