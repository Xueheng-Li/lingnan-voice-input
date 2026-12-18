import SwiftUI

struct VoiceMemoRecordingSheet: View {
    private enum Phase: Equatable {
        case idle
        case recording
        case finalizing
        case organizing
        case saving
    }

    @Binding var isPresented: Bool
    var autoStart: Bool = false
    var onSave: (VoiceMemo) -> Void

    @State private var recorder = VoiceMemoRecorderCoordinator.shared.recorder
    @State private var phase: Phase = .idle
    @State private var statusText = "点击按钮开始录音"
    @State private var statusDetailText: String? = "停顿后会自动分段转写并追加到草稿"
    @State private var isPulsing = false
    @State private var recordingSeconds: Int = 0
    @State private var recordingTimerActive = false
    @State private var draftTranscript = ""
    @State private var draftOrganizedContent: String?
    @State private var draftSegmentCount = 0
    @State private var lastMergedSegmentCount = 0
    @State private var recordingSessionDidAddText = false
    @State private var errorMessage: String?
    @State private var showDiscardAlert = false
    @State private var startRecordingTask: Task<Void, Never>?
    @State private var finalizeTask: Task<Void, Never>?
    @State private var organizeTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var isStartingRecording = false
    @State private var currentMemoID: UUID?
    @State private var hasCreatedPlaceholder = false
    @State private var didShowSavedToast = false
    @State private var flushTask: Task<Void, Never>?
    @State private var pendingFlushTranscript: String?
    @State private var isDiscarding = false

    @State private var recorderOwner: VoiceMemoRecorderCoordinator.Owner =
        .newMemoSheet(UUID())

    private static let impactLight = UIImpactFeedbackGenerator(style: .light)
    private static let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    private static let notificationFeedback = UINotificationFeedbackGenerator()

    private var hasDraft: Bool { !draftTranscript.isEmpty }
    private var isRecording: Bool { phase == .recording }
    private var isFinalizing: Bool { phase == .finalizing }
    private var isOrganizing: Bool { phase == .organizing }
    private var isSaving: Bool { phase == .saving }
    private var actionsDisabled: Bool { isStartingRecording || isFinalizing || isOrganizing || isSaving }

    /// 仅用于守住「正在录音 / 准备录音 / 收尾 / 保存」期间的按钮 — 注意 **不包含** isOrganizing。
    /// AI 整理可被「继续录音 / 完成 / 丢弃」打断（按下时先 cancel organize 再继续）。
    private var blockingForRecording: Bool {
        isStartingRecording || isRecording || isFinalizing || isSaving
    }

    private var organizingActive: Bool { phase == .organizing }

    private var dismissalLocked: Bool {
        isStartingRecording || isRecording || isFinalizing || isSaving
    }

    private var buttonColor: Color {
        if isSaving { return .blue }
        if isFinalizing { return .gray }
        if isOrganizing { return .purple }
        if isRecording { return .red }
        return .orange
    }

    private var buttonSymbol: String {
        if isSaving { return "square.and.arrow.down.fill" }
        if isFinalizing { return "clock.badge.checkmark" }
        if isOrganizing { return "sparkles" }
        if isRecording { return "stop.fill" }
        return "mic.badge.plus"
    }

