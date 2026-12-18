import SwiftUI

struct MeetingRecordView: View {
    @State private var meetings: [Meeting] = []
    @State private var searchText = ""
    @State private var navigationPath = NavigationPath()
    @State private var showRecordingSheet = false
    @State private var showManualEntrySheet = false
    @State private var savedMeetingToOpen: Meeting?
    @State private var orphanToHandle: Meeting?
    @Environment(\.editMode) private var editMode

    private var filteredMeetings: [Meeting] {
        if searchText.isEmpty { return meetings }
        return meetings.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.fullTranscript.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if meetings.isEmpty {
                    emptyStateView
                } else {
                    List {
                        ForEach(filteredMeetings) { meeting in
                            if isMeetingOrphan(meeting) {
                                Button {
                                    orphanToHandle = meeting
                                } label: {
                                    meetingRow(meeting)
                                }
                                .buttonStyle(.plain)
                            } else {
                                NavigationLink(value: meeting) {
                                    meetingRow(meeting)
                                }
                            }
                        }
                        .onDelete(perform: deleteMeetings)

                        Section {
                            HStack {
                                Text("存储占用")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(MeetingStorage.shared.totalStorageFormatted())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .searchable(text: $searchText, prompt: "搜索会议")
                    .accessibilityIdentifier("MeetingSearchField")
                }
            }
            .overlay(alignment: .bottomLeading) { textFABOverlay }
            .overlay(alignment: .bottomTrailing) { voiceFABOverlay }
            .navigationTitle("会议录音")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Meeting.self) { meeting in
                MeetingDetailView(meetingId: meeting.id)
            }
            .toolbar {
                if !meetings.isEmpty {
                    EditButton()
                }
            }
            .onAppear { loadMeetings() }
            .onReceive(NotificationCenter.default.publisher(for: .webDAVLocalDataDidChange)) { _ in
                loadMeetings()
            }
            .onReceive(NotificationCenter.default.publisher(for: .meetingDidUpdate)) { _ in
                loadMeetings()
            }
            .refreshable { loadMeetings() }
            .fullScreenCover(isPresented: $showRecordingSheet) {
                MeetingRecordingSheet(isPresented: $showRecordingSheet) { meeting in
                    savedMeetingToOpen = meeting
                }
            }
            .onChange(of: showRecordingSheet) { _, isShowing in
                if !isShowing {
                    loadMeetings()
                    if let meeting = savedMeetingToOpen {
                        savedMeetingToOpen = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            guard !showRecordingSheet else { return }
                            navigationPath.append(meeting)
                        }
                    }
                }
            }
            .sheet(isPresented: $showManualEntrySheet) {
                ManualTextEntrySheet(target: .meeting, isPresented: $showManualEntrySheet) { title, text in
                    var meeting = Meeting(title: title.isEmpty ? ManualEntryTarget.meeting.defaultTitle : title)
                    meeting.status = .completed
                    meeting.segments = [
                        TranscriptSegment(index: 0, startTime: 0, endTime: 0, text: text)
                    ]
                    try? MeetingStorage.shared.saveMeeting(meeting)
                    savedMeetingToOpen = meeting
                }
            }
            .onChange(of: showManualEntrySheet) { _, isShowing in
                if !isShowing {
                    loadMeetings()
                    if let meeting = savedMeetingToOpen {
                        savedMeetingToOpen = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            guard !showManualEntrySheet, !showRecordingSheet else { return }
                            navigationPath.append(meeting)
                        }
                    }
                }
            }
            .confirmationDialog(
                "空白录音",
                isPresented: Binding(
                    get: { orphanToHandle != nil },
                    set: { if !$0 { orphanToHandle = nil } }
                ),
                titleVisibility: .visible,
                presenting: orphanToHandle
            ) { meeting in
                Button("删除", role: .destructive) {
                    try? MeetingStorage.shared.deleteMeeting(meeting)
                    orphanToHandle = nil
                    loadMeetings()
                }
                Button("保留", role: .cancel) {
                    orphanToHandle = nil
                }
            } message: { _ in
                Text("此条会议没有文字也没有可用音频，是否删除？")
            }
        }
    }

    // MARK: - FAB Overlays

    @ViewBuilder
    private var textFABOverlay: some View {
        if editMode?.wrappedValue != .active {
            textFAB(identifier: "MeetingTextFAB", label: "手动新建会议") {
                guard !showRecordingSheet else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showManualEntrySheet = true
            }
            .padding(.leading, 20)
            .padding(.bottom, 20)
        }
    }

    @ViewBuilder
    private var voiceFABOverlay: some View {
        if editMode?.wrappedValue != .active {
            voiceFAB(systemImage: "waveform.badge.plus", identifier: "MeetingVoiceFAB", label: "录音新建会议") {
                guard !showManualEntrySheet else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showRecordingSheet = true
            }
            .padding(.trailing, 20)
            .padding(.bottom, 20)
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform")
                .font(.system(size: 60))
                .foregroundStyle(.tertiary)
            Text("暂无会议录音")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("右下角语音录入，左下角文字录入")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("MeetingEmptyState")
    }

    // MARK: - Meeting Row

    private func meetingRow(_ meeting: Meeting) -> some View {
        let isOrphan = isMeetingOrphan(meeting)
        // R2: async-job 在途（上传/云端转写）= 一件进行中的好事，非失败。job.phase==.failed 才回落红失败态。
        let jobInFlight: AsrJobRef? = {
            guard let job = meeting.asrJob, job.isInFlight else { return nil }
            return job
        }()
        let isFailed = !isOrphan && jobInFlight == nil && meeting.status == .failed
        let isDraft = !isOrphan && !isFailed && jobInFlight == nil && isUnreviewed(meeting)

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                if isOrphan {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .accessibilityHidden(true)
                } else if isFailed {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                        .accessibilityHidden(true)
                }
                Text(meeting.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if let job = jobInFlight {
                    asrJobBadge(job.phase)
                } else if isDraft {
                    Text("未审")
                        .font(.caption2.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .accessibilityLabel("草稿，未完成")
                } else if !isOrphan && !isFailed {
                    statusBadge(meeting.status)
                }
            }

            HStack {
                Label(meeting.dateFormatted, systemImage: "calendar")
                if !isOrphan {
                    Spacer()
                    Label(meeting.durationFormatted, systemImage: "clock")
                    Spacer()
                    Label("\(meeting.wordCount)字", systemImage: "doc.text")
                    if meeting.hasSpeakerLabels, meeting.speakerCount >= 2 {
                        Spacer()
                        Label("\(meeting.speakerCount) 人", systemImage: "person.2.wave.2")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if isOrphan {
                Label("未保存音频", systemImage: "waveform.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let job = jobInFlight {
                Label(asrJobRowText(job), systemImage: asrJobBadgeSymbol(job.phase))
                    .font(.caption)
                    .foregroundStyle(.blue.opacity(0.9))
            } else if isFailed {
                Label("处理失败", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.8))
            } else if let summary = meeting.summary {
                Text(summary.overview)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .opacity(isOrphan ? 0.55 : (isFailed ? 0.85 : 1.0))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(meetingAccessibilityLabel(meeting,
                                                      isOrphan: isOrphan,
                                                      isDraft: isDraft,
                                                      isFailed: isFailed,
                                                      jobInFlight: jobInFlight))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(isOrphan ? "双击查看选项" : "双击查看详情")
    }

    private func meetingAccessibilityLabel(_ meeting: Meeting,
                                           isOrphan: Bool,
                                           isDraft: Bool,
                                           isFailed: Bool,
                                           jobInFlight: AsrJobRef?) -> String {
        var parts: [String] = []
        if isOrphan          { parts.append("空白录音，未保存音频") }
        else if let job = jobInFlight {
            parts.append(job.phase == .uploading ? "正在上传，可关掉 app" : "服务器转写中，可关掉 app")
        }
        else if isFailed { parts.append("处理失败") }
        else if isDraft  { parts.append("草稿，未完成") }
        parts.append(meeting.title)
        parts.append(meeting.dateFormatted)
        if !isOrphan {
            parts.append(meeting.durationFormatted)
            parts.append("\(meeting.wordCount) 字")
            if meeting.hasSpeakerLabels, meeting.speakerCount >= 2 {
                parts.append("\(meeting.speakerCount) 位说话人")
            }
        }
        return parts.joined(separator: "，")
    }

    /// True for meetings with no transcript / no summary AND no audio file on disk.
    /// These are visually downgraded to make it clear they will be auto-cleaned.
    private func isMeetingOrphan(_ meeting: Meeting) -> Bool {
        guard meeting.segments.isEmpty else { return false }
        guard meeting.summary == nil else { return false }
        guard (meeting.tags ?? []).isEmpty else { return false }
        if meeting.duration > 0 { return false }
        if let url = MeetingStorage.shared.audioFileURL(for: meeting),
           FileManager.default.fileExists(atPath: url.path) {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0 { return false }
        }
        return true
    }

    private func isUnreviewed(_ meeting: Meeting) -> Bool {
        // R2: async-job 在途会议（.transcribing + asrJob）由 AsrJobReconciler 管辖，不是被遗弃的草稿。
        if meeting.asrJob != nil { return false }
        switch meeting.status {
        case .recording, .transcribing:
            // R6 (F1): a Watch-ingested meeting is born with createdAt = recordedAt (already
            // old), so the bare >60s heuristic would brand it 未审 the instant it lands even
            // while ASR is legitimately in flight. Two gates suppress the false positive:
            //  (a) registry-locked id → ingest/ASR actively running → not an abandoned draft.
            //  (b) non-empty segments → real transcript content exists (transcription-complete,
            //      summary-pending is a legitimate state, not a draft).
            if ActiveRecordingRegistry.shared.isLocked(meeting: meeting.id) { return false }
            if !meeting.segments.isEmpty { return false }
            // 录音/转写态超过 60s 仍未推进 → 视为孤儿（崩溃留下的）
            return Date().timeIntervalSince(meeting.createdAt) > 60
        default:
            return false
        }
    }

    /// R2: 在途 async-job 专用文字胶囊徽章（区别于 statusBadge 的「AI 整理中」蓝图标）。
    @ViewBuilder
    private func asrJobBadge(_ phase: AsrJobRef.Phase) -> some View {
        HStack(spacing: 3) {
            Image(systemName: asrJobBadgeSymbol(phase))
                .font(.caption2)
                .accessibilityHidden(true)
            Text(asrJobBadgeLabel(phase))
                .font(.caption2.bold())
        }
        .foregroundStyle(.blue)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.blue.opacity(0.15), in: Capsule())
        .accessibilityHidden(true)   // 语义并入整行 combine label
    }

    private func asrJobBadgeSymbol(_ phase: AsrJobRef.Phase) -> String {
        phase == .uploading ? "icloud.and.arrow.up" : "cloud"
    }

    private func asrJobBadgeLabel(_ phase: AsrJobRef.Phase) -> String {
        phase == .uploading ? "上传中" : "云端转写"
    }

    private func asrJobRowText(_ job: AsrJobRef) -> String {
        switch job.phase {
        case .uploading:
            let pct = Int((job.uploadProgress * 100).rounded())
            return "上传中 \(pct)% · 可关掉 app"
        default:
            return "服务器转写中 · 可关掉 app"
        }
    }

    @ViewBuilder
    private func statusBadge(_ status: MeetingStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)
        case .transcribing:
            Image(systemName: "arrow.trianglehead.2.clockwise")
                .foregroundStyle(.blue)
                .font(.caption)
        case .summarizing:
            Image(systemName: "sparkles")
                .foregroundStyle(.purple)
                .font(.caption)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .font(.caption)
        case .recording:
            Image(systemName: "record.circle")
                .foregroundStyle(.red)
                .font(.caption)
        }
    }

    // MARK: - Data

    private func loadMeetings() {
        meetings = MeetingStorage.shared.loadAllMeetings()
    }

    private func deleteMeetings(at offsets: IndexSet) {
        for index in offsets {
            let meeting = filteredMeetings[index]
            try? MeetingStorage.shared.deleteMeeting(meeting)
        }
        loadMeetings()
    }

    // MARK: - FAB Helpers

    private func voiceFAB(systemImage: String,
                          identifier: String,
                          label: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(Circle().fill(.orange))
                .shadow(color: .orange.opacity(0.4), radius: 16, x: 0, y: 8)
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
    }

    private func textFAB(identifier: String,
                         label: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 64, height: 64)
                .background(
                    Circle()
                        .fill(Color(.secondarySystemBackground))
                        .overlay(Circle().stroke(.orange.opacity(0.45), lineWidth: 1))
                )
                .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
    }
}
