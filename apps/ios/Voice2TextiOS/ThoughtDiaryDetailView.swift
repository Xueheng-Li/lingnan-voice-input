import SwiftUI

struct ThoughtDiaryDetailView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsAllSources = false
    @State private var latestPublishedRevisionID: String?
    @State private var displayedMilestone: ThoughtDiaryMilestone
    @State private var displayedThread: ThoughtDiaryThread
    @State private var displayedSources: [ThoughtDiarySourceRecord]
    @State private var missingInLatestRevision = false

    let milestone: ThoughtDiaryMilestone
    let thread: ThoughtDiaryThread
    let sources: [ThoughtDiarySourceRecord]
    let presentedRevisionID: String?

    private let service = ThoughtDiaryService.shared

    init(
        milestone: ThoughtDiaryMilestone,
        thread: ThoughtDiaryThread,
        sources: [ThoughtDiarySourceRecord],
        presentedRevisionID: String?
    ) {
        self.milestone = milestone
        self.thread = thread
        self.sources = sources
        self.presentedRevisionID = presentedRevisionID
        _displayedMilestone = State(initialValue: milestone)
        _displayedThread = State(initialValue: thread)
        _displayedSources = State(initialValue: sources)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                summarySection

                sectionTitle("演化脉络")
                narrativeSection

                sectionTitle("来源支撑")
                evidenceSection

                sectionTitle("结论 / 下一步")
                outcomeSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(displayedMilestone.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshPresentedData()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            refreshPresentedData()
        }
        .onReceive(NotificationCenter.default.publisher(for: .webDAVLocalDataDidChange)) { _ in
            refreshPresentedData()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ThoughtDiaryDetailView")
    }

    private var visibleSources: [ThoughtDiarySourceRecord] {
        showsAllSources ? displayedSources : Array(displayedSources.prefix(3))
    }

    private var shouldShowRevisionHint: Bool {
        guard let presentedRevisionID,
              presentedRevisionID != "ui-test-seed",
              let latestPublishedRevisionID else {
            return false
        }
        return presentedRevisionID != latestPublishedRevisionID
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let subtitle = displayedMilestone.subtitle {
                Text(subtitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Text(displayedMilestone.displayTitle)
                .font(.title3.weight(.semibold))

            Text(displayedMilestone.detailSummary)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Label(dateString(for: displayedMilestone.anchorDate), systemImage: "calendar")
                    Label(displayedThread.title, systemImage: "timeline.selection")
                    Label("\(displayedSources.count) 条来源", systemImage: "doc.text.magnifyingglass")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Label(dateString(for: displayedMilestone.anchorDate), systemImage: "calendar")
                    Label(displayedThread.title, systemImage: "timeline.selection")
                    Label("\(displayedSources.count) 条来源", systemImage: "doc.text.magnifyingglass")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ThoughtDiaryDetailSummarySection")
    }

    private var narrativeSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(displayedMilestone.narrative.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 4) {
                        Circle()
                            .fill(Color.primary.opacity(index == 0 ? 0.75 : 0.55))
                            .frame(width: index == 0 ? 10 : 8, height: index == 0 ? 10 : 8)
                            .padding(.top, 5)
                        if index < displayedMilestone.narrative.count - 1 {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.2))
                                .frame(width: 1)
                        }
                    }
                    .frame(width: 10)

                    Text(item)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ThoughtDiaryDetailNarrativeSection")
    }

    private var evidenceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if missingInLatestRevision {
                Text("这个里程碑在最新版本中已移除，当前显示的是你打开时的历史内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }

            if shouldShowRevisionHint {
                Text("首页已有更新的时间线版本，返回列表后会自动接入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .accessibilityIdentifier("ThoughtDiaryDetailRevisionHint")
            }

            ForEach(visibleSources, id: \.id) { source in
                ThoughtDiarySourceRow(source: source)
            }

            if displayedSources.count > visibleSources.count {
                Button("查看更多来源") {
                    showsAllSources = true
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(.blue)
                .accessibilityIdentifier("ThoughtDiaryDetailShowMoreSourcesButton")
            }
        }
        .padding(16)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ThoughtDiaryDetailSourcesSection")
    }

    private var outcomeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let outcome = displayedMilestone.outcome {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前结论")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(outcome)
                        .font(.body)
                }
            }

            if let nextStep = displayedMilestone.nextStep ?? displayedThread.nextStep {
                VStack(alignment: .leading, spacing: 6) {
                    Text("下一步")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(nextStep)
                        .font(.body)
                }
            }

            if displayedMilestone.outcome == nil && displayedThread.nextStep == nil && displayedMilestone.nextStep == nil {
                Text("这一阶段已经形成清晰里程碑，后续可继续回看新的演化节点。")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ThoughtDiaryDetailOutcomeSection")
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func dateString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }

    private func refreshPresentedData() {
        latestPublishedRevisionID = service.currentPublishedRevisionID()
        if ProcessInfo.processInfo.environment["UITestThoughtDiarySeed"] != nil {
            missingInLatestRevision = false
            displayedMilestone = milestone
            displayedThread = thread
            displayedSources = sources
            return
        }
        guard let snapshot = service.loadSnapshot() else { return }

        // Keep detail stable if this milestone no longer exists in latest revision.
        guard let latestMilestone = snapshot.milestones.first(where: {
            $0.stableKey == displayedMilestone.stableKey || $0.id == displayedMilestone.id
        }) else {
            missingInLatestRevision = true
            return
        }

        missingInLatestRevision = false
        displayedMilestone = latestMilestone
        displayedThread = service.thread(id: latestMilestone.threadID, snapshot: snapshot) ?? displayedThread
        displayedSources = service.sources(forMilestoneID: latestMilestone.id, snapshot: snapshot)
    }
}

