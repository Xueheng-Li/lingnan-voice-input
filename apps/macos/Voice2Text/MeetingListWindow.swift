import SwiftUI

struct MeetingListWindow: View {
    @State private var meetings: [Meeting] = []
    @State private var selectedMeeting: Meeting?
    @State private var searchText = ""
    @State private var sortOrder: SortOrder = .dateDescending
    @State private var showDeleteAlert = false
    @State private var meetingToDelete: Meeting?
    /// Coalesces bursts of `.meetingDidUpdate` (autosave + first-summary fire several in a row).
    @State private var reloadTask: Task<Void, Never>?
    /// Surfaced when a delete actually fails on disk (we DON'T pretend it succeeded — keep the row).
    @State private var deleteErrorMessage: String?
    @State private var showDeleteError = false

    enum SortOrder: String, CaseIterable {
        case dateDescending = "最新优先"
        case dateAscending = "最早优先"
        case durationDescending = "时长最长"
        case titleAscending = "标题排序"
    }

    var filteredMeetings: [Meeting] {
        var result = meetings
        if !searchText.isEmpty {
            result = result.filter {
                $0.title.localizedCaseInsensitiveContains(searchText) ||
                $0.fullTranscript.localizedCaseInsensitiveContains(searchText)
            }
        }
        switch sortOrder {
        case .dateDescending: result.sort { $0.createdAt > $1.createdAt }
        case .dateAscending: result.sort { $0.createdAt < $1.createdAt }
        case .durationDescending: result.sort { $0.duration > $1.duration }
        case .titleAscending: result.sort { $0.title.localizedCompare($1.title) == .orderedAscending }
        }
        return result
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            if let selected = selectedMeeting {
                MeetingDetailView(meetingId: selected.id)
            } else {
                Text("选择一个会议查看详情")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 800, minHeight: 500)
        .onAppear { loadMeetings() }
        .onDisappear { reloadTask?.cancel() }
        // Auto-refresh on meeting changes (autosave / summary regenerate / title edit), preserving
        // the current selection by id.
        .onReceive(NotificationCenter.default.publisher(for: .meetingDidUpdate)) { _ in
            scheduleReload()
        }
        // Cross-window delete → reload + clear selection if the deleted meeting was selected.
        .onReceive(NotificationCenter.default.publisher(for: .meetingDidDelete)) { note in
            if let id = note.object as? UUID, selectedMeeting?.id == id { selectedMeeting = nil }
            scheduleReload()
        }
        .alert("确认删除", isPresented: $showDeleteAlert) {
            Button("取消", role: .cancel) { meetingToDelete = nil }
            Button("删除", role: .destructive) {
                if let meeting = meetingToDelete { deleteMeeting(meeting) }
                meetingToDelete = nil
            }
        } message: {
            Text("删除后无法恢复，确定要删除\"\(meetingToDelete?.title ?? "")\"吗？")
        }
        .alert("删除失败", isPresented: $showDeleteError) {
            Button("好", role: .cancel) { deleteErrorMessage = nil }
        } message: {
            Text(deleteErrorMessage ?? "无法删除该会议，请稍后再试。")
        }
    }

