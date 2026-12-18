import SwiftUI
import AVFoundation
import NaturalLanguage

private enum UITestBootstrap {
    static func seededDictationHistory() -> [DictationHistoryItem]? {
        guard let raw = ProcessInfo.processInfo.environment["UITestDictationHistorySeed"] else {
            return nil
        }

        let items = raw
            .split(separator: "\n")
            .compactMap { line -> DictationHistoryItem? in
                let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                      let source = DictationHistorySource(rawValue: parts[0]) else { return nil }
                return DictationHistoryItem(source: source, text: parts[1])
            }
        return items.isEmpty ? nil : items
    }
}

@Observable
class AppState {
    var isRecording: Bool = false
    var isProcessing: Bool = false
    var statusText: String = "点击按钮开始录音"
    var lastTranscription: String = ""
    var transcriptionHistory: [DictationHistoryItem] = []
    var keyboardModeEnabled: Bool = SharedDefaults.shared.keyboardModeEnabledPreference {
        didSet { handleKeyboardModeChange() }
    }
    var backgroundAudioActive: Bool = false

    // MARK: - Statistics (stored properties so @Observable can track changes)

    /// 当前录音的开始时间，用于计算 totalDictationSeconds
    var recordingStartTime: Date? = nil
    /// 累计录音秒数（stored property，@Observable 可追踪，自动刷新 UI）
    var totalDictationSeconds: Int = SharedDefaults.shared.totalDictationSeconds
    /// 累计转写字数（stored property，@Observable 可追踪，自动刷新 UI）
    var totalWordsTranscribed: Int = SharedDefaults.shared.totalWordsTranscribed
    /// 录音时长（分钟），供 UI 使用
    var totalDictationMinutes: Int { totalDictationSeconds / 60 }

    /// 停录后调用：累加录音时长并刷新统计（必须在 MainActor 上调用）
    func commitRecordingDuration() {
        guard let start = recordingStartTime else { return }
        let elapsed = Int(Date().timeIntervalSince(start))
        if elapsed > 0 {
            SharedDefaults.shared.totalDictationSeconds += elapsed
            totalDictationSeconds = SharedDefaults.shared.totalDictationSeconds
        }
        recordingStartTime = nil
    }

    /// 停录后调用：累加转写字数并刷新统计（必须在 MainActor 上调用）
    func commitWordCount(_ words: Int) {
        SharedDefaults.shared.totalWordsTranscribed += words
        totalWordsTranscribed = SharedDefaults.shared.totalWordsTranscribed
    }

    /// 计算文本字数，支持中英文混排（NLTokenizer，线程安全纯函数）
    static func wordCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var count = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { _, _ in
            count += 1
            return true
        }
        return count
    }

    /// Reconcile audio state on launch — clean up stale engine if toggle is off.
    func reconcileAudioState() {
        let recorder = AudioRecorder.shared
        if recorder.isStandby && !keyboardModeEnabled {
            recorder.stopStandby()
            SharedDefaults.shared.backgroundAudioActive = false
        }
        // If user preference is enabled, re-activate standby.
        if keyboardModeEnabled && !recorder.isStandby {
            activateBackgroundAudio()
        }
    }

    func handleKeyboardModeChange() {
        SharedDefaults.shared.keyboardModeEnabledPreference = keyboardModeEnabled
        if keyboardModeEnabled {
            activateBackgroundAudio()
        } else {
            deactivateBackgroundAudio()
        }
    }

    func activateBackgroundAudio() {
        do {
            // Start AVAudioEngine in standby mode — mic is active (keeps app alive
            // in background) but audio data is discarded until startCapture().
            try AudioRecorder.shared.startStandby()

            backgroundAudioActive = true
            SharedDefaults.shared.backgroundAudioActive = true
            statusText = "键盘语音服务已开启"
        } catch {
            statusText = "音频启动失败：\(error.localizedDescription)"
            keyboardModeEnabled = false
        }
    }

    func deactivateBackgroundAudio() {
        AudioRecorder.shared.stopStandby()

        backgroundAudioActive = false
        SharedDefaults.shared.backgroundAudioActive = false
        statusText = "键盘语音服务已关闭"
    }

    func loadPersistedDictationHistory() {
        let items = UITestBootstrap.seededDictationHistory() ?? DictationHistoryStorage.shared.loadHistory()
        transcriptionHistory = items
        lastTranscription = items.first?.text ?? ""
    }

    func appendPersistedHistory(_ item: DictationHistoryItem) {
        transcriptionHistory.insert(item, at: 0)
        lastTranscription = transcriptionHistory.first?.text ?? ""
    }
}

