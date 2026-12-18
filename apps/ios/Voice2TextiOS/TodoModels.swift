import Foundation

enum TodoSourceType: String, Codable, Hashable, CaseIterable {
    case meeting
    case voiceMemo
    case thoughtDiary

    var title: String {
        switch self {
        case .meeting: return "会议"
        case .voiceMemo: return "备忘"
        case .thoughtDiary: return "思想日记"
        }
    }

    var iconName: String {
        switch self {
        case .meeting: return "waveform"
        case .voiceMemo: return "note.text"
        case .thoughtDiary: return "point.topleft.down.curvedto.point.bottomright.up"
        }
    }
}

enum TodoOriginKind: String, Codable, Hashable {
    case meetingActionItem
    case voiceMemoCheckbox
    case thoughtDiaryMilestone
    case thoughtDiaryThread

    var title: String {
        switch self {
        case .meetingActionItem: return "会议行动项"
        case .voiceMemoCheckbox: return "备忘待办"
        case .thoughtDiaryMilestone: return "思想里程碑"
        case .thoughtDiaryThread: return "思想线程"
        }
    }
}

enum TodoRecommendationStatus: String, Codable, Hashable {
    case new
    case imported
    case dismissed
}

enum TodoNavigationTarget: Hashable {
    case meeting(UUID)
    case voiceMemo(UUID)
    case thoughtDiaryTimeline
}

enum TodoSmartList: String, CaseIterable, Codable, Identifiable, Hashable {
    case today
    case scheduled
    case all
    case completed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "今天"
        case .scheduled: return "计划中"
        case .all: return "全部"
        case .completed: return "已完成"
        }
    }

    var iconName: String {
        switch self {
        case .today: return "calendar.circle.fill"
        case .scheduled: return "calendar.badge.clock"
        case .all: return "tray.full.fill"
        case .completed: return "checkmark.circle.fill"
        }
    }
}

struct TodoSourceReference: Codable, Identifiable, Hashable {
    let id: UUID
    let sourceType: TodoSourceType
    let sourceRecordID: UUID?
    let thoughtDiaryThreadID: UUID?
    let thoughtDiaryMilestoneID: UUID?
    let sourceTitle: String
    let sourceDate: Date
    let summary: String?

    init(
        id: UUID = UUID(),
        sourceType: TodoSourceType,
        sourceRecordID: UUID? = nil,
        thoughtDiaryThreadID: UUID? = nil,
        thoughtDiaryMilestoneID: UUID? = nil,
        sourceTitle: String,
        sourceDate: Date,
        summary: String? = nil
    ) {
        self.id = id
        self.sourceType = sourceType
        self.sourceRecordID = sourceRecordID
        self.thoughtDiaryThreadID = thoughtDiaryThreadID
        self.thoughtDiaryMilestoneID = thoughtDiaryMilestoneID
        self.sourceTitle = sourceTitle
        self.sourceDate = sourceDate
        self.summary = summary
    }

    var navigationTarget: TodoNavigationTarget {
        switch sourceType {
        case .meeting:
            return .meeting(sourceRecordID ?? UUID())
        case .voiceMemo:
            return .voiceMemo(sourceRecordID ?? UUID())
        case .thoughtDiary:
            return .thoughtDiaryTimeline
        }
    }

    var destination: TodoNavigationTarget {
        navigationTarget
    }

    var iconName: String {
        sourceType.iconName
    }
}

struct TodoRecommendation: Codable, Identifiable, Hashable {
    let id: UUID
    let stableKey: String
    var title: String
    var normalizedTitle: String
    var status: TodoRecommendationStatus
    var originKind: TodoOriginKind
    var sourceReferences: [TodoSourceReference]
    var suggestedDate: Date?
    var assignee: String?
    var tags: [String]
    var reason: String?
    var sourceFingerprint: String
    let createdAt: Date
    var updatedAt: Date

    var primarySource: TodoSourceReference? {
        sourceReferences.sorted { $0.sourceDate > $1.sourceDate }.first
    }

    var sourceDate: Date {
        primarySource?.sourceDate ?? updatedAt
    }

    var deadlineText: String? {
        guard let suggestedDate else { return nil }
        return TodoDateFormatters.shortDate.string(from: suggestedDate)
    }

    var text: String { title }
}

struct TodoRecord: Codable, Identifiable, Hashable {
    let id: UUID
    let recommendationStableKey: String?
    var title: String
    var notes: String?
    var sourceReferences: [TodoSourceReference]
    var scheduledDate: Date?
    var completedAt: Date?
    var assignee: String?
    var tags: [String]
    let createdAt: Date
    var updatedAt: Date

    var isCompleted: Bool {
        completedAt != nil
    }

    var primarySource: TodoSourceReference? {
        sourceReferences.sorted { $0.sourceDate > $1.sourceDate }.first
    }

    var source: TodoSourceReference {
        primarySource ?? TodoSourceReference(sourceType: .thoughtDiary, sourceTitle: "思想日记", sourceDate: createdAt)
    }

    var deadlineText: String? {
        guard let scheduledDate else { return nil }
        return TodoDateFormatters.shortDate.string(from: scheduledDate)
    }

    var sourceDateFormatted: String {
        TodoDateFormatters.sectionDate.string(from: source.sourceDate)
    }

    var text: String { title }
}

struct TodoCounts: Hashable {
    let today: Int
    let scheduled: Int
    let all: Int
    let completed: Int

    func count(for smartList: TodoSmartList) -> Int {
        switch smartList {
        case .today: return today
        case .scheduled: return scheduled
        case .all: return all
        case .completed: return completed
        }
    }
}

struct TodoRecommendationSeed: Codable {
    let recommendations: [TodoRecommendation]
    let todos: [TodoRecord]
}

struct TodoHomeSnapshot: Hashable {
    let counts: TodoCounts
    let recommendations: [TodoRecommendation]
    let recentTodos: [TodoRecord]

    func count(for smartList: TodoSmartList) -> Int {
        counts.count(for: smartList)
    }
}

enum TodoDateFormatters {
    static let shortDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    static let sectionDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter
    }()
}
