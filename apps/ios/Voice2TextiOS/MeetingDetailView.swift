import SwiftUI
import AVFoundation

// MARK: - Diarization view model (off-main job; UI on main; cancel-on-leave / re-trigger)

/// Drives the async diarization job for one meeting. Transient UI state ONLY — never persisted to
/// `MeetingStatus` (mirrors the "summarizing never hits disk" rule). On completion it merges via the
/// pure `DiarizationService.merge`, persists through `MeetingStorage.updateMeetingResult`, and posts
/// `.meetingDidUpdate` for live refresh. Ported near-verbatim from the shipped macOS version.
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
    /// Generation token: every run/cancel bumps this; a task ignores its own late callbacks once
    /// `runID != myID`, so a cancelled or stale job can never clobber a fresh re-run.
    private var runID = 0

    var isRunning: Bool { if case .running = phase { return true }; return false }
    var errorMessage: String? { if case .failed(let m) = phase { return m }; return nil }

    /// Audio + segment snapshot read OFF the main thread. `loadMeeting` (`queue.sync`) and
    /// `Data(contentsOf:)` (reading the whole CAF/WAV — up to tens of MB) must not run on the
    /// @MainActor executor or they freeze the UI.
    private struct AudioSnapshot: Sendable { let data: Data; let fileName: String; let ranges: [SegmentTimeRange] }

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
                guard let snapshot = try await Self.loadSnapshot(meetingID: meetingID) else {
                    await self?.fail("缺少音频文件，无法识别说话人", myID: myID)
                    return
                }

                let result = try await DiarizationService.diarize(
                    audioData: snapshot.data,
                    audioFileName: snapshot.fileName,
                    segments: snapshot.ranges,
                    numSpeakers: numSpeakers)
                try Task.checkCancellation()

                let segSpk = result.segment_speakers ?? []
                let outcome = MeetingStorage.shared.updateMeetingResult(id: meetingID) { m in
                    let merged = DiarizationService.merge(segmentSpeakers: segSpk, into: m)
                    m.segments = merged.segments
                    m.speakerNames = merged.speakerNames
                    // NEVER touch text / status / summary / title / tags.
                }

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

/// Rename target for the speaker-rename alert.
private struct RenameTarget: Identifiable, Equatable {
    let id: String          // speaker id ("spk_0")
    let currentName: String // resolved display name (prefill)
    let segmentCount: Int
    let hasCustomName: Bool
}

struct MeetingDetailView: View {
    let meetingId: UUID
    @State private var meeting: Meeting?
    @State private var audioPlayer: AVAudioPlayer?
    @State private var hasAudioFile = false
    /// R2: 录音音频字节数（loadMeeting 时 stat 一次）——供上传横幅显示「已上传 Y / Z MB」。
    @State private var audioByteCount: Int64 = 0
    @State private var isPlaying = false
    @State private var playbackProgress: Double = 0
    @State private var playbackTimer: Timer?
    @State private var showExportSheet = false
    @State private var showCopied = false
    @State private var copiedToastText = "已复制"
    @State private var showCopySuccess = false
    @State private var isSummarizing = false
    @State private var summarizeTask: Task<Void, Never>?
    @State private var showSummaryError = false
    @State private var summaryErrorMessage = ""
    @State private var cachedFullTranscript = ""
    @State private var hasTranscriptContent = false
    @State private var transcriptRows: [TranscriptDisplayRow] = []

    // —— Failed-meeting manual recovery (transient state; non-blocking; cancel-on-leave) ——
    @StateObject private var recovery = MeetingRecoveryModel()
    /// 手表渐进分块会议是否有未转写 chunk（loadMeeting 离线探测；驱动横幅按钮可用性）。
    @State private var hasChunkBackfill = false

    // —— Speaker diarization (transient state; non-blocking; cancel-on-leave) ——
    @StateObject private var diarization = MeetingDiarizationModel()
    @State private var diarizationEnabled = SharedDefaults.shared.diarizationEnabled
    @State private var showRoster = false
    @State private var renameTarget: RenameTarget?
    @State private var renameDraft = ""
    /// Guards an auto-identify trigger to once per appearance.
    @State private var didAttemptAutoIdentify = false
    /// Re-diarize confirmation (only when speakers already exist — re-clustering may change
    /// numbering/count and existing custom labels may follow a different person).
    @State private var showRediarizeConfirm = false

    private static let notificationFeedback = UINotificationFeedbackGenerator()

    private var fullTranscript: String {
        cachedFullTranscript
    }

    // MARK: - Diarization gating

    /// This meeting is still being recorded / transcribed / summarized (rename + trigger disabled).
    private var isMeetingBusy: Bool {
        guard let s = meeting?.status else { return false }
        return s == .recording || s == .transcribing || s == .summarizing
    }

    /// Whether the diarization endpoint resolves.
    private var diarizationConfigured: Bool {
        (try? DiarizationService.validatedConfig()) != nil
    }

    /// Diarization trigger preconditions: feature on, not running, not busy, ≥1 segment, has audio,
    /// endpoint configured.
    private var canDiarize: Bool {
        guard let m = meeting else { return false }
        return diarizationEnabled && !diarization.isRunning && !isMeetingBusy
            && !recovery.isRunning
            && !m.segments.isEmpty && hasAudioFile && diarizationConfigured
    }

    private var hasSpeakers: Bool { meeting?.hasSpeakerLabels ?? false }

    /// Rename / roster edits allowed only when idle (not busy, not running a job).
    private var canEditSpeakers: Bool { !isMeetingBusy && !diarization.isRunning }

