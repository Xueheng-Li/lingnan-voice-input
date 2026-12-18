import SwiftUI
import Combine

struct VoiceMemoDetailView: View {
    private struct AlertContent: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private enum AppendMergeOutcome {
        case merged(String)
        case blankTranscript
        case memoDeleted
    }

    private struct EditDraft {
        var rawTranscript: String
        var organizedContent: String?
        var selectedTab: Int

        var hasOrganizedContent: Bool {
            !(organizedContent?.isEmpty ?? true)
        }
    }

    private enum AppendPhase: Equatable {
        case idle
        case starting
        case recording
        case transcribing
        case merging
    }

    private struct AppendError: Equatable {
        let title: String
        let message: String
        let retryable: Bool
    }

    let memoId: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = VoiceMemoRecorderCoordinator.shared.recorder
    @State private var memo: VoiceMemo?
    @State private var isLoading = true
    @State private var missingMemoMessage: String?
    @State private var isOrganizing = false
    @State private var appendPhase: AppendPhase = .idle
    @State private var appendRecordingSeconds: Int = 0
    @State private var appendTimerActive = false
    @State private var appendSessionTranscript = ""
    @State private var appendSessionSegmentCount = 0
    @State private var appendLastMergedSegmentCount = 0
    @State private var showCopied = false
    @State private var showCopySuccess = false
    @State private var selectedTab = 0
    @State private var activeAlert: AlertContent?
    @State private var editDraft: EditDraft?
    @State private var contentVersion: UUID = UUID()
    @State private var organizeTask: Task<Void, Never>?
    @State private var appendTask: Task<Void, Never>?
    @State private var copyToastText = "已复制"
    @State private var showExportSheet = false
    @State private var appendError: AppendError?
    @State private var showCancelAppendDialog = false
    @State private var stopPulse = false
    @State private var bannerDotOn: Bool = true

    @State private var recorderOwner: VoiceMemoRecorderCoordinator.Owner

    private static let impactMedium = UIImpactFeedbackGenerator(style: .medium)
    private static let impactLight = UIImpactFeedbackGenerator(style: .light)
    private static let notificationFeedback = UINotificationFeedbackGenerator()

    let appendTimerPublisher = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(memoId: UUID) {
        self.memoId = memoId
        _recorderOwner = State(initialValue: .detailAppend(memoId, UUID()))
    }

    // MARK: - Append phase derivations

    private var isAppendStarting: Bool { appendPhase == .starting }
    private var isAppendRecording: Bool { appendPhase == .recording }
    private var isAppendTranscribing: Bool {
        appendPhase == .transcribing || appendPhase == .merging
    }

    private var appendTimeFormatted: String {
        let m = appendRecordingSeconds / 60
        let s = appendRecordingSeconds % 60
        return String(format: "%d:%02d", m, s)
    }

    private var actionsDisabled: Bool {
        isAppendStarting || isAppendRecording || isAppendTranscribing || isOrganizing || isEditing
    }

    /// 与 `actionsDisabled` 不同，这里**故意排除** `isOrganizing`：
    /// 追加录音应能打断进行中的 AI 整理（与 Sheet 的“继续录音”一致），
    /// 真正阻塞的只有 append/edit 自身的流程。
    private var appendButtonDisabled: Bool {
        appendFlowLocked || isEditing
    }

    private var appendFlowLocked: Bool {
        appendPhase != .idle
    }

    private var isEditing: Bool {
        editDraft != nil
    }

    private var hasAppendSessionDraft: Bool {
        !appendSessionTranscript.isEmpty
    }

    private var editSelectedTabBinding: Binding<Int> {
        Binding(
            get: { editDraft?.selectedTab ?? selectedTab },
            set: { newValue in
                guard var draft = editDraft else { return }
                draft.selectedTab = newValue
                editDraft = draft
            }
        )
    }

    private var editingRawTextBinding: Binding<String> {
        Binding(
            get: { editDraft?.rawTranscript ?? "" },
            set: { newValue in
                guard var draft = editDraft else { return }
                draft.rawTranscript = newValue
                editDraft = draft
            }
        )
    }

    private var editingOrganizedTextBinding: Binding<String> {
        Binding(
            get: { editDraft?.organizedContent ?? "" },
            set: { newValue in
                guard var draft = editDraft else { return }
                draft.organizedContent = newValue
                editDraft = draft
            }
        )
    }

