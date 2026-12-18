import SwiftUI
import AVFoundation

// MARK: - Diarization view model (off-main job; UI on main; cancel-on-leave / re-trigger)

/// Drives the async diarization job for one meeting. Transient UI state ONLY — never persisted to
/// `MeetingStatus` (mirrors the "summarizing never hits disk" rule; avoids crash-orphan pollution).
/// On completion it merges via the pure `DiarizationService.merge`, persists through
/// `MeetingStorage.updateMeeting`, and posts `.meetingDidUpdate` for live cross-window refresh.
@MainActor
final class MeetingDiarizationModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running
        case done(speakerCount: Int)   // transient confirmation (~2s) then back to idle
        case failed(String)
    }

    @Published var phase: Phase = .idle
    private var task: Task<Void, Never>?
    /// Generation token (MAJOR-2): every run/cancel bumps this; a task ignores its own late
    /// callbacks once `runID != myID`, so a cancelled or stale job can never clobber a fresh re-run.
    private var runID = 0

    var isRunning: Bool { if case .running = phase { return true }; return false }
    var errorMessage: String? { if case .failed(let m) = phase { return m }; return nil }

    /// Audio + segment snapshot read OFF the main thread (MAJOR-1). `loadMeeting`
    /// (`persistQueue.sync`) and `Data(contentsOf:)` (reading the whole WAV — up to ~115 MB for a
    /// 30-min crash-safe PCM file) must not run on the @MainActor executor or they freeze the UI.
    private struct AudioSnapshot: Sendable { let data: Data; let fileName: String; let ranges: [SegmentTimeRange] }

    /// Runs the blocking I/O (persistQueue load + whole-WAV `Data(contentsOf:)`) on a DETACHED
    /// background task so it never executes on the @MainActor executor (MAJOR-1: no UI freeze).
    nonisolated private static func loadSnapshot(meetingID: UUID) async throws -> AudioSnapshot? {
        try await Task.detached(priority: .userInitiated) {
            guard let meeting = MeetingStorage.shared.loadMeeting(id: meetingID),
                  let audioURL = MeetingStorage.shared.audioFileURL(for: meeting) else {
                return nil
            }
            let data = try Data(contentsOf: audioURL)
            return AudioSnapshot(data: data,
                                 fileName: audioURL.lastPathComponent,
                                 ranges: DiarizationService.timeRanges(for: meeting))
        }.value
    }

    /// Submit + poll + merge + persist for `meetingID`. Cancels any in-flight job first (last-write-wins).
    func run(meetingID: UUID, numSpeakers: Int? = nil) {
        task?.cancel()
        runID += 1
        let myID = runID
        phase = .running
        task = Task { [weak self] in
            do {
                // 1) Snapshot the meeting + audio OFF-main (heavy WAV read on a background executor).
                guard let snapshot = try await Self.loadSnapshot(meetingID: meetingID) else {
                    await self?.fail("缺少音频文件，无法识别说话人", myID: myID)
                    return
                }

                // 2) Network (off-main; await yields the main thread).
                let result = try await DiarizationService.diarize(
                    audioData: snapshot.data,
                    audioFileName: snapshot.fileName,
                    segments: snapshot.ranges,
                    numSpeakers: numSpeakers)
                try Task.checkCancellation()

                // 3) Pure merge + atomic persist — HONEST outcome (MAJOR-1 interaction): a swallowed
                //    write would show "识别完成" then lose the speakers on reload. Use the result form.
                let segSpk = result.segment_speakers ?? []
                let outcome = MeetingStorage.shared.updateMeetingResult(id: meetingID) { m in
                    let merged = DiarizationService.merge(segmentSpeakers: segSpk, into: m)
                    m.segments = merged.segments
                    m.speakerNames = merged.speakerNames
                }

                // 4) Report outcome honestly; stale callbacks (runID != myID) are ignored.
                switch outcome {
                case .written(let m):
                    await MainActor.run {
                        guard let self, self.runID == myID else { return }
                        NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingID)
                        self.finishDone(speakerCount: m.speakerCount)
                    }
                case .notFound:
                    await self?.fail("会议已被删除，无法保存识别结果", myID: myID)
                case .writeFailed:
                    await self?.fail("识别完成但保存失败（磁盘/权限），请重试", myID: myID)
                }
            } catch is CancellationError {
                await self?.goIdleIfCurrent(myID: myID)
            } catch let e as DiarizationService.DiarizationError where e.isCancellation {
                await self?.goIdleIfCurrent(myID: myID)
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? "说话人识别失败"
                await self?.fail(msg, myID: myID)
            }
        }
    }

    func cancel() { task?.cancel(); task = nil; runID += 1; phase = .idle }

    func clearError() { if case .failed = phase { phase = .idle } }

    private func finishDone(speakerCount: Int) {
        task = nil
        let doneID = runID
        phase = .done(speakerCount: speakerCount)
        // Auto-dismiss the transient confirmation back to idle after ~2.2s (only if still this run).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self, self.runID == doneID else { return }
            if case .done = self.phase { self.phase = .idle }
        }
    }

    private func goIdleIfCurrent(myID: Int) async {
        await MainActor.run {
            guard self.runID == myID else { return }
            self.phase = .idle
        }
    }

    private func fail(_ msg: String, myID: Int) async {
        await MainActor.run {
            guard self.runID == myID else { return }
            self.phase = .failed(msg)
        }
    }

    deinit { task?.cancel() }
}

private extension DiarizationService.DiarizationError {
    var isCancellation: Bool { if case .cancelled = self { return true }; return false }
}

struct MeetingDetailView: View {
    let meetingId: UUID
    @State private var meeting: Meeting?
    @State private var editingTitle = false
    @State private var titleText = ""
    @State private var audio = AudioPlaybackModel()
    @State private var showTranscript = true
    @State private var showCopied = false
    @State private var toastText = "已复制到剪贴板"
    @State private var showDeleteAlert = false
    /// Surfaced when a delete actually fails on disk (we DON'T pretend it succeeded — keep the view).
    @State private var deleteErrorMessage: String?
    @State private var showDeleteError = false

    /// Off-main flattened, equatable transcript rows for LazyVStack (large transcripts).
    @State private var transcriptRows: [TranscriptRow] = []
    /// Index (into `transcriptRows`) of the segment currently under the playhead. Drives highlight.
    @State private var activeRowIndex: Int?
    /// Measured width of the transcript bubble container; drives relative bubble max-width (MAJOR-1).
    @State private var bubbleContainerWidth: CGFloat = 0

    /// Reactive mirror of MeetingRecorder.isRecording so playback disables while a recording runs
    /// (prevents history audio bleeding into the live recording).
    private var isAnyRecordingActive: Bool { MeetingRecorder.shared.hasActiveMeetingLifecycle }

    // —— AI minutes regenerate (cancel-on-leave; mirrors VoiceMemo organizeTask) ——
    @State private var isSummarizing = false
    @State private var summarizeError: String?
    @State private var summarizeTask: Task<Void, Never>?
    /// Transient "✓ 已更新 · 刚刚" confirmation after a successful (re)generate.
    @State private var showSummaryUpdated = false

    // —— Speaker diarization (transient state; non-blocking; cancel-on-leave) ——
    @StateObject private var diarization = MeetingDiarizationModel()
    /// Roster sheet (管理说话人).
    @State private var showRoster = false
    /// Speaker id whose rename popover is open (nil = closed).
    @State private var renamingSpeaker: String?
    @State private var renameDraft = ""
    /// Guards an auto-identify trigger to once per view-instance (never reset; a fresh open re-attempts).
    @State private var didAttemptAutoIdentify = false
    /// Re-diarize confirmation (only shown when speakers already exist — re-clustering may change
    /// numbering/count and existing labels may follow a different person).
    @State private var showRediarizeConfirm = false

