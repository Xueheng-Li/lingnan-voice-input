import CryptoKit
import Foundation

final class ThoughtDiaryService {
    static let shared = ThoughtDiaryService()

    private let meetingStorage: MeetingStorage
    private let voiceMemoStorage: VoiceMemoStorage
    private let storage: ThoughtDiaryStorage
    private let semanticProvider: ThoughtDiarySemanticProvider

    init(
        meetingStorage: MeetingStorage = .shared,
        voiceMemoStorage: VoiceMemoStorage = .shared,
        storage: ThoughtDiaryStorage = .shared,
        semanticProvider: ThoughtDiarySemanticProvider = ThoughtDiaryFallbackSemanticProvider()
    ) {
        self.meetingStorage = meetingStorage
        self.voiceMemoStorage = voiceMemoStorage
        self.storage = storage
        self.semanticProvider = semanticProvider
    }

    func loadSnapshot() -> ThoughtDiaryIndexSnapshot? {
        storage.loadSnapshot()
    }

    func loadOrRefreshSnapshot() throws -> ThoughtDiaryIndexSnapshot {
        if let snapshot = storage.loadSnapshot() {
            return snapshot
        }
        return try refreshSnapshot()
    }

    func refreshSnapshot() throws -> ThoughtDiaryIndexSnapshot {
        let result = try runPipeline(forceFull: shouldForceFullRebuild())
        try publish(result)
        return result.snapshot
    }

    func currentPublishedRevisionID() -> String? {
        if let override = ProcessInfo.processInfo.environment["UITestThoughtDiaryCurrentPublishedRevisionID"],
           !override.isEmpty {
            return override
        }
        return storage.currentRevisionID()
    }

    func hasPublishedProjectionArtifacts() -> Bool {
        storage.hasCompletePublishedRevision()
    }

    func silentRefreshSnapshot(currentRevisionID: String?) throws -> ThoughtDiaryIndexSnapshot? {
        if shouldForceFullRebuild() {
            return try refreshSnapshot()
        }

        guard let published = storage.loadPublishedArtifacts() else {
            return try refreshSnapshot()
        }

        let activeRevisionID = published.manifest.currentRevisionID
        if currentRevisionID != activeRevisionID {
            return published.snapshot
        }

        let currentIngested = collectIngestedSourceEnvelopes()
        let delta = buildSourceDelta(previous: published.ingestedSources, current: currentIngested)
        if delta.hasChanges {
            return try refreshSnapshot()
        }

        let refreshedSources = published.snapshot.sources.map { source in
            ThoughtDiarySourceRecord(
                id: source.id,
                stableKey: source.stableKey,
                sourceType: source.sourceType,
                sourceRecordID: source.sourceRecordID,
                createdAt: source.createdAt,
                title: source.title,
                summary: source.summary,
                canonicalText: source.canonicalText,
                contentHash: source.contentHash,
                sourceVersion: source.sourceVersion,
                tags: source.tags,
                topicKey: source.topicKey,
                keywords: source.keywords,
                jump: source.jump,
                availability: availability(for: source.jump)
            )
        }

        let availabilityChanged = zip(
            published.snapshot.sources.sorted(by: Self.sourceSort),
            refreshedSources.sorted(by: Self.sourceSort)
        ).contains { existing, refreshed in
            existing.id == refreshed.id && existing.availability != refreshed.availability
        }

        if availabilityChanged {
            return try refreshSourceExistence()
        }

        return nil
    }

    func rebuildSnapshot() throws -> ThoughtDiaryIndexSnapshot {
        let result = try runPipeline(forceFull: true)
        try publish(result)
        return result.snapshot
    }

    func refreshSourceExistence() throws -> ThoughtDiaryIndexSnapshot? {
        guard let published = storage.loadPublishedArtifacts() else {
            return nil
        }

        let refreshedSources = published.snapshot.sources.map { source in
            ThoughtDiarySourceRecord(
                id: source.id,
                stableKey: source.stableKey,
                sourceType: source.sourceType,
                sourceRecordID: source.sourceRecordID,
                createdAt: source.createdAt,
                title: source.title,
                summary: source.summary,
                canonicalText: source.canonicalText,
                contentHash: source.contentHash,
                sourceVersion: source.sourceVersion,
                tags: source.tags,
                topicKey: source.topicKey,
                keywords: source.keywords,
                jump: source.jump,
                availability: availability(for: source.jump)
            )
        }

        let refreshedSnapshot = ThoughtDiaryIndexSnapshot(
            schemaVersion: ThoughtDiaryIndexSnapshot.currentSchemaVersion,
            generatedAt: Date(),
            sources: refreshedSources.sorted(by: Self.sourceSort),
            insights: published.insights,
            milestones: published.milestones,
            threads: published.snapshot.threads
        )

        let now = Date()
        let manifest = ThoughtDiaryPipelineManifest(
            schemaVersion: ThoughtDiaryPipelineManifest.currentSchemaVersion,
            pipelineVersions: published.manifest.pipelineVersions,
            currentRevisionID: revisionID(for: now),
            lastPublishedAt: now,
            lastFullRebuildAt: published.manifest.lastFullRebuildAt,
            lastIncrementalRunAt: published.manifest.lastIncrementalRunAt
        )
        let pipelineState = cleanPublishedState(
            previous: published.pipelineState,
            dirtySourceKeys: published.pipelineState.dirtySourceKeys,
            dirtyCanonicalKeys: published.pipelineState.dirtyCanonicalKeys,
            dirtyInsightKeys: published.pipelineState.dirtyInsightKeys,
            affectedThreadKeys: published.pipelineState.affectedThreadKeys,
            dirtyClusterKeys: published.pipelineState.dirtyClusterKeys,
            dirtyMilestoneKeys: published.pipelineState.dirtyMilestoneKeys,
            dirtyProjectionBuckets: published.pipelineState.dirtyProjectionBuckets,
            revisionID: manifest.currentRevisionID,
            timestamp: now
        )

        try storage.publishRevision(
            ThoughtDiaryPublishedArtifacts(
                manifest: manifest,
                pipelineState: pipelineState,
                ingestedSources: published.ingestedSources,
                canonicalRecords: published.canonicalRecords,
                insights: published.insights,
                clusters: published.clusters,
                milestones: published.milestones,
                dayProjection: published.dayProjection,
                weekProjection: published.weekProjection,
                monthProjection: published.monthProjection,
                dayProjectionCache: published.dayProjectionCache,
                weekProjectionCache: published.weekProjectionCache,
                monthProjectionCache: published.monthProjectionCache,
                snapshot: refreshedSnapshot
            )
        )

        return refreshedSnapshot
    }

    func sourceExists(for jump: ThoughtDiarySourceJumpMetadata) -> Bool {
        switch jump.destination {
        case .meetingDetail:
            return meetingStorage.loadMeeting(id: jump.sourceRecordID) != nil
        case .voiceMemoDetail:
            return voiceMemoStorage.loadMemo(id: jump.sourceRecordID) != nil
        }
    }

    func projection(
        for scale: ThoughtDiaryTimelineScale,
        snapshot: ThoughtDiaryIndexSnapshot? = nil
    ) -> ThoughtDiaryProjectionArtifact {
        if let snapshot {
            return runtimeProjection(for: scale, snapshot: snapshot)
        }

        if let published = storage.loadPublishedArtifacts() {
            switch scale {
            case .day:
                return published.dayProjection
            case .week:
                return published.weekProjection
            case .month:
                return published.monthProjection
            }
        }

        return ThoughtDiaryProjectionArtifact(
            scale: scale,
            generatedAt: Date(),
            fingerprint: "empty-\(scale.rawValue)",
            reason: "no-published-projection",
            metadata: [:],
            groups: [],
            milestoneIDs: []
        )
    }

    func projectedMilestones(
        for scale: ThoughtDiaryTimelineScale,
        snapshot: ThoughtDiaryIndexSnapshot? = nil
    ) -> [ThoughtDiaryMilestone] {
        let projection = projection(for: scale, snapshot: snapshot)
        let snapshot = snapshot ?? storage.loadSnapshot()
        let milestoneIndex = Dictionary(uniqueKeysWithValues: (snapshot?.milestones ?? []).map { ($0.id, $0) })
        return projection.milestoneIDs.compactMap { milestoneIndex[$0] }
    }