    var body: some View {
        Group {
            if let memo = memo {
                contentView(memo)
            } else if isLoading {
                ProgressView("加载中...")
            } else {
                missingMemoView
            }
        }
        .navigationBarBackButtonHidden(appendFlowLocked)
        .onAppear { loadMemo() }
        .onChange(of: recorder.interruptionMessage) { _, message in
            handleRecorderInterruption(message)
        }
        .onDisappear {
            // Snapshot phase / owner / transcript before any view-state mutation.
            let phase = appendPhase
            let owner = recorderOwner
            let memoIdLocal = memoId
            let transcriptSnapshot = appendSessionTranscript
            let segmentCount = appendSessionSegmentCount
            let lastMergedCount = appendLastMergedSegmentCount

            // Always tear down view-only timers / organize + transient flags.
            appendTimerActive = false
            organizeTask?.cancel()
            organizeTask = nil
            appendError = nil
            stopPulse = false

            switch phase {
            case .recording:
                // ⭐ User left while actively recording — auto-save in background.
                // Cancel the (idle in this state) appendTask; the detached task
                // will own the rest (stop → finalize → merge → write storage).
                appendTask?.cancel()
                appendTask = nil
                appendPhase = .idle
                appendSessionTranscript = ""
                appendSessionSegmentCount = 0
                appendLastMergedSegmentCount = 0
                // Spawn task. Captures only value types + globals; the static
                // helper is @MainActor-isolated so use a plain Task (avoid
                // the detached → main-actor hop dance).
                Task {
                    await VoiceMemoDetailView.performAutoSaveOnDisappear(
                        memoId: memoIdLocal,
                        owner: owner,
                        transcriptSnapshot: transcriptSnapshot,
                        segmentCount: segmentCount,
                        lastMergedSegmentCount: lastMergedCount
                    )
                }

            case .transcribing, .merging:
                // stop has already been issued; the in-flight `appendTask` is
                // already running stopRecording → awaitFinalize → merge →
                // updateMemo → toast. Do NOT cancel it. Its captures (memoId,
                // recorderOwner, @State storage refs, globals) keep it alive
                // past view dealloc; SwiftUI runtime retains @State storage
                // until the task completes. The task will fire its own toast.
                appendPhase = .idle
                appendSessionTranscript = ""
                appendSessionSegmentCount = 0
                appendLastMergedSegmentCount = 0
                // Intentionally NOT calling releaseOwnership — appendTask
                // owns the lifecycle and will release via awaitFinalizedSegments.

            case .starting:
                // Recorder may not have actually started yet. Cancel the
                // start task and force-release; nothing to save.
                appendTask?.cancel()
                appendTask = nil
                appendPhase = .idle
                appendSessionTranscript = ""
                appendSessionSegmentCount = 0
                appendLastMergedSegmentCount = 0
                VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: owner)

            case .idle:
                // Normal teardown — release defensively (idempotent if not owned).
                appendTask?.cancel()
                appendTask = nil
                appendSessionTranscript = ""
                appendSessionSegmentCount = 0
                appendLastMergedSegmentCount = 0
                VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: owner)
            }
        }
    }

    // MARK: - Content View

    private func contentView(_ memo: VoiceMemo) -> some View {
        Group {
            if let draft = editDraft {
                // Non-scrolling layout so TextEditor fills remaining space
                VStack(alignment: .leading, spacing: 12) {
                    Text(editingHintText)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if draft.hasOrganizedContent {
                        Picker("", selection: editSelectedTabBinding) {
                            Text("AI 整理").tag(0)
                            Text("原始转写").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("MemoContentPicker")
                    }

                    if draft.selectedTab == 0, let organized = draft.organizedContent, !organized.isEmpty {
                        organizedSection(organized)
                    } else {
                        rawTranscriptSection(draft.rawTranscript)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.horizontal)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        headerSection(memo)

                        // Inline error banner (recoverable errors during append flow)
                        if let appendError, !appendFlowLocked {
                            appendErrorBanner(appendError)
                        }

                        if hasAppendSessionDraft || isAppendRecording || isAppendTranscribing {
                            appendSessionSection
                        }

                        // Tab picker: organized vs raw
                        if hasOrganizedContent(memo.organizedContent) {
                            Picker("", selection: $selectedTab) {
                                Text("AI 整理").tag(0)
                                Text("原始转写").tag(1)
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("MemoContentPicker")
                        }

                        // Content with long-press to edit + copy icon
                        // (dim during append flow to signal stale)
                        Group {
                            if selectedTab == 0, let organized = memo.organizedContent, hasOrganizedContent(organized) {
                                organizedSection(organized)
                                    .id(contentVersion)
                            } else {
                                rawTranscriptSection(memo.rawTranscript)
                                    .id(contentVersion)
                            }
                        }
                        .opacity(appendFlowLocked ? 0.55 : 1.0)
                        .allowsHitTesting(!appendFlowLocked)
                    }
                    .padding()
                }
            }
        }
        .onReceive(appendTimerPublisher) { _ in
            if appendTimerActive {
                appendRecordingSeconds += 1
            }
        }
        .onChange(of: recorder.liveSegments.count) { _, _ in
            mergeAppendSessionSegments()
        }
        .navigationTitle(memo.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showExportSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(memo.rawTranscript.isEmpty)
                .accessibilityIdentifier("MemoExportButton")
                .accessibilityLabel("导出")
                .accessibilityHint(memo.rawTranscript.isEmpty ? "暂无可导出内容" : "导出语音备忘为多种文档格式")
            }
        }
        .sheet(isPresented: $showExportSheet) {
            if let memo = self.memo {
                ExportSheet(content: memo)
            }
        }
        .safeAreaInset(edge: .bottom) {
            floatingBottomButtons(memo)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if appendFlowLocked {
                topAppendBanner
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !isEditing && !appendFlowLocked {
                Button {
                    copyContent()
                } label: {
                    Image(systemName: showCopySuccess ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 18))
                        .foregroundStyle(showCopySuccess ? .green : .secondary)
                        .padding(12)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }
                .padding(.trailing, 20)
                .padding(.bottom, 56)
                .accessibilityIdentifier("MemoCopyIcon")
                .accessibilityLabel("复制")
            }
        }
        .animation(.easeInOut(duration: 0.2), value: appendFlowLocked)
        .overlay {
            if showCopied { copiedToast }
            if isOrganizing { organizingOverlay }
        }
        .alert(activeAlert?.title ?? "提示", isPresented: .init(
            get: { activeAlert != nil },
            set: { if !$0 { activeAlert = nil } }
        )) {
            Button("确定") { activeAlert = nil }
        } message: {
            Text(activeAlert?.message ?? "")
        }
        .confirmationDialog(
            "丢弃本次追加？",
            isPresented: $showCancelAppendDialog,
            titleVisibility: .visible
        ) {
            Button("丢弃", role: .destructive) { cancelAppendRecording() }
            Button("继续录音", role: .cancel) {}
        } message: {
            Text("已录的内容将不会保存到本备忘。")
        }
    }

    // MARK: - Header

    private func headerSection(_ memo: VoiceMemo) -> some View {
        HStack(spacing: 12) {
            Label(memo.dateFormatted, systemImage: "calendar")
            Label("\(memo.wordCount)字", systemImage: "character.cursor.ibeam")
            if hasOrganizedContent(memo.organizedContent) {
                Label("已整理", systemImage: "sparkles")
                    .foregroundStyle(.purple)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("MemoDetailHeader")
    }

    // MARK: - Top sticky append banner

    private var topBannerAccent: Color {
        switch appendPhase {
        case .recording:               return .red
        case .transcribing, .merging:  return .blue
        case .starting:                return .orange
        case .idle:                    return .clear
        }
    }

    private var topBannerLabel: String {
        switch appendPhase {
        case .recording:               return "追加录音中"
        case .transcribing, .merging:  return "正在补齐…"
        case .starting:                return "准备中…"
        case .idle:                    return ""
        }
    }

    @ViewBuilder
    private var topAppendBanner: some View {
        let accent = topBannerAccent
        HStack(spacing: 10) {
            Circle()
                .fill(accent)
                .frame(width: 10, height: 10)
                .opacity(isAppendRecording ? (bannerDotOn ? 1.0 : 0.35) : 0.85)
                .animation(.easeInOut(duration: 0.6), value: bannerDotOn)
                .task(id: appendPhase) {
                    // 仅 recording 态驱动闪烁；其他态停在稳定可见。
                    // task(id:) 在 appendPhase 变化或 view disappear 时自动取消。
                    guard appendPhase == .recording else {
                        bannerDotOn = true
                        return
                    }
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        if Task.isCancelled { break }
                        bannerDotOn.toggle()
                    }
                }

            Text(topBannerLabel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)

            if isAppendRecording {
                Text(appendTimeFormatted)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(accent)
            }

            Divider().frame(height: 14)

            Text("已追加 \(appendSessionSegmentCount) 段")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(0)
                .accessibilityHidden(true) // 由 banner 整体 a11y 元素承载

            Spacer(minLength: 8)

            if isAppendRecording {
                // 仅保留灰色 X (丢弃) 入口；停止动作下移到底部 hero，
                // 形成「顶部 = 状态/丢弃，底部 = 主动作」的清晰分工。
                Button {
                    showCancelAppendDialog = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .background(.ultraThinMaterial, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("MemoAppendCancelBanner")
                .accessibilityLabel("丢弃追加")
                .accessibilityHint("丢弃本次追加录音内容，不并入备忘")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Capsule()
                .fill(accent.opacity(0.10))
                .overlay(Capsule().stroke(accent.opacity(0.35), lineWidth: 1))
        )
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MemoAppendTopBanner")
    }

    // MARK: - Append error inline banner

    private func appendErrorBanner(_ err: AppendError) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(err.title)
                    .font(.subheadline.weight(.semibold))
                Text(err.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            if err.retryable {
                Button("重试") {
                    appendError = nil
                    startAppendRecording()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.orange)
                .accessibilityIdentifier("MemoAppendErrorRetry")
            }

            Button {
                appendError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .accessibilityIdentifier("MemoAppendErrorDismiss")
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.orange.opacity(0.4), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MemoAppendErrorBanner")
    }

    private var appendSessionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最近片段")
                .font(.caption.weight(.medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            if recorder.liveSegments.isEmpty == false {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(recorder.liveSegments.suffix(4))) { segment in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(segment.text)
                                .font(.subheadline)
                            Text(formatSegmentTimestamp(segment.endTime))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("本次追加片段，\(segment.text)")
                        .accessibilityHint("时间 \(formatSegmentTimestamp(segment.endTime))")
                    }
                }
                .accessibilityIdentifier("MemoAppendLiveSegments")
            } else if isAppendRecording {
                Text("停顿后会自动把新片段加入这里")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if isAppendTranscribing {
                Text("正在补齐最后片段...")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("MemoAppendSessionSection")
    }

    // MARK: - Organized Content

    private func organizedSection(_ content: String) -> some View {
        contentCard {
            VStack(alignment: .leading, spacing: 8) {
                Label("AI 智能整理", systemImage: "sparkles")
                    .font(.headline)
                    .foregroundStyle(.purple)

                if isEditing {
                    TextEditor(text: editingOrganizedTextBinding)
                        .id("memo-edit-organized")
                        .font(.body)
                        .frame(maxHeight: .infinity)
                        .accessibilityIdentifier("MemoTextEditor")
                } else {
                    SimpleMarkdownView(content: content)
                        .contentShape(Rectangle())
                }

                if !isEditing {
                    Text("长按内容可编辑")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .accessibilityIdentifier("MemoOrganizedContent")
    }

    // MARK: - Raw Transcript

    private func rawTranscriptSection(_ text: String) -> some View {
        contentCard {
            VStack(alignment: .leading, spacing: 8) {
                Label("原始转写", systemImage: "doc.text")
                    .font(.headline)

                if isEditing {
                    TextEditor(text: editingRawTextBinding)
                        .id("memo-edit-raw")
                        .font(.body)
                        .frame(maxHeight: .infinity)
                        .accessibilityIdentifier("MemoTextEditor")
                } else {
                    Text(text)
                        .font(.body)
                }

                if !isEditing {
                    Text("长按内容可编辑")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .accessibilityIdentifier("MemoRawTranscript")
    }

    // MARK: - Content Card (with long-press edit + copy icon)

    @ViewBuilder
    private func contentCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if isEditing {
            // Simple layout without card chrome to maximize editing area
            VStack(alignment: .leading) {
                content()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12))
                .onLongPressGesture(minimumDuration: 2.0) {
                guard !actionsDisabled else { return }
                Self.impactMedium.impactOccurred()
                beginEditing()
            }
        }
    }

    // MARK: - Floating Bottom Buttons

    @ViewBuilder
    private func floatingBottomButtons(_ memo: VoiceMemo) -> some View {
        Group {
            if isEditing {
                editingButtonRow
            } else if appendFlowLocked {
                HStack { Spacer(); heroAppendButton; Spacer() }
            } else {
                normalButtonRow(memo)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .animation(.snappy(duration: 0.25), value: appendFlowLocked)
        .animation(.snappy(duration: 0.25), value: isEditing)
    }

    private var editingButtonRow: some View {
        HStack {
            Button {
                cancelEditing()
            } label: {
                Label("取消", systemImage: "xmark")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(.gray)
            .accessibilityIdentifier("MemoEditCancel")

            Spacer()

            Button {
                saveEditedContent()
            } label: {
                Label("完成", systemImage: "checkmark")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .accessibilityIdentifier("MemoEditDone")
        }
    }

    private func normalButtonRow(_ memo: VoiceMemo) -> some View {
        HStack {
            if LLMService.shared.isConfigured {
                Button {
                    reOrganize()
                } label: {
                    Label(
                        memo.organizedContent != nil ? "重新整理" : "AI 整理",
                        systemImage: "sparkles"
                    )
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .disabled(actionsDisabled)
                .accessibilityIdentifier("MemoReOrganizeButton")
            }

            Spacer()

            Button {
                startAppendRecording()
            } label: {
                Label("追加录音", systemImage: "mic.badge.plus")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(appendButtonDisabled)
            .accessibilityIdentifier("MemoAppendRecordButton")
        }
    }

    @ViewBuilder
    private var heroAppendButton: some View {
        switch appendPhase {
        case .recording:                 heroStopButton
        case .transcribing, .merging:    heroTranscribingButton
        case .starting:                  heroStartingButton
        case .idle:                      EmptyView()
        }
    }

    private var heroStopButton: some View {
        Button {
            stopAppendRecording()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 22, weight: .bold))
                Text("停止录音")
                    .font(.body.weight(.semibold))
            }
            .foregroundStyle(.white)
            .frame(minWidth: 200, minHeight: 56)
            .padding(.horizontal, 28)
            .background(
                Capsule().fill(Color.red)
                    .shadow(color: .red.opacity(0.5), radius: 16, x: 0, y: 6)
            )
            .overlay(
                Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1)
            )
            .scaleEffect(stopPulse ? 1.04 : 1.0)
            .animation(.easeInOut(duration: 0.85), value: stopPulse)
        }
        .accessibilityIdentifier("MemoAppendStopHeroButton")
        .accessibilityLabel("停止追加录音")
        .accessibilityHint("点击停止录音并把内容追加到备忘")
        .task(id: appendPhase) {
            // Drive the pulse via a structured-concurrency loop so the
            // scaleEffect actually toggles repeatedly. Without this, setting
            // stopPulse=true once never re-animates.
            guard appendPhase == .recording else {
                stopPulse = false
                return
            }
            while !Task.isCancelled, appendPhase == .recording {
                stopPulse.toggle()
                try? await Task.sleep(for: .milliseconds(850))
            }
            stopPulse = false
        }
    }

    private var heroTranscribingButton: some View {
        Button {} label: {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text("补齐中…")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(minWidth: 240, minHeight: 56)
            .padding(.horizontal, 28)
            .background(Capsule().fill(Color.gray))
        }
        .disabled(true)
        .accessibilityIdentifier("MemoAppendTranscribingButton")
        .accessibilityLabel("正在补齐最后片段")
    }

    private var heroStartingButton: some View {
        Button {} label: {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text("准备中…")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(minWidth: 240, minHeight: 56)
            .padding(.horizontal, 28)
            .background(Capsule().fill(Color.gray))
        }
        .disabled(true)
        .accessibilityIdentifier("MemoAppendStartingButton")
        .accessibilityLabel("正在准备录音")
    }

    // MARK: - Actions

    private func loadMemo() {
        isLoading = true
        guard let loaded = VoiceMemoStorage.shared.loadMemo(id: memoId) else {
            markMemoMissing()
            return
        }
        missingMemoMessage = nil
        isLoading = false
        memo = loaded
        selectedTab = normalizedSelectedTab(for: loaded, preferred: selectedTab)
    }

    private func saveEditedContent() {
        guard let draft = editDraft else { return }

        do {
            let updated = try VoiceMemoStorage.shared.updateMemo(id: memoId) { memo in
                let rawChanged = memo.rawTranscript != draft.rawTranscript
                let originalOrganized = memo.organizedContent
                let draftOrganized = draft.organizedContent?.isEmpty == true ? nil : draft.organizedContent
                let organizedEdited = originalOrganized != draftOrganized

                memo.rawTranscript = draft.rawTranscript
                if originalOrganized != nil || draftOrganized != nil {
                    memo.organizedContent = draftOrganized
                }

                if rawChanged && !organizedEdited {
                    memo.organizedContent = nil
                    memo.organizingModel = nil
                }
            }
            memo = updated
            NotificationCenter.default.post(name: .voiceMemoDidUpdate, object: updated.id)
            selectedTab = normalizedSelectedTab(for: updated, preferred: draft.selectedTab)
            editDraft = nil
            contentVersion = UUID()
            Self.impactLight.impactOccurred()
        } catch {
            if isMissingMemoError(error) {
                markMemoMissing()
                presentAlert(title: "备忘录不存在", message: "这条备忘录可能已被删除，无法保存修改。")
            } else {
                presentAlert(title: "保存失败", message: error.localizedDescription)
            }
            // 保持 editDraft 以便用户重试
        }
    }

    private func copyContent() {
        let text: String
        let copiedLabel: String
        if selectedTab == 0, let organized = self.memo?.organizedContent {
            text = organized
            copiedLabel = "已复制 AI 整理内容"
        } else {
            text = self.memo?.rawTranscript ?? ""
            copiedLabel = "已复制原始转写"
        }
        UIPasteboard.general.string = text

        withAnimation(.easeInOut) {
            showCopied = true
            showCopySuccess = true
            copyToastText = copiedLabel
        }
        Self.notificationFeedback.notificationOccurred(.success)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut) {
                showCopied = false
                showCopySuccess = false
            }
        }
    }

    private func reOrganize() {
        guard !isEditing, !isAppendStarting, !isAppendRecording, !isAppendTranscribing else { return }
        guard let current = VoiceMemoStorage.shared.loadMemo(id: memoId) else {
            markMemoMissing()
            presentAlert(title: "无法整理", message: "这条备忘录可能已被删除。")
            return
        }
        let transcript = current.rawTranscript
        isOrganizing = true

        organizeTask?.cancel()
        organizeTask = Task {
            do {
                async let organizedTask = LLMService.shared.organizeVoiceMemo(text: transcript)
                async let titleAndTagsTask = LLMService.shared.generateMemoTitleAndTags(text: transcript)

                let organized = try await organizedTask
                let titleAndTags = try? await titleAndTagsTask

                guard !Task.isCancelled else { return }

                await MainActor.run {
                    guard let latest = VoiceMemoStorage.shared.loadMemo(id: memoId) else {
                        isOrganizing = false
                        markMemoMissing()
                        presentAlert(title: "无法整理", message: "这条备忘录已被删除。")
                        return
                    }
                    do {
                        guard latest.rawTranscript == transcript else {
                            isOrganizing = false
                            return
                        }
                        let updated = try VoiceMemoStorage.shared.updateMemo(id: memoId) { memo in
                            memo.organizedContent = organized
                            memo.organizingModel = "LLM"
                            if let titleAndTags {
                                memo.title = titleAndTags.title
                                memo.tags = titleAndTags.tags.isEmpty ? nil : titleAndTags.tags
                            }
                            // R7 Flag D: a Watch-origin memo arrives here at .transcribing;
                            // manual organize is its terminal step too → converge on .completed
                            // (parity with the reconciler), so the "AI 整理中…" gate clears and
                            // it no longer looks stuck. Phone-recorded memos (status nil/.completed)
                            // are left untouched.
                            if memo.status == .transcribing { memo.status = .completed }
                        }
                        memo = updated
                        selectedTab = normalizedSelectedTab(for: updated, preferred: 0)
                        contentVersion = UUID()
                        NotificationCenter.default.post(name: .voiceMemoDidUpdate, object: updated.id)
                        isOrganizing = false
                    } catch {
                        isOrganizing = false
                        if isMissingMemoError(error) {
                            markMemoMissing()
                            presentAlert(title: "备忘录不存在", message: "这条备忘录已被删除，整理结果无法保存。")
                        } else {
                            presentAlert(title: "保存失败", message: error.localizedDescription)
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        isOrganizing = false
                        presentAlert(title: "AI 整理失败", message: error.localizedDescription)
                    }
                }
            }
        }
    }

    // MARK: - Append Recording

    private func startAppendRecording() {
        guard !appendButtonDisabled else { return }
        // 允许打断进行中的 AI 整理：取消任务、清状态、提示用户。
        if isOrganizing {
            organizeTask?.cancel()
            organizeTask = nil
            isOrganizing = false
            ToastCenter.shared.show(
                "已取消 AI 整理",
                style: .info,
                dedupKey: "memo-detail-organize-cancel"
            )
        }
        appendTask?.cancel()
        appendError = nil
        appendPhase = .starting
        appendSessionTranscript = ""
        appendSessionSegmentCount = 0
        appendLastMergedSegmentCount = 0
        appendTask = Task {
            do {
                try await VoiceMemoRecorderCoordinator.shared.startRecording(owner: recorderOwner)
                guard !Task.isCancelled else {
                    await VoiceMemoRecorderCoordinator.shared.forceStopIfOwned(by: recorderOwner)
                    return
                }
                await MainActor.run {
                    Self.impactMedium.impactOccurred()
                    appendPhase = .recording
                    appendRecordingSeconds = 0
                    appendTimerActive = true
                    stopPulse = true
                }
            } catch {
                guard !Task.isCancelled else {
                    await VoiceMemoRecorderCoordinator.shared.forceStopIfOwned(by: recorderOwner)
                    return
                }
                // Auto-retry on recorderBusy with exponential back-off.
                // Covers two races: (a) sheet teardown still releasing,
                // (b) rapid tab-switch back where the previous auto-save's
                // awaitFinalizedSegments is still draining ASR (can take 2-3s).
                if let cerr = error as? VoiceMemoRecorderCoordinator.CoordinatorError,
                   case .recorderBusy = cerr {
                    let backoffsMs: [Int] = [200, 500, 1200]
                    var succeeded = false
                    var lastError: Error?
                    for delay in backoffsMs {
                        try? await Task.sleep(for: .milliseconds(delay))
                        if Task.isCancelled { return }
                        do {
                            try await VoiceMemoRecorderCoordinator.shared.startRecording(owner: recorderOwner)
                            await MainActor.run {
                                Self.impactMedium.impactOccurred()
                                appendPhase = .recording
                                appendRecordingSeconds = 0
                                appendTimerActive = true
                                stopPulse = true
                            }
                            succeeded = true
                            break
                        } catch {
                            lastError = error
                            // Only keep retrying for recorderBusy. Any other
                            // error → break out and surface immediately.
                            if let cerr = error as? VoiceMemoRecorderCoordinator.CoordinatorError,
                               case .recorderBusy = cerr {
                                continue
                            } else {
                                break
                            }
                        }
                    }
                    if !succeeded {
                        let isStillBusy: Bool = {
                            if let cerr = lastError as? VoiceMemoRecorderCoordinator.CoordinatorError,
                               case .recorderBusy = cerr { return true }
                            return false
                        }()
                        let title = isStillBusy ? "录音器正忙" : "无法开始录音"
                        let message = isStillBusy
                            ? "上一次录音仍在收尾，请稍候片刻后重试"
                            : (lastError?.localizedDescription ?? "未知错误")
                        await MainActor.run {
                            appendPhase = .idle
                            stopPulse = false
                            Self.notificationFeedback.notificationOccurred(.warning)
                            appendError = AppendError(
                                title: title,
                                message: message,
                                retryable: true
                            )
                        }
                    }
                    return
                }
                // Non-busy errors fall through to the generic surface.
                await MainActor.run {
                    appendPhase = .idle
                    stopPulse = false
                    Self.notificationFeedback.notificationOccurred(.warning)
                    appendError = AppendError(
                        title: "无法开始录音",
                        message: error.localizedDescription,
                        retryable: true
                    )
                }
            }
        }
    }

    /// 用户在 `topAppendBanner` 按取消 X，确认后调这个：
    /// 同步释放 ownership、清空本次 session 状态、回到 idle。
    private func cancelAppendRecording() {
        appendTask?.cancel()
        appendTask = nil
        appendTimerActive = false
        appendSessionTranscript = ""
        appendSessionSegmentCount = 0
        appendLastMergedSegmentCount = 0
        VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
        appendPhase = .idle
        stopPulse = false
        Self.notificationFeedback.notificationOccurred(.warning)
        ToastCenter.shared.show(
            "已丢弃本次追加",
            style: .info,
            dedupKey: "memo-append-cancel-\(memoId)"
        )
    }

    private func stopAppendRecording() {
        guard isAppendRecording else { return }
        Self.impactLight.impactOccurred()
        appendPhase = .transcribing
        appendTimerActive = false
        stopPulse = false

        appendTask?.cancel()
        appendTask = Task {
            do {
                try VoiceMemoRecorderCoordinator.shared.stopRecording(owner: recorderOwner)
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    appendPhase = .idle
                    presentAlert(title: "录音已中断", message: error.localizedDescription)
                }
                return
            }

            do {
                _ = try await VoiceMemoRecorderCoordinator.shared.awaitFinalizedSegments(owner: recorderOwner)
                guard !Task.isCancelled else { return }
                // Snapshot the transcript while still on @MainActor — protects
                // against onDisappear racing in and clearing appendSessionTranscript
                // between this block and the following appendMergeOutcome read.
                let transcriptSnapshot: String = await MainActor.run {
                    mergeAppendSessionSegments()
                    appendPhase = .merging
                    return appendSessionTranscript
                }

                let outcome = VoiceMemoDetailView.appendMergeOutcome(
                    storage: VoiceMemoStorage.shared,
                    memoId: memoId,
                    transcript: transcriptSnapshot
                )

                switch outcome {
                case .memoDeleted:
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        appendPhase = .idle
                        markMemoMissing()
                        presentAlert(title: "备忘录不存在", message: "这条备忘录已被删除，无法追加录音。")
                    }
                    return
                case .blankTranscript:
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        appendPhase = .idle
                        appendSessionTranscript = ""
                        appendSessionSegmentCount = 0
                        appendLastMergedSegmentCount = 0
                        presentAlert(title: "没有识别到有效语音", message: "请靠近麦克风后重试。")
                    }
                    return
                case let .merged(mergedTranscript):
                    guard !Task.isCancelled else { return }
                    do {
                        let updated = try VoiceMemoStorage.shared.updateMemo(id: memoId) { memo in
                            memo.rawTranscript = mergedTranscript
                            memo.organizedContent = nil
                            memo.organizingModel = nil
                        }
                        guard !Task.isCancelled else { return }
                        let mergedSegmentCount = appendSessionSegmentCount
                        await MainActor.run {
                            memo = updated
                            selectedTab = normalizedSelectedTab(for: updated, preferred: 1)
                            editDraft = nil
                            contentVersion = UUID()
                            appendPhase = .idle
                            appendSessionTranscript = ""
                            appendSessionSegmentCount = 0
                            appendLastMergedSegmentCount = 0
                            Self.notificationFeedback.notificationOccurred(.success)
                            // ⚠️ 不再自动 reOrganize —— 让用户决定是否重新 AI 整理。
                            ToastCenter.shared.show(
                                "已追加 \(mergedSegmentCount) 段，可手动按 AI 整理刷新",
                                style: .success,
                                dedupKey: "memo-append-merged-\(memoId)"
                            )
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            appendPhase = .idle
                            if isMissingMemoError(error) {
                                markMemoMissing()
                                presentAlert(title: "备忘录不存在", message: "这条备忘录已被删除，无法保存追加内容。")
                            } else {
                                presentAlert(title: "保存失败", message: error.localizedDescription)
                            }
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    appendPhase = .idle
                    presentAlert(title: "补齐最后片段失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func mergeAppendSessionSegments() {
        let segments = recorder.liveSegments.sorted { $0.index < $1.index }
        guard appendLastMergedSegmentCount <= segments.count else {
            appendLastMergedSegmentCount = 0
            return
        }

        let newSegments = segments.dropFirst(appendLastMergedSegmentCount)
        guard newSegments.isEmpty == false else { return }

        for segment in newSegments {
            if let merged = VoiceMemoTextMerge.append(existing: appendSessionTranscript, newSegment: segment.text) {
                appendSessionTranscript = merged
                appendSessionSegmentCount += 1
            }
        }
        appendLastMergedSegmentCount = segments.count
    }

    private func beginEditing() {
        guard !appendFlowLocked, !isOrganizing else { return }
        guard let current = VoiceMemoStorage.shared.loadMemo(id: memoId) ?? memo else { return }
        memo = current
        editDraft = EditDraft(
            rawTranscript: current.rawTranscript,
            organizedContent: current.organizedContent,
            selectedTab: normalizedSelectedTab(for: current, preferred: selectedTab)
        )
    }

    private func cancelEditing() {
        editDraft = nil
    }

    private func normalizedSelectedTab(for memo: VoiceMemo, preferred: Int) -> Int {
        hasOrganizedContent(memo.organizedContent) ? preferred : 1
    }

    private func hasOrganizedContent(_ content: String?) -> Bool {
        !(content?.isEmpty ?? true)
    }

    private var missingMemoView: some View {
        ContentUnavailableView {
            Label("备忘录不存在", systemImage: "doc.badge.questionmark")
        } description: {
            Text(missingMemoMessage ?? "这条备忘录可能已被删除。")
        } actions: {
            Button("返回列表") {
                dismiss()
            }

            Button("重新加载") {
                loadMemo()
            }
        }
    }

    private func markMemoMissing(message: String = "这条备忘录可能已被删除。") {
        isLoading = false
        missingMemoMessage = message
        memo = nil
        editDraft = nil
        appendPhase = .idle
        stopPulse = false
        appendTimerActive = false
        appendError = nil
        appendSessionTranscript = ""
        appendSessionSegmentCount = 0
        appendLastMergedSegmentCount = 0
        appendTask?.cancel()
        appendTask = nil
        // ⭐ MINOR-1 fix: release recorder ownership when the memo backing this
        // view is gone (e.g. deleted out from under us). Otherwise ownership
        // sticks and the next acquire would hit recorderBusy.
        VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
    }

    private func presentAlert(title: String, message: String) {
        activeAlert = AlertContent(title: title, message: message)
    }

    private func isMissingMemoError(_ error: Error) -> Bool {
        guard let cocoaError = error as? CocoaError else { return false }
        return cocoaError.code == .fileNoSuchFile
    }

    private func handleRecorderInterruption(_ message: String?) {
        guard let message, appendFlowLocked else { return }
        appendTask?.cancel()
        appendTask = nil
        appendTimerActive = false
        appendPhase = .idle
        stopPulse = false
        Self.notificationFeedback.notificationOccurred(.warning)
        appendError = AppendError(
            title: "录音已中断",
            message: message,
            retryable: true
        )
        // 同步释放 ownership
        VoiceMemoRecorderCoordinator.shared.releaseOwnership(by: recorderOwner)
    }

    private static func appendMergeOutcome(
        storage: VoiceMemoStorage,
        memoId: UUID,
        transcript: String
    ) -> AppendMergeOutcome {
        guard let current = storage.loadMemo(id: memoId) else {
            return .memoDeleted
        }
        guard let merged = VoiceMemoTextMerge.append(existing: current.rawTranscript, newSegment: transcript) else {
            return .blankTranscript
        }
        return .merged(merged)
    }

    /// View-detached auto-save flow invoked when the user leaves the detail
    /// page (tab switch / pop / dismiss) while `appendPhase == .recording`.
    ///
    /// Captures only value types (memoId, owner, transcript, counts) and
    /// global singletons (`VoiceMemoRecorderCoordinator.shared`,
    /// `VoiceMemoStorage.shared`, `ToastCenter.shared`,
    /// `NotificationCenter.default`). Safe to outlive the view struct.
    ///
    /// Steps: register in registry → stop recorder → await finalized segments
    /// → merge new segments into the snapshot via VoiceMemoTextMerge → write
    /// storage → post `.voiceMemoDidUpdate` → toast → unregister → release
    /// ownership defensively.
    @MainActor
    fileprivate static func performAutoSaveOnDisappear(
        memoId: UUID,
        owner: VoiceMemoRecorderCoordinator.Owner,
        transcriptSnapshot: String,
        segmentCount: Int,
        lastMergedSegmentCount: Int
    ) async {
        let registry = VoiceMemoAutoSaveRegistry.shared
        guard registry.register(memoId: memoId) else {
            #if DEBUG
            print("[VoiceMemo] auto-save skipped: already in flight for \(memoId)")
            #endif
            return
        }
        let coordinator = VoiceMemoRecorderCoordinator.shared
        let storage = VoiceMemoStorage.shared

        defer {
            registry.unregister(memoId: memoId)
            // Defensive: awaitFinalizedSegments releases on success, but
            // failure paths above may leave ownership stuck.
            coordinator.releaseOwnership(by: owner)
        }

        #if DEBUG
        print("[VoiceMemo] auto-save start memoId=\(memoId)")
        #endif

        // Step 1: stop the recorder (idempotent w.r.t. ownership).
        do {
            try coordinator.stopRecording(owner: owner)
        } catch {
            #if DEBUG
            print("[VoiceMemo] auto-save stopRecording failed: \(error)")
            #endif
            // Continue to await — recorder may have already stopped naturally.
        }

        // Step 2: await all final segments.
        let finalSegments: [TranscriptSegment]
        do {
            finalSegments = try await coordinator.awaitFinalizedSegments(owner: owner)
        } catch {
            #if DEBUG
            print("[VoiceMemo] auto-save awaitFinalizedSegments failed: \(error)")
            #endif
            ToastCenter.shared.show(
                "切换页面时未能保存追加录音",
                style: .error,
                dedupKey: "memo-append-autosave-fail-\(memoId)"
            )
            return
        }

        // Step 3: merge any segments past the last-merged-index into snapshot.
        var finalTranscript = transcriptSnapshot
        var mergedCount = segmentCount
        let sorted = finalSegments.sorted { $0.index < $1.index }
        let dropCount = max(0, min(lastMergedSegmentCount, sorted.count))
        let newSegments = sorted.dropFirst(dropCount)
        for seg in newSegments {
            if let merged = VoiceMemoTextMerge.append(existing: finalTranscript, newSegment: seg.text) {
                finalTranscript = merged
                mergedCount += 1
            }
        }

        // Step 4: write to storage via the same merge-outcome path the
        // user-driven stop path uses.
        let outcome = appendMergeOutcome(
            storage: storage,
            memoId: memoId,
            transcript: finalTranscript
        )

        switch outcome {
        case .memoDeleted:
            ToastCenter.shared.show(
                "原备忘已删除，追加内容未保存",
                style: .error,
                dedupKey: "memo-append-autosave-deleted-\(memoId)"
            )
        case .blankTranscript:
            // Nothing useful was captured (e.g. silent recording). Inform
            // the user but don't make noise about a "failure".
            if mergedCount == 0 {
                ToastCenter.shared.show(
                    "已自动停止追加录音",
                    style: .info,
                    dedupKey: "memo-append-autostop-\(memoId)"
                )
            }
        case let .merged(mergedText):
            do {
                let updated = try storage.updateMemo(id: memoId) { memo in
                    memo.rawTranscript = mergedText
                    memo.organizedContent = nil
                    memo.organizingModel = nil
                }
                NotificationCenter.default.post(
                    name: .voiceMemoDidUpdate,
                    object: updated.id
                )
                ToastCenter.shared.show(
                    "已自动保存追加的 \(mergedCount) 段录音",
                    style: .success,
                    dedupKey: "memo-append-autosave-\(memoId)"
                )
            } catch {
                #if DEBUG
                print("[VoiceMemo] auto-save updateMemo failed: \(error)")
                #endif
                ToastCenter.shared.show(
                    "切换页面时未能保存追加录音",
                    style: .error,
                    dedupKey: "memo-append-autosave-fail-\(memoId)"
                )
            }
        }
    }

    // MARK: - Overlays

    private var copiedToast: some View {
        Text(copyToastText)
            .font(.subheadline.bold())
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var editingHintText: String {
        let tab = editDraft?.selectedTab ?? selectedTab
        return tab == 0 ? "正在编辑 AI 整理结果" : "正在编辑原始转写"
    }

    private var organizingOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("AI 整理中...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func formatSegmentTimestamp(_ time: TimeInterval) -> String {
        let seconds = Int(time.rounded(.down))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
