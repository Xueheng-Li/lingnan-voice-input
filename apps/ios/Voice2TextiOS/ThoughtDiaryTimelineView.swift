import SwiftUI

enum ThoughtDiaryRoute: Hashable {
    case milestone(UUID)
    case meeting(UUID)
    case voiceMemo(UUID)
}

struct ThoughtDiaryTimelineView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var navigationPath = NavigationPath()
    @State private var snapshot: ThoughtDiaryIndexSnapshot?
    @State private var selectedScale: ThoughtDiaryTimelineScale = .week
    @State private var isBootstrapping = false
    @State private var bootstrapErrorMessage: String?
    @State private var refreshState: ThoughtDiaryRefreshState = .idle
    @State private var latestRefreshRequestID: UInt64 = 0
    @State private var activeBootstrapRequestID: UInt64?
    @State private var visibleRefreshRequestID: UInt64?
    @State private var currentRevisionID: String?
    @State private var milestoneIndex: [UUID: ThoughtDiaryMilestone] = [:]
    @State private var threadIndex: [UUID: ThoughtDiaryThread] = [:]

    private let service: ThoughtDiaryService

    init(service: ThoughtDiaryService = .shared) {
        self.service = service
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                switch homeState {
                case .initialLoading:
                    ThoughtDiaryLoadingView()
                case .bootstrapFailed(let message):
                    ThoughtDiaryEmptyStateView(message: message)
                case .empty, .emptyRefreshing, .emptyRefreshFailed:
                    ThoughtDiaryEmptyStateView(message: emptyStateMessage)
                case .ready, .readyRefreshing, .refreshFailed:
                    if let snapshot {
                        let projection = displayProjection(snapshot: snapshot)
                        let milestones = projectedMilestones(from: projection, snapshot: snapshot)
                        if milestones.isEmpty {
                            ThoughtDiaryEmptyStateView(message: emptyStateMessage)
                        } else {
                            timelineContent(
                                milestones: milestones,
                                projection: projection,
                                snapshot: snapshot,
                                state: homeState
                            )
                        }
                    }
                }
            }
            .navigationTitle("思想日记")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                guard snapshot == nil else { return }
                await bootstrapSnapshot()
            }
            .onAppear {
                guard snapshot != nil else { return }
                Task { await silentlyRefreshSnapshot() }
            }
            .refreshable {
                await refreshSnapshot(showInlineStatus: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: .webDAVLocalDataDidChange)) { _ in
                Task { await refreshSnapshot(showInlineStatus: snapshot != nil) }
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active, snapshot != nil else { return }
                Task { await silentlyRefreshSnapshot() }
            }
            .navigationDestination(for: ThoughtDiaryRoute.self) { route in
                switch route {
                case .milestone(let milestoneID):
                    if let snapshot,
                       let milestone = milestoneIndex[milestoneID] ?? service.milestone(id: milestoneID, snapshot: snapshot),
                       let thread = threadIndex[milestone.threadID] ?? service.thread(id: milestone.threadID, snapshot: snapshot) {
                        ThoughtDiaryDetailView(
                            milestone: milestone,
                            thread: thread,
                            sources: service.sources(forMilestoneID: milestoneID, snapshot: snapshot),
                            presentedRevisionID: currentRevisionID
                        )
                    } else {
                        ThoughtDiaryUnavailableView(
                            title: "里程碑不可用",
                            message: "这条思想节点暂时无法打开，请返回列表后刷新。"
                        )
                    }
                case .meeting(let meetingID):
                    MeetingDetailView(meetingId: meetingID)
                case .voiceMemo(let memoID):
                    VoiceMemoDetailView(memoId: memoID)
                }
            }
        }
    }

    private var homeState: ThoughtDiaryHomeState {
        if snapshot == nil {
            if isBootstrapping {
                return .initialLoading
            }
            if let bootstrapErrorMessage {
                return .bootstrapFailed(bootstrapErrorMessage)
            }
            return .empty
        }

        guard let snapshot else {
            return .empty
        }

        let projection = displayProjection(snapshot: snapshot)
        let hasVisibleMilestones = projection.milestoneIDs.isEmpty == false
        switch refreshState {
        case .idle:
            return hasVisibleMilestones ? .ready : .empty
        case .refreshing:
            return hasVisibleMilestones ? .readyRefreshing : .emptyRefreshing
        case .failed(let message):
            return hasVisibleMilestones ? .refreshFailed(message) : .emptyRefreshFailed(message)
        }
    }

    private var emptyStateMessage: String? {
        switch homeState {
        case .bootstrapFailed(let message):
            return message
        case .emptyRefreshFailed(let message), .refreshFailed(let message):
            return message
        case .emptyRefreshing:
            return "正在刷新最新记录，旧结果会在整理完成后显示。"
        default:
            return nil
        }
    }

    private func timelineContent(
        milestones: [ThoughtDiaryMilestone],
        projection: ThoughtDiaryProjectionArtifact,
        snapshot: ThoughtDiaryIndexSnapshot,
        state: ThoughtDiaryHomeState
    ) -> some View {
        let milestoneLookup = Dictionary(uniqueKeysWithValues: milestones.map { ($0.id, $0) })
        let threadLookup = Dictionary(uniqueKeysWithValues: snapshot.threads.map { ($0.id, $0) })

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if let banner = statusBanner(for: state) {
                    ThoughtDiaryStatusBanner(banner: banner)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                }

                scaleControl(state: state)
                    .padding(.horizontal, 16)
                    .padding(.top, statusBanner(for: state) == nil ? 8 : 0)
                    .padding(.bottom, 10)

                ForEach(Array(projection.groups.enumerated()), id: \.element.id) { groupIndex, group in
                    VStack(spacing: 0) {
                        ForEach(Array(group.items.enumerated()), id: \.element.id) { itemIndex, item in
                            if let milestone = milestoneLookup[item.milestoneID] {
                                let nodeIdentifier = "ThoughtDiaryV2MilestoneNode_\(milestone.id.uuidString)"
                                let row = ThoughtDiaryMilestoneRowItem(
                                    id: milestone.id,
                                    milestone: milestone,
                                    groupID: group.id,
                                    dateLabel: group.dateLabel,
                                    secondaryDateLabel: group.secondaryDateLabel,
                                    showsDate: item.showsDate,
                                    clusterCount: group.clusterCount,
                                    leadKind: group.leadKind,
                                    densityTier: group.densityTier,
                                    stackPosition: item.stackPosition,
                                    isLead: item.isLead
                                )

                                if let thread = threadLookup[milestone.threadID] {
                                    NavigationLink {
                                        ThoughtDiaryDetailView(
                                            milestone: milestone,
                                            thread: thread,
                                            sources: service.sources(forMilestoneID: milestone.id, snapshot: snapshot),
                                            presentedRevisionID: currentRevisionID
                                        )
                                    } label: {
                                        ThoughtDiaryMilestoneNode(
                                            row: row,
                                            showsTopConnector: !(groupIndex == 0 && itemIndex == 0),
                                            showsBottomConnector: !(groupIndex == projection.groups.count - 1 && itemIndex == group.items.count - 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier(nodeIdentifier)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, itemIndex == 0 ? 6 : 2)
                                } else {
                                    ThoughtDiaryMilestoneNode(
                                        row: row,
                                        showsTopConnector: !(groupIndex == 0 && itemIndex == 0),
                                        showsBottomConnector: !(groupIndex == projection.groups.count - 1 && itemIndex == group.items.count - 1)
                                    )
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, itemIndex == 0 ? 6 : 2)
                                }
                            }
                        }
                    }
                    .padding(.top, groupIndex == 0 ? 2 : 14)
                    .background(group.densityTier == "single" ? Color.clear : Color.secondary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: group.densityTier == "single" ? 0 : 10))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ThoughtDiaryV2ClusterGroup_\(group.id)")
                }
                Color.clear.frame(height: 20)
            }
        }
        .background(Color(.systemGroupedBackground))
        .accessibilityIdentifier("ThoughtDiaryTimelineView")
    }

    private func displayProjection(snapshot: ThoughtDiaryIndexSnapshot) -> ThoughtDiaryProjectionArtifact {
        if let seededProjection = loadUITestPublishedProjection(for: selectedScale) {
            return seededProjection
        }

        if ProcessInfo.processInfo.environment["UITestThoughtDiarySeed"] != nil {
            return service.projection(for: selectedScale, snapshot: snapshot)
        }

        if service.hasPublishedProjectionArtifacts() == false {
            return service.projection(for: selectedScale, snapshot: snapshot)
        }

        return service.projection(for: selectedScale)
    }

    private func projectedMilestones(
        from projection: ThoughtDiaryProjectionArtifact,
        snapshot: ThoughtDiaryIndexSnapshot
    ) -> [ThoughtDiaryMilestone] {
        let milestoneLookup = Dictionary(uniqueKeysWithValues: snapshot.milestones.map { ($0.id, $0) })
        return projection.milestoneIDs.compactMap { milestoneLookup[$0] }
    }

    private func scaleControl(state: ThoughtDiaryHomeState) -> some View {
        HStack(spacing: 8) {
            ForEach(ThoughtDiaryTimelineScale.allCases) { scale in
                Button(scale.title) {
                    selectedScale = scale
                }
                .buttonStyle(.plain)
                .font(.subheadline.weight(selectedScale == scale ? .semibold : .regular))
                .foregroundStyle(selectedScale == scale ? Color.primary : Color.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(selectedScale == scale ? Color(.systemBackground) : Color.clear)
                .clipShape(Capsule())
                .accessibilityIdentifier(scaleButtonIdentifier(scale))
            }
        }
        .padding(6)
        .background(Color(.secondarySystemFill).opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ThoughtDiaryV2ScaleControl")
    }

    private func statusBanner(for state: ThoughtDiaryHomeState) -> ThoughtDiaryStatusBannerModel? {
        switch state {
        case .refreshFailed(let message), .emptyRefreshFailed(let message):
            return ThoughtDiaryStatusBannerModel(
                icon: "exclamationmark.triangle",
                text: message,
                tint: .orange
            )
        default:
            return nil
        }
    }

    @MainActor
    private func bootstrapSnapshot() async {
        guard let requestID = beginRefreshRequest(.bootstrap) else { return }

        if let seededSnapshot = loadUITestSeedSnapshot() {
            finishRefreshRequest(
                requestID,
                kind: .bootstrap,
                outcome: .snapshot(seededSnapshot)
            )
            return
        }

        do {
            if let existingSnapshot = service.loadSnapshot() {
                if finishRefreshRequest(
                    requestID,
                    kind: .bootstrap,
                    outcome: .snapshot(existingSnapshot)
                ) {
                    await silentlyRefreshSnapshot()
                }
            } else {
                finishRefreshRequest(
                    requestID,
                    kind: .bootstrap,
                    outcome: .snapshot(try service.refreshSnapshot())
                )
            }
        } catch {
            finishRefreshRequest(
                requestID,
                kind: .bootstrap,
                outcome: .bootstrapFailed("暂时无法读取思想日记，请稍后重试。")
            )
        }
    }

    @MainActor
    private func silentlyRefreshSnapshot() async {
        guard snapshot != nil else {
            await bootstrapSnapshot()
            return
        }
        guard let requestID = beginRefreshRequest(.silent) else { return }

        if let seededSnapshot = loadUITestSeedSnapshot() {
            finishRefreshRequest(
                requestID,
                kind: .silent,
                outcome: .snapshot(seededSnapshot)
            )
            return
        }

        do {
            if let refreshedSnapshot = try service.silentRefreshSnapshot(currentRevisionID: currentRevisionID) {
                finishRefreshRequest(
                    requestID,
                    kind: .silent,
                    outcome: .snapshot(refreshedSnapshot)
                )
            } else {
                finishRefreshRequest(
                    requestID,
                    kind: .silent,
                    outcome: .keepCurrent
                )
            }
        } catch {
            finishRefreshRequest(
                requestID,
                kind: .silent,
                outcome: .refreshFailed("刷新失败，当前显示的是上次成功结果。")
            )
        }
    }

    private func timelineRows(from milestones: [ThoughtDiaryMilestone]) -> [ThoughtDiaryMilestoneRowItem] {
        var previousDayKey: String?
        return milestones.map { milestone in
            let currentDayKey = dayKey(for: milestone.anchorDate)
            let showDate = currentDayKey != previousDayKey
            previousDayKey = currentDayKey
            return ThoughtDiaryMilestoneRowItem(
                id: milestone.id,
                milestone: milestone,
                groupID: "runtime-\(milestone.id.uuidString)",
                dateLabel: dateLabel(for: milestone.anchorDate, scale: selectedScale),
                secondaryDateLabel: secondaryDateLabel(for: milestone.anchorDate, scale: selectedScale),
                showsDate: showDate,
                clusterCount: 1,
                leadKind: milestone.kind,
                densityTier: "single",
                stackPosition: 0,
                isLead: true
            )
        }
    }

    private func dayKey(for date: Date) -> String {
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
        case .week:
            let week = Calendar(identifier: .gregorian).component(.weekOfYear, from: date)
            return "W\(week)"
        case .month:
            formatter.dateFormat = "M月"
        }
        return formatter.string(from: date)
    }

    private func secondaryDateLabel(for date: Date, scale: ThoughtDiaryTimelineScale) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        switch scale {
        case .day:
            formatter.dateFormat = "EEE"
            return formatter.string(from: date)
        case .week:
            formatter.dateFormat = "M月d日"
            return formatter.string(from: date)
        case .month:
            formatter.dateFormat = "yyyy"
            return formatter.string(from: date)
        }
    }

    private func scaleButtonIdentifier(_ scale: ThoughtDiaryTimelineScale) -> String {
        switch scale {
        case .day:
            return "ThoughtDiaryV2ScaleDay"
        case .week:
            return "ThoughtDiaryV2ScaleWeek"
        case .month:
            return "ThoughtDiaryV2ScaleMonth"
        }
    }

    @MainActor
    private func refreshSnapshot(showInlineStatus: Bool) async {
        guard snapshot != nil else {
            await bootstrapSnapshot()
            return
        }
        let kind: ThoughtDiaryRefreshRequestKind = showInlineStatus ? .interactive : .silent
        guard let requestID = beginRefreshRequest(kind) else { return }

        if let seededSnapshot = loadUITestSeedSnapshot() {
            finishRefreshRequest(
                requestID,
                kind: kind,
                outcome: .snapshot(seededSnapshot)
            )
            return
        }

        do {
            finishRefreshRequest(
                requestID,
                kind: kind,
                outcome: .snapshot(try service.refreshSnapshot())
            )
        } catch {
            finishRefreshRequest(
                requestID,
                kind: kind,
                outcome: .refreshFailed("刷新失败，当前显示的是上次成功结果。")
            )
        }
    }

    @MainActor
    private func beginRefreshRequest(_ kind: ThoughtDiaryRefreshRequestKind) -> UInt64? {
        switch kind {
        case .bootstrap:
            guard activeBootstrapRequestID == nil else { return nil }
            bootstrapErrorMessage = nil
            isBootstrapping = true
        case .silent:
            guard visibleRefreshRequestID == nil else { return nil }
        case .interactive:
            break
        }

        latestRefreshRequestID += 1
        let requestID = latestRefreshRequestID

        switch kind {
        case .bootstrap:
            activeBootstrapRequestID = requestID
        case .interactive:
            visibleRefreshRequestID = requestID
            refreshState = .refreshing
        case .silent:
            break
        }

        return requestID
    }

    @MainActor
    @discardableResult
    private func finishRefreshRequest(
        _ requestID: UInt64,
        kind: ThoughtDiaryRefreshRequestKind,
        outcome: ThoughtDiaryRefreshOutcome
    ) -> Bool {
        defer { clearRequestTracking(requestID, kind: kind) }

        guard requestID == latestRefreshRequestID else {
            return false
        }

        switch outcome {
        case .snapshot(let snapshot):
            applySnapshot(snapshot)
            bootstrapErrorMessage = nil
            refreshState = .idle
        case .keepCurrent:
            refreshState = .idle
        case .bootstrapFailed(let message):
            bootstrapErrorMessage = message
        case .refreshFailed(let message):
            refreshState = .failed(message)
        }

        return true
    }

    @MainActor
    private func clearRequestTracking(_ requestID: UInt64, kind: ThoughtDiaryRefreshRequestKind) {
        if activeBootstrapRequestID == requestID {
            activeBootstrapRequestID = nil
            isBootstrapping = false
        }
        if visibleRefreshRequestID == requestID {
            visibleRefreshRequestID = nil
        }
    }

    private func applySnapshot(_ snapshot: ThoughtDiaryIndexSnapshot) {
        self.snapshot = snapshot
        if let override = ProcessInfo.processInfo.environment["UITestThoughtDiaryPresentedRevisionID"],
           !override.isEmpty {
            self.currentRevisionID = override
        } else {
            self.currentRevisionID = ProcessInfo.processInfo.environment["UITestThoughtDiarySeed"] == nil
                ? service.currentPublishedRevisionID()
                : "ui-test-seed"
        }
        self.milestoneIndex = Dictionary(uniqueKeysWithValues: snapshot.milestones.map { ($0.id, $0) })
        self.threadIndex = Dictionary(uniqueKeysWithValues: snapshot.threads.map { ($0.id, $0) })
    }

    private func loadUITestPublishedProjection(for scale: ThoughtDiaryTimelineScale) -> ThoughtDiaryProjectionArtifact? {
        guard let seedJSON = ProcessInfo.processInfo.environment["UITestThoughtDiaryPublishedProjectionSeed"],
              let data = seedJSON.data(using: .utf8) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let seed = try? decoder.decode(ThoughtDiaryUITestProjectionSeed.self, from: data),
              seed.scale == scale else {
            return nil
        }

        return ThoughtDiaryProjectionArtifact(
            scale: seed.scale,
            generatedAt: seed.generatedAt,
            fingerprint: "ui-test-projection-\(seed.scale.rawValue)",
            reason: "ui-test-published-projection-seed",
            metadata: ["seedScale": seed.scale.rawValue],
            groups: seed.groups.map { group in
                ThoughtDiaryProjectionGroup(
                    id: group.id,
                    bucketKey: group.bucketKey,
                    anchorDate: group.anchorDate,
                    dateLabel: group.dateLabel,
                    secondaryDateLabel: group.secondaryDateLabel,
                    clusterCount: group.clusterCount ?? group.items.count,
                    leadKind: ThoughtDiaryInsightKind(rawValue: group.leadKind ?? "insight") ?? .insight,
                    densityTier: group.densityTier ?? ((group.items.count > 2) ? "stack" : (group.items.count == 2 ? "pair" : "single")),
                    fingerprint: group.fingerprint ?? "ui-test-group-\(group.id)",
                    items: group.items.map { item in
                        ThoughtDiaryProjectionItem(
                            id: UUID(uuidString: item.id) ?? UUID(),
                            milestoneID: UUID(uuidString: item.milestoneID) ?? UUID(),
                            title: item.title,
                            subtitle: item.subtitle,
                            anchorDate: item.anchorDate,
                            threadID: UUID(uuidString: item.threadID) ?? UUID(),
                            showsDate: item.showsDate,
                            stackPosition: item.stackPosition ?? 0,
                            isLead: item.isLead ?? item.showsDate
                        )
                    }
                )
            },
            milestoneIDs: seed.milestoneIDs.compactMap(UUID.init(uuidString:))
        )
    }

    private func loadUITestSeedSnapshot() -> ThoughtDiaryIndexSnapshot? {
        guard let seedJSON = ProcessInfo.processInfo.environment["UITestThoughtDiarySeed"],
              let data = seedJSON.data(using: .utf8) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let seed = try? decoder.decode(ThoughtDiaryUITestSeed.self, from: data) else {
            return nil
        }

        let sources = seed.sources.map { source in
            let sourceType: ThoughtDiarySourceType = source.sourceType == "meeting" ? .meeting : .voiceMemo
            let destination: ThoughtDiaryJumpDestination = source.sourceType == "meeting" ? .meetingDetail : .voiceMemoDetail
            let sourceID = UUID(uuidString: source.sourceRecordID) ?? UUID()
            return ThoughtDiarySourceRecord(
                id: UUID(uuidString: source.id) ?? UUID(),
                stableKey: "seed-source-\(source.id)",
                sourceType: sourceType,
                sourceRecordID: sourceID,
                createdAt: source.createdAt,
                title: source.title,
                summary: source.summary,
                canonicalText: source.summary,
                contentHash: source.summary,
                sourceVersion: 1,
                tags: [],
                topicKey: source.threadStableKey,
                keywords: [],
                jump: ThoughtDiarySourceJumpMetadata(
                    destination: destination,
                    sourceType: sourceType,
                    sourceRecordID: sourceID,
                    sourceStableKey: "seed-source-\(source.id)",
                    sourceTitle: source.title
                ),
                availability: ThoughtDiarySourceAvailability(
                    state: source.isAvailable ? .available : .missing,
                    checkedAt: Date()
                )
            )
        }

        let insights = seed.milestones.map { milestone in
            let milestoneID = UUID(uuidString: milestone.id) ?? UUID()
            let threadID = UUID(uuidString: milestone.threadID) ?? UUID()
            let kind = ThoughtDiaryInsightKind(rawValue: milestone.kind) ?? .insight
            let firstSource = sources.first(where: { milestone.sourceIDs.contains($0.id.uuidString.lowercased()) || milestone.sourceIDs.contains($0.id.uuidString) })
            return ThoughtDiaryInsight(
                id: milestoneID,
                stableKey: "seed-insight-\(milestone.id)",
                threadID: threadID,
                threadStableKey: milestone.threadStableKey,
                sourceIDs: firstSource.map { [$0.id] } ?? [],
                sourceStableKeys: firstSource.map { [$0.stableKey] } ?? [],
                occurredAt: milestone.anchorDate,
                kind: kind,
                importanceScore: milestone.importanceScore,
                confidence: 1,
                title: milestone.title,
                summary: milestone.detailSummary,
                evidenceText: milestone.detailSummary,
                fingerprint: "seed-insight-\(milestone.id)",
                reason: "ui-test-seed",
                metadata: [:],
                jump: firstSource?.jump ?? ThoughtDiarySourceJumpMetadata(
                    destination: .voiceMemoDetail,
                    sourceType: .voiceMemo,
                    sourceRecordID: UUID(),
                    sourceStableKey: "seed-fallback",
                    sourceTitle: milestone.title
                ),
                availability: firstSource?.availability ?? ThoughtDiarySourceAvailability(state: .missing, checkedAt: Date()),
                outcome: milestone.outcome,
                nextStep: milestone.nextStep
            )
        }

        let milestones = seed.milestones.map { entry in
            let milestoneID = UUID(uuidString: entry.id) ?? UUID()
            let threadID = UUID(uuidString: entry.threadID) ?? UUID()
            let kind = ThoughtDiaryInsightKind(rawValue: entry.kind) ?? .insight
            let sourceRecords = sources.filter { source in
                entry.sourceIDs.contains(source.id.uuidString.lowercased()) || entry.sourceIDs.contains(source.id.uuidString)
            }
            return ThoughtDiaryMilestone(
                id: milestoneID,
                stableKey: "seed-milestone-\(entry.id)",
                threadID: threadID,
                threadStableKey: entry.threadStableKey,
                insightIDs: [milestoneID],
                sourceIDs: sourceRecords.map(\.id),
                sourceStableKeys: sourceRecords.map(\.stableKey),
                anchorDate: entry.anchorDate,
                displayTitle: entry.title,
                subtitle: entry.subtitle,
                kind: kind,
                importanceScore: entry.importanceScore,
                confidence: 1,
                detailSummary: entry.detailSummary,
                narrative: entry.narrative,
                fingerprint: "seed-milestone-\(entry.id)",
                reason: "ui-test-seed",
                metadata: [:],
                outcome: entry.outcome,
                nextStep: entry.nextStep,
                sourceTypes: Array(Set(sourceRecords.map(\.sourceType))).sorted { $0.rawValue < $1.rawValue },
                sourceCount: sourceRecords.count
            )
        }

        let threads = seed.threads.map { thread in
            let threadID = UUID(uuidString: thread.id) ?? UUID()
            let relatedMilestones = milestones.filter { $0.threadID == threadID }.sorted { $0.anchorDate > $1.anchorDate }
            return ThoughtDiaryThread(
                id: threadID,
                stableKey: thread.stableKey,
                title: thread.title,
                summary: thread.summary,
                createdAt: relatedMilestones.last?.anchorDate ?? Date(),
                updatedAt: relatedMilestones.first?.anchorDate ?? Date(),
                milestoneIDs: relatedMilestones.map(\.id),
                latestConclusion: thread.latestConclusion,
                nextStep: thread.nextStep,
                sourceTypes: relatedMilestones.flatMap(\.sourceTypes).reduce(into: [ThoughtDiarySourceType]()) { partialResult, type in
                    if !partialResult.contains(type) {
                        partialResult.append(type)
                    }
                },
                keywords: [],
                sourceCount: Set(relatedMilestones.flatMap(\.sourceIDs)).count
            )
        }

        return ThoughtDiaryIndexSnapshot(
            schemaVersion: ThoughtDiaryIndexSnapshot.currentSchemaVersion,
            generatedAt: Date(),
            sources: sources,
            insights: insights,
            milestones: milestones.sorted { $0.anchorDate > $1.anchorDate },
            threads: threads.sorted { $0.updatedAt > $1.updatedAt }
        )
    }
}