    func milestone(id: UUID, snapshot: ThoughtDiaryIndexSnapshot? = nil) -> ThoughtDiaryMilestone? {
        let snapshot = snapshot ?? storage.loadSnapshot()
        return snapshot?.milestones.first { $0.id == id }
    }

    func thread(id: UUID, snapshot: ThoughtDiaryIndexSnapshot? = nil) -> ThoughtDiaryThread? {
        let snapshot = snapshot ?? storage.loadSnapshot()
        return snapshot?.threads.first { $0.id == id }
    }

    func sources(forMilestoneID milestoneID: UUID, snapshot: ThoughtDiaryIndexSnapshot? = nil) -> [ThoughtDiarySourceRecord] {
        let snapshot = snapshot ?? storage.loadSnapshot()
        guard let snapshot,
              let milestone = snapshot.milestones.first(where: { $0.id == milestoneID }) else {
            return []
        }

        return snapshot.sources
            .filter { milestone.sourceIDs.contains($0.id) }
            .sorted(by: Self.sourceSort)
    }

    private func shouldForceFullRebuild() -> Bool {
        guard let manifest = storage.loadManifest() else {
            return true
        }
        return manifest.schemaVersion != ThoughtDiaryPipelineManifest.currentSchemaVersion
            || manifest.pipelineVersions != ThoughtDiaryPipelineVersions.current
            || !storage.hasCompletePublishedRevision()
    }

    private func runPipeline(forceFull: Bool) throws -> PipelineRunResult {
        let published = storage.loadPublishedArtifacts()
        let existingSnapshot = published?.snapshot
        let existingManifest = published?.manifest
        let existingState = published?.pipelineState
        let previousIngested = published?.ingestedSources ?? []
        let previousCanonical = published?.canonicalRecords ?? []
        let previousInsights = published?.insights ?? []
        let previousClusters = published?.clusters ?? []
        let previousMilestones = published?.milestones ?? []
        let effectiveForceFull = forceFull || published == nil

        let currentIngested = collectIngestedSourceEnvelopes()
        let delta = effectiveForceFull
            ? SourceDelta.full(currentIngested)
            : buildSourceDelta(previous: previousIngested, current: currentIngested)
        let dirtyCanonicalKeys = delta.dirtySourceKeys
        let currentCanonical = mergeCanonicalRecords(
            previous: previousCanonical,
            currentEnvelopes: currentIngested,
            dirtySourceKeys: dirtyCanonicalKeys,
            deletedSourceKeys: delta.deletedSourceKeys,
            forceFull: effectiveForceFull
        )

        let previousCanonicalByKey = Dictionary(uniqueKeysWithValues: previousCanonical.map { ($0.sourceStableKey, $0) })
        let currentCanonicalByKey = Dictionary(uniqueKeysWithValues: currentCanonical.map { ($0.sourceStableKey, $0) })
        let affectedThreadKeys = effectiveForceFull
            ? Set(currentCanonical.map(\.topicKey))
            : affectedThreadKeysForDelta(
                delta: delta,
                previousCanonical: previousCanonicalByKey,
                currentCanonical: currentCanonicalByKey
            )

        let previousSourceIDs = previousSourceIDMap(from: existingSnapshot)
        let sourceRecords = buildSourceRecords(
            from: currentCanonical,
            previousSourceIDs: previousSourceIDs
        )

        let previousInsightIDs = previousInsightIDMap(from: existingSnapshot)
        let previousClusterIDs = previousClusterIDMap(from: previousClusters)
        let previousMilestoneIDs = previousMilestoneIDMap(from: existingSnapshot)
        let previousThreadIDs = previousThreadIDMap(from: existingSnapshot)
        let threadIDs = makeThreadIDMap(from: sourceRecords, previousThreadIDs: previousThreadIDs)

        let insights = buildInsightsLayer(
            sourceRecords: sourceRecords,
            previousInsights: previousInsights,
            previousInsightIDs: previousInsightIDs,
            threadIDs: threadIDs,
            affectedThreadKeys: affectedThreadKeys,
            forceFull: effectiveForceFull
        )

        let clusters = buildClustersLayer(
            insights: insights,
            previousClusters: previousClusters,
            previousClusterIDs: previousClusterIDs,
            affectedThreadKeys: affectedThreadKeys,
            forceFull: effectiveForceFull
        )

        let milestones = buildMilestonesLayer(
            clusters: clusters,
            insights: insights,
            sources: sourceRecords,
            previousMilestones: previousMilestones,
            previousMilestoneIDs: previousMilestoneIDs,
            affectedThreadKeys: affectedThreadKeys,
            forceFull: effectiveForceFull
        )

        let threads = buildThreads(
            sources: sourceRecords,
            milestones: milestones,
            previousThreadIDs: previousThreadIDs
        )

        let snapshot = ThoughtDiaryIndexSnapshot(
            schemaVersion: ThoughtDiaryIndexSnapshot.currentSchemaVersion,
            generatedAt: Date(),
            sources: sourceRecords.sorted(by: Self.sourceSort),
            insights: insights.sorted(by: Self.insightSort),
            milestones: milestones.sorted(by: Self.milestoneSort),
            threads: threads.sorted(by: Self.threadSort)
        )

        let previousProjectionIndex = previousProjectionArtifacts(from: published)
        let previousProjectionCacheIndex = previousProjectionCaches(from: published)
        let dayProjection = buildProjectionArtifact(
            for: .day,
            milestones: milestones,
            previous: previousProjectionIndex[.day],
            previousCache: previousProjectionCacheIndex[.day],
            forceFull: effectiveForceFull
        )
        let weekProjection = buildProjectionArtifact(
            for: .week,
            milestones: milestones,
            previous: previousProjectionIndex[.week],
            previousCache: previousProjectionCacheIndex[.week],
            forceFull: effectiveForceFull
        )
        let monthProjection = buildProjectionArtifact(
            for: .month,
            milestones: milestones,
            previous: previousProjectionIndex[.month],
            previousCache: previousProjectionCacheIndex[.month],
            forceFull: effectiveForceFull
        )
        let dirtyProjectionBuckets = Array(
            Set(dayProjection.dirtyBucketKeys + weekProjection.dirtyBucketKeys + monthProjection.dirtyBucketKeys)
        ).sorted()

        let now = Date()
        let manifest = ThoughtDiaryPipelineManifest(
            schemaVersion: ThoughtDiaryPipelineManifest.currentSchemaVersion,
            pipelineVersions: ThoughtDiaryPipelineVersions.current,
            currentRevisionID: revisionID(for: now),
            lastPublishedAt: now,
            lastFullRebuildAt: effectiveForceFull ? now : existingManifest?.lastFullRebuildAt,
            lastIncrementalRunAt: effectiveForceFull ? existingManifest?.lastIncrementalRunAt : now
        )
        let state = cleanPublishedState(
            previous: existingState,
            dirtySourceKeys: delta.dirtySourceKeys.sorted(),
            dirtyCanonicalKeys: Array(Set(dirtyCanonicalKeys)).sorted(),
            dirtyInsightKeys: dirtyInsightKeys(
                previous: previousInsights,
                current: insights,
                affectedThreadKeys: affectedThreadKeys,
                forceFull: effectiveForceFull
            ),
            affectedThreadKeys: affectedThreadKeys.sorted(),
            dirtyClusterKeys: dirtyClusterKeys(
                previous: previousClusters,
                current: clusters,
                affectedThreadKeys: affectedThreadKeys,
                forceFull: effectiveForceFull
            ),
            dirtyMilestoneKeys: dirtyMilestoneKeys(
                previous: previousMilestones,
                current: milestones,
                affectedThreadKeys: affectedThreadKeys,
                forceFull: effectiveForceFull
            ),
            dirtyProjectionBuckets: dirtyProjectionBuckets,
            revisionID: manifest.currentRevisionID,
            timestamp: now,
            latestFullRebuildAt: effectiveForceFull ? now : existingState?.latestFullRebuildAt,
            latestIncrementalRunAt: effectiveForceFull ? existingState?.latestIncrementalRunAt : now
        )

        return PipelineRunResult(
            manifest: manifest,
            state: state,
            ingestedSources: currentIngested.sorted(by: Self.ingestedSourceSort),
            canonicalRecords: currentCanonical.sorted(by: Self.canonicalRecordSort),
            insights: insights.sorted(by: Self.insightSort),
            clusters: clusters.sorted(by: Self.clusterSort),
            milestones: milestones.sorted(by: Self.milestoneSort),
            dayProjection: dayProjection.artifact,
            weekProjection: weekProjection.artifact,
            monthProjection: monthProjection.artifact,
            dayProjectionCache: dayProjection.cache,
            weekProjectionCache: weekProjection.cache,
            monthProjectionCache: monthProjection.cache,
            snapshot: snapshot
        )
    }

