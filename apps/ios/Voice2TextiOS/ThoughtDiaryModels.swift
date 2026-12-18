import Foundation

enum ThoughtDiarySourceType: String, Codable, CaseIterable, Hashable {
    case meeting
    case voiceMemo

    var displayName: String {
        switch self {
        case .meeting:
            return "会议记录"
        case .voiceMemo:
            return "语音备忘"
        }
    }
}

enum ThoughtDiaryInsightKind: String, Codable, CaseIterable, Hashable {
    case decision
    case turningPoint
    case insight
    case problem
    case nextStep

    var displayName: String {
        switch self {
        case .decision:
            return "决策"
        case .turningPoint:
            return "转折"
        case .insight:
            return "洞察"
        case .problem:
            return "问题"
        case .nextStep:
            return "推进"
        }
    }
}

enum ThoughtDiaryJumpDestination: String, Codable, Hashable {
    case meetingDetail
    case voiceMemoDetail
}

enum ThoughtDiarySourceExistenceState: String, Codable, Hashable {
    case available
    case missing
}

enum ThoughtDiaryTimelineScale: String, Codable, CaseIterable, Hashable, Identifiable {
    case day
    case week
    case month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .day:
            return "日"
        case .week:
            return "周"
        case .month:
            return "月"
        }
    }
}

struct ThoughtDiaryPipelineVersions: Codable, Hashable {
    static let current = ThoughtDiaryPipelineVersions(
        ingestionVersion: 1,
        canonicalVersion: 1,
        extractionVersion: 1,
        clusteringVersion: 1,
        milestoneVersion: 1,
        projectionVersion: 2,
        semanticVersion: 1
    )

    let ingestionVersion: Int
    let canonicalVersion: Int
    let extractionVersion: Int
    let clusteringVersion: Int
    let milestoneVersion: Int
    let projectionVersion: Int
    let semanticVersion: Int
}

struct ThoughtDiaryPipelineManifest: Codable, Hashable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let pipelineVersions: ThoughtDiaryPipelineVersions
    let currentRevisionID: String
    let lastPublishedAt: Date?
    let lastFullRebuildAt: Date?
    let lastIncrementalRunAt: Date?
}

struct ThoughtDiaryPipelineState: Codable, Hashable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let publishedRevisionID: String?
    let dirtySourceKeys: [String]
    let dirtyCanonicalKeys: [String]
    let dirtyInsightKeys: [String]
    let affectedThreadKeys: [String]
    let dirtyClusterKeys: [String]
    let dirtyMilestoneKeys: [String]
    let dirtyProjectionBuckets: [String]
    let pendingProjectionScales: [ThoughtDiaryTimelineScale]
    let latestFullRebuildAt: Date?
    let latestIncrementalRunAt: Date?
}

struct IngestedSourceEnvelope: Codable, Identifiable, Hashable {
    let id: UUID
    let sourceType: ThoughtDiarySourceType
    let sourceRecordID: UUID
    let sourceStableKey: String
    let createdAt: Date
    let updatedAt: Date?
    let rawTitle: String?
    let rawBody: String
    let tags: [String]
    let metadata: [String: String]
    let sourceVersion: Int
    let rawFingerprint: String
}

struct CanonicalThoughtSourceRecord: Codable, Identifiable, Hashable {
    let id: UUID
    let sourceStableKey: String
    let sourceType: ThoughtDiarySourceType
    let sourceRecordID: UUID
    let createdAt: Date
    let updatedAt: Date?
    let canonicalTitle: String
    let canonicalSummary: String
    let canonicalText: String
    let tags: [String]
    let keywords: [String]
    let normalizedTags: [String]
    let topicKey: String
    let canonicalVersion: Int
    let sourceVersion: Int
    let sourceFingerprint: String
    let canonicalFingerprint: String
    let metadata: [String: String]
}

struct ThoughtDiarySourceAvailability: Codable, Hashable {
    let state: ThoughtDiarySourceExistenceState
    let checkedAt: Date

    var exists: Bool {
        state == .available
    }
}

struct ThoughtDiarySourceJumpMetadata: Codable, Hashable {
    let destination: ThoughtDiaryJumpDestination
    let sourceType: ThoughtDiarySourceType
    let sourceRecordID: UUID
    let sourceStableKey: String
    let sourceTitle: String

    var sourceLabel: String {
        sourceType.displayName
    }
}

struct ThoughtDiarySourceRecord: Codable, Identifiable, Hashable {
    let id: UUID
    let stableKey: String
    let sourceType: ThoughtDiarySourceType
    let sourceRecordID: UUID
    let createdAt: Date
    let title: String
    let summary: String
    let canonicalText: String
    let contentHash: String
    let sourceVersion: Int
    let tags: [String]
    let topicKey: String
    let keywords: [String]
    let jump: ThoughtDiarySourceJumpMetadata
    let availability: ThoughtDiarySourceAvailability
}

struct ThoughtDiaryInsight: Codable, Identifiable, Hashable {
    let id: UUID
    let stableKey: String
    let threadID: UUID
    let threadStableKey: String
    let sourceIDs: [UUID]
    let sourceStableKeys: [String]
    let occurredAt: Date
    let kind: ThoughtDiaryInsightKind
    let importanceScore: Double
    let confidence: Double
    let title: String
    let summary: String
    let evidenceText: String
    let fingerprint: String
    let reason: String
    let metadata: [String: String]
    let jump: ThoughtDiarySourceJumpMetadata
    let availability: ThoughtDiarySourceAvailability
    let outcome: String?
    let nextStep: String?
}