private struct ThoughtDiaryUITestProjectionSeed: Decodable {
    struct GroupSeed: Decodable {
        let id: String
        let bucketKey: String
        let anchorDate: Date
        let dateLabel: String
        let secondaryDateLabel: String?
        let clusterCount: Int?
        let leadKind: String?
        let densityTier: String?
        let fingerprint: String?
        let items: [ItemSeed]
    }

    struct ItemSeed: Decodable {
        let id: String
        let milestoneID: String
        let title: String
        let subtitle: String?
        let anchorDate: Date
        let threadID: String
        let showsDate: Bool
        let stackPosition: Int?
        let isLead: Bool?
    }

    let scale: ThoughtDiaryTimelineScale
    let generatedAt: Date
    let groups: [GroupSeed]
    let milestoneIDs: [String]
}

private enum ThoughtDiaryRefreshState: Equatable {
    case idle
    case refreshing
    case failed(String)
}

private enum ThoughtDiaryRefreshRequestKind {
    case bootstrap
    case silent
    case interactive
}

private enum ThoughtDiaryRefreshOutcome {
    case snapshot(ThoughtDiaryIndexSnapshot)
    case keepCurrent
    case bootstrapFailed(String)
    case refreshFailed(String)
}

private enum ThoughtDiaryHomeState: Equatable {
    case initialLoading
    case bootstrapFailed(String)
    case empty
    case emptyRefreshing
    case emptyRefreshFailed(String)
    case ready
    case readyRefreshing
    case refreshFailed(String)
}