    /// Derived: has at least 8 chars of transcript (the minimum to bother summarizing).
    private var hasTranscriptContent: Bool {
        guard let m = meeting else { return false }
        return m.fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines).count >= 8
    }

    /// Derived stale flag: transcript was flushed meaningfully after the summary was generated
    /// (2s epsilon tolerates the normal "flush transcript then write summary" ordering). Prompt-only.
    private var isStale: Bool {
        guard let m = meeting, let summary = m.summary, let flushed = m.lastFlushedAt else { return false }
        return flushed > summary.generatedAt.addingTimeInterval(2)
    }

    /// Derived: this meeting is still being recorded / finalized (e.g. opened from the list while a
    /// recording is in progress). Summarizing a still-growing transcript is disallowed (§4).
    private var isLiveRecording: Bool {
        meeting?.status == .recording || meeting?.status == .finalizing
    }

    /// Derived: regenerate/generate entries are usable only when not already running, the meeting is
    /// not still recording, transcript is long enough, and the LLM is configured.
    private var canRegenerate: Bool {
        !isSummarizing && !isLiveRecording && hasTranscriptContent && LLMService.shared.isConfigured
    }

    /// Whether diarization is configured (endpoint resolves) — disables the trigger when not.
    private var diarizationConfigured: Bool {
        (try? DiarizationService.validatedConfig()) != nil
    }

    /// Whether this meeting has a usable audio file (diarization needs the WAV/CAF to align).
    private var hasAudioFile: Bool {
        guard let m = meeting else { return false }
        return MeetingStorage.shared.audioFileURL(for: m) != nil
    }

    /// Diarization trigger preconditions: not running, not recording, has ≥1 segment, has audio,
    /// endpoint configured. Mirrors the summary-regenerate gating idiom.
    private var canDiarize: Bool {
        guard let m = meeting else { return false }
        return !diarization.isRunning && !isLiveRecording
            && !m.segments.isEmpty && hasAudioFile && diarizationConfigured
    }

    private var hasSpeakers: Bool { meeting?.hasSpeakerLabels ?? false }

    private func startDiarization() {
        guard canDiarize else { return }
        diarization.run(meetingID: meetingId)
    }

    /// Entry point for the user-initiated 识别/重新识别 action. First-time identify runs immediately;
    /// re-identify (speakers already exist) first asks for confirmation because re-clustering can
    /// change speaker numbering/count and existing custom labels may follow a different person.
    private func triggerDiarization() {
        guard canDiarize else { return }
        if hasSpeakers {
            showRediarizeConfirm = true
        } else {
            startDiarization()
        }
    }

    /// Optional auto-identify: when `diarizationAutoIdentify` is on and this completed meeting was
    /// never diarized, kick off one diarization run (same flow, non-blocking). Once per view instance.
    /// Loop-guarded twice: `didAttemptAutoIdentify` (set before triggering) blocks the `.meetingDidUpdate`
    /// re-entry, and `!hasSpeakers` blocks re-running after a successful merge.
    private func maybeAutoIdentify() {
        guard !didAttemptAutoIdentify else { return }
        guard UserDefaults.standard.bool(forKey: "diarizationAutoIdentify") else { return }
        guard !hasSpeakers, canDiarize else { return }
        didAttemptAutoIdentify = true
        startDiarization()
    }

    var body: some View {
        Group {
            if let meeting = meeting {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        headerSection(meeting)

                        // Audio area: render whenever the meeting *should* have audio (URL exists)
                        // OR loading produced an unavailable state — so a damaged file gets an
                        // explicit "unavailable" card instead of a silently missing player.
                        if MeetingStorage.shared.audioFileURL(for: meeting) != nil
                            || audio.loadState != .none {
                            audioArea
                        }

                        summaryArea(meeting)

                        transcriptSection(meeting)
                    }
                    .padding(24)
                }
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Menu {
                            Button {
                                regenerateSummary()
                            } label: {
                                Label(meeting.summary == nil ? "生成 AI 摘要" : "重新生成摘要",
                                      systemImage: meeting.summary == nil
                                        ? "sparkles.rectangle.stack" : "arrow.clockwise")
                            }
                            .disabled(!canRegenerate)

                            if isSummarizing {
                                Button(role: .cancel) {
                                    summarizeTask?.cancel()
                                } label: {
                                    Label("取消生成", systemImage: "xmark.circle")
                                }
                            }
                        } label: {
                            Label("AI 纪要", systemImage: "sparkles")
                        }
                        .help("AI 会议纪要")
                        .accessibilityLabel("AI 会议纪要操作")
                    }

                    ToolbarItem(placement: .automatic) {
                        Menu {
                            Button {
                                triggerDiarization()
                            } label: {
                                Label(hasSpeakers ? "重新识别说话人" : "识别说话人",
                                      systemImage: hasSpeakers ? "arrow.clockwise" : "person.wave.2")
                            }
                            .disabled(!canDiarize)

                            if diarization.isRunning {
                                Button(role: .cancel) {
                                    diarization.cancel()
                                } label: {
                                    Label("取消识别", systemImage: "xmark.circle")
                                }
                            }

                            if hasSpeakers {
                                Divider()
                                Button {
                                    showRoster = true
                                } label: {
                                    Label("管理说话人…", systemImage: "person.2.wave.2")
                                }
                                .disabled(isLiveRecording)
                            }
                        } label: {
                            Label("说话人", systemImage: "person.2.wave.2")
                        }
                        .help("识别并管理说话人")
                        .accessibilityLabel("说话人识别操作")
                    }

                    ToolbarItemGroup(placement: .automatic) {
                        Button { copyTranscript(meeting) } label: {
                            Label("复制转写", systemImage: "doc.on.doc")
                        }
                        .help("复制转写全文（仅转写，不含纪要）")
                        .accessibilityLabel("复制转写全文")

                        exportMenu(meeting)

                        Button(role: .destructive) { showDeleteAlert = true } label: {
                            Label("删除", systemImage: "trash")
                        }
                        // Never delete an actively recording / finalizing meeting — its recorder is
                        // still writing the directory (BLOCKER B1 / read-only snapshot E4).
                        .disabled(isLiveRecording)
                        .help(isLiveRecording ? "录音进行中，无法删除" : "删除会议")
                        .accessibilityLabel("删除会议")
                    }
                }
                .alert("确认删除", isPresented: $showDeleteAlert) {
                    Button("取消", role: .cancel) {}
                    Button("删除", role: .destructive) { deleteMeeting(meeting) }
                } message: {
                    Text("删除后无法恢复，确定要删除此会议吗？")
                }
                .alert("删除失败", isPresented: $showDeleteError) {
                    Button("好", role: .cancel) { deleteErrorMessage = nil }
                } message: {
                    Text(deleteErrorMessage ?? "无法删除该会议，请稍后再试。")
                }
                .alert("重新识别说话人？", isPresented: $showRediarizeConfirm) {
                    Button("取消", role: .cancel) {}
                    Button("重新识别", role: .destructive) { startDiarization() }
                } message: {
                    Text("重新识别会重新划分说话人，编号与人数可能变化；你已命名的说话人名称会尽量保留，但若划分结果不同，名称可能对应到不同的人，请重跑后核对。")
                }
                .overlay(alignment: .top) {
                    if showCopied {
                        copiedToast
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    VStack(alignment: .trailing, spacing: 8) {
                        if isSummarizing {
                            generatingCapsule
                        }
                        diarizationCapsule
                    }
                    .padding(20)
                }
                .sheet(isPresented: $showRoster) {
                    if let m = self.meeting {
                        SpeakerRosterSheet(
                            meeting: m,
                            isLiveRecording: isLiveRecording,
                            diarizationRunning: diarization.isRunning,
                            canDiarize: canDiarize,
                            onRename: { spk, name in renameSpeaker(spk, to: name) },
                            onRediarize: { showRoster = false; triggerDiarization() },
                            onSeek: { t in audio.seekAndPlay(to: t) }
                        )
                    }
                }
            } else {
                VStack {
                    Image(systemName: "doc.text")
                        .font(.system(size: 48))
                        .foregroundStyle(.tertiary)
                    Text("会议已删除或无法加载")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { loadMeeting() }
        .onDisappear {
            audio.teardown()
            // cancel-on-leave: a regenerate left running in a closed window has no side effects
            // (no disk write, old summary preserved). Mirrors VoiceMemo organizeTask?.cancel().
            summarizeTask?.cancel()
            summarizeTask = nil
            // Same cancel-on-leave discipline for diarization (no disk side effect if it was mid-run).
            diarization.cancel()
        }
        // Cross-window refresh: another window (re)generated the summary / edited the title for THIS
        // meeting → reload data only, preserving playback progress (don't reload the player).
        .onReceive(NotificationCenter.default.publisher(for: .meetingDidUpdate)) { note in
            if (note.object as? UUID) == meetingId { reloadMeetingPreservingPlayback() }
        }
        // Another window deleted this meeting → tear down playback and show the empty placeholder.
        .onReceive(NotificationCenter.default.publisher(for: .meetingDidDelete)) { note in
            if (note.object as? UUID) == meetingId {
                audio.teardown()
                meeting = nil
            }
        }
    }

    // MARK: - Header

    private func headerSection(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Editable title
            if editingTitle {
                HStack {
                    TextField("会议标题", text: $titleText)
                        .textFieldStyle(.roundedBorder)
                        .font(.title2.bold())
                        .onSubmit { saveTitle() }
                    Button("保存") { saveTitle() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("取消") { editingTitle = false }
                        .controlSize(.small)
                }
            } else {
                HStack {
                    Text(meeting.title.isEmpty ? "未命名会议" : meeting.title)
                        .font(.title2.bold())
                    // Title editing is disabled while the meeting is still being recorded /
                    // finalized — editing a still-growing recording races the recorder's autosave
                    // and is semantically wrong (read-only snapshot E4 / M1).
                    if !isLiveRecording {
                        Button {
                            titleText = meeting.title
                            editingTitle = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("编辑标题")
                        .accessibilityLabel("编辑标题")
                    }
                }
            }

            // Read-only snapshot banner: this meeting is still being recorded; the browse detail only
            // shows what has been flushed to disk so far (M1 / E4). The live record window has the
            // full real-time transcript.
            if isLiveRecording {
                Label("正在录音，这里仅显示已保存的内容；完整实时记录请见录音窗",
                      systemImage: "record.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("此会议正在录音中，这里仅显示已保存的内容，完整实时记录请见录音窗")
            }

            HStack(spacing: 16) {
                Label(meeting.dateFormatted, systemImage: "calendar")
                Label(meeting.durationFormatted, systemImage: "clock")
                Label("\(meeting.wordCount)字", systemImage: "character.cursor.ibeam")
                Label("\(meeting.segments.count)段", systemImage: "text.alignleft")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            // Interrupted-session knowledge banner (R1 orphan recovered to .interrupted): content is
            // preserved, the session just wasn't cleanly finished. Mirrors the list-cell capsule
            // wording + glyph (MINOR-1/MINOR-2): "录制中断 · 内容已保留" + arrow.uturn.backward.circle
            // (recovery framing, not a warning triangle — the triangle is reserved for real warnings
            // like the autosave-failure / failed-segment cases).
            if meeting.status == .interrupted {
                Label("录制中断 · 内容已保留", systemImage: "arrow.uturn.backward.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("录制中断，内容已保留")
            }

            // Failed-segment honesty banner (UI MAJOR-1): some audio was queued for ASR but never
            // transcribed — real, unrecoverable transcript loss. This MUST stay visible even after a
            // good summary converges the status, so it is keyed on `hasFailedSegments`, not status.
            if meeting.hasFailedSegments {
                Label("有 \(meeting.failedSegmentCount ?? 0) 段音频未能识别，转写可能不完整",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityLabel("有 \(meeting.failedSegmentCount ?? 0) 段音频未能识别，转写可能不完整")
            }

            Divider()
        }
    }

    // MARK: - Audio Player

    @ViewBuilder
    private var audioArea: some View {
        switch audio.loadState {
        case .ready:
            audioPlayerSection
        case .unavailable(let reason):
            audioUnavailableCard(reason)
        case .none:
            EmptyView()
        }
    }

    private func audioUnavailableCard(_ reason: String) -> some View {
        Label("录音文件不可用：\(reason)（录制中断）", systemImage: "waveform.slash")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.quaternary.opacity(0.5))
            .cornerRadius(8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("录音文件不可用，\(reason)，录制中断")
    }

    private var audioPlayerSection: some View {
        let recordingActive = isAnyRecordingActive
        return VStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { audio.currentTime },
                    set: { audio.seek(to: $0) }
                ),
                in: 0...max(audio.duration, 1)
            )
            .disabled(recordingActive)
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(formatTime(audio.currentTime)) / \(formatTime(audio.duration))")

            HStack {
                Text(formatTime(audio.currentTime))
                    .font(.caption.monospacedDigit())
                    .frame(width: 50, alignment: .leading)

                Spacer()

                Button { audio.skip(-10) } label: {
                    Image(systemName: "gobackward.10").font(.title3)
                }
                .buttonStyle(.plain)
                .help("后退 10 秒")
                .accessibilityLabel("后退 10 秒")

                Button { audio.togglePlayPause() } label: {
                    Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(audio.isPlaying ? "暂停" : "播放")
                .accessibilityLabel(audio.isPlaying ? "暂停" : "播放")

                Button { audio.skip(10) } label: {
                    Image(systemName: "goforward.10").font(.title3)
                }
                .buttonStyle(.plain)
                .help("前进 10 秒")
                .accessibilityLabel("前进 10 秒")

                Button { audio.cycleRate() } label: {
                    Text(rateLabel(audio.rate))
                        .font(.caption.monospacedDigit())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("播放速度")
                .accessibilityLabel("播放速度 \(rateLabel(audio.rate))")
                .accessibilityHint("双击循环切换 0.75 至 2 倍速")

                Spacer()

                Text(formatTime(audio.duration))
                    .font(.caption.monospacedDigit())
                    .frame(width: 50, alignment: .trailing)
            }
            .disabled(recordingActive)

            if recordingActive {
                Text("录音进行中，暂不可回放历史录音")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .background(.quaternary.opacity(0.5))
        .cornerRadius(8)
    }

    private func rateLabel(_ r: Float) -> String {
        // 1.0 → "1×", 0.75 → "0.75×"
        if r == r.rounded() { return "\(Int(r))×" }
        return "\(String(format: "%g", r))×"
    }

    // MARK: - Summary (state router: done/stale → section, generating-no-summary → placeholder,
    //         none → placeholder). Old summary stays on screen during regenerate (atomic replace).

    @ViewBuilder
    private func summaryArea(_ meeting: Meeting) -> some View {
        if let summary = meeting.summary {
            summarySection(summary)
                .transition(.opacity)
        } else {
            // First-generate (none) AND generating-no-summary both route through the same
            // placeholder. Its `summaryHeader` regenerate control turns into a ProgressView while
            // `isSummarizing`, and the bottom-right capsule is the single process indicator —
            // no duplicate "正在生成" card (UI MAJOR-2 / MINOR-1).
            noSummaryPlaceholder
        }
    }

    private func summarySection(_ summary: MeetingSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            summaryHeader

            if let error = summarizeError {
                summaryErrorBar(error)
            }

            if isStale && !isSummarizing {
                staleHint
            }

            overviewBlock(summary)

            if !summary.keyPoints.isEmpty { keyPointsBlock(summary) }
            if !summary.decisions.isEmpty { decisionsBlock(summary) }
            if !summary.actionItems.isEmpty { actionItemsBlock(summary) }
            if !summary.followUps.isEmpty { followUpsBlock(summary) }

            HStack(spacing: 6) {
                Spacer()
                if showSummaryUpdated {
                    Label("已更新 · 刚刚", systemImage: "checkmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.green)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.quaternary)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                }
                Text("由 \(summary.model) 生成")
                    .font(.caption2)
                    .foregroundStyle(.quaternary)
            }
        }
        .padding()
        .background(.quaternary.opacity(0.5))
        .cornerRadius(8)
    }

    // MARK: Summary header (title + regenerate control)

    private var summaryHeader: some View {
        HStack {
            Label("会议摘要", systemImage: "sparkles").font(.headline)
            Spacer()
            Button {
                regenerateSummary()
            } label: {
                if isSummarizing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise").foregroundStyle(.purple)
                }
            }
            .buttonStyle(.plain)
            .disabled(!canRegenerate)
            .help("重新生成摘要")
            .accessibilityLabel("重新生成摘要")
            .accessibilityHint("使用 AI 重新生成会议摘要并同步更新标题")
            .accessibilityIdentifier("MeetingResummarizeButton")
        }
    }

    // MARK: Summary sub-blocks (independent subviews — R3 will attach per-section copy/export here)

    private func overviewBlock(_ summary: MeetingSummary) -> some View {
        Text(summary.overview)
            .font(.body)
            .textSelection(.enabled)
    }

    private func keyPointsBlock(_ summary: MeetingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("要点").font(.subheadline.bold())
            ForEach(summary.keyPoints, id: \.self) { point in
                HStack(alignment: .top, spacing: 8) {
                    Circle().fill(.blue).frame(width: 6, height: 6).padding(.top, 6)
                    Text(point).font(.subheadline).textSelection(.enabled)
                }
            }
        }
    }

    private func decisionsBlock(_ summary: MeetingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("决定事项").font(.subheadline.bold())
            ForEach(summary.decisions, id: \.self) { decision in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.square.fill").foregroundStyle(.green).font(.caption)
                    Text(decision).font(.subheadline).textSelection(.enabled)
                }
            }
        }
    }

    private func actionItemsBlock(_ summary: MeetingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("行动项").font(.subheadline.bold())
            ForEach(summary.actionItems) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.description).font(.subheadline).textSelection(.enabled)
                    HStack(spacing: 8) {
                        if let assignee = item.assignee {
                            assigneeChip(assignee)
                        }
                        if let deadline = item.deadline {
                            Label(deadline, systemImage: "calendar").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(actionItemA11yLabel(item))
            }
        }
    }

    private func followUpsBlock(_ summary: MeetingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("待跟进").font(.subheadline.bold())
            ForEach(summary.followUps, id: \.self) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "questionmark.circle").foregroundStyle(.orange).font(.caption)
                    Text(item).font(.subheadline).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: Source-anchored assignee chip (我 = green mic.fill / 对方 = blue speaker.wave.2.fill)

    private enum AssigneeKind { case me, other, plain }

    private func classifyAssignee(_ assignee: String) -> AssigneeKind {
        let lower = assignee.lowercased()
        if assignee.contains("我") || assignee.contains("自己") || lower.contains("mic") {
            return .me
        }
        if assignee.contains("对方") || assignee.contains("客户") || lower.contains("system") {
            return .other
        }
        return .plain
    }

    @ViewBuilder
    private func assigneeChip(_ assignee: String) -> some View {
        switch classifyAssignee(assignee) {
        case .me:
            chip(text: "我", symbol: "mic.fill", color: .green)
        case .other:
            chip(text: "对方", symbol: "speaker.wave.2.fill", color: .blue)
        case .plain:
            Label(assignee, systemImage: "person").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func chip(text: String, symbol: String, color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }

    private func actionItemA11yLabel(_ item: ActionItem) -> String {
        var parts = [item.description]
        if let a = item.assignee {
            switch classifyAssignee(a) {
            case .me: parts.append("负责人：我")
            case .other: parts.append("负责人：对方")
            case .plain: parts.append("负责人：\(a)")
            }
        }
        if let d = item.deadline { parts.append("截止：\(d)") }
        return parts.joined(separator: "，")
    }

    // MARK: Placeholders / status pieces

    private var noSummaryPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            summaryHeader

            if let error = summarizeError {
                summaryErrorBar(error)
            }

            if isSummarizing {
                // First-generate in progress: header shows the ProgressView; the bottom-right
                // capsule carries the (cancellable) process indicator. Just a low-key line here —
                // no second spinner, no duplicate purple card (UI MAJOR-2 / MINOR-1).
                Text("正在生成纪要…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else if isLiveRecording {
                Text("录音进行中，结束后可生成纪要")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if meeting?.status == .failed && (meeting?.segments.isEmpty ?? true) {
                Text("识别失败，无可用转写")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if !LLMService.shared.isConfigured {
                Text("未配置 AI 服务，请在设置中填写 base_url 与 api_key")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if !hasTranscriptContent {
                Text("转写内容过短，暂不生成纪要")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("暂无摘要")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    regenerateSummary()
                } label: {
                    Label("生成 AI 摘要", systemImage: "sparkles.rectangle.stack")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canRegenerate)
                .help("生成 AI 会议摘要")
                .accessibilityLabel("生成 AI 摘要")
                .accessibilityHint("使用 AI 根据转写生成会议摘要")
            }
        }
        .padding()
        .background(.quaternary.opacity(0.5))
        .cornerRadius(8)
    }

    private var generatingCapsule: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在生成纪要…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("取消") { summarizeTask?.cancel() }
                .buttonStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(.purple)
                .accessibilityLabel("取消生成纪要")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("摘要生成中")
        .accessibilityAddTraits(.isStaticText)
    }

    // MARK: - Diarization progress capsule (mirrors generatingCapsule)

    @ViewBuilder
    private var diarizationCapsule: some View {
        switch diarization.phase {
        case .running:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在识别说话人…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("取消") { diarization.cancel() }
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(.purple)
                    .accessibilityLabel("取消识别说话人")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("说话人识别中")
            .accessibilityAddTraits(.isStaticText)
        case .done(let count):
            let label = count >= 2 ? "识别完成 · \(count) 位说话人"
                : (count == 1 ? "识别完成 · 仅 1 位说话人" : "未检测到可识别的语音")
            Label(label, systemImage: count >= 1 ? "checkmark.circle" : "info.circle")
                .font(.subheadline)
                .foregroundStyle(count >= 1 ? .green : .secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .transition(.opacity)
                .accessibilityHidden(true)
        case .idle, .failed:
            EmptyView()
        }
    }

    /// Error bar for a failed diarization job — twin of `summaryErrorBar`.
    private func diarizationErrorBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.orange)
            Spacer()
            Button("重试") { triggerDiarization() }
                .controlSize(.small)
                .disabled(!canDiarize)
        }
        .padding(8)
        .background(Color.orange.opacity(0.08))
        .cornerRadius(8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("说话人识别失败，\(message)，双击重试")
    }

    /// Persist a speaker rename (empty/whitespace → delete key → revert to default). Mirrors saveTitle.
    private func renameSpeaker(_ spk: String, to raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = MeetingStorage.shared.updateMeeting(id: meetingId) { m in
            var names = m.speakerNames ?? [:]
            if trimmed.isEmpty {
                names[spk] = nil
            } else {
                names[spk] = trimmed
            }
            m.speakerNames = names.isEmpty ? nil : names
        }
        if let updated {
            meeting = updated
            transcriptRows = Self.makeTranscriptRows(updated)
        }
        NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingId)
    }

    private func summaryErrorBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.orange)
            Spacer()
            Button("重试") { regenerateSummary() }
                .controlSize(.small)
                .disabled(!canRegenerate)
        }
        .padding(8)
        .background(Color.orange.opacity(0.08))
        .cornerRadius(8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("纪要生成失败，\(message)，双击重试")
    }

    private var staleHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("转写已更新，建议重新生成纪要")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("转写已更新，建议重新生成纪要")
    }

    // MARK: - Regenerate

    private func regenerateSummary() {
        guard !isSummarizing else { return }
        guard let current = MeetingStorage.shared.loadMeeting(id: meetingId) else {
            self.meeting = nil
            return
        }
        guard LLMService.shared.isConfigured,
              current.fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines).count >= 8 else {
            summarizeError = "未配置 AI 服务或转写内容过短"
            return
        }

        // Precedence: speaker attribution (person identity) is strictly more specific than source
        // (channel), so prefer the speaker-tagged transcript when ≥2 speakers exist; else fall back
        // to the existing source-tagged behavior; else plain. Never stack both label systems.
        let attribution: LLMService.SummaryAttribution
        let transcript: String
        if current.speakerCount > 1 {
            attribution = .speaker
            transcript = current.speakerTaggedTranscript
        } else if current.hasSourceLabels {
            attribution = .source
            transcript = current.sourceTaggedTranscript
        } else {
            attribution = .none
            transcript = current.fullTranscript
        }
        let transcriptSnapshot = current.fullTranscript  // race guard: only overwrite if unchanged
        let isDefaultTitle = current.title.isEmpty || current.title.hasPrefix("会议 ")
        let provider = LLMService.shared.configuredProvider

        summarizeError = nil
        isSummarizing = true
        summarizeTask?.cancel()
        summarizeTask = Task { @MainActor in
            do {
                async let titleTask = try? LLMService.shared.generateMeetingTitleAndTags(transcript: transcriptSnapshot)
                let newSummary: MeetingSummary
                if provider == .ollamaNative {
                    newSummary = try await LLMService.shared.summarizeMeeting(
                        transcript: transcript, attribution: attribution)
                } else {
                    newSummary = try await LLMService.shared.summarizeMeetingStreaming(
                        transcript: transcript, attribution: attribution) { _ in }
                }
                let newTitle = await titleTask?.title

                guard !Task.isCancelled else {
                    isSummarizing = false
                    summarizeTask = nil
                    return
                }

                // Atomic write-back (R1 primitive). NEVER write disk status .summarizing here —
                // that collides with launch reconcile.
                // OPEN-13: the race guard below can skip the mutation (transcript changed mid-
                // generate) while update still returns a non-nil loaded meeting. Track whether the
                // summary was ACTUALLY written so the "已更新 · 刚刚" confirmation only shows on a real
                // persist, never on a silently-skipped race/cancel.
                // MINOR-2 (R4 code review): use `updateMeetingResult` (not the swallowing
                // `updateMeeting`) so a disk-write FAILURE (disk full / perms) also suppresses the
                // false "已更新" — `didWriteSummary` is only honored when the outcome is `.written`.
                var didWriteSummary = false
                let outcome = MeetingStorage.shared.updateMeetingResult(id: meetingId) { m in
                    guard m.fullTranscript == transcriptSnapshot else { return }
                    m.summary = newSummary
                    if let t = newTitle, !t.isEmpty, isDefaultTitle,
                       (m.title.isEmpty || m.title.hasPrefix("会议 ")) {
                        m.title = t
                    }
                    // MAJOR-3: converge the status to `.completed` on a successful (re)generate.
                    // Previously only `.summarizing → .completed` was handled, so a `.failed`
                    // meeting that regenerated a perfectly good summary kept its red "失败" badge,
                    // and a recovered `.interrupted` meeting (content complete + now summarized)
                    // stayed flagged interrupted. Both should read as completed once a summary lands.
                    //
                    // UI MAJOR-1 (R4 review): a `.failed` meeting with `failedSegmentCount > 0` lost
                    // audio permanently — converging it to `.completed` would hide that. Gate
                    // `.failed`→`.completed` on `!m.hasFailedSegments` so a partial-failure meeting
                    // keeps its failed-segment indicator even after a good summary.
                    switch m.status {
                    case .summarizing, .interrupted:
                        m.status = .completed
                    case .failed:
                        if !m.hasFailedSegments { m.status = .completed }
                    default:
                        break
                    }
                    didWriteSummary = true
                }

                // Resolve the honest outcome: the mutate closure may have set `didWriteSummary`, but
                // a `.writeFailed` means nothing actually persisted, so a real persist requires BOTH
                // the closure to have run (race guard passed) AND the disk write to have succeeded.
                let persisted: Meeting?
                let summaryWritten: Bool
                switch outcome {
                case .written(let m):
                    persisted = m
                    summaryWritten = didWriteSummary
                case .notFound:
                    persisted = nil
                    summaryWritten = false
                case .writeFailed:
                    persisted = nil
                    summaryWritten = false
                    summarizeError = "纪要已生成，但保存失败（磁盘空间不足或权限问题），请重试。"
                }

                // Wrap the summary write-back so summaryArea's `.transition(.opacity)` actually
                // fires (generating → done fade-in). UI MAJOR-1.
                if let persisted {
                    withAnimation(.easeInOut(duration: 0.3)) { self.meeting = persisted }
                }
                isSummarizing = false
                summarizeTask = nil
                // OPEN-13 / MINOR-2: only confirm + broadcast when the summary was truly persisted.
                if summaryWritten {
                    withAnimation { showSummaryUpdated = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        withAnimation { showSummaryUpdated = false }
                    }
                    NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingId)
                }
            } catch is CancellationError {
                isSummarizing = false
                summarizeTask = nil  // silent: old summary preserved, nothing written
            } catch {
                isSummarizing = false
                summarizeTask = nil
                summarizeError = "纪要生成失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Transcript

    private func transcriptSection(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                sectionHeader("完整转写", icon: "doc.text")

                // Source legend (only when source labels exist) — helps users decode bubble colors.
                if meeting.hasSourceLabels {
                    HStack(spacing: 8) {
                        Label("对方", systemImage: "speaker.wave.2.fill")
                            .foregroundStyle(.blue)
                        Label("我", systemImage: "mic.fill")
                            .foregroundStyle(.green)
                        // 双方 (cross-talk / mixed) only appears in some meetings — show the grey
                        // legend entry only when a mixed bubble actually exists (MAJOR-2).
                        if transcriptRows.contains(where: { $0.source == .mixed }) {
                            Label("双方", systemImage: "person.2.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption2)
                    .accessibilityHidden(true)
                }

                // Speaker legend (dot + name per detected speaker, capped) when diarized.
                if meeting.hasSpeakerLabels {
                    speakerLegend(meeting)
                }

                Spacer()

                // Inline call-to-action: discoverable diarize trigger when no speakers yet.
                if !meeting.hasSpeakerLabels && !isLiveRecording && !meeting.segments.isEmpty {
                    if diarization.isRunning {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            startDiarization()
                        } label: {
                            Label("识别说话人", systemImage: "person.wave.2")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canDiarize)
                        .help(diarizeButtonHelp)
                        .accessibilityLabel("识别说话人")
                    }
                }

                // Manage roster button (when speakers exist).
                if meeting.hasSpeakerLabels {
                    Button { showRoster = true } label: {
                        Label("说话人", systemImage: "person.2.wave.2")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plain)
                    .disabled(isLiveRecording)
                    .help("管理说话人")
                    .accessibilityLabel("管理说话人")
                }

                Button {
                    withAnimation { showTranscript.toggle() }
                } label: {
                    Image(systemName: showTranscript ? "chevron.up" : "chevron.down")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help(showTranscript ? "折叠转写" : "展开转写")
                .accessibilityLabel(showTranscript ? "折叠转写" : "展开转写")
            }

            // Diarization error bar (twin of summaryErrorBar).
            if let err = diarization.errorMessage {
                diarizationErrorBar(err)
            }

            // Single-speaker note: diarized but only one speaker → no per-row pills (see makeRows).
            if meeting.hasSpeakerLabels && meeting.speakerCount == 1 {
                Text("本次仅识别到 1 位说话人")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if showTranscript {
                if transcriptRows.isEmpty {
                    Text("暂无转写内容")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollViewReader { proxy in
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(transcriptRows.enumerated()), id: \.element.id) { idx, row in
                                TranscriptBubbleView(
                                    row: row,
                                    isActive: idx == activeRowIndex,
                                    canSeek: audio.isAvailable && !isAnyRecordingActive,
                                    // Relative bubble width (~0.75 × container) so left(对方)/
                                    // right(我) alignment stays visually distinct at the common
                                    // ~472pt detail width and shrinks on narrow windows (MAJOR-1).
                                    containerWidth: bubbleContainerWidth,
                                    canEditSpeaker: !isLiveRecording && !diarization.isRunning,
                                    renamingSpeaker: $renamingSpeaker,
                                    renameDraft: $renameDraft,
                                    onSeek: { audio.seekAndPlay(to: row.startTime) },
                                    onCommitRename: { spk, name in renameSpeaker(spk, to: name) },
                                    onManageSpeakers: { showRoster = true }
                                )
                                .id(row.id)
                            }
                        }
                        .background(
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear { bubbleContainerWidth = geo.size.width }
                                    .onChange(of: geo.size.width) { _, w in bubbleContainerWidth = w }
                            }
                        )
                        .onChange(of: activeRowIndex) { _, newValue in
                            guard let i = newValue, audio.isPlaying, i < transcriptRows.count else { return }
                            withAnimation(.easeInOut(duration: 0.25)) {
                                proxy.scrollTo(transcriptRows[i].id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .padding()
        .background(.quaternary.opacity(0.5))
        .cornerRadius(8)
        // Recompute the active (highlighted) segment whenever the playhead advances.
        .onChange(of: audio.currentTime) { _, t in updateActiveRow(for: t) }
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
    }

    private var diarizeButtonHelp: String {
        if !diarizationConfigured { return "未配置说话人识别服务" }
        if !hasAudioFile { return "缺少音频文件，无法识别说话人" }
        return "识别说话人"
    }

    /// Compact speaker legend: dot + name per detected speaker, capped at 4 + "+N", opens roster.
    @ViewBuilder
    private func speakerLegend(_ meeting: Meeting) -> some View {
        let ids = meeting.detectedSpeakerIDs
        let shown = ids.prefix(4)
        let overflow = ids.count - shown.count
        Button { showRoster = true } label: {
            HStack(spacing: 8) {
                ForEach(Array(shown), id: \.self) { id in
                    HStack(spacing: 3) {
                        Circle()
                            .fill(SpeakerPalette.color(at: meeting.colorIndex(forSpeaker: id) ?? 0))
                            .frame(width: 6, height: 6)
                        Text(meeting.displayName(forSpeaker: id) ?? "")
                    }
                }
                if overflow > 0 {
                    Text("+\(overflow)").foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
        }
        .buttonStyle(.plain)
        .accessibilityHidden(true)
    }

    private func loadMeeting() {
        let id = meetingId
        Task.detached(priority: .userInitiated) {
            // OPEN-23: single-record decode instead of a full-table scan on every detail open.
            let m = MeetingStorage.shared.loadMeeting(id: id)
            let rows = m.map { Self.makeTranscriptRows($0) } ?? []
            let audioURL = m.flatMap { MeetingStorage.shared.audioFileURL(for: $0) }
            await MainActor.run {
                self.meeting = m
                self.transcriptRows = rows
                self.activeRowIndex = nil
                self.audio.load(url: audioURL)
                self.maybeAutoIdentify()
            }
        }
    }

    /// Cross-window refresh on `.meetingDidUpdate`: replace data + rows but DO NOT touch the audio
    /// player (preserve current playback position / state). Only reloads the player if the audio
    /// file URL changed (rare).
    private func reloadMeetingPreservingPlayback() {
        let id = meetingId
        let hadAudio = audio.loadState != .none
        Task.detached(priority: .userInitiated) {
            // OPEN-23: single-record decode instead of a full-table scan on every .meetingDidUpdate.
            let m = MeetingStorage.shared.loadMeeting(id: id)
            let rows = m.map { Self.makeTranscriptRows($0) } ?? []
            let audioURL = m.flatMap { MeetingStorage.shared.audioFileURL(for: $0) }
            await MainActor.run {
                self.meeting = m
                self.transcriptRows = rows
                // Only (re)load the player if it wasn't loaded yet (don't interrupt active playback).
                if !hadAudio {
                    self.audio.load(url: audioURL)
                }
            }
        }
    }

    /// Off-main flatten: sort segments by index, compute change-only source-label flags + time
    /// labels into equatable `TranscriptRow`s for LazyVStack. Pure + nonisolated.
    nonisolated private static func makeTranscriptRows(_ meeting: Meeting) -> [TranscriptRow] {
        let sorted = meeting.segments.sorted { $0.index < $1.index }
        // Single speaker isn't worth a per-row pill (it would label every line) — suppress pills then.
        let showSpeakers = meeting.speakerCount >= 2
        // Per-speaker segment counts (for the rename-popover "\(count) 段" caption).
        var speakerCounts: [String: Int] = [:]
        for seg in sorted { if let s = seg.speaker, s != "unknown" { speakerCounts[s, default: 0] += 1 } }
        let customNames = meeting.speakerNames ?? [:]
        var rows: [TranscriptRow] = []
        var lastSource: TranscriptSource? = nil
        var lastSpeaker: String?? = nil   // double-optional: distinguishes "not yet set" from "nil speaker"
        for seg in sorted {
            let showLabel = (seg.source != lastSource)
            // Normalize "unknown" → nil so a run of unlabeled rows shows nothing.
            let effSpeaker: String? = (showSpeakers && seg.speaker != "unknown") ? seg.speaker : nil
            let showSpk = (lastSpeaker == nil) ? (effSpeaker != nil) : (effSpeaker != lastSpeaker!)
            let name = effSpeaker.flatMap { meeting.displayName(forSpeaker: $0) }
            let colorIdx = effSpeaker.flatMap { meeting.colorIndex(forSpeaker: $0) }
            rows.append(TranscriptRow(
                id: seg.id,
                segmentIndex: seg.index,
                timeLabel: "\(Self.clock(seg.startTime)) - \(Self.clock(seg.endTime))",
                startTime: seg.startTime,
                endTime: seg.endTime,
                source: seg.source,
                showSourceLabel: showLabel,
                text: seg.text,
                speaker: effSpeaker,
                speakerName: name,
                speakerColorIndex: colorIdx,
                showSpeakerLabel: effSpeaker != nil && showSpk,
                speakerSegmentCount: effSpeaker.flatMap { speakerCounts[$0] } ?? 0,
                speakerHasCustomName: effSpeaker.map { customNames[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false } ?? false
            ))
            lastSource = seg.source
            lastSpeaker = .some(effSpeaker)
        }
        return rows
    }

    nonisolated private static func clock(_ time: TimeInterval) -> String {
        let total = max(0, Int(time))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Active-segment lookup for the playhead. Binary search over the (sorted) rows; falls back to
    /// the row whose [start,end) contains `t`, else the latest row whose start <= t.
    private func updateActiveRow(for t: TimeInterval) {
        guard !transcriptRows.isEmpty else {
            if activeRowIndex != nil { activeRowIndex = nil }
            return
        }
        let idx = Self.activeIndex(in: transcriptRows, at: t)
        if idx != activeRowIndex { activeRowIndex = idx }
    }

    /// Binary search: largest index whose startTime <= t, refined to nil if t precedes all rows.
    nonisolated static func activeIndex(in rows: [TranscriptRow], at t: TimeInterval) -> Int? {
        guard !rows.isEmpty else { return nil }
        if t < rows[0].startTime { return nil }
        var lo = 0, hi = rows.count - 1, candidate = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if rows[mid].startTime <= t {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return candidate
    }

    private func saveTitle() {
        let newTitle = titleText
        let updated = MeetingStorage.shared.updateMeeting(id: meetingId) { m in
            m.title = newTitle
        }
        if let updated { meeting = updated }
        editingTitle = false
        // Let the list (and any other detail) refresh its title.
        NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingId)
    }

    /// Delete with honest failure handling: release the audio handle first, then remove the dir. On
    /// success notify the list to drop the row; on failure surface an error and KEEP the meeting
    /// on screen (no fake "deleted" — design §5 E11). Gated upstream by `isLiveRecording` (B1/E4).
    private func deleteMeeting(_ meeting: Meeting) {
        audio.teardown()
        do {
            try MeetingStorage.shared.deleteMeeting(meeting)
        } catch {
            // Reload the player best-effort so the view stays usable after a failed delete.
            audio.load(url: MeetingStorage.shared.audioFileURL(for: meeting))
            deleteErrorMessage = "无法删除会议：\(error.localizedDescription)"
            showDeleteError = true
            return
        }
        self.meeting = nil
        NotificationCenter.default.post(name: .meetingDidDelete, object: meetingId)
    }

    private func copyTranscript(_ meeting: Meeting) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(meeting.fullTranscript, forType: .string)
        presentToast("已复制转写全文")
    }

    private func presentToast(_ text: String) {
        toastText = text
        withAnimation { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { showCopied = false }
        }
    }

    // MARK: - Export menu

    @ViewBuilder
    private func exportMenu(_ meeting: Meeting) -> some View {
        let hasSummary = meeting.summary != nil
        let hasTranscript = !meeting.segments.isEmpty
        let hasContent = hasSummary || hasTranscript
        let hasAudio = MeetingStorage.shared.audioFileURL(for: meeting) != nil

        Menu {
            Button {
                MeetingExportCoordinator.copyToClipboard(meeting: meeting)
                presentToast("已复制全文（含纪要）")
            } label: {
                Label("复制全文（含纪要）", systemImage: "doc.on.clipboard")
            }
            .disabled(!hasContent)

            Divider()

            Button { runExport(meeting, .plainText) } label: {
                Label("导出为纯文本 (.txt)", systemImage: "doc.plaintext")
            }
            .disabled(!hasContent)

            Button { runExport(meeting, .markdown) } label: {
                Label("导出为 Markdown (.md)", systemImage: "doc.richtext")
            }
            .disabled(!hasContent)

            Button { runExport(meeting, .docx) } label: {
                Label("导出为 Word (.docx)", systemImage: "doc")
            }
            .disabled(!hasContent)

            Divider()

            Button { runAudioExport(meeting) } label: {
                Label("导出音频…", systemImage: "waveform")
            }
            .disabled(!hasAudio)
        } label: {
            Label("导出", systemImage: "square.and.arrow.up")
        }
        .help("导出会议")
        .accessibilityLabel("导出会议")
    }

    private func runExport(_ meeting: Meeting, _ format: ExportFormat) {
        MeetingExportCoordinator.presentSavePanel(
            meeting: meeting,
            format: format,
            includeSummary: true,
            includeTranscript: true,
            anchorWindow: NSApp.keyWindow
        ) { result in
            switch result {
            case .success: presentToast("已导出")
            case .failure(let err): MeetingExportCoordinator.presentError(err, anchorWindow: NSApp.keyWindow)
            }
        }
    }

    private func runAudioExport(_ meeting: Meeting) {
        MeetingExportCoordinator.presentAudioSavePanel(meeting: meeting, anchorWindow: NSApp.keyWindow) { result in
            switch result {
            case .success: presentToast("已导出音频")
            case .failure(let err): MeetingExportCoordinator.presentError(err, anchorWindow: NSApp.keyWindow)
            }
        }
    }

    private var copiedToast: some View {
        Text(toastText)
            .font(.subheadline.bold())
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.ultraThickMaterial)
            .cornerRadius(8)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.easeInOut, value: showCopied)
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let m = Int(time) / 60
        let s = Int(time) % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Transcript Row Model (off-main flattened, equatable for LazyVStack diffing)

struct TranscriptRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let segmentIndex: Int
    let timeLabel: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let source: TranscriptSource
    /// Only show the source chip + timestamp header when source changed vs. the previous row.
    let showSourceLabel: Bool
    let text: String
    /// Speaker id ("spk_0") for this row; nil = no speaker (legacy / unknown / single-speaker / never diarized).
    let speaker: String?
    /// Resolved display name ("说话人 1" / "张三"); nil when no pill should render.
    let speakerName: String?
    /// Palette index for the speaker dot color; nil when no pill.
    let speakerColorIndex: Int?
    /// Change-only de-dup: show the speaker pill only on the first row of each same-speaker run.
    let showSpeakerLabel: Bool
    /// Total segment count attributed to this speaker (for the rename-popover caption "\(count) 段").
    let speakerSegmentCount: Int
    /// Whether this speaker currently has a user-set custom name (drives the "清除自定义名称" affordance).
    let speakerHasCustomName: Bool

    init(id: UUID, segmentIndex: Int, timeLabel: String, startTime: TimeInterval,
         endTime: TimeInterval, source: TranscriptSource, showSourceLabel: Bool, text: String,
         speaker: String? = nil, speakerName: String? = nil, speakerColorIndex: Int? = nil,
         showSpeakerLabel: Bool = false, speakerSegmentCount: Int = 0,
         speakerHasCustomName: Bool = false) {
        self.id = id
        self.segmentIndex = segmentIndex
        self.timeLabel = timeLabel
        self.startTime = startTime
        self.endTime = endTime
        self.source = source
        self.showSourceLabel = showSourceLabel
        self.text = text
        self.speaker = speaker
        self.speakerName = speakerName
        self.speakerColorIndex = speakerColorIndex
        self.showSpeakerLabel = showSpeakerLabel
        self.speakerSegmentCount = speakerSegmentCount
        self.speakerHasCustomName = speakerHasCustomName
    }
}

// MARK: - Chat-style Transcript Bubble

/// One transcript segment rendered chat-style. Source decides alignment + color:
/// 我 = right green `mic.fill` / 对方 = left blue `speaker.wave.2.fill` / 双方 = left grey
/// `person.2.fill` / unknown = plain left text (zero regression for old meetings).
/// Tap-to-seek: EVERY row carries a tappable `[mm:ss]` timestamp (M3) so legacy / consecutive
/// same-source rows are seekable too — the seek entry no longer lives only on the source-change
/// header. The source chip still shows only on source change (change-only header). The seek button
/// is kept off the body to avoid fighting `.textSelection`.
private struct TranscriptBubbleView: View, Equatable {
    let row: TranscriptRow
    let isActive: Bool
    let canSeek: Bool
    /// Width of the bubble container; bubble caps at ~0.75 × this (relative width, MAJOR-1).
    let containerWidth: CGFloat
    /// Whether the speaker pill is editable (false while recording / diarizing).
    let canEditSpeaker: Bool
    /// Which speaker's rename popover is open (shared @State in the parent).
    @Binding var renamingSpeaker: String?
    @Binding var renameDraft: String
    let onSeek: () -> Void
    let onCommitRename: (String, String) -> Void
    let onManageSpeakers: () -> Void

    static func == (lhs: TranscriptBubbleView, rhs: TranscriptBubbleView) -> Bool {
        lhs.row == rhs.row && lhs.isActive == rhs.isActive && lhs.canSeek == rhs.canSeek
            && lhs.containerWidth == rhs.containerWidth && lhs.canEditSpeaker == rhs.canEditSpeaker
    }

    private var isMe: Bool { row.source == .microphone }

    private var sourceColor: Color {
        switch row.source {
        case .microphone: return .green
        case .system:     return .blue
        case .mixed:      return .secondary
        case .unknown:    return .primary
        }
    }

    private var sourceSymbol: String {
        switch row.source {
        case .microphone: return "mic.fill"
        case .system:     return "speaker.wave.2.fill"
        case .mixed:      return "person.2.fill"
        case .unknown:    return ""
        }
    }

    private var bubbleBackground: Color {
        switch row.source {
        case .microphone: return Color.green.opacity(0.14)
        case .system:     return Color.blue.opacity(0.14)
        case .mixed:      return Color.gray.opacity(0.12)
        case .unknown:    return .clear
        }
    }

    /// Relative bubble cap: ~0.75 × container, clamped to [200, 460]. The left/right offset is the
    /// whole point of the chat layout — keep visible whitespace on the opposite side.
    private var bubbleMaxWidth: CGFloat {
        guard containerWidth > 0 else { return 460 }
        return min(max(containerWidth * 0.75, 200), 460)
    }

    /// Whether THIS row's pill popover is open.
    private var isRenamingThis: Bool {
        guard let spk = row.speaker else { return false }
        return renamingSpeaker == spk
    }

    var body: some View {
        VStack(alignment: isMe ? .trailing : .leading, spacing: 4) {
            timestampHeader
            bubble
        }
        .frame(maxWidth: .infinity, alignment: isMe ? .trailing : .leading)
        .padding(.top, (row.showSourceLabel || row.showSpeakerLabel) ? 8 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11yLabel)
        .contextMenu {
            if let spk = row.speaker, let name = row.speakerName, canEditSpeaker {
                Button {
                    renameDraft = name
                    renamingSpeaker = spk
                } label: {
                    Label("重命名说话人…", systemImage: "pencil")
                }
                Button {
                    onManageSpeakers()
                } label: {
                    Label("管理说话人…", systemImage: "person.2.wave.2")
                }
            }
        }
    }

    /// Header line: optional source chip (change-only) + optional speaker pill (change-only) + a
    /// tappable timestamp present on EVERY row.
    @ViewBuilder
    private var timestampHeader: some View {
        HStack(spacing: 6) {
            if row.showSourceLabel && !sourceSymbol.isEmpty {
                Label(row.source.displayLabel, systemImage: sourceSymbol)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(sourceColor.opacity(0.15))
                    .clipShape(Capsule())
                    .foregroundStyle(sourceColor)
                    .accessibilityHidden(true)
            }

            if row.showSpeakerLabel, let spk = row.speaker, let name = row.speakerName {
                speakerPill(spk: spk, name: name)
            }

            timestampButton
        }
    }

    @ViewBuilder
    private var timestampButton: some View {
        let stamp = Text(row.timeLabel)
            .font(.caption.monospacedDigit())
            .foregroundStyle(canSeek ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
        if canSeek {
            Button(action: onSeek) { stamp }
                .buttonStyle(.plain)
                .help("跳转到该段并播放")
                .accessibilityLabel("跳转播放，\(row.timeLabel)")
        } else {
            stamp
        }
    }

    /// Speaker pill: color-dot + neutral-color name. A button (opens rename popover) when editable,
    /// else a plain decorative capsule. Distinct idiom from the solid colored source chip.
    @ViewBuilder
    private func speakerPill(spk: String, name: String) -> some View {
        let color = SpeakerPalette.color(at: row.speakerColorIndex ?? 0)
        let content = HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(name)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(maxWidth: 120)
        .background(color.opacity(0.15))
        .clipShape(Capsule())

        if canEditSpeaker {
            Button {
                renameDraft = name
                renamingSpeaker = spk
            } label: {
                content.accessibilityHidden(true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("说话人：\(name)")
            .accessibilityHint("双击重命名该说话人")
            .popover(isPresented: Binding(
                get: { isRenamingThis },
                set: { if !$0 && renamingSpeaker == spk { renamingSpeaker = nil } }
            )) {
                renamePopover(spk: spk, color: color)
            }
        } else {
            content.accessibilityHidden(true)
        }
    }

    private func renamePopover(spk: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 10, height: 10)
                Text(renameDraft.isEmpty ? "重命名说话人" : renameDraft)
                    .font(.headline)
                    .lineLimit(1)
            }
            TextField("说话人名称", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commitRename(spk) }
            Text("重命名将应用到该说话人的全部 \(row.speakerSegmentCount) 段")
                .font(.caption)
                .foregroundStyle(.secondary)
            // Revert to the default "说话人 N" — only meaningful when a custom name exists.
            if row.speakerHasCustomName {
                Button("清除自定义名称") { clearRename(spk) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHint("恢复为默认的说话人编号")
            }
            HStack {
                Spacer()
                Button("取消") { renamingSpeaker = nil }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { commitRename(spk) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 260)
    }

    private func commitRename(_ spk: String) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCommitRename(spk, trimmed)
        renamingSpeaker = nil
    }

    /// Revert this speaker to its default "说话人 N" by clearing the stored custom name.
    private func clearRename(_ spk: String) {
        onCommitRename(spk, "")   // renameSpeaker treats empty → delete key → revert to default
        renamingSpeaker = nil
    }

    private var bubble: some View {
        Text(row.text)
            .font(.body)
            .textSelection(.enabled)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(bubbleBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, lineWidth: isActive ? 1.5 : 0)
            )
            .frame(maxWidth: bubbleMaxWidth, alignment: isMe ? .trailing : .leading)
    }

    private var a11yLabel: String {
        let sourceWord: String
        switch row.source {
        case .microphone: sourceWord = "我"
        case .system:     sourceWord = "对方"
        case .mixed:      sourceWord = "双方"
        case .unknown:    sourceWord = ""
        }
        // Lead with the speaker identity when present: "张三（对方）说，…"; else fall back to source.
        let prefix: String
        if let name = row.speakerName {
            prefix = sourceWord.isEmpty ? "\(name)说，" : "\(name)（\(sourceWord)）说，"
        } else if !sourceWord.isEmpty {
            prefix = row.source == .mixed ? "双方，" : "\(sourceWord)说，"
        } else {
            prefix = ""
        }
        let playing = isActive ? "，正在播放" : ""
        return "\(prefix)\(row.timeLabel)，\(row.text)\(playing)"
    }
}

// MARK: - Speaker roster sheet (管理说话人)

/// Bulk speaker rename + overview. One row per detected speaker: color swatch, editable name,
/// segment count, representative (longest) snippet. Live-saves on commit.
private struct SpeakerRosterSheet: View {
    let initialMeeting: Meeting
    let isLiveRecording: Bool
    let diarizationRunning: Bool
    let canDiarize: Bool
    let onRename: (String, String) -> Void
    let onRediarize: () -> Void
    let onSeek: (TimeInterval) -> Void

    @Environment(\.dismiss) private var dismiss
    /// Live copy of the meeting; refreshed from storage on `.meetingDidUpdate` so a concurrent
    /// re-diarize (from another window) doesn't leave the roster header / counts / rows stale (UI M1).
    @State private var meeting: Meeting
    /// Local draft per speaker id, seeded from resolved names.
    @State private var drafts: [String: String] = [:]

    init(meeting: Meeting, isLiveRecording: Bool, diarizationRunning: Bool, canDiarize: Bool,
         onRename: @escaping (String, String) -> Void, onRediarize: @escaping () -> Void,
         onSeek: @escaping (TimeInterval) -> Void) {
        self.initialMeeting = meeting
        _meeting = State(initialValue: meeting)
        self.isLiveRecording = isLiveRecording
        self.diarizationRunning = diarizationRunning
        self.canDiarize = canDiarize
        self.onRename = onRename
        self.onRediarize = onRediarize
        self.onSeek = onSeek
    }

    private struct RosterEntry {
        let id: String
        let name: String
        let colorIndex: Int
        let count: Int
        let snippet: String
        let snippetStart: TimeInterval
    }

    private var entries: [RosterEntry] {
        meeting.detectedSpeakerIDs.enumerated().map { (order, id) in
            let segs = meeting.segments.filter { $0.speaker == id }
            let rep = segs.max(by: { $0.text.count < $1.text.count }) ?? segs.first
            return RosterEntry(
                id: id,
                name: meeting.displayName(forSpeaker: id) ?? "说话人 \(order + 1)",
                colorIndex: meeting.colorIndex(forSpeaker: id) ?? 0,
                count: segs.count,
                snippet: rep?.text ?? "",
                snippetStart: rep?.startTime ?? 0
            )
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("管理说话人").font(.headline)
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Text("共识别到 \(meeting.speakerCount) 位说话人 · 点击名称即可重命名")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.bottom, 8)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(entries, id: \.id) { e in
                        rosterRow(e)
                    }
                }
                .padding()
            }

            Divider()

            HStack {
                Button("重新识别说话人") { onRediarize() }
                    .disabled(!canDiarize)
                if isLiveRecording {
                    Text("录音进行中，暂不可编辑")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 520)
        .onAppear {
            for e in entries where drafts[e.id] == nil { drafts[e.id] = e.name }
        }
        // Refresh the live meeting copy when a concurrent re-diarize / rename lands (UI M1 / interaction MINOR):
        // header count, segment counts, snippets all re-derive; reseed any newly-appeared speaker drafts.
        .onReceive(NotificationCenter.default.publisher(for: .meetingDidUpdate)) { note in
            guard (note.object as? UUID) == meeting.id,
                  let fresh = MeetingStorage.shared.loadMeeting(id: meeting.id) else { return }
            meeting = fresh
            for e in entries where drafts[e.id] == nil { drafts[e.id] = e.name }
        }
        // Dismiss-time flush (MINOR-2): a draft edited without pressing Return must not be lost.
        .onDisappear { flushDrafts() }
    }

    /// Persist every draft that diverges from the speaker's currently-resolved name (incl. empty → revert).
    private func flushDrafts() {
        for e in entries {
            guard let draft = drafts[e.id] else { continue }
            if draft.trimmingCharacters(in: .whitespacesAndNewlines) != e.name.trimmingCharacters(in: .whitespacesAndNewlines) {
                onRename(e.id, draft)
            }
        }
    }

    private func rosterRow(_ e: RosterEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(SpeakerPalette.color(at: e.colorIndex))
                    .frame(width: 12, height: 12)
                TextField("说话人名称", text: Binding(
                    get: { drafts[e.id] ?? e.name },
                    set: { drafts[e.id] = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .disabled(isLiveRecording || diarizationRunning)
                .onSubmit { commit(e) }
                .accessibilityLabel("说话人名称")
                .frame(maxWidth: 220)
                Spacer()
                Text("\(e.count) 段")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !e.snippet.isEmpty {
                Button {
                    onSeek(e.snippetStart)
                } label: {
                    Text("“\(e.snippet)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help("跳转播放该说话人的代表发言")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(e.name)，\(e.count) 段，代表发言：\(e.snippet)")
    }

    private func commit(_ e: RosterEntry) {
        let draft = drafts[e.id] ?? ""
        onRename(e.id, draft)
    }
}