private struct ThoughtDiarySourceRow: View {
    @State private var activeRoute: ThoughtDiaryRoute?
    @State private var isMissingOverride = false
    @State private var isValidating = false

    let source: ThoughtDiarySourceRecord
    private let service = ThoughtDiaryService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(source.title)
                        .font(.subheadline.weight(.semibold))
                    Text(source.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                Text(sourceTypeLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(sourceTypeTint)
            }

            sourceLink
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .navigationDestination(isPresented: activeRouteBinding) {
            switch activeRoute {
            case .meeting(let meetingID):
                MeetingDetailView(meetingId: meetingID)
            case .voiceMemo(let memoID):
                VoiceMemoDetailView(memoId: memoID)
            case .milestone, .none:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var sourceLink: some View {
        if isSourceAvailable {
            Button {
                validateAndNavigate()
            } label: {
                linkLabel(linkText, disabled: false, validating: isValidating)
            }
            .buttonStyle(.plain)
            .disabled(isValidating)
            .accessibilityIdentifier("ThoughtDiarySourceLink_\(source.id.uuidString)")
        } else {
            linkLabel("已删除", disabled: true, validating: false)
                .accessibilityIdentifier("ThoughtDiarySourceUnavailable_\(source.id.uuidString)")
        }
    }

    private var isSourceAvailable: Bool {
        isMissingOverride == false && source.availability.exists
    }

    private var linkText: String {
        switch source.jump.destination {
        case .meetingDetail:
            return "查看会议来源"
        case .voiceMemoDetail:
            return "查看备忘来源"
        }
    }

    private var activeRouteBinding: Binding<Bool> {
        Binding(
            get: { activeRoute != nil },
            set: { isPresented in
                if isPresented == false {
                    activeRoute = nil
                }
            }
        )
    }

    private func validateAndNavigate() {
        guard isValidating == false else { return }
        isValidating = true
        defer { isValidating = false }

        if service.sourceExists(for: source.jump) {
            switch source.jump.destination {
            case .meetingDetail:
                activeRoute = .meeting(source.jump.sourceRecordID)
            case .voiceMemoDetail:
                activeRoute = .voiceMemo(source.jump.sourceRecordID)
            }
        } else {
            isMissingOverride = true
            activeRoute = nil
        }
    }

    private func linkLabel(_ text: String, disabled: Bool, validating: Bool) -> some View {
        HStack(spacing: 6) {
            if validating {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(validating ? "检查中…" : text)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(disabled ? Color.secondary : Color.blue)
    }

    private var sourceTypeLabel: String {
        source.sourceType.displayName
    }

    private var sourceTypeTint: Color {
        switch source.sourceType {
        case .meeting:
            return .blue
        case .voiceMemo:
            return .orange
        }
    }
}
