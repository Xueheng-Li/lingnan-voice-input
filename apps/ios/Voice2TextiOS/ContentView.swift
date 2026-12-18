import SwiftUI

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @State private var isPulsing = false
    @State private var showCopiedFeedback = false
    /// 当前录音的逐段转写会话（VAD 切段 + 逐段 ASR）；为 nil 时走整段一次转写。
    @State private var segmentedDictation: SegmentedDictationController?

    private static let historyTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private var buttonColor: Color {
        if appState.isProcessing { return .yellow }
        if appState.isRecording { return .red }
        return .blue
    }

    private var buttonSymbol: String {
        if appState.isProcessing { return "ellipsis" }
        if appState.isRecording { return "stop.fill" }
        return "mic.fill"
    }

    private var timeSavedMinutes: Double {
        Double(appState.totalWordsTranscribed) * 11.0 / 600.0
    }

    private var averageSpeed: Int {
        let seconds = appState.totalDictationSeconds
        guard seconds > 0 else { return 0 }
        return appState.totalWordsTranscribed * 60 / seconds
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    statsCard
                    keyboardServiceCard
                    thoughtDiaryEntryCard
                    recordingSection

                    if !appState.lastTranscription.isEmpty {
                        lastTranscriptionCard
                    }

                    if !appState.transcriptionHistory.isEmpty {
                        historySection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("语音输入")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var isEmptyStats: Bool {
        appState.totalDictationSeconds == 0 && appState.totalWordsTranscribed == 0
    }

    private var dictationTimeDisplay: String {
        let seconds = appState.totalDictationSeconds
        guard seconds > 0 else { return "--" }
        if seconds < 60 { return "< 1" }
        return "\(seconds / 60)"
    }

    private var timeSavedDisplay: String {
        guard appState.totalWordsTranscribed > 0 else { return "--" }
        let value = timeSavedMinutes
        if value < 0.1 { return "< 0.1" }
        return String(format: "%.1f", value)
    }

    private var statsCard: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "chart.bar.fill")
                    .foregroundStyle(.blue)
                Text("使用统计")
                    .font(.headline)
                Spacer()
            }

            LazyVGrid(columns: [
                GridItem(.flexible()),
                GridItem(.flexible())
            ], spacing: 12) {
                statItem(
                    value: dictationTimeDisplay,
                    unit: isEmptyStats ? "" : "分钟",
                    label: "录音时长",
                    icon: "clock.fill",
                    color: .blue
                )
                statItem(
                    value: isEmptyStats ? "--" : "\(appState.totalWordsTranscribed)",
                    unit: isEmptyStats ? "" : "字",
                    label: "累计字数",
                    icon: "text.word.spacing",
                    color: .green
                )
                statItem(
                    value: timeSavedDisplay,
                    unit: (isEmptyStats || timeSavedMinutes < 0.1) ? "" : "分钟",
                    label: "节省时间",
                    icon: "bolt.fill",
                    color: .orange
                )
                statItem(
                    value: averageSpeed == 0 ? "--" : "\(averageSpeed)",
                    unit: averageSpeed == 0 ? "" : "字/分",
                    label: "语音速度",
                    icon: "speedometer",
                    color: .purple
                )
            }

            if isEmptyStats {
                Text("完成第一次录音后自动统计")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .animation(.easeOut(duration: 0.3), value: isEmptyStats)
    }

    private func statItem(value: String, unit: String, label: String, icon: String, color: Color) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(color)
                Text(value)
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(color.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel({
            let displayValue = value == "--" ? "暂无数据" : "\(value)\(unit.isEmpty ? "" : " \(unit)")"
            return "\(label)，\(displayValue)"
        }())
    }

    private var keyboardServiceCard: some View {
        @Bindable var state = appState

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: "keyboard.fill")
                            .foregroundStyle(.blue)
                        Text("键盘语音服务")
                            .font(.headline)
                    }
                    Text(
                        state.keyboardModeEnabled
                            ? "已待机，可在其他 App 中直接用 Voice2Text 键盘录音输入"
                            : "开启后可在其他 App 中使用 Voice2Text 键盘语音输入"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                Toggle("键盘语音服务", isOn: $state.keyboardModeEnabled)
                    .labelsHidden()
                    .tint(.blue)
                    .accessibilityIdentifier("HomeKeyboardModeToggle")
                    .accessibilityLabel("键盘语音服务")
                    .accessibilityHint("键盘扩展后台待机开关，开启后可在其他 App 中使用键盘语音输入，不影响本页点按录音")
                    .accessibilityValue(state.keyboardModeEnabled ? "已开启" : "已关闭")
            }

            Text("这是键盘扩展的后台待机开关，不影响本页点按录音。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var recordingSection: some View {
        VStack(spacing: 24) {
            ZStack {
                if appState.isRecording {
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

                Image(systemName: buttonSymbol)
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.white)
                    .symbolEffect(.bounce, value: appState.isRecording)
            }
            .accessibilityIdentifier("RecordButton")
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(appState.isRecording ? "停止录音" : "开始录音")
            .accessibilityHint(appState.isRecording ? "点两下以停止录音" : "点两下以开始录音")
            .onTapGesture {
                handleRecordTap()
            }
            .disabled(appState.isProcessing)
            .animation(.easeInOut(duration: 0.2), value: appState.isRecording)
            .animation(.easeInOut(duration: 0.2), value: appState.isProcessing)
            .onChange(of: appState.isRecording) { _, newValue in
                isPulsing = newValue
            }

            Text(appState.statusText)
                .font(.subheadline)
                .foregroundStyle(
                    appState.statusText.contains("错误") || appState.statusText.contains("失败") || appState.statusText.contains("太短")
                        || appState.statusText.contains("没转出来")
                        ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.secondary)
                )
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("StatusText")
        }
        .padding(.vertical, 12)
    }

    private var thoughtDiaryEntryCard: some View {
        NavigationLink {
            ThoughtDiaryTimelineView()
        } label: {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                        .frame(width: 52, height: 52)
                    Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.blue)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("思想日记")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("把会议与备忘串成时间线，回看决策、转折和下一步。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("HomeThoughtDiaryEntryButton")
    }

    private var lastTranscriptionCard: some View {
        VStack(spacing: 8) {
            Text("最近转写")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                UIPasteboard.general.string = appState.lastTranscription
                showCopiedFeedback = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    showCopiedFeedback = false
                }
            } label: {
                HStack {
                    Text(appState.lastTranscription)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: showCopiedFeedback ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(showCopiedFeedback ? .green : .secondary)
                        .font(.caption)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .padding(12)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showCopiedFeedback ? "已复制" : "复制转写结果")
            .accessibilityHint("将这条转写复制到剪贴板")
        }
    }

    private var historySection: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史记录")
                    .font(.headline)
                Spacer()
                Text("\(appState.transcriptionHistory.count) 条记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)

            LazyVStack(spacing: 6) {
                ForEach(Array(appState.transcriptionHistory.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(item.source.displayName)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(item.source == .homeDictation ? Color.blue : Color.teal)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        (item.source == .homeDictation ? Color.blue : Color.teal)
                                            .opacity(0.12)
                                    )
                                    .clipShape(Capsule())

                                Text(Self.historyTimestampFormatter.string(from: item.createdAt))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Text(item.text)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(3)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            UIPasteboard.general.string = item.text
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("复制这条历史记录")
                        .accessibilityHint("将这条转写复制到剪贴板")
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("HistoryItem_\(index)")
                }
            }
        }
    }

    private func handleRecordTap() {
        if appState.isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        // 先建好逐段转写会话并挂上音频旁路，保证录音第一帧就进入 VAD；旧会话（如有）作废。
        // 逐段转写可经 SharedDefaults `segmentedDictationEnabled`（无 UI，默认开启）关闭，关闭时走原整段转写。
        segmentedDictation?.cancel()
        segmentedDictation = nil
        AudioRecorder.shared.setFrameSink(nil)
        var controller: SegmentedDictationController?
        if SharedDefaults.shared.segmentedDictationEnabled {
            let session = SegmentedDictationController(onTextUpdate: { [appState] text in
                // 录音中逐段刷新结果文本（只在有内容时覆盖，避免清空上一条结果造成卡片闪烁）
                guard !text.isEmpty else { return }
                appState.lastTranscription = text
            })
            segmentedDictation = session
            AudioRecorder.shared.setFrameSink(session.frameSink)
            controller = session
        }

        Task {
            do {
                try await AudioRecorder.shared.startRecording()
                await MainActor.run {
                    appState.isRecording = true
                    appState.recordingStartTime = Date()
                    appState.statusText = "录音中，点击停止"
                    SharedDefaults.shared.isRecordingActive = true
                }
            } catch {
                await MainActor.run {
                    if let controller {
                        controller.cancel()
                        if segmentedDictation === controller {
                            AudioRecorder.shared.setFrameSink(nil)
                            segmentedDictation = nil
                        }
                    }
                    appState.statusText = "麦克风错误：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 逐段转写会话失败 / 作废时，把录音中实时刷新的结果文本恢复为最近一条历史。
    @MainActor
    private func restoreLastTranscriptionFromHistory() {
        appState.lastTranscription = appState.transcriptionHistory.first?.text ?? ""
    }

    private func stopRecording() {
        // 同步部分（MainActor）：先取走会话所有权并切到处理中，快速连点停止时第二次点击直接返回，
        // 不会拿到同一个 controller 去取消正在收尾的会话
        guard appState.isRecording, !appState.isProcessing else { return }
        let controller = segmentedDictation
        segmentedDictation = nil
        appState.isRecording = false
        appState.isProcessing = true
        appState.statusText = "处理中..."
        SharedDefaults.shared.isRecordingActive = false

        Task {
            // 先停引擎再摘旁路：最后一个 tap buffer 也能进入 VAD；之后 finish() 会 flush 尾段
            let wavData = await AudioRecorder.shared.stopRecording()
            AudioRecorder.shared.setFrameSink(nil)

            await MainActor.run { appState.commitRecordingDuration() }

            guard let wavData else {
                await MainActor.run {
                    controller?.cancel()
                    appState.isProcessing = false
                    appState.statusText = "录音太短，请重试"
                }
                return
            }

            do {
                // 逐段转写：等尾段与在途段完成后得到全文。VAD 不可用 / 没切出段 / 有段失败 / VAD 漏检 / 全空时，
                // 用整段录音再转写一次作为最终全文；整段也失败才退回带缺口的逐段结果并提示
                let outcome: SegmentedDictationController.Outcome
                if let controller {
                    outcome = await controller.finish()
                } else {
                    outcome = .needsWholeRecording(.segmentationDisabled, partial: nil)
                }
                let resolved = try await SegmentedDictationController.resolve(outcome) {
                    try await ASRService.transcribe(audioData: wavData)
                }
                let text = resolved.text
                // 非 nil = 整段补转写失败、退回了带缺口的逐段结果
                let segmentFailureNote = resolved.note

                var finalText = text
                // 空文本不送 AI 润色（LLM 会回“请提供需要润色的文本”之类的话并被当作结果交付）
                let aiWasEnabled = SharedDefaults.shared.aiRefineEnabled
                    && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                var shouldPublishReadyResult = !aiWasEnabled
                if aiWasEnabled {
                    await MainActor.run { appState.statusText = "润色中..." }

                    var streamedText = ""
                    var batchBuffer = ""
                    var lastBatchTime = Date()

                    do {
                        for try await token in LLMService.shared.refineTextStream(text, customPrompt: SharedDefaults.shared.customRefineTemplate) {
                            streamedText += token
                            batchBuffer += token

                            let preview = streamedText
                            await MainActor.run { appState.lastTranscription = preview }

                            let now = Date()
                            if now.timeIntervalSince(lastBatchTime) >= 0.08, !batchBuffer.isEmpty {
                                SharedDefaults.shared.streamingToken = batchBuffer
                                DarwinNotificationCenter.post(DarwinNotificationCenter.streamingToken)
                                batchBuffer = ""
                                lastBatchTime = now
                            }
                        }
                        if !batchBuffer.isEmpty {
                            SharedDefaults.shared.streamingToken = batchBuffer
                            DarwinNotificationCenter.post(DarwinNotificationCenter.streamingToken)
                            try? await Task.sleep(nanoseconds: 15_000_000)
                        }
                        if !streamedText.isEmpty { finalText = streamedText }
                    } catch {
                        print("[App] Stream polish failed, falling back: \(error)")
                        if let refined = await LLMService.shared.refineText(text, customPrompt: SharedDefaults.shared.customRefineTemplate) {
                            finalText = refined
                        } else {
                            await MainActor.run {
                                appState.statusText = "AI 润色失败，已保留原始转写"
                            }
                        }
                    }

                    if streamedText.isEmpty {
                        shouldPublishReadyResult = true
                    } else {
                        DarwinNotificationCenter.post(DarwinNotificationCenter.streamingComplete)
                    }
                }

                let normalizedFinalText = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedFinalText.isEmpty else {
                    await MainActor.run {
                        appState.isProcessing = false
                        appState.lastTranscription = appState.transcriptionHistory.first?.text ?? ""
                        appState.statusText = "转写结果为空，已忽略"
                    }
                    return
                }

                let persistedItem: DictationHistoryItem
                do {
                    persistedItem = try DictationHistoryStorage.shared.append(text: normalizedFinalText, source: .homeDictation)
                } catch {
                    print("[DictationHistory] Failed to persist home record: \(error)")
                    persistedItem = DictationHistoryItem(source: .homeDictation, text: normalizedFinalText)
                }

                await MainActor.run {
                    appState.isProcessing = false
                    appState.appendPersistedHistory(persistedItem)
                    if let segmentFailureNote {
                        appState.statusText = "完成，\(segmentFailureNote)，点击结果复制"
                    } else {
                        appState.statusText = "完成，点击结果复制"
                    }

                    SharedDefaults.shared.lastTranscription = normalizedFinalText
                    let wordCount = AppState.wordCount(normalizedFinalText)
                    appState.commitWordCount(wordCount)

                    if shouldPublishReadyResult {
                        SharedDefaults.shared.transcriptionReady = true
                        DarwinNotificationCenter.post(DarwinNotificationCenter.transcriptionReady)
                    }
                }
            } catch {
                await MainActor.run {
                    appState.isProcessing = false
                    restoreLastTranscriptionFromHistory()
                    appState.statusText = "发生错误：\(error.localizedDescription)"
                }
            }
        }
    }
}

#Preview {
    ContentView()
        .environment(AppState())
}