    private func publish(_ result: PipelineRunResult) throws {
        try storage.publishRevision(
            ThoughtDiaryPublishedArtifacts(
                manifest: result.manifest,
                pipelineState: result.state,
                ingestedSources: result.ingestedSources,
                canonicalRecords: result.canonicalRecords,
                insights: result.insights,
                clusters: result.clusters,
                milestones: result.milestones,
                dayProjection: result.dayProjection,
                weekProjection: result.weekProjection,
                monthProjection: result.monthProjection,
                dayProjectionCache: result.dayProjectionCache,
                weekProjectionCache: result.weekProjectionCache,
                monthProjectionCache: result.monthProjectionCache,
                snapshot: result.snapshot
            )
        )
    }

    private func collectIngestedSourceEnvelopes() -> [IngestedSourceEnvelope] {
        let meetings = meetingStorage.loadAllMeetings().map(makeMeetingEnvelope)
        let memos = voiceMemoStorage.loadAllMemos().map(makeVoiceMemoEnvelope)
        return meetings + memos
    }

    private func buildSourceDelta(
        previous: [IngestedSourceEnvelope],
        current: [IngestedSourceEnvelope]
    ) -> SourceDelta {
        let previousByKey = Dictionary(uniqueKeysWithValues: previous.map { ($0.sourceStableKey, $0) })
        let currentByKey = Dictionary(uniqueKeysWithValues: current.map { ($0.sourceStableKey, $0) })

        var inserted = Set<String>()
        var updated = Set<String>()
        var deleted = Set<String>()

        for (key, envelope) in currentByKey {
            guard let previousEnvelope = previousByKey[key] else {
                inserted.insert(key)
                continue
            }

            if previousEnvelope.rawFingerprint != envelope.rawFingerprint
                || previousEnvelope.sourceVersion != envelope.sourceVersion {
                updated.insert(key)
            }
        }

        for key in previousByKey.keys where currentByKey[key] == nil {
            deleted.insert(key)
        }

        return SourceDelta(insertedSourceKeys: inserted, updatedSourceKeys: updated, deletedSourceKeys: deleted)
    }

    private func mergeCanonicalRecords(
        previous: [CanonicalThoughtSourceRecord],
        currentEnvelopes: [IngestedSourceEnvelope],
        dirtySourceKeys: Set<String>,
        deletedSourceKeys: Set<String>,
        forceFull: Bool
    ) -> [CanonicalThoughtSourceRecord] {
        let currentByKey = Dictionary(uniqueKeysWithValues: currentEnvelopes.map { ($0.sourceStableKey, $0) })
        let previousByKey = Dictionary(uniqueKeysWithValues: previous.map { ($0.sourceStableKey, $0) })
        var merged: [String: CanonicalThoughtSourceRecord] = [:]

        for (key, envelope) in currentByKey {
            if !forceFull,
               !dirtySourceKeys.contains(key),
               let existing = previousByKey[key],
               existing.canonicalVersion == ThoughtDiaryPipelineVersions.current.canonicalVersion,
               existing.sourceFingerprint == envelope.rawFingerprint {
                merged[key] = existing
            } else {
                merged[key] = canonicalRecord(from: envelope, previous: previousByKey[key])
            }
        }

        for key in deletedSourceKeys {
            merged.removeValue(forKey: key)
        }

        return Array(merged.values)
    }

    private func affectedThreadKeysForDelta(
        delta: SourceDelta,
        previousCanonical: [String: CanonicalThoughtSourceRecord],
        currentCanonical: [String: CanonicalThoughtSourceRecord]
    ) -> Set<String> {
        var affected = Set<String>()

        for key in delta.insertedSourceKeys.union(delta.updatedSourceKeys) {
            if let previous = previousCanonical[key] {
                affected.insert(previous.topicKey)
            }
            if let current = currentCanonical[key] {
                affected.insert(current.topicKey)
            }
        }

        for key in delta.deletedSourceKeys {
            if let previous = previousCanonical[key] {
                affected.insert(previous.topicKey)
            }
        }

        return affected
    }

    private func buildSourceRecords(
        from canonicalRecords: [CanonicalThoughtSourceRecord],
        previousSourceIDs: [String: UUID]
    ) -> [ThoughtDiarySourceRecord] {
        canonicalRecords.map { canonical in
            let stableKey = canonical.sourceStableKey
            let jump = ThoughtDiarySourceJumpMetadata(
                destination: canonical.sourceType == .meeting ? .meetingDetail : .voiceMemoDetail,
                sourceType: canonical.sourceType,
                sourceRecordID: canonical.sourceRecordID,
                sourceStableKey: stableKey,
                sourceTitle: canonical.canonicalTitle
            )

            return ThoughtDiarySourceRecord(
                id: previousSourceIDs[stableKey] ?? canonical.id,
                stableKey: stableKey,
                sourceType: canonical.sourceType,
                sourceRecordID: canonical.sourceRecordID,
                createdAt: canonical.createdAt,
                title: canonical.canonicalTitle,
                summary: canonical.canonicalSummary,
                canonicalText: canonical.canonicalText,
                contentHash: canonical.canonicalFingerprint,
                sourceVersion: canonical.sourceVersion,
                tags: canonical.tags,
                topicKey: canonical.topicKey,
                keywords: canonical.keywords,
                jump: jump,
                availability: availability(for: jump)
            )
        }
    }

    private func buildInsightsLayer(
        sourceRecords: [ThoughtDiarySourceRecord],
        previousInsights: [ThoughtDiaryInsight],
        previousInsightIDs: [String: UUID],
        threadIDs: [String: UUID],
        affectedThreadKeys: Set<String>,
        forceFull: Bool
    ) -> [ThoughtDiaryInsight] {
        let rebuilt = buildInsights(
            from: forceFull ? sourceRecords : sourceRecords.filter { affectedThreadKeys.contains($0.topicKey) },
            previousInsightIDs: previousInsightIDs,
            threadIDs: threadIDs
        )
        guard !forceFull else { return rebuilt }
        return previousInsights.filter { !affectedThreadKeys.contains($0.threadStableKey) } + rebuilt
    }

    private func buildClustersLayer(
        insights: [ThoughtDiaryInsight],
        previousClusters: [ThoughtDiaryClusterArtifact],
        previousClusterIDs: [String: UUID],
        affectedThreadKeys: Set<String>,
        forceFull: Bool
    ) -> [ThoughtDiaryClusterArtifact] {
        let rebuilt = buildClusters(
            from: forceFull ? insights : insights.filter { affectedThreadKeys.contains($0.threadStableKey) },
            previousClusterIDs: previousClusterIDs
        )
        guard !forceFull else { return rebuilt }
        return previousClusters.filter { !affectedThreadKeys.contains($0.threadStableKey) } + rebuilt
    }

    private func buildMilestonesLayer(
        clusters: [ThoughtDiaryClusterArtifact],
        insights: [ThoughtDiaryInsight],
        sources: [ThoughtDiarySourceRecord],
        previousMilestones: [ThoughtDiaryMilestone],
        previousMilestoneIDs: [String: UUID],
        affectedThreadKeys: Set<String>,
        forceFull: Bool
    ) -> [ThoughtDiaryMilestone] {
        let rebuilt = buildMilestones(
            from: forceFull ? clusters : clusters.filter { affectedThreadKeys.contains($0.threadStableKey) },
            insights: insights,
            sources: sources,
            previousMilestoneIDs: previousMilestoneIDs
        )
        guard !forceFull else { return rebuilt }
        return previousMilestones.filter { !affectedThreadKeys.contains($0.threadStableKey) } + rebuilt
    }