    private var recordingTimeFormatted: String {
        let m = recordingSeconds / 60
        let s = recordingSeconds % 60
        return String(format: "%d:%02d", m, s)
    }

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var shouldShowOrganizedContent: Bool {
        phase == .idle && !(draftOrganizedContent?.isEmpty ?? true)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    recordingSection

                    if hasDraft || isRecording || isFinalizing {
                        draftCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .onReceive(timer) { _ in
                if recordingTimerActive {
                    recordingSeconds += 1
                }
            }
            .onChange(of: recorder.liveSegments.count) { _, _ in
                mergeNewLiveSegments()
            }
            .onChange(of: recorder.interruptionMessage) { _, message in
                handleRecorderInterruption(message)
            }
            .navigationTitle("新建备忘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !dismissalLocked {
                        Button {
                            // 草稿和录音已经自动落盘 —— 关闭即留档，不再弹"丢弃"确认。
                            // 但若 AI 整理仍在进行，先取消并 toast，避免用户以为
                            // 关闭就等价于完成整理。dedupKey 使用 sheet 专属 key
                            // 与详情页的取消 toast 区分，避免相互去重。
                            if phase == .organizing {
                                organizeTask?.cancel()
                                organizeTask = nil
                                phase = .idle
                                statusText = "已取消 AI 整理"
                                statusDetailText = nil
                                ToastCenter.shared.show(
                                    "已取消 AI 整理",
                                    style: .info,
                                    dedupKey: "memo-sheet-organize-cancel"
                                )
                            }
                            isPresented = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.body.weight(.semibold))
                        }
                        .accessibilityIdentifier("MemoSheetClose")
                        .accessibilityLabel("关闭")
                        .accessibilityHint("录音和文字已自动保存")
                    }
                }
            }
            .onAppear {
                createPlaceholderIfNeeded()
                if autoStart && !hasDraft && !isRecording {
                    startRecording()
                }
            }
            .onDisappear {
                tearDownSession()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                flushPendingTranscriptSync()
            }
            .alert("错误", isPresented: .init(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("确定") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .alert("丢弃此次录音？", isPresented: $showDiscardAlert) {
                Button("丢弃", role: .destructive) {
                    discardDraft()
                    isPresented = false
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除已保存的录音和转写文字，此操作不可撤销")
            }
            .interactiveDismissDisabled(dismissalLocked)
        }
        .toastHost()
    }

    private var recordingSection: some View {
        VStack(spacing: 20) {
            ZStack {
                if isRecording {
                    Circle()
                        .fill(Color.red.opacity(0.25))
                        .frame(width: 160, height: 160)
                        .scaleEffect(isPulsing ? 1.3 : 1.0)
                        .animation(
                            .easeInOut(duration: 0.8).repeatForever(autoreverses: true),
                            value: isPulsing
                        )
                }

                Circle()
                    .fill(buttonColor)
                    .frame(width: 120, height: 120)
                    .shadow(color: buttonColor.opacity(0.4), radius: 12, x: 0, y: 6)

                if actionsDisabled {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.4)
                } else {
                    Image(systemName: buttonSymbol)
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white)
                        .symbolEffect(.bounce, value: isRecording)
                }
            }
            .accessibilityIdentifier("MemoRecordButton")
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isRecording ? "停止录音并补齐最后片段" : (actionsDisabled ? "处理中" : "开始录音"))
            .onTapGesture { handleRecordTap() }
            .animation(.easeInOut(duration: 0.2), value: isRecording)
            .animation(.easeInOut(duration: 0.2), value: isFinalizing)
            .onChange(of: isRecording) { _, newValue in
                isPulsing = newValue
            }

            if isRecording || isFinalizing {
                Text(recordingTimeFormatted)
                    .font(.title2.monospacedDigit().bold())
                    .foregroundStyle(isRecording ? .red : .secondary)
                    .accessibilityIdentifier("MemoRecordingTimer")
                    .transition(.opacity)
            }

            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("MemoStatusText")

            if let statusDetailText {
                Text(statusDetailText)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
        }
        .padding(.vertical, 12)
        .animation(.easeInOut(duration: 0.2), value: isRecording)
    }

    private var draftCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("当前备忘", systemImage: "doc.text.fill")
                    .font(.headline)
                Spacer()
                Text("\(draftSegmentCount) 段")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            draftStatusBanner

            if (isRecording || isFinalizing) && recorder.liveSegments.isEmpty == false {
                liveSegmentsSection
            }

            if hasDraft {
                Text(draftTranscript)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if isRecording || isFinalizing {
                Text("分段完成后会自动追加到这里")
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if shouldShowOrganizedContent, let organized = draftOrganizedContent {
                Divider()
                Label("AI 整理结果", systemImage: "sparkles")
                    .font(.subheadline.bold())
                    .foregroundStyle(.purple)
                SimpleMarkdownView(content: organized)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if hasDraft {
                Divider()

                draftActionButtons
            }
        }
        .padding(16)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("MemoDraftCard")
    }

    private var liveSegmentsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("实时片段", systemImage: "waveform.badge.magnifyingglass")
                    .font(.subheadline.bold())
                Spacer()
                Text(isFinalizing ? "正在补齐最后片段" : "录音中持续追加")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(recorder.liveSegments.suffix(4))) { segment in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(.top, 3)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(segment.text)
                                .font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(formatSegmentTimestamp(segment.endTime))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(10)
                    .background(.ultraThinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("实时片段，\(segment.text)")
                    .accessibilityHint("时间 \(formatSegmentTimestamp(segment.endTime))")
                }
            }
            .accessibilityIdentifier("MemoLiveSegments")
        }
    }

    // MARK: - Draft action buttons (1 + 3 layout)

    private var organizeButtonLabel: String {
        if organizingActive { return "整理中…" }
        if draftOrganizedContent != nil { return "重新整理" }
        return "AI 整理"
    }

    private var organizeButtonSymbol: String {
        if organizingActive { return "sparkles" }   // overridden by ProgressView in label
        if draftOrganizedContent != nil { return "arrow.triangle.2.circlepath" }
        return "sparkles"
    }

    @ViewBuilder
    private var draftActionButtons: some View {
        VStack(spacing: 12) {
            // Top: full-width primary action
            Button {
                cancelOrganizeIfActive(reason: "已取消 AI 整理")
                finalizeDraft()
            } label: {
                Label("完成并打开", systemImage: "checkmark.circle.fill")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.blue)
            .disabled(blockingForRecording)
            .accessibilityIdentifier("MemoSaveDraft")
            .accessibilityHint("保存草稿并打开详情；若 AI 整理进行中将先取消")

            HStack(spacing: 10) {
                // Continue recording
                Button {
                    cancelOrganizeIfActive(reason: "已取消 AI 整理")
                    handleRecordTap()
                } label: {
                    Label("继续录音", systemImage: "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(blockingForRecording)
                .accessibilityIdentifier("MemoContinueRecord")
                .accessibilityHint(organizingActive
                    ? "将取消 AI 整理并开始录音"
                    : "在草稿后追加新一段录音")

                // AI organize / 整理中… / 重新整理
                if LLMService.shared.isConfigured {
                    Button {
                        organizeCurrentDraft()
                    } label: {
                        HStack(spacing: 6) {
                            if organizingActive {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.purple)
                            } else {
                                Image(systemName: organizeButtonSymbol)
                            }
                            Text(organizeButtonLabel)
                        }
                        .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(.bordered)
                    .tint(.purple)
                    .disabled(blockingForRecording || organizingActive)
                    .accessibilityIdentifier("MemoAIOrganize")
                    .accessibilityLabel(organizingActive ? "正在整理草稿" : organizeButtonLabel)
                }

                // Discard
                Button {
                    cancelOrganizeIfActive(reason: "已取消 AI 整理")
                    showDiscardAlert = true
                } label: {
                    Label("丢弃", systemImage: "trash")
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(blockingForRecording)
                .accessibilityIdentifier("MemoDiscardDraft")
                .accessibilityHint("将删除已保存的录音和文字")
            }
        }
    }

    /// Cancel an in-flight AI organize task (if any) and reset phase + show toast.
    /// Used when 继续录音 / 完成 / 丢弃 are pressed during organizing.
    private func cancelOrganizeIfActive(reason: String) {
        guard organizingActive else { return }
        organizeTask?.cancel()
        organizeTask = nil
        phase = .idle
        statusText = "已取消 AI 整理"
        statusDetailText = nil
        ToastCenter.shared.show(reason, style: .info, dedupKey: "memo-organize-cancel")
    }

    private func handleRecordTap() {
        guard !actionsDisabled else { return }
        if isRecording {
            stopAndFinalize()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        startRecordingTask?.cancel()
        isStartingRecording = true
        lastMergedSegmentCount = 0
        recordingSessionDidAddText = false
        statusText = "正在准备录音"
        statusDetailText = "停顿后会自动分段转写并追加到草稿"

        // R3: build audio output URL from the placeholder memo's directory so
        // the segmented recorder writes a single WAV file we can persist after stop.
        let audioURL: URL? = {
            guard let id = currentMemoID, let memo = VoiceMemoStorage.shared.loadMemo(id: id) else {
                return nil
            }
            return VoiceMemoStorage.shared.audioOutputURL(for: memo)
        }()

        startRecordingTask = Task {
            do {
                try await VoiceMemoRecorderCoordinator.shared.startRecording(
                    owner: recorderOwner,
                    audioOutputURL: audioURL
                )
                guard !Task.isCancelled else {
                    await VoiceMemoRecorderCoordinator.shared.forceStopIfOwned(by: recorderOwner)
                    return
                }
                Self.impactMedium.impactOccurred()
                isStartingRecording = false
                phase = .recording
                statusText = "录音中"
                statusDetailText = "检测到停顿后会自动提交当前片段"
                recordingSeconds = 0
                recordingTimerActive = true
            } catch {
                isStartingRecording = false
                guard !Task.isCancelled else {
                    await VoiceMemoRecorderCoordinator.shared.forceStopIfOwned(by: recorderOwner)
                    return
                }
                Self.notificationFeedback.notificationOccurred(.error)
                phase = .idle
                statusText = "无法开始录音"
                statusDetailText = error.localizedDescription
            }
        }
    }

    private func stopAndFinalize() {
        Self.impactLight.impactOccurred()
        recordingTimerActive = false

        do {
            try VoiceMemoRecorderCoordinator.shared.stopRecording(owner: recorderOwner)
        } catch {
            phase = .idle
            statusText = "录音任务已结束"
            statusDetailText = error.localizedDescription
            return
        }

        phase = .finalizing
        statusText = "正在补齐最后片段"
        statusDetailText = "已录到的内容不会丢失"

        finalizeTask?.cancel()
        finalizeTask = Task {
            do {
                _ = try await VoiceMemoRecorderCoordinator.shared.awaitFinalizedSegments(owner: recorderOwner)
                guard !Task.isCancelled else { return }
                mergeNewLiveSegments()

                phase = .idle
                if !recordingSessionDidAddText {
                    statusText = hasDraft ? "本次录音未新增有效语音" : "没有识别到有效语音"
                    statusDetailText = hasDraft ? "草稿已保留，可继续录音" : "请靠近麦克风后重试"
                    return
                }

                draftOrganizedContent = nil
                Self.notificationFeedback.notificationOccurred(.success)
                statusText = "最新片段已加入草稿"
                statusDetailText = "已累计 \(draftSegmentCount) 段录音；可手动按 AI 整理"
                // ⚠️ 不再自动 AI 整理 —— iter-1 修复 B1：自动整理会让「继续录音」感觉无响应。
                // 改为手动按 AI 整理触发（draftActionButtons 中的按钮）。
            } catch {
                guard !Task.isCancelled else { return }
                Self.notificationFeedback.notificationOccurred(.error)
                phase = .idle
                statusText = "补齐最后片段失败"
                statusDetailText = error.localizedDescription
            }
        }
    }

    private func mergeNewLiveSegments() {
        let segments = recorder.liveSegments.sorted { $0.index < $1.index }
        guard lastMergedSegmentCount <= segments.count else {
            lastMergedSegmentCount = 0
            return
        }

        let newSegments = segments.dropFirst(lastMergedSegmentCount)
        guard newSegments.isEmpty == false else { return }

        for segment in newSegments {
            if let merged = VoiceMemoTextMerge.append(existing: draftTranscript, newSegment: segment.text) {
                draftTranscript = merged
                draftSegmentCount += 1
                recordingSessionDidAddText = true
            }
        }
        lastMergedSegmentCount = segments.count

        // 增量落盘（debounced） —— 即使用户中途崩溃 / 强杀，已转写文字也写入磁盘
        guard let id = currentMemoID, recordingSessionDidAddText else { return }
        scheduleDebouncedFlush(memoID: id)
    }

    /// Coalesce multiple ASR-segment-arrived events into one disk write per ~500ms.
    /// Avoids hammering the JSON encoder + atomic-write pipeline on long recordings.
    private func scheduleDebouncedFlush(memoID id: UUID) {
        pendingFlushTranscript = draftTranscript
        flushTask?.cancel()
        flushTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            guard let snapshot = pendingFlushTranscript else { return }
            pendingFlushTranscript = nil
            _ = try? VoiceMemoStorage.shared.updateMemo(id: id) { memo in
                memo.rawTranscript = snapshot
                // 第一段落盘后由 .recording → .transcribing：仍在录音，但已有内容。
                if memo.status == .recording || memo.status == nil {
                    memo.status = .transcribing
                }
            }
            if !didShowSavedToast {
                didShowSavedToast = true
                ToastCenter.shared.show(
                    "已自动保存到本地，可在列表删除",
                    style: .success,
                    dedupKey: "memo-autosaved-\(id.uuidString)"
                )
            }
        }
    }

    /// Synchronous flush used on background-entry / sheet teardown to make
    /// sure the most recent transcript is on disk before the OS suspends us.
    private func flushPendingTranscriptSync() {
        flushTask?.cancel()
        flushTask = nil
        guard let id = currentMemoID, let snapshot = pendingFlushTranscript ?? (recordingSessionDidAddText ? draftTranscript : nil) else {
            return
        }
        pendingFlushTranscript = nil
        _ = try? VoiceMemoStorage.shared.updateMemo(id: id) { memo in
            memo.rawTranscript = snapshot
            if memo.status == .recording || memo.status == nil {
                memo.status = .transcribing
            }
        }
    }

    private func createPlaceholderIfNeeded() {
        guard !hasCreatedPlaceholder else { return }
        let memo = VoiceMemo(rawTranscript: "", status: .recording)
        do {
            try VoiceMemoStorage.shared.saveMemo(memo)
            currentMemoID = memo.id
            hasCreatedPlaceholder = true
            // R2: process-wide in-flight 互斥锁，防 cleanupOrphans 误删
            ActiveRecordingRegistry.shared.registerMemo(memo.id)
        } catch {
            // 落盘失败不阻塞流程，finalizeDraft 会走 fallback 全量 saveMemo
            print("[VoiceMemo] placeholder save failed: \(error)")
        }
    }

    private func organizeCurrentDraft() {
        guard hasDraft, !isRecording, !isFinalizing, !isSaving else { return }
        organizeTask?.cancel()
        phase = .organizing
        statusText = "AI 正在整理草稿"
        statusDetailText = "整理失败不会影响原始转写"

        let text = draftTranscript
        organizeTask = Task {
            do {
                let organized = try await LLMService.shared.organizeVoiceMemo(text: text)
                guard !Task.isCancelled else { return }
                guard draftTranscript == text else {
                    phase = .idle
                    return
                }
                draftOrganizedContent = organized
                phase = .idle
                statusText = "AI 整理完成"
                statusDetailText = "可继续录音或直接保存"
                if let id = currentMemoID {
                    let org = organized
                    _ = try? VoiceMemoStorage.shared.updateMemo(id: id) { memo in
                        memo.organizedContent = org
                        memo.organizingModel = "LLM"
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                phase = .idle
                errorMessage = "AI 整理失败: \(error.localizedDescription)"
                statusText = "AI 整理失败"
                statusDetailText = "原始草稿已保留，可稍后重试"
            }
        }
    }

    private func finalizeDraft() {
        guard hasDraft, !actionsDisabled, !isRecording else { return }
        let text = draftTranscript
        let organized = draftOrganizedContent

        phase = .saving
        statusText = "正在完成"
        statusDetailText = "正在补齐元数据"

        saveTask?.cancel()
        saveTask = Task {
            var titleText: String?
            var tagsResult: [String] = []
            if LLMService.shared.isConfigured,
               let titleAndTags = try? await LLMService.shared.generateMemoTitleAndTags(text: organized ?? text) {
                titleText = titleAndTags.title
                tagsResult = titleAndTags.tags
            }

            // 优先走增量更新（placeholder 已落盘）
            if let id = currentMemoID {
                // 把任何挂起的 debounce flush 立刻完成，避免 finalize 后被覆盖
                flushTask?.cancel(); flushTask = nil; pendingFlushTranscript = nil

                let recordedURL = recorder.lastRecordedAudioURL
                let recordedDuration = recorder.lastRecordedDuration
                let updated = (try? VoiceMemoStorage.shared.updateMemo(id: id) { memo in
                    memo.rawTranscript = text
                    memo.status = .completed
                    if let title = titleText {
                        memo.title = title
                    }
                    if !tagsResult.isEmpty {
                        memo.tags = tagsResult
                    }
                    if let organized {
                        memo.organizedContent = organized
                        memo.organizingModel = "LLM"
                    }
                    // R3: persist audio metadata so list can render duration / open
                    // audio playback. recoverOrphans path will pick up audio.wav even
                    // if audioFileName is missing, but writing it here is cleaner.
                    if let url = recordedURL {
                        memo.audioFileName = url.lastPathComponent
                    }
                    if let d = recordedDuration, d > 0 {
                        memo.duration = d
                    }
                })

                guard !Task.isCancelled else { return }
                if let updated {
                    Self.notificationFeedback.notificationOccurred(.success)
                    ActiveRecordingRegistry.shared.unregisterMemo(id)
                    // 同步释放 ownership，确保详情页 onAppear 后立刻按追加录音不会撞 race。
                    VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
                    onSave(updated)
                    isPresented = false
                    return
                }
                // 走到这里说明 update 失败 → fallback 到全量 save
                // 清理坏 placeholder：从注册表 unregister + 删除磁盘记录，
                // 避免列表里残留一条 .failed 旧 placeholder。
                ActiveRecordingRegistry.shared.unregisterMemo(id)
                if let stale = VoiceMemoStorage.shared.loadMemo(id: id) {
                    try? VoiceMemoStorage.shared.deleteMemo(stale)
                }
                currentMemoID = nil
            }

            // Fallback：placeholder 没建成功 / update 失败 → 走原始全量 saveMemo
            var memo = VoiceMemo(rawTranscript: text, status: .completed)
            if let title = titleText {
                memo.title = title
            }
            if !tagsResult.isEmpty {
                memo.tags = tagsResult
            }
            if let organized {
                memo.organizedContent = organized
                memo.organizingModel = "LLM"
            }

            do {
                try VoiceMemoStorage.shared.saveMemo(memo)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .idle
                errorMessage = "保存失败: \(error.localizedDescription)"
                statusText = "保存失败"
                statusDetailText = "请稍后重试"
                return
            }

            guard !Task.isCancelled else { return }
            Self.notificationFeedback.notificationOccurred(.success)
            // 同步释放 ownership，避免 race。
            VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
            onSave(memo)
            isPresented = false
        }
    }

    private func discardDraft() {
        guard !isDiscarding else { return }
        isDiscarding = true
        startRecordingTask?.cancel()
        startRecordingTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil
        organizeTask?.cancel()
        organizeTask = nil
        saveTask?.cancel()
        saveTask = nil
        flushTask?.cancel()
        flushTask = nil
        pendingFlushTranscript = nil

        // 显式从磁盘删除 placeholder（已被增量更新过），并解锁 in-flight 注册
        let discardedID = currentMemoID
        if let id = discardedID {
            ActiveRecordingRegistry.shared.unregisterMemo(id)
            if let memo = VoiceMemoStorage.shared.loadMemo(id: id) {
                try? VoiceMemoStorage.shared.deleteMemo(memo)
            }
        }
        currentMemoID = nil
        hasCreatedPlaceholder = false
        didShowSavedToast = false
        let dedupSuffix = discardedID?.uuidString ?? UUID().uuidString
        ToastCenter.shared.show("已丢弃", style: .info, dedupKey: "memo-discarded-\(dedupSuffix)")

        draftTranscript = ""
        draftOrganizedContent = nil
        draftSegmentCount = 0
        lastMergedSegmentCount = 0
        recordingSessionDidAddText = false
        isStartingRecording = false
        phase = .idle
        statusText = "点击按钮开始录音"
        statusDetailText = "停顿后会自动分段转写并追加到草稿"
        recordingTimerActive = false
        // 同步释放 ownership（Sheet 即将 dismiss）
        VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
        isDiscarding = false
    }

    private var draftStatusBanner: AnyView {
        let text: String
        let color: Color

        if isOrganizing {
            // Organizing 态：胶囊内嵌 ProgressView + 文案 + 取消按钮
            return AnyView(
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.purple)
                    Text("AI 正在整理草稿…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.purple)
                    Spacer(minLength: 8)
                    Button {
                        organizeTask?.cancel()
                        organizeTask = nil
                        phase = .idle
                        statusText = "已取消 AI 整理"
                        statusDetailText = nil
                    } label: {
                        Text("取消")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.purple.opacity(0.18), in: Capsule())
                    }
                    .accessibilityIdentifier("MemoOrganizingCancel")
                    .accessibilityLabel("取消整理")
                    .accessibilityHint("停止 AI 整理，回到草稿编辑")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.purple.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("MemoOrganizingBanner")
            )
        }

        if isRecording {
            text = "录音中（已自动保存）"
            color = .red
        } else if isFinalizing {
            text = "正在补齐最后片段"
            color = .blue
        } else if statusText == "AI 整理完成" {
            text = "AI 整理完成"
            color = .green
        } else if statusText == "最新片段已加入草稿" {
            text = "刚刚已转写并追加"
            color = .green
        } else if statusText == "AI 整理失败" {
            text = "AI 整理失败，可稍后重试"
            color = .red
        } else {
            return AnyView(EmptyView())
        }

        return AnyView(
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        )
    }

    private func formatSegmentTimestamp(_ time: TimeInterval) -> String {
        let seconds = Int(time.rounded(.down))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func tearDownSession() {
        // 兜底：sheet 异常关闭时把 status 推到 .failed（recoverOrphans 会在下次启动
        // 也兜一次，但本次有机会就立刻写）。同时把任何挂起的 transcript flush 写盘。
        flushPendingTranscriptSync()
        if let id = currentMemoID, !isDiscarding {
            _ = try? VoiceMemoStorage.shared.updateMemo(id: id) { memo in
                if memo.status == .recording || memo.status == .transcribing {
                    memo.status = .failed
                }
            }
            ActiveRecordingRegistry.shared.unregisterMemo(id)
        }
        recordingTimerActive = false
        isStartingRecording = false
        startRecordingTask?.cancel()
        startRecordingTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil
        organizeTask?.cancel()
        organizeTask = nil
        saveTask?.cancel()
        saveTask = nil
        flushTask?.cancel()
        flushTask = nil
        phase = .idle
        // 同步释放 ownership，确保 view tree 销毁前 currentOwner 已清空，
        // 避免详情页 onAppear 立刻 acquire 撞 race。
        VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
    }

    private func handleRecorderInterruption(_ message: String?) {
        guard let message, isRecording || isFinalizing || isStartingRecording else { return }
        startRecordingTask?.cancel()
        startRecordingTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil
        organizeTask?.cancel()
        organizeTask = nil
        recordingTimerActive = false
        isStartingRecording = false
        phase = .idle
        statusText = "录音已中断"
        statusDetailText = hasDraft ? "已转写的内容已保留，可重新开始" : "请重新开始录音"
        errorMessage = message
        VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
    }
}