struct ThoughtDiaryClusterArtifact: Codable, Identifiable, Hashable {
    let id: UUID
    let stableKey: String
    let threadID: UUID
    let threadStableKey: String
    let insightIDs: [UUID]
    let insightStableKeys: [String]
    let sourceIDs: [UUID]
    let sourceStableKeys: [String]
    let anchorDate: Date
    let dayBucketKey: String
    let clusterFingerprint: String
    let clusteringVersion: Int
    let dominantKind: ThoughtDiaryInsightKind
    let importanceScore: Double
    let reason: String
    let metadata: [String: String]
}

struct ThoughtDiaryMilestone: Codable, Identifiable, Hashable {
    let id: UUID
    let stableKey: String
    let threadID: UUID
    let threadStableKey: String
    let insightIDs: [UUID]
    let sourceIDs: [UUID]
    let sourceStableKeys: [String]
    let anchorDate: Date
    let displayTitle: String
    let subtitle: String?
    let kind: ThoughtDiaryInsightKind
    let importanceScore: Double
    let confidence: Double
    let detailSummary: String
    let narrative: [String]
    let fingerprint: String
    let reason: String
    let metadata: [String: String]
    let outcome: String?
    let nextStep: String?
    let sourceTypes: [ThoughtDiarySourceType]
    let sourceCount: Int
}

struct ThoughtDiaryProjectionGroup: Codable, Identifiable, Hashable {
    let id: String
    let bucketKey: String
    let anchorDate: Date
    let dateLabel: String
    let secondaryDateLabel: String?
    let clusterCount: Int
    let leadKind: ThoughtDiaryInsightKind
    let densityTier: String
    let fingerprint: String
    let items: [ThoughtDiaryProjectionItem]
}

struct ThoughtDiaryProjectionItem: Codable, Identifiable, Hashable {
    let id: UUID
    let milestoneID: UUID
    let title: String
    let subtitle: String?
    let anchorDate: Date
    let threadID: UUID
    let showsDate: Bool
    let stackPosition: Int
    let isLead: Bool
}

struct ThoughtDiaryProjectionArtifact: Codable, Hashable {
    let scale: ThoughtDiaryTimelineScale
    let generatedAt: Date
    let fingerprint: String
    let reason: String
    let metadata: [String: String]
    let groups: [ThoughtDiaryProjectionGroup]
    let milestoneIDs: [UUID]
}

struct ThoughtDiaryProjectionBucketCache: Codable, Hashable, Identifiable {
    var id: String { "\(scale.rawValue)#\(bucketKey)" }

    let scale: ThoughtDiaryTimelineScale
    let bucketKey: String
    let bucketFingerprint: String
    let generatedAt: Date
    let milestoneIDs: [UUID]
    let group: ThoughtDiaryProjectionGroup
}

struct ThoughtDiaryProjectionCacheArtifact: Codable, Hashable {
    let scale: ThoughtDiaryTimelineScale
    let projectionVersion: Int
    let generatedAt: Date
    let buckets: [ThoughtDiaryProjectionBucketCache]
}

struct ThoughtDiarySemanticTextItem: Codable, Hashable, Identifiable {
    var id: String { stableKey }

    let stableKey: String
    let text: String
    let metadata: [String: String]
    let textFingerprint: String
}

struct ThoughtDiarySemanticEmbeddingRequest: Codable, Hashable {
    let schemaVersion: Int
    let requestID: String
    let providerHint: String?
    let purpose: String
    let items: [ThoughtDiarySemanticTextItem]
}

struct ThoughtDiarySemanticEmbeddingItem: Codable, Hashable, Identifiable {
    var id: String { stableKey }

    let stableKey: String
    let vector: [Double]
    let dimension: Int
    let fingerprint: String
    let cached: Bool
}

struct ThoughtDiarySemanticEmbeddingResponse: Codable, Hashable {
    let schemaVersion: Int
    let requestID: String
    let provider: String
    let model: String
    let items: [ThoughtDiarySemanticEmbeddingItem]
}

struct ThoughtDiarySemanticCandidate: Codable, Hashable, Identifiable {
    var id: String { stableKey }

    let stableKey: String
    let text: String
    let metadata: [String: String]
    let scoreHint: Double?
}

struct ThoughtDiarySemanticRerankRequest: Codable, Hashable {
    let schemaVersion: Int
    let requestID: String
    let query: String
    let queryMetadata: [String: String]
    let candidates: [ThoughtDiarySemanticCandidate]
    let topK: Int
}

struct ThoughtDiarySemanticRankedCandidate: Codable, Hashable, Identifiable {
    var id: String { stableKey }

    let stableKey: String
    let rank: Int
    let score: Double
    let reasons: [String]
}

struct ThoughtDiarySemanticRerankResponse: Codable, Hashable {
    let schemaVersion: Int
    let requestID: String
    let provider: String
    let model: String
    let rankedCandidates: [ThoughtDiarySemanticRankedCandidate]
}

struct ThoughtDiaryThread: Codable, Identifiable, Hashable {
    let id: UUID
    let stableKey: String
    let title: String
    let summary: String
    let createdAt: Date
    let updatedAt: Date
    let milestoneIDs: [UUID]
    let latestConclusion: String?
    let nextStep: String?
    let sourceTypes: [ThoughtDiarySourceType]
    let keywords: [String]
    let sourceCount: Int
}

struct ThoughtDiaryIndexSnapshot: Codable, Hashable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let generatedAt: Date
    let sources: [ThoughtDiarySourceRecord]
    let insights: [ThoughtDiaryInsight]
    let milestones: [ThoughtDiaryMilestone]
    let threads: [ThoughtDiaryThread]

    var sourceCount: Int {
        sources.count
    }

    var insightCount: Int {
        insights.count
    }

    var milestoneCount: Int {
        milestones.count
    }

    var threadCount: Int {
        threads.count
    }
}