    private func buildInsights(
        from sources: [ThoughtDiarySourceRecord],
        previousInsightIDs: [String: UUID],
        threadIDs: [String: UUID]
    ) -> [ThoughtDiaryInsight] {
        sources.map { source in
            let kind = inferInsightKind(for: source)
            let stableKey = "\(source.stableKey)#insight"
            return ThoughtDiaryInsight(
                id: previousInsightIDs[stableKey] ?? UUID(),
                stableKey: stableKey,
                threadID: threadIDs[source.topicKey] ?? UUID(),
                threadStableKey: source.topicKey,
                sourceIDs: [source.id],
                sourceStableKeys: [source.stableKey],
                occurredAt: source.createdAt,
                kind: kind,
                importanceScore: importanceScore(for: source, kind: kind),
                confidence: 0.72,
                title: source.title,
                summary: source.summary,
                evidenceText: source.canonicalText,
                fingerprint: sha256([source.stableKey, source.contentHash, kind.rawValue].joined(separator: "::")),
                reason: "derived-from-canonical-source",
                metadata: [
                    "kind": kind.rawValue,
                    "sourceStableKey": source.stableKey,
                    "sourceFingerprint": source.contentHash
                ],
                jump: source.jump,
                availability: source.availability,
                outcome: inferredOutcome(for: source, kind: kind),
                nextStep: inferredNextStep(for: source, kind: kind)
            )
        }
    }

    private func buildClusters(
        from insights: [ThoughtDiaryInsight],
        previousClusterIDs: [String: UUID]
    ) -> [ThoughtDiaryClusterArtifact] {
        let embeddingIndex = semanticEmbeddingIndex(for: insights)
        let grouped = Dictionary(grouping: insights) { insight in
            "\(insight.threadStableKey)#\(dayBucketKey(for: insight.occurredAt))#\(insight.kind.rawValue)"
        }

        return grouped.map { stableKey, groupedInsights in
            let sorted = groupedInsights.sorted(by: Self.insightSort)
            let first = sorted.first!
            let sourceIDs = Array(Set(sorted.flatMap(\.sourceIDs)))
            let sourceStableKeys = Array(Set(sorted.flatMap(\.sourceStableKeys))).sorted()
            return ThoughtDiaryClusterArtifact(
                id: previousClusterIDs[stableKey] ?? UUID(),
                stableKey: stableKey,
                threadID: first.threadID,
                threadStableKey: first.threadStableKey,
                insightIDs: sorted.map(\.id),
                insightStableKeys: sorted.map(\.stableKey),
                sourceIDs: sourceIDs,
                sourceStableKeys: sourceStableKeys,
                anchorDate: sorted.first?.occurredAt ?? Date(),
                dayBucketKey: dayBucketKey(for: first.occurredAt),
                clusterFingerprint: sha256(sorted.map(\.stableKey).joined(separator: "|")),
                clusteringVersion: ThoughtDiaryPipelineVersions.current.clusteringVersion,
                dominantKind: first.kind,
                importanceScore: sorted.map(\.importanceScore).max() ?? 0,
                reason: "same-day-insight-cluster",
                metadata: [
                    "threadStableKey": first.threadStableKey,
                    "dayBucketKey": dayBucketKey(for: first.occurredAt),
                    "insightCount": "\(sorted.count)",
                    "dominantKind": first.kind.rawValue,
                    "semanticLead": semanticLeadStableKey(in: sorted, embeddingIndex: embeddingIndex) ?? first.stableKey
                ]
            )
        }
    }