private struct ThoughtDiaryStatusBannerModel {
    let icon: String
    let text: String
    let tint: Color
}

private struct ThoughtDiaryStatusBanner: View {
    let banner: ThoughtDiaryStatusBannerModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: banner.icon)
                .font(.caption.weight(.semibold))
            Text(banner.text)
                .font(.caption.weight(.medium))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(banner.tint)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(banner.tint.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityIdentifier("ThoughtDiaryV2StatusBanner")
    }
}

private struct ThoughtDiaryMilestoneRowItem: Identifiable {
    let id: UUID
    let milestone: ThoughtDiaryMilestone
    let groupID: String
    let dateLabel: String
    let secondaryDateLabel: String?
    let showsDate: Bool
    let clusterCount: Int
    let leadKind: ThoughtDiaryInsightKind
    let densityTier: String
    let stackPosition: Int
    let isLead: Bool
}

private struct ThoughtDiaryMilestoneNode: View {
    let row: ThoughtDiaryMilestoneRowItem
    let showsTopConnector: Bool
    let showsBottomConnector: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .trailing, spacing: 2) {
                if row.showsDate {
                    Text(row.dateLabel)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let secondaryDateLabel = row.secondaryDateLabel {
                        Text(secondaryDateLabel)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if row.clusterCount > 1 {
                        Text("\(row.clusterCount) 条")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("ThoughtDiaryV2ClusterCount_\(row.groupID)")
                    }
                } else {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(width: 18, height: 4)
                        .padding(.top, 9)
                }
            }
            .frame(width: 54, alignment: .trailing)

            VStack(spacing: 0) {
                Rectangle()
                    .fill(showsTopConnector ? Color.secondary.opacity(0.35) : .clear)
                    .frame(width: 1, height: 18)

                Circle()
                    .fill(row.isLead ? Color.primary.opacity(0.72) : Color.secondary.opacity(0.45))
                    .frame(width: row.isLead ? 12 : 8, height: row.isLead ? 12 : 8)

                Rectangle()
                    .fill(showsBottomConnector ? Color.secondary.opacity(0.35) : .clear)
                    .frame(width: 1)
                    .frame(minHeight: row.isLead ? 44 : 28)
            }
            .frame(width: 18)

            VStack(alignment: .leading, spacing: 6) {
                if row.isLead {
                    HStack(spacing: 6) {
                        if let subtitle = row.milestone.subtitle {
                            Text(subtitle)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        if row.clusterCount > 1 {
                            Text(row.leadKind.displayName)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Text(row.milestone.displayTitle)
                    .font(row.isLead ? .headline : .subheadline.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(row.isLead ? .primary : .secondary)
                    .lineLimit(row.isLead ? 2 : 3)
            }
            .padding(.top, row.isLead ? 10 : 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct ThoughtDiaryLoadingView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(alignment: .top, spacing: 14) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(.tertiarySystemFill))
                        .frame(width: 52, height: 26)

                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.2))
                            .frame(width: 1, height: 18)
                        Circle()
                            .fill(Color.secondary.opacity(0.3))
                            .frame(width: 12, height: 12)
                        Rectangle()
                            .fill(Color.secondary.opacity(0.2))
                            .frame(width: 1, height: 44)
                    }
                    .frame(width: 18)

                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(.tertiarySystemFill))
                        .frame(height: 40)
                }
            }
        }
        .padding(16)
    }
}