    private func startDiarization(numSpeakers: Int? = nil) {
        guard canDiarize else { return }
        diarization.run(meetingID: meetingId, numSpeakers: numSpeakers)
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

    var body: some View {
        Group {
            if let meeting = meeting {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        // Header info
                        headerSection(meeting)

                        // R2: async-job 在途/失败横幅优先（同一张卡多相位）；否则常规失败横幅。
                        if let job = meeting.asrJob {
                            asrJobBanner(meeting, job: job)
                                .transition(.opacity)
                        } else if meeting.status == .failed {
                            recoveryBanner(meeting)
                                .transition(.opacity)
                        }

                        // Audio player
                        if hasAudioFile {
                            audioPlayerSection
                        }

                        // Summary
                        if let summary = meeting.summary {
                            summarySection(summary)
                        } else if isSummarizing {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("摘要生成中...", systemImage: "sparkles")
                                    .font(.caption)
                                    .foregroundStyle(.purple)
                            }
                            .padding()
                            .background(Color.purple.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .transition(.opacity)
                        } else {
                            noSummaryPlaceholder
                                .transition(.opacity)
                        }

                        // Full transcript — header as separate card, rows flattened for true lazy rendering
                        transcriptHeaderCard

                        if transcriptRows.isEmpty {
                            Text("暂无转写内容")
                                .foregroundStyle(.secondary)
                                .padding(.horizontal)
                        } else {
                            ForEach(transcriptRows) { row in
                                TranscriptRowView(
                                    row: row,
                                    canRenameSpeaker: diarizationEnabled && canEditSpeakers,
                                    onTapSpeaker: { spk in
                                        if let target = renameTarget(forSpeaker: spk) {
                                            beginRename(target)
                                        }
                                    }
                                )
                                .padding(.horizontal)
                            }
                        }
                    }
                    .animation(.easeInOut(duration: 0.3), value: isSummarizing)
                    .padding()
                }
                .overlay(alignment: .bottomTrailing) {
                    ZStack(alignment: .bottomTrailing) {
                        if isSummarizing {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .tint(.purple)
                                    .controlSize(.small)
                                Text("生成摘要中...")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .padding(.trailing, 16)
                            .padding(.bottom, 120)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .accessibilityIdentifier("MeetingSummarizingOverlay")
                            .accessibilityLabel("摘要生成中")
                            .accessibilityAddTraits(.isStaticText)
                        }

                        diarizationCapsule

                        recoveryDoneCapsule

                        if meeting.summary != nil, !isSummarizing {
                            contextCopyButton(meeting)
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.3), value: isSummarizing)
                .animation(.easeInOut(duration: 0.3), value: diarization.phase)
                .animation(.easeInOut(duration: 0.3), value: recovery.phase)
                // R2: asrJob 相位切换（上传→云端→失败）驱动横幅换皮肤动画。
                .animation(.easeInOut(duration: 0.3), value: meeting.asrJob?.phase)
                // 横幅消失动画的绑定值：收敛成功后 loadMeeting 更新 status → 淡出而非硬弹。
                .animation(.easeInOut(duration: 0.3), value: meeting.status)
                .navigationTitle(meeting.title)
                .toolbar {
                    if diarizationEnabled {
                        ToolbarItem(placement: .primaryAction) {
                            speakerMenu
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showExportSheet = true
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("MeetingExportButton")
                        .accessibilityLabel("导出")
                        .accessibilityHint("导出会议为多种文档格式")
                    }
                }
                .sheet(isPresented: $showExportSheet) {
                    if let meeting = self.meeting {
                        ExportSheet(content: meeting)
                    }
                }
                .sheet(isPresented: $showRoster) {
                    SpeakerRosterSheet(
                        meeting: meeting,
                        canEdit: canEditSpeakers,
                        canRediarize: canDiarize,
                        onRename: { target in beginRename(target) },
                        onRediarize: {
                            showRoster = false
                            triggerDiarization()
                        }
                    )
                }
                .overlay {
                    if showCopied {
                        copiedToast
                    }
                }
                .alert("摘要生成失败", isPresented: $showSummaryError) {
                    Button("确定", role: .cancel) { }
                } message: {
                    Text(summaryErrorMessage)
                }
                .alert("重命名说话人", isPresented: renameAlertBinding, presenting: renameTarget) { target in
                    TextField("说话人名称", text: $renameDraft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityLabel("说话人名称")
                    Button("保存") { commitRename(for: target) }
                    if target.hasCustomName {
                        Button("清除自定义名称", role: .destructive) { clearCustomName(for: target) }
                    }
                    Button("取消", role: .cancel) { renameTarget = nil }
                } message: { target in
                    Text("将应用到该说话人的全部 \(target.segmentCount) 段发言。")
                }
                .confirmationDialog("重新识别说话人？", isPresented: $showRediarizeConfirm, titleVisibility: .visible) {
                    Button("重新识别", role: .destructive) { startDiarization() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("重新识别会重新划分说话人，编号与人数可能变化；你已命名的说话人名称会尽量保留，但若划分结果不同，名称可能对应到不同的人，请重跑后核对。")
                }
            } else {
                ProgressView("加载中...")
            }
        }
        .onAppear {
            diarizationEnabled = SharedDefaults.shared.diarizationEnabled
            loadMeeting()
        }
        // 详情页在场轮询（INT-P2-2 + realrun P2-1）：只要本会议有在途 job（uploaded/processing/collected），
        // 周期性踢一轮 reconcile——用户盯着屏幕不切后台也能自动领取转写 / 补生成摘要（弱网首轮 summarize
        // 瞬态失败停在 .collected 时无需手动切前台）。key 在「在途集合」内保持稳定 → 相位流转不重启循环；
        // 离开在途（→ .completed 清 asrJob / .failed / .uploading）时 key 变化 → 系统自动取消本 task。
        .task(id: asrJobPollKey) {
            guard asrJobPollKey != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 6 * 1_000_000_000)
                if Task.isCancelled { return }
                await AsrJobReconciler.shared.reconcile()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingDidUpdate)) { note in
            if let id = note.object as? UUID, id == meetingId {
                loadMeeting()
            }
        }
        .onDisappear {
            stopPlayback()
            summarizeTask?.cancel()
            diarization.cancel()
            recovery.cancel()   // 已落盘段保留；registry 锁经 defer 释放（幂等续传即兜底）
        }
    }

    // MARK: - Speaker toolbar menu

    @ViewBuilder
    private var speakerMenu: some View {
        Menu {
            if diarization.isRunning {
                Button(role: .destructive) {
                    diarization.cancel()
                } label: {
                    Label("取消识别", systemImage: "xmark.circle")
                }
            } else {
                Button {
                    triggerDiarization()
                } label: {
                    Label(hasSpeakers ? "重新识别说话人" : "识别说话人",
                          systemImage: hasSpeakers ? "arrow.clockwise" : "person.wave.2")
                }
                .disabled(!canDiarize)
            }

            if hasSpeakers {
                Divider()
                Button {
                    showRoster = true
                } label: {
                    Label("管理说话人", systemImage: "person.2.wave.2")
                }
            }
        } label: {
            Image(systemName: "person.2.wave.2")
        }
        .accessibilityLabel("说话人")
        .accessibilityIdentifier("MeetingSpeakerMenu")
    }

    // MARK: - Diarization progress / done / error surfaces

    @ViewBuilder
    private var diarizationCapsule: some View {
        switch diarization.phase {
        case .running:
            HStack(spacing: 8) {
                ProgressView()
                    .tint(.indigo)
                    .controlSize(.small)
                Text("正在识别说话人…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("取消") { diarization.cancel() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.indigo)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .padding(.trailing, 16)
            .padding(.bottom, 120)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("MeetingDiarizingOverlay")
            .accessibilityLabel("说话人识别中")
            .accessibilityAddTraits(.isStaticText)
        case .done(let count):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(count >= 2 ? "识别完成 · \(count) 位说话人"
                     : (count == 1 ? "识别完成 · 仅 1 位说话人" : "未检测到可识别的语音"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .padding(.trailing, 16)
            .padding(.bottom, 120)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityIdentifier("MeetingDiarizeDoneOverlay")
            // Re-rendered chips announce the real change; the transient ✓ capsule is decorative.
            .accessibilityHidden(true)
        case .idle, .failed:
            EmptyView()
        }
    }

    // MARK: - Failed-meeting recovery banner (页首失败横幅 + 三态按钮)

    /// 横幅文案规格：标题 / 说明 / 主按钮（nil = 不可恢复，无按钮）。
    private struct RecoveryBannerSpec {
        let title: String
        let message: String
        let buttonTitle: String?
        let buttonHint: String
    }

    /// 失败形态归一化：手表渐进分块会议无单文件音频（assessFailure 会误判 unrecoverable），
    /// 但 chunks/ 有未转写 seq 时仍可经 reconciler 恢复 → 归入 noTranscript 给出按钮。
    private func effectiveFailureKind(_ meeting: Meeting) -> MeetingRecoveryEngine.FailureKind {
        let kind = MeetingRecoveryEngine.assessFailure(
            segments: meeting.segments,
            duration: meeting.duration,
            hasSummary: meeting.summary != nil,
            hasAudio: hasAudioFile)
        if hasChunkBackfill {
            switch kind {
            case .unrecoverable, .noTranscript:
                return .noTranscript
            default:
                break
            }
        }
        return kind
    }

    private func bannerSpec(for kind: MeetingRecoveryEngine.FailureKind) -> RecoveryBannerSpec {
        switch kind {
        case .noTranscript:
            return RecoveryBannerSpec(
                title: "处理失败：尚未转写",
                message: "录音音频已保存，但当时未能完成转写。点击下方按钮重新转写并生成摘要。",
                buttonTitle: "重新处理",
                buttonHint: "轻点两下重新转写这次会议并生成摘要")
        case .incompleteTranscript(let missing):
            return RecoveryBannerSpec(
                title: "处理失败：转写不完整",
                message: "已转写部分内容，还有\(Self.gapMinutesText(missing))未转写。点击下方按钮补齐转写并生成摘要，已有内容不会被覆盖。",
                buttonTitle: "重新处理",
                buttonHint: "轻点两下补齐缺失的转写并生成摘要")
        case .missingSummary:
            return RecoveryBannerSpec(
                title: "处理未完成：缺少 AI 摘要",
                message: "转写已完成，但摘要生成失败。点击下方按钮生成摘要。",
                buttonTitle: "生成摘要",
                buttonHint: "轻点两下为这次会议生成 AI 摘要")
        case .readyToConverge:
            return RecoveryBannerSpec(
                title: "状态待更新",
                message: "内容已完整，点击下方按钮完成校验并更新状态。",
                buttonTitle: "标记完成",
                buttonHint: "轻点两下校验内容并将会议标记为已完成")
        case .unrecoverable:
            return RecoveryBannerSpec(
                title: "处理失败：无法恢复",
                message: "音频文件缺失，无法重新转写。",
                buttonTitle: nil,
                buttonHint: "")
        }
    }

    /// 部分恢复（仍有 gap，保持 .failed）→ 同一张卡就地换橙色皮肤。
    private func partialSpec(for outcome: MeetingRecoveryEngine.Outcome) -> RecoveryBannerSpec {
        if outcome.residualMissingSeconds > 0 {
            return RecoveryBannerSpec(
                title: "已恢复部分转写",
                message: "仍有\(Self.gapMinutesText(outcome.residualMissingSeconds))未能转写，可能是静音或音频问题。已转写内容可正常使用。",
                buttonTitle: "再试一次",
                buttonHint: "轻点两下再次尝试补齐缺失的转写")
        }
        return RecoveryBannerSpec(
            title: "已完成转写",
            message: "转写已完成，但尚未生成 AI 摘要（AI 服务未配置或生成失败）。",
            buttonTitle: "再试一次",
            buttonHint: "轻点两下再次尝试生成 AI 摘要")
    }

    /// 返回完整量词短语（含限定语，模板不再自带「约」）：gap < 60s →「不足 1 分钟」，
    /// 否则「约 N 分钟」按四舍五入、至少 1。数字两侧空格由本函数保证，纯中文词间不留空格。
    private static func gapMinutesText(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "不足 1 分钟" }
        return "约 \(max(1, Int((seconds / 60).rounded()))) 分钟"
    }

    /// chunked 会议带部分 segments 时 assessFailure 会落 missingSummary/incompleteTranscript，
    /// 「转写已完成」是假话（chunks/ 还有未转写 seq）→ 诚实专用文案 + 按钮回「重新处理」。
    private static let chunkedBackfillSpec = RecoveryBannerSpec(
        title: "处理失败：转写不完整",
        message: "手表传来的部分分段尚未转写。点击下方按钮补齐转写并生成摘要，已有内容不会被覆盖。",
        buttonTitle: "重新处理",
        buttonHint: "轻点两下补齐手表分段的转写并生成摘要")

    @ViewBuilder
    private func recoveryBanner(_ meeting: Meeting) -> some View {
        let kind = effectiveFailureKind(meeting)
        let partial = recovery.lastPartialOutcome
        let spec: RecoveryBannerSpec = {
            if let partial { return partialSpec(for: partial) }
            if hasChunkBackfill, !meeting.segments.isEmpty { return Self.chunkedBackfillSpec }
            return bannerSpec(for: kind)
        }()
        let accent: Color = (partial != nil) ? .orange : .red

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(accent)
                    .font(.body)
                VStack(alignment: .leading, spacing: 4) {
                    Text(spec.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(spec.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if case .failed(let err) = recovery.phase {
                        Text("恢复失败：\(err.userMessage)")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        if let hint = err.userHint {
                            Text(hint)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .accessibilityElement(children: .combine)

            if recovery.isRunning {
                recoveryProgressRow
            } else if let buttonTitle = spec.buttonTitle {
                recoveryActionButton(
                    title: retryTitleIfFailed(buttonTitle),
                    hint: spec.buttonHint,
                    prominent: partial == nil)
            }
        }
        .padding()
        .background(accent.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        // .contain：横幅自身成为 AX 容器，identifier 不会级联覆盖子元素
        // （否则按钮的 MeetingReprocessButton 会被 MeetingRecoveryBanner 顶掉，realrun P2）。
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(partial != nil ? "MeetingPartialRecoveryBanner" : "MeetingRecoveryBanner")
    }

    /// 恢复尝试失败后按钮标题改为「重试」（同 symbol，回默认态可再点）。
    /// busy 已改走 run() 前置拒绝 + 瞬态 toast（INT-P2-2），不再进入 phase，无需排除。
    private func retryTitleIfFailed(_ title: String) -> String {
        if case .failed = recovery.phase { return "重试" }
        return title
    }

    @ViewBuilder
    private func recoveryActionButton(title: String, hint: String, prominent: Bool) -> some View {
        let button = Button {
            startRecovery()
        } label: {
            Label(title, systemImage: "arrow.clockwise")
        }
        .tint(.blue)
        .controlSize(.regular)
        .accessibilityIdentifier("MeetingReprocessButton")
        // VO 消歧：同页 diarization 错误条也有「重试」按钮 → 失败重试态读「重试恢复」。
        .accessibilityLabel(title == "重试" ? "重试恢复" : title)
        .accessibilityHint(hint)

        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)   // 部分恢复后降级为次级行动
        }
    }

    private var recoveryProgressRow: some View {
        HStack(spacing: 8) {
            // 内层 combine：ProgressView + 进度文字合并为一个 VO 焦点（「正在转写 3/27 段」
            // 随进度整体朗读）；「取消」留在外层保持独立可聚焦。
            HStack(spacing: 8) {
                ProgressView()
                    .tint(.blue)
                    .controlSize(.small)
                Text(recoveryProgressText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button("取消") { cancelRecovery() }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.blue)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
                .accessibilityLabel("取消重新处理")
                .accessibilityHint("轻点两下停止本次恢复，已完成的转写会保留")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MeetingReprocessingRow")
    }

    private var recoveryProgressText: String {
        guard case .running(let stage) = recovery.phase else { return "正在准备…" }
        switch stage {
        case .preparing:
            return "正在准备…"
        case .transcribing(let done, let total):
            return total > 0 ? "正在转写 \(done)/\(total) 段…" : "正在处理手表分段…"
        case .summarizing:
            return "正在生成摘要…"
        }
    }

    /// 恢复入口。guard 写在 handler 内（.disabled() 不拦 onTapGesture 的项目 gotcha 双保险）。
    /// 互斥拒绝不再静默（死按钮无反馈是交互硬伤）——瞬态 toast 说明原因。
    private func startRecovery() {
        guard !recovery.isRunning, !isMeetingBusy else { return }
        // P2-5 防御：持 asrJob 的会议绝不进逐窗 recovery.run()（现 UI 不可达——asrJobBanner 独占该态、
        // recoveryBanner 仅 asrJob==nil 时出——但作 latent hazard 硬拦：job 路径与逐窗路径互斥）。
        if let m = meeting, m.asrJob != nil {
            showTransientToast("服务器处理中，请稍候")
            return
        }
        if isSummarizing {
            showTransientToast("摘要生成中，请稍候")
            return
        }
        if diarization.isRunning {
            showTransientToast("正在识别说话人，请先取消或等待完成")
            return
        }
        // R2 路由：手机录制会议（watchCaptureId==nil）且未走 job、有单文件音频 → 默认整段上传 job。
        // 手表分块会议 / 无音频等边界 → 保留逐窗 MeetingRecoveryEngine（无网 fallback）。
        if let m = meeting, m.watchCaptureId == nil, m.asrJob == nil,
           !hasChunkBackfill, MeetingStorage.shared.audioFileURL(for: m) != nil {
            startJobUpload(m)
            return
        }
        // INT-P2-2：reconciler/ingest 正持锁 → run() 前置拒绝、不进任何运行态——
        // 瞬态 toast 说明原因，按钮保持原样（busy 不是本次操作的失败，不上持久错误条）。
        if !recovery.run(meetingID: meetingId) {
            showTransientToast("该会议正在后台处理中，请稍后再试")
        }
    }

    /// 取消恢复 + 瞬态确认（已完成的转写已落盘保留——用户需要这句安心话）。
    private func cancelRecovery() {
        recovery.cancel()
        showTransientToast("已取消，已完成的转写已保留")
    }

    /// 复用 copiedToast 形制的通用瞬态提示（不触发 FAB 的 ✓ 态与触感反馈）。
    private func showTransientToast(_ text: String) {
        copiedToastText = text
        withAnimation(.easeInOut) { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut) { showCopied = false }
        }
    }

    /// 完全成功（→ .completed）时右下角短暂 ✓ 胶囊（2.2s 自动消失，复用 diarize done 节奏）。
    @ViewBuilder
    private var recoveryDoneCapsule: some View {
        if case .done(let outcome) = recovery.phase, outcome.finalStatus == .completed {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("处理完成")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .padding(.trailing, 16)
            .padding(.bottom, 120)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            // 装饰性确认 → 真实变化由摘要卡/横幅消失承担（同 diarize done 的处理）。
            .accessibilityHidden(true)
        }
    }

    // MARK: - R2 async-job banner (整段上传 → 云端转写 → 失败重试，同一张卡多相位)

    @ViewBuilder
    private func asrJobBanner(_ meeting: Meeting, job: AsrJobRef) -> some View {
        let isFailedPhase = (job.phase == .failed)
        let accent: Color = isFailedPhase ? .red : .blue

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: asrJobIcon(job.phase))
                    .foregroundStyle(accent)
                    .font(.body)
                VStack(alignment: .leading, spacing: 4) {
                    Text(asrJobTitle(job.phase))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(asrJobMessage(job))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if isFailedPhase, let err = job.error, !err.isEmpty {
                        Text("服务器返回：\(err)")
                            .font(.caption2)
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                    }
                }
            }
            .accessibilityElement(children: .combine)

            switch job.phase {
            case .uploading:
                asrJobUploadRow(job)
            case .uploaded, .processing, .collected:
                asrJobTranscribeRow(job)
            case .failed:
                asrJobRetryButton()
            }
        }
        .padding()
        .background(accent.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MeetingAsrJobBanner")
    }

    private func asrJobIcon(_ phase: AsrJobRef.Phase) -> String {
        switch phase {
        case .uploading: return "icloud.and.arrow.up"
        case .uploaded, .processing, .collected: return "cloud"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private func asrJobTitle(_ phase: AsrJobRef.Phase) -> String {
        switch phase {
        case .uploading: return "正在上传录音"
        case .uploaded, .processing: return "服务器转写中…"
        case .collected: return "正在整理转写结果…"
        case .failed: return "处理失败：服务器转写未成功"
        }
    }

    private func asrJobMessage(_ job: AsrJobRef) -> String {
        switch job.phase {
        case .uploading:
            return "上传完成后可关掉 app，转写会在服务器继续。"
        case .uploaded, .processing:
            return "可以关掉 app 或锁屏，转写在服务器进行，下次打开自动领取结果。"
        case .collected:
            return "转写已完成，正在生成摘要，稍候即可查看。"
        case .failed:
            return "录音已保存，服务器转写未能完成。可再试一次。"
        }
    }

    /// 上传段：确定型线性进度条 + 已上传字节 + 取消。
    private func asrJobUploadRow(_ job: AsrJobRef) -> some View {
        let pct = Int((job.uploadProgress * 100).rounded())
        return VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: job.uploadProgress)
                .tint(.blue)
                .progressViewStyle(.linear)
            HStack(spacing: 8) {
                Text(asrJobUploadDetail(pct: pct, progress: job.uploadProgress))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("取消") { cancelJobUpload() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.blue)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                    .accessibilityLabel("取消上传")
                    .accessibilityHint("轻点两下停止本次上传，录音会保留")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MeetingAsrJobUploadRow")
    }

    private func asrJobUploadDetail(pct: Int, progress: Double) -> String {
        guard audioByteCount > 0 else { return "上传中 \(pct)%" }
        let sent = Int64(Double(audioByteCount) * progress)
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB]
        return "上传中 \(pct)% · \(f.string(fromByteCount: sent)) / \(f.string(fromByteCount: audioByteCount))"
    }

    /// 云端转写段：spinner（+ % 若有 progress）+ 取消。
    private func asrJobTranscribeRow(_ job: AsrJobRef) -> some View {
        let pct = Int((job.jobProgress * 100).rounded())
        return HStack(spacing: 8) {
            ProgressView()
                .tint(.blue)
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(job.jobProgress > 0 && job.phase == .processing ? "转写中 \(pct)%" : asrJobTranscribeLabel(job.phase))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if job.phase == .collected {
                // 转写已落盘、仅剩摘要。弱网/LLM 瞬断时摘要可能停在此相位等下次前台重试；
                // 给用户一个即时「重试」入口踢一轮 reconcile，不必切后台再回来。
                Button("重试") { retryCollectSummary() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.blue)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                    .accessibilityLabel("重新生成摘要")
                    .accessibilityHint("轻点两下重新尝试生成本次会议的摘要")
            } else {
                Button("取消") { cancelJobUpload() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.blue)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                    .accessibilityLabel("取消服务器转写")
                    .accessibilityHint("轻点两下停止本次处理，录音会保留")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MeetingAsrJobTranscribeRow")
    }

    private func asrJobTranscribeLabel(_ phase: AsrJobRef.Phase) -> String {
        switch phase {
        case .uploaded: return "排队中…"
        case .collected: return "正在生成摘要…"
        default: return "服务器转写中…"
        }
    }

    @ViewBuilder
    private func asrJobRetryButton() -> some View {
        Button {
            retryJobUpload()
        } label: {
            Label("重试", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.borderedProminent)
        .tint(.blue)
        .controlSize(.regular)
        .accessibilityIdentifier("MeetingAsrJobRetryButton")
        .accessibilityLabel("重试上传")
        .accessibilityHint("轻点两下重新上传并转写这次会议")
    }

    // MARK: - R2 async-job actions

    /// 详情页在场轮询的稳定 key：仅在「在途且需前台推进」相位返回会议 id，否则 nil。
    /// - uploaded/processing：需 GET 轮询领取；collected：需补 summarize。三者共用同一 key（id 串）
    ///   → 相位流转不重启轮询循环。
    /// - uploading：background session 托管上传，不在此轮询。failed：终态，等用户手动重传。
    private var asrJobPollKey: String? {
        guard let job = meeting?.asrJob else { return nil }
        switch job.phase {
        case .uploaded, .processing, .collected: return meetingId.uuidString
        case .uploading, .failed: return nil
        }
    }

    /// 发起整段上传 job（失败横幅「重新处理」主路径）。先落盘 asrJob(.uploading) 作去重 + 豁免锚点。
    private func startJobUpload(_ m: Meeting) {
        let base = ASRService.resolveBaseURL()
        MeetingStorage.shared.updateMeeting(id: m.id) {
            $0.status = .transcribing
            $0.asrJob = AsrJobRef(endpoint: base, phase: .uploading)
        }
        guard let audioURL = MeetingStorage.shared.audioFileURL(for: m) else {
            // 音频缺失 → 回落失败态（不建 job）。
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.status = .failed
                $0.asrJob = nil
            }
            NotificationCenter.default.post(name: .meetingDidUpdate, object: m.id)
            showTransientToast("音频文件丢失，无法重新处理")
            return
        }
        do {
            try AsrJobUploader.shared.startUpload(
                meetingID: m.id, audioURL: audioURL,
                model: ASRService.modelName, context: nil)   // iOS 现无热词库 → context nil（字段可选，未来接）
            showTransientToast("已开始上传，可关掉 app，稍后自动完成")
        } catch {
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.status = .failed
                $0.asrJob?.phase = .failed
                $0.asrJob?.error = "上传准备失败：\(error.localizedDescription)"
            }
            AsrJobUploader.cleanupBodyFile(meetingID: m.id)   // P2-4：清半截 multipart body，防失败态长期驻留
            showTransientToast("上传发起失败，请重试")
        }
        NotificationCenter.default.post(name: .meetingDidUpdate, object: m.id)
    }

    /// 取消在途上传/转写：cancel background task + best-effort DELETE job + 清 asrJob 回 .failed。
    private func cancelJobUpload() {
        guard let m = meeting, let job = m.asrJob else { return }
        AsrJobUploader.shared.cancelUpload(meetingID: m.id)
        if let jobId = job.jobId {
            let base = job.endpoint
            Task.detached {
                var req = URLRequest(url: ASRService.jobStatusURL(base: base, jobId: jobId))
                req.httpMethod = "DELETE"
                req.timeoutInterval = 15
                APIAuth.authorize(&req, override: SharedDefaults.shared.apiAuthToken)
                _ = try? await URLSession.shared.data(for: req)
            }
        }
        MeetingStorage.shared.updateMeeting(id: m.id) {
            $0.status = .failed
            $0.asrJob = nil
        }
        AsrJobUploader.cleanupBodyFile(meetingID: m.id)
        NotificationCenter.default.post(name: .meetingDidUpdate, object: m.id)
        showTransientToast("已取消，录音已保留")
    }

    /// collected 相位「重试」：转写已落盘，仅剩摘要。踢一轮 reconcile 重试 summarize（弱网/LLM 瞬断后），
    /// 不清 asrJob、不重传（segments 是权威，已在服务端 DELETE 后落盘）。
    private func retryCollectSummary() {
        Task { await AsrJobReconciler.shared.reconcile() }
        showTransientToast("正在重新生成摘要…")
    }

    /// 失败态「重试」：清旧 asrJob 后重新发起整段上传。
    private func retryJobUpload() {
        guard let m = meeting else { return }
        MeetingStorage.shared.updateMeeting(id: m.id) { $0.asrJob = nil }
        if let fresh = MeetingStorage.shared.loadMeeting(id: m.id) {
            startJobUpload(fresh)
        }
    }

    // MARK: - Rename

    private var renameAlertBinding: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    private func beginRename(_ target: RenameTarget) {
        guard canEditSpeakers else { return }
        renameDraft = target.currentName
        renameTarget = target
    }

    /// Build a RenameTarget for a speaker id from the current meeting.
    private func renameTarget(forSpeaker spk: String) -> RenameTarget? {
        guard let m = meeting else { return nil }
        let count = m.segments.filter { $0.speaker == spk }.count
        let custom = (m.speakerNames?[spk]?.trimmingCharacters(in: .whitespacesAndNewlines)).map { !$0.isEmpty } ?? false
        return RenameTarget(id: spk,
                            currentName: m.displayName(forSpeaker: spk) ?? "",
                            segmentCount: count,
                            hasCustomName: custom)
    }

    private func commitRename(for target: RenameTarget) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !trimmed.isEmpty else { return }   // empty draft → no change
        writeSpeakerName(target.id, to: trimmed)
    }

    private func clearCustomName(for target: RenameTarget) {
        renameTarget = nil
        writeSpeakerName(target.id, to: nil)   // nil → revert to default "说话人 N"
    }

    private func writeSpeakerName(_ spk: String, to name: String?) {
        let outcome = MeetingStorage.shared.updateMeetingResult(id: meetingId) { m in
            var names = m.speakerNames ?? [:]
            if let name = name, !name.isEmpty { names[spk] = name } else { names[spk] = nil }
            m.speakerNames = names.isEmpty ? nil : names
        }
        switch outcome {
        case .written:
            NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingId)
        case .writeFailed:
            summaryErrorMessage = "重命名保存失败（磁盘/权限），请重试"
            showSummaryError = true
        case .notFound:
            summaryErrorMessage = "会议已被删除，无法保存"
            showSummaryError = true
        }
    }

    // MARK: - Header

    private func headerSection(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.dateFormatted)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Label(meeting.durationFormatted, systemImage: "clock")
                        Label("\(meeting.wordCount)字", systemImage: "character.cursor.ibeam")
                        Label("\(meeting.segments.count)段", systemImage: "text.alignleft")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Audio Player

    private var audioPlayerSection: some View {
        VStack(spacing: 8) {
            ProgressView(value: playbackProgress)
                .tint(.blue)

            HStack {
                Text(formatTime(audioPlayer?.currentTime ?? 0))
                    .font(.caption.monospacedDigit())
                Spacer()

                Button(action: togglePlayback) {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.blue)
                }

                Spacer()
                Text(formatTime(audioPlayer?.duration ?? 0))
                    .font(.caption.monospacedDigit())
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Summary

    private func summarySection(_ summary: MeetingSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("会议摘要", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button {
                    regenerateSummary()
                } label: {
                    if isSummarizing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(.purple)
                    }
                }
                .disabled(isSummarizing || recovery.isRunning || !LLMService.shared.isConfigured)
                .accessibilityLabel("重新生成摘要")
                .accessibilityHint("轻点两下使用 AI 重新生成会议摘要并同步更新标题")
                .accessibilityIdentifier("MeetingResummarizeButton")
            }

            Text(summary.overview)
                .font(.body)

            if !summary.keyPoints.isEmpty {
                Text("要点").font(.subheadline.bold())
                ForEach(summary.keyPoints, id: \.self) { point in
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(.blue).frame(width: 6, height: 6).padding(.top, 6)
                        Text(point).font(.subheadline)
                    }
                }
            }

            if !summary.decisions.isEmpty {
                Text("决定事项").font(.subheadline.bold())
                ForEach(summary.decisions, id: \.self) { decision in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.square.fill").foregroundStyle(.green).font(.caption)
                        Text(decision).font(.subheadline)
                    }
                }
            }

            if !summary.actionItems.isEmpty {
                Text("行动项").font(.subheadline.bold())
                ForEach(summary.actionItems) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.description).font(.subheadline)
                        HStack {
                            if let assignee = item.assignee {
                                Label(assignee, systemImage: "person")
                            }
                            if let deadline = item.deadline {
                                Label(deadline, systemImage: "calendar")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            if !summary.followUps.isEmpty {
                Text("待跟进").font(.subheadline.bold())
                ForEach(summary.followUps, id: \.self) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "questionmark.circle").foregroundStyle(.orange).font(.caption)
                        Text(item).font(.subheadline)
                    }
                }
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func contextCopyButton(_ meeting: Meeting) -> some View {
        Button {
            copySummary(meeting)
        } label: {
            Image(systemName: showCopySuccess ? "checkmark" : "doc.on.doc")
                .font(.system(size: 18))
                .foregroundStyle(showCopySuccess ? .green : .secondary)
                .padding(12)
                .background(.ultraThinMaterial)
                .clipShape(Circle())
        }
        .padding(.trailing, 20)
        .padding(.bottom, 28)
        .accessibilityIdentifier("MeetingContextCopyButton")
        .accessibilityLabel(CopyTarget.summary.accessibilityLabel)
        .accessibilityHint(CopyTarget.summary.accessibilityHint)
    }

    // MARK: - Transcript Header

    private var transcriptHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("完整转写", systemImage: "doc.text")
                    .font(.headline)
                Spacer()
                if hasTranscriptContent {
                    Button(action: copyTranscript) {
                        Image(systemName: "doc.on.doc")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("MeetingTranscriptCopyButton")
                    .accessibilityLabel("复制完整转写")
                    .accessibilityHint("轻点两下将完整转写复制到剪贴板")
                }
            }

            // Inline CTA: enabled feature, never diarized, idle, has audio + content.
            // Suppressed while an error bar is showing so we never stack two primary
            // call-to-actions (the error bar carries its own 重试).
            if diarizationEnabled, !hasSpeakers, canDiarize, !diarization.isRunning,
               diarization.errorMessage == nil {
                Button {
                    startDiarization()
                } label: {
                    Label("识别说话人", systemImage: "person.wave.2")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.indigo)
                .accessibilityIdentifier("MeetingDiarizeCTA")
            }

            // Single-speaker caption.
            if diarizationEnabled, hasSpeakers, (meeting?.speakerCount ?? 0) == 1 {
                Text("本次仅识别到 1 位说话人")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Speaker legend (≥2 speakers).
            if diarizationEnabled, let m = meeting, m.speakerCount > 1 {
                speakerLegend(m)
            }

            // Error bar (retryable network / write failures).
            if let err = diarization.errorMessage {
                diarizationErrorBar(err)
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func speakerLegend(_ meeting: Meeting) -> some View {
        let ids = meeting.detectedSpeakerIDs
        let shown = Array(ids.prefix(4))
        let overflow = ids.count - shown.count
        return HStack(spacing: 10) {
            ForEach(shown, id: \.self) { id in
                HStack(spacing: 4) {
                    Circle()
                        .fill(SpeakerPalette.color(at: meeting.colorIndex(forSpeaker: id) ?? 0))
                        .frame(width: 7, height: 7)
                    Text(meeting.displayName(forSpeaker: id) ?? "")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if overflow > 0 {
                Text("+\(overflow) 更多")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityHidden(true)
    }

    private func diarizationErrorBar(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                Text("可在设置中检查说话人识别服务")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("重试") {
                diarization.clearError()
                triggerDiarization()
            }
            .font(.caption.weight(.medium))
            .disabled(!canDiarize)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("识别说话人失败，\(message)，轻点两下重试")
        .accessibilityIdentifier("MeetingDiarizeErrorBar")
    }

    // MARK: - No Summary Placeholder

    private var noSummaryPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("会议摘要", icon: "sparkles")
            Text("暂无摘要")
                .foregroundStyle(.secondary)
            Button {
                regenerateSummary()
            } label: {
                Label("生成 AI 摘要", systemImage: "sparkles.rectangle.stack")
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(isSummarizing || recovery.isRunning || !hasTranscriptContent || !LLMService.shared.isConfigured)
            .accessibilityIdentifier("MeetingGenerateSummaryButton")
            .accessibilityLabel("生成 AI 摘要")
            .accessibilityHint("轻点两下为这次会议生成摘要并同步生成标题")
        }
        .padding()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Regenerate Summary

    @MainActor
    private func regenerateSummary() {
        guard !isSummarizing, !recovery.isRunning else { return }
        guard let currentMeeting = meeting,
              hasTranscriptContent,
              LLMService.shared.isConfigured else { return }

        summarizeTask?.cancel()
        isSummarizing = true

        summarizeTask = Task {
            do {
                // Speaker-attribution parity with macOS: only engage the speaker prompt branch
                // when there are ≥2 real speakers. A lone speaker would otherwise get attribution
                // noise (`[说话人 1]` on every line + an assignee prompt) the model just ignores.
                async let summaryTask = LLMService.shared.summarizeMeetingStreaming(
                    transcript: fullTranscript,
                    hasSpeakerLabels: currentMeeting.speakerCount > 1,
                    onToken: { _ in }
                )
                let titleAndTagsTask = Task {
                    try await LLMService.shared.generateMeetingTitleAndTags(
                        transcript: fullTranscript
                    )
                }

                let newSummary = try await summaryTask

                guard !Task.isCancelled else {
                    self.isSummarizing = false
                    self.summarizeTask = nil
                    return
                }

                let refreshedTitle = try await refreshedMeetingTitle(
                    transcript: fullTranscript,
                    summary: newSummary,
                    titleAndTagsTask: { try await titleAndTagsTask.value }
                )

                guard !Task.isCancelled else {
                    self.isSummarizing = false
                    self.summarizeTask = nil
                    return
                }

                var updated = currentMeeting
                updated.summary = newSummary
                updated.title = refreshedTitle.title
                updated.tags = refreshedTitle.tags
                // 收敛修复：与恢复引擎共用唯一收敛规则 —— `.failed` 且覆盖达标 + 有摘要
                // → `.completed`；有洞保持 `.failed`（诚实）；非 `.failed` 返回 nil，
                // 正常会议的 regenerate 行为逐字节不变。
                if let converged = MeetingRecoveryEngine.convergedStatus(
                    currentStatus: updated.status,
                    coverageComplete: WatchIngestReconciler.meetingCoverageComplete(
                        duration: updated.duration, segments: updated.segments),
                    hasSummary: true) {
                    updated.status = converged
                }
                try MeetingStorage.shared.saveMeeting(updated)
                withAnimation(.easeInOut(duration: 0.3)) {
                    self.meeting = updated
                }
                NotificationCenter.default.post(name: .meetingDidUpdate, object: updated.id)
                self.cachedFullTranscript = updated.fullTranscript
                self.isSummarizing = false
                self.summarizeTask = nil
            } catch is CancellationError {
                // user cancelled, silent
                self.isSummarizing = false
                self.summarizeTask = nil
            } catch {
                print("[MeetingDetailView] Summarize failed: \(error)")
                self.summaryErrorMessage = error.localizedDescription
                self.showSummaryError = true
                self.isSummarizing = false
                self.summarizeTask = nil
            }
        }
    }

    private func refreshedMeetingTitle(
        transcript: String,
        summary: MeetingSummary,
        titleAndTagsTask: () async throws -> (title: String, tags: [String])
    ) async throws -> (title: String, tags: [String]?) {
        do {
            let titleAndTags = try await titleAndTagsTask()
            return (titleAndTags.title, titleAndTags.tags.isEmpty ? nil : titleAndTags.tags)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            print("[MeetingDetailView] Title+Tags generation failed: \(error)")
        }

        do {
            let title = try await LLMService.shared.generateMeetingTitle(transcript: transcript)
            return (title, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            print("[MeetingDetailView] Title-only generation failed: \(error)")
            return (fallbackMeetingTitle(summary: summary, transcript: transcript), nil)
        }
    }

    private func fallbackMeetingTitle(summary: MeetingSummary, transcript: String) -> String {
        let candidates = [summary.overview, transcript]
        for candidate in candidates {
            let normalized = candidate
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            let prefix = String(normalized.prefix(20))
            return prefix + (normalized.count > 20 ? "..." : "")
        }
        return "未命名会议"
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
    }

    private func loadMeeting() {
        Task {
            let meetingIdCopy = meetingId
            let loaded = await Task.detached {
                guard let loadedMeeting = MeetingStorage.shared.loadMeeting(id: meetingIdCopy) else {
                    return LoadedMeetingDetail.empty
                }

                let transcript = loadedMeeting.fullTranscript
                let rows = Self.makeTranscriptRows(from: loadedMeeting.transcriptSegmentsSortedByIndex,
                                                   meeting: loadedMeeting)
                // 手表渐进分块失败会议：无单文件音频但 chunks/ 有未转写 seq → 横幅仍给恢复按钮。
                let chunkBackfill = loadedMeeting.status == .failed
                    && loadedMeeting.watchCaptureId != nil
                    && WatchIngestReconciler.chunkBackfillNeeded(for: loadedMeeting)
                return LoadedMeetingDetail(
                    meeting: loadedMeeting,
                    fullTranscript: transcript,
                    transcriptRows: rows,
                    hasChunkBackfill: chunkBackfill
                )
            }.value

            self.meeting = loaded.meeting
            self.cachedFullTranscript = loaded.fullTranscript
            self.hasTranscriptContent = !loaded.fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.transcriptRows = loaded.transcriptRows
            self.hasChunkBackfill = loaded.hasChunkBackfill
            self.hasAudioFile = false

            if let m = loaded.meeting, let audioURL = MeetingStorage.shared.audioFileURL(for: m) {
                self.hasAudioFile = true
                self.audioByteCount = ((try? FileManager.default
                    .attributesOfItem(atPath: audioURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                self.audioPlayer = try? AVAudioPlayer(contentsOf: audioURL)
                self.audioPlayer?.prepareToPlay()
            } else {
                self.audioPlayer = nil
                self.audioByteCount = 0
            }

            // WARNING: loadMeeting() is re-entered on EVERY `.meetingDidUpdate` (merge / title edit /
            // summary regen), so maybeAutoIdentify() can re-fire. Loop-safety depends ENTIRELY on
            // `didAttemptAutoIdentify` never being reset (the `!hasSpeakers` co-guard does NOT cover the
            // 0-speaker case). NEVER reset didAttemptAutoIdentify outside view re-creation.
            maybeAutoIdentify()
        }
    }

    /// Optional auto-identify: when `diarizationAutoIdentify` is on and this completed meeting was
    /// never diarized, kick off one diarization run (same flow, non-blocking). Once per appearance.
    private func maybeAutoIdentify() {
        guard !didAttemptAutoIdentify else { return }
        guard diarizationEnabled, SharedDefaults.shared.diarizationAutoIdentify else { return }
        guard !hasSpeakers, canDiarize else { return }
        didAttemptAutoIdentify = true   // loop-guard: must never be reset (see loadMeeting warning)
        startDiarization()
    }

    private func togglePlayback() {
        guard let player = audioPlayer else { return }
        if isPlaying {
            player.pause()
            playbackTimer?.invalidate()
        } else {
            player.play()
            playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
                playbackProgress = player.currentTime / max(player.duration, 1)
                if !player.isPlaying {
                    isPlaying = false
                    playbackTimer?.invalidate()
                }
            }
        }
        isPlaying.toggle()
    }

    private func stopPlayback() {
        audioPlayer?.stop()
        playbackTimer?.invalidate()
        isPlaying = false
    }

    private func copySummary(_ meeting: Meeting) {
        guard let summary = meeting.summary else { return }
        let text = summaryClipboardText(summary)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        UIPasteboard.general.string = text
        presentCopiedFeedback(target: .summary)
    }

    private func copyTranscript() {
        guard hasTranscriptContent else { return }
        UIPasteboard.general.string = fullTranscript
        presentCopiedFeedback(target: .transcript)
    }

    private func summaryClipboardText(_ summary: MeetingSummary) -> String {
        var sections: [String] = []

        if !summary.overview.isEmpty {
            sections.append("概述\n\(summary.overview)")
        }
        if !summary.keyPoints.isEmpty {
            sections.append("要点\n" + summary.keyPoints.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !summary.decisions.isEmpty {
            sections.append("决定事项\n" + summary.decisions.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !summary.actionItems.isEmpty {
            let actionItems = summary.actionItems.map { item in
                var line = "- \(item.description)"
                if let assignee = item.assignee {
                    line += " (负责人: \(assignee))"
                }
                if let deadline = item.deadline {
                    line += " [截止: \(deadline)]"
                }
                return line
            }
            sections.append("行动项\n" + actionItems.joined(separator: "\n"))
        }
        if !summary.followUps.isEmpty {
            sections.append("待跟进\n" + summary.followUps.map { "- \($0)" }.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    private func presentCopiedFeedback(target: CopyTarget) {
        copiedToastText = target.toastText
        withAnimation(.easeInOut) {
            showCopied = true
            showCopySuccess = true
        }
        Self.notificationFeedback.notificationOccurred(.success)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut) {
                showCopied = false
                showCopySuccess = false
            }
        }
    }

    private var copiedToast: some View {
        Text(copiedToastText)
            .font(.subheadline.bold())
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.easeInOut, value: showCopied)
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let m = Int(time) / 60
        let s = Int(time) % 60
        return String(format: "%d:%02d", m, s)
    }

    private func formatTimeRange(_ start: TimeInterval, _ end: TimeInterval) -> String {
        "\(formatTime(start)) - \(formatTime(end))"
    }

    private static func makeTranscriptRows(from sortedSegments: [TranscriptSegment],
                                           meeting: Meeting) -> [TranscriptDisplayRow] {
        guard !sortedSegments.isEmpty else { return [] }

        var rows: [TranscriptDisplayRow] = []
        rows.reserveCapacity(sortedSegments.count)

        // Single-speaker (or never-diarized) meetings show NO per-row chips: labeling every line
        // with the same name is noise. The "本次仅识别到 1 位说话人" caption carries the info instead.
        // Chips are only emitted when ≥2 distinct speakers were detected.
        let chipsAllowed = meeting.speakerCount > 1

        var previousSegment: TranscriptSegment?
        for segment in sortedSegments {
            let timestamp = shouldShowTimestamp(for: segment, previous: previousSegment)
                ? formatTimestamp(segment.startTime)
                : nil
            // De-dup unchanged (chip on the first row of each same-speaker run); resolve raw id →
            // display name + palette index so the chip shows "说话人 N" / a custom name, never "spk_0".
            let showSpeaker = chipsAllowed && shouldShowSpeaker(for: segment, previous: previousSegment)
            let speakerId = showSpeaker ? segment.speaker : nil
            let speakerName = speakerId.flatMap { meeting.displayName(forSpeaker: $0) }
            let speakerColorIndex = speakerId.flatMap { meeting.colorIndex(forSpeaker: $0) }
            // If the id resolves to no name (nil / "unknown"), suppress the chip entirely.
            let effectiveSpeakerId = (speakerName == nil) ? nil : speakerId
            let hasChip = effectiveSpeakerId != nil

            rows.append(
                TranscriptDisplayRow(
                    id: segment.id,
                    timestamp: timestamp,
                    speakerId: effectiveSpeakerId,
                    speakerName: speakerName,
                    speakerColorIndex: speakerColorIndex,
                    timestampTopPadding: previousSegment == nil ? 0 : (timestamp == nil ? 0 : 8),
                    speakerTopPadding: previousSegment == nil ? 0 : (!hasChip ? 0 : (timestamp == nil ? 6 : 0)),
                    text: segment.text
                )
            )
            previousSegment = segment
        }

        return rows
    }

    private static func shouldShowTimestamp(for segment: TranscriptSegment, previous: TranscriptSegment?) -> Bool {
        guard let previous else { return true }
        let currentMinute = Int(segment.startTime) / 60
        let previousMinute = Int(previous.startTime) / 60
        return currentMinute > previousMinute
    }

    private static func shouldShowSpeaker(for segment: TranscriptSegment, previous: TranscriptSegment?) -> Bool {
        guard let speaker = segment.speaker else { return false }
        return speaker != previous?.speaker
    }

    private static func formatTimestamp(_ time: TimeInterval) -> String {
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private enum CopyTarget: Equatable {
    case summary
    case transcript

    var toastText: String {
        switch self {
        case .summary:
            return "已复制会议摘要"
        case .transcript:
            return "已复制完整转写"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .summary:
            return "复制会议摘要"
        case .transcript:
            return "复制完整转写"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .summary:
            return "双击将 AI 会议摘要复制到剪贴板"
        case .transcript:
            return "双击将完整转写复制到剪贴板"
        }
    }
}

private struct LoadedMeetingDetail {
    let meeting: Meeting?
    let fullTranscript: String
    let transcriptRows: [TranscriptDisplayRow]
    let hasChunkBackfill: Bool

    static let empty = LoadedMeetingDetail(
        meeting: nil,
        fullTranscript: "",
        transcriptRows: [],
        hasChunkBackfill: false
    )
}

private struct TranscriptDisplayRow: Identifiable, Equatable {
    let id: UUID
    let timestamp: String?
    /// Raw speaker id (for the rename tap target); nil = no chip.
    let speakerId: String?
    /// Resolved display name ("说话人 2" / "张三"); nil = no chip.
    let speakerName: String?
    /// Palette index for the chip dot; nil = no chip.
    let speakerColorIndex: Int?
    let timestampTopPadding: CGFloat
    let speakerTopPadding: CGFloat
    let text: String
}

private struct TranscriptRowView: View, Equatable {
    let row: TranscriptDisplayRow
    var canRenameSpeaker: Bool = false
    var onTapSpeaker: ((String) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: TranscriptRowView, rhs: TranscriptRowView) -> Bool {
        lhs.row == rhs.row && lhs.canRenameSpeaker == rhs.canRenameSpeaker
    }

    /// Chip dot scales with Dynamic Type (base 7pt) so it tracks the caption text rather than
    /// looking detached at accessibility sizes; bounded to avoid runaway growth.
    private var dotSize: CGFloat {
        dynamicTypeSize >= .accessibility1 ? 10 : 7
    }

    @ViewBuilder
    private var speakerChip: some View {
        if let name = row.speakerName {
            HStack(spacing: 4) {
                Circle()
                    .fill(SpeakerPalette.color(at: row.speakerColorIndex ?? 0))
                    // Scale the dot with text so it doesn't look detached at large AX sizes.
                    .frame(width: dotSize, height: dotSize)
                Text(name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Shrink gracefully before truncating at large Dynamic Type sizes.
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(SpeakerPalette.color(at: row.speakerColorIndex ?? 0).opacity(0.15))
            .clipShape(Capsule())
            .frame(maxWidth: 160, alignment: .leading)
            // Bound chip growth at the most extreme accessibility sizes so it never overruns the row.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let timestamp = row.timestamp {
                Text(timestamp)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.top, row.timestampTopPadding)
            }

            if let name = row.speakerName, let spk = row.speakerId {
                Group {
                    if canRenameSpeaker, let onTapSpeaker {
                        Button {
                            onTapSpeaker(spk)
                        } label: {
                            speakerChip
                                .frame(minHeight: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("说话人：\(name)")
                        .accessibilityHint("轻点两下重命名该说话人")
                    } else {
                        speakerChip
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("说话人：\(name)")
                    }
                }
                .padding(.top, row.speakerTopPadding)
            }

            Text(row.text)
                .font(.body)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Speaker roster sheet (管理说话人)

private struct SpeakerRosterSheet: View {
    let meeting: Meeting
    let canEdit: Bool
    let canRediarize: Bool
    let onRename: (RenameTarget) -> Void
    let onRediarize: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var ids: [String] { meeting.detectedSpeakerIDs }

    /// Representative snippet for a speaker: the longest segment's text (most informative).
    private func snippet(for spk: String) -> String {
        let segs = meeting.segments.filter { $0.speaker == spk }
        let best = segs.max(by: { $0.text.count < $1.text.count }) ?? segs.first
        return best?.text ?? ""
    }

    private func segmentCount(for spk: String) -> Int {
        meeting.segments.filter { $0.speaker == spk }.count
    }

    private func hasCustomName(_ spk: String) -> Bool {
        (meeting.speakerNames?[spk]?.trimmingCharacters(in: .whitespacesAndNewlines)).map { !$0.isEmpty } ?? false
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ids, id: \.self) { spk in
                        Button {
                            guard canEdit else { return }
                            onRename(RenameTarget(
                                id: spk,
                                currentName: meeting.displayName(forSpeaker: spk) ?? "",
                                segmentCount: segmentCount(for: spk),
                                hasCustomName: hasCustomName(spk)
                            ))
                        } label: {
                            rosterRow(spk)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canEdit)
                    }
                } header: {
                    Text("共识别到 \(ids.count) 位说话人 · 点按名称即可重命名")
                } footer: {
                    if !canEdit {
                        Text("处理中，暂不可编辑")
                    }
                }

                Section {
                    Button {
                        onRediarize()
                    } label: {
                        Label("重新识别说话人", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canRediarize)
                }
            }
            .navigationTitle("管理说话人")
            .navigationBarTitleDisplayMode(.inline)
            .presentationDetents([.medium, .large])
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func rosterRow(_ spk: String) -> some View {
        let name = meeting.displayName(forSpeaker: spk) ?? ""
        let snip = snippet(for: spk)
        let count = segmentCount(for: spk)
        let a11yLabel = snip.isEmpty
            ? "\(name)，\(count) 段，轻点两下重命名"
            : "\(name)，\(count) 段，代表发言：\(snip)，轻点两下重命名"
        return HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 3)
                .fill(SpeakerPalette.color(at: meeting.colorIndex(forSpeaker: spk) ?? 0))
                .frame(width: 14, height: 14)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(name)
                        .font(.body)
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(count) 段")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if !snip.isEmpty {
                    Text("“\(snip)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11yLabel)
    }
}

// UIActivityViewController wrapper
struct ActivityViewRepresentable: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