@main
struct Voice2TextiOSApp: App {
    @State private var appState = AppState()
    /// R2: minimal AppDelegate 承接 background URLSession 后台完成事件（asr-job 整段上传）。
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    /// Background task identifier to keep recording alive when app is backgrounded.
    @State private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    init() {
        // R7: BGTaskScheduler.register MUST happen before launch completes.
        // App.init() is the earliest SwiftUI hook and runs exactly once — there
        // is no AppDelegate. Registering later (.onAppear) risks the
        // "all launch handlers must be registered before launch finishes" assertion.
        WatchIngestBackfillScheduler.registerLaunchHandler()

        // R2: activate WCSession on the TRUE launch path (was previously wired through the root
        // view's first .onAppear). A background-woken delivery of a queued Watch transfer must find
        // the session already activated + delegate set BEFORE any view appears. `activate()` is
        // idempotent (guarded), so the legacy call in setupAppLevelObservers folds to a no-op.
        WatchConnectivityManager.shared.activate()

        // R2: rejoin the background upload session on the TRUE launch path so a background-woken
        // upload completion finds the delegate already set (View doesn't run when woken). Idempotent.
        AsrJobUploader.shared.activate()
        // R3 (INT-P2-3): cold-start rejoin 对账——把「卡 .uploading 但已无对应活 task」的会议尽快判失败，
        // 不必等 30min 兜底。**仅冷启路径调**（不放 AppDelegate handleEvents 唤醒路径，避免误判正在投递
        // 完成事件的 task）。绝不在此重新发起上传（不重复建 job）。
        AsrJobUploader.shared.reconcileInFlightUploads()
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environment(appState)
                .onOpenURL { url in
                    handleURL(url)
                }
                .onAppear {
                    setupAppLevelObservers()
                    try? WebDAVRestoreRecovery.recoverIfNeeded()
                    // 清理崩溃/强杀后残留的录音状态标志
                    if !appState.isRecording && !appState.isProcessing {
                        SharedDefaults.shared.isRecordingActive = false
                    }
                    // 把上次崩溃中遗留在 .recording / .transcribing 状态的会议
                    // 标记为 .failed，这样列表展示一个明确的错误徽章而不是
                    // 永远卡在"录音中"。
                    MeetingStorage.shared.recoverOrphans()
                    appState.loadPersistedDictationHistory()
                    appState.reconcileAudioState()
                    // R3: 启动期串行 recover → cleanup（utility 优先级，不抢首屏）：
                    // 先把 .recording/.transcribing 超过 60s 的 memo 降级为 .failed，
                    // 再清理真正空壳（无 transcript / 无 audio / 创建超过 60s）的条目。
                    // 与 ActiveRecordingRegistry 互斥（recoverOrphans 内部 .contains 检查）。
                    Task.detached(priority: .utility) {
                        VoiceMemoStorage.shared.recoverOrphans()
                        MeetingStorage.shared.cleanupOrphans()
                        VoiceMemoStorage.shared.cleanupOrphans()
                        // iCloud 探测放最后：先把孤儿降级 / 清理完，再决定向云端 push 什么。
                        await iCloudSyncService.shared.bootstrap()
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        // Reconcile: if toggle is OFF but engine is running, stop it
                        if !appState.keyboardModeEnabled && AudioRecorder.shared.isStandby {
                            appState.deactivateBackgroundAudio()
                        }
                        Task {
                            await WebDAVSyncCoordinator.shared.flushPendingWork()
                        }
                        iCloudSyncService.shared.handleAppBecameActive()
                        // R7: deferred-AI backfill for Watch captures left at .transcribing
                        // by ingest. Single serial pass (actor's isRunning guard prevents
                        // overlap; cancelled cooperatively if the app backgrounds mid-pass).
                        Task { await WatchIngestReconciler.shared.reconcile() }
                        // R2: async-job 领取——扫在途整段上传/云端转写会议，GET 轮询 → done 领取
                        // → 全量替换 + 摘要 + 收敛 .completed + DELETE。与 Watch reconciler 并列、正交
                        //（Watch 硬过滤 watchCaptureId!=nil；job 硬过滤 watchCaptureId==nil）。
                        Task { await AsrJobReconciler.shared.reconcile() }
                    } else if newPhase == .background {
                        Task {
                            await WebDAVSyncCoordinator.shared.flushPendingWork()
                        }
                        iCloudSyncService.shared.handleAppEnteredBackground()
                        // R7: if anything is still pending when we background, ask the
                        // system to finish it on idle (network, maybe charging).
                        WatchIngestBackfillScheduler.scheduleBackfillIfNeeded()
                    }
                }
        }
    }

    // MARK: - App-Level Darwin Observers

    /// Set up Darwin notification observers at app level so they work even in background.
    private func setupAppLevelObservers() {
        WatchConnectivityManager.shared.activate()
        DarwinNotificationCenter.observe(DarwinNotificationCenter.recordingRequested) {
            DispatchQueue.main.async {
                if appState.isRecording {
                    // Second notification = stop
                    stopKeyboardRecording()
                } else if !appState.isProcessing {
                    // Start recording (keyboard requested via Darwin notification, app already in background)
                    startKeyboardRecording()
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: .webDAVLocalDataDidChange,
            object: nil,
            queue: .main
        ) { _ in
            appState.loadPersistedDictationHistory()
        }
    }

    // MARK: - URL Handling

    private func handleURL(_ url: URL) {
        guard url.scheme == "voice2text" else { return }

        switch url.host {
        case "record":
            // Keyboard extension requested recording via URL scheme (first time)
            startKeyboardRecording()
        case "stop":
            stopKeyboardRecording()
        default:
            break
        }
    }

    // MARK: - Keyboard Recording

    private func startKeyboardRecording() {
        // Begin background task to keep app alive during keyboard recording
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "KeyboardRecording") { [self] in
                // Expiration handler — end the task to avoid being killed
                if backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTaskID)
                    backgroundTaskID = .invalid
                }
            }
        }

        // Engine is already running in standby — just toggle data capture (synchronous, instant).
        do {
            try AudioRecorder.shared.startCapture()
        } catch {
            appState.isRecording = false
            appState.isProcessing = false
            appState.statusText = "录音启动失败：\(error.localizedDescription)"
            SharedDefaults.shared.isRecordingActive = false
            endKeyboardBackgroundTask()
            return
        }

        appState.isRecording = true
        appState.recordingStartTime = Date()
        appState.backgroundAudioActive = true
        appState.statusText = "键盘录音中，点击停止"
        SharedDefaults.shared.isRecordingActive = true
    }

    private func stopKeyboardRecording() {
        appState.isRecording = false
        appState.isProcessing = true
        appState.statusText = "处理中，请稍候..."
        appState.commitRecordingDuration()

        // Stop capture — returns WAV data synchronously. Engine stays running in standby.
        let wavData = AudioRecorder.shared.stopCapture()

        SharedDefaults.shared.isRecordingActive = false

        guard let wavData else {
            appState.isProcessing = false
            appState.statusText = "录音太短，请重试"
            endKeyboardBackgroundTask()
            return
        }

        Task {
            do {
                let text = try await ASRService.transcribe(audioData: wavData)

                // AI refine if enabled
                var finalText = text
                if SharedDefaults.shared.aiRefineEnabled {
                    if let refined = await LLMService.shared.refineText(text, customPrompt: SharedDefaults.shared.customRefineTemplate) {
                        finalText = refined
                    } else {
                        await MainActor.run {
                            appState.statusText = "AI 润色失败，已保留原始转写"
                        }
                    }
                }

                let normalizedFinalText = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedFinalText.isEmpty else {
                    SharedDefaults.shared.transcriptionReady = false
                    await MainActor.run {
                        appState.isProcessing = false
                        appState.statusText = "转写结果为空，未发送到键盘"
                        endKeyboardBackgroundTask()
                    }
                    return
                }

                let persistedItem: DictationHistoryItem
                do {
                    persistedItem = try DictationHistoryStorage.shared.append(text: normalizedFinalText, source: .keyboardDictation)
                } catch {
                    print("[DictationHistory] Failed to persist keyboard record: \(error)")
                    persistedItem = DictationHistoryItem(source: .keyboardDictation, text: normalizedFinalText)
                }

                // Write to shared defaults for keyboard extension after local persistence.
                SharedDefaults.shared.lastTranscription = normalizedFinalText
                SharedDefaults.shared.transcriptionReady = true

                // Post Darwin notification
                DarwinNotificationCenter.post(DarwinNotificationCenter.transcriptionReady)

                // Update stats + UI（合并到单个 MainActor 块减少调度开销）
                let wc = AppState.wordCount(normalizedFinalText)
                await MainActor.run {
                    appState.commitWordCount(wc)
                    appState.isProcessing = false
                    appState.appendPersistedHistory(persistedItem)
                    appState.statusText = "完成，文字已发送至键盘"
                    endKeyboardBackgroundTask()
                }
            } catch {
                await MainActor.run {
                    appState.isProcessing = false
                    appState.statusText = "发生错误：\(error.localizedDescription)"
                    endKeyboardBackgroundTask()
                }
            }
        }
    }

    private func endKeyboardBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }
}