    /// Delete with honest failure handling: if `removeItem` throws we surface an error and KEEP the
    /// row (no fake "deleted" — design §5 E11). Gated upstream by `status.canDelete` so an actively
    /// recording / finalizing meeting can never reach here.
    private func deleteMeeting(_ meeting: Meeting) {
        let id = meeting.id
        do {
            try MeetingStorage.shared.deleteMeeting(meeting)
        } catch {
            deleteErrorMessage = "无法删除会议：\(error.localizedDescription)"
            showDeleteError = true
            return
        }
        if selectedMeeting?.id == id { selectedMeeting = nil }
        loadMeetings()
        NotificationCenter.default.post(name: .meetingDidDelete, object: id)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            if meetings.isEmpty {
                emptyStateView
            } else if filteredMeetings.isEmpty {
                // Meetings exist, but the current search matches none → distinct "no results" state
                // (not the "no meetings at all" empty state). §4.1.
                searchEmptyView
            } else {
                List(filteredMeetings, selection: $selectedMeeting) { meeting in
                    meetingRow(meeting)
                        .tag(meeting)
                        .contextMenu {
                            Menu {
                                Button { runExport(meeting, .plainText) } label: {
                                    Label("纯文本 (.txt)", systemImage: "doc.plaintext")
                                }
                                Button { runExport(meeting, .markdown) } label: {
                                    Label("Markdown (.md)", systemImage: "doc.richtext")
                                }
                                Button { runExport(meeting, .docx) } label: {
                                    Label("Word (.docx)", systemImage: "doc")
                                }
                                Divider()
                                Button {
                                    MeetingExportCoordinator.copyToClipboard(meeting: meeting)
                                } label: {
                                    Label("复制全文（含纪要）", systemImage: "doc.on.clipboard")
                                }
                                Button { runAudioExport(meeting) } label: {
                                    Label("导出音频…", systemImage: "waveform")
                                }
                                .disabled(MeetingStorage.shared.audioFileURL(for: meeting) == nil)
                            } label: {
                                Label("导出", systemImage: "square.and.arrow.up")
                            }
                            .disabled(meeting.summary == nil && meeting.segments.isEmpty
                                      && MeetingStorage.shared.audioFileURL(for: meeting) == nil)
                            .help("导出会议")
                            .accessibilityLabel("导出会议")

                            Button(role: .destructive) {
                                meetingToDelete = meeting
                                showDeleteAlert = true
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            // Never delete an actively recording / finalizing meeting — its recorder
                            // is still writing the directory (BLOCKER B1).
                            .disabled(!meeting.status.canDelete)
                            .help(meeting.status.canDelete ? "" : "录音进行中，无法删除")
                        }
                }

                // Storage stats footer
                HStack {
                    Text("\(meetings.count) 个会议")
                    Spacer()
                    Text(MeetingStorage.shared.totalStorageFormatted())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .navigationSplitViewColumnWidth(min: 280, ideal: 320)
        .searchable(text: $searchText, prompt: "搜索会议")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Picker("排序", selection: $sortOrder) {
                        ForEach(SortOrder.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .help("排序方式")
                .accessibilityLabel("排序方式")
            }
            ToolbarItem(placement: .automatic) {
                Button { loadMeetings() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新列表")
                .accessibilityLabel("刷新列表")
            }
        }
    }

    // MARK: - Subviews

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "waveform")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text("暂无会议笔记")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("录制会议后，笔记将显示在这里")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("暂无会议笔记，录制会议后笔记将显示在这里")
    }

    /// Distinct "no search results" state (meetings exist, but none match the query) — separate from
    /// the "no meetings at all" empty state so the user doesn't think the list broke. §4.1.
    private var searchEmptyView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text("无匹配结果")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("没有找到包含「\(searchText)」的会议")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("无匹配结果，没有找到包含 \(searchText) 的会议")
    }

    private func meetingRow(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(meeting.title.isEmpty ? "未命名会议" : meeting.title)
                    .font(.headline)
                    .lineLimit(1)
                if meeting.status == .interrupted {
                    interruptedCapsule
                }
                // Failed-segment honesty (UI MAJOR-1): keyed on hasFailedSegments, NOT status, so it
                // survives a `.failed`→`.completed` summary convergence — a meeting that lost audio
                // segments keeps a visible red "失败分段" capsule even after a good summary lands.
                if meeting.hasFailedSegments {
                    failedSegmentCapsule(meeting.failedSegmentCount ?? 0)
                }
                Spacer()
                statusBadge(meeting.status)
            }

            HStack(spacing: 12) {
                Label(meeting.dateFormatted, systemImage: "calendar")
                Label(meeting.durationFormatted, systemImage: "clock")
                Label("\(meeting.wordCount)字", systemImage: "doc.text")

                if meeting.summary != nil {
                    Label("纪要", systemImage: "sparkles")
                        .foregroundStyle(.purple)
                        .help("已生成 AI 纪要")
                }
                if meeting.hasSourceLabels {
                    Label("双声道", systemImage: "person.2.wave.2")
                        .foregroundStyle(.secondary)
                        .help("含「我 + 对方」来源标注")
                }
                if meeting.hasSpeakerLabels, meeting.speakerCount >= 2 {
                    Label("\(meeting.speakerCount) 人", systemImage: "person.2.wave.2")
                        .foregroundStyle(.secondary)
                        .help("已识别 \(meeting.speakerCount) 位说话人")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let summary = meeting.summary {
                Text(summary.overview)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rowA11yLabel(meeting))
    }

    /// One combined VoiceOver phrase for the whole row (avoids fragmented child reads).
    private func rowA11yLabel(_ meeting: Meeting) -> String {
        var parts: [String] = [meeting.title.isEmpty ? "未命名会议" : meeting.title]
        parts.append(statusA11yText(meeting.status))
        parts.append(meeting.dateFormatted)
        parts.append("时长\(meeting.durationFormatted)")
        parts.append("\(meeting.wordCount)字")
        if meeting.summary != nil { parts.append("含 AI 纪要") }
        if meeting.hasSourceLabels { parts.append("双声道录音") }
        if meeting.hasSpeakerLabels, meeting.speakerCount >= 2 { parts.append("\(meeting.speakerCount) 位说话人") }
        if meeting.status == .interrupted { parts.append("录制中断已保留") }
        return parts.joined(separator: "，")
    }

    private func statusA11yText(_ status: MeetingStatus) -> String {
        switch status {
        case .completed:   return "状态：已完成"
        case .finalizing:  return "状态：收尾中"
        case .summarizing: return "状态：生成摘要中"
        case .failed:      return "状态：有失败分段或摘要失败"
        case .recording:   return "状态：正在录音"
        case .interrupted: return "状态：录制中断，已恢复"
        }
    }

    /// Orange "录制中断 · 内容已保留" capsule for interrupted-but-recovered meetings. NOT greyed out —
    /// content was rescued and is fully readable. Wording unified with the detail banner (MINOR-1).
    private var interruptedCapsule: some View {
        Text("录制中断 · 内容已保留")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.orange.opacity(0.15))
            .clipShape(Capsule())
            .foregroundStyle(.orange)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("录制中断，内容已保留")
    }

    /// Red "N 段失败" capsule for meetings that lost audio segments to ASR failure. Persists across
    /// status convergence (UI MAJOR-1) so a converged `.completed` meeting still flags the data loss.
    private func failedSegmentCapsule(_ count: Int) -> some View {
        Text("\(count) 段失败")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.red.opacity(0.15))
            .clipShape(Capsule())
            .foregroundStyle(.red)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("有 \(count) 段音频未能识别")
            .help("有 \(count) 段音频未能识别，转写可能不完整")
    }