private struct ThoughtDiaryEmptyStateView: View {
    let message: String?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "timeline.selection")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("还没有形成可回看的思想里程碑")
                .font(.headline)
            Text(message ?? "当会议记录和语音备忘逐步积累后，这里会自动收束成里程碑时间线。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ThoughtDiaryV2EmptyState")
        .accessibilityAddTraits(.isStaticText)
    }
}

private struct ThoughtDiaryUnavailableView: View {
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }
}

private struct ThoughtDiaryUITestSeed: Decodable {
    struct ThreadSeed: Decodable {
        let id: String
        let stableKey: String
        let title: String
        let summary: String
        let latestConclusion: String?
        let nextStep: String?

        enum CodingKeys: String, CodingKey {
            case id
            case stableKey
            case title
            case summary
            case latestConclusion
            case nextStep
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            stableKey = try container.decodeIfPresent(String.self, forKey: .stableKey) ?? "seed-thread-\(id)"
            title = try container.decode(String.self, forKey: .title)
            summary = try container.decode(String.self, forKey: .summary)
            latestConclusion = try container.decodeIfPresent(String.self, forKey: .latestConclusion)
            nextStep = try container.decodeIfPresent(String.self, forKey: .nextStep)
        }
    }

    struct MilestoneSeed: Decodable {
        let id: String
        let threadID: String
        let threadStableKey: String
        let anchorDate: Date
        let title: String
        let subtitle: String?
        let kind: String
        let importanceScore: Double
        let detailSummary: String
        let narrative: [String]
        let outcome: String?
        let nextStep: String?
        let sourceIDs: [String]

