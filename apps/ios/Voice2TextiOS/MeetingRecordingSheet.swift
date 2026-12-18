import SwiftUI

struct MeetingRecordingSheet: View {
    @Binding var isPresented: Bool
    var onSave: (Meeting) -> Void

    @State private var recorder = MeetingRecorder.shared
    @State private var state: RecordingFlowState = .idle
    @State private var currentMeeting: Meeting?
    @State private var errorMessage: String?
    @State private var processTask: Task<Void, Never>?
    @State private var flushTask: Task<Void, Never>?
    @State private var lastFlushedSegmentCount: Int = 0
    @State private var showDiscardAlert = false
    @State private var didShowSavedToast = false
    @State private var isDiscarding = false

    enum RecordingFlowState {
        case idle
        case recording
        case transcribing
        case summarizing
        case completed
        case error
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    timerSection

                    if state == .recording {
                        audioLevelView
                            .opacity(recorder.isPaused ? 0.3 : 1.0)
                    }

                    actionButtons

                    if state == .recording, !recorder.liveSegments.isEmpty {
                        liveTranscriptionSection
                    }

                    statusSection

                    if let error = errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal)
                    }

                    if state == .completed, let meeting = currentMeeting {
                        completedSection(meeting)
                    }
                }
                .padding()
            }
            .onChange(of: recorder.liveSegments.count) { _, _ in
                flushIncrementalProgress()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                // 后台立即同步 flush 当前 segments + duration —— 避免 250ms debounce 期被 OS 杀进程导致最近一段丢失
                guard let id = currentMeeting?.id else { return }
                let segs = recorder.liveSegments.sorted { $0.index < $1.index }
                let durationSnapshot = recorder.duration
                flushTask?.cancel(); flushTask = nil
                MeetingStorage.shared.updateMeeting(id: id) { m in
                    m.segments = segs
                    m.duration = durationSnapshot
                }
            }
            .alert("丢弃此次录音？", isPresented: $showDiscardAlert) {
                Button("丢弃", role: .destructive) {
                    discardCurrentMeeting()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除已保存的录音和转写文字，此操作不可撤销")
            }
            .overlay(alignment: .bottomTrailing) {
                if state == .summarizing {
                    HStack(spacing: 8) {
                        ProgressView()
                            .tint(.purple)
                            .controlSize(.small)
                        Text("AI 摘要生成中...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                    .padding(.trailing, 16)
                    .padding(.bottom, 80)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("MeetingSummarizingOverlay")
                    .accessibilityLabel("摘要生成中")
                    .accessibilityAddTraits(.isStaticText)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: state == .summarizing)
            .navigationTitle("新建会议录音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if state != .recording && state != .transcribing {
                        Button {
                            isPresented = false
                        } label: {
                            if state == .summarizing {
                                Text("完成")
                                    .font(.body)
                                    .accessibilityHint("摘要将在后台继续生成")
                            } else {
                                Image(systemName: "xmark")
                                    .font(.body.weight(.semibold))
                            }
                        }
                    }
                }
            }
            .interactiveDismissDisabled(state == .recording || state == .transcribing)
        }
        .toastHost()
        .onAppear {
            guard state == .idle else { return }
            startRecording()
        }
        .onDisappear {
            // If the sheet vanishes mid-recording (rare — interactiveDismissDisabled
            // blocks it during recording/transcribing), still flush whatever we have
            // to disk so the user does not lose audio + segments.
            if recorder.isRecording {
                _ = recorder.stopRecording()
                if var m = currentMeeting {
                    m.duration = recorder.duration
                    m.segments = recorder.liveSegments.sorted { $0.index < $1.index }
                    m.status = .failed
                    try? MeetingStorage.shared.saveMeeting(m)
                }
            }
            processTask?.cancel()
            processTask = nil
            flushTask?.cancel()
            flushTask = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: - Timer Section

    private var timerSection: some View {
        VStack(spacing: 8) {
            Text(formatDuration(recorder.duration))
                .font(.system(size: 56, weight: .light, design: .monospaced))
                .foregroundStyle(state == .recording ? .red : .primary)

            if recorder.isPaused {
                Text("已暂停")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.top, 40)
    }

    // MARK: - Audio Level

    private var audioLevelView: some View {
        HStack(spacing: 2) {
            ForEach(0..<20, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.gray.opacity(barOpacity(for: i)))
                    .frame(width: 12, height: barHeight(for: i))
            }
        }
        .frame(height: 40)
        .animation(.easeInOut(duration: 0.1), value: recorder.currentRMS)
    }

    private func barOpacity(for index: Int) -> Double {
        let threshold = Int(min(recorder.currentRMS * 200, 20))
        if index < threshold {
            return 0.4 + 0.5 * Double(index) / 20.0
        }
        return 0.15
    }

    private func barHeight(for index: Int) -> CGFloat {
        let threshold = Int(min(recorder.currentRMS * 200, 20))
        return index < threshold ? CGFloat(15 + index * 1) : 8
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        HStack(spacing: 40) {
            if state == .recording {
                Button(action: togglePause) {
                    ZStack {
                        Circle()
                            .fill(recorder.isPaused ? .green : .orange)
                            .frame(width: 60, height: 60)
                            .shadow(color: (recorder.isPaused ? Color.green : .orange).opacity(0.3), radius: 6)

                        Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.white)
                    }
                }
                .accessibilityIdentifier("PauseResumeButton")
            }

            Button(action: handleMainAction) {
                ZStack {
                    Circle()
                        .fill(buttonColor)
                        .frame(width: 100, height: 100)
                        .shadow(color: buttonColor.opacity(0.4), radius: 8)

                    buttonIcon
                        .font(.system(size: 36))
                        .foregroundStyle(.white)
                }
            }
            .disabled(state == .transcribing || state == .summarizing)
            .accessibilityIdentifier("MeetingRecordButton")
        }
        .padding(.vertical, 20)
    }

    private var buttonColor: Color {
        switch state {
        case .idle, .completed, .error: return .blue
        case .recording: return .red
        case .transcribing: return .gray
        case .summarizing: return .green
        }
    }

    @ViewBuilder
    private var buttonIcon: some View {
        switch state {
        case .idle, .completed, .error:
            Image(systemName: "record.circle")
        case .recording:
            Image(systemName: "stop.fill")
        case .transcribing:
            ProgressView()
                .tint(.white)
        case .summarizing:
            Image(systemName: "checkmark")
        }
    }

    // MARK: - Live Transcription Section

    private var liveTranscriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "text.bubble")
                    .foregroundStyle(.blue)
                Text("实时转写")
                    .font(.subheadline.bold())
                Spacer()
                Text("\(recorder.liveSegments.count) 段")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(recorder.liveSegments) { segment in
                            Text(segment.text)
                                .font(.body)
                                .id(segment.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .onChange(of: recorder.liveSegments.count) {
                    if let lastId = recorder.liveSegments.last?.id {
                        withAnimation {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Status Section

    private var statusSection: some View {
        VStack(spacing: 12) {
            Text(statusText)
                .font(.headline)
                .foregroundStyle(statusColor)

            if state == .transcribing {
                VStack(spacing: 4) {
                    ProgressView()
                        .tint(.blue)
                    Text("正在补齐最后一段转写...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if state == .summarizing {
                Text("摘要生成中，可继续操作")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusText: String {
        switch state {
        case .idle: return "正在启动录音..."
        case .recording:
            if recorder.isPaused { return "已暂停" }
            return "录音+转写中..."
        case .transcribing: return "正在补齐最后一段转写..."
        case .summarizing: return "正在生成摘要..."
        case .completed: return "录音完成"
        case .error: return "出错了"
        }
    }

    private var statusColor: Color {
        switch state {
        case .idle: return .secondary
        case .recording: return .red
        case .transcribing: return .blue
        case .summarizing: return .purple
        case .completed: return .green
        case .error: return .red
        }
    }

    // MARK: - Completed Section

    private func completedSection(_ meeting: Meeting) -> some View {
        VStack(spacing: 16) {
            HStack(spacing: 24) {
                statItem(title: "时长", value: meeting.durationFormatted)
                statItem(title: "字数", value: "\(meeting.wordCount)")
                statItem(title: "段落", value: "\(meeting.segments.count)")
            }

            if let summary = meeting.summary {
                VStack(alignment: .leading, spacing: 8) {
                    Text("摘要")
                        .font(.headline)
                    Text(summary.overview)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            Button {
                onSave(meeting)
                isPresented = false
            } label: {
                Label("完成并查看笔记", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .controlSize(.large)
            .accessibilityIdentifier("MeetingSaveButton")
            .accessibilityHint("录音和文字已自动保存，点击打开详情")

            Button(role: .destructive) {
                showDiscardAlert = true
            } label: {
                Label("丢弃此次录音", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .controlSize(.regular)
            .accessibilityIdentifier("MeetingDiscardButton")
            .accessibilityHint("将删除已保存的录音和文字")
        }
        .padding(.top, 8)
    }

    private func statItem(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title2.bold())
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func handleMainAction() {
        switch state {
        case .idle, .completed, .error:
            startRecording()
        case .recording:
            stopRecording()
        default:
            break
        }
    }

    private func togglePause() {
        if recorder.isPaused {
            recorder.resumeRecording()
        } else {
            recorder.pauseRecording()
        }
    }

    private func startRecording() {
        errorMessage = nil
        var meeting = Meeting(title: "会议 \(formattedNow())")

        do {
            let dir = MeetingStorage.shared.meetingDirectory(for: meeting)
            let fileURL = try recorder.startRecording(to: dir)
            meeting.audioFileName = fileURL.lastPathComponent
            currentMeeting = meeting
            state = .recording
            UIApplication.shared.isIdleTimerDisabled = true
            // 立即落盘 stub —— 录音从此刻起对磁盘可见
            try? MeetingStorage.shared.saveMeeting(meeting)
            lastFlushedSegmentCount = 0
            // R2: process-wide in-flight 互斥锁
            ActiveRecordingRegistry.shared.registerMeeting(meeting.id)
        } catch {
            errorMessage = "录音启动失败: \(error.localizedDescription)"
            state = .error
        }
    }

    private func stopRecording() {
        guard var meeting = currentMeeting else { return }

        guard let result = recorder.stopRecording() else {
            errorMessage = "录音停止失败"
            state = .error
            return
        }

        meeting.duration = result.duration
        meeting.status = .transcribing
        meeting.segments = recorder.liveSegments.sorted { $0.index < $1.index }
        currentMeeting = meeting
        state = .transcribing
        UIApplication.shared.isIdleTimerDisabled = false
        // 落盘当前已知所有内容（duration + 已转写 segments + status）
        try? MeetingStorage.shared.saveMeeting(meeting)

        processTask = Task {
            await processRecording(meeting: meeting)
        }
    }

    /// 录音过程中每段 ASR 完成都会触发 onChange → 这里 debounce 250ms 增量落盘。
    private func flushIncrementalProgress() {
        guard let meeting = currentMeeting else { return }
        let segs = recorder.liveSegments.sorted { $0.index < $1.index }
        guard segs.count > lastFlushedSegmentCount else { return }
        lastFlushedSegmentCount = segs.count
        let durationSnapshot = recorder.duration
        let id = meeting.id

        flushTask?.cancel()
        flushTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            MeetingStorage.shared.updateMeeting(id: id) { m in
                m.segments = segs
                m.duration = durationSnapshot
            }
            // R2: 第一次有 segment 落盘后弹一次 toast
            await MainActor.run {
                if !didShowSavedToast {
                    didShowSavedToast = true
                    ToastCenter.shared.show(
                        "已自动保存到本地，可在列表删除",
                        style: .success,
                        dedupKey: "meeting-autosaved-\(id.uuidString)"
                    )
                }
            }
        }
    }

    private func discardCurrentMeeting() {
        guard !isDiscarding else { return }
        isDiscarding = true
        processTask?.cancel(); processTask = nil
        flushTask?.cancel(); flushTask = nil
        if recorder.isRecording {
            _ = recorder.stopRecording()
        }
        let discardedID = currentMeeting?.id
        if let m = currentMeeting {
            try? MeetingStorage.shared.deleteMeeting(m)
        }
        if let id = discardedID {
            ActiveRecordingRegistry.shared.unregisterMeeting(id)
        }
        currentMeeting = nil
        didShowSavedToast = false
        UIApplication.shared.isIdleTimerDisabled = false
        let dedupSuffix = discardedID?.uuidString ?? UUID().uuidString
        ToastCenter.shared.show("已丢弃", style: .info, dedupKey: "meeting-discarded-\(dedupSuffix)")
        isDiscarding = false
        isPresented = false
    }

    @MainActor
    private func processRecording(meeting: Meeting) async {
        var meeting = meeting

        let segments = await recorder.awaitAllSegments()
        guard !Task.isCancelled else { return }
        meeting.segments = segments
        meeting.status = .summarizing
        currentMeeting = meeting
        state = .summarizing

        if LLMService.shared.isConfigured && !meeting.fullTranscript.isEmpty {
            let finalizedTranscript = meeting.fullTranscript
            let shouldGenerateTitle = meeting.title.hasPrefix("会议 ")

            async let summaryTask: MeetingSummary? = {
                do {
                    return try await LLMService.shared.summarizeMeeting(transcript: finalizedTranscript)
                } catch {
                    print("Summarization failed: \(error)")
                    return nil
                }
            }()
            async let titleAndTagsTask: (title: String, tags: [String])? = {
                guard shouldGenerateTitle else { return nil }
                do {
                    return try await LLMService.shared.generateMeetingTitleAndTags(transcript: finalizedTranscript)
                } catch {
                    print("Title+Tags generation failed: \(error)")
                    return nil
                }
            }()

            let (summary, titleAndTags) = await (summaryTask, titleAndTagsTask)
            guard !Task.isCancelled else {
                // 即使被取消，若已完成转写则落盘 status=.completed
                // 让列表显示为已完成而非永远卡在 summarizing
                var m = meeting
                m.status = .completed
                try? MeetingStorage.shared.saveMeeting(m)
                ActiveRecordingRegistry.shared.unregisterMeeting(m.id)
                return
            }
            if let summary { meeting.summary = summary }
            if let titleAndTags {
                meeting.title = titleAndTags.title
                meeting.tags = titleAndTags.tags.isEmpty ? nil : titleAndTags.tags
            }
            if summary == nil && meeting.summary == nil {
                errorMessage = "摘要生成失败"
            }
        } else {
            if !LLMService.shared.isConfigured {
                print("LLM not configured — skipping summarization")
            } else if meeting.fullTranscript.isEmpty {
                print("Transcript is empty — skipping summarization")
            }
            if meeting.title.hasPrefix("会议 "), let first = meeting.segments.first {
                let preview = String(first.text.prefix(20))
                if !preview.isEmpty {
                    meeting.title = preview + (first.text.count > 20 ? "..." : "")
                }
            }
        }

        meeting.status = .completed
        try? MeetingStorage.shared.saveMeeting(meeting)
        currentMeeting = meeting
        state = .completed
        ActiveRecordingRegistry.shared.unregisterMeeting(meeting.id)
    }

    // MARK: - Helpers

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        if mins >= 60 {
            let hours = mins / 60
            let m = mins % 60
            return String(format: "%d:%02d:%02d", hours, m, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    private func formattedNow() -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date())
    }
}