    private func buildMilestones(
        from clusters: [ThoughtDiaryClusterArtifact],
        insights: [ThoughtDiaryInsight],
        sources: [ThoughtDiarySourceRecord],
        previousMilestoneIDs: [String: UUID]
    ) -> [ThoughtDiaryMilestone] {
        let insightIndex = Dictionary(uniqueKeysWithValues: insights.map { ($0.id, $0) })
        let sourceIndex = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })

        return clusters.map { cluster in
            let relatedInsights = cluster.insightIDs.compactMap { insightIndex[$0] }.sorted(by: Self.insightSort)
            let leadInsight = rerankedLeadInsight(in: relatedInsights, cluster: cluster) ?? relatedInsights.first!
            let relatedSources = cluster.sourceIDs.compactMap { sourceIndex[$0] }
            return ThoughtDiaryMilestone(
                id: previousMilestoneIDs[cluster.stableKey] ?? UUID(),
                stableKey: cluster.stableKey,
                threadID: cluster.threadID,
                threadStableKey: cluster.threadStableKey,
                insightIDs: cluster.insightIDs,
                sourceIDs: cluster.sourceIDs,
                sourceStableKeys: cluster.sourceStableKeys,
                anchorDate: cluster.anchorDate,
                displayTitle: leadInsight.title,
                subtitle: milestoneSubtitle(for: leadInsight),
                kind: cluster.dominantKind,
                importanceScore: leadInsight.importanceScore,
                confidence: leadInsight.confidence,
                detailSummary: leadInsight.summary,
                narrative: milestoneNarrative(from: relatedInsights, sources: relatedSources),
                fingerprint: sha256(
                    [
                        cluster.clusterFingerprint,
                        leadInsight.fingerprint,
                        relatedSources.map(\.contentHash).joined(separator: "|")
                    ].joined(separator: "::")
                ),
                reason: "cluster-promoted-to-milestone",
                metadata: [
                    "clusterStableKey": cluster.stableKey,
                    "leadInsightStableKey": leadInsight.stableKey,
                    "sourceCount": "\(relatedSources.count)",
                    "semanticLeadStableKey": leadInsight.stableKey
                ],
                outcome: leadInsight.outcome,
                nextStep: leadInsight.nextStep,
                sourceTypes: Array(Set(relatedSources.map(\.sourceType))).sorted { $0.rawValue < $1.rawValue },
                sourceCount: relatedSources.count
            )
        }
    }

    private func buildThreads(
        sources: [ThoughtDiarySourceRecord],
        milestones: [ThoughtDiaryMilestone],
        previousThreadIDs: [String: UUID]
    ) -> [ThoughtDiaryThread] {
        let groupedSources = Dictionary(grouping: sources, by: \.topicKey)
        let groupedMilestones = Dictionary(grouping: milestones, by: \.threadStableKey)

        return groupedMilestones.compactMap { stableKey, threadMilestones in
            let sortedMilestones = threadMilestones.sorted(by: Self.milestoneSort)
            guard let newest = sortedMilestones.first, let oldest = sortedMilestones.last else { return nil }
            let sourceGroup = groupedSources[stableKey] ?? []
            return ThoughtDiaryThread(
                id: previousThreadIDs[stableKey] ?? newest.threadID,
                stableKey: stableKey,
                title: newest.displayTitle,
                summary: newest.detailSummary,
                createdAt: oldest.anchorDate,
                updatedAt: newest.anchorDate,
                milestoneIDs: sortedMilestones.map(\.id),
                latestConclusion: newest.outcome,
                nextStep: newest.nextStep,
                sourceTypes: Array(Set(sourceGroup.map(\.sourceType))).sorted { $0.rawValue < $1.rawValue },
                keywords: uniqueKeywords(from: sourceGroup.flatMap(\.keywords)),
                sourceCount: sourceGroup.count
            )
        }
    }

    private func buildProjectionArtifact(
        for scale: ThoughtDiaryTimelineScale,
        milestones: [ThoughtDiaryMilestone],
        previous: ThoughtDiaryProjectionArtifact?,
        previousCache: ThoughtDiaryProjectionCacheArtifact?,
        forceFull: Bool
    ) -> ProjectionBuildResult {
        let selected = projectedMilestonesForScale(scale, milestones: milestones)
        let grouped = Dictionary(grouping: selected) { milestone in
            dayBucketKey(for: milestone.anchorDate)
        }
        let freshBuckets = grouped.mapValues { bucketMilestones in
            projectionBucketCache(for: scale, milestones: bucketMilestones.sorted(by: Self.milestoneSort))
        }
        let previousBucketsFromCache = Dictionary(
            uniqueKeysWithValues: (previousCache?.buckets ?? [])
                .filter { $0.scale == scale }
                .map { ($0.bucketKey, $0) }
        )
        let previousBucketsFromProjection = Dictionary(uniqueKeysWithValues: (previous?.groups ?? []).map {
            ($0.bucketKey, ThoughtDiaryProjectionBucketCache(
                scale: scale,
                bucketKey: $0.bucketKey,
                bucketFingerprint: $0.fingerprint,
                generatedAt: previous?.generatedAt ?? Date(),
                milestoneIDs: $0.items.map(\.milestoneID),
                group: $0
            ))
        })
        let previousBuckets = previousBucketsFromCache.isEmpty ? previousBucketsFromProjection : previousBucketsFromCache
        let dirtyBucketKeys = dirtyProjectionBucketKeys(
            previous: previousBuckets,
            current: freshBuckets,
            forceFull: forceFull
        )
        let bucketKeys = Set(previousBuckets.keys).union(freshBuckets.keys)
        let mergedBuckets = bucketKeys.compactMap { bucketKey -> ThoughtDiaryProjectionBucketCache? in
            if dirtyBucketKeys.contains(bucketKey) {
                return freshBuckets[bucketKey]
            }
            return previousBuckets[bucketKey] ?? freshBuckets[bucketKey]
        }
        .sorted { $0.group.anchorDate > $1.group.anchorDate }
        let groups = mergedBuckets.map(\.group)

        return ProjectionBuildResult(
            artifact: ThoughtDiaryProjectionArtifact(
                scale: scale,
                generatedAt: Date(),
                fingerprint: sha256(
                    [
                        scale.rawValue,
                        groups.map(\.fingerprint).joined(separator: "|"),
                        groups.map(\.bucketKey).joined(separator: "|")
                    ].joined(separator: "::")
                ),
                reason: "published-projection-cache",
                metadata: [
                    "scale": scale.rawValue,
                    "groupCount": "\(groups.count)",
                    "milestoneCount": "\(selected.count)",
                    "dirtyBucketCount": "\(dirtyBucketKeys.count)"
                ],
                groups: groups,
                milestoneIDs: groups.flatMap { $0.items.map(\.milestoneID) }
            ),
            cache: ThoughtDiaryProjectionCacheArtifact(
                scale: scale,
                projectionVersion: ThoughtDiaryPipelineVersions.current.projectionVersion,
                generatedAt: Date(),
                buckets: mergedBuckets
            ),
            dirtyBucketKeys: dirtyBucketKeys.map { "\(scale.rawValue)#\($0)" }.sorted()
        )
    }

    private func projectedMilestonesForScale(
        _ scale: ThoughtDiaryTimelineScale,
        milestones: [ThoughtDiaryMilestone]
    ) -> [ThoughtDiaryMilestone] {
        let sortedMilestones = milestones.sorted(by: Self.milestoneSort)
        let calendar = Calendar(identifier: .gregorian)
        let usesNormalizedScores = (sortedMilestones.map(\.importanceScore).max() ?? 0) <= 1.2
        let monthThreshold = usesNormalizedScores ? 0.7 : 3.9

        switch scale {
        case .day:
            return sortedMilestones
        case .week:
            let grouped = Dictionary(grouping: sortedMilestones) { milestone in
                calendar.dateInterval(of: .weekOfYear, for: milestone.anchorDate)?.start ?? milestone.anchorDate
            }
            return grouped.values
                .flatMap { $0.sorted(by: Self.milestonePrioritySort).prefix(4) }
                .sorted(by: Self.milestoneSort)
        case .month:
            let grouped = Dictionary(grouping: sortedMilestones) { milestone in
                let comps = calendar.dateComponents([.year, .month], from: milestone.anchorDate)
                return "\(comps.year ?? 0)-\(comps.month ?? 0)"
            }
            return grouped.values.compactMap { monthMilestones in
                monthMilestones
                    .filter { $0.importanceScore >= monthThreshold }
                    .sorted(by: Self.milestonePrioritySort)
                    .first
            }
            .sorted(by: Self.milestoneSort)
        }
    }

    private func runtimeProjection(
        for scale: ThoughtDiaryTimelineScale,
        snapshot: ThoughtDiaryIndexSnapshot
    ) -> ThoughtDiaryProjectionArtifact {
        buildProjectionArtifact(
            for: scale,
            milestones: snapshot.milestones,
            previous: nil,
            previousCache: nil,
            forceFull: true
        ).artifact
    }

    private func cleanPublishedState(
        previous: ThoughtDiaryPipelineState?,
        dirtySourceKeys: [String],
        dirtyCanonicalKeys: [String],
        dirtyInsightKeys: [String],
        affectedThreadKeys: [String],
        dirtyClusterKeys: [String],
        dirtyMilestoneKeys: [String],
        dirtyProjectionBuckets: [String],
        revisionID: String,
        timestamp: Date,
        latestFullRebuildAt: Date? = nil,
        latestIncrementalRunAt: Date? = nil
    ) -> ThoughtDiaryPipelineState {
        return ThoughtDiaryPipelineState(
            schemaVersion: ThoughtDiaryPipelineState.currentSchemaVersion,
            publishedRevisionID: revisionID,
            dirtySourceKeys: dirtySourceKeys,
            dirtyCanonicalKeys: dirtyCanonicalKeys,
            dirtyInsightKeys: dirtyInsightKeys,
            affectedThreadKeys: affectedThreadKeys,
            dirtyClusterKeys: dirtyClusterKeys,
            dirtyMilestoneKeys: dirtyMilestoneKeys,
            dirtyProjectionBuckets: dirtyProjectionBuckets,
            pendingProjectionScales: [],
            latestFullRebuildAt: latestFullRebuildAt ?? previous?.latestFullRebuildAt ?? timestamp,
            latestIncrementalRunAt: latestIncrementalRunAt ?? previous?.latestIncrementalRunAt ?? timestamp
        )
    }

    private func makeMeetingEnvelope(_ meeting: Meeting) -> IngestedSourceEnvelope {
        let stableKey = sourceStableKey(type: .meeting, id: meeting.id)
        let tags = meeting.tags ?? []
        let metadata = [
            "title": nonEmpty(meeting.title) ?? "",
            "overview": nonEmpty(meeting.summary?.overview) ?? "",
            "status": meeting.status.rawValue
        ]
        let rawBody = canonicalMeetingText(meeting, preferredText: preferredMeetingText(meeting))

        return IngestedSourceEnvelope(
            id: UUID(),
            sourceType: .meeting,
            sourceRecordID: meeting.id,
            sourceStableKey: stableKey,
            createdAt: meeting.createdAt,
            updatedAt: nil,
            rawTitle: nonEmpty(meeting.title),
            rawBody: rawBody,
            tags: tags,
            metadata: metadata,
            sourceVersion: 1,
            rawFingerprint: sourceFingerprint(
                title: meeting.title,
                body: rawBody,
                tags: tags,
                sourceType: .meeting,
                sourceRecordID: meeting.id,
                sourceVersion: 1
            )
        )
    }

    private func makeVoiceMemoEnvelope(_ memo: VoiceMemo) -> IngestedSourceEnvelope {
        let stableKey = sourceStableKey(type: .voiceMemo, id: memo.id)
        let tags = memo.tags ?? []
        let rawBody = canonicalVoiceMemoText(memo, preferredText: preferredVoiceMemoText(memo))

        return IngestedSourceEnvelope(
            id: UUID(),
            sourceType: .voiceMemo,
            sourceRecordID: memo.id,
            sourceStableKey: stableKey,
            createdAt: memo.createdAt,
            updatedAt: nil,
            rawTitle: nonEmpty(memo.title),
            rawBody: rawBody,
            tags: tags,
            metadata: ["title": nonEmpty(memo.title) ?? ""],
            sourceVersion: 1,
            rawFingerprint: sourceFingerprint(
                title: memo.title,
                body: rawBody,
                tags: tags,
                sourceType: .voiceMemo,
                sourceRecordID: memo.id,
                sourceVersion: 1
            )
        )
    }

    private func canonicalRecord(
        from envelope: IngestedSourceEnvelope,
        previous: CanonicalThoughtSourceRecord?
    ) -> CanonicalThoughtSourceRecord {
        let title = sourceTitle(
            preferredTitle: envelope.rawTitle,
            fallbackText: envelope.rawBody,
            fallbackLabel: envelope.sourceType.displayName
        )
        let summary = sourceSummary(preferredText: envelope.rawBody, fallbackText: envelope.rawBody)
        let normalizedTags = envelope.tags.compactMap(nonEmpty).map(normalizeForKey).filter { !$0.isEmpty }.sorted()
        let keywords = sourceKeywords(title: title, tags: envelope.tags, canonicalText: envelope.rawBody)
        let topicKey = topicKey(from: title, fallbackText: envelope.rawBody, tags: envelope.tags)
        let fingerprint = sha256([
            title,
            summary,
            envelope.rawBody,
            normalizedTags.joined(separator: "|"),
            topicKey,
            "\(ThoughtDiaryPipelineVersions.current.canonicalVersion)"
        ].joined(separator: "::"))

        return CanonicalThoughtSourceRecord(
            id: previous?.id ?? UUID(),
            sourceStableKey: envelope.sourceStableKey,
            sourceType: envelope.sourceType,
            sourceRecordID: envelope.sourceRecordID,
            createdAt: envelope.createdAt,
            updatedAt: envelope.updatedAt,
            canonicalTitle: title,
            canonicalSummary: summary,
            canonicalText: envelope.rawBody,
            tags: envelope.tags,
            keywords: keywords,
            normalizedTags: normalizedTags,
            topicKey: topicKey,
            canonicalVersion: ThoughtDiaryPipelineVersions.current.canonicalVersion,
            sourceVersion: envelope.sourceVersion,
            sourceFingerprint: envelope.rawFingerprint,
            canonicalFingerprint: fingerprint,
            metadata: envelope.metadata
        )
    }

    private func previousSourceIDMap(from snapshot: ThoughtDiaryIndexSnapshot?) -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: (snapshot?.sources ?? []).map { ($0.stableKey, $0.id) })
    }

    private func previousInsightIDMap(from snapshot: ThoughtDiaryIndexSnapshot?) -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: (snapshot?.insights ?? []).map { ($0.stableKey, $0.id) })
    }

    private func previousMilestoneIDMap(from snapshot: ThoughtDiaryIndexSnapshot?) -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: (snapshot?.milestones ?? []).map { ($0.stableKey, $0.id) })
    }

    private func previousThreadIDMap(from snapshot: ThoughtDiaryIndexSnapshot?) -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: (snapshot?.threads ?? []).map { ($0.stableKey, $0.id) })
    }

    private func makeThreadIDMap(
        from sources: [ThoughtDiarySourceRecord],
        previousThreadIDs: [String: UUID]
    ) -> [String: UUID] {
        var result: [String: UUID] = [:]
        for source in sources.sorted(by: Self.sourceSort) {
            result[source.topicKey] = previousThreadIDs[source.topicKey] ?? result[source.topicKey] ?? UUID()
        }
        return result
    }

    private func previousClusterIDMap(from clusters: [ThoughtDiaryClusterArtifact]) -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: clusters.map { ($0.stableKey, $0.id) })
    }

    private func sourceStableKey(type: ThoughtDiarySourceType, id: UUID) -> String {
        "\(type.rawValue):\(id.uuidString)"
    }

    private func preferredMeetingText(_ meeting: Meeting) -> String {
        let parts = [
            nonEmpty(meeting.summary?.overview),
            nonEmpty(meeting.summary?.decisions.joined(separator: "\n")),
            nonEmpty(meeting.summary?.keyPoints.joined(separator: "\n")),
            nonEmpty(meeting.summary?.actionItems.map(\.description).joined(separator: "\n")),
            nonEmpty(meeting.summary?.followUps.joined(separator: "\n")),
            nonEmpty(meeting.fullTranscript)
        ]
        return firstNonEmpty(from: parts) ?? ""
    }

    private func canonicalMeetingText(_ meeting: Meeting, preferredText: String) -> String {
        [nonEmpty(meeting.title), nonEmpty(preferredText), nonEmpty(meeting.fullTranscript)]
            .compactMap { $0 }
            .joined(separator: "\n\n")
    }

    private func preferredVoiceMemoText(_ memo: VoiceMemo) -> String {
        firstNonEmpty(from: [memo.organizedContent, memo.rawTranscript]) ?? ""
    }

    private func canonicalVoiceMemoText(_ memo: VoiceMemo, preferredText: String) -> String {
        [nonEmpty(memo.title), nonEmpty(preferredText), nonEmpty(memo.rawTranscript)]
            .compactMap { $0 }
            .joined(separator: "\n\n")
    }

    private func sourceTitle(preferredTitle: String?, fallbackText: String, fallbackLabel: String) -> String {
        if let title = nonEmpty(preferredTitle), !isGenericTitle(title) {
            return truncate(title, limit: 26)
        }
        if let headline = firstContentLine(from: fallbackText) {
            return truncate(headline, limit: 26)
        }
        return fallbackLabel
    }

    private func sourceSummary(preferredText: String, fallbackText: String) -> String {
        if let summary = nonEmpty(preferredText) {
            return truncate(summary, limit: 120)
        }
        return truncate(fallbackText, limit: 120)
    }

    private func topicKey(from title: String, fallbackText: String, tags: [String]) -> String {
        let baseText = isGenericTitle(title) ? (firstContentLine(from: fallbackText) ?? fallbackText) : title
        let normalizedBase = normalizeForKey(baseText)
        let normalizedTags = tags.compactMap(nonEmpty).map(normalizeForKey).filter { !$0.isEmpty }.sorted()
        let key = ([String(normalizedBase.prefix(48))] + normalizedTags.prefix(2))
            .filter { !$0.isEmpty }
            .joined(separator: "::")
        return key.isEmpty ? "untitled" : key
    }

    private func sourceKeywords(title: String, tags: [String], canonicalText: String) -> [String] {
        var values = tags.compactMap(nonEmpty)
        if let normalizedTitle = nonEmpty(title), !isGenericTitle(normalizedTitle) {
            values.append(normalizedTitle)
        }
        if let headline = firstContentLine(from: canonicalText) {
            values.append(truncate(headline, limit: 20))
        }
        return uniqueKeywords(from: values)
    }

    private func inferInsightKind(for source: ThoughtDiarySourceRecord) -> ThoughtDiaryInsightKind {
        let text = "\(source.title)\n\(source.summary)\n\(source.canonicalText)".lowercased()
        if matchesAny(text, patterns: ["决定", "确定", "拍板", "定下来"]) { return .decision }
        if matchesAny(text, patterns: ["转向", "调整", "改成", "放弃", "切换"]) { return .turningPoint }
        if matchesAny(text, patterns: ["问题", "风险", "卡住", "困难", "bug"]) { return .problem }
        if matchesAny(text, patterns: ["下一步", "待办", "行动", "计划", "推进"]) { return .nextStep }
        return .insight
    }

    private func importanceScore(for source: ThoughtDiarySourceRecord, kind: ThoughtDiaryInsightKind) -> Double {
        let base: Double
        switch kind {
        case .decision: base = 4.5
        case .turningPoint: base = 4.1
        case .problem: base = 3.8
        case .nextStep: base = 3.4
        case .insight: base = 3.0
        }
        return base + min(Double(source.tags.count) * 0.15, 0.45) + Double(min(source.summary.count, 120)) / 400.0
    }

    private func milestoneSubtitle(for insight: ThoughtDiaryInsight) -> String? {
        switch insight.kind {
        case .decision: return "关键决策"
        case .turningPoint: return "方向转折"
        case .insight: return "重要洞察"
        case .problem: return "关键问题"
        case .nextStep: return "阶段推进"
        }
    }

    private func milestoneNarrative(from insights: [ThoughtDiaryInsight], sources: [ThoughtDiarySourceRecord]) -> [String] {
        var items: [String] = []
        for insight in insights.sorted(by: Self.insightSort) {
            if let summary = nonEmpty(insight.summary) {
                items.append(summary)
            }
            if let outcome = nonEmpty(insight.outcome) {
                items.append(outcome)
            }
            if let nextStep = nonEmpty(insight.nextStep) {
                items.append(nextStep)
            }
        }
        for source in sources where items.count < 4 {
            if let sentence = firstContentLine(from: source.canonicalText) {
                items.append(truncate(sentence, limit: 80))
            }
        }
        return uniqueKeywords(from: items)
    }

    private func inferredOutcome(for source: ThoughtDiarySourceRecord, kind: ThoughtDiaryInsightKind) -> String? {
        switch kind {
        case .decision: return "当前阶段已经形成明确决定：\(source.summary)"
        case .turningPoint: return "这条思想线索在这里发生了明显转向。"
        case .problem: return "当前阶段暴露出需要优先处理的阻塞点。"
        case .nextStep: return "已经收束成可执行的下一步。"
        case .insight: return nil
        }
    }

    private func inferredNextStep(for source: ThoughtDiarySourceRecord, kind: ThoughtDiaryInsightKind) -> String? {
        if matchesAny(source.canonicalText.lowercased(), patterns: ["下一步", "待办", "行动", "继续", "推进"]) {
            return truncate(source.summary, limit: 70)
        }
        switch kind {
        case .decision: return "围绕这个决定继续推进执行细节。"
        case .problem: return "优先验证并解决这个问题。"
        default: return nil
        }
    }

    private func availability(for jump: ThoughtDiarySourceJumpMetadata) -> ThoughtDiarySourceAvailability {
        ThoughtDiarySourceAvailability(state: sourceExists(for: jump) ? .available : .missing, checkedAt: Date())
    }

    private func sourceFingerprint(
        title: String,
        body: String,
        tags: [String],
        sourceType: ThoughtDiarySourceType,
        sourceRecordID: UUID,
        sourceVersion: Int
    ) -> String {
        sha256([sourceType.rawValue, sourceRecordID.uuidString, "\(sourceVersion)", normalizeForKey(title), body, tags.joined(separator: "|")].joined(separator: "::"))
    }

    private func revisionID(for date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date) + "-\(UUID().uuidString.prefix(8))"
    }

    private func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func dayBucketKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func dateLabel(for date: Date, scale: ThoughtDiaryTimelineScale) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        switch scale {
        case .day:
            formatter.dateFormat = "M.d"
            return formatter.string(from: date)
        case .week:
            return "W\(Calendar(identifier: .gregorian).component(.weekOfYear, from: date))"
        case .month:
            formatter.dateFormat = "M月"
            return formatter.string(from: date)
        }
    }

    private func secondaryDateLabel(for date: Date, scale: ThoughtDiaryTimelineScale) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        switch scale {
        case .day:
            formatter.dateFormat = "EEE"
        case .week:
            formatter.dateFormat = "M月d日"
        case .month:
            formatter.dateFormat = "yyyy"
        }
        return formatter.string(from: date)
    }

    private func previousProjectionArtifacts(
        from published: ThoughtDiaryPublishedArtifacts?
    ) -> [ThoughtDiaryTimelineScale: ThoughtDiaryProjectionArtifact] {
        guard let published else { return [:] }
        return [
            .day: published.dayProjection,
            .week: published.weekProjection,
            .month: published.monthProjection
        ]
    }

    private func previousProjectionCaches(
        from published: ThoughtDiaryPublishedArtifacts?
    ) -> [ThoughtDiaryTimelineScale: ThoughtDiaryProjectionCacheArtifact] {
        guard let published else { return [:] }
        return [
            .day: published.dayProjectionCache,
            .week: published.weekProjectionCache,
            .month: published.monthProjectionCache
        ]
    }

    private func semanticEmbeddingIndex(for insights: [ThoughtDiaryInsight]) -> [String: ThoughtDiarySemanticEmbeddingItem] {
        guard semanticProvider.supportsSynchronousHotPath else {
            return [:]
        }
        let request = ThoughtDiarySemanticEmbeddingRequest(
            schemaVersion: 1,
            requestID: UUID().uuidString,
            providerHint: nil,
            purpose: "thought-diary-clustering",
            items: insights.map { insight in
                ThoughtDiarySemanticTextItem(
                    stableKey: insight.stableKey,
                    text: "\(insight.title)\n\(insight.summary)\n\(insight.evidenceText)",
                    metadata: [
                        "kind": insight.kind.rawValue,
                        "threadStableKey": insight.threadStableKey
                    ],
                    textFingerprint: insight.fingerprint
                )
            }
        )
        guard let response = try? semanticProvider.embed(request) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: response.items.map { ($0.stableKey, $0) })
    }

    private func semanticLeadStableKey(
        in insights: [ThoughtDiaryInsight],
        embeddingIndex: [String: ThoughtDiarySemanticEmbeddingItem]
    ) -> String? {
        insights.max { lhs, rhs in
            let lhsScore = semanticLeadScore(for: lhs, embeddingIndex: embeddingIndex)
            let rhsScore = semanticLeadScore(for: rhs, embeddingIndex: embeddingIndex)
            if lhsScore == rhsScore {
                return lhs.importanceScore < rhs.importanceScore
            }
            return lhsScore < rhsScore
        }?.stableKey
    }

    private func semanticLeadScore(
        for insight: ThoughtDiaryInsight,
        embeddingIndex: [String: ThoughtDiarySemanticEmbeddingItem]
    ) -> Double {
        let embeddingBoost = embeddingIndex[insight.stableKey]?.vector.prefix(3).reduce(0, +) ?? 0
        return insight.importanceScore + embeddingBoost * 0.2
    }

    private func rerankedLeadInsight(
        in insights: [ThoughtDiaryInsight],
        cluster: ThoughtDiaryClusterArtifact
    ) -> ThoughtDiaryInsight? {
        guard insights.isEmpty == false else { return nil }
        guard semanticProvider.supportsSynchronousHotPath else {
            return insights.max { lhs, rhs in
                if lhs.importanceScore == rhs.importanceScore {
                    return lhs.occurredAt < rhs.occurredAt
                }
                return lhs.importanceScore < rhs.importanceScore
            }
        }
        let request = ThoughtDiarySemanticRerankRequest(
            schemaVersion: 1,
            requestID: UUID().uuidString,
            query: cluster.metadata["threadStableKey"] ?? cluster.stableKey,
            queryMetadata: [
                "clusterStableKey": cluster.stableKey,
                "dominantKind": cluster.dominantKind.rawValue
            ],
            candidates: insights.map { insight in
                ThoughtDiarySemanticCandidate(
                    stableKey: insight.stableKey,
                    text: "\(insight.title)\n\(insight.summary)\n\(insight.evidenceText)",
                    metadata: [
                        "kind": insight.kind.rawValue,
                        "occurredAt": insight.occurredAt.ISO8601Format()
                    ],
                    scoreHint: insight.importanceScore
                )
            },
            topK: 1
        )
        guard let response = try? semanticProvider.rerank(request),
              let top = response.rankedCandidates.first else {
            return insights.max { lhs, rhs in
                if lhs.importanceScore == rhs.importanceScore {
                    return lhs.occurredAt < rhs.occurredAt
                }
                return lhs.importanceScore < rhs.importanceScore
            }
        }
        return insights.first { $0.stableKey == top.stableKey }
    }

    private func projectionBucketCache(
        for scale: ThoughtDiaryTimelineScale,
        milestones: [ThoughtDiaryMilestone]
    ) -> ThoughtDiaryProjectionBucketCache {
        let anchorDate = milestones.first?.anchorDate ?? Date()
        let bucketKey = dayBucketKey(for: anchorDate)
        let items = milestones.enumerated().map { index, milestone in
            ThoughtDiaryProjectionItem(
                id: milestone.id,
                milestoneID: milestone.id,
                title: milestone.displayTitle,
                subtitle: milestone.subtitle,
                anchorDate: milestone.anchorDate,
                threadID: milestone.threadID,
                showsDate: index == 0,
                stackPosition: index,
                isLead: index == 0
            )
        }
        let densityTier: String
        switch milestones.count {
        case 0...1:
            densityTier = "single"
        case 2:
            densityTier = "pair"
        default:
            densityTier = "stack"
        }
        let fingerprint = sha256(
            [
                scale.rawValue,
                milestones.map(\.fingerprint).joined(separator: "|"),
                milestones.map(\.displayTitle).joined(separator: "|"),
                densityTier
            ].joined(separator: "::")
        )
        return ThoughtDiaryProjectionBucketCache(
            scale: scale,
            bucketKey: bucketKey,
            bucketFingerprint: fingerprint,
            generatedAt: Date(),
            milestoneIDs: milestones.map(\.id),
            group: ThoughtDiaryProjectionGroup(
                id: "\(scale.rawValue)#\(bucketKey)",
                bucketKey: bucketKey,
                anchorDate: anchorDate,
                dateLabel: dateLabel(for: anchorDate, scale: scale),
                secondaryDateLabel: secondaryDateLabel(for: anchorDate, scale: scale),
                clusterCount: milestones.count,
                leadKind: milestones.first?.kind ?? .insight,
                densityTier: densityTier,
                fingerprint: fingerprint,
                items: items
            )
        )
    }

    private func dirtyProjectionBucketKeys(
        previous: [String: ThoughtDiaryProjectionBucketCache],
        current: [String: ThoughtDiaryProjectionBucketCache],
        forceFull: Bool
    ) -> [String] {
        guard forceFull == false else {
            return Array(current.keys).sorted()
        }
        let allKeys = Set(previous.keys).union(current.keys)
        return allKeys.compactMap { key in
            switch (previous[key], current[key]) {
            case (.none, .some), (.some, .none):
                return key
            case let (.some(lhs), .some(rhs)) where lhs.bucketFingerprint != rhs.bucketFingerprint:
                return key
            default:
                return nil
            }
        }
        .sorted()
    }

    private func dirtyInsightKeys(
        previous: [ThoughtDiaryInsight],
        current: [ThoughtDiaryInsight],
        affectedThreadKeys: Set<String>,
        forceFull: Bool
    ) -> [String] {
        if forceFull { return current.map(\.stableKey).sorted() }
        let previousFingerprints = Dictionary(
            uniqueKeysWithValues: previous
                .filter { affectedThreadKeys.contains($0.threadStableKey) }
                .map { ($0.stableKey, $0.fingerprint) }
        )
        let currentFingerprints = Dictionary(
            uniqueKeysWithValues: current
                .filter { affectedThreadKeys.contains($0.threadStableKey) }
                .map { ($0.stableKey, $0.fingerprint) }
        )
        let allKeys = Set(previousFingerprints.keys).union(currentFingerprints.keys)
        return allKeys.compactMap { key in
            if previousFingerprints[key] != currentFingerprints[key] {
                return key
            }
            return nil
        }
        .sorted()
    }

    private func dirtyClusterKeys(
        previous: [ThoughtDiaryClusterArtifact],
        current: [ThoughtDiaryClusterArtifact],
        affectedThreadKeys: Set<String>,
        forceFull: Bool
    ) -> [String] {
        if forceFull { return current.map(\.stableKey).sorted() }
        let previousFingerprints = Dictionary(
            uniqueKeysWithValues: previous
                .filter { affectedThreadKeys.contains($0.threadStableKey) }
                .map { ($0.stableKey, $0.clusterFingerprint) }
        )
        let currentFingerprints = Dictionary(
            uniqueKeysWithValues: current
                .filter { affectedThreadKeys.contains($0.threadStableKey) }
                .map { ($0.stableKey, $0.clusterFingerprint) }
        )
        let allKeys = Set(previousFingerprints.keys).union(currentFingerprints.keys)
        return allKeys.compactMap { key in
            if previousFingerprints[key] != currentFingerprints[key] {
                return key
            }
            return nil
        }
        .sorted()
    }

    private func dirtyMilestoneKeys(
        previous: [ThoughtDiaryMilestone],
        current: [ThoughtDiaryMilestone],
        affectedThreadKeys: Set<String>,
        forceFull: Bool
    ) -> [String] {
        if forceFull { return current.map(\.stableKey).sorted() }
        let previousFingerprints = Dictionary(
            uniqueKeysWithValues: previous
                .filter { affectedThreadKeys.contains($0.threadStableKey) }
                .map { ($0.stableKey, $0.fingerprint) }
        )
        let currentFingerprints = Dictionary(
            uniqueKeysWithValues: current
                .filter { affectedThreadKeys.contains($0.threadStableKey) }
                .map { ($0.stableKey, $0.fingerprint) }
        )
        let allKeys = Set(previousFingerprints.keys).union(currentFingerprints.keys)
        return allKeys.compactMap { key in
            if previousFingerprints[key] != currentFingerprints[key] {
                return key
            }
            return nil
        }
        .sorted()
    }

    private func matchesAny(_ text: String, patterns: [String]) -> Bool {
        patterns.contains { text.contains($0) }
    }

    private func uniqueKeywords(from values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            guard let trimmed = nonEmpty(value), seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private func firstContentLine(from text: String) -> String? {
        let separators = CharacterSet.newlines.union(.punctuationCharacters)
        return text.components(separatedBy: separators).compactMap(nonEmpty).first
    }

    private func firstNonEmpty(from values: [String?]) -> String? {
        values.compactMap(nonEmpty).first
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func truncate(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private func normalizeForKey(_ text: String) -> String {
        let lowered = text.lowercased()
        var transformed = ""
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || isCJK(scalar) {
                transformed.unicodeScalars.append(scalar)
            } else {
                transformed.append(" ")
            }
        }
        return transformed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func isGenericTitle(_ title: String) -> Bool {
        ["", "语音备忘", "会议记录", "memo", "meeting"].contains(normalizeForKey(title))
    }

    private func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: return true
        default: return false
        }
    }

    private static func ingestedSourceSort(lhs: IngestedSourceEnvelope, rhs: IngestedSourceEnvelope) -> Bool {
        if lhs.createdAt == rhs.createdAt { return lhs.sourceStableKey > rhs.sourceStableKey }
        return lhs.createdAt > rhs.createdAt
    }

    private static func canonicalRecordSort(lhs: CanonicalThoughtSourceRecord, rhs: CanonicalThoughtSourceRecord) -> Bool {
        if lhs.createdAt == rhs.createdAt { return lhs.sourceStableKey > rhs.sourceStableKey }
        return lhs.createdAt > rhs.createdAt
    }

    private static func sourceSort(lhs: ThoughtDiarySourceRecord, rhs: ThoughtDiarySourceRecord) -> Bool {
        if lhs.createdAt == rhs.createdAt { return lhs.stableKey > rhs.stableKey }
        return lhs.createdAt > rhs.createdAt
    }

    private static func insightSort(lhs: ThoughtDiaryInsight, rhs: ThoughtDiaryInsight) -> Bool {
        if lhs.occurredAt == rhs.occurredAt { return lhs.stableKey > rhs.stableKey }
        return lhs.occurredAt > rhs.occurredAt
    }

    private static func clusterSort(lhs: ThoughtDiaryClusterArtifact, rhs: ThoughtDiaryClusterArtifact) -> Bool {
        if lhs.anchorDate == rhs.anchorDate { return lhs.stableKey > rhs.stableKey }
        return lhs.anchorDate > rhs.anchorDate
    }

    private static func milestoneSort(lhs: ThoughtDiaryMilestone, rhs: ThoughtDiaryMilestone) -> Bool {
        if lhs.anchorDate == rhs.anchorDate { return milestonePrioritySort(lhs: lhs, rhs: rhs) }
        return lhs.anchorDate > rhs.anchorDate
    }

    private static func milestonePrioritySort(lhs: ThoughtDiaryMilestone, rhs: ThoughtDiaryMilestone) -> Bool {
        if lhs.importanceScore == rhs.importanceScore { return lhs.stableKey > rhs.stableKey }
        return lhs.importanceScore > rhs.importanceScore
    }

    private static func threadSort(lhs: ThoughtDiaryThread, rhs: ThoughtDiaryThread) -> Bool {
        if lhs.updatedAt == rhs.updatedAt { return lhs.stableKey > rhs.stableKey }
        return lhs.updatedAt > rhs.updatedAt
    }
}

private struct SourceDelta {
    let insertedSourceKeys: Set<String>
    let updatedSourceKeys: Set<String>
    let deletedSourceKeys: Set<String>

    var dirtySourceKeys: Set<String> {
        insertedSourceKeys.union(updatedSourceKeys).union(deletedSourceKeys)
    }

    var hasChanges: Bool {
        !dirtySourceKeys.isEmpty
    }

    static func full(_ ingestedSources: [IngestedSourceEnvelope]) -> SourceDelta {
        SourceDelta(insertedSourceKeys: Set(ingestedSources.map(\.sourceStableKey)), updatedSourceKeys: [], deletedSourceKeys: [])
    }
}

private struct PipelineRunResult {
    let manifest: ThoughtDiaryPipelineManifest
    let state: ThoughtDiaryPipelineState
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

private struct ProjectionBuildResult {
    let artifact: ThoughtDiaryProjectionArtifact
    let cache: ThoughtDiaryProjectionCacheArtifact
    let dirtyBucketKeys: [String]
}
