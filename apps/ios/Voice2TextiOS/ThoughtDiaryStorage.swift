import Foundation

struct ThoughtDiaryPublishedArtifacts {
    let manifest: ThoughtDiaryPipelineManifest
    let pipelineState: ThoughtDiaryPipelineState
    let ingestedSources: [IngestedSourceEnvelope]
    let canonicalRecords: [CanonicalThoughtSourceRecord]
    let insights: [ThoughtDiaryInsight]
    let clusters: [ThoughtDiaryClusterArtifact]
    let milestones: [ThoughtDiaryMilestone]
    let dayProjection: ThoughtDiaryProjectionArtifact
    let weekProjection: ThoughtDiaryProjectionArtifact
    let monthProjection: ThoughtDiaryProjectionArtifact
    let dayProjectionCache: ThoughtDiaryProjectionCacheArtifact
    let weekProjectionCache: ThoughtDiaryProjectionCacheArtifact
    let monthProjectionCache: ThoughtDiaryProjectionCacheArtifact
    let snapshot: ThoughtDiaryIndexSnapshot
}

final class ThoughtDiaryStorage {
    static let shared = ThoughtDiaryStorage()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.thought-diary-storage")

    private init() {}

    private var baseDirectory: URL {
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documentsDirectory.appendingPathComponent("ThoughtDiary")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    var indexURL: URL {
        baseDirectory.appendingPathComponent("index.json")
    }

    var manifestURL: URL {
        baseDirectory.appendingPathComponent("manifest.json")
    }

    var pipelineStateURL: URL {
        baseDirectory.appendingPathComponent("pipeline_state.json")
    }

    var ingestedSourcesURL: URL {
        baseDirectory.appendingPathComponent("ingested_sources.json")
    }

    var canonicalRecordsURL: URL {
        baseDirectory.appendingPathComponent("canonical_records.json")
    }

    var insightsURL: URL {
        baseDirectory.appendingPathComponent("insights.json")
    }

    var clustersURL: URL {
        baseDirectory.appendingPathComponent("clusters.json")
    }

    var milestonesURL: URL {
        baseDirectory.appendingPathComponent("milestones.json")
    }

    var dayProjectionURL: URL {
        baseDirectory.appendingPathComponent("projection_day.json")
    }

    var weekProjectionURL: URL {
        baseDirectory.appendingPathComponent("projection_week.json")
    }

    var monthProjectionURL: URL {
        baseDirectory.appendingPathComponent("projection_month.json")
    }

    var dayProjectionCacheURL: URL {
        baseDirectory.appendingPathComponent("projection_day_cache.json")
    }

    var weekProjectionCacheURL: URL {
        baseDirectory.appendingPathComponent("projection_week_cache.json")
    }

    var monthProjectionCacheURL: URL {
        baseDirectory.appendingPathComponent("projection_month_cache.json")
    }

    private var revisionsDirectory: URL {
        let directory = baseDirectory.appendingPathComponent("revisions", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func snapshotExists() -> Bool {
        queue.sync {
            guard let manifest = loadCurrentManifestLocked() else {
                return false
            }
            let revisionURL = revisionDirectoryURL(for: manifest.currentRevisionID)
            return fileManager.fileExists(atPath: revisionURL.appendingPathComponent("index.json").path)
        }
    }

    func loadSnapshot() -> ThoughtDiaryIndexSnapshot? {
        queue.sync {
            loadPublishedArtifactsLocked()?.snapshot
        }
    }

    func saveSnapshot(_ snapshot: ThoughtDiaryIndexSnapshot) throws {
        try queue.sync {
            let manifest = loadCurrentManifestLocked()
            let revisionID = manifest?.currentRevisionID ?? "manual-\(UUID().uuidString)"
            let revisionURL = revisionDirectoryURL(for: revisionID)
            try fileManager.createDirectory(at: revisionURL, withIntermediateDirectories: true)
            try save(snapshot, to: revisionURL.appendingPathComponent("index.json"))
        }
    }

    func loadManifest() -> ThoughtDiaryPipelineManifest? {
        queue.sync {
            guard let manifest: ThoughtDiaryPipelineManifest = load(ThoughtDiaryPipelineManifest.self, from: manifestURL),
                  manifest.schemaVersion == ThoughtDiaryPipelineManifest.currentSchemaVersion else {
                return nil
            }
            return manifest
        }
    }

    func currentRevisionID() -> String? {
        queue.sync {
            loadCurrentManifestLocked()?.currentRevisionID
        }
    }

    func saveManifest(_ manifest: ThoughtDiaryPipelineManifest) throws {
        try queue.sync {
            try save(manifest, to: manifestURL)
        }
    }

    func loadPipelineState() -> ThoughtDiaryPipelineState? {
        queue.sync {
            loadPublishedArtifactsLocked()?.pipelineState
        }
    }

    func savePipelineState(_ state: ThoughtDiaryPipelineState) throws {
        try queue.sync {
            let manifest = loadCurrentManifestLocked()
            let revisionID = manifest?.currentRevisionID ?? "manual-\(UUID().uuidString)"
            let revisionURL = revisionDirectoryURL(for: revisionID)
            try fileManager.createDirectory(at: revisionURL, withIntermediateDirectories: true)
            try save(state, to: revisionURL.appendingPathComponent("pipeline_state.json"))
        }
    }

    func loadIngestedSources() -> [IngestedSourceEnvelope] {
        queue.sync {
            loadPublishedArtifactsLocked()?.ingestedSources ?? []
        }
    }

    func saveIngestedSources(_ sources: [IngestedSourceEnvelope]) throws {
        try queue.sync {
            let manifest = loadCurrentManifestLocked()
            let revisionID = manifest?.currentRevisionID ?? "manual-\(UUID().uuidString)"
            let revisionURL = revisionDirectoryURL(for: revisionID)
            try fileManager.createDirectory(at: revisionURL, withIntermediateDirectories: true)
            try save(sources, to: revisionURL.appendingPathComponent("ingested_sources.json"))
        }
    }

    func loadCanonicalRecords() -> [CanonicalThoughtSourceRecord] {
        queue.sync {
            loadPublishedArtifactsLocked()?.canonicalRecords ?? []
        }
    }

    func saveCanonicalRecords(_ records: [CanonicalThoughtSourceRecord]) throws {
        try queue.sync {
            let manifest = loadCurrentManifestLocked()
            let revisionID = manifest?.currentRevisionID ?? "manual-\(UUID().uuidString)"
            let revisionURL = revisionDirectoryURL(for: revisionID)
            try fileManager.createDirectory(at: revisionURL, withIntermediateDirectories: true)
            try save(records, to: revisionURL.appendingPathComponent("canonical_records.json"))
        }
    }

    func loadPublishedArtifacts() -> ThoughtDiaryPublishedArtifacts? {
        queue.sync {
            loadPublishedArtifactsLocked()
        }
    }

    func hasCompletePublishedRevision() -> Bool {
        queue.sync {
            loadPublishedArtifactsLocked() != nil
        }
    }

    func publishRevision(_ artifacts: ThoughtDiaryPublishedArtifacts) throws {
        try queue.sync {
            let revisionURL = revisionDirectoryURL(for: artifacts.manifest.currentRevisionID)
            try fileManager.createDirectory(at: revisionURL, withIntermediateDirectories: true)
            try save(artifacts.ingestedSources, to: revisionURL.appendingPathComponent("ingested_sources.json"))
            try save(artifacts.canonicalRecords, to: revisionURL.appendingPathComponent("canonical_records.json"))
            try save(artifacts.insights, to: revisionURL.appendingPathComponent("insights.json"))
            try save(artifacts.clusters, to: revisionURL.appendingPathComponent("clusters.json"))
            try save(artifacts.milestones, to: revisionURL.appendingPathComponent("milestones.json"))
            try save(artifacts.dayProjection, to: revisionURL.appendingPathComponent("projection_day.json"))
            try save(artifacts.weekProjection, to: revisionURL.appendingPathComponent("projection_week.json"))
            try save(artifacts.monthProjection, to: revisionURL.appendingPathComponent("projection_month.json"))
            try save(artifacts.dayProjectionCache, to: revisionURL.appendingPathComponent("projection_day_cache.json"))
            try save(artifacts.weekProjectionCache, to: revisionURL.appendingPathComponent("projection_week_cache.json"))
            try save(artifacts.monthProjectionCache, to: revisionURL.appendingPathComponent("projection_month_cache.json"))
            try save(artifacts.pipelineState, to: revisionURL.appendingPathComponent("pipeline_state.json"))
            try save(artifacts.snapshot, to: revisionURL.appendingPathComponent("index.json"))
            try save(artifacts.manifest, to: manifestURL)
        }
    }

    func deleteSnapshot() throws {
        try queue.sync {
            guard let manifest = loadCurrentManifestLocked() else {
                return
            }
            let snapshotURL = revisionDirectoryURL(for: manifest.currentRevisionID).appendingPathComponent("index.json")
            guard fileManager.fileExists(atPath: snapshotURL.path) else {
                return
            }
            try fileManager.removeItem(at: snapshotURL)
        }
    }

    private func loadPublishedArtifactsLocked() -> ThoughtDiaryPublishedArtifacts? {
        guard let manifest = loadCurrentManifestLocked(),
              manifest.schemaVersion == ThoughtDiaryPipelineManifest.currentSchemaVersion else {
            return nil
        }

        let revisionURL = revisionDirectoryURL(for: manifest.currentRevisionID)
        guard let pipelineState: ThoughtDiaryPipelineState = load(ThoughtDiaryPipelineState.self, from: revisionURL.appendingPathComponent("pipeline_state.json")),
              pipelineState.schemaVersion == ThoughtDiaryPipelineState.currentSchemaVersion,
              let ingestedSources: [IngestedSourceEnvelope] = load([IngestedSourceEnvelope].self, from: revisionURL.appendingPathComponent("ingested_sources.json")),
              let canonicalRecords: [CanonicalThoughtSourceRecord] = load([CanonicalThoughtSourceRecord].self, from: revisionURL.appendingPathComponent("canonical_records.json")),
              let insights: [ThoughtDiaryInsight] = load([ThoughtDiaryInsight].self, from: revisionURL.appendingPathComponent("insights.json")),
              let clusters: [ThoughtDiaryClusterArtifact] = load([ThoughtDiaryClusterArtifact].self, from: revisionURL.appendingPathComponent("clusters.json")),
              let milestones: [ThoughtDiaryMilestone] = load([ThoughtDiaryMilestone].self, from: revisionURL.appendingPathComponent("milestones.json")),
              let dayProjection: ThoughtDiaryProjectionArtifact = load(ThoughtDiaryProjectionArtifact.self, from: revisionURL.appendingPathComponent("projection_day.json")),
              let weekProjection: ThoughtDiaryProjectionArtifact = load(ThoughtDiaryProjectionArtifact.self, from: revisionURL.appendingPathComponent("projection_week.json")),
              let monthProjection: ThoughtDiaryProjectionArtifact = load(ThoughtDiaryProjectionArtifact.self, from: revisionURL.appendingPathComponent("projection_month.json")),
              let snapshot: ThoughtDiaryIndexSnapshot = load(ThoughtDiaryIndexSnapshot.self, from: revisionURL.appendingPathComponent("index.json")),
              snapshot.schemaVersion == ThoughtDiaryIndexSnapshot.currentSchemaVersion else {
            return nil
        }

        let dayProjectionCache = load(ThoughtDiaryProjectionCacheArtifact.self, from: revisionURL.appendingPathComponent("projection_day_cache.json"))
            ?? projectionCache(from: dayProjection)
        let weekProjectionCache = load(ThoughtDiaryProjectionCacheArtifact.self, from: revisionURL.appendingPathComponent("projection_week_cache.json"))
            ?? projectionCache(from: weekProjection)
        let monthProjectionCache = load(ThoughtDiaryProjectionCacheArtifact.self, from: revisionURL.appendingPathComponent("projection_month_cache.json"))
            ?? projectionCache(from: monthProjection)

        return ThoughtDiaryPublishedArtifacts(
            manifest: manifest,
            pipelineState: pipelineState,
            ingestedSources: ingestedSources,
            canonicalRecords: canonicalRecords,
            insights: insights,
            clusters: clusters,
            milestones: milestones,
            dayProjection: dayProjection,
            weekProjection: weekProjection,
            monthProjection: monthProjection,
            dayProjectionCache: dayProjectionCache,
            weekProjectionCache: weekProjectionCache,
            monthProjectionCache: monthProjectionCache,
            snapshot: snapshot
        )
    }

    private func projectionCache(from projection: ThoughtDiaryProjectionArtifact) -> ThoughtDiaryProjectionCacheArtifact {
        ThoughtDiaryProjectionCacheArtifact(
            scale: projection.scale,
            projectionVersion: ThoughtDiaryPipelineVersions.current.projectionVersion,
            generatedAt: projection.generatedAt,
            buckets: projection.groups.map { group in
                ThoughtDiaryProjectionBucketCache(
                    scale: projection.scale,
                    bucketKey: group.bucketKey,
                    bucketFingerprint: group.fingerprint,
                    generatedAt: projection.generatedAt,
                    milestoneIDs: group.items.map(\.milestoneID),
                    group: group
                )
            }
        )
    }

    private func loadCurrentManifestLocked() -> ThoughtDiaryPipelineManifest? {
        guard let manifest: ThoughtDiaryPipelineManifest = load(ThoughtDiaryPipelineManifest.self, from: manifestURL),
              manifest.schemaVersion == ThoughtDiaryPipelineManifest.currentSchemaVersion else {
            return nil
        }
        return manifest
    }

    private func revisionDirectoryURL(for revisionID: String) -> URL {
        revisionsDirectory.appendingPathComponent(revisionID, isDirectory: true)
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(T.self, from: data)
    }

    private func save<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try data.write(to: url, options: .atomic)
    }
}