    @ViewBuilder
    private func statusBadge(_ status: MeetingStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)
                .help("会议记录和摘要都已完成")
                .accessibilityLabel("状态：已完成")
        case .finalizing:
            Image(systemName: "arrow.trianglehead.2.clockwise")
                .foregroundStyle(.blue)
                .font(.caption)
                .help("录音已停止，正在收齐最后几段会议记录")
                .accessibilityLabel("状态：收尾中")
        case .summarizing:
            Image(systemName: "sparkles")
                .foregroundStyle(.purple)
                .font(.caption)
                .help("会议正文已完成，正在生成会议摘要")
                .accessibilityLabel("状态：生成摘要中")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .font(.caption)
                .help("会议记录已保存，但有失败分段或摘要失败")
                .accessibilityLabel("状态：有失败分段或摘要失败")
        case .recording:
            Image(systemName: "record.circle")
                .foregroundStyle(.red)
                .font(.caption)
                .help("正在录音并实时生成会议记录")
                .accessibilityLabel("状态：正在录音")
        case .interrupted:
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
                .help("录制中断，内容已保留")
                .accessibilityLabel("状态：录制中断，已恢复")
        }
    }

    // MARK: - Actions

    private func loadMeetings() {
        Task.detached(priority: .userInitiated) {
            let all = MeetingStorage.shared.loadAllMeetings()
            await MainActor.run {
                // OPEN-24: restore selection by id like scheduleReload does, so the non-debounced
                // load paths (onAppear / refresh button / post-delete) keep the user on the row they
                // were viewing instead of dropping the selection. If the selected meeting is gone
                // (e.g. just deleted), `first { ... }` resolves to nil, which is the desired clear.
                let keepId = self.selectedMeeting?.id
                self.meetings = all
                if let keepId { self.selectedMeeting = all.first { $0.id == keepId } }
            }
        }
    }

    /// Debounced reload (≥0.3s, last-wins): preserves `selectedMeeting` by re-matching its id so a
    /// background refresh doesn't bounce the user out of the row they're viewing.
    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let all = await Task.detached(priority: .userInitiated) {
                MeetingStorage.shared.loadAllMeetings()
            }.value
            guard !Task.isCancelled else { return }
            let keepId = selectedMeeting?.id
            meetings = all
            if let keepId { selectedMeeting = all.first { $0.id == keepId } }
        }
    }

    private func runExport(_ meeting: Meeting, _ format: ExportFormat) {
        MeetingExportCoordinator.presentSavePanel(
            meeting: meeting,
            format: format,
            includeSummary: true,
            includeTranscript: true,
            anchorWindow: NSApp.keyWindow
        ) { result in
            if case .failure(let err) = result {
                MeetingExportCoordinator.presentError(err, anchorWindow: NSApp.keyWindow)
            }
        }
    }

    private func runAudioExport(_ meeting: Meeting) {
        MeetingExportCoordinator.presentAudioSavePanel(meeting: meeting, anchorWindow: NSApp.keyWindow) { result in
            if case .failure(let err) = result {
                MeetingExportCoordinator.presentError(err, anchorWindow: NSApp.keyWindow)
            }
        }
    }
}