        enum CodingKeys: String, CodingKey {
            case id
            case threadID
            case threadStableKey
            case anchorDate
            case title
            case displayTitle
            case subtitle
            case kind
            case type
            case importanceScore
            case detailSummary
            case narrative
            case outcome
            case nextStep
            case sourceIDs
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            threadID = try container.decode(String.self, forKey: .threadID)
            threadStableKey = try container.decodeIfPresent(String.self, forKey: .threadStableKey) ?? "seed-thread-\(threadID)"
            anchorDate = try container.decode(Date.self, forKey: .anchorDate)
            title = try container.decodeIfPresent(String.self, forKey: .title)
                ?? container.decode(String.self, forKey: .displayTitle)
            subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
            kind = try container.decodeIfPresent(String.self, forKey: .kind)
                ?? container.decode(String.self, forKey: .type)
            importanceScore = try container.decode(Double.self, forKey: .importanceScore)
            detailSummary = try container.decode(String.self, forKey: .detailSummary)
            narrative = try container.decode([String].self, forKey: .narrative)
            outcome = try container.decodeIfPresent(String.self, forKey: .outcome)
            nextStep = try container.decodeIfPresent(String.self, forKey: .nextStep)
            sourceIDs = try container.decode([String].self, forKey: .sourceIDs)
        }
    }

    struct SourceSeed: Decodable {
        let id: String
        let sourceRecordID: String
        let sourceType: String
        let createdAt: Date
        let title: String
        let summary: String
        let threadStableKey: String
        let isAvailable: Bool

        enum CodingKeys: String, CodingKey {
            case id
            case sourceRecordID
            case sourceType
            case createdAt
            case title
            case summary
            case threadStableKey
            case threadKey
            case isAvailable
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            sourceRecordID = try container.decodeIfPresent(String.self, forKey: .sourceRecordID) ?? id
            sourceType = try container.decode(String.self, forKey: .sourceType)
            createdAt = try container.decode(Date.self, forKey: .createdAt)
            title = try container.decode(String.self, forKey: .title)
            summary = try container.decode(String.self, forKey: .summary)
            threadStableKey = try container.decodeIfPresent(String.self, forKey: .threadStableKey)
                ?? container.decodeIfPresent(String.self, forKey: .threadKey)
                ?? "seed-thread"
            isAvailable = try container.decode(Bool.self, forKey: .isAvailable)
        }
    }

    let threads: [ThreadSeed]
    let milestones: [MilestoneSeed]
    let sources: [SourceSeed]
}
