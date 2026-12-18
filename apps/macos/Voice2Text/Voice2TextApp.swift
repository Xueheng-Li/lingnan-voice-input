import Cocoa
import ApplicationServices
import SwiftUI

enum DefaultsKeys {
    static let aiRefineEnabled = "aiRefineEnabled"
    static let aiRefineCustomTemplate = RefineTemplateConfig.customTemplateKey
    static let aiRefineCustomPrompt = RefineTemplateConfig.legacyPromptKey
    static let autoSendAfterStopEnabled = "autoSendAfterStopEnabled"
    static let copyFullSessionToClipboardOnStop = "copyFullSessionToClipboardOnStop"
    static let removeDisfluencies = "removeDisfluencies"
    static let recordingCueEnabled = "recordingCueEnabled"
    static let hotkeyPreset = "hotkeyPreset"
    static let asrBaseURL = ASRService.defaultsKey
    static let transcriptionMode = "transcriptionMode"
    static let segmentationEngine = DictationSegmentationSettings.engineKey
    static let vadSilenceSeconds = DictationSegmentationSettings.silenceKey
    static let meetingRecordingMode = "meetingRecordingMode"
    static let hotwordRawText = HotwordStore.rawTextKey
    static let hotwordEnabled = HotwordStore.enabledKey
    static let hotwordSeeded = HotwordStore.seededKey
    static let preferredInputDeviceUID = "preferredInputDeviceUID"
    static let audioStartupRelaunchRecovery = "audioStartupRelaunchRecovery"
    static let dictationIndicatorStyle = DictationIndicatorStyle.defaultsKey
    static let caretWakeElectron = CaretWakeSettings.electronKey
    static let caretWakeChromium = CaretWakeSettings.chromiumKey
}

enum TranscriptionSource: Equatable {
    case silenceSegment
    case manualStopFinalSegment
}

enum InsertionOutcome: Equatable {
    case insertedWithoutStreaming
    case insertedAfterSuccessfulStreaming
    case insertedAfterFailedStreaming
    case partialStreamingOutput
    case noInsertion
}

enum ProcessingStatusPhase: Equatable {
    case transcribing
    case waitingForAI
    case streamingAI
    case finalizingInsertion
}

enum SessionAIPolishMode: Equatable {
    case followGlobalPreference
    case forceDisabled
    case forceEnabled
}

struct RecordingCueMenuConfiguration: Equatable {
    let title: String
    let isEnabled: Bool
    let state: NSControl.StateValue
}

struct StopListeningTransition: Equatable {
    let shouldShowProcessingIndicator: Bool
    let immediateStatusText: String
}

private enum AppBoundedRaceResult<Value> {
    case operation(Result<Value, Error>)
    case timeout
}

@MainActor
protocol AudioStartupRecoveryControlling: AnyObject {
    @discardableResult
    func scheduleRelaunch(
        meetingRecordingProvider: @escaping () -> Bool,
        onCancelled: @escaping () -> Void
    ) -> Bool
}

@MainActor
final class AudioStartupRecoveryController: AudioStartupRecoveryControlling {
    static let shared = AudioStartupRecoveryController()

    private var didScheduleRelaunch = false
    private var relaunchProcess: Process?

    @discardableResult
    func scheduleRelaunch(
        meetingRecordingProvider: @escaping () -> Bool,
        onCancelled: @escaping () -> Void
    ) -> Bool {
        guard !didScheduleRelaunch else { return true }
        guard !meetingRecordingProvider() else { return false }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "sleep 1; exec /usr/bin/open -n \"$1\"",
            "voice2text-relaunch",
            Bundle.main.bundlePath
        ]
        do {
            try process.run()
            didScheduleRelaunch = true
            relaunchProcess = process
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard !meetingRecordingProvider() else {
                    if process.isRunning { process.terminate() }
                    self.relaunchProcess = nil
                    self.didScheduleRelaunch = false
                    onCancelled()
                    return
                }
                UserDefaults.standard.set(true, forKey: DefaultsKeys.audioStartupRelaunchRecovery)
                NSApp.terminate(nil)
            }
            return true
        } catch {
            print("[App] Failed to schedule controlled relaunch: \(error)")
            return false
        }
    }
}

@MainActor
@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var appState = AppState()
    private var activity: NSObjectProtocol?
    private var keepAliveTimer: Timer?
    private var meetingWindow: NSWindow?
    private var notesWindow: NSWindow?
    private var historyWindow: NSWindow?
    private var meetingTerminationInFlight = false

    #if DEBUG
    /// Tests: build the status menu against a caller-controlled AppState (e.g. one that is recording).
    convenience init(debugAppState: AppState) {
        self.init()
        appState = debugAppState
    }
    #endif

    static func main() {
        // `--render-ui-snapshots <dir>`: render the capsule / fallback card offscreen to PNGs and exit,
        // before any menu bar item, hotkey tap or recorder exists.
        if let outputDirectory = UISnapshotRenderer.outputDirectory(from: CommandLine.arguments) {
            UISnapshotRenderer.run(outputDirectory: outputDirectory)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent App Nap
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .idleSystemSleepDisabled],
            reason: "Monitoring global hotkey for voice input"
        )
        ProcessInfo.processInfo.automaticTerminationSupportEnabled = false

        // Keep-alive timer for run loop
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in }
        RunLoop.main.add(keepAliveTimer!, forMode: .common)

        guard !RuntimeEnvironment.isRunningTests else {
            print("[AppDelegate] Running in test mode — skipping menu bar startup")
            return
        }

        // Seed the local ASR hotword library on first-ever launch (idempotent via
        // the `hotwordSeeded` sentinel; never re-floods over user edits / clears).
        HotwordStore.seedIfNeeded()

        // P3: frontmost-app tracker for insertion-target binding (main-thread fed, lock-read by the
        // insertion queue). Fallback card changes refresh the 「最近未插入的文字（N）」 menu row.
        FrontmostAppTracker.shared.start()
        // Caret dot: Electron / Chromium wake-up toggles (「录音指示 ▸」). Nothing is woken until a session.
        CaretLocator.shared.updateSettings(CaretWakeSettings.load())
        // Undo Enhanced UI a previous run left on (crash / kill) in browsers that are still running.
        CaretLocator.shared.revertLeftoverEnhancedUI()
        InsertFallbackCardController.shared.onRecentChanged = { [weak self] in
            DispatchQueue.main.async { self?.rebuildMenu() }
        }

        // Silero VAD segmentation selected: load the CoreML model in the background so the first
        // session does not wait for it (sessions still load on their own VAD queue and fall back on failure).
        if DictationSegmentationSettings.load().engine == .silero {
            DictationSileroVAD.prewarm()
        }

        // Set up status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon()

        // Build the menu
        rebuildMenu()

        // Observe state changes to update icon and menu
        appState.onStateChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.updateIcon()
                self?.rebuildMenu()
            }
        }

        // Observe ASR service manager state changes
        appState.asrServiceManager.onStateChanged = { [weak self] in
            self?.rebuildMenu()
        }
        appState.localASRServiceManager.onStateChanged = { [weak self] in
            self?.rebuildMenu()
        }

        // Boot ASR into the local Mac service whenever it's available, so a fresh reinstall (or a
        // session that was left on a remote endpoint) uses local :19527 WITHOUT the user manually
        // clicking "本地 ASR". The LocalASR LaunchAgent normally keeps :19527 alive, so this just
        // health-probes and reflects .running; if absent it starts it. We only switch the endpoint
        // when local is confirmed healthy — local-unavailable leaves the current (possibly remote)
        // endpoint untouched so the user is never stranded on a dead local endpoint.
        autoSelectLocalASRAtLaunch()
        // Reflect meeting-recording state in the menu bar so a background ("后台继续") recording is
        // discoverable + stoppable even when no window is open (BLOCKER-2 / MAJOR-1).
        MeetingRecorder.shared.onRecordingStateChanged = { [weak self] in
            DispatchQueue.main.async {
                self?.updateIcon()
                self?.rebuildMenu()
                // C8: a meeting starting / ending mid-dictation hides / restores the capsule and
                // removes / re-installs the Esc tap; nothing else would refresh the chrome then.
                self?.appState.refreshSessionChrome()
            }
        }
        appState.refreshRecordingCueAvailabilityStatusIfNeeded()
        appState.consumeAudioStartupRelaunchRecoveryIfNeeded()

        // Set up hotkey and check accessibility
        appState.setupHotkey()
        appState.checkAccessibility()

        // Launch recovery: downgrade any session left as .recording/.finalizing/.summarizing
        // (killed last run) to .interrupted so it reappears in the browse list. Off-main: it
        // re-opens N audio files for duration; persistQueue.sync inside serializes with later loads.
        //
        // MAJOR-1 (R4 review): reconcile runs ASYNC on a utility queue, so its body may execute after
        // an unbounded delay — long enough for a fast user to open the meeting window and START a
        // recording first. To make the defensive `excluding:` guard live, pass the recorder's active
        // meeting id (normally nil at launch); reconcile additionally re-reads `isRecording` /
        // `activeMeetingID` at write time so a recording that starts DURING the scan is never
        // downgraded mid-session.
        DispatchQueue.global(qos: .utility).async {
            MeetingStorage.shared.reconcileInterruptedRecordings(
                excluding: MeetingRecorder.shared.activeMeetingID
            )
        }

        // Sleep guard: a system sleep is a "pre-announced" interruption — synchronously flush the
        // in-progress meeting's segments + duration before the machine suspends so no data is lost
        // (interaction-review scenario d). We keep it simple + safe: flush only, recording resumes
        // on wake (or, if the audio engine died, the next stop/quit/reconcile finalizes it).
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )

        // R2: hotkey tap watchdog + wake/unlock re-check. The CGEventTap can silently die across
        // sleep / screen lock / TCC churn without ever firing its disabled callback, leaving the
        // hotkey dead. A 4s polling watchdog plus immediate wake/unlock re-checks rebuild it.
        registerHotkeyWakeObservers()
        appState.startHotkeyWatchdog()

        print("[AppDelegate] Started — status bar item active, App Nap disabled")
    }

    /// Subscribe to system wake / screen-wake / session-active so we can re-check the hotkey tap the
    /// instant the machine comes back, rather than waiting up to 4s for the watchdog tick.
    private func registerHotkeyWakeObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ] {
            wsCenter.addObserver(
                self,
                selector: #selector(handleSystemDidWake),
                name: name,
                object: nil
            )
        }
    }

    @objc private func handleSystemDidWake(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.appState.ensureHotkeyRunning()
        }
    }

    /// Clean ⌘Q while a meeting is recording: STOP the recorder first so the mixer drains and the
    /// final chunk is produced, briefly await transcription finalization to capture that last
    /// segment, then persist the COMPLETE snapshot as `.finalizing`, and let the quit proceed. The
    /// audio container is closed by `stopRecording`, so the WAV/CAF header flushes (MAJOR-1).
    ///
    /// NOTE (R4): launch reconcile now downgrades ALL `.finalizing` orphans regardless of age, so a
    /// clean quit MID-recording/summarize (before the first-summary task converges to `.completed`)
    /// will appear as `.interrupted` on next launch — by design, and honest: that session genuinely
    /// was interrupted before natural completion (content preserved, deletable, re-summarizable). The
    /// happy path (quit AFTER the summary lands) leaves `.completed` on disk, which reconcile skips.
    /// `.finalizing` is therefore NOT a protected terminal state — do not assume it survives a kill.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let recorder = MeetingRecorder.shared
        if meetingTerminationInFlight { return .terminateLater }
        guard recorder.hasActiveMeetingLifecycle else {
            return .terminateNow
        }
        meetingTerminationInFlight = true
        // Stop + drain + finalize on the main actor (recorder is @Observable / main-thread). The
        // runloop keeps servicing main after `.terminateLater`, so this awaited main-actor work is
        // not deadlocked; we reply when it completes.
        Task { @MainActor in
            // A quit during microphone/ScreenCapture startup waits for the same in-flight start.
            // The window either publishes `.recording` or removes the failed stub and returns idle.
            if case .starting = recorder.lifecycle {
                _ = await recorder.waitForRecordingStartSettlement()
            }
            guard let id = recorder.activeMeetingID else {
                self.meetingTerminationInFlight = false
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            // 1. Stop FIRST: drains the mixer's tail block, flushes the in-progress segment, and
            //    enqueues the final chunk into the coordinator. If the window already initiated
            //    stop, this awaits that same result rather than starting a second physical stop.
            let stopResult = await recorder.stopRecording()
            // 2. Bounded wait for the final segment(s) to transcribe so the snapshot is complete.
            //    Capped so a slow/unreachable ASR cannot hang quit (best effort; reconcile is the
            //    backstop). finalizeTranscription returns once the pipeline drains.
            let finalization = await Self.finalizeWithTimeout(recorder: recorder, seconds: 4)
            // 3. Persist the complete snapshot as .finalizing (NOT left .recording). On next launch
            //    reconcile downgrades this .finalizing orphan to .interrupted (R4: all orphans are
            //    reconciled regardless of age) — content is fully preserved; see the doc note above.
            let persistence = MeetingStorage.shared.updateMeetingResult(id: id) { m in
                if let finalization { m.segments = finalization.segments }
                m.duration = stopResult.payload?.duration ?? recorder.currentDuration
                m.status = .finalizing
                m.lastFlushedAt = Date()
            }
            guard case .written = persistence else {
                // Keep `.stopping(id)` and the cached stop result so a later quit can retry the
                // write without touching HAL or losing the in-memory final transcript.
                self.meetingTerminationInFlight = false
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            recorder.completeMeetingPersistence(meetingID: id)
            self.meetingTerminationInFlight = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Await `finalizeTranscription()` but give up after `seconds` so a slow ASR cannot hang quit.
    /// Returns the finalization result, or nil on timeout (caller keeps the heartbeat-flushed
    /// segments; reconcile remains the ultimate backstop).
    @MainActor
    private static func finalizeWithTimeout(
        recorder: MeetingRecorder,
        seconds: Double
    ) async -> RealtimeFinalizationResult? {
        let result = OneShotResult<RealtimeFinalizationResult?>()
        let finalizationTask = Task {
            result.resolve(await recorder.finalizeTranscription())
        }
        let deadlineTask = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                result.resolve(nil)
            } catch {
                // The finalization won and cancelled this deadline.
            }
        }
        let value = await result.value()
        finalizationTask.cancel()
        deadlineTask.cancel()
        return value
    }

    func applicationWillTerminate(_ notification: Notification) {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.removeObserver(self, name: NSWorkspace.willSleepNotification, object: nil)
        wsCenter.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
        wsCenter.removeObserver(self, name: NSWorkspace.screensDidWakeNotification, object: nil)
        wsCenter.removeObserver(self, name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        appState.localASRServiceManager.terminate()
        // Quit or controlled relaunch: the 3 s grace revert would die with the process. Bounded wait.
        CaretLocator.shared.revertEnhancedUINow()
        keepAliveTimer?.invalidate()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        appState.cleanup()  // also stops the hotkey watchdog timer (performCleanup)
    }

    /// System is about to sleep: synchronously flush the in-progress meeting so the latest segments
    /// + duration are on disk before suspension. Best effort, no UI side effects — recording is left
    /// running (it resumes on wake); if the engine died on wake, stop/quit/reconcile finalizes it.
    @objc private func handleSystemWillSleep(_ notification: Notification) {
        let recorder = MeetingRecorder.shared
        guard recorder.isRecording else { return }
        recorder.flushAutoSaveSynchronously()
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        // Dictation state takes priority for the icon (its existing single-standby model). When the
        // app is otherwise idle but a MEETING recording is active (incl. after "后台继续"), surface a
        // red record glyph + tooltip so the background recording is discoverable (BLOCKER-2).
        let meetingRecording = MeetingRecorder.shared.hasActiveMeetingLifecycle
        let dictationBusy = appState.isStarting || appState.isRecording || appState.isProcessing || appState.isPolishing

        if meetingRecording && !dictationBusy {
            let img = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "会议录音进行中")
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            button.image = img?.withSymbolConfiguration(config)
            button.title = ""
            button.toolTip = "会议录音进行中（点击菜单可停止）"
            button.setAccessibilityLabel("Voice2Text，会议录音进行中")
        } else {
            button.image = NSImage(
                systemSymbolName: appState.menuBarIcon,
                accessibilityDescription: appState.menuBarAccessibilityDescription
            ) ?? NSImage(
                systemSymbolName: "mic.slash",
                accessibilityDescription: appState.menuBarAccessibilityDescription
            )
            button.title = appState.menuBarBadgeText
            button.toolTip = meetingRecording
                ? appState.menuBarTooltipText + "\n会议录音进行中"
                : appState.menuBarTooltipText
            button.setAccessibilityLabel(appState.menuBarAccessibilityDescription)
        }
    }

    /// P4: every status-bar menu is built with `autoenablesItems = false`. With the AppKit default
    /// (true) the `isEnabled = !isSessionConfigurationLocked` assignments below were silently ignored,
    /// so 「录音中置灰」 never took effect.
    static func makeStaticMenu(title: String = "") -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        return menu
    }

    func buildStatusMenu() -> NSMenu {
        let menu = Self.makeStaticMenu()

        let statusItem = NSMenuItem(title: "状态：\(appState.statusText)", action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        if let inputDeviceLine = appState.inputDeviceMenuLine {
            let inputItem = NSMenuItem(title: inputDeviceLine, action: nil, keyEquivalent: "")
            inputItem.isEnabled = false
            menu.addItem(inputItem)
        }

        // R4: read-only session health diagnostic (self-heals / weak-audio drops), only when non-trivial.
        if let diagnostic = appState.sessionDiagnosticLine {
            let diagnosticItem = NSMenuItem(title: diagnostic, action: nil, keyEquivalent: "")
            diagnosticItem.isEnabled = false
            menu.addItem(diagnosticItem)
        }

        if !appState.lastTranscription.isEmpty {
            let lastItem = NSMenuItem(title: "上次：\(appState.lastTranscription)", action: nil, keyEquivalent: "")
            lastItem.isEnabled = false
            menu.addItem(lastItem)
        }

        menu.addItem(.separator())

        menu.addItem(makeHotkeyMenuItem())
        menu.addItem(makeIndicatorStyleMenuItem())

        let recordingCueConfiguration = appState.recordingCueMenuConfiguration
        let recordingCueItem = NSMenuItem(
            title: recordingCueConfiguration.title,
            action: #selector(toggleRecordingCue),
            keyEquivalent: ""
        )
        recordingCueItem.target = self
        recordingCueItem.state = recordingCueConfiguration.state
        recordingCueItem.isEnabled = recordingCueConfiguration.isEnabled
        menu.addItem(recordingCueItem)

        // ── ASR 区域 ──
        menu.addItem(.separator())

        // 本地 ASR 一键启动+切换
        menu.addItem(makeLocalASRComboMenuItem())

        // 当前端点显示（可切回）
        menu.addItem(makeCurrentEndpointMenuItem())

        menu.addItem(.separator())

        // ASR 服务地址设置
        let asrSettingsItem = NSMenuItem(
            title: "ASR 服务地址设置…",
            action: #selector(openASRSettings),
            keyEquivalent: ""
        )
        asrSettingsItem.target = self
        asrSettingsItem.isEnabled = !appState.isSessionConfigurationLocked
        menu.addItem(asrSettingsItem)

        // AI Polish section
        menu.addItem(NSMenuItem.separator())

        // First item of the section: pipeline order is ASR → disfluency cleanup → (optional) AI polish.
        let disfluencyItem = NSMenuItem(title: "去除语气词和口吃", action: #selector(toggleRemoveDisfluencies), keyEquivalent: "")
        disfluencyItem.target = self
        disfluencyItem.state = appState.removeDisfluenciesEnabled ? .on : .off
        disfluencyItem.isEnabled = !appState.isSessionConfigurationLocked
        disfluencyItem.toolTip = AppState.disfluencyFilterMenuHelp
        menu.addItem(disfluencyItem)

        let polishItem = NSMenuItem(title: "默认使用 AI 润色", action: #selector(toggleAIPolish), keyEquivalent: "")
        polishItem.target = self
        polishItem.state = appState.isAIPolishEnabled ? .on : .off
        if appState.isSessionConfigurationLocked {
            polishItem.isEnabled = false
        } else if !LLMService.shared.isConfigured {
            polishItem.isEnabled = false
            polishItem.title = "默认使用 AI 润色（LLM 未配置）"
        }
        menu.addItem(polishItem)

        // Transcription mode (standard / realtime / hybrid) — three-state radio submenu.
        menu.addItem(makeTranscriptionModeMenuItem())
        // Segmentation engine (energy / Silero VAD) + Silero silence tier.
        menu.addItem(makeSegmentationEngineMenuItem())
        menu.addItem(makeVADSilenceMenuItem())

        let autoSendItem = NSMenuItem(title: "停止监听后自动发送", action: #selector(toggleAutoSendAfterStop), keyEquivalent: "")
        autoSendItem.target = self
        autoSendItem.state = appState.isAutoSendAfterStopEnabled ? .on : .off
        autoSendItem.isEnabled = !appState.isSessionConfigurationLocked
        menu.addItem(autoSendItem)

        let copyClipItem = NSMenuItem(title: "结束后复制全文到剪贴板", action: #selector(toggleCopyFullSessionToClipboard), keyEquivalent: "")
        copyClipItem.target = self
        copyClipItem.state = appState.copyFullSessionToClipboardOnStop ? .on : .off
        copyClipItem.isEnabled = !appState.isSessionConfigurationLocked
        menu.addItem(copyClipItem)

        let editPromptItem = NSMenuItem(title: "编辑 AI 润色模板…", action: #selector(editPolishPrompt), keyEquivalent: "")
        editPromptItem.target = self
        editPromptItem.isEnabled = LLMService.shared.isConfigured && !appState.isSessionConfigurationLocked
        menu.addItem(editPromptItem)

        let editHotwordItem = NSMenuItem(title: "编辑 ASR 热词库…", action: #selector(editHotwords), keyEquivalent: "")
        editHotwordItem.target = self
        editHotwordItem.state = HotwordStore.isEnabled() ? .on : .off   // 直观显示热词偏置是否启用
        editHotwordItem.isEnabled = !appState.isSessionConfigurationLocked
        menu.addItem(editHotwordItem)

        let llmSettingsItem = NSMenuItem(title: "LLM 设置…", action: #selector(openLLMSettings), keyEquivalent: "")
        llmSettingsItem.target = self
        llmSettingsItem.isEnabled = !appState.isSessionConfigurationLocked
        menu.addItem(llmSettingsItem)

        menu.addItem(.separator())

        let historyItem = NSMenuItem(title: "转写历史记录", action: #selector(openHistoryWindow), keyEquivalent: "h")
        historyItem.target = self
        menu.addItem(historyItem)

        // P3 (D5): withheld segments are not in the history; the card is their only way back.
        // UI G18: only listed once there is something to reopen.
        let withheldCount = InsertFallbackCardController.shared.recentCount
        if withheldCount > 0 {
            let withheldItem = NSMenuItem(
                title: "最近未插入的文字（\(withheldCount)）",
                action: #selector(reopenFallbackCard),
                keyEquivalent: ""
            )
            withheldItem.target = self
            menu.addItem(withheldItem)
        }

        // Meeting recording — reflects active-recording state so a background ("后台继续") recording
        // is discoverable and stoppable from the menu bar (BLOCKER-2 / MAJOR-1).
        let meetingRecording = MeetingRecorder.shared.hasActiveMeetingLifecycle
        let meetingItem = NSMenuItem(
            title: meetingRecording ? "会议录音进行中（点击打开窗口）" : "开始会议录音",
            action: #selector(openMeetingRecording),
            keyEquivalent: "m"
        )
        meetingItem.target = self
        if meetingRecording,
           let img = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "会议录音进行中") {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            meetingItem.image = img.withSymbolConfiguration(config)
        }
        menu.addItem(meetingItem)

        if meetingRecording {
            let stopMeetingItem = NSMenuItem(
                title: "⏹ 停止会议录音…",
                action: #selector(stopMeetingRecording),
                keyEquivalent: ""
            )
            stopMeetingItem.target = self
            menu.addItem(stopMeetingItem)
        }

        let notesItem = NSMenuItem(title: "会议记录", action: #selector(openMeetingNotes), keyEquivalent: "n")
        notesItem.target = self
        menu.addItem(notesItem)

        menu.addItem(.separator())

        let hintItem = NSMenuItem(title: appState.hotkeyMenuHintText, action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)

        if let secondaryHint = appState.secondaryMenuHintText {
            let hintItem2 = NSMenuItem(title: secondaryHint, action: nil, keyEquivalent: "")
            hintItem2.isEnabled = false
            menu.addItem(hintItem2)
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Voice2Text", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private func rebuildMenu() {
        let menu = buildStatusMenu()
        menu.delegate = self
        self.statusItem.menu = menu
    }

    // MARK: - NSMenuDelegate

    func menuDidClose(_ menu: NSMenu) {
        StatusMenuTracking.isOpen = false
        appState.refreshSessionChrome()   // Esc tap context snapshot (isOwnUIActive)
    }

    func menuWillOpen(_ menu: NSMenu) {
        StatusMenuTracking.isOpen = true   // Esc now closes the menu instead of cancelling dictation
        appState.refreshSessionChrome()    // push the new isOwnUIActive to the Esc tap snapshot
        // 仅首次打开菜单时（unknown）自动触发状态查询
        // 不对 unreachable 自动重查，避免 SSH 不可达时每次打开菜单都卡 5 秒
        if appState.asrServiceManager.serviceState == .unknown {
            Task {
                await appState.asrServiceManager.refreshStatus()
            }
        }
    }

    private func makeHotkeyMenuItem() -> NSMenuItem {
        let locked = appState.isSessionConfigurationLocked
        let hotkeyItem = NSMenuItem(
            title: SessionConfigurationMenuText.parentTitle("听写热键", locked: locked),
            action: nil,
            keyEquivalent: ""
        )
        let submenu = Self.makeStaticMenu(title: "听写热键")

        let currentItem = NSMenuItem(title: appState.currentHotkeyMenuTitle, action: nil, keyEquivalent: "")
        currentItem.isEnabled = false
        submenu.addItem(currentItem)
        submenu.addItem(.separator())

        for (index, preset) in HotkeyPreset.allCases.enumerated() {
            let item = NSMenuItem(
                title: appState.menuTitle(for: preset),
                action: #selector(selectHotkeyPreset(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = index
            item.state = appState.hotkeyPreset == preset ? .on : .off
            item.isEnabled = !appState.isSessionConfigurationLocked
            submenu.addItem(item)
        }

        submenu.addItem(.separator())

        let restoreItem = NSMenuItem(title: "恢复默认", action: #selector(restoreDefaultHotkey), keyEquivalent: "")
        restoreItem.target = self
        restoreItem.isEnabled = appState.hotkeyPreset != .defaultPreset
            && !appState.isSessionConfigurationLocked
        submenu.addItem(restoreItem)

        if locked {
            addSessionLockReason(to: submenu)
        }

        hotkeyItem.submenu = submenu
        return hotkeyItem
    }

    /// P1 「录音指示 ▸」: capsule + caret dot (default) / capsule only / caret dot only. Radio rows use
    /// `tag` = `DictationIndicatorStyle.allCases` index (renaming titles is safe). Locked during a session (D3).
    private func makeIndicatorStyleMenuItem() -> NSMenuItem {
        let current = appState.dictationIndicatorStyle
        let locked = appState.isSessionConfigurationLocked
        let parent = NSMenuItem(
            title: SessionConfigurationMenuText.parentTitle(current.parentTitle, locked: locked),
            action: nil,
            keyEquivalent: ""
        )
        let submenu = Self.makeStaticMenu(title: "录音指示")
        for (index, style) in DictationIndicatorStyle.allCases.enumerated() {
            let item = NSMenuItem(title: style.menuTitle, action: #selector(selectIndicatorStyle(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = style == current ? .on : .off
            item.isEnabled = !locked
            // UI G12: plain radio rows like 「转写模式」 (no icons — the three never lined up).
            submenu.addItem(item)
        }
        for text in [DictationIndicatorStyle.menuHint, DictationIndicatorStyle.caretLostHint] {
            let hint = NSMenuItem(title: "   " + text, action: nil, keyEquivalent: "")
            hint.isEnabled = false
            hint.setAccessibilityLabel("录音指示说明：" + text)
            submenu.addItem(hint)
        }
        // The lock note belongs to the three radio rows only: an indented row right under the hints,
        // not its own section. The two checkboxes below stay enabled during a session (they change no
        // transcription setting and apply at the next app switch).
        if locked {
            addSessionLockReason(to: submenu, leadingSeparator: false)
        }
        submenu.addItem(.separator())

        let wake = CaretWakeSettings.load()
        let electronItem = NSMenuItem(
            title: "在 VS Code、Slack 等应用中定位光标",
            action: #selector(toggleCaretWakeElectron),
            keyEquivalent: ""
        )
        electronItem.target = self
        electronItem.state = wake.wakeElectron ? .on : .off
        electronItem.toolTip = "适用于 VS Code、Slack、Obsidian、Discord、Notion 等 Electron 应用。切到这些应用时开启它们的辅助功能接口，第一次可能要等 1–2 秒圆点才出现。"
        submenu.addItem(electronItem)

        let browserItem = NSMenuItem(
            title: "在 Chrome、Edge 等浏览器中定位光标",
            action: #selector(toggleCaretWakeChromium),
            keyEquivalent: ""
        )
        browserItem.target = self
        browserItem.state = wake.wakeChromium ? .on : .off
        browserItem.toolTip = "适用于 Chrome、Edge、Brave、Arc。也用于不响应上一项的个别 Electron 应用。"
        submenu.addItem(browserItem)

        let browserHintText = "开启后，Rectangle 等窗口管理工具移动浏览器窗口可能失灵。"
        let browserHint = NSMenuItem(title: "   " + browserHintText, action: nil, keyEquivalent: "")
        browserHint.isEnabled = false
        browserHint.setAccessibilityLabel("浏览器光标定位说明：" + browserHintText)
        submenu.addItem(browserHint)

        parent.submenu = submenu
        return parent
    }

    @objc private func toggleCaretWakeElectron() {
        var settings = CaretWakeSettings.load()
        settings.wakeElectron.toggle()
        UserDefaults.standard.set(settings.wakeElectron, forKey: DefaultsKeys.caretWakeElectron)
        CaretLocator.shared.updateSettings(settings)
        rebuildMenu()
    }

    @objc private func toggleCaretWakeChromium() {
        var settings = CaretWakeSettings.load()
        settings.wakeChromium.toggle()
        UserDefaults.standard.set(settings.wakeChromium, forKey: DefaultsKeys.caretWakeChromium)
        // Turning it off reverts Enhanced UI on every browser we set it on, at once.
        CaretLocator.shared.updateSettings(settings)
        rebuildMenu()
    }

    @objc private func selectIndicatorStyle(_ sender: NSMenuItem) {
        let styles = DictationIndicatorStyle.allCases
        guard styles.indices.contains(sender.tag) else { return }
        appState.setDictationIndicatorStyle(styles[sender.tag])
        rebuildMenu()
    }

    /// R2: "转写模式 ▸" three-state single-select submenu (standard / realtime / hybrid). Mirrors the
    /// hotkey submenu's "current title + radio list + icon" pattern. Disabled while recording/processing.
    private func makeTranscriptionModeMenuItem() -> NSMenuItem {
        let current = appState.transcriptionMode
        let switchable = !appState.isSessionConfigurationLocked && !appState.isProcessing
        var parentTitle: String
        switch current {
        case .standard: parentTitle = "转写模式：标准"
        case .realtime: parentTitle = "转写模式：实时"
        case .hybrid:   parentTitle = "转写模式：混合近实时"
        }
        // UI G2: surface the locked state on the parent row itself (录音中是用户最想切却切不动的时刻),
        // so it's visible without expanding the submenu.
        parentTitle = SessionConfigurationMenuText.parentTitle(parentTitle, locked: !switchable)
        let parent = NSMenuItem(title: parentTitle, action: nil, keyEquivalent: "")
        let submenu = Self.makeStaticMenu(title: "转写模式")
        // B3 (R5): hybrid is the recommended new experience, but the default stays standard (see
        // selectTranscriptionMode / DefaultsKeys). The "（推荐）" suffix is pure discoverability text —
        // it does NOT change the default selection.
        // B2 (R5): the hybrid hint also sets expectations for editors that can't be live-corrected
        // (VSCode/Slack etc. → commit-only fallback), so users aren't surprised when those don't edit in place.
        let options: [(mode: TranscriptionMode, title: String, hint: String, symbol: String)] = [
            (.standard, "标准", "讲完静音后整段转写、一次插入，最稳。", "text.alignleft"),
            (.realtime, "实时", "每几秒插入一小段，不回改，最快但较碎。", "hare"),
            (.hybrid, "混合近实时（推荐）", "边说边出字，每 1–2 秒用更长上下文自动校正，定稿后不再变——最准且即时。", "wand.and.rays")
        ]

        for (index, option) in options.enumerated() {
            let selected = current == option.mode
            let item = NSMenuItem(title: option.title, action: #selector(selectTranscriptionMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = selected ? .on : .off
            item.isEnabled = switchable
            if let img = NSImage(systemSymbolName: option.symbol, accessibilityDescription: option.title) {
                let color: NSColor = selected ? .systemBlue : .secondaryLabelColor
                let config = NSImage.SymbolConfiguration(paletteColors: [color])
                item.image = img.withSymbolConfiguration(config)
            }
            submenu.addItem(item)
            // A single disabled hint line under the currently selected mode (keeps radio rows single-line).
            if selected {
                // B2 (R5): hybrid hint also primes degrade expectations so users hitting commit-only
                // editors (VSCode/Slack 等) understand why those insert whole segments instead of live-editing.
                let hintText = option.mode == .hybrid
                    ? option.hint + " 不叠加 AI 润色。（VSCode/Slack 等编辑器不支持实时校正，将自动整段插入）"
                    : option.hint
                let hint = NSMenuItem(title: "   " + hintText, action: nil, keyEquivalent: "")
                hint.isEnabled = false
                // UI G1: the visible title keeps leading-space indentation for sighted users, but give
                // VoiceOver a clean natural-language label (no indent) tied to the selected mode so the
                // honesty hint ("定稿后不再变 / 不叠加 AI 润色") is actually read, not skipped as noise.
                hint.setAccessibilityLabel("\(option.title)模式说明：\(hintText)")
                submenu.addItem(hint)
            }
        }

        if !switchable {
            addSessionLockReason(to: submenu)
        }

        parent.submenu = submenu
        return parent
    }

    /// Disabled "why can't I switch" line at the bottom of a session-locked submenu (转写模式 / 切段方式 /
    /// 静音时长 share it).
    /// `leadingSeparator: false` (「录音指示」): an indented row that reads as part of the hint rows above.
    private func addSessionLockReason(to submenu: NSMenu, leadingSeparator: Bool = true) {
        if leadingSeparator {
            submenu.addItem(.separator())
        }
        let reason = appState.sessionConfigurationLockReason ?? SessionConfigurationMenuText.lockedNote
        let lock = NSMenuItem(
            title: leadingSeparator ? reason : "   " + reason,
            action: nil,
            keyEquivalent: ""
        )
        lock.isEnabled = false
        submenu.addItem(lock)
    }

    /// "切段方式 ▸" radio submenu (能量法 / Silero VAD). Same lock rule as 转写模式: disabled while a
    /// session is starting / recording / processing, with the state shown on the parent row.
    private func makeSegmentationEngineMenuItem() -> NSMenuItem {
        let current = appState.segmentationEngine
        let switchable = !appState.isSessionConfigurationLocked && !appState.isProcessing
        let options: [(engine: DictationSegmentationEngine, title: String, hint: String)] = [
            (.energy, "能量法", "按音量判断停顿，标准模式静音 1.8 秒后切段。"),
            (.silero, "Silero VAD", "用本地 Silero 模型判断是否在说话，标准模式按「静音时长」切段。")
        ]
        // A Silero session that fell back to energy says so on the parent row (until the next session).
        let fellBack = current == .silero && appState.sessionSegmentationFellBack
        let parentTitle = SessionConfigurationMenuText.parentTitle(
            "切段方式：" + (options.first(where: { $0.engine == current })?.title ?? "Silero VAD"),
            note: fellBack ? SessionConfigurationMenuText.segmentationFallbackNote : nil,
            locked: !switchable
        )
        let parent = NSMenuItem(title: parentTitle, action: nil, keyEquivalent: "")
        let submenu = Self.makeStaticMenu(title: "切段方式")
        for (index, option) in options.enumerated() {
            let selected = option.engine == current
            let item = NSMenuItem(title: option.title, action: #selector(selectSegmentationEngine(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = selected ? .on : .off
            item.isEnabled = switchable
            submenu.addItem(item)
            if selected {
                let hint = NSMenuItem(title: "   " + option.hint, action: nil, keyEquivalent: "")
                hint.isEnabled = false
                hint.setAccessibilityLabel("\(option.title)说明：\(option.hint)")
                submenu.addItem(hint)
            }
        }
        if fellBack {
            submenu.addItem(.separator())
            let note = NSMenuItem(title: SessionConfigurationMenuText.segmentationFallbackDetail, action: nil, keyEquivalent: "")
            note.isEnabled = false
            submenu.addItem(note)
        }
        if !switchable {
            addSessionLockReason(to: submenu)
        }
        parent.submenu = submenu
        return parent
    }

    /// "静音时长 ▸" radio submenu (0.6 / 0.8 / 1.2 秒). Only meaningful with Silero VAD.
    private func makeVADSilenceMenuItem() -> NSMenuItem {
        let current = appState.vadSilenceSeconds
        let isSilero = appState.segmentationEngine == .silero
        let unlocked = !appState.isSessionConfigurationLocked && !appState.isProcessing
        let parentTitle = SessionConfigurationMenuText.parentTitle(
            "静音时长：" + Self.silenceTierTitle(current),
            locked: !unlocked
        )
        let parent = NSMenuItem(title: parentTitle, action: nil, keyEquivalent: "")
        let submenu = Self.makeStaticMenu(title: "静音时长")
        for (index, seconds) in DictationSegmentationSettings.silenceOptions.enumerated() {
            let item = NSMenuItem(
                title: Self.silenceTierTitle(seconds),
                action: #selector(selectVADSilence(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = index
            item.state = abs(seconds - current) < 0.001 ? .on : .off
            item.isEnabled = unlocked && isSilero
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let hintText = isSilero
            ? "标准模式下说完后静音多久切成一段；实时、混合模式沿用各自的时长。"
            : "仅在切段方式为 Silero VAD 时可用。"
        let hint = NSMenuItem(title: hintText, action: nil, keyEquivalent: "")
        hint.isEnabled = false
        submenu.addItem(hint)
        if !unlocked {
            addSessionLockReason(to: submenu)
        }
        parent.submenu = submenu
        return parent
    }

    private static func silenceTierTitle(_ seconds: TimeInterval) -> String {
        String(format: "%.1f 秒", seconds)
    }

    @objc private func selectSegmentationEngine(_ sender: NSMenuItem) {
        let engines: [DictationSegmentationEngine] = [.energy, .silero]
        guard sender.tag >= 0, sender.tag < engines.count else { return }
        appState.setSegmentationEngine(engines[sender.tag])
        rebuildMenu()
    }

    @objc private func selectVADSilence(_ sender: NSMenuItem) {
        let options = DictationSegmentationSettings.silenceOptions
        guard sender.tag >= 0, sender.tag < options.count else { return }
        appState.setVADSilenceSeconds(options[sender.tag])
        rebuildMenu()
    }

    @objc private func checkASRService() {
        appState.checkASR()
    }

    // MARK: - Local ASR Combo MenuItem (一键启动+切换)

    private func makeLocalASRComboMenuItem() -> NSMenuItem {
        let mgr = appState.localASRServiceManager
        let localState = mgr.state
        let isCurrentEndpoint = mgr.isUsingLocalEndpoint

        let title: String
        let symbolName: String
        let color: NSColor
        let action: Selector?
        let enabled: Bool

        switch localState {
        case .stopped:
            title = "本地 ASR：已停止，点击启动并切换"
            symbolName = "circle"
            color = .secondaryLabelColor
            action = #selector(switchToLocalASROrToggle)
            enabled = true

        case .starting:
            title = "本地 ASR：正在启动…"
            symbolName = "arrow.clockwise.circle"
            color = .systemOrange
            action = #selector(switchToLocalASROrToggle)   // 启动中点击 = 取消/停止
            enabled = true

        case .loadingModel:
            title = "本地 ASR：模型加载中…"
            symbolName = "arrow.down.circle"
            color = .systemOrange
            action = #selector(switchToLocalASROrToggle)
            enabled = true

        case .running:
            if isCurrentEndpoint {
                title = "本地 ASR：运行中（当前使用）"
                symbolName = "circle.fill"
                color = .systemGreen
                action = #selector(switchToLocalASROrToggle)   // 点击 = 停止服务
                enabled = true
            } else {
                title = "本地 ASR：运行中，点击切换使用"
                symbolName = "circle.fill"
                color = .systemGreen
                action = #selector(switchToLocalASROrToggle)   // 点击 = 切换 endpoint
                enabled = true
            }

        case .stopping:
            title = "本地 ASR：正在停止…"
            symbolName = "arrow.clockwise.circle"
            color = .systemOrange
            action = nil
            enabled = false

        case .error:
            title = "本地 ASR：错误，点击重试"
            symbolName = "exclamationmark.triangle"
            color = .systemRed
            action = #selector(switchToLocalASROrToggle)   // 点击 = 重新启动
            enabled = true
        }

        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled && !appState.isSessionConfigurationLocked
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(paletteColors: [color])
            item.image = img.withSymbolConfiguration(config)
        }
        // tooltip 显示详细信息
        switch localState {
        case .starting(let d), .loadingModel(let d): item.toolTip = d
        case .error(let msg): item.toolTip = msg
        default: break
        }

        return item
    }

    // MARK: - Current Endpoint MenuItem (当前端点显示，可切回)

    private func makeCurrentEndpointMenuItem() -> NSMenuItem {
        let mgr = appState.localASRServiceManager

        // R4 (T3): while temporarily failed over to the public proxy, show an informational line that
        // makes the "临时 · 自动切回" nature explicit (so the user doesn't think their default changed).
        if appState.isASRFailoverActive {
            let item = NSMenuItem(
                title: "当前 ASR：\(ASRService.failoverMenuSummary(onFallback: true))",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            return item
        }

        let summary = ASRService.currentEndpointMenuSummary()

        if mgr.isUsingLocalEndpoint && mgr.canSwitchBackToPreviousEndpoint {
            // 当前用本地，可以切回
            let item = NSMenuItem(
                title: "当前 ASR：\(summary)（点击切回上次）",
                action: #selector(switchBackFromLocalASR),
                keyEquivalent: ""
            )
            item.target = self
            item.isEnabled = !appState.isSessionConfigurationLocked
            return item
        } else if mgr.isUsingLocalEndpoint {
            // 当前用本地，没有上次记录
            let item = NSMenuItem(title: "当前 ASR：\(summary)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        } else {
            // 当前用远程，disabled 纯显示
            let item = NSMenuItem(title: "当前 ASR：\(summary)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
    }

    private func compactLocalStatus(_ detail: String, fallback: String) -> String {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let compact = trimmed.replacingOccurrences(of: "\n", with: " ")
        return compact.count > 30 ? "\(compact.prefix(30))…" : compact
    }

    /// Launch-time policy (see call site in applicationDidFinishLaunching): bring ASR "home" to the
    /// local Mac service when it's reachable. `startService()` first health-probes :19527 — if the
    /// LaunchAgent already has it up, it transitions straight to `.running` (and finds the PID in the
    /// background); otherwise it launches it. Once `.running`, select the local endpoint unless we're
    /// already on it. If local never becomes healthy, the current endpoint is left as-is so a remote
    /// fallback keeps working until local is back.
    private func autoSelectLocalASRAtLaunch() {
        let mgr = appState.localASRServiceManager
        Task { @MainActor in
            await mgr.startService()
            if mgr.state == .running && !mgr.isUsingLocalEndpoint {
                mgr.switchToLocalEndpoint()
            }
        }
    }

    @objc func switchToLocalASROrToggle() {
        guard !appState.isSessionConfigurationLocked && !appState.isProcessing else { return }
        let mgr = appState.localASRServiceManager

        switch mgr.state {
        case .running:
            if mgr.isUsingLocalEndpoint {
                Task { await mgr.stopService() }
            } else {
                mgr.switchToLocalEndpoint()
            }

        case .stopped, .error:
            Task {
                await mgr.startService()
                if mgr.state == .running {
                    mgr.switchToLocalEndpoint()
                }
            }

        case .starting, .loadingModel:
            Task { await mgr.stopService() }

        case .stopping:
            break
        }
    }

    @objc private func switchBackFromLocalASR() {
        guard !appState.isSessionConfigurationLocked && !appState.isProcessing else { return }
        appState.localASRServiceManager.switchBackToPreviousEndpoint()
        rebuildMenu()
    }

    @objc private func toggleRecordingCue() {
        appState.isRecordingCueEnabled.toggle()
    }

    @objc private func selectHotkeyPreset(_ sender: NSMenuItem) {
        guard !appState.isSessionConfigurationLocked else { return }
        guard HotkeyPreset.allCases.indices.contains(sender.tag) else { return }
        appState.updateHotkeyPreset(HotkeyPreset.allCases[sender.tag])
    }

    @objc private func restoreDefaultHotkey() {
        appState.updateHotkeyPreset(.defaultPreset)
    }

    @objc private func openHistoryWindow() {
        if historyWindow == nil {
            let view = NSHostingView(rootView: HistoryView())
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = view
            window.title = "转写历史记录"
            window.center()
            window.isReleasedWhenClosed = false
            historyWindow = window
        }
        historyWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func reopenFallbackCard() {
        InsertFallbackCardController.shared.reopen()
    }

    @objc private func openMeetingRecording() {
        openMeetingWindow()
    }

    /// Stop an active meeting recording from the menu bar (works even when the window was closed via
    /// "后台继续"). Reopen the window first so the SwiftUI view re-enters the hierarchy and its
    /// `.meetingStopRequested` observer is live + the user sees finalize/summary progress, then post
    /// the stop request on the next runloop tick (BLOCKER-2 / MAJOR-1).
    @objc private func stopMeetingRecording() {
        openMeetingWindow()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .meetingStopRequested, object: nil)
        }
    }

    @objc private func openMeetingNotes() {
        openNotesWindow()
    }

    @objc private func toggleAIPolish() {
        appState.isAIPolishEnabled.toggle()
    }

    @objc private func toggleAutoSendAfterStop() {
        appState.isAutoSendAfterStopEnabled.toggle()
    }

    @objc private func toggleCopyFullSessionToClipboard() {
        appState.copyFullSessionToClipboardOnStop.toggle()
    }

    @objc private func toggleRemoveDisfluencies() {
        appState.removeDisfluenciesEnabled.toggle()
    }

    @objc private func toggleRealtimeTranscription() {
        appState.isRealtimeMode.toggle()
    }

    /// R2: three-state transcription-mode submenu selection (tag = index into [standard, realtime, hybrid]).
    @objc private func selectTranscriptionMode(_ sender: NSMenuItem) {
        let modes: [TranscriptionMode] = [.standard, .realtime, .hybrid]
        guard sender.tag >= 0, sender.tag < modes.count else { return }
        appState.setTranscriptionMode(modes[sender.tag])
        rebuildMenu()
    }

    @objc private func editPolishPrompt() {
        PromptEditorWindow.shared.show()
    }

    @objc private func editHotwords() {
        HotwordEditorWindow.shared.onSaved = { [weak self] in
            self?.rebuildMenu()
        }
        HotwordEditorWindow.shared.show()
    }

    @objc private func openLLMSettings() {
        LLMSettingsWindow.shared.onSaved = { [weak self] in
            self?.rebuildMenu()
            self?.updateIcon()
        }
        LLMSettingsWindow.shared.show()
    }

    @objc private func openASRSettings() {
        ASRSettingsWindow.shared.onSaved = { [weak self] in
            guard let self else { return }
            let mgr = self.appState.localASRServiceManager
            // 如果用户当前在本地模式，设置了新 URL，则：
            // 新 URL 视为"上一次 endpoint"（替换 previousBaseURL），当前保持本地 endpoint 不变
            if mgr.isUsingLocalEndpoint {
                let newURL = UserDefaults.standard.string(forKey: ASRService.defaultsKey)
                if newURL != LocalASRServiceManager.localBaseURL.absoluteString {
                    // 用户填了非本地 URL，把它存为 previous，当前保持本地
                    UserDefaults.standard.set(newURL, forKey: "localASR_previousBaseURL")
                    UserDefaults.standard.set(
                        LocalASRServiceManager.localBaseURL.absoluteString,
                        forKey: ASRService.defaultsKey
                    )
                }
            }
            self.rebuildMenu()
        }
        ASRSettingsWindow.shared.show()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Meeting Windows

    private let meetingWindowDelegate = MeetingWindowCloseGuard()

    private func openMeetingWindow() {
        if meetingWindow == nil {
            let view = NSHostingView(rootView: MeetingWindow())
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 550, height: 700),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = view
            window.title = "会议录音"
            window.center()
            window.isReleasedWhenClosed = false
            window.delegate = meetingWindowDelegate
            meetingWindow = window
        }
        meetingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func openNotesWindow() {
        if notesWindow == nil {
            let view = NSHostingView(rootView: MeetingListWindow())
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = view
            window.title = "会议记录"
            window.center()
            window.isReleasedWhenClosed = false
            notesWindow = window
        }
        notesWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

enum RuntimeEnvironment {
    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
        ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil
    }
}

extension Notification.Name {
    /// Posted by the meeting window's close guard when the user picks "停止并保存" in the
    /// recording close-confirm. MeetingWindow observes it to run its normal stop flow.
    static let meetingStopRequested = Notification.Name("com.example.lingnanvoice.macos.meetingStopRequested")

    /// Posted (with the meeting id as `object`) whenever a meeting's summary/title is (re)generated
    /// and persisted, so list/detail windows can refresh. Detail window posts it on regenerate;
    /// the recording window's first-summary task posts it on completion. (List auto-refresh on this
    /// notification is wired in R3.)
    static let meetingDidUpdate = Notification.Name("com.example.lingnanvoice.macos.meetingDidUpdate")

    /// Posted (with the meeting id as `object`) after a meeting directory is deleted, so list/detail
    /// windows can drop the row, clear selection, and tear down any active playback. (R3)
    static let meetingDidDelete = Notification.Name("com.example.lingnanvoice.macos.meetingDidDelete")
}

/// NSWindowDelegate for the meeting window. When a meeting is recording, intercepts the red-X
/// close and presents 停止并保存(default) / 后台继续 / 取消 — never silently dropping data.
final class MeetingWindowCloseGuard: NSObject, NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let recorder = MeetingRecorder.shared
        switch recorder.lifecycle {
        case .idle:
            return true
        case .starting, .stopping:
            // The owning view must stay alive until its in-flight start/stop finishes persistence.
            return false
        case .recording:
            break
        }

        let alert = NSAlert()
        alert.messageText = "正在录音"
        alert.informativeText = "要停止并保存这次会议录音，还是让它在后台继续录音？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "停止并保存")   // default (return)
        alert.addButton(withTitle: "后台继续")     // keeps recording, allows close
        alert.addButton(withTitle: "取消")         // do nothing

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            // Ask the window to run its normal stop flow; keep the window open to show progress.
            NotificationCenter.default.post(name: .meetingStopRequested, object: nil)
            return false
        case .alertSecondButtonReturn:
            // Background-continue: allow close; recording keeps running (window not released).
            return true
        default:
            return false  // cancel
        }
    }
}

typealias DictationAudioTranscriber = @Sendable (
    Data,
    TimeInterval?,
    String?
) async throws -> String

typealias DictationPolishStreamer = @Sendable (
    String,
    String?,
    @escaping (String) async throws -> Void
) async throws -> Void

typealias DictationASRHealthChecker = @Sendable (URL) async -> Bool

/// Hybrid Layer B decision for one final ASR result (pure, unit-testable via
/// `AppState.hybridCommitDecision`).
enum HybridCommitDecision: Equatable {
    /// Commit this (already disfluency-filtered) text.
    case commit(String)
    /// ASR returned empty / hallucinated text → accept the provisional as-is + yellow pulse (baseline).
    case acceptProvisionalASREmpty
    /// ASR returned speech but the disfluency filter removed all of it → accept the provisional as-is,
    /// silently, and treat the link as healthy.
    case acceptProvisionalFiltered
}

/// Hybrid Layer A decision for one re-transcription (pure, unit-testable via
/// `AppState.hybridProvisionalDecision`).
enum HybridProvisionalDecision: Equatable {
    /// Show this (already disfluency-filtered) text as the provisional.
    case update(String)
    /// ASR returned empty / hallucinated text → ignore silently (baseline).
    case skipASREmpty
    /// ASR returned speech the filter removed entirely → keep the provisional, but we heard speech.
    case skipFiltered
}

/// Feedback for a hybrid Layer B final that was only fillers (pure, unit-testable via
/// `AppState.hybridFilteredAcceptFeedback`).
enum HybridFilteredAcceptFeedback: Equatable {
    /// A non-empty provisional stays on screen as the committed text → same green commit feedback.
    case committed
    /// Nothing was on screen → silent.
    case silent
}

struct DictationInsertionActions: Sendable {
    let insertText: @Sendable (String, Bool) -> Void
    let typeToken: @Sendable (String) -> Void
    let pressReturn: @Sendable () -> Void
    let finalizeClipboard: @Sendable (String) -> Void

    static let live = DictationInsertionActions(
        insertText: { TextInserter.insertText($0, shouldPressReturnAfterInsert: $1) },
        typeToken: { TextInserter.typeToken($0) },
        pressReturn: { TextInserter.pressReturn() },
        finalizeClipboard: { text in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    )
}

@MainActor
final class AppState {
    enum IndicatorDisplayMode: Equatable {
        case hidden
        case recording
        case recovering
        case processing
    }

    private(set) var isStarting = false
    var isRecording = false
    private(set) var isRecoveringAudio = false
    var isProcessing = false
    var statusText = "待命"
    var lastTranscription = ""
    /// 会话累积全文（恢复旧行为：结束后整段进剪贴板供 ⌘V）。仅累积「实际插入到光标的文本」，
    /// 按插入顺序背靠背拼接（无分隔符，镜像插入行为）。hybrid 蓝色暂定相位不计入，只计 Layer B 定稿；
    /// 幻觉/空/丢弃段不计入。@MainActor 主线程独占读写；reset 兜底清空，stopListening 末尾消费。
    private(set) var sessionInsertedText: String = ""
    /// Hotword `context` snapshot taken once at `startListening` (mirrors the
    /// `transcriptionMode` session-snapshot semantics). nil when disabled/empty.
    /// Passed verbatim to every ASR call in the session so hybrid's repeated
    /// re-transcription stays consistently biased. Cleared in resetCurrentSessionState.
    private var sessionHotwordContext: String? = nil
    /// Disfluency-filter snapshot taken once at `startListening` (same semantics as the hotword
    /// snapshot). Every ASR result point — standard/realtime, retry, hybrid Layer A AND Layer B — reads
    /// this same snapshot; A/B diverging would backspace-retype every filler at each hybrid commit.
    /// nil after reset → falls back to the current preference. Cleared in resetCurrentSessionState.
    private var sessionRemoveDisfluencies: Bool? = nil
    /// Hotword entries that contain a disfluency trigger (e.g. 璐璐 / 额尔古纳), protected from the filter.
    private var sessionDisfluencyProtectedTerms: DisfluencyFilter.ProtectedTerms = .none
    var lastSegmentError: String?
    private(set) var hotkeyPreset = AppState.loadHotkeyPreset()
    private(set) var currentSessionAIPolishMode: SessionAIPolishMode?
    private let audioRecorder: ContinuousAudioRecording
    private let cuePlayer: RecordingCuePlaying
    private let recordingIndicator: RecordingIndicatorControlling
    private let llmConfiguredProvider: () -> Bool
    private let audioStartupRecoveryController: AudioStartupRecoveryControlling
    private let meetingRecordingProvider: () -> Bool
    private let audioFeedbackPresenter: AudioSessionFeedbackPresenting
    private let feedbackScheduler: AudioDeadlineScheduling
    private let audioTranscriber: DictationAudioTranscriber
    private let polishStreamer: DictationPolishStreamer
    private let asrHealthChecker: DictationASRHealthChecker
    private var audioStartGeneration: UInt64 = 0
    private var nextLifecycleOperationID: UInt64 = 0
    private var activeStartOperationID: UInt64?
    private var sessionLongOptionPressID: UUID?
    private var activeStopOperationID: UInt64?
    private var currentSessionToken: DictationSessionToken?
    private var currentPipelineToken: DictationWorkToken?
    private var startupFeedbackDeadline: AudioDeadlineCancellation?
    private var halAvailabilityTask: Task<Void, Never>?
    private(set) var isAudioUnavailable = false
    private(set) var isRelaunchPending = false
    private(set) var lastAudioStartFeedback: AudioSessionFeedbackSpec?
    private(set) var activeInputDevice: ActiveInputDevice?
    private var isStopInFlight = false
    private var didDowngradeRequestedAIToRaw = false

    // R3: stop-flow stuck guard.
    private var stopInFlightStartedAt: TimeInterval = 0
    static let stopInFlightForceResetThreshold: TimeInterval = 15

    // R2: hotkey tap watchdog.
    private var hotkeyWatchdogTimer: Timer?
    private var lastHotkeyRebuildTime: TimeInterval = 0

    // R4: session-level feedback / health statistics (all main-thread read/write).
    private(set) var sessionTranscribedCharCount: Int = 0
    private(set) var droppedSegmentCount: Int = 0
    private var consecutiveDropCount: Int = 0
    private(set) var recoveredCount: Int = 0
    private var consecutiveRecoveryFailCount: Int = 0
    private var lastRecoveryFailureDetail: String?
    private var lastSpeechSegmentAt: TimeInterval = 0
    private var recordingSessionStartedAt: TimeInterval = 0
    private var didWarnWrongMicThisSession = false
    var lastTranscriptionFeedback: String?
    /// Distinguishes the transient "✓ 已转写 N 字" status so its delayed fallback only fires when the
    /// status hasn't been overwritten by a newer message.
    private var pendingSuccessStatusText: String?
    /// Consecutive-drop threshold (K): after this many low-energy drops with no success in between,
    /// surface an L1 "声音太弱" hint. Any success resets the counter.
    private static let consecutiveDropWarnThreshold = 3
    /// No-speech window before the wrong-mic L2 warning fires (seconds).
    private static let wrongMicWarnAfterSilent: TimeInterval = 8
    static let audioStartTimeout: TimeInterval = 5

    // MARK: - R4: transcription ledger (T1) + retry (T2) + failover (T3) + stall supervisor (T4)

    /// Per-segment success ledger (read-only overlay on the insertion path; main-thread only).
    private let ledger = TranscriptionLedger()

    /// A failed-but-retryable segment awaiting re-send. Pumped by the 4s watchdog tick (no new timer).
    private struct RetryItem {
        let segId: UInt64
        let route: LedgerRoute
        let audio: Data
        let source: TranscriptionSource
        let bornGeneration: UInt64   // retryGeneration snapshot at enqueue (staleness fence)
        let createdAt: TimeInterval
        var attempt: Int             // retries performed so far (NOT incl. first send)
        var nextEarliestAt: TimeInterval
        /// P3: the original segment's binding — a retry lands seconds later and must be judged
        /// against the app the user was in when they said it.
        var target: InsertionTarget? = nil
    }
    private var retryQueue: [RetryItem] = []
    /// Bumped on every session start / stop / cleanup / force-reset so retries born in a prior session
    /// are discarded ("only-account, don't-reinsert") and never type stale text into a new session.
    private var retryGeneration: UInt64 = 0
    private let retryPumpSlot = DictationOperationSlot()
    private static let maxRetryAttempts = 3
    private static let retryBackoffBase: TimeInterval = 0.8
    private static let retryBackoffCap: TimeInterval = 6
    private static let retryStaleAfter: TimeInterval = 12

    /// Failover coordinator (T3) + consecutive-failure accounting + periodic local probe schedule.
    private let failover = EndpointFailoverCoordinator()
    private var consecutiveASRFailures = 0
    private var lastPrimaryProbeAt: TimeInterval = 0
    private let failoverProbeSlot = DictationOperationSlot()
    private static let primaryProbeInterval: TimeInterval = 10
    private static let failoverThreshold = 3
    /// T4 stall window: heard speech but no ledger success within this window → suspect link failure.
    private static let transcriptionStallWindow: TimeInterval = 10
    /// Session-level dedup闸: failover HUD (T3) and stall HUD (T4) each fire ≤1 / session.
    private var didNoticeFailoverThisSession = false
    private var didNoticeTranscriptionStallThisSession = false
    /// Round-3 device-switch HUD dedup: a `.configChange` engine rebuild stamps the neutral
    /// "已切换到 <设备名> · 录音继续" HUD at most once per switch event. Re-armed on the next successful
    /// transcription (audio is flowing again) so a later, genuinely separate switch can notify again —
    /// mirrors the T4 stall re-arm semantics, NOT the strict ≤1/session failover semantics.
    private var didNoticeDeviceSwitchThisEvent = false
    /// Round-3 device-missing HUD dedup: "未检测到麦克风" fires ≤1 / missing-device event even though the
    /// rebuild may retry repeatedly while the device stays gone. Re-armed on the next success.
    private var didNoticeDeviceMissingThisEvent = false

    var isAIPolishEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: DefaultsKeys.aiRefineEnabled) }
        set {
            guard !isSessionConfigurationLocked else { return }
            UserDefaults.standard.set(newValue, forKey: DefaultsKeys.aiRefineEnabled)
            onStateChanged?()
        }
    }

    #if DEBUG
    /// Tests: per-instance preference overrides, so parallel suites never race on shared UserDefaults.
    var debugAutoSendOverride: Bool?
    var debugTranscriptionModeOverride: TranscriptionMode?
    #endif

    var isAutoSendAfterStopEnabled: Bool {
        get {
            #if DEBUG
            if let debugAutoSendOverride { return debugAutoSendOverride }
            #endif
            return UserDefaults.standard.bool(forKey: DefaultsKeys.autoSendAfterStopEnabled)
        }
        set {
            guard !isSessionConfigurationLocked else { return }
            UserDefaults.standard.set(newValue, forKey: DefaultsKeys.autoSendAfterStopEnabled)
            onStateChanged?()
        }
    }

    /// 恢复旧行为开关：会话结束后把本次全文写入系统剪贴板（不还原），供用户 ⌘V 粘贴。
    /// 默认 ON（首次未设置 key → true，与 `isRecordingCueEnabled` 默认处理同构但取反默认值）。
    var copyFullSessionToClipboardOnStop: Bool {
        get {
            if UserDefaults.standard.object(forKey: DefaultsKeys.copyFullSessionToClipboardOnStop) == nil {
                return true   // 默认 ON（恢复旧 feature）
            }
            return UserDefaults.standard.bool(forKey: DefaultsKeys.copyFullSessionToClipboardOnStop)
        }
        set {
            guard !isSessionConfigurationLocked else { return }
            UserDefaults.standard.set(newValue, forKey: DefaultsKeys.copyFullSessionToClipboardOnStop)
            onStateChanged?()
        }
    }

    /// 落字前本地删除语气词（呃/嗯/单独出现的额）并合并口吃叠字。默认 ON（key 缺省 → true）。
    /// 录音中锁定（与同组开关一致）；会话内只读 `startListening` 时的快照。
    var removeDisfluenciesEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: DefaultsKeys.removeDisfluencies) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: DefaultsKeys.removeDisfluencies)
        }
        set {
            guard !isSessionConfigurationLocked else { return }
            UserDefaults.standard.set(newValue, forKey: DefaultsKeys.removeDisfluencies)
            onStateChanged?()
        }
    }

    /// Menu tooltip for 「去除语气词和口吃」. Must match `DisfluencyFilter`'s rules (嗯 always removed,
    /// 额 only when standalone, 啊/吧/呢 kept).
    static let disfluencyFilterMenuHelp = """
        落字前删除语气词「呃」「嗯」和单独出现的「额」，并合并「设设计」这类口吃叠字；整句只有语气词时不落字。
        谢谢、看看等叠词和「啊、吧、呢」保持原样，英文和数字不受影响。
        开启 AI 润色时先清理再润色。作用于语音输入，不影响会议录音。
        """

    /// Effective filter switch for the current session (snapshot, falling back to the preference).
    /// The fallback only applies outside a session (after `resetCurrentSessionState`, where the
    /// protected terms are already cleared); late calls from a finished session are stopped earlier by
    /// the pipeline / session token fences, so "filter ON without protected terms" is unreachable there.
    private var effectiveRemoveDisfluencies: Bool {
        sessionRemoveDisfluencies ?? removeDisfluenciesEnabled
    }

    /// Pure: hotword library entries (newline-separated `HotwordStore.flatten` output) that contain a
    /// disfluency trigger and therefore need protection. Single-character entries (a lone 「嗯」) are
    /// skipped — they would protect every filler. nil / no such entries → [].
    nonisolated static func disfluencyProtectedTerms(from hotwordEntries: String?) -> [String] {
        guard let hotwordEntries, !hotwordEntries.isEmpty else { return [] }
        return hotwordEntries
            .components(separatedBy: "\n")
            .filter { $0.count >= 2 && DisfluencyFilter.containsTrigger($0) }
    }

    /// Pure: apply the disfluency filter when enabled; OFF returns the input unchanged (baseline).
    nonisolated static func applyDisfluencyFilter(
        _ text: String,
        enabled: Bool,
        protectedTerms: DisfluencyFilter.ProtectedTerms
    ) -> String {
        enabled ? DisfluencyFilter.clean(text, protectedTerms: protectedTerms) : text
    }

    /// Pure (Layer A): what to do with one raw re-transcription. The single place that judges
    /// emptiness / hallucination (on the RAW text) and then filters, so `dispatchLayerA` does not
    /// duplicate the checks and can still tell "ASR empty" (baseline: ignore) from "all fillers"
    /// (we heard speech).
    nonisolated static func hybridProvisionalDecision(
        raw: String,
        filterEnabled: Bool,
        protectedTerms: DisfluencyFilter.ProtectedTerms
    ) -> HybridProvisionalDecision {
        guard !raw.isEmpty, !looksLikeHallucination(raw) else { return .skipASREmpty }
        let preview = applyDisfluencyFilter(raw, enabled: filterEnabled, protectedTerms: protectedTerms)
        return preview.isEmpty ? .skipFiltered : .update(preview)
    }

    /// Pure (Layer A): the provisional preview for one raw hypothesis, or nil when the provisional
    /// region must NOT be updated (ASR empty / hallucination / everything filtered away).
    nonisolated static func hybridProvisionalText(
        raw: String,
        filterEnabled: Bool,
        protectedTerms: DisfluencyFilter.ProtectedTerms
    ) -> String? {
        guard case .update(let preview) = hybridProvisionalDecision(
            raw: raw, filterEnabled: filterEnabled, protectedTerms: protectedTerms
        ) else { return nil }
        return preview
    }

    /// Pure (Layer B): what to do with one final hybrid ASR result. Same filter call as Layer A, so an
    /// unchanged hypothesis commits with a zero diff.
    nonisolated static func hybridCommitDecision(
        raw: String,
        filterEnabled: Bool,
        protectedTerms: DisfluencyFilter.ProtectedTerms
    ) -> HybridCommitDecision {
        guard !raw.isEmpty, !looksLikeHallucination(raw) else { return .acceptProvisionalASREmpty }
        let committed = applyDisfluencyFilter(raw, enabled: filterEnabled, protectedTerms: protectedTerms)
        return committed.isEmpty ? .acceptProvisionalFiltered : .commit(committed)
    }

    /// Pure (Layer B, filler-only final): a non-empty provisional stays on screen as the committed text
    /// and gets the normal commit feedback (green pulse + 已定稿 count); an empty one stays silent.
    nonisolated static func hybridFilteredAcceptFeedback(acceptedProvisional: String) -> HybridFilteredAcceptFeedback {
        acceptedProvisional.isEmpty ? .silent : .committed
    }

    var isRecordingCueEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: DefaultsKeys.recordingCueEnabled) == nil {
                return false
            }
            return UserDefaults.standard.bool(forKey: DefaultsKeys.recordingCueEnabled)
        }
        set {
            guard !isSessionConfigurationLocked else { return }
            UserDefaults.standard.set(newValue, forKey: DefaultsKeys.recordingCueEnabled)
            if newValue {
                refreshRecordingCueAvailabilityStatusIfNeeded()
            }
            onStateChanged?()
        }
    }

    var aiPolishTemplate: String? {
        RefineTemplateConfig.effectiveTemplate()
    }

    var isRealtimeMode: Bool {
        get {
            let raw = UserDefaults.standard.string(forKey: DefaultsKeys.transcriptionMode) ?? "standard"
            return raw == TranscriptionMode.realtime.rawValue
        }
        set {
            guard !isSessionConfigurationLocked else { return }
            let mode: TranscriptionMode = newValue ? .realtime : .standard
            UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKeys.transcriptionMode)
            onStateChanged?()
        }
    }

    var transcriptionMode: TranscriptionMode {
        #if DEBUG
        if let debugTranscriptionModeOverride { return debugTranscriptionModeOverride }
        #endif
        let raw = UserDefaults.standard.string(forKey: DefaultsKeys.transcriptionMode) ?? "standard"
        return TranscriptionMode(rawValue: raw) ?? .standard
    }

    /// R2: explicit mode setter for the three-state transcription-mode submenu (standard / realtime /
    /// hybrid). Persists to the same UserDefaults key `isRealtimeMode` reads/writes.
    func setTranscriptionMode(_ mode: TranscriptionMode) {
        guard !isSessionConfigurationLocked else { return }
        guard mode != transcriptionMode else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKeys.transcriptionMode)
        onStateChanged?()
    }

    /// The most recent Silero session fell back to energy segmentation (model unavailable, too slow, or a
    /// stuck VAD queue). Reset when the next session starts; the menu shows it on the 切段方式 row so a user
    /// evaluating Silero knows that session was not actually segmented by Silero.
    private(set) var sessionSegmentationFellBack = false

    /// Main-thread consumer of `AudioRecorder.onSegmentationFallback`.
    private func noteSegmentationFallback(reason: String) {
        guard !sessionSegmentationFellBack else { return }
        sessionSegmentationFellBack = true
        print("[AppState] Segmentation fell back to energy for this session: \(reason)")
        onStateChanged?()
    }

    /// Persisted segmentation settings (Silero VAD by default). Sessions read these once in
    /// `startListening` and keep the snapshot until stop.
    var segmentationSettings: DictationSegmentationSettings {
        DictationSegmentationSettings.load()
    }

    var segmentationEngine: DictationSegmentationEngine { segmentationSettings.engine }

    var vadSilenceSeconds: TimeInterval { segmentationSettings.vadSilenceSeconds }

    func setSegmentationEngine(_ engine: DictationSegmentationEngine) {
        guard !isSessionConfigurationLocked else { return }
        guard engine != segmentationEngine else { return }
        UserDefaults.standard.set(engine.rawValue, forKey: DefaultsKeys.segmentationEngine)
        if engine == .silero {
            DictationSileroVAD.prewarm()
        }
        onStateChanged?()
    }

    func setVADSilenceSeconds(_ seconds: TimeInterval) {
        guard !isSessionConfigurationLocked else { return }
        let normalized = DictationSegmentationSettings.normalizedSilence(seconds)
        guard abs(normalized - seconds) < 0.001, abs(normalized - vadSilenceSeconds) >= 0.001 else { return }
        UserDefaults.standard.set(normalized, forKey: DefaultsKeys.vadSilenceSeconds)
        onStateChanged?()
    }

    private var realtimeSegmentCount: Int = 0
    private var realtimeErrorCount: Int = 0

    // R2 hybrid orchestration (all @MainActor — no lock). Live only during a hybrid session.
    private var provisionalController: ProvisionalTextController?
    private var layerATask: Task<Void, Never>?            // in-flight Layer A (drained, NEVER cancelled mid-flight)
    private var layerBTask: Task<Void, Never>?            // in-flight Layer B (serial, never preempted by A)
    private var layerAInFlight = false                    // in-flight suppression: don't stack a 2nd Layer A
    private var lastLayerASnapshotBytes = 0               // skip Layer A when no new audio accumulated
    private var hybridGeneration: UInt64 = 0              // staleness authority (Layer A): bumped on commit / reset
    private var hybridCommitEpoch: UInt64 = 0             // per-commit (Layer B / utterance) id: bumped at each
                                                          // dispatchLayerB / stop drain. A late B's success/fail
                                                          // handler only touches the provisional region when its
                                                          // captured epoch still equals this — otherwise the next
                                                          // utterance already owns the provisional and the stale B
                                                          // must NOT commit/acceptAsIs onto it (cross-utterance race).
    private var hybridCommittedSegmentCount: Int = 0      // committed (Layer B) segments — UI "已定稿 N 段"
    private var hybridFailedSegmentCount: Int = 0         // Layer B commits that failed/empty
    private var hybridInProvisionalPhase = false          // indicator phase latch (this utterance has output)
    // R3 (H1): the user manually edited the cursor at least once this session → latch commit-only for the
    // rest of the session (irreversible; users who touch once tend to keep touching). Gates Layer A off.
    private var userInterventionLatched = false
    // R3 (H2): the current frontmost app injects unreliably (Electron) → commit-only degrade. Reversible:
    // re-evaluated on every frontmost-app change. When true, Layer A is suppressed (only Layer B appends).
    private var hybridCommitOnlyDegrade = false
    // R3 (H2 UI): bundle ids already shown the one-time Electron-downgrade HUD this session (dedup闸).
    private var downgradeNoticedBundleIds: Set<String> = []
    private static let hybridLayerATimeout: Double = 2.5
    private static let hybridLayerAASRTimeout: TimeInterval = 2.0
    private static let hybridLayerBTimeout: Double = 12.0
    private static let hybridLayerBASRTimeout: TimeInterval = 10.0

    var isPolishing = false
    private var currentPolishTask: Task<Void, Never>?
    private struct StreamingInsertionProgress {
        let pipelineToken: DictationWorkToken
        let historyID: UUID
        let historyTimestamp: Date
        let originalTranscription: String
        var actualText: String
    }
    private var streamingInsertionProgress: StreamingInsertionProgress?
    private var didInsertTextDuringCurrentSession = false
    private var didAutoSendCurrentSession = false
    private var indicatorDisplayMode: IndicatorDisplayMode = .hidden

    // MARK: - P1 bottom capsule / 「录音指示」

    private let capsulePresenter: DictationCapsulePresenting
    /// Caret-dot proxy: every `recordingIndicator` call goes through it, so 「仅底部胶囊」 silences the dot
    /// in one place while `indicatorDisplayMode` keeps being maintained (a meeting starting mid-session
    /// can re-show the dot from that state).
    private let caretDotFilter: CaretDotIndicatorFilter
    /// Last value pushed through `setParksWhenCaretLost` (refreshSessionChrome runs on every state change).
    private var lastParksWhenCaretLost: Bool?
    /// 「录音指示」 in effect. Reloaded at `startListening` and changed only while idle (D3: locked during
    /// a session), so it doubles as the per-session snapshot.
    private(set) var dictationIndicatorStyle: DictationIndicatorStyle
    /// Source of the persisted style (UserDefaults by default; tests inject a fixed value so parallel
    /// suites never race on the shared defaults domain).
    private let indicatorStyleProvider: () -> DictationIndicatorStyle
    private var sessionCapsuleModeLabel: CapsuleModeLabel = .raw
    /// Startup took longer than the 0.25 s feedback deadline (capsule switches to 「准备麦克风…」).
    private var startupFeedbackSlow = false
    private var isCancellingStartup = false
    private var capsuleSlotNotice: CapsuleSlotNotice?
    private var capsuleSlotNoticeAt: TimeInterval = 0
    /// Terminal result of the last session (shown by the capsule for its dwell time). NOT cleared by
    /// `resetCurrentSessionState`; cleared at the next `startListening` / cleanup / force reset.
    private(set) var lastSessionOutcome: DictationSessionOutcome?
    private var lastSessionOutcomeAt: TimeInterval = 0

    // MARK: - P2 Esc cancel / P3 insertion safety

    private let escapeInterceptor: EscapeKeyIntercepting
    private let insertionTargetProvider: InsertionTargetProviding
    private let fallbackCard: InsertFallbackCardPresenting
    private let historyStore: TranscriptionHistoryWriting
    /// Esc cancel is available for this session (decided at `startListening`: not while a meeting
    /// records). Not cleared by `resetCurrentSessionState` (that runs inside startup).
    private var sessionEscAllowed = false
    /// The Esc tap could not be created this session (no permission) — not retried on every state
    /// change. A tap removed because a meeting started is not a failure and is re-installed (C8).
    private var escTapInstallFailed = false
    /// Cancel requested for the current session: producers are fenced, the stop flow skips the tail,
    /// auto-send and the session clipboard (D4, D11).
    private(set) var sessionCancelRequested = false
    /// `.chord` cancel: no terminal, no announcement (D9).
    private var sessionCancelSilent = false
    /// The commit tail reached `finalizeSessionClipboard`; cancelling is meaningless after this.
    private var sessionTerminalReached = false
    /// Session clipboard buffer (D5): inserted text AND withheld text, in the order they happened.
    /// `finalizeSessionClipboard` writes this; `sessionInsertedText` keeps its exact old meaning.
    private(set) var sessionClipboardText: String = ""
    /// Segments (or segment remainders) that went to the fallback card this session.
    private(set) var withheldSegmentCount = 0
    /// pid of the app that received the last successful insertion (auto-send guard, D12).
    private var lastInsertedTargetPID: pid_t?
    /// D6: hybrid commit epochs abandoned by an app switch while the provisional was empty, mapped to
    /// the app switched to. A Layer B of such an epoch sends its final text to the card instead of
    /// being discarded.
    private var hybridWithheldEpochs: [UInt64: InsertionTarget?] = [:]
    /// C1 / C4: producer fence of the current session. The cancel fence invalidates it synchronously;
    /// every insertion transaction of the session (paste, retry, auto-send ↵) re-checks it at queue
    /// admission, so work that was still waiting when Esc arrived can never land.
    private var sessionProducerFence: DictationSessionToken?
    /// C2 / C5: pid of the app the current hybrid provisional region was typed into (set when Layer A
    /// opens a new region). Promoting the region records it as the last insertion target.
    private var provisionalTargetPID: pid_t?
    /// C2: while the stop flow runs (`isRecording == false`) an app switch or a user keystroke means
    /// the provisional region may no longer be under the caret — a later Esc must not backspace it.
    private var provisionalOwnershipLost = false
    /// G-3: the Secure Input diagnostic was logged this session.
    private var didLogSecureInputThisSession = false
    /// Round 2: bumped by every `startListening`; an Esc handler only acts on the session that armed it.
    private(set) var dictationSessionSerial: UInt64 = 0
    /// Session whose handler the installed Esc tap carries.
    private var escTapArmedSession: UInt64 = 0
    #if DEBUG
    private(set) var debugLastCancelDiscardedCount = 0
    private(set) var debugRefusedRetractionCount = 0
    #endif

    private var externalStateChanged: (() -> Void)?
    /// Every existing `onStateChanged?()` call also refreshes the session chrome (capsule + dot gate),
    /// so the capsule follows all ~100 state transitions without touching each call site.
    var onStateChanged: (() -> Void)? {
        get {
            { [weak self] in
                self?.refreshSessionChrome()
                self?.externalStateChanged?()
            }
        }
        set { externalStateChanged = newValue }
    }

    let asrServiceManager = ASRServiceManager()
    let localASRServiceManager = LocalASRServiceManager()

    private var hotkeyManager = HotkeyManager.shared

    /// Serial generation barrier for text insertion and hybrid correction keystrokes.
    private let insertionExecutor: DictationInsertionExecutor
    private let insertionActions: DictationInsertionActions
    private var sessionInsertionGeneration: UInt64 = 0

    init(
        audioRecorder: ContinuousAudioRecording = AudioRecorder.shared,
        cuePlayer: RecordingCuePlaying = SystemRecordingCuePlayer.shared,
        recordingIndicator: RecordingIndicatorControlling = RecordingIndicatorWindow.shared,
        llmConfiguredProvider: @escaping () -> Bool = { LLMService.shared.isConfigured },
        audioStartupRecoveryController: AudioStartupRecoveryControlling? = nil,
        meetingRecordingProvider: @escaping () -> Bool = { MeetingRecorder.shared.hasActiveMeetingLifecycle },
        audioFeedbackPresenter: AudioSessionFeedbackPresenting? = nil,
        feedbackScheduler: AudioDeadlineScheduling = DispatchAudioDeadlineScheduler(),
        audioTranscriber: @escaping DictationAudioTranscriber = { audioData, timeout, context in
            try await ASRService.transcribe(
                audioData: audioData,
                timeout: timeout,
                context: context
            )
        },
        polishStreamer: @escaping DictationPolishStreamer = { text, customPrompt, onToken in
            try await LLMService.shared.refineTextStream(
                text,
                customPrompt: customPrompt,
                onToken: onToken
            )
        },
        asrHealthChecker: @escaping DictationASRHealthChecker = { baseURL in
            (try? await ASRService.checkHealth(baseURL: baseURL)) != nil
        },
        insertionExecutor: DictationInsertionExecutor = DictationInsertionExecutor(),
        insertionActions: DictationInsertionActions = .live,
        capsulePresenter: DictationCapsulePresenting? = nil,
        indicatorStyleProvider: @escaping () -> DictationIndicatorStyle = { DictationIndicatorStyle.load() },
        escapeInterceptor: EscapeKeyIntercepting? = nil,
        insertionTargetProvider: InsertionTargetProviding? = nil,
        fallbackCard: InsertFallbackCardPresenting? = nil,
        historyStore: TranscriptionHistoryWriting? = nil
    ) {
        self.historyStore = historyStore ?? TranscriptionHistory.shared
        self.escapeInterceptor = escapeInterceptor ?? EscapeKeyInterceptor.shared
        // Tests that don't inject a provider keep the pre-P3 behaviour (no target, no Secure Input), so
        // the machine's real frontmost app / password fields never leak into unrelated suites.
        self.insertionTargetProvider = insertionTargetProvider
            ?? (RuntimeEnvironment.isRunningTests ? InertInsertionTargetProvider() : FrontmostAppTracker.shared)
        self.fallbackCard = fallbackCard ?? InsertFallbackCardController.shared
        self.indicatorStyleProvider = indicatorStyleProvider
        self.dictationIndicatorStyle = indicatorStyleProvider()
        self.audioRecorder = audioRecorder
        self.cuePlayer = cuePlayer
        let dotFilter = CaretDotIndicatorFilter(base: recordingIndicator)
        self.caretDotFilter = dotFilter
        self.recordingIndicator = dotFilter
        self.capsulePresenter = capsulePresenter ?? DictationCapsuleController.shared
        self.llmConfiguredProvider = llmConfiguredProvider
        self.audioStartupRecoveryController = audioStartupRecoveryController
            ?? AudioStartupRecoveryController.shared
        self.meetingRecordingProvider = meetingRecordingProvider
        self.audioFeedbackPresenter = audioFeedbackPresenter
            ?? SystemAudioSessionFeedbackPresenter.shared
        self.feedbackScheduler = feedbackScheduler
        self.audioTranscriber = audioTranscriber
        self.polishStreamer = polishStreamer
        self.asrHealthChecker = asrHealthChecker
        self.insertionExecutor = insertionExecutor
        self.insertionActions = insertionActions
        dotFilter.isEnabled = dictationIndicatorStyle.showsCaretDot
        self.capsulePresenter.refreshHandler = { [weak self] in
            self?.refreshSessionChrome()
        }
    }

    // MARK: - P1: session chrome (capsule + caret-dot gate)

    /// Capsule is shown for the current / last session: style includes it and no meeting is recording.
    var isCapsuleActiveForCurrentSession: Bool {
        dictationIndicatorStyle.showsCapsule && !meetingRecordingProvider()
    }

    /// 「录音指示」 setter (menu). Locked during a session like the other session settings (D3).
    func setDictationIndicatorStyle(_ style: DictationIndicatorStyle) {
        guard !isSessionConfigurationLocked else { return }
        guard style != dictationIndicatorStyle else { return }
        UserDefaults.standard.set(style.rawValue, forKey: DefaultsKeys.dictationIndicatorStyle)
        dictationIndicatorStyle = style
        onStateChanged?()
    }

    /// Snapshot of everything the capsule derives from (pure inputs → `DictationCapsuleState.derive`).
    var capsuleInputs: DictationCapsuleInputs {
        let snapshot = ledger.snapshot
        return DictationCapsuleInputs(
            style: dictationIndicatorStyle,
            meetingActive: meetingRecordingProvider(),
            isStarting: isStarting,
            startupSlow: startupFeedbackSlow,
            isCancellingStartup: isCancellingStartup,
            isRecording: isRecording,
            isRecoveringAudio: isRecoveringAudio,
            isStopInFlight: isStopInFlight,
            isProcessing: isProcessing,
            isPolishing: isPolishing,
            hasInFlightSegments: snapshot.inFlight + snapshot.retrying > 0,
            isHybrid: provisionalController != nil,
            hybridProvisionalActive: hybridInProvisionalPhase,
            isHoldToTalkLocked: hotkeyPreset.isHoldToTalk && hotkeyManager.isHoldToTalkLocked,
            modeLabel: sessionCapsuleModeLabel,
            onFallbackEndpoint: failover.onFallback,
            recordingStartedAt: recordingSessionStartedAt,
            slot: capsuleSlotNotice,
            slotAt: capsuleSlotNoticeAt,
            outcome: lastSessionOutcome,
            outcomeAt: lastSessionOutcomeAt,
            now: ProcessInfo.processInfo.systemUptime,
            cancelRequested: sessionCancelRequested,
            cancelSilent: sessionCancelSilent
        )
    }

    var capsuleState: DictationCapsuleState {
        DictationCapsuleState.derive(capsuleInputs)
    }

    /// Single idempotent refresh point for the capsule and the caret-dot gate (design_tech §2.2).
    /// Phase 2 adds Esc-tap install / removal here.
    func refreshSessionChrome() {
        let meetingActive = meetingRecordingProvider()
        syncEscapeTap(meetingActive: meetingActive)
        capsulePresenter.setHUDAnchoredAboveCapsule(dictationIndicatorStyle.showsCapsule && !meetingActive)
        // A meeting recording forces the caret dot on (the capsule is hidden then, so the session would
        // otherwise have no indicator at all).
        syncCaretDotGate(enabled: dictationIndicatorStyle.showsCaretDot || meetingActive)
        // No capsule → a lost caret parks the dot at the bottom instead of hiding it (UI §4).
        let parks = !isCapsuleActiveForCurrentSession
        if parks != lastParksWhenCaretLost {
            lastParksWhenCaretLost = parks
            caretDotFilter.setParksWhenCaretLost(parks)
        }
        let state = capsuleState
        capsulePresenter.render(state)
        if case .hidden = state, lastSessionOutcome != nil, !isStarting, !isRecording, !isStopInFlight {
            lastSessionOutcome = nil
        }
    }

    /// D10: armed ⇔ (starting ‖ recording ‖ stop in flight) && Esc allowed this session && no meeting.
    /// Idempotent; every `onStateChanged` lands here, so every exit path to idle uninstalls the tap.
    private func syncEscapeTap(meetingActive: Bool) {
        let active = isStarting || isRecording || isStopInFlight
        let shouldArm = active && sessionEscAllowed && !meetingActive
        if shouldArm {
            // C7: a tap whose uninstall is still deferred (old session's swallowed Esc) is taken over by
            // re-installing, which cancels the pending teardown. C8: only a failed install (no
            // permission) is not retried; a tap removed while a meeting recorded is re-installed.
            let needsInstall = !escapeInterceptor.isInstalled || escapeInterceptor.isUninstallPending
                || escTapArmedSession != dictationSessionSerial   // a handler of an earlier session
            if needsInstall && !escTapInstallFailed {
                escapeInterceptor.onTornDown = { [weak self] in
                    guard let self else { return }
                    self.hotkeyManager.isEscapeInterceptActive = self.escapeInterceptor.isInstalled
                }
                // Round 2: the handler is bound to the session that armed it. The tap thread dispatches it
                // asynchronously; if that session ended and a new one started meanwhile, it does nothing.
                let armedSession = dictationSessionSerial
                let installed = escapeInterceptor.install(
                    context: { [weak self] in
                        self?.escCancelContext ?? EscCancelContext(isCancellable: false)
                    },
                    onCancel: { [weak self] in
                        self?.handleEscapeCancel(armedSession: armedSession)
                    }
                )
                if installed {
                    escTapArmedSession = armedSession
                } else {
                    escTapInstallFailed = true
                }
            } else if escapeInterceptor.isInstalled {
                escapeInterceptor.refreshContext()
            }
        } else if escapeInterceptor.isInstalled {
            escapeInterceptor.uninstall()
        }
        hotkeyManager.isEscapeInterceptActive = escapeInterceptor.isInstalled
    }

    /// Final entry of an Esc swallowed by the tap (main thread). Only the session that armed the tap may
    /// be cancelled — checked here and again after the hop into the cancel path.
    func handleEscapeCancel(armedSession: UInt64) {
        guard armedSession == dictationSessionSerial else {
            print("[EscTap] Late Esc for an earlier session ignored")
            return
        }
        // Q1: synchronously, before a right-⌥ release queued behind this Esc can be read as
        // 「松开 = 停止」 (idempotent with the call in cancelListening).
        withMainThreadHotkeyManager { hotkeyManager.noteHoldToTalkEscapeCancelled() }
        Task { @MainActor [weak self] in
            guard let self, armedSession == self.dictationSessionSerial else { return }
            await self.handleHotkeyAction(.cancelListening(.escape))
        }
    }

    /// `isCancellable` of design_interaction §2.2.
    var isEscCancellable: Bool {
        isStarting || isRecording || (isStopInFlight && !sessionTerminalReached && currentSessionToken != nil)
    }

    var escCancelContext: EscCancelContext {
        EscCancelContext(
            isCancellable: isEscCancellable,
            meetingActive: meetingRecordingProvider(),
            holdOptionDeviceMask: hotkeyPreset.isHoldToTalk
                ? HoldToTalkRecognizer.deviceRightOption
                : hotkeyManager.longOptionMask(for: sessionLongOptionPressID),
            isOwnUIActive: (NSApp?.isActive ?? false) || StatusMenuTracking.isOpen
        )
    }

    private func syncCaretDotGate(enabled: Bool) {
        guard enabled != caretDotFilter.isEnabled else { return }
        caretDotFilter.isEnabled = enabled
        let base = caretDotFilter.base
        guard enabled else {
            base.hide()
            return
        }
        switch indicatorDisplayMode {
        case .hidden: break
        case .recording:
            base.showRecording()
            if hybridInProvisionalPhase { base.enterProvisionalPhase() }
        case .recovering: base.showRecovering()
        case .processing: base.showProcessing()
        }
    }

    private func setCapsuleSlotNotice(_ notice: CapsuleSlotNotice) {
        guard isRecording else { return }   // after stop, results count toward the terminal instead
        capsuleSlotNotice = notice
        capsuleSlotNoticeAt = ProcessInfo.processInfo.systemUptime
    }

    private func setSessionOutcome(_ outcome: DictationSessionOutcome?) {
        lastSessionOutcome = outcome
        lastSessionOutcomeAt = ProcessInfo.processInfo.systemUptime
    }

    /// Terminal outcome of a committed stop (design_interaction §1.4); computed before the session reset.
    private func recordCommittedStopOutcome() {
        let inserted = sessionInsertedText.trimmingCharacters(in: .whitespacesAndNewlines).count
        let clipboardChars = sessionClipboardText.trimmingCharacters(in: .whitespacesAndNewlines).count
        let snapshot = ledger.snapshot
        setSessionOutcome(DictationSessionOutcome.select(
            cancelled: false,
            keptChars: 0,
            insertedChars: inserted,
            copied: copyFullSessionToClipboardOnStop && clipboardChars > 0,
            sent: didAutoSendCurrentSession,
            withheldSegments: withheldSegmentCount,
            terminalFailedSegments: snapshot.failed + snapshot.retrying + hybridFailedSegmentCount
        ))
    }

    var isSessionConfigurationLocked: Bool {
        isStarting || isRecording || isStopInFlight || isAudioUnavailable || isRelaunchPending
    }

    var sessionConfigurationLockReason: String? {
        guard isSessionConfigurationLocked else { return nil }
        if isRelaunchPending { return "等待 Voice2Text 重新启动" }
        if isAudioUnavailable { return "等待音频系统完成清理" }
        if isStarting { return "麦克风启动中" }
        if isStopInFlight { return "本次听写正在结束" }
        return "录音中不可切换"
    }

    private func nextLifecycleID() -> UInt64 {
        nextLifecycleOperationID &+= 1
        return nextLifecycleOperationID
    }

    private func ownsStart(_ operationID: UInt64, generation: UInt64) -> Bool {
        activeStartOperationID == operationID
            && audioStartGeneration == generation
            && isStarting
    }

    private func ownsStop(_ operationID: UInt64, sessionToken: DictationSessionToken) -> Bool {
        activeStopOperationID == operationID
            && currentSessionToken === sessionToken
            && sessionToken.isValid
    }

    private func ownsSession(_ sessionToken: DictationSessionToken?) -> Bool {
        guard let sessionToken else { return false }
        return currentSessionToken === sessionToken && sessionToken.isValid
    }

    private func beginSegmentPipeline(sessionToken: DictationSessionToken) -> DictationWorkToken {
        finalizeStreamingInsertionProgress()
        currentPipelineToken?.invalidate()
        let token = DictationWorkToken(id: nextLifecycleID(), sessionToken: sessionToken)
        currentPipelineToken = token
        return token
    }

    private func ownsPipeline(_ token: DictationWorkToken?) -> Bool {
        guard let token else { return false }
        return currentPipelineToken === token && token.isValid && ownsSession(token.sessionToken)
    }

    private func invalidateCurrentPipeline() {
        finalizeStreamingInsertionProgress()
        currentPipelineToken?.invalidate()
        currentPipelineToken = nil
    }

    private func markHALUnavailable(status: String) {
        isAudioUnavailable = true
        statusText = status
        halAvailabilityTask?.cancel()
        halAvailabilityTask = Task { @MainActor [weak self, audioRecorder] in
            await audioRecorder.waitUntilHALAvailable()
            guard let self, !Task.isCancelled else { return }
            self.isAudioUnavailable = false
            if !self.isStarting, !self.isRecording, !self.isStopInFlight, !self.isRelaunchPending {
                if self.lastAudioStartFeedback == nil {
                    self.statusText = "待命"
                }
                self.onStateChanged?()
            }
        }
    }

    func consumeAudioStartupRelaunchRecoveryIfNeeded() {
        guard UserDefaults.standard.bool(forKey: DefaultsKeys.audioStartupRelaunchRecovery) else { return }
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.audioStartupRelaunchRecovery)
        let spec = AudioSessionFeedbackSpec(
            symbolName: "arrow.clockwise.circle",
            title: "Voice2Text 已重新启动",
            detail: "上次麦克风启动无响应",
            statusText: "因音频系统未响应，Voice2Text 已重新启动",
            tooltipText: "Voice2Text 已从麦克风启动超时中恢复",
            inputMenuLine: nil,
            accessibilityAnnouncement: "因音频系统未响应，Voice2Text 已重新启动"
        )
        lastAudioStartFeedback = spec
        statusText = spec.statusText
        audioFeedbackPresenter.show(spec, kind: .transient)
        audioFeedbackPresenter.announce(spec.accessibilityAnnouncement, priority: .high)
        onStateChanged?()
    }

    var menuBarIcon: String {
        if isRecording && isRecoveringAudio {
            return "mic.badge.xmark"
        } else if isRecording {
            return "mic.badge.plus"  // Recording takes highest priority
        } else if isPolishing {
            return "sparkles"        // AI polish shown only when not recording
        } else if isProcessing {
            return "ellipsis.message"
        } else {
            return "mic"
        }
    }

    var menuBarBadgeText: String {
        if isStarting { return " …" }
        if isRecording && isRecoveringAudio { return " …" }
        var badge = ""
        if isRecording && transcriptionMode == .realtime {
            badge += " RT"
        }
        if isRecording && transcriptionMode == .hybrid {
            badge += " HY"
        }
        if didDowngradeRequestedAIToRaw {
            badge += " RAW"
        }
        return badge
    }

    var menuBarTooltipText: String {
        if let lastAudioStartFeedback, !isStarting, !isRecording {
            return lastAudioStartFeedback.tooltipText
        }
        if isStarting {
            return "正在准备麦克风…\n首选输入：\(PreferredInputDeviceResolver.discoveryName)"
        }
        if isRecording && isRecoveringAudio {
            let input = activeInputDevice.map { "\n上次输入：\($0.name)" } ?? ""
            return "Voice2Text\n录音中断，正在尝试恢复\(input)"
        }
        var tooltip = "Voice2Text"
        if didDowngradeRequestedAIToRaw {
            tooltip = "AI 润色不可用，本次使用原文转写"
        }
        if isRecording && transcriptionMode == .realtime {
            tooltip += "\n实时模式：已转写 \(realtimeSegmentCount) 段"
            if realtimeErrorCount > 0 {
                tooltip += "，\(realtimeErrorCount) 段失败"
            }
        }
        if isRecording && transcriptionMode == .hybrid {
            tooltip += "\n混合近实时模式：已定稿 \(hybridCommittedSegmentCount) 段"
            if hybridFailedSegmentCount > 0 {
                tooltip += "，\(hybridFailedSegmentCount) 段失败"
            }
        }
        if let error = lastSegmentError {
            tooltip += "\n上一段出错：\(error)"
        }
        if isRecording, let activeInputDevice {
            tooltip += "\n输入：\(activeInputDevice.name)"
        }
        return tooltip
    }

    var menuBarAccessibilityDescription: String {
        if let lastAudioStartFeedback, !isStarting, !isRecording {
            return "Voice2Text，\(lastAudioStartFeedback.accessibilityAnnouncement)"
        }
        if isStarting {
            return "Voice2Text，正在准备麦克风，首选输入 \(PreferredInputDeviceResolver.discoveryName)"
        }
        if isRecording && isRecoveringAudio {
            if let activeInputDevice {
                return "Voice2Text，录音中断，正在尝试恢复，上次输入 \(activeInputDevice.name)"
            }
            return "Voice2Text，录音中断，正在尝试恢复"
        }
        if didDowngradeRequestedAIToRaw {
            return "Voice2Text，已改用原文转写"
        }
        if isRecording, let activeInputDevice {
            return "Voice2Text，正在听写，当前输入 \(activeInputDevice.name)"
        }
        return "Voice2Text"
    }

    var inputDeviceMenuLine: String? {
        if let lastAudioStartFeedback, !isStarting, !isRecording {
            return lastAudioStartFeedback.inputMenuLine
        }
        if isStarting {
            return "输入：正在选择（首选 \(PreferredInputDeviceResolver.discoveryName)）"
        }
        guard let activeInputDevice else { return nil }
        if isRecording && isRecoveringAudio {
            return "输入：\(activeInputDevice.name)（正在恢复）"
        }
        let suffix = activeInputDevice.selectionRole == .preferred ? "首选" : "系统默认"
        return "输入：\(activeInputDevice.name)（\(suffix)）"
    }

    /// R4: read-only menu diagnostic line, shown only when the session had self-heals, drops, or any
    /// transcription failure/retry. e.g. "⚙︎ 本次会话：自动恢复 1 次 · 已转写 18 段 · 失败 2（重试中 1）".
    /// Stays nil when everything was clean (success is already surfaced by the per-segment green pulse,
    /// so we don't炫耀 "已转写 N" in the common case — only light the row up when something went wrong).
    var sessionDiagnosticLine: String? {
        let snap = ledger.snapshot
        let hasLedgerTrouble = snap.failed > 0 || snap.retrying > 0
        guard recoveredCount > 0 || droppedSegmentCount > 0 || hasLedgerTrouble else { return nil }
        var parts: [String] = []
        if recoveredCount > 0 { parts.append("自动恢复 \(recoveredCount) 次") }
        if droppedSegmentCount > 0 { parts.append("跳过 \(droppedSegmentCount) 段过弱音频") }
        // Only show the transcription account when there's been a failure/retry; include "已转写 N 段" as
        // the denominator so "失败 2" reads as a ratio, not an isolated scare number.
        if hasLedgerTrouble {
            parts.append("已转写 \(ledger.transcribedSegmentCount) 段")
            if snap.failed > 0 { parts.append("失败 \(snap.failed)") }
            if snap.retrying > 0 { parts.append("重试中 \(snap.retrying)") }
        }
        return "⚙︎ 本次会话：" + parts.joined(separator: " · ")
    }

#if DEBUG
    var debugLedgerSnapshot: LedgerSnapshot { ledger.snapshot }
    var debugIsStopInFlight: Bool { isStopInFlight }
    var debugDidInsertTextDuringCurrentSession: Bool { didInsertTextDuringCurrentSession }

    var debugRetryPumpIsOccupied: Bool { retryPumpSlot.isOccupied }
    var debugFailoverProbeIsOccupied: Bool { failoverProbeSlot.isOccupied }

    func debugEnqueueRetryForTesting(_ audio: Data, target: InsertionTarget? = nil) {
        let segID = ledger.openSegment(route: ledgerRoute(for: .silenceSegment))
        ledger.markFailed(segID, reason: "controlled retry", retryable: true)
        retryQueue.append(RetryItem(
            segId: segID,
            route: ledgerRoute(for: .silenceSegment),
            audio: audio,
            source: .silenceSegment,
            bornGeneration: retryGeneration,
            createdAt: ProcessInfo.processInfo.systemUptime,
            attempt: 0,
            nextEarliestAt: 0,
            target: target
        ))
    }

    func debugPumpRetryQueueForTesting() {
        pumpRetryQueue()
    }

    func debugBeginFailoverProbeForTesting() {
        failover.failoverToFallback()
        lastPrimaryProbeAt = -.greatestFiniteMagnitude
        evaluateFailoverIfNeeded()
    }

    func debugSetRecordingWatchdogTimes(
        sessionStartedAt: TimeInterval,
        lastSpeechAt: TimeInterval
    ) {
        recordingSessionStartedAt = sessionStartedAt
        lastSpeechSegmentAt = lastSpeechAt
    }

    func debugEvaluateWrongMicWatchdog() {
        evaluateWrongMicWarningIfRecording()
    }

    func debugEvaluateTranscriptionStallWatchdog() {
        evaluateTranscriptionStallIfRecording()
    }

    /// T4 stall latch (true = already warned for the current failure event).
    var debugDidNoticeTranscriptionStall: Bool { didNoticeTranscriptionStallThisSession }

    /// Simulate "the T4 stall HUD was shown" without presenting the real HUD / failing over.
    func debugMarkTranscriptionStallNoticed() {
        didNoticeTranscriptionStallThisSession = true
    }

    var debugLastLayerASnapshotBytes: Int { lastLayerASnapshotBytes }
    var debugHybridGeneration: UInt64 { hybridGeneration }
    var debugHybridCommitEpoch: UInt64 { hybridCommitEpoch }

    /// Install a provisional controller + Layer A baseline as a hybrid session would have them mid-utterance.
    func debugInstallHybridProvisionalForTesting(_ controller: ProvisionalTextController, lastLayerASnapshotBytes bytes: Int) {
        provisionalController = controller
        lastLayerASnapshotBytes = bytes
    }

    /// Drive the recorder's `onUtteranceDiscarded` path for the current session and wait for its wind-down.
    func debugSimulateHybridUtteranceDiscarded() async {
        guard let sessionToken = currentSessionToken else { return }
        handleHybridUtteranceDiscarded(sessionToken: sessionToken)
        _ = await layerBTask?.value
    }

    /// Start a hybrid Layer B for the current session without waiting for it.
    func debugDispatchLayerBForTesting(_ wav: Data) {
        guard let sessionToken = currentSessionToken else { return }
        dispatchLayerB(wav, sessionToken: sessionToken)
    }

    /// Await the in-flight Layer B (if any).
    func debugAwaitLayerB() async {
        _ = await layerBTask?.value
    }

    /// Apply a Layer A hypothesis to the installed provisional controller as if its ASR just returned.
    func debugApplyLayerAHypothesisForTesting(_ text: String) {
        guard let sessionToken = currentSessionToken, let controller = provisionalController else { return }
        applyLayerAHypothesis(
            text,
            gen: hybridGeneration,
            sessionToken: sessionToken,
            controller: controller,
            disfluencyEnabled: false,
            disfluencyTerms: .none
        )
    }

    /// Set the app the installed provisional region was typed into.
    func debugSetProvisionalTargetPIDForTesting(_ pid: pid_t?) {
        provisionalTargetPID = pid
    }

    /// Run the R3 force reset of a stuck stop flow.
    func debugForceResetStopInFlight() async {
        await forceResetStopInFlight(reason: "test")
    }

    /// Drive the H1 user-intervention handler.
    func debugSimulateUserIntervention() {
        handleUserInterventionDuringHybrid()
    }

    /// Drive the H3 frontmost-app-change handler with a synthetic app.
    func debugSimulateFrontmostAppChange(bundleIdentifier: String?, target: InsertionTarget?) {
        handleFrontmostAppChange(bundleIdentifier: bundleIdentifier, target: target)
    }

    var debugSessionInsertedText: String { sessionInsertedText }

    func debugNoteSegmentationFallback(reason: String) {
        noteSegmentationFallback(reason: reason)
    }
#endif

    /// R4 (T3): whether transcription is temporarily routed to the public fallback (drives the
    /// "当前 ASR：临时公网…自动切回" menu line). Read by AppDelegate's endpoint menu item.
    var isASRFailoverActive: Bool { failover.onFallback }

    var listeningStatusText: String {
        if transcriptionMode == .realtime {
            return realtimeSegmentCount > 0
                ? "听写中（实时，已转写 \(realtimeSegmentCount) 段）…"
                : "听写中（实时）…"
        }
        if transcriptionMode == .hybrid {
            return hybridCommittedSegmentCount > 0
                ? "听写中（混合近实时，已定稿 \(hybridCommittedSegmentCount) 段）…"
                : "听写中（混合近实时）…"
        }
        return Self.listeningStatusText(
            sessionMode: currentSessionAIPolishMode == nil
                ? .followGlobalPreference
                : effectiveAIPolishMode(for: .silenceSegment),
            isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled
        )
    }

    var secondaryMenuHintText: String? {
        if isRelaunchPending {
            return "Voice2Text 正在重新启动，暂不接受新的听写"
        }
        if isAudioUnavailable {
            return "音频系统完成物理清理后才能再次开始"
        }
        if isStarting {
            return "正在连接输入设备，按 Esc 可取消"
        }
        if isStopInFlight {
            return "正在收尾本次听写，完成后才能再次开始"
        }
        if hotkeyPreset.supportsSessionSpecificAIMode {
            if isRecording {
                return "本次模式：\(sessionModeMenuDescription(effectiveAIPolishMode(for: .silenceSegment)))"
            }
            return isAutoSendAfterStopEnabled
                ? "停顿时自动转写；单击 ⌥ 结束并发送"
                : "停顿时自动转写；单击 ⌥ 结束"
        }
        if isAutoSendAfterStopEnabled {
            return "停顿时自动转写；结束听写后才发送"
        }
        return "停顿时自动转写"
    }

    var currentHotkeyMenuTitle: String {
        hotkeyPreset.currentMenuTitle(isLLMConfigured: llmConfiguredProvider())
    }

    var recordingCueMenuConfiguration: RecordingCueMenuConfiguration {
        Self.recordingCueMenuConfiguration(
            isAvailable: cuePlayer.isAvailable,
            isEnabledPreference: isRecordingCueEnabled
        )
    }

    var hotkeyMenuHintText: String {
        if isStarting {
            return "正在准备麦克风，启动完成前不会录音"
        }
        if isStopInFlight {
            return isEscCancellable && escapeInterceptor.isInstalled
                ? "最后一段完成前热键暂不可用 · Esc 取消"
                : "最后一段完成前热键暂不可用"
        }
        let hint = hotkeyPreset.menuHint(
            isRecording: isRecording,
            isLLMConfigured: llmConfiguredProvider(),
            holdToTalkLocked: hotkeyManager.isHoldToTalkLocked
        )
        return isRecording && escapeInterceptor.isInstalled ? hint + " · Esc 取消" : hint
    }

    func menuTitle(for preset: HotkeyPreset) -> String {
        preset.menuTitle(isLLMConfigured: llmConfiguredProvider())
    }

    var transcribingStatusText: String {
        Self.transcribingStatusText(
            sessionMode: currentSessionAIPolishMode == nil
                ? .followGlobalPreference
                : effectiveAIPolishMode(for: .silenceSegment),
            isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled
        )
    }

    static func shouldAutoSendAfterInsertion(
        source: TranscriptionSource,
        isAutoSendAfterStopEnabled: Bool,
        insertionOutcome: InsertionOutcome
    ) -> Bool {
        guard isAutoSendAfterStopEnabled, source == .manualStopFinalSegment else { return false }
        switch insertionOutcome {
        case .insertedWithoutStreaming, .insertedAfterSuccessfulStreaming, .insertedAfterFailedStreaming:
            return true
        case .partialStreamingOutput, .noInsertion:
            return false
        }
    }

    static func processingStatusText(
        phase: ProcessingStatusPhase,
        source: TranscriptionSource,
        isRecording: Bool,
        isAutoSendAfterStopEnabled: Bool,
        sessionMode: SessionAIPolishMode = .followGlobalPreference
    ) -> String {
        switch phase {
        case .transcribing:
            if isRecording {
                return transcribingStatusText(
                    sessionMode: sessionMode,
                    isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled
                )
            }
            return source == .manualStopFinalSegment ? "正在识别最后一段…" : "正在识别…"
        case .waitingForAI:
            if source == .manualStopFinalSegment && isAutoSendAfterStopEnabled {
                return "等待 AI 润色…（最后一段完成后发送）"
            }
            return "等待 AI 润色…"
        case .streamingAI:
            if source == .manualStopFinalSegment && isAutoSendAfterStopEnabled {
                return "AI 润色输出中…（最后一段完成后发送）"
            }
            return "AI 润色输出中…"
        case .finalizingInsertion:
            if source == .manualStopFinalSegment {
                return isAutoSendAfterStopEnabled
                    ? "正在完成最后一段并发送…"
                    : "正在完成最后一段…"
            }
            return isRecording
                ? listeningStatusText(sessionMode: sessionMode, isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled)
                : "正在完成插入…"
        }
    }

    static func completionStatusText(
        source: TranscriptionSource,
        insertionOutcome: InsertionOutcome,
        textCount: Int,
        didAutoSend: Bool,
        isRecording: Bool,
        isAutoSendAfterStopEnabled: Bool,
        didFallBackToRawTranscription: Bool,
        sessionMode: SessionAIPolishMode = .followGlobalPreference
    ) -> String {
        if insertionOutcome == .partialStreamingOutput {
            if source == .manualStopFinalSegment {
                return "最后一段插入了部分（\(textCount) 字，未发送）"
            }
            return isRecording
                ? "听写中…（AI 润色中断，已插入 \(textCount) 字）"
                : "AI 润色中断，已插入 \(textCount) 字"
        }
        if isRecording {
            return listeningStatusText(
                sessionMode: sessionMode,
                isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled
            )
        }

        let didProducePolishedText = sessionMode == .forceEnabled && !didFallBackToRawTranscription
        let insertedKind = didProducePolishedText ? "润色文本" : "原文"

        if source == .manualStopFinalSegment {
            if didAutoSend {
                return "已插入\(insertedKind)并发送（\(textCount) 字）"
            }
            switch insertionOutcome {
            case .noInsertion:
                return "没有可发送的内容"
            case .partialStreamingOutput:
                assertionFailure("Partial streaming output is handled before the final-segment switch")
                return "最后一段插入了部分（\(textCount) 字，未发送）"
            case .insertedAfterFailedStreaming:
                return "已插入最后一段原文（\(textCount) 字）"
            case .insertedWithoutStreaming, .insertedAfterSuccessfulStreaming:
                return didProducePolishedText
                    ? "已插入最后一段润色文本（\(textCount) 字）"
                    : "已插入最后一段原文（\(textCount) 字）"
            }
        }

        return didProducePolishedText
            ? "已插入润色文本（\(textCount) 字）"
            : "已插入原文（\(textCount) 字）"
    }

    static func recordingCueMenuConfiguration(
        isAvailable: Bool,
        isEnabledPreference: Bool
    ) -> RecordingCueMenuConfiguration {
        if isAvailable {
            return RecordingCueMenuConfiguration(
                title: "连续监听开始/停止提示音",
                isEnabled: true,
                state: isEnabledPreference ? .on : .off
            )
        }
        return RecordingCueMenuConfiguration(
            title: "连续监听开始/停止提示音（不可用）",
            isEnabled: false,
            state: .off
        )
    }

    static func stopListeningTransition(
        hasRemainingAudio: Bool,
        hasPendingCurrentSessionSend: Bool
    ) -> StopListeningTransition {
        if hasRemainingAudio {
            return StopListeningTransition(
                shouldShowProcessingIndicator: true,
                immediateStatusText: "已停止听写，正在识别最后一段…"
            )
        }
        if hasPendingCurrentSessionSend {
            return StopListeningTransition(
                shouldShowProcessingIndicator: true,
                immediateStatusText: "已停止听写"
            )
        }
        return StopListeningTransition(
            shouldShowProcessingIndicator: false,
            immediateStatusText: "已停止听写"
        )
    }

    static func listeningStatusText(
        sessionMode: SessionAIPolishMode,
        isAutoSendAfterStopEnabled: Bool
    ) -> String {
        switch sessionMode {
        case .forceDisabled:
            return isAutoSendAfterStopEnabled
                ? "听写中…（原文转写，结束后发送）"
                : "听写中…（原文转写）"
        case .forceEnabled:
            return isAutoSendAfterStopEnabled
                ? "听写中…（AI 润色，结束后发送）"
                : "听写中…（AI 润色）"
        case .followGlobalPreference:
            return isAutoSendAfterStopEnabled
                ? "听写中…（结束后发送）"
                : "听写中…"
        }
    }

    static func transcribingStatusText(
        sessionMode: SessionAIPolishMode,
        isAutoSendAfterStopEnabled: Bool
    ) -> String {
        switch sessionMode {
        case .forceDisabled:
            return isAutoSendAfterStopEnabled
                ? "听写中…（正在识别原文，结束后发送）"
                : "听写中…（正在识别原文）"
        case .forceEnabled:
            return isAutoSendAfterStopEnabled
                ? "听写中…（等待 AI 润色，结束后发送）"
                : "听写中…（等待 AI 润色）"
        case .followGlobalPreference:
            return isAutoSendAfterStopEnabled
                ? "听写中…（正在识别，结束后发送）"
                : "听写中…（正在识别）"
        }
    }

    static func resolveSessionAIPolishMode(
        requestedMode: SessionAIPolishMode,
        isLLMConfigured: Bool
    ) -> SessionAIPolishMode {
        if requestedMode == .forceEnabled && !isLLMConfigured {
            return .forceDisabled
        }
        return requestedMode
    }

    static func shouldResetStatusToReadyAfterStop(
        didProcessFinalSegment: Bool,
        didShowStopOutcome: Bool,
        isProcessing: Bool
    ) -> Bool {
        !didProcessFinalSegment && !didShowStopOutcome && !isProcessing
    }

    static func indicatorDisplayMode(
        isRecording: Bool,
        isProcessingAfterStop: Bool
    ) -> IndicatorDisplayMode {
        if isRecording {
            return .recording
        }
        if isProcessingAfterStop {
            return .processing
        }
        return .hidden
    }

    private func enqueueInsertionOperation(
        sessionToken: DictationSessionToken? = nil,
        workToken: DictationWorkToken? = nil,
        execute operation: @escaping @Sendable () -> Void,
        commit: @escaping @MainActor @Sendable () -> Void
    ) async -> DictationInsertionExecutor.Receipt {
        let generation = sessionInsertionGeneration
        let fence = sessionProducerFence
        return await insertionExecutor.performTransaction(
            generation: generation,
            isValid: {
                sessionToken?.isValid != false && workToken?.isValid != false && fence?.isValid != false
            },
            operation: operation,
            commit: {
                // Queue admission is the transaction's ownership point. Once the physical action
                // starts, its state commit must finish even if stop invalidates the token meanwhile;
                // the generation barrier is queued behind this transaction and prevents a new
                // session from publishing until both halves complete.
                commit()
                return true
            }
        )
    }

    /// Queue-side result of a guarded insertion: the target decision and the pid that was in front.
    struct GuardedInsertionOutcome: Sendable, Equatable {
        let decision: InsertionTargetDecision
        let currentPID: pid_t?
    }

    /// P3: evaluate the insertion target inside the transaction (same queue closure as the paste,
    /// before any clipboard write / ⌘V / keystroke). `execute` only runs when allowed; `commit` receives
    /// the decision on the MainActor while the queue is still held (one transaction, 硬约束 2).
    nonisolated static func guardedInsertionOperation(
        target: InsertionTarget?,
        provider: InsertionTargetProviding,
        execute: () -> Void
    ) -> GuardedInsertionOutcome {
        let current = provider.currentTarget()
        let decision = InsertionTargetGuard.decide(
            bound: target,
            current: current,
            secureInput: provider.secureInputState()
        )
        if decision.isAllowed { execute() }
        return GuardedInsertionOutcome(decision: decision, currentPID: current?.pid)
    }

    private func enqueueGuardedInsertion(
        sessionToken: DictationSessionToken? = nil,
        workToken: DictationWorkToken? = nil,
        target: InsertionTarget?,
        execute operation: @escaping @Sendable () -> Void,
        commit: @escaping @MainActor @Sendable (InsertionTargetDecision) -> Void
    ) async -> (receipt: DictationInsertionExecutor.Receipt, decision: InsertionTargetDecision?) {
        let generation = sessionInsertionGeneration
        let provider = insertionTargetProvider
        let fence = sessionProducerFence
        let result = await insertionExecutor.performTransaction(
            generation: generation,
            isValid: {
                sessionToken?.isValid != false && workToken?.isValid != false && fence?.isValid != false
            },
            operation: {
                Self.guardedInsertionOperation(target: target, provider: provider, execute: operation)
            },
            commit: { [weak self] outcome in
                // Admission owns the transaction (see enqueueInsertionOperation): always commit.
                if outcome.decision.isAllowed, let pid = outcome.currentPID {
                    self?.lastInsertedTargetPID = pid
                }
                commit(outcome.decision)
                return true
            }
        )
        return (result.receipt, result.outcome?.decision)
    }

    /// P3 (§3.3): a segment's text was withheld from the cursor. Inside the transaction commit (or on
    /// the MainActor for hybrid). No `sessionInsertedText` / history / `lastTranscription` / ledger
    /// success / green pulse; the link is healthy (T4 must not fire); the text goes to the fallback
    /// card and the session clipboard buffer. `ledgerSegId == nil` when the segment's ledger entry is
    /// already terminal (a polish stream that typed a prefix before diverting).
    private func handleWithheldInsertion(
        ledgerSegId: UInt64?,
        text: String,
        reason: InsertionWithholdReason,
        typedPrefixChars: Int = 0,
        clipboardText: String? = nil,
        replacingClipboardSuffix: String = ""
    ) {
        // C6: after a cancel a segment that never reached the screen is dropped — no card, no buffer.
        if sessionCancelRequested {
            if let ledgerSegId { ledger.markDiscarded(ledgerSegId) }
            return
        }
        if let ledgerSegId {
            ledger.markWithheld(ledgerSegId, chars: text.count)
        }
        recordASROutcome(success: true, retryable: false)
        noteLinkHealthyWithoutInsertion()
        withheldSegmentCount += 1
        if case .secureInput = reason {
            // G-4: text said into a password field goes to the card only (recoverable there), never to
            // the system clipboard that clipboard managers and other apps can read.
            logSecureInputRejectionOnce()
        } else {
            // The same utterance's earlier contribution (a hybrid provisional promoted just before) is
            // replaced, not duplicated. Only when it is still the buffer's tail (appended synchronously
            // right before this call on the MainActor).
            if !replacingClipboardSuffix.isEmpty, sessionClipboardText.hasSuffix(replacingClipboardSuffix) {
                sessionClipboardText.removeLast(replacingClipboardSuffix.count)
            }
            sessionClipboardText += clipboardText ?? text
        }
        fallbackCard.present(InsertFallbackItem(text: text, reason: reason, typedPrefixChars: typedPrefixChars))
        setCapsuleSlotNotice(.withheld)
        let why: String
        switch reason {
        case .secureInput: why = "安全输入已开启"
        case .targetChanged: why = "前台 App 已切换"
        }
        statusText = isRecording ? "这段未插入（\(why)），见右下角卡片" : "最后一段未插入（\(why)），见右下角卡片"
        announceAccessibility("这段没有插入，\(why)，文字在右下角卡片里", priority: .medium)
        onStateChanged?()
    }

    /// G-3: one diagnostic line per session when Secure Input refuses a paste — whether the holder pid
    /// could be read decides between 「the frontmost app holds it」 and 「unknown holder → refuse all」.
    private func logSecureInputRejectionOnce() {
        guard !didLogSecureInputThisSession else { return }
        didLogSecureInputThisSession = true
        let state = insertionTargetProvider.secureInputState()
        let front = insertionTargetProvider.currentTarget()
        let holder = state.holderPID.map { String($0) } ?? "unknown"
        let frontPID = front.map { String($0.pid) } ?? "unknown"
        NSLog("[Voice2Text] Secure Input refused a paste: holderPID=%@ (read=%@) frontmostPID=%@ bundle=%@",
              holder, state.holderPID == nil ? "no" : "yes", frontPID, front?.bundleId ?? "unknown")
    }

    private func advanceInsertionGeneration() async -> UInt64 {
        await insertionExecutor.advanceGeneration()
    }

    private func waitForPendingInsertionOperations() async {
        await insertionExecutor.drain()
    }

    private func invalidateSessionWorkSlots() {
        invalidateCurrentPipeline()
        retryPumpSlot.reset()
        failoverProbeSlot.reset()
    }

    private func makeSessionWorkToken(sessionToken: DictationSessionToken) -> DictationWorkToken {
        DictationWorkToken(id: nextLifecycleID(), sessionToken: sessionToken)
    }

    private func ownsRetryPump(_ token: DictationWorkToken) -> Bool {
        retryPumpSlot.owns(token) && ownsSession(token.sessionToken)
    }

    private func ownsFailoverProbe(_ token: DictationWorkToken) -> Bool {
        failoverProbeSlot.owns(token) && ownsSession(token.sessionToken)
    }

    private func finishRetryPumpIfOwned(_ token: DictationWorkToken) {
        retryPumpSlot.finishIfOwned(token)
    }

    private func finishFailoverProbeIfOwned(_ token: DictationWorkToken) {
        failoverProbeSlot.finishIfOwned(token)
    }

    private func resetCurrentSessionState() {
        finalizeStreamingInsertionProgress()
        invalidateSessionWorkSlots()
        didInsertTextDuringCurrentSession = false
        didAutoSendCurrentSession = false
        currentSessionAIPolishMode = nil
        didDowngradeRequestedAIToRaw = false
        realtimeSegmentCount = 0
        realtimeErrorCount = 0
        // R2: clear hybrid session counters (controller/tasks torn down separately in stop/cleanup).
        hybridCommittedSegmentCount = 0
        hybridFailedSegmentCount = 0
        hybridInProvisionalPhase = false
        // R4: clear session-level feedback / health stats.
        sessionTranscribedCharCount = 0
        sessionInsertedText = ""   // 会话末已消费快照；此处兜底清空，防强制 reset / 异常 / cleanup 路径残留进下一会话
        sessionHotwordContext = nil   // 会话级热词快照兜底清空（reset 在 startListening 开头先跑→先清后快照天然正确）
        sessionRemoveDisfluencies = nil   // 语气词过滤快照同上（先清后快照）
        sessionDisfluencyProtectedTerms = .none
        droppedSegmentCount = 0
        consecutiveDropCount = 0
        recoveredCount = 0
        consecutiveRecoveryFailCount = 0
        isRecoveringAudio = false
        lastRecoveryFailureDetail = nil
        lastSpeechSegmentAt = 0
        recordingSessionStartedAt = 0
        didWarnWrongMicThisSession = false
        lastTranscriptionFeedback = nil
        pendingSuccessStatusText = nil
        // R4: clear ledger + retry queue + failover state + session dedup闸. Bump retryGeneration so any
        // in-flight / queued retry born in the prior session is fenced ("only-account, don't-reinsert").
        ledger.resetSession()
        retryQueue.removeAll()
        retryGeneration &+= 1
        consecutiveASRFailures = 0
        lastPrimaryProbeAt = 0
        failover.reset()
        didNoticeFailoverThisSession = false
        didNoticeTranscriptionStallThisSession = false
        didNoticeDeviceSwitchThisEvent = false
        didNoticeDeviceMissingThisEvent = false
        capsuleSlotNotice = nil
        startupFeedbackSlow = false
        // P2 / P3 per-session state.
        sessionCancelRequested = false
        sessionCancelSilent = false
        sessionTerminalReached = false
        sessionClipboardText = ""
        withheldSegmentCount = 0
        lastInsertedTargetPID = nil
        hybridWithheldEpochs.removeAll()
        sessionProducerFence?.invalidate()
        sessionProducerFence = nil
        provisionalTargetPID = nil
        provisionalOwnershipLost = false
        didLogSecureInputThisSession = false
    }

    func effectiveAIPolishMode(for source: TranscriptionSource) -> SessionAIPolishMode {
        // Auto-disable AI polish in realtime + hybrid modes (hybrid ⊥ AI polish — two backspace/append
        // state machines in the same cursor region would corrupt text; see design_interaction §4.3).
        if transcriptionMode == .realtime || transcriptionMode == .hybrid {
            return .forceDisabled
        }
        _ = source
        switch currentSessionAIPolishMode ?? .followGlobalPreference {
        case .forceDisabled:
            return .forceDisabled
        case .forceEnabled:
            return .forceEnabled
        case .followGlobalPreference:
            return isAIPolishEnabled && llmConfiguredProvider() ? .forceEnabled : .forceDisabled
        }
    }

    func shouldUseAIPolish(for source: TranscriptionSource) -> Bool {
        switch effectiveAIPolishMode(for: source) {
        case .forceDisabled:
            return false
        case .forceEnabled:
            return llmConfiguredProvider()
        case .followGlobalPreference:
            return isAIPolishEnabled && llmConfiguredProvider()
        }
    }

    private func sessionModeMenuDescription(_ mode: SessionAIPolishMode) -> String {
        switch mode {
        case .forceDisabled:
            return "原文转写"
        case .forceEnabled:
            return "AI 润色"
        case .followGlobalPreference:
            return shouldUseAIPolish(for: .silenceSegment) ? "AI 润色" : "原文转写"
        }
    }

    private func updateRecordingIndicator(
        isRecording: Bool,
        isProcessingAfterStop: Bool
    ) {
        let apply = { [weak self] in
            guard let self else { return }
            let nextMode = self.isRecoveringAudio && isRecording
                ? .recovering
                : Self.indicatorDisplayMode(
                    isRecording: isRecording,
                    isProcessingAfterStop: isProcessingAfterStop
                )
            guard nextMode != self.indicatorDisplayMode else { return }
            self.indicatorDisplayMode = nextMode
            switch nextMode {
            case .hidden:
                self.recordingIndicator.hide()
            case .recording:
                self.recordingIndicator.showRecording()
            case .recovering:
                self.recordingIndicator.showRecovering()
            case .processing:
                self.recordingIndicator.showProcessing()
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func showRecoveringIndicator() {
        guard indicatorDisplayMode != .recovering else { return }
        indicatorDisplayMode = .recovering
        recordingIndicator.showRecovering()
    }

    private func repositionRecordingIndicatorIfVisible() {
        let apply = { [weak self] in
            guard let self, self.indicatorDisplayMode != .hidden else { return }
            self.recordingIndicator.reposition()
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func refreshRecordingCueAvailabilityStatusIfNeeded() {
        guard isRecordingCueEnabled, !cuePlayer.isAvailable else { return }
        statusText = cuePlayer.unavailableReason ?? "提示音不可用，录音照常"
        onStateChanged?()
    }

    private func announceAccessibility(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .high
    ) {
        audioFeedbackPresenter.announce(message, priority: priority)
    }

    private func sendCurrentSessionIfNeededAfterStop(
        sessionToken: DictationSessionToken? = nil,
        workToken: DictationWorkToken? = nil
    ) async -> Bool {
        if let sessionToken, !ownsSession(sessionToken) { return false }
        if let workToken, !ownsPipeline(workToken) { return false }
        // D12: the single gate for every auto-send call site — never after a cancel.
        guard !sessionCancelRequested else { return false }
        guard isAutoSendAfterStopEnabled, didInsertTextDuringCurrentSession, !didAutoSendCurrentSession else {
            return false
        }
        // D12: ↵ must not land in an app the user switched to after the last insertion.
        if !Self.autoSendTargetMatches(
            lastInsertedPID: lastInsertedTargetPID,
            currentPID: insertionTargetProvider.currentTarget()?.pid
        ) {
            print("[App] Auto-send skipped: frontmost app differs from the last insertion target")
            return false
        }
        // C4: the ↵ is a guarded transaction. Admission re-checks the session, the pipeline and the
        // cancel fence (Esc while an earlier paste still holds the queue); the queue closure re-checks
        // the frontmost app and Secure Input right before the key, so a switch to another chat app
        // while the ↵ waited never sends that app's draft.
        let actions = insertionActions
        let provider = insertionTargetProvider
        let expectedPID = lastInsertedTargetPID
        let fence = sessionProducerFence
        let result = await insertionExecutor.performTransaction(
            generation: sessionInsertionGeneration,
            isValid: {
                sessionToken?.isValid != false && workToken?.isValid != false && fence?.isValid != false
            },
            operation: { () -> Bool in
                guard Self.autoSendExecutionAllowed(
                    lastInsertedPID: expectedPID,
                    current: provider.currentTarget(),
                    secureInput: provider.secureInputState()
                ) else { return false }
                actions.pressReturn()
                return true
            },
            commit: { [weak self] (pressed: Bool) -> Bool in
                guard pressed, let self else { return true }
                self.didAutoSendCurrentSession = true
                self.repositionRecordingIndicatorIfVisible()
                return true
            }
        )
        guard result.receipt.stateCommitted, result.outcome == true else {
            if result.outcome == false {
                print("[App] Auto-send skipped at the queue: target changed or Secure Input")
            }
            return false
        }
        return true
    }

    /// Pure (D12 / C5): the frontmost app is the one that received the last insertion.
    /// - current pid unknown (the tracker cannot read the frontmost app at all) → allow: the pre-P3
    ///   behaviour, kept so a broken provider does not silently disable auto-send;
    /// - current known but the last insertion target unknown → refuse: text landed somewhere this
    ///   session, but nothing proves it was this app;
    /// - otherwise the pids must match.
    nonisolated static func autoSendTargetMatches(lastInsertedPID: pid_t?, currentPID: pid_t?) -> Bool {
        guard let currentPID else { return true }
        guard let lastInsertedPID else { return false }
        return lastInsertedPID == currentPID
    }

    /// Pure (C4): evaluated on the insertion queue right before the auto-send ↵. Secure Input in the
    /// frontmost app (or an unknown holder) refuses, then the target must still match.
    nonisolated static func autoSendExecutionAllowed(
        lastInsertedPID: pid_t?,
        current: InsertionTarget?,
        secureInput: SecureInputState
    ) -> Bool {
        if case .reject = InsertionTargetGuard.decide(bound: nil, current: current, secureInput: secureInput) {
            return false
        }
        return autoSendTargetMatches(lastInsertedPID: lastInsertedPID, currentPID: current?.pid)
    }

    /// Pure (C2 / C3): may keys still be sent into the hybrid provisional region? Not under Secure Input,
    /// and not when the frontmost app is no longer the one the region was typed into (unknown on either
    /// side → allowed, the pre-P3 behaviour).
    nonisolated static func provisionalEditAllowed(
        provisionalTargetPID: pid_t?,
        current: InsertionTarget?,
        secureInput: SecureInputState
    ) -> Bool {
        if case .reject = InsertionTargetGuard.decide(bound: nil, current: current, secureInput: secureInput) {
            return false
        }
        if let provisionalTargetPID, let currentPID = current?.pid, provisionalTargetPID != currentPID {
            return false
        }
        return true
    }

    /// Pure (C2): may the Esc cancel backspace the provisional region? Never once ownership was lost
    /// (app switch / user keystroke while the stop flow ran, or the intervention latch).
    nonisolated static func mayRetractProvisional(
        ownershipLost: Bool,
        provisionalTargetPID: pid_t?,
        current: InsertionTarget?,
        secureInput: SecureInputState
    ) -> Bool {
        guard !ownershipLost else { return false }
        return provisionalEditAllowed(provisionalTargetPID: provisionalTargetPID, current: current, secureInput: secureInput)
    }

    func checkAccessibility() {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
            statusText = "需要辅助功能权限（系统设置 › 隐私与安全性 › 辅助功能）"
            onStateChanged?()
            print("[App] Accessibility not granted — opening System Settings prompt")
        } else {
            print("[App] Accessibility permission granted")
        }
    }

    func setupHotkey() {
        withMainThreadHotkeyManager {
            hotkeyManager.updateConfiguration(hotkeyPreset)
            hotkeyManager.isRecordingProvider = { [weak self] in
                guard let self else { return false }
                return self.isStarting || self.isRecording || self.isStopInFlight
                    || self.isAudioUnavailable || self.isRelaunchPending
            }
            hotkeyManager.onAction = { [weak self] action in
                Task { @MainActor in
                    guard let self else { return }
                    await self.handleHotkeyAction(action)
                }
            }
            hotkeyManager.onHoldToTalkLockChanged = { [weak self] in
                Task { @MainActor in self?.onStateChanged?() }
            }
            hotkeyManager.start()
        }
    }

    // MARK: - R2: Hotkey tap watchdog

    /// Start the 4s polling watchdog (skipped under tests). Added on `.common` mode so it keeps
    /// ticking while a menu is tracking. The tick re-checks the tap and, while recording, also
    /// evaluates the wrong-mic warning so we never need a second timer.
    func startHotkeyWatchdog() {
        guard !RuntimeEnvironment.isRunningTests else { return }
        stopHotkeyWatchdog()
        let timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.hotkeyManager.ensureRunning()
            self.evaluateWrongMicWarningIfRecording()      // R1: no-speech (wrong mic)
            self.evaluateTranscriptionStallIfRecording()   // R4 T4: heard speech but no transcription
            self.pumpRetryQueue()                          // R4 T2: failed-segment retries
            self.evaluateFailoverIfNeeded()                // R4 T3: endpoint failover / fail-back
        }
        RunLoop.main.add(timer, forMode: .common)
        hotkeyWatchdogTimer = timer
    }

    func stopHotkeyWatchdog() {
        hotkeyWatchdogTimer?.invalidate()
        hotkeyWatchdogTimer = nil
    }

    /// Entry point used by wake/unlock notifications + watchdog ticks. Idempotent; 200ms debounce
    /// collapses a near-simultaneous wake-notification + watchdog double-fire into one rebuild.
    func ensureHotkeyRunning() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastHotkeyRebuildTime < 0.2 { return }
        lastHotkeyRebuildTime = now
        withMainThreadHotkeyManager {
            hotkeyManager.ensureRunning()
        }
    }

    @MainActor
    func handleHotkeyAction(_ action: HotkeyAction) async {
        // `.cancelListening` is exempt from the stop-in-flight swallow below: it exists precisely for
        // the "waiting for the tail result" phase (design_interaction §0). Phase 2 wires the real cancel.
        if case .cancelListening(let reason) = action {
            await cancelListening(reason: reason)
            return
        }
        // A release may arrive before the MainActor start, or after a replacement session.
        // Match both edges to their press before evaluating any stop-in-flight recovery.
        if case .startLongOptionPress(let id) = action {
            guard hotkeyManager.activeLongOptionPressID == id else { return }
            await startListening(longOptionPressID: id)
            return
        }
        if case .endLongOptionPress(let id) = action {
            guard sessionLongOptionPressID == id, isStarting || isRecording else { return }
            await stopListening()
            return
        }
        if isStopInFlight {
            // R3 mechanism C: if the stop flow has been stuck far longer than the bounded path
            // should ever take, force-reset and let THIS request proceed; otherwise swallow it.
            if Self.shouldForceResetStopInFlight(
                now: ProcessInfo.processInfo.systemUptime,
                startedAt: stopInFlightStartedAt,
                threshold: Self.stopInFlightForceResetThreshold
            ) {
                await forceResetStopInFlight(reason: "stop flow stuck")
                return
            } else {
                return
            }
        }
        switch action {
        case .toggleListening:
            if isStarting || isRecording {
                await stopListening()
            } else {
                await startListening(mode: .followGlobalPreference)
            }
        case .stopListening:
            await stopListening()
        case .startListening(let mode):
            switch mode {
            case .raw:
                await startListening(mode: .forceDisabled)
            case .aiPolished:
                await startListening(mode: .forceEnabled)
            case .followPreference:
                await startListening(mode: .followGlobalPreference)
            }
        case .cancelListening, .startLongOptionPress, .endLongOptionPress:
            break   // handled above
        }
    }

    /// Cancel the current dictation session (P2, design_interaction §2.3, D9, D11).
    ///
    /// - starting → the existing startup cancellation (`.chord` silent);
    /// - recording → `finishListening(cancel:)`: fence producers, delete the hybrid provisional, stop the
    ///   engine and drop the tail audio, barrier, discard outstanding segments — no session clipboard,
    ///   no auto-send, no stop cue;
    /// - stop already in flight → only fence (the running stop is the single owner of the teardown and
    ///   reads `sessionCancelRequested` at its checkpoints). Ignored once the commit tail started.
    /// `.chord` (hold-to-talk chord within the threshold) only applies while starting or before the
    /// session produced anything, and is silent.
    func cancelListening(reason: CancelReason) async {
        if reason == .escape {
            // Q1 × Esc: the following right-⌥ release must not send a stop.
            withMainThreadHotkeyManager { hotkeyManager.noteHoldToTalkEscapeCancelled() }
        }
        if isStarting {
            await cancelPendingStartup(silent: reason == .chord)
            return
        }
        if isStopInFlight {
            guard reason == .escape else { return }
            requestCancelDuringStop()
            return
        }
        guard isRecording else { return }
        if reason == .chord && sessionHasProducedOutput { return }
        await finishListening(cancel: reason)
    }

    /// D9: anything at all came out of this session (a segment, a provisional, inserted text).
    private var sessionHasProducedOutput: Bool {
        ledger.hasSegments
            || !sessionClipboardText.isEmpty
            || provisionalController?.provisional.isEmpty == false
            || hybridCommittedSegmentCount > 0
            || lastSpeechSegmentAt > recordingSessionStartedAt
    }

    /// Characters inserted so far that stay in the target after a cancel (D4 terminal 「已输入的 N 字保留」).
    private var keptCharCount: Int {
        sessionInsertedText.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    /// Esc while the stop flow is waiting for the tail / polish (§2.3 C).
    private func requestCancelDuringStop() {
        // R-10: a startup cancellation in flight owns its own (possibly silent) outcome.
        guard !isCancellingStartup, !sessionTerminalReached, !sessionCancelRequested,
              let token = currentSessionToken, ownsSession(token) else { return }
        applyCancellationFence()
        setSessionOutcome(.cancelled(keptChars: keptCharCount))
        statusText = "正在取消本次听写…"
        onStateChanged?()
    }

    /// Invalidate every producer of this session BEFORE the insertion barrier (硬约束：先失效 producer，
    /// 再等 barrier). Synchronous on the MainActor. Transactions already admitted to the insertion
    /// queue still commit (their text is on screen); everything after is rejected without side effects.
    private func applyCancellationFence() {
        sessionCancelRequested = true
        sessionProducerFence?.invalidate()     // C1 / C4: queued transactions of this session are refused
        hybridWithheldEpochs.removeAll()       // C6: no late Layer B may publish a card
        audioRecorder.onSegmentReady = nil
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.onProvisionalTick = nil
            recorder.onUtteranceCommit = nil
            recorder.onUtteranceDiscarded = nil
            recorder.onInputLevel = nil
        }
        currentPolishTask?.cancel()
        invalidateSessionWorkSlots()          // pipeline token (streaming tokens), retry pump, probe
        for item in retryQueue {
            ledger.markDiscarded(item.segId)
        }
        retryQueue.removeAll()
        retryGeneration &+= 1
        if let controller = provisionalController {
            // Invalidate Layer A / Layer B first (both sequence numbers), then touch the provisional region.
            hybridGeneration &+= 1
            hybridCommitEpoch &+= 1
            layerATask?.cancel()
            layerBTask?.cancel()
            layerAInFlight = false
            // The session token is still valid and the insertion generation has not advanced, so the
            // backspaces run. Not deletable (Electron commit-only / after intervention / > K=64) →
            // it stays on screen and counts as inserted. C2: nor when the region may no longer be under
            // the caret (app switched / user typed during the stop flow / Secure Input) — checked here
            // and again on the insertion queue right before the backspaces.
            let provider = insertionTargetProvider
            let expectedPID = provisionalTargetPID
            let mayRetract = Self.mayRetractProvisional(
                ownershipLost: provisionalOwnershipLost || userInterventionLatched,
                provisionalTargetPID: expectedPID,
                current: provider.currentTarget(),
                secureInput: provider.secureInputState()
            )
            if controller.provisional.isEmpty {
                // nothing on screen
            } else if !mayRetract || !controller.retractProvisional(
                isStillSafe: {
                    Self.provisionalEditAllowed(
                        provisionalTargetPID: expectedPID,
                        current: provider.currentTarget(),
                        secureInput: provider.secureInputState()
                    )
                },
                onRefused: { [weak self] text in
                    // Round 2 (C2 residue): refused at the queue → the text is still on screen. Account
                    // it as inserted on the MainActor while holding the queue (same pattern as
                    // `performTransaction`), so the cancel tail's barrier — queued behind — sees it in
                    // history and in 「已输入的 N 字保留」.
                    let committed = DispatchSemaphore(value: 0)
                    Task { @MainActor in
                        self?.commitRefusedRetraction(text, targetPID: expectedPID)
                        committed.signal()
                    }
                    committed.wait()
                }
            ) {
                finalizeProvisionalAsCommitted(controller: controller)
            }
            provisionalTargetPID = nil
            hybridInProvisionalPhase = false
            recordingIndicator.exitProvisionalPhase()
        }
    }

    /// Round 2 (C2 residue): the queue refused to backspace the provisional region (app switch / Secure
    /// Input after the fence's check). The text stays where it was typed: count it like a promoted
    /// provisional (history, kept chars, last insertion target). Runs before the cancel tail's barrier.
    private func commitRefusedRetraction(_ text: String, targetPID: pid_t?) {
        guard !text.isEmpty, currentSessionToken != nil else { return }
        lastInsertedTargetPID = targetPID
        lastTranscription = text
        didInsertTextDuringCurrentSession = true
        appendInsertedToSessionBuffer(text)
        historyStore.add(text, isPolished: false)
        #if DEBUG
        debugRefusedRetractionCount += 1
        #endif
    }

    /// Cancel tail shared by every cancelled stop (§2.3 B-5…B-9): barrier → discard outstanding →
    /// persist streamed drafts → terminal → reset. Never writes the session clipboard, never sends.
    private func completeCancelledStop(stopOperationID: UInt64, sessionToken: DictationSessionToken) async {
        guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
        invalidateSessionWorkSlots()
        sessionInsertionGeneration = await advanceInsertionGeneration()
        guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
        let discarded = ledger.discardOutstanding()   // after the barrier (an admitted commit may still succeed)
        #if DEBUG
        debugLastCancelDiscardedCount = discarded
        #endif
        _ = discarded
        finalizeStreamingInsertionProgress()           // typed polish tokens are on screen → history
        if provisionalController != nil {
            teardownHybridSafetyHooks()
            provisionalController?.reset()
            provisionalController = nil
            recordingIndicator.exitProvisionalPhase()
        }
        layerATask = nil
        layerBTask = nil
        layerAInFlight = false
        lastLayerASnapshotBytes = 0
        currentPolishTask = nil
        let kept = keptCharCount
        let silent = sessionCancelSilent
        setSessionOutcome(silent ? nil : .cancelled(keptChars: kept))
        invalidateCurrentPipeline()
        sessionToken.invalidate()
        currentSessionToken = nil
        resetCurrentSessionState()
        activeStopOperationID = nil
        isStopInFlight = false
        stopInFlightStartedAt = 0
        isProcessing = false
        isPolishing = false
        updateRecordingIndicator(isRecording: false, isProcessingAfterStop: false)
        if silent {
            statusText = "待命"
            onStateChanged?()
        } else {
            flashTransientStatus(kept > 0 ? "已取消（已输入的 \(kept) 字保留）" : "已取消本次听写")
            if !isCapsuleActiveForCurrentSession {
                // R-4 / UI §5.3: 「仅光标圆点」 has no capsule terminal — a short neutral bubble instead.
                audioFeedbackPresenter.showSessionCancelled(detail: kept > 0 ? "已输入的 \(kept) 字保留" : nil)
            }
            announceAccessibility(
                kept > 0 ? "已取消本次听写，已输入的 \(kept) 字保留" : "已取消本次听写",
                priority: .medium
            )
        }
        print("[App] Listening cancelled (discarded \(discarded) outstanding segments)")
    }

    // MARK: - R3: stop-flow stuck guard

    /// Pure decision: has the stop flow been "in flight" longer than the hard cap? Unit-testable.
    static func shouldForceResetStopInFlight(
        now: TimeInterval,
        startedAt: TimeInterval,
        threshold: TimeInterval
    ) -> Bool {
        guard startedAt > 0 else { return false }
        return (now - startedAt) > threshold
    }

    /// Force the state machine back to a clean standby so a new start request is never swallowed by
    /// a wedged `isStopInFlight`. Cancels any leftover task; does NOT play a cue.
    private func forceResetStopInFlight(reason: String) async {
        print("[App] Force-resetting stuck stop flow (\(reason))")
        audioStartGeneration &+= 1
        currentPolishTask?.cancel()
        currentPolishTask = nil
        // R2: cancel + tear down any hybrid orchestration (reset() does NOT backspace landed text).
        // Bump both staleness counters so any leftover in-flight Layer A/B abandons (fresh A is discarded
        // by generation; a late B fails its commit-epoch ownership check and won't touch the provisional).
        hybridGeneration &+= 1
        hybridCommitEpoch &+= 1
        layerATask?.cancel()
        layerATask = nil
        layerBTask?.cancel()
        layerBTask = nil
        layerAInFlight = false
        lastLayerASnapshotBytes = 0
        teardownHybridSafetyHooks()   // R3: detach intervention/frontmost hooks + clear safety latches
        provisionalController?.reset()
        provisionalController = nil
        recordingIndicator.exitProvisionalPhase()
        audioRecorder.onSegmentReady = nil
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.onSegmentDiscarded = nil
            recorder.onEngineRecoveryEvent = nil
            recorder.onProvisionalTick = nil
            recorder.onUtteranceCommit = nil
            recorder.onUtteranceDiscarded = nil
            recorder.onSegmentationFallback = nil
            recorder.onInputLevel = nil
        }
        currentSessionToken?.invalidate()
        currentSessionToken = nil
        invalidateSessionWorkSlots()
        sessionInsertionGeneration = await advanceInsertionGeneration()
        activeStopOperationID = nil
        isStopInFlight = false
        stopInFlightStartedAt = 0
        isRecording = false
        isProcessing = false
        isPolishing = false
        markHALUnavailable(status: "上次会话收尾超时，等待音频系统清理")
        setSessionOutcome(nil)   // forced reset: capsule goes straight to hidden, no terminal
        sessionEscAllowed = false
        escapeInterceptor.uninstall()   // also re-synced by onStateChanged below
        resetCurrentSessionState()
        updateRecordingIndicator(isRecording: false, isProcessingAfterStop: false)
        onStateChanged?()
    }

    /// Race a body against a hard timeout without a structured task group. A non-cooperative loser
    /// is cancelled but never awaited, so the caller still returns at the deadline.
    struct BoundedTimeoutError: Error {}
    static func withBoundedTimeout<T: Sendable>(
        seconds: Double,
        deadlineScheduler: AudioDeadlineScheduling = DispatchAudioDeadlineScheduler(),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let result = OneShotResult<AppBoundedRaceResult<T>>()
        let operationTask = Task {
            do {
                result.resolve(.operation(.success(try await operation())))
            } catch {
                result.resolve(.operation(.failure(error)))
            }
        }
        let deadline = deadlineScheduler.schedule(after: seconds) {
            result.resolve(.timeout)
        }

        switch await result.value() {
        case .operation(let operationResult):
            deadline.cancel()
            return try operationResult.get()
        case .timeout:
            operationTask.cancel()
            throw BoundedTimeoutError()
        }
    }

    // MARK: - R4: wrong-mic warning + drop / recovery reporting

    /// Pure decision: should we warn that no audio is being heard? Unit-testable.
    static func shouldWarnWrongMic(
        now: TimeInterval,
        sessionStartTime: TimeInterval,
        lastSpeechSegmentAt: TimeInterval,
        isRecording: Bool,
        warnAfterSilent: TimeInterval
    ) -> Bool {
        guard isRecording else { return false }
        let lastActivity = max(lastSpeechSegmentAt, sessionStartTime)
        return (now - lastActivity) > warnAfterSilent
    }

    // MARK: - R4: ledger / retry / stall pure decisions (unit-testable)

    /// Exponential backoff with a cap. `attempt` counts from 0 (first retry). Pure / unit-testable.
    nonisolated static func retryBackoffDelay(attempt: Int, base: TimeInterval, cap: TimeInterval) -> TimeInterval {
        let raw = base * pow(2.0, Double(max(0, attempt)))
        return min(cap, raw)
    }

    /// Pure decision: is a queued retry stale and must NOT be re-inserted? True when it was born in a
    /// prior session (generation moved) OR it has aged past the staleness window (the user has likely
    /// said much newer content; inserting old text now would land at the wrong cursor position).
    nonisolated static func shouldDiscardStaleRetry(
        bornGeneration: UInt64,
        createdAt: TimeInterval,
        now: TimeInterval,
        currentRetryGeneration: UInt64,
        staleAfter: TimeInterval
    ) -> Bool {
        if bornGeneration != currentRetryGeneration { return true }
        return (now - createdAt) > staleAfter
    }

    /// Pure decision: T4 "有声音却无转写". Only fires while recording AND we recently heard speech
    /// (proving the mic works — the no-speech case is R1's job, mutually exclusive). True when no ledger
    /// success has landed within `stallWindow`. `lastSuccessAt` falls back to the session start.
    nonisolated static func shouldSuspectTranscriptionStall(
        now: TimeInterval,
        isRecording: Bool,
        heardSpeechRecently: Bool,
        lastSuccessAt: TimeInterval,
        sessionStartedAt: TimeInterval,
        stallWindow: TimeInterval
    ) -> Bool {
        guard isRecording, heardSpeechRecently else { return false }
        let lastSuccess = max(lastSuccessAt, sessionStartedAt)
        return (now - lastSuccess) > stallWindow
    }

    /// Pure decision (B8-G3 invariant): next consecutive-failure count after one ASR outcome.
    /// Success resets to 0; a *recoverable* failure increments; a *permanent* (non-recoverable) failure
    /// neither clears nor increments — switching endpoints can't fix auth/format errors, so they must
    /// never push us toward failover. `decideFailover` is additionally gated on `lastErrorRetryable`,
    /// but this counter is the first line of defense. Kept pure so the invariant is unit-pinned.
    nonisolated static func nextConsecutiveFailures(current: Int, success: Bool, retryable: Bool) -> Int {
        if success { return 0 }
        if retryable { return current + 1 }
        return current   // permanent error: hold steady, do not advance toward failover
    }

    /// Map a transcription source + current mode to the ledger route.
    private func ledgerRoute(for source: TranscriptionSource) -> LedgerRoute {
        if transcriptionMode == .realtime { return .realtime }
        return .standard
    }

    /// Driven by the 4s watchdog tick. Fires the L2 wrong-mic warning at most once per session.
    private func evaluateWrongMicWarningIfRecording() {
        guard isRecording, !isRecoveringAudio, !didWarnWrongMicThisSession else { return }
        guard Self.shouldWarnWrongMic(
            now: ProcessInfo.processInfo.systemUptime,
            sessionStartTime: recordingSessionStartedAt,
            lastSpeechSegmentAt: lastSpeechSegmentAt,
            isRecording: isRecording,
            warnAfterSilent: Self.wrongMicWarnAfterSilent
        ) else { return }
        didWarnWrongMicThisSession = true
        reportNoAudioDetected(deviceName: activeInputDevice?.name)
    }

    private func reportNoAudioDetected(deviceName: String?) {
        let subtext: String
        let announce: String
        if let deviceName, !deviceName.isEmpty {
            subtext = "当前输入：\(deviceName) · 请检查麦克风"
            announce = "没听到声音，请检查输入设备，当前输入\(deviceName)"
        } else {
            subtext = "请检查麦克风或输入设备"
            announce = "没听到声音，请检查输入设备"
        }
        statusText = "⚠️ 没听到声音，请检查输入设备"
        lastTranscriptionFeedback = statusText
        CaretHUDWindow.shared.show(symbolName: "mic.slash", text: "没听到声音", subtext: subtext)
        announceAccessibility(announce, priority: .high)
        onStateChanged?()
    }

    /// Main-thread consumer of `AudioRecorder.onSegmentDiscarded`. Counts the drop; on a run of
    /// consecutive low-energy drops surfaces a gentle L1 "声音太弱" hint (any success resets it).
    private func reportSegmentDropped(reason: AudioRecorder.DiscardReason) {
        droppedSegmentCount += 1
        guard reason == .lowEnergy else {
            // tooShort fragments are usually normal — count for the menu diagnostic only.
            onStateChanged?()
            return
        }
        consecutiveDropCount += 1
        if consecutiveDropCount >= Self.consecutiveDropWarnThreshold {
            recordingIndicator.flashWarning(color: .systemYellow)
            flashTransientStatus("⚠️ 声音太弱，没识别到")
            announceAccessibility("声音太弱，没识别到", priority: .medium)
        }
        onStateChanged?()
    }

    /// Round-3 device-switch HUD spec. Pure function (no side effects) so the reason-routing +
    /// per-event dedup can be unit-tested without touching AppKit/HUD. Returns `nil` when no HUD should
    /// be shown for this restart (routine `.watchdog` self-heals, or a `.configChange` already noticed
    /// this event). The caller is responsible for stamping the actual CaretHUDWindow.
    struct DeviceSwitchHUDSpec: Equatable {
        let text: String
        let subtext: String?
    }
    nonisolated static func deviceSwitchHUDSpec(
        reason: AudioRecorder.EngineRestartReason,
        alreadyNoticedThisEvent: Bool,
        inputDeviceName: String?
    ) -> DeviceSwitchHUDSpec? {
        // Only device/route changes get a HUD; routine watchdog self-heals stay silent (noise).
        guard reason == .configChange else { return nil }
        // ≤1 / switch event.
        guard !alreadyNoticedThisEvent else { return nil }
        if let name = inputDeviceName, !name.isEmpty {
            return DeviceSwitchHUDSpec(text: "已切换到 \(name)", subtext: "录音继续")
        }
        return DeviceSwitchHUDSpec(text: "已切换输入设备", subtext: "录音继续")
    }

    nonisolated static func inputAccessibilityAnnouncement(for device: ActiveInputDevice) -> String {
        guard device.selectionRole == .systemDefaultFallback else {
            return "当前输入 \(device.name)"
        }
        switch device.fallbackReason {
        case .preferredNotReady:
            return "首选输入未就绪，已改用系统默认输入 \(device.name)"
        case .preferredUnavailable, .none:
            return "未找到首选输入，已改用系统默认输入 \(device.name)"
        }
    }

    private func reportEngineRecovered(
        reason: AudioRecorder.EngineRestartReason,
        inputDevice: ActiveInputDevice,
        shouldPersistUID: Bool
    ) {
        recoveredCount += 1
        consecutiveRecoveryFailCount = 0
        isRecoveringAudio = false
        lastRecoveryFailureDetail = nil
        didNoticeDeviceMissingThisEvent = false
        didNoticeDeviceSwitchThisEvent = false
        let previousDevice = activeInputDevice
        let stayedOnSameDevice: Bool
        if let previousUID = previousDevice?.uid, let currentUID = inputDevice.uid {
            stayedOnSameDevice = previousUID == currentUID
        } else {
            stayedOnSameDevice = previousDevice?.id == inputDevice.id
        }
        activeInputDevice = inputDevice
        if shouldPersistUID, let uid = inputDevice.uid {
            UserDefaults.standard.set(uid, forKey: DefaultsKeys.preferredInputDeviceUID)
        }
        statusText = listeningStatusText
        updateRecordingIndicator(isRecording: true, isProcessingAfterStop: false)

        // Neutral, informational device-switch HUD (≤1/event). Reuse the existing CaretHUDWindow
        // `.transient` bubble (no new window); never erase a live stall HUD (hide-not invoked here, we
        // only `show`, and `.transient` won't override `.stall`'s stickiness). SF symbol falls back via
        // CaretHUDWindow's built-in chain.
        if let spec = Self.deviceSwitchHUDSpec(
            reason: reason,
            alreadyNoticedThisEvent: didNoticeDeviceSwitchThisEvent || stayedOnSameDevice,
            inputDeviceName: inputDevice.name
        ) {
            didNoticeDeviceSwitchThisEvent = true
            let symbol = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil) != nil
                ? "mic.fill" : "mic"
            CaretHUDWindow.shared.show(
                symbolName: symbol,
                text: spec.text,
                subtext: spec.subtext,
                tintColor: .secondaryLabelColor,   // neutral, informational (not a warning)
                kind: .transient
            )
            announceAccessibility("\(spec.text)，录音继续", priority: .low)
        } else {
            CaretHUDWindow.shared.show(
                symbolName: "checkmark.circle",
                text: "录音已恢复",
                subtext: "当前输入：\(inputDevice.name)",
                autoHideAfter: 3,
                tintColor: .systemGreen,
                kind: .transient
            )
            announceAccessibility("录音已恢复，当前输入 \(inputDevice.name)", priority: .medium)
        }
        onStateChanged?()
    }

    func handleEngineRecoveryEvent(_ event: AudioEngineRecoveryEvent) {
        switch event {
        case .recovering:
            beginEngineRecovery()
        case .recovered(let reason, let inputDevice, let shouldPersistUID):
            reportEngineRecovered(
                reason: reason,
                inputDevice: inputDevice,
                shouldPersistUID: shouldPersistUID
            )
        case .inputUnavailable(_, let failure):
            beginEngineRecovery()
            switch failure {
            case .noInputDevice:
                reportEngineDeviceMissing()
            case .invalidInputFormat:
                reportEngineRecoveryFailed(detail: "输入格式暂不可用，请检查系统输入设置")
            case .permissionDenied:
                reportEngineRecoveryFailed(detail: "麦克风权限不可用")
            case .inputStreamNotReady:
                reportEngineRecoveryFailed(detail: "麦克风未返回音频，请检查输入设备")
            case .deviceBindingFailed, .engineStartFailed:
                reportEngineRecoveryFailed(detail: "输入设备连接失败")
            }
        case .failed:
            beginEngineRecovery()
            reportEngineRecoveryFailed(detail: "请检查输入设备")
        case .timedOut:
            beginEngineRecovery()
            reportEngineRecoveryFailed(detail: "音频系统响应超时，仍在后台清理")
        }
    }

    private func beginEngineRecovery() {
        let isNewIncident = !isRecoveringAudio
        isRecoveringAudio = true
        statusText = "录音中断，正在尝试恢复"
        lastTranscriptionFeedback = statusText
        showRecoveringIndicator()
        if isNewIncident {
            lastRecoveryFailureDetail = nil
            announceAccessibility("录音中断，正在尝试恢复", priority: .medium)
        }
        onStateChanged?()
    }

    /// Round-3: the input device went away during a rebuild (sampleRate<=0). Honest HUD instead of a
    /// silent "正在尝试恢复" loop. ≤1 / missing-device event (re-armed on the next success).
    private func reportEngineDeviceMissing() {
        guard isRecording, !didNoticeDeviceMissingThisEvent else { return }
        didNoticeDeviceMissingThisEvent = true
        statusText = "⚠️ 未检测到麦克风，正在尝试恢复"
        lastTranscriptionFeedback = statusText
        let symbol = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: nil) != nil
            ? "mic.slash.fill" : "exclamationmark.triangle"
        CaretHUDWindow.shared.show(
            symbolName: symbol,
            text: "未检测到麦克风",
            subtext: "请插入输入设备",
            tintColor: .systemOrange,
            kind: .transient
        )
        announceAccessibility("未检测到麦克风，请插入输入设备", priority: .high)
        onStateChanged?()
    }

    private func reportEngineRecoveryFailed(detail: String = "请检查输入设备") {
        consecutiveRecoveryFailCount += 1
        statusText = "⚠️ 录音中断，正在尝试恢复"
        lastTranscriptionFeedback = statusText
        guard detail != lastRecoveryFailureDetail else {
            onStateChanged?()
            return
        }
        lastRecoveryFailureDetail = detail
        CaretHUDWindow.shared.show(
            symbolName: "exclamationmark.triangle",
            text: "录音中断，正在尝试恢复",
            subtext: detail
        )
        announceAccessibility("录音中断，正在尝试恢复，\(detail)", priority: .high)
        onStateChanged?()
    }

    /// 会话累积全文的唯一写入口（主线程）。把一段「实际插入的文本」按插入顺序背靠背拼接进
    /// `sessionInsertedText`。空串忽略；累积本身不受任何 ledger/staleness 影响——调用者保证只在
    /// 文本「真的算作插入」之后才调用本方法（standard/realtime 主插入、retry 重插、hybrid Layer B 定稿）。
    /// 分隔符策略集中此处：当前为无分隔符直接拼接（镜像插入）。若需换行，只改本方法一处。
    @MainActor
    private func appendInsertedToSessionBuffer(_ text: String) {
        guard !text.isEmpty else { return }
        sessionInsertedText += text
        sessionClipboardText += text   // P3: the session clipboard buffer follows every real insertion
    }

    private func updateStreamingInsertionProgress(
        pipelineToken: DictationWorkToken,
        historyID: UUID,
        historyTimestamp: Date,
        originalTranscription: String,
        actualText: String
    ) {
        if var progress = streamingInsertionProgress,
           progress.pipelineToken === pipelineToken {
            progress.actualText = actualText
            streamingInsertionProgress = progress
            return
        }
        finalizeStreamingInsertionProgress()
        streamingInsertionProgress = StreamingInsertionProgress(
            pipelineToken: pipelineToken,
            historyID: historyID,
            historyTimestamp: historyTimestamp,
            originalTranscription: originalTranscription,
            actualText: actualText
        )
    }

    /// History remains one entry per segment. Per-token transactions update the draft; completion,
    /// cancellation, or a generation barrier persists the latest physically inserted text once.
    private func finalizeStreamingInsertionProgress(
        for pipelineToken: DictationWorkToken? = nil
    ) {
        guard let progress = streamingInsertionProgress else { return }
        if let pipelineToken, progress.pipelineToken !== pipelineToken { return }
        streamingInsertionProgress = nil
        guard !progress.actualText.isEmpty else { return }
        self.historyStore.upsert(
            id: progress.historyID,
            timestamp: progress.historyTimestamp,
            text: progress.actualText,
            isPolished: progress.actualText != progress.originalTranscription
        )
    }

    /// 会话末把累积全文写入系统剪贴板（恢复旧行为）。直接 clear+set，**不还原**——这是与
    /// `TextInserter.insertText`「存→设→粘→还原」相反的一次性「设而不还」，靠时序盖过最后一段插入的
    /// 还原。空 buffer 不写（保护用户原剪贴板、不弹提示）。开关关闭时整体跳过。主线程调用，且必须是
    /// 本会话最后一个剪贴板操作（在 auto-send ↵ 与所有 insertText drain 之后）。
    @MainActor
    private func finalizeSessionClipboard(sessionToken: DictationSessionToken) {
        guard ownsSession(sessionToken) else { return }
        guard copyFullSessionToClipboardOnStop else { return }
        // P3 (D5): the buffer = inserted text + withheld (fallback-card) text, in order.
        let full = sessionClipboardText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !full.isEmpty else { return }   // 空会话不污染原剪贴板、不弹提示
        insertionActions.finalizeClipboard(full)

        // 结束反馈 toast：CaretHUDWindow `.transient`（绝不 `.stall`），≤1 次/会话（结束是单次事件，天然去重）。
        // SF Symbol 回退链 doc.on.clipboard → doc.on.doc → (CaretHUDWindow 内置兜底 text.insert)。
        let charCount = full.count
        let symbol: String
        if NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil) != nil {
            symbol = "doc.on.clipboard"
        } else if NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) != nil {
            symbol = "doc.on.doc"
        } else {
            symbol = "text.insert"   // CaretHUDWindow 仍会再兜底一层，这里显式给出最贴近语义的回退
        }
        // D2: with the capsule on, its 「已插入 N 字 · 全文已复制」 terminal replaces this bubble.
        if !isCapsuleActiveForCurrentSession {
            CaretHUDWindow.shared.show(
                symbolName: symbol,
                text: "已复制全文（\(charCount) 字）",
                subtext: "到目标输入框按 ⌘V 粘贴",
                autoHideAfter: 2.2,
                tintColor: .secondaryLabelColor,   // 中性色：与 stall/failover 的语义色（橙/蓝）区分，避免误读为线路/网络告警
                kind: .transient
            )
        }
        announceAccessibility("已复制全文 \(charCount) 字到剪贴板，可在目标输入框粘贴", priority: .medium)
    }

    /// R4: success feedback for a non-empty insert. Green pulse + "✓ 已转写 N 字" + char tally, and
    /// clears the drop / wrong-mic suspicion (a real insert proves the mic works). Optional segment cue.
    private func reportSuccessfulInsertion(charCount: Int) {
        guard charCount > 0 else { return }
        sessionTranscribedCharCount += charCount
        lastSpeechSegmentAt = ProcessInfo.processInfo.systemUptime
        consecutiveDropCount = 0
        didWarnWrongMicThisSession = false
        // R4 (T4): a real success ends any "有声音却无转写" suspicion — re-arm the latch so a later
        // stall can warn again, and收起 the orange stall HUD ("哦其实接上了"). NOTE: this makes T4's
        // dedup semantics "≤1 次/失灵事件 (re-armed after each success)", NOT "≤1 次/会话" — intentional,
        // so a second genuine stall later in the same session can still warn. (T3 blue failover HUD stays
        // strict ≤1/session via didNoticeFailoverThisSession, which is never re-armed.)
        didNoticeTranscriptionStallThisSession = false
        // Round-3: audio is flowing again → re-arm the device-switch / device-missing HUD latches so a
        // later, separate event can notify once more (≤1 per event, not per session).
        didNoticeDeviceSwitchThisEvent = false
        didNoticeDeviceMissingThisEvent = false
        CaretHUDWindow.shared.hide()  // any prior wrong-mic / stall bubble is now stale
        recordingIndicator.flashSuccess()
        setCapsuleSlotNotice(.transcribed(charCount))
        let feedback = "✓ 已转写 \(charCount) 字"
        flashTransientStatus(feedback)
        announceAccessibility("已转写 \(charCount) 字", priority: .medium)
        if isRecordingCueEnabled && cuePlayer.isAvailable {
            cuePlayer.play(.segmentInserted)
        }
    }

    // MARK: - R4: ledger accounting + retry pump + failover + stall orchestration

    /// Record one ASR terminal outcome into the failure-counter / failover bookkeeping. Success (incl.
    /// successful retry) clears the consecutive counter; a recoverable failure increments it.
    private func recordASROutcome(success: Bool, retryable: Bool) {
        // Single source of truth via the pure helper (unit-pinned by B8-G3): a permanent
        // (non-recoverable) failure neither clears nor increments — switching endpoints can't fix
        // auth/format errors, so we don't let them push us toward failover.
        consecutiveASRFailures = Self.nextConsecutiveFailures(
            current: consecutiveASRFailures, success: success, retryable: retryable)
    }

    /// Enqueue a recoverable failure for background retry (bounded attempts). The segment stays
    /// `failed(retryable:true)` in the ledger (counts as 重试中). No-op when attempts are exhausted.
    private func enqueueRetry(segId: UInt64, route: LedgerRoute, audio: Data, source: TranscriptionSource, attempt: Int, target: InsertionTarget?) {
        guard attempt < Self.maxRetryAttempts, !audio.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = Self.retryBackoffDelay(attempt: attempt, base: Self.retryBackoffBase, cap: Self.retryBackoffCap)
        retryQueue.append(RetryItem(
            segId: segId,
            route: route,
            audio: audio,
            source: source,
            bornGeneration: retryGeneration,
            createdAt: now,
            attempt: attempt,
            nextEarliestAt: now + delay,
            target: target
        ))
    }

    /// Pump due retries (called from the 4s watchdog tick — no dedicated timer). Serial: one item at a
    /// time so re-inserts go through the FIFO insertionQueue in order and never race a new segment.
    private func pumpRetryQueue() {
        guard let sessionToken = currentSessionToken, ownsSession(sessionToken),
              !retryPumpSlot.isOccupied, !retryQueue.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let idx = retryQueue.firstIndex(where: { $0.nextEarliestAt <= now }) else { return }
        var item = retryQueue.remove(at: idx)

        // Staleness fence BEFORE re-sending: a retry born in a prior session, or aged out, is accounted
        // as discarded and never re-typed (防错位插入旧文字).
        if Self.shouldDiscardStaleRetry(
            bornGeneration: item.bornGeneration,
            createdAt: item.createdAt,
            now: now,
            currentRetryGeneration: retryGeneration,
            staleAfter: Self.retryStaleAfter
        ) {
            ledger.markDiscarded(item.segId)
            onStateChanged?()
            return
        }

        let operationToken = makeSessionWorkToken(sessionToken: sessionToken)
        guard retryPumpSlot.begin(operationToken) else { return }
        ledger.markSent(item.segId)
        let hotwordContext = sessionHotwordContext
        let disfluencyEnabled = effectiveRemoveDisfluencies   // snapshot before the await (no drift)
        let disfluencyTerms = sessionDisfluencyProtectedTerms
        let retryAudio = item.audio
        let audioTranscriber = self.audioTranscriber
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishRetryPumpIfOwned(operationToken) }
            do {
                let text = try await Self.withBoundedTimeout(
                    seconds: 12,
                    deadlineScheduler: self.feedbackScheduler
                ) {
                    try await audioTranscriber(retryAudio, 10, hotwordContext)
                }
                guard self.ownsRetryPump(operationToken) else { return }
                let trimmedRaw = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedRaw.isEmpty || self.isHallucination(trimmedRaw) {
                    self.ledger.markEmpty(item.segId)
                    self.recordASROutcome(success: true, retryable: false)  // link works; clear failures
                    self.onStateChanged?()
                    return
                }
                // Hallucination is judged on the raw text; the filter runs after it; emptiness after it.
                let trimmed = Self.applyDisfluencyFilter(trimmedRaw, enabled: disfluencyEnabled, protectedTerms: disfluencyTerms)
                if trimmed.isEmpty {
                    // Only fillers: ASR heard speech and the link is healthy. Silent, no insertion.
                    self.ledger.markEmpty(item.segId, refreshesLinkHealth: true)
                    self.recordASROutcome(success: true, retryable: false)
                    self.noteLinkHealthyWithoutInsertion()
                    self.onStateChanged?()
                    return
                }
                // Re-check staleness AFTER the await: if we've been superseded, account success but
                // do NOT re-insert (would land old text at the current cursor).
                let landNow = ProcessInfo.processInfo.systemUptime
                let stale = Self.shouldDiscardStaleRetry(
                    bornGeneration: item.bornGeneration,
                    createdAt: item.createdAt,
                    now: landNow,
                    currentRetryGeneration: self.retryGeneration,
                    staleAfter: Self.retryStaleAfter
                )
                guard self.ownsRetryPump(operationToken) else { return }
                if stale {
                    self.recordASROutcome(success: true, retryable: false)
                    self.ledger.markDiscarded(item.segId)
                    self.onStateChanged?()
                    return
                }
                // Fresh: re-insert through the serial insertion queue + green pulse (R1 path).
                let actions = self.insertionActions
                let (receipt, _) = await self.enqueueGuardedInsertion(
                    sessionToken: sessionToken,
                    workToken: operationToken,
                    target: item.target,
                    execute: {
                        actions.insertText(trimmed, false)
                    },
                    commit: { [weak self] decision in
                        guard let self else { return }
                        if case .reject(let reason) = decision {
                            self.handleWithheldInsertion(ledgerSegId: item.segId, text: trimmed, reason: reason)
                            return
                        }
                        self.lastTranscription = trimmed
                        self.didInsertTextDuringCurrentSession = true
                        self.appendInsertedToSessionBuffer(trimmed)
                        self.historyStore.add(trimmed, isPolished: false)
                        self.ledger.markSuccess(item.segId, chars: trimmed.count)
                        self.recordASROutcome(success: true, retryable: false)
                        self.reportSuccessfulInsertion(charCount: trimmed.count)
                        self.onStateChanged?()
                    }
                )
                guard receipt.stateCommitted else { return }
            } catch {
                guard self.ownsRetryPump(operationToken) else { return }
                let retryable = ASRService.isRecoverableError(error)
                let nextAttempt = item.attempt + 1
                if retryable && nextAttempt < Self.maxRetryAttempts {
                    // Re-queue (stays 重试中); ledger goes back to failed(retryable) via markFailed.
                    self.ledger.markFailed(item.segId, reason: error.localizedDescription, retryable: true)
                    self.recordASROutcome(success: false, retryable: true)
                    item.attempt = nextAttempt
                    let delay = Self.retryBackoffDelay(attempt: nextAttempt, base: Self.retryBackoffBase, cap: Self.retryBackoffCap)
                    item.nextEarliestAt = ProcessInfo.processInfo.systemUptime + delay
                    self.retryQueue.append(item)
                } else {
                    // Terminal failure: account it as a hard failed segment.
                    self.ledger.markFailed(item.segId, reason: error.localizedDescription, retryable: false)
                    self.recordASROutcome(success: false, retryable: retryable)
                }
                self.onStateChanged?()
            }
        }
    }

    /// Evaluate + perform failover/fail-back (T3), driven by the watchdog tick. While on the fallback,
    /// periodically probes the LOCAL endpoint; once healthy, silently fails back.
    private func evaluateFailoverIfNeeded() {
        guard isRecording, let sessionToken = currentSessionToken, ownsSession(sessionToken),
              !failoverProbeSlot.isOccupied else { return }
        let now = ProcessInfo.processInfo.systemUptime

        if failover.onFallback {
            // Only probe on the interval; otherwise just re-evaluate with the cached (nil) probe.
            guard now - lastPrimaryProbeAt >= Self.primaryProbeInterval else {
                applyFailoverDecision(probeHealthy: nil)
                return
            }
            lastPrimaryProbeAt = now
            let operationToken = makeSessionWorkToken(sessionToken: sessionToken)
            guard failoverProbeSlot.begin(operationToken) else { return }
            let healthChecker = asrHealthChecker
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishFailoverProbeIfOwned(operationToken) }
                let healthy = await healthChecker(LocalASRServiceManager.localBaseURL)
                guard self.ownsFailoverProbe(operationToken), self.isRecording else { return }
                self.applyFailoverDecision(probeHealthy: healthy)
            }
        } else {
            applyFailoverDecision(probeHealthy: nil)
        }
    }

    /// Apply the pure failover decision + the side effects (endpoint swap, revive local, HUD/announce).
    private func applyFailoverDecision(probeHealthy: Bool?) {
        let inputs = FailoverInputs(
            onFallback: failover.onFallback,
            consecutiveFailures: consecutiveASRFailures,
            lastErrorRetryable: true,   // gated by consecutiveASRFailures which only counts recoverable errors
            primaryProbeHealthy: probeHealthy
        )
        switch ASRFailover.decideFailover(inputs, failoverThreshold: Self.failoverThreshold) {
        case .stay:
            break
        case .failoverToFallback:
            performFailover(announce: true)
        case .failBackToPrimary:
            failover.failBackToPrimary()
            consecutiveASRFailures = 0
            onStateChanged?()   // refresh the endpoint menu line; fail-back is otherwise SILENT (no HUD)
        }
    }

    /// Switch to the public fallback + kick a parallel attempt to revive local. `announce == true` shows
    /// the blue "已临时切到公网转写" reassurance HUD (≤1/session); the T4 path passes false to suppress it
    /// (the orange stall HUD already covers the same事件 — no double bubble).
    private func performFailover(announce: Bool) {
        guard !failover.onFallback else { return }
        failover.failoverToFallback()
        consecutiveASRFailures = 0
        // Parallel: try to bring local back so the periodic probe can fail us back later.
        let mgr = localASRServiceManager
        Task { @MainActor in await mgr.startService() }
        if announce { reportFailover() }
        onStateChanged?()
    }

    /// T3 visible reassurance (blue HUD + .medium announce), deduped to once per session.
    private func reportFailover() {
        guard !didNoticeFailoverThisSession else { return }
        didNoticeFailoverThisSession = true
        CaretHUDWindow.shared.show(
            symbolName: "network",   // T3 (蓝, 线路信息) — distinct from T4's回路 symbol (橙, 重试告急)
            text: "已临时切到公网转写",
            subtext: "本地转写恢复后会自动切回",
            autoHideAfter: 4,
            tintColor: .systemBlue
        )
        announceAccessibility("已临时切到公网转写，本地恢复后会自动切回", priority: .medium)
    }

    /// T4: "有声音却无转写" supervisor, driven by the watchdog tick. Mutually exclusive with the R1
    /// wrong-mic (no-speech) warning. On a confirmed stall: trigger failover + re-pump retries + show the
    /// orange L2 HUD, deduped to once per session. First ledger success clears the latch + hides the HUD.
    private func evaluateTranscriptionStallIfRecording() {
        guard isRecording, !isRecoveringAudio, !didNoticeTranscriptionStallThisSession else { return }
        let snap = ledger.snapshot
        let now = ProcessInfo.processInfo.systemUptime
        let heardSpeechRecently = (now - lastSpeechSegmentAt) <= Self.transcriptionStallWindow
        guard Self.shouldSuspectTranscriptionStall(
            now: now,
            isRecording: isRecording,
            heardSpeechRecently: heardSpeechRecently,
            lastSuccessAt: snap.recentSuccessAt,
            sessionStartedAt: recordingSessionStartedAt,
            stallWindow: Self.transcriptionStallWindow
        ) else { return }
        didNoticeTranscriptionStallThisSession = true
        // Connected link failure → switch lines NOW even if single-segment failures haven't hit the
        // threshold (10s of speech with zero success is itself sufficient evidence). Suppress the T3
        // blue HUD — this orange HUD is the single bubble for this same因果.
        if !failover.onFallback {
            performFailover(announce: false)
        }
        // Re-pump any parked retries immediately rather than waiting for the next tick.
        pumpRetryQueue()
        CaretHUDWindow.shared.show(
            symbolName: "arrow.triangle.2.circlepath",
            text: "转写连不上，正在切换线路…",
            subtext: "录音没丢，正在自动重试",
            autoHideAfter: 6,
            tintColor: .systemOrange,
            kind: .stall   // sticky: a hybrid provisional update must NOT erase this — only success收起
        )
        announceAccessibility("转写连不上，正在切换线路并重试，录音没有丢失", priority: .high)
        onStateChanged?()
    }

    // MARK: - R2: hybrid commit / provisional feedback

    /// A hybrid Layer B commit succeeded. One commit == one Round-1 "successful insertion": reuse the
    /// exact green-pulse / "✓ 已转写 N 字" / segmentInserted cue / counter-reset / .medium announcement
    /// path (`reportSuccessfulInsertion`), then leave the provisional phase so the next utterance
    /// starts from the red-breathing standby (the green pulse already overrides the blue phase).
    private func reportSegmentCommitted(charCount: Int) {
        hybridInProvisionalPhase = false
        recordingIndicator.exitProvisionalPhase()
        reportSuccessfulInsertion(charCount: charCount)
    }

    /// First Layer A output for the current utterance: switch the indicator to the continuous blue
    /// "provisional" phase (decoupled from the diff — never flashes per re-transcribe) and soft-reset
    /// the wrong-mic timer (provisional output proves we heard valid speech). No statusText / no
    /// announcement / no segment count — it isn't a commit.
    private func reportProvisionalUpdated() {
        if !hybridInProvisionalPhase {
            hybridInProvisionalPhase = true
            recordingIndicator.enterProvisionalPhase()
        }
        // Soft-reset wrong-mic suspicion: we heard the user even though nothing is committed yet.
        lastSpeechSegmentAt = ProcessInfo.processInfo.systemUptime
        consecutiveDropCount = 0
        didWarnWrongMicThisSession = false
        // Clear a transient wrong-mic bubble, but NEVER erase a T4 stall HUD — that one is the主反馈
        // for the exact hybrid scenario (Layer A暂定 ok + Layer B commit持续失败) and must stay visible
        // until a real success收起 it (G1: provisional cadence ≪ 6s autoHide would otherwise blink it out).
        CaretHUDWindow.shared.hide(unless: .stall)
    }

    /// Layer A returned speech that the disfluency filter removed entirely (e.g. 「呃，」): nothing new is
    /// shown, so do NOT enter the blue provisional phase or touch the HUD — only record that we heard
    /// valid speech (same wrong-mic soft reset as `reportProvisionalUpdated`).
    private func noteHeardSpeechWithoutProvisional() {
        lastSpeechSegmentAt = ProcessInfo.processInfo.systemUptime
        consecutiveDropCount = 0
        didWarnWrongMicThisSession = false
    }

    /// An ASR result came back (link healthy) but was only fillers, so nothing is inserted. Does the
    /// link-recovery half of `reportSuccessfulInsertion` — re-arm the T4 stall latch and the device
    /// latches, and收起 a stale 「转写连不上」 HUD — without green pulse, status text, announcement or char
    /// tally. Only the disfluency filtered-to-empty branches call it; baseline paths are unchanged.
    private func noteLinkHealthyWithoutInsertion() {
        didNoticeTranscriptionStallThisSession = false
        didNoticeDeviceSwitchThisEvent = false
        didNoticeDeviceMissingThisEvent = false
        CaretHUDWindow.shared.hide(kind: .stall)
    }

    /// Hybrid Layer B commit failed/empty: the provisional text was already accepted as-is by the
    /// controller (no backspaces — non-destructive floor). Reuse Round 1's orange/yellow warning pulse
    /// + failure announcement; leave the provisional phase.
    private func reportHybridCommitFailed(empty: Bool) {
        hybridFailedSegmentCount += 1
        hybridInProvisionalPhase = false
        recordingIndicator.exitProvisionalPhase()
        recordingIndicator.flashWarning(color: empty ? .systemYellow : .systemOrange)
        announceAccessibility(empty ? "没识别到内容" : "转写失败，继续监听中", priority: empty ? .medium : .high)
        onStateChanged?()
    }

    /// Pure decision (unit-testable): is a hybrid Layer A result stale and must be discarded?
    /// A result is stale when the generation it was issued under no longer matches the current one
    /// (a newer A superseded it, or Layer B committed and bumped the generation).
    nonisolated static func isStaleHybridResult(resultGen: UInt64, currentGen: UInt64) -> Bool {
        resultGen != currentGen
    }

    /// Pure decision (unit-testable): may a Layer B commit/accept handler still act on the controller's
    /// provisional region? A B task captures the `hybridCommitEpoch` it was dispatched under; by the time
    /// its ASR returns, a NEWER utterance may have started (next `dispatchLayerB` / stop drain bumped the
    /// epoch) and already written its own provisional draft via Layer A. In that case the stale B must NOT
    /// `commit`/`acceptProvisionalAsIs` — doing so would diff its final text against, or clear, the WRONG
    /// (next) utterance's provisional. `true` only when the captured epoch is still the latest one.
    nonisolated static func hybridCommitOwnsProvisional(commitEpoch: UInt64, currentEpoch: UInt64) -> Bool {
        commitEpoch == currentEpoch
    }

    private func isHybridResultFresh(_ gen: UInt64) -> Bool {
        !Self.isStaleHybridResult(resultGen: gen, currentGen: hybridGeneration)
    }

    // MARK: - R2: hybrid Layer A / Layer B dispatch

    /// Layer A: re-transcribe the current accumulated utterance, then minimal-diff the provisional
    /// region to the new hypothesis. Natural throttle = in-flight suppression (never stack a 2nd A) +
    /// "no new audio" skip; Layer A is NEVER cancelled mid-flight (cancelling a request whose keystrokes
    /// might be landing would desync the controller's provisional string). Stale results are discarded
    /// by generation. Never preempts Layer B. Failures are SILENT (no status / error count / no change).
    private func dispatchLayerA(sessionToken: DictationSessionToken) {
        // R3 (H1/H2 commit-only): once intervened-latched or Electron-degraded, stop emitting provisional
        // previews entirely — without backspace ability the preview can only accrete noise. Only Layer B
        // final text lands (a clean append into the current cursor). See interaction §2.4 / §4.2.
        guard !userInterventionLatched, !hybridCommitOnlyDegrade else { return }
        // P3: never type a preview into a password field (Secure Input in the frontmost app).
        if case .reject(.secureInput) = InsertionTargetGuard.decide(
            bound: nil,
            current: insertionTargetProvider.currentTarget(),
            secureInput: insertionTargetProvider.secureInputState()
        ) { return }
        guard ownsSession(sessionToken), isRecording, transcriptionMode == .hybrid,
              !layerAInFlight,                                    // in-flight suppression
              let recorder = audioRecorder as? AudioRecorder,
              let controller = provisionalController else { return }
        // Snapshot the accumulated utterance (does NOT clear). Below-threshold fragments → skip.
        guard let wav = recorder.snapshotCurrentUtterancePCM() else { return }
        // No new audio since the last Layer A → skip (re-transcribing the same audio is wasteful and
        // can introduce hallucination on a stalled buffer).
        guard wav.count > lastLayerASnapshotBytes else { return }
        lastLayerASnapshotBytes = wav.count

        layerAInFlight = true
        let gen = hybridGeneration   // bound to this request; same within one utterance (A overwrites A)
        let hotwordContext = sessionHotwordContext
        // Same snapshot as Layer B (see dispatchLayerB) — A/B must filter identically.
        let disfluencyEnabled = effectiveRemoveDisfluencies
        let disfluencyTerms = sessionDisfluencyProtectedTerms
        let audioTranscriber = self.audioTranscriber   // live default = ASRService.transcribe (same call)
        layerATask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.ownsSession(sessionToken) {
                    self.layerAInFlight = false
                }
            }
            do {
                let text = try await Self.withBoundedTimeout(seconds: Self.hybridLayerATimeout) {
                    try await audioTranscriber(wav, Self.hybridLayerAASRTimeout, hotwordContext)
                }
                self.applyLayerAHypothesis(
                    text,
                    gen: gen,
                    sessionToken: sessionToken,
                    controller: controller,
                    disfluencyEnabled: disfluencyEnabled,
                    disfluencyTerms: disfluencyTerms
                )
            } catch {
                // Layer A failure: silent. Next tick re-tries naturally. Layer B is the correctness floor.
                return
            }
        }
    }

    /// Layer A result → provisional region (after the ASR await). C3: re-checks the cancel fence, Secure
    /// Input and the region's app right before typing; refused → the provisional is not advanced.
    private func applyLayerAHypothesis(
        _ text: String,
        gen: UInt64,
        sessionToken: DictationSessionToken,
        controller: ProvisionalTextController,
        disfluencyEnabled: Bool,
        disfluencyTerms: DisfluencyFilter.ProtectedTerms
    ) {
        guard ownsSession(sessionToken), isHybridResultFresh(gen), !sessionCancelRequested else { return }
        let currentTarget = insertionTargetProvider.currentTarget()
        guard Self.provisionalEditAllowed(
            provisionalTargetPID: controller.provisional.isEmpty ? nil : provisionalTargetPID,
            current: currentTarget,
            secureInput: insertionTargetProvider.secureInputState()
        ) else { return }
        switch Self.hybridProvisionalDecision(
            raw: text,
            filterEnabled: disfluencyEnabled,
            protectedTerms: disfluencyTerms
        ) {
        case .skipASREmpty:
            // Empty / hallucinated hypothesis: ignore silently (baseline — no wrong-mic stamp).
            return
        case .skipFiltered:
            // Everything was filler: keep the current provisional (never backspace it to "").
            noteHeardSpeechWithoutProvisional()
            return
        case .update(let preview):
            if controller.provisional.isEmpty {
                provisionalTargetPID = currentTarget?.pid   // a new region opens here
            }
            controller.updateProvisional(to: preview)
            reportProvisionalUpdated()
            repositionRecordingIndicatorIfVisible()   // throttled in the dot
        }
    }

    /// Layer B: the utterance reached commit. Invalidate any in-flight A by bumping the generation
    /// (its result is then discarded before applying keystrokes — no mid-flight cancel), then serially
    /// (after the previous commit) transcribe the whole utterance and commit the provisional region to
    /// the final text. Failure/empty → accept provisional as-is (no backspaces).
    private func dispatchLayerB(_ wav: Data, sessionToken: DictationSessionToken, target suppliedTarget: InsertionTarget? = nil) {
        guard ownsSession(sessionToken), let controller = provisionalController else { return }
        // P3 (§3.1): the utterance belongs to the app in front when it was completed.
        let boundTarget = suppliedTarget ?? insertionTargetProvider.currentTarget()
        let targetProvider = insertionTargetProvider
        // R4 (B1): an utterance was captured (commit attempt) → authoritatively mark "heard speech" at
        // CAPTURE time, independent of whether this commit's ASR succeeds. Layer A stamps too via
        // reportProvisionalUpdated, but a commit can arrive even when Layer A never produced provisional;
        // stamping here keeps T4 (segments produced + zero success → stall) vs R1 (no segments → wrong-mic)
        // orthogonal in the pure-commit / hybrid stall scenario.
        lastSpeechSegmentAt = ProcessInfo.processInfo.systemUptime
        // Utterance boundary: bump the generation so any in-flight / late Layer A is discarded by the
        // isHybridResultFresh gate before it can apply keystrokes (no mid-flight cancel — see dispatchLayerA).
        hybridGeneration &+= 1
        lastLayerASnapshotBytes = 0   // next utterance's Layer A starts fresh

        // Per-commit epoch: bind THIS commit to the current utterance. While this B awaits the previous B
        // and then its own ASR, the NEXT utterance may bump the epoch again and Layer A may already have
        // written the next utterance's provisional draft. We capture `myEpoch` and, before any commit/accept
        // that touches the provisional region, verify we still own it (`hybridCommitOwnsProvisional`).
        hybridCommitEpoch &+= 1
        let myEpoch = hybridCommitEpoch

        // R4 (T1/T5): account this Layer B commit in the ledger (open + sent). Layer A is NOT accounted
        // (provisional preview, not a终态). Stamped success/empty/failed in the handlers below.
        let segId = ledger.openSegment(route: .hybridCommit)
        ledger.markSent(segId)

        let pendingB = layerBTask   // previous commit must land before this one (sentence order)
        let hotwordContext = sessionHotwordContext
        // Same snapshot as Layer A (see dispatchLayerA) — A/B must filter identically.
        let disfluencyEnabled = effectiveRemoveDisfluencies
        let disfluencyTerms = sessionDisfluencyProtectedTerms
        let audioTranscriber = self.audioTranscriber   // live default = ASRService.transcribe (same call)
        let producerFence = sessionProducerFence
        layerBTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let pendingB { _ = await pendingB.value }
            guard self.ownsSession(sessionToken) else { return }
            // Round 2: a Layer B still queued behind an earlier one when Esc arrived sends no ASR request.
            guard !self.sessionCancelRequested, producerFence?.isValid != false else {
                self.ledger.markDiscarded(segId)
                return
            }
            // Re-check ownership AFTER draining the previous commit: a newer utterance may have started
            // while we waited. If we no longer own the provisional, the latest B will handle it — abandon
            // our wind-down so we never clear/commit onto the next utterance's draft.
            let stillOwnsAfterDrain = Self.hybridCommitOwnsProvisional(commitEpoch: myEpoch, currentEpoch: self.hybridCommitEpoch)
            do {
                let rawFinalText = try await Self.withBoundedTimeout(seconds: Self.hybridLayerBTimeout) {
                    try await audioTranscriber(wav, Self.hybridLayerBASRTimeout, hotwordContext)
                }
                // Ownership must hold at COMMIT time too (ASR may have run long enough for a new utterance).
                guard self.ownsSession(sessionToken) else { return }
                // C6: a cancel arrived while this ASR ran — nothing of it is published (no card either).
                guard !self.sessionCancelRequested else {
                    self.ledger.markDiscarded(segId)
                    return
                }
                guard stillOwnsAfterDrain,
                      Self.hybridCommitOwnsProvisional(commitEpoch: myEpoch, currentEpoch: self.hybridCommitEpoch) else {
                    // D6: the user switched apps while this utterance's provisional was empty — the final
                    // text must not be lost: it goes to the fallback card instead of being discarded.
                    if let switchedTo = self.hybridWithheldEpochs[myEpoch],
                       case .commit(let cleaned) = Self.hybridCommitDecision(
                        raw: rawFinalText,
                        filterEnabled: disfluencyEnabled,
                        protectedTerms: disfluencyTerms
                       ) {
                        self.handleWithheldInsertion(
                            ledgerSegId: segId,
                            text: cleaned,
                            reason: .targetChanged(from: boundTarget ?? .unknown, to: switchedTo ?? .unknown)
                        )
                    } else {
                        self.ledger.markDiscarded(segId)   // superseded — account, don't leave in-flight
                    }
                    return
                }
                let finalText: String
                switch Self.hybridCommitDecision(
                    raw: rawFinalText,
                    filterEnabled: disfluencyEnabled,
                    protectedTerms: disfluencyTerms
                ) {
                case .acceptProvisionalASREmpty:
                    // Empty/hallucinated final: provisional text (if any) is already on screen as an
                    // accomplished fact — accept it as-is and treat it like a committed insertion so
                    // stop-time auto-send / history stay consistent (Interaction G1/G2).
                    self.finalizeProvisionalAsCommitted(controller: controller)
                    self.ledger.markEmpty(segId)
                    self.recordASROutcome(success: true, retryable: false)  // ASR responded → link healthy
                    self.reportHybridCommitFailed(empty: true)
                    return
                case .acceptProvisionalFiltered:
                    // Final was only fillers: accept the (already filtered) provisional as-is — no yellow
                    // pulse, no failed-segment count. The link is healthy. A non-empty provisional stays
                    // on screen as the committed text, so it gets the normal commit feedback (green pulse
                    // + 已定稿 count); an empty one is silent.
                    let accepted = controller.provisional
                    self.finalizeProvisionalAsCommitted(controller: controller)
                    self.ledger.markEmpty(segId, refreshesLinkHealth: true)
                    self.recordASROutcome(success: true, retryable: false)
                    self.noteLinkHealthyWithoutInsertion()
                    switch Self.hybridFilteredAcceptFeedback(acceptedProvisional: accepted) {
                    case .committed:
                        self.hybridCommittedSegmentCount += 1
                        self.reportSegmentCommitted(charCount: accepted.count)
                    case .silent:
                        self.hybridInProvisionalPhase = false
                        self.recordingIndicator.exitProvisionalPhase()
                    }
                    self.onStateChanged?()
                    return
                case .commit(let cleaned):
                    finalText = cleaned
                }
                // P3 (§3.4): judge the target right before the commit keystrokes (MainActor; the
                // controller's keystrokes are queued — a millisecond window is accepted, no sink re-check).
                let decision = InsertionTargetGuard.decide(
                    bound: boundTarget,
                    current: targetProvider.currentTarget(),
                    secureInput: targetProvider.secureInputState()
                )
                if case .reject(let reason) = decision {
                    // Whatever provisional is still on screen in the original app stays there as a fact
                    // (history / sessionInsertedText keep it). Round 2: in the session clipboard the
                    // complete final text of the SAME utterance replaces the provisional's contribution
                    // (「你好」 + 「你好世界」 must not become 「你好你好世界」).
                    let promoted = controller.provisional
                    if !promoted.isEmpty {
                        self.finalizeProvisionalAsCommitted(controller: controller)
                    }
                    self.hybridInProvisionalPhase = false
                    self.recordingIndicator.exitProvisionalPhase()
                    self.handleWithheldInsertion(
                        ledgerSegId: segId,
                        text: finalText,
                        reason: reason,
                        replacingClipboardSuffix: promoted
                    )
                    return
                }
                self.lastInsertedTargetPID = targetProvider.currentTarget()?.pid
                self.provisionalTargetPID = nil
                controller.commit(finalText)
                self.repositionRecordingIndicatorIfVisible()   // throttled in the dot
                self.lastTranscription = finalText
                self.didInsertTextDuringCurrentSession = true
                self.appendInsertedToSessionBuffer(finalText)   // hybrid Layer B 定稿计入（蓝色暂定不计）
                self.historyStore.add(finalText, isPolished: false)
                self.hybridCommittedSegmentCount += 1
                self.ledger.markSuccess(segId, chars: finalText.count)
                self.recordASROutcome(success: true, retryable: false)
                self.reportSegmentCommitted(charCount: finalText.count)
                self.onStateChanged?()
            } catch {
                // Commit ASR failed: accept provisional as current (never backspace text the user saw),
                // and — like a successful commit — count it as inserted + log to history, because the
                // user already sees this text (Interaction G1/G2). Guarded by epoch ownership.
                guard self.ownsSession(sessionToken) else { return }
                guard !self.sessionCancelRequested, stillOwnsAfterDrain,
                      Self.hybridCommitOwnsProvisional(commitEpoch: myEpoch, currentEpoch: self.hybridCommitEpoch) else {
                    self.ledger.markDiscarded(segId)
                    return
                }
                self.finalizeProvisionalAsCommitted(controller: controller)
                // R4 (T5): account the commit failure into the ledger so it surfaces in the diagnostic
                // line + feeds the failover counter. We do NOT enqueue a text-reinserting retry here:
                // the provisional floor already placed this text at the cursor (finalizeProvisionalAsCommitted),
                // so re-typing on a later retry would duplicate. The watchdog's failover/stall machinery
                // still kicks in off the consecutive-failure counter.
                let retryable = ASRService.isRecoverableError(error)
                self.ledger.markFailed(segId, reason: error.localizedDescription, retryable: false)
                self.recordASROutcome(success: false, retryable: retryable)
                self.reportHybridCommitFailed(empty: false)
            }
        }
    }

    /// Layer B failure wind-down: the provisional text already shown at the cursor is an accomplished
    /// fact. Promote it to a committed insertion — read it BEFORE `acceptProvisionalAsIs()` clears the
    /// controller, then (if non-empty) mark the session as having inserted text, update `lastTranscription`,
    /// and log to history so stop-time auto-send finds it and the history panel isn't missing it. Caller
    /// must have verified epoch ownership.
    private func finalizeProvisionalAsCommitted(controller: ProvisionalTextController) {
        let accepted = controller.provisional
        let regionPID = provisionalTargetPID
        controller.acceptProvisionalAsIs()
        provisionalTargetPID = nil
        guard !accepted.isEmpty else { return }
        // C5: the promoted text is an insertion into the app the region was typed into; record it so the
        // auto-send guard compares against it (unknown region target → nil, auto-send then refuses
        // whenever the frontmost app is readable).
        self.lastInsertedTargetPID = regionPID
        self.lastTranscription = accepted
        self.didInsertTextDuringCurrentSession = true
        self.appendInsertedToSessionBuffer(accepted)   // 已显示在光标上的暂定被定为既成事实，计入会话剪贴板累积
        self.historyStore.add(accepted, isPolished: false)
    }

    /// Silero hybrid: the utterance reached commit but the recorder gated the audio out, so no Layer B
    /// follows. Close the utterance anyway, like a Layer B whose ASR came back empty but without a request:
    /// bump the generation (late Layer A results are discarded), reset the Layer A snapshot baseline (the
    /// next utterance's buffer starts from zero bytes — a stale baseline would skip its Layer A until it
    /// outgrew the previous one), take a new commit epoch, and — after any earlier commit lands (sentence
    /// order) — accept the provisional text already on screen as committed. Never backspaces.
    private func handleHybridUtteranceDiscarded(sessionToken: DictationSessionToken) {
        guard ownsSession(sessionToken), let controller = provisionalController else { return }
        hybridGeneration &+= 1
        lastLayerASnapshotBytes = 0
        hybridCommitEpoch &+= 1
        let myEpoch = hybridCommitEpoch
        let pendingB = layerBTask
        layerBTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let pendingB { _ = await pendingB.value }
            guard self.ownsSession(sessionToken),
                  Self.hybridCommitOwnsProvisional(commitEpoch: myEpoch, currentEpoch: self.hybridCommitEpoch) else { return }
            let accepted = controller.provisional
            self.finalizeProvisionalAsCommitted(controller: controller)
            switch Self.hybridFilteredAcceptFeedback(acceptedProvisional: accepted) {
            case .committed:
                self.hybridCommittedSegmentCount += 1
                self.reportSegmentCommitted(charCount: accepted.count)
            case .silent:
                self.hybridInProvisionalPhase = false
                self.recordingIndicator.exitProvisionalPhase()
            }
            self.onStateChanged?()
        }
    }

    // MARK: - R3: cursor-correction safety (H1 intervention / H2 Electron / H3 app switch)

    /// Pure decision (§4.3, unit-testable): is the frontmost app one whose CGEvent injection is
    /// unreliable enough that we must NOT backspace (Electron / CEF shells)? Conservative: prefer
    /// over-matching (a false positive only degrades to safe commit-only; a false negative could mangle
    /// text). nil bundle id (couldn't read frontmost) → false (kept native; intervention/H4 still guard).
    nonisolated static func isCommitOnlyTarget(bundleIdentifier: String?) -> Bool {
        guard let id = bundleIdentifier?.lowercased() else { return false }
        return Self.commitOnlyBundlePrefixes.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// Known Electron / unreliable-injection bundle id prefixes (lowercased). `com.electron.` wildcards
    /// generic Electron shells. List is intentionally extensible — over-judging is the safe direction.
    nonisolated static let commitOnlyBundlePrefixes: [String] = [
        "com.microsoft.vscode", "com.microsoft.vscodeinsiders",
        "com.tinyspeck.slackmacgap",      // Slack
        "com.hnc.discord",                // Discord
        "com.github.atom", "com.figma.desktop",
        "notion.id", "md.obsidian", "com.electron",
        "com.microsoft.teams2", "com.openai.chat"
    ]

    /// R3 (H1): user typed/clicked while the provisional region was live. Promote what's already shown to
    /// a committed insertion (non-destructive — never backspace text the user saw or their new input),
    /// then hard-abort in-flight Layer A/B and latch commit-only for the rest of the session. Recording
    /// continues; the next utterance starts from a clean boundary in commit-only sub-mode.
    @MainActor
    private func handleUserInterventionDuringHybrid() {
        if !isRecording && isStopInFlight {
            // C2: during the stop flow only latch "the region may have moved" — no promotion here (the
            // stop flow owns the wind-down); a later Esc then keeps the text instead of backspacing.
            if provisionalController?.provisional.isEmpty == false { provisionalOwnershipLost = true }
            return
        }
        guard isRecording, transcriptionMode == .hybrid,
              let controller = provisionalController,
              !userInterventionLatched else { return }
        userInterventionLatched = true
        // Promote any visible provisional to history/lastTranscription BEFORE bumping gen/epoch.
        finalizeProvisionalAsCommitted(controller: controller)   // internally acceptProvisionalAsIs (no backspace)
        controller.canCorrect = false                            // latch: this session never backspaces again
        hardAbortCurrentProvisional()                            // abandon in-flight A/B + exit blue phase
    }

    /// R3 (H3): frontmost app changed mid-recording. The current provisional text physically stays in
    /// the OLD app → promote it in place (NEVER backspace; the caret is already in the new app), reset the
    /// baseline, then re-evaluate commit-only degrade for the NEW app. Also drives the one-time Electron
    /// downgrade HUD. Ignores activations of our own app (e.g. user clicked the menu bar).
    @objc private func handleFrontmostAppChangedDuringHybrid(_ note: Notification) {
        let newApp = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
                      ?? NSWorkspace.shared.frontmostApplication
        handleFrontmostAppChange(
            bundleIdentifier: newApp?.bundleIdentifier,
            target: newApp.map(FrontmostAppTracker.target(for:))
        )
    }

    private func handleFrontmostAppChange(bundleIdentifier newBundleId: String?, target newTarget: InsertionTarget?) {
        // Our own activation isn't a "switch away" — don't reset the provisional.
        if let bid = newBundleId, bid == Bundle.main.bundleIdentifier { return }
        if !isRecording && isStopInFlight {
            // C2: see handleUserInterventionDuringHybrid — latch only.
            if provisionalController?.provisional.isEmpty == false { provisionalOwnershipLost = true }
            return
        }
        guard isRecording, transcriptionMode == .hybrid, let controller = provisionalController else { return }

        // 1) Promote the old app's provisional in place (history/send stay consistent), then hard-abort.
        if !controller.provisional.isEmpty {
            finalizeProvisionalAsCommitted(controller: controller)
            hardAbortCurrentProvisional()
        } else {
            // D6 (narrowed H3): nothing on screen yet (commit-only, or Layer A had no output). Drop any
            // in-flight Layer A and close the utterance, but keep the in-flight Layer B alive: its final
            // text is routed to the fallback card (`hybridWithheldEpochs`) instead of being lost.
            hybridWithheldEpochs[hybridCommitEpoch] = newTarget
            hybridGeneration &+= 1
            hybridCommitEpoch &+= 1
            layerATask?.cancel(); layerATask = nil
            layerAInFlight = false
            lastLayerASnapshotBytes = 0
            controller.acceptProvisionalAsIs()
            hybridInProvisionalPhase = false
            recordingIndicator.exitProvisionalPhase()
            onStateChanged?()
        }

        // 2) Re-evaluate commit-only degrade for the new app. Intervention latch keeps it pinned on.
        let electron = Self.isCommitOnlyTarget(bundleIdentifier: newBundleId)
        hybridCommitOnlyDegrade = electron
        controller.canCorrect = !(userInterventionLatched || electron)
        if electron { maybeNoticeElectronDowngrade(bundleId: newBundleId) }
    }

    /// R3: hard-abort the current provisional non-destructively — accept what's shown as-is (no
    /// backspace), invalidate every in-flight Layer A/B by bumping both staleness counters, and exit the
    /// blue provisional phase WITHOUT a green pulse (H1/H3 are "early collapse", not a clean commit).
    /// Idempotent: a second call on an already-empty provisional just re-bumps (harmless). Cancelling
    /// layerATask is safe here because we already accepted the provisional — residual keystrokes just
    /// append (the controller no longer diffs against them), see §6.1.
    @MainActor
    private func hardAbortCurrentProvisional() {
        hybridGeneration &+= 1     // in-flight Layer A result discarded by isHybridResultFresh
        hybridCommitEpoch &+= 1    // in-flight Layer B loses ownership and abandons its wind-down
        layerATask?.cancel(); layerATask = nil
        layerBTask?.cancel(); layerBTask = nil
        layerAInFlight = false
        lastLayerASnapshotBytes = 0
        provisionalController?.acceptProvisionalAsIs()   // no backspace; provisional already promoted by caller
        hybridInProvisionalPhase = false
        recordingIndicator.exitProvisionalPhase()        // blue → red breathing; NO green pulse (UI §1.1)
        onStateChanged?()
    }

    /// R3 (H2 UI, §2.3): one-time-per-session-per-bundleId neutral notice that실시간 correction isn't
    /// available in this app and transcription has degraded to commit-only. HUD + a single `.low`
    /// VoiceOver announcement share the same dedup set (so they fire together or not at all).
    @MainActor
    private func maybeNoticeElectronDowngrade(bundleId: String?) {
        guard let bundleId, !downgradeNoticedBundleIds.contains(bundleId) else { return }
        downgradeNoticedBundleIds.insert(bundleId)
        CaretHUDWindow.shared.show(
            symbolName: "wand.and.rays.inverse",
            text: "此 App 不支持实时校正",
            subtext: "已切换为整段插入，转写照常",
            autoHideAfter: 4,
            tintColor: .secondaryLabelColor   // neutral/info — NOT the orange warning tint
        )
        announceAccessibility("此 App 不支持实时校正，已改为整段插入", priority: .low)
    }

    /// R3: detach all hybrid-session safety hooks (intervention side-channel + frontmost-app observer)
    /// and clear the per-session safety latches. Called from EVERY hybrid teardown path (stop / cleanup
    /// / forceReset) so no observer/closure outlives the session. Idempotent (removeObserver + nil are
    /// safe to repeat).
    @MainActor
    private func teardownHybridSafetyHooks() {
        NSWorkspace.shared.notificationCenter.removeObserver(
            self, name: NSWorkspace.didActivateApplicationNotification, object: nil)
        hotkeyManager.onUserIntervention = nil
        hotkeyManager.isProvisionalActiveProvider = nil
        userInterventionLatched = false
        hybridCommitOnlyDegrade = false
        downgradeNoticedBundleIds.removeAll()
    }

    /// Set a transient status line that auto-falls-back after 1.5s — but only if it hasn't since been
    /// overwritten by a newer status (so we never clobber a fresher message).
    private func flashTransientStatus(_ text: String) {
        statusText = text
        lastTranscriptionFeedback = text
        pendingSuccessStatusText = text
        onStateChanged?()
        let captured = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            guard self.pendingSuccessStatusText == captured, self.statusText == captured else { return }
            self.pendingSuccessStatusText = nil
            self.statusText = self.isRecording ? self.listeningStatusText : "待命"
            self.onStateChanged?()
        }
    }

    func updateHotkeyPreset(_ newPreset: HotkeyPreset) {
        guard !isSessionConfigurationLocked else { return }
        guard hotkeyPreset != newPreset else { return }
        hotkeyPreset = newPreset
        UserDefaults.standard.set(newPreset.rawValue, forKey: DefaultsKeys.hotkeyPreset)
        withMainThreadHotkeyManager {
            hotkeyManager.updateConfiguration(newPreset)
        }
        onStateChanged?()
    }

    enum AudioStartTimeoutDisposition: Equatable, Sendable {
        case meetingProtected
        case relaunchScheduled
        case manualReopen
    }

    nonisolated static func audioStartFeedbackSpec(
        for result: ContinuousAudioStartResult,
        timeoutDisposition: AudioStartTimeoutDisposition = .manualReopen
    ) -> AudioSessionFeedbackSpec? {
        let title: String
        let detail: String
        let status: String
        let inputLine: String?
        switch result {
        case .failed(.permissionDenied):
            title = "未获麦克风权限"
            detail = "录音未开始，请在系统设置中允许访问"
            status = "未获麦克风权限，录音未开始"
            inputLine = "输入：麦克风权限未授权"
        case .failed(.noInputDevice):
            title = "没有可用的输入设备"
            detail = "录音未开始，请连接麦克风"
            status = "没有可用的输入设备，录音未开始"
            inputLine = "输入：未检测到麦克风"
        case .failed(.invalidInputFormat):
            title = "输入格式不可用"
            detail = "录音未开始，请检查系统输入设置"
            status = "输入格式不可用，录音未开始"
            inputLine = "输入：设备格式暂不可用"
        case .failed(.deviceBindingFailed):
            title = "无法切换到输入设备"
            detail = "录音未开始，请检查系统输入设置"
            status = "无法切换到输入设备，录音未开始"
            inputLine = "输入：设备切换失败"
        case .failed(.inputStreamNotReady):
            title = "麦克风未就绪"
            detail = "录音未开始，请检查输入设备或系统输入设置"
            status = "麦克风未返回音频，录音未开始"
            inputLine = "输入：麦克风未返回音频"
        case .failed(.engineStartFailed):
            title = "无法启动麦克风"
            detail = "录音未开始，可以稍后重试"
            status = "无法启动麦克风，录音未开始"
            inputLine = "输入：音频引擎启动失败"
        case .timedOut:
            title = "麦克风准备超时"
            inputLine = "输入：音频系统未响应"
            switch timeoutDisposition {
            case .meetingProtected:
                detail = "录音未开始；会议录音中未自动重启"
                status = "麦克风准备超时，录音未开始；会议录音中未自动重启"
            case .relaunchScheduled:
                detail = "录音未开始；Voice2Text 正在重新启动"
                status = "麦克风准备超时，录音未开始；Voice2Text 正在重新启动"
            case .manualReopen:
                detail = "录音未开始；请重新打开 Voice2Text"
                status = "麦克风准备超时，录音未开始；请重新打开 Voice2Text"
            }
        case .busy, .workerPoisoned:
            title = "音频系统仍在清理"
            detail = "录音未开始，请稍后重试"
            status = "音频系统仍在清理，录音未开始"
            inputLine = "输入：等待上次音频操作结束"
        case .cancelled:
            title = "已取消麦克风启动"
            detail = "录音未开始"
            status = "已取消麦克风启动"
            inputLine = nil
        case .started:
            return nil
        }

        let symbolName: String
        if result == .cancelled {
            symbolName = "xmark.circle"
        } else if result == .failed(.inputStreamNotReady) {
            symbolName = "mic.slash"
        } else {
            symbolName = "exclamationmark.triangle"
        }

        return AudioSessionFeedbackSpec(
            symbolName: symbolName,
            title: title,
            detail: detail,
            statusText: status,
            tooltipText: "Voice2Text\n\(status)\n\(detail)",
            inputMenuLine: inputLine,
            accessibilityAnnouncement: "\(title)，\(detail)"
        )
    }

    private func applyAudioStartFeedback(
        _ result: ContinuousAudioStartResult,
        timeoutDisposition: AudioStartTimeoutDisposition = .manualReopen,
        showHUD: Bool = true
    ) {
        guard let spec = Self.audioStartFeedbackSpec(
            for: result,
            timeoutDisposition: timeoutDisposition
        ) else { return }
        lastAudioStartFeedback = spec
        statusText = spec.statusText
        // D2: with the capsule on, a user-cancelled start is shown by the capsule's 「已取消」 terminal,
        // not a second caret bubble. Status line, tooltip and announcement are unchanged.
        if showHUD {
            audioFeedbackPresenter.show(spec, kind: .transient)
        }
        audioFeedbackPresenter.announce(spec.accessibilityAnnouncement, priority: .high)
        print("[App] Failed to enter listening mode: \(result)")
    }

    func startListening(mode: SessionAIPolishMode = .followGlobalPreference, longOptionPressID: UUID? = nil) async {
        guard !isStarting, !isRecording, !isStopInFlight, !isAudioUnavailable, !isRelaunchPending else {
            return
        }
        let operationID = nextLifecycleID()
        audioStartGeneration &+= 1
        let generation = audioStartGeneration
        activeStartOperationID = operationID
        sessionLongOptionPressID = longOptionPressID
        // P1: a new session replaces any terminal still on the capsule; snapshot 「录音指示」 (D3).
        setSessionOutcome(nil)
        capsuleSlotNotice = nil
        startupFeedbackSlow = false
        dictationIndicatorStyle = indicatorStyleProvider()
        // Caret dot: wake the frontmost Electron / Chromium app now so its 60 ms–2 s warm-up overlaps
        // mic startup. Wake write only; nothing is drawn. Skipped when the dot is gated off.
        if !RuntimeEnvironment.isRunningTests,
           dictationIndicatorStyle.showsCaretDot || meetingRecordingProvider() {
            CaretLocator.shared.prewarm()
        }
        // P2 (D10): a meeting recording at session start → no Esc tap for this session.
        sessionEscAllowed = !meetingRecordingProvider()
        escTapInstallFailed = false
        dictationSessionSerial &+= 1
        isStarting = true
        activeInputDevice = nil
        lastAudioStartFeedback = nil
        statusText = "正在准备麦克风…"
        onStateChanged?()

        let startupSpec = AudioSessionFeedbackSpec(
            symbolName: "mic",
            title: "正在准备麦克风",
            detail: "首选输入：\(PreferredInputDeviceResolver.discoveryName)；按 Esc 可取消",
            statusText: "正在准备麦克风…",
            tooltipText: "正在准备麦克风，首选输入 \(PreferredInputDeviceResolver.discoveryName)",
            inputMenuLine: "输入：正在选择（首选 \(PreferredInputDeviceResolver.discoveryName)）",
            accessibilityAnnouncement: "正在准备麦克风，按 Esc 可取消"
        )
        startupFeedbackDeadline?.cancel()
        startupFeedbackDeadline = feedbackScheduler.schedule(after: 0.25) { [weak self] in
            Task { @MainActor in
                guard let self, self.ownsStart(operationID, generation: generation) else { return }
                if self.isCapsuleActiveForCurrentSession {
                    // D2: the capsule turns into 「准备麦克风… 再按热键可取消」 instead of a caret bubble.
                    self.startupFeedbackSlow = true
                    self.onStateChanged?()
                } else {
                    self.audioFeedbackPresenter.show(startupSpec, kind: .startup)
                }
                self.audioFeedbackPresenter.announce(startupSpec.accessibilityAnnouncement, priority: .medium)
            }
        }

        // Fence text IO before opening a new session. Invalidating the old pipeline prevents any
        // late producer from enqueueing more work; the queue barrier then drains an action that had
        // already passed its check before this session can publish.
        currentPolishTask?.cancel()
        currentPolishTask = nil
        invalidateCurrentPipeline()
        let insertionGeneration = await advanceInsertionGeneration()
        guard ownsStart(operationID, generation: generation) else { return }
        sessionInsertionGeneration = insertionGeneration
        resetCurrentSessionState()

        // In realtime + hybrid modes, force raw transcription (both are incompatible with AI polish).
        let requestedMode: SessionAIPolishMode
        let configuredTranscriptionMode = transcriptionMode
        let isAIPolishIncompatibleMode = configuredTranscriptionMode == .realtime
            || configuredTranscriptionMode == .hybrid
        let sessionTranscriptionMode: TranscriptionMode
        if isAIPolishIncompatibleMode && mode != .forceEnabled {
            requestedMode = .forceDisabled
            sessionTranscriptionMode = configuredTranscriptionMode
        } else if isAIPolishIncompatibleMode && mode == .forceEnabled {
            // User explicitly asked for AI polish (triple-tap) → override to standard mode for this session
            requestedMode = mode
            sessionTranscriptionMode = .standard
        } else {
            requestedMode = mode
            sessionTranscriptionMode = configuredTranscriptionMode
        }

        // Snapshot the hotword context once for this session (mirrors the transcriptionMode
        // session-snapshot rule). nil when disabled/empty → request body byte-for-byte unchanged.
        // Every ASR call in this session reuses this same value (consistent, drift-free).
        sessionHotwordContext = HotwordStore.injectionContext()
        // Segmentation engine + Silero silence tier: same once-per-session snapshot, carried to the
        // recorder in the start request (engine restarts inside the session reuse it).
        let sessionSegmentation = segmentationSettings
        sessionSegmentationFellBack = false   // per-session: shown in the menu until the next session starts
        // Disfluency filter: same once-per-session snapshot. Hotword library entries that contain a
        // trigger (e.g. 璐璐 / 额尔古纳) are protected from the filter. Read from the library itself, not
        // `sessionHotwordContext`: the bias switch only governs the ASR request, and turning it off must
        // not un-protect the user's names. Empty library → no protection. Prepared once per session.
        sessionRemoveDisfluencies = removeDisfluenciesEnabled
        sessionDisfluencyProtectedTerms = DisfluencyFilter.ProtectedTerms(
            Self.disfluencyProtectedTerms(from: HotwordStore.flatten(HotwordStore.rawText()))
        )
        let resolvedMode = Self.resolveSessionAIPolishMode(
            requestedMode: requestedMode,
            isLLMConfigured: llmConfiguredProvider()
        )

        let startResult = await audioRecorder.startContinuousRecording(
            request: ContinuousAudioStartRequest(
                generation: generation,
                timeout: Self.audioStartTimeout,
                transcriptionMode: sessionTranscriptionMode,
                preferredInputDeviceUID: UserDefaults.standard.string(
                    forKey: DefaultsKeys.preferredInputDeviceUID
                ),
                segmentation: sessionSegmentation
            )
        )

        // AppState owns the UI/session generation. Recorder ownership independently prevents a stale
        // candidate engine from being published; this second fence prevents stale UI/cue callbacks.
        guard ownsStart(operationID, generation: generation) else { return }
        startupFeedbackDeadline?.cancel()
        startupFeedbackDeadline = nil
        audioFeedbackPresenter.hide(kind: .startup)
        activeStartOperationID = nil
        isStarting = false
        startupFeedbackSlow = false

        guard case .started(let inputDevice) = startResult else {
            audioRecorder.onSegmentReady = nil
            activeInputDevice = nil
            resetCurrentSessionState()
            if startResult == .timedOut {
                markHALUnavailable(status: "音频系统仍在清理")
                if meetingRecordingProvider() {
                    applyAudioStartFeedback(startResult, timeoutDisposition: .meetingProtected)
                } else {
                    isRelaunchPending = true
                    let scheduled = audioStartupRecoveryController.scheduleRelaunch(
                        meetingRecordingProvider: meetingRecordingProvider,
                        onCancelled: { [weak self] in
                            guard let self else { return }
                            self.isRelaunchPending = false
                            self.applyAudioStartFeedback(.timedOut, timeoutDisposition: .meetingProtected)
                            self.onStateChanged?()
                        }
                    )
                    if scheduled {
                        applyAudioStartFeedback(startResult, timeoutDisposition: .relaunchScheduled)
                    } else {
                        isRelaunchPending = false
                        let disposition: AudioStartTimeoutDisposition = meetingRecordingProvider()
                            ? .meetingProtected : .manualReopen
                        applyAudioStartFeedback(startResult, timeoutDisposition: disposition)
                    }
                }
            } else {
                if startResult == .workerPoisoned {
                    markHALUnavailable(status: "音频系统仍在清理")
                }
                applyAudioStartFeedback(startResult)
            }
            onStateChanged?()
            return
        }

        let sessionToken = DictationSessionToken(id: operationID)
        currentSessionToken?.invalidate()
        currentSessionToken = sessionToken
        sessionProducerFence?.invalidate()
        sessionProducerFence = DictationSessionToken(id: operationID)
        lastAudioStartFeedback = nil

        activeInputDevice = inputDevice
        if inputDevice.selectionRole == .preferred, let uid = inputDevice.uid {
            UserDefaults.standard.set(uid, forKey: DefaultsKeys.preferredInputDeviceUID)
        }

        // R4: anchor the session clock for the wrong-mic warning (recording started just now).
        recordingSessionStartedAt = ProcessInfo.processInfo.systemUptime
        lastSpeechSegmentAt = recordingSessionStartedAt

        // R4: register health/diagnostic callbacks on the concrete recorder only (NOT the protocol),
        // so the existing ContinuousAudioRecording mock stays untouched. All hop to main.
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.onSegmentDiscarded = { [weak self] info in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.reportSegmentDropped(reason: info.reason)
                }
            }
            recorder.onEngineRecoveryEvent = { [weak self] event in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.handleEngineRecoveryEvent(event)
                }
            }
            recorder.onSegmentationFallback = { [weak self] reason in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.noteSegmentationFallback(reason: reason)
                }
            }
            // P1 capsule level meter: delivered on the main thread (coalesced ≤ 20 Hz by the recorder).
            recorder.onInputLevel = { [weak self] rms in
                MainActor.assumeIsolated {
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.capsulePresenter.setInputLevel(rms)
                }
            }
        }

        // Register callback for auto-segmented audio
        // NOTE: onSegmentReady fires on AudioRecorder's real-time audio thread.
        // Dispatch to main thread before touching currentPolishTask (UI state).
        let isRealtimeSession = sessionTranscriptionMode == .realtime
        if sessionTranscriptionMode == .hybrid {
            // R2 HYBRID: independent orchestration. No onSegmentReady (would double-route with commit).
            // Layer A/B fire from the checkSilence tick on the main thread → call dispatch directly.
            audioRecorder.onSegmentReady = nil
            hybridGeneration &+= 1   // fresh generation baseline for this session
            hybridCommitEpoch &+= 1  // fresh per-commit epoch baseline for this session
            layerAInFlight = false
            lastLayerASnapshotBytes = 0
            // R3: fresh per-session safety state. Initial commit-only degrade判 frontmost app.
            userInterventionLatched = false
            downgradeNoticedBundleIds.removeAll()
            let initialBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            hybridCommitOnlyDegrade = Self.isCommitOnlyTarget(bundleIdentifier: initialBundleId)
            let insertionGeneration = sessionInsertionGeneration
            let insertionExecutor = self.insertionExecutor
            let controller = ProvisionalTextController(
                insertionQueue: insertionExecutor.queue,
                sink: SessionBoundProvisionalKeystrokeSink(
                    sessionToken: sessionToken,
                    base: CGEventKeystrokeSink(),
                    isExecutionCurrent: {
                        insertionExecutor.isCurrentOnQueue(insertionGeneration)
                    }
                )
            )
            controller.canCorrect = !hybridCommitOnlyDegrade
            provisionalController = controller
            if hybridCommitOnlyDegrade { maybeNoticeElectronDowngrade(bundleId: initialBundleId) }
            // R3: intervention side-channel (gated to non-empty hybrid provisional) + frontmost-app observer.
            withMainThreadHotkeyManager {
                hotkeyManager.isProvisionalActiveProvider = { [weak self] in
                    guard let self else { return false }
                    // C2: keep reporting through the stop flow so a keystroke there latches ownership loss.
                    return (self.isRecording || self.isStopInFlight) && self.transcriptionMode == .hybrid
                        && (self.provisionalController?.provisional.isEmpty == false)
                }
                hotkeyManager.onUserIntervention = { [weak self] in
                    // Tap callback runs on the main run loop; hop to the main actor to stay serial with
                    // the rest of the hybrid orchestration.
                    Task { @MainActor in self?.handleUserInterventionDuringHybrid() }
                }
            }
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleFrontmostAppChangedDuringHybrid(_:)),
                name: NSWorkspace.didActivateApplicationNotification,
                object: nil
            )
            if let recorder = audioRecorder as? AudioRecorder {
                recorder.onProvisionalTick = { [weak self] in
                    // checkSilence runs on the main thread already; guard + dispatch Layer A.
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.dispatchLayerA(sessionToken: sessionToken)
                }
                recorder.onUtteranceCommit = { [weak self] wav in
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.dispatchLayerB(wav, sessionToken: sessionToken)
                }
                // Silero only: the commit was gated out (too short / pure silence) → still close the utterance.
                recorder.onUtteranceDiscarded = { [weak self] in
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    self.handleHybridUtteranceDiscarded(sessionToken: sessionToken)
                }
            }
        } else {
            // standard / realtime: clear any stale hybrid callbacks, keep the existing onSegmentReady path.
            if let recorder = audioRecorder as? AudioRecorder {
                recorder.onProvisionalTick = nil
                recorder.onUtteranceCommit = nil
                recorder.onUtteranceDiscarded = nil
            }
            audioRecorder.onSegmentReady = { [weak self] wavData in
                guard let self else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.ownsSession(sessionToken), self.isRecording else { return }
                    // P3 (§3.1): bind the insertion target NOW — the moment the user finished saying this
                    // segment — not in transcribeAndInsert, which may run seconds later after the previous
                    // segment drained (the user may have switched apps meanwhile).
                    let segmentTarget = self.insertionTargetProvider.currentTarget()

                    // R4 (B1): a segment was produced — `onSegmentReady` only fires when the recorder
                    // detected real speech (hasSpeechInSegment). Stamp "heard speech" authoritatively at
                    // PRODUCTION time, regardless of whether the下游 transcription succeeds. This makes the
                    // two warnings orthogonal: no segments produced → R1 wrong-mic ("没听到声音");
                    // segments produced but no ledger success → T4 stall ("转写连不上"). Without this the
                    // stall-window's heardSpeechRecently闸 would never hold and T4 could never fire (and R1
                    // would mis-fire when ASR is the failure).
                    self.lastSpeechSegmentAt = ProcessInfo.processInfo.systemUptime

                    if isRealtimeSession {
                        // REALTIME: Enqueue sequentially — do NOT cancel previous task
                        let previousTask = self.currentPolishTask
                        self.currentPolishTask = Task { @MainActor in
                            // Wait for previous segment to finish before starting this one
                            if let prev = previousTask {
                                _ = await prev.result
                            }
                            // C1: the whole chain shares the cancel fence — a link that was still waiting
                            // for its predecessor when Esc arrived must not open a new pipeline.
                            guard !Task.isCancelled, !self.sessionCancelRequested,
                                  self.ownsSession(sessionToken) else { return }
                            let pipelineToken = self.beginSegmentPipeline(sessionToken: sessionToken)
                            self.realtimeSegmentCount += 1
                            await self.transcribeAndInsert(
                                wavData,
                                source: .silenceSegment,
                                sessionToken: sessionToken,
                                pipelineToken: pipelineToken,
                                target: segmentTarget
                            )
                        }
                    } else {
                        // STANDARD: Enqueue sequentially — do NOT cancel the previous segment's
                        // in-flight transcription (round-1 P0 丢尾 fix). Cancelling threw the previous
                        // raw segment's audio+text away via CancellationError → markDiscarded; the cloud
                        // WS handshake延迟 made overlapping segments common, so 整段丢. Default raw
                        // transcription has no streaming output to preempt, so a strict serial await (the
                        // exact realtime semantics) is correct and keeps insertionQueue FIFO. AI polish
                        // (triple-tap) also produces only a one-shot final string per segment, so it is
                        // equally safe to await rather than preempt.
                        let previousTask = self.currentPolishTask
                        self.currentPolishTask = Task { @MainActor in
                            // Wait for the previous segment to finish before starting this one.
                            if let prev = previousTask {
                                _ = await prev.result
                            }
                            // C1: the whole chain shares the cancel fence — a link that was still waiting
                            // for its predecessor when Esc arrived must not open a new pipeline.
                            guard !Task.isCancelled, !self.sessionCancelRequested,
                                  self.ownsSession(sessionToken) else { return }
                            let pipelineToken = self.beginSegmentPipeline(sessionToken: sessionToken)
                            await self.transcribeAndInsert(
                                wavData,
                                source: .silenceSegment,
                                sessionToken: sessionToken,
                                pipelineToken: pipelineToken,
                                target: segmentTarget
                            )
                        }
                    }
                }
            }
        }

        sessionCapsuleModeLabel = CapsuleModeLabel.resolve(
            sessionTranscriptionMode: sessionTranscriptionMode,
            resolvedPolishMode: resolvedMode,
            globalAIPolishActive: isAIPolishEnabled && llmConfiguredProvider()
        )
        isRecording = true
        currentSessionAIPolishMode = resolvedMode
        didDowngradeRequestedAIToRaw = requestedMode == .forceEnabled && resolvedMode == .forceDisabled
        if requestedMode == .forceEnabled && resolvedMode == .forceDisabled {
            statusText = "AI 润色不可用，本次改用原文转写"
        } else {
            statusText = listeningStatusText
        }
        lastSegmentError = nil
        onStateChanged?()

        // Prewarm ASR connection while user speaks (uses silence detection window)
        Task.detached(priority: .utility) {
            await ASRService.prewarmConnection()
        }

        // Show floating recording indicator near text cursor
        updateRecordingIndicator(isRecording: true, isProcessingAfterStop: false)
        let modeAnnouncement: String
        switch sessionTranscriptionMode {
        case .standard:
            modeAnnouncement = accessibilityAnnouncementForSessionStart(mode: resolvedMode)
        case .realtime:
            modeAnnouncement = "开始听写，实时原始转写模式"
        case .hybrid:
            modeAnnouncement = "开始听写，混合近实时原始转写模式"
        }
        let inputAnnouncement = Self.inputAccessibilityAnnouncement(for: inputDevice)
        let downgradeAnnouncement = requestedMode == .forceEnabled && resolvedMode == .forceDisabled
            ? "，AI 润色不可用，已切换为原始转写"
            : ""
        announceAccessibility("\(modeAnnouncement)，\(inputAnnouncement)\(downgradeAnnouncement)。")

        if requestedMode == .forceEnabled && resolvedMode == .forceDisabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.ownsSession(sessionToken), self.isRecording,
                      self.didDowngradeRequestedAIToRaw else { return }
                self.statusText = self.listeningStatusText
                self.onStateChanged?()
            }
        }
        if inputDevice.selectionRole == .systemDefaultFallback, !RuntimeEnvironment.isRunningTests {
            let subtext = inputDevice.fallbackReason == .preferredUnavailable
                ? "未找到 \(PreferredInputDeviceResolver.discoveryName)，录音已开始"
                : "首选输入未就绪，录音已开始"
            CaretHUDWindow.shared.show(
                symbolName: "mic.fill",
                text: "已改用 \(inputDevice.name)",
                subtext: subtext,
                tintColor: .secondaryLabelColor
            )
        }
        if isRecordingCueEnabled && cuePlayer.isAvailable {
            cuePlayer.play(.startListening)
        }
        switch sessionTranscriptionMode {
        case .realtime:
            print("[App] Listening mode started — realtime (3s interval / 0.6s silence)")
        case .hybrid:
            print("[App] Listening mode started — hybrid (Layer A 1.2s / Layer B 1.5s silence or 9s cap)")
        case .standard:
            print("[App] Listening mode started — auto-transcribe on 1.8s silence")
        }
    }

    /// Cancel a session that is still starting (the microphone never delivered audio). `silent`
    /// suppresses every user-visible trace (Q1 chord abort, D9).
    private func cancelPendingStartup(silent: Bool) async {
        isCancellingStartup = true
        defer { isCancellingStartup = false }
        let cancellationID = nextLifecycleID()
        let pendingGeneration = audioStartGeneration
        audioStartGeneration &+= 1
        activeStartOperationID = nil
        activeStopOperationID = cancellationID
        isStarting = false
        isStopInFlight = true
        stopInFlightStartedAt = ProcessInfo.processInfo.systemUptime
        startupFeedbackDeadline?.cancel()
        startupFeedbackDeadline = nil
        audioFeedbackPresenter.hide(kind: .startup)
        statusText = "正在取消麦克风启动…"
        onStateChanged?()

        let cancellation = await audioRecorder.cancelPendingStart(
            generation: pendingGeneration,
            timeout: Self.audioStartTimeout
        )
        guard activeStopOperationID == cancellationID else { return }
        if cancellation == .requiresStop {
            let stopResult = await audioRecorder.stopContinuousRecording(timeout: Self.audioStartTimeout)
            guard activeStopOperationID == cancellationID else { return }
            if case .timedOut = stopResult {
                markHALUnavailable(status: "已取消麦克风启动；音频系统仍在清理")
            } else if stopResult == .workerPoisoned {
                markHALUnavailable(status: "已取消麦克风启动；音频系统仍在清理")
            }
        } else if cancellation == .timedOut {
            markHALUnavailable(status: "已取消麦克风启动；音频系统仍在清理")
        }
        audioRecorder.onSegmentReady = nil
        activeInputDevice = nil
        resetCurrentSessionState()
        activeStopOperationID = nil
        isStopInFlight = false
        stopInFlightStartedAt = 0
        if !isAudioUnavailable {
            if silent {
                // Q1 chord: the user was typing a shortcut, not dictating — leave no trace.
                statusText = "待命"
                setSessionOutcome(nil)
            } else {
                applyAudioStartFeedback(.cancelled, showHUD: !isCapsuleActiveForCurrentSession)
                setSessionOutcome(.cancelled(keptChars: 0))
            }
        } else {
            applyAudioStartFeedback(.workerPoisoned)
        }
        onStateChanged?()
    }

    func stopListening() async {
        if isStarting {
            await cancelPendingStartup(silent: false)
            return
        }
        await finishListening(cancel: nil)
    }

    /// Single stop / cancel path (D11). `cancel == nil` = normal stop (commit the tail, finalize the
    /// session clipboard, auto-send); otherwise the fence is applied before the engine stops and every
    /// checkpoint after an await re-reads `sessionCancelRequested` (Esc may also arrive mid-stop).
    private func finishListening(cancel cancelReason: CancelReason?) async {
        guard isRecording, !isStopInFlight else { return }
        guard let sessionToken = currentSessionToken, sessionToken.isValid else { return }
        // P3 (§3.1): the manual-stop tail belongs to the app in front when the user pressed stop.
        let finalTarget = insertionTargetProvider.currentTarget()
        let stopOperationID = nextLifecycleID()
        activeStopOperationID = stopOperationID
        isStopInFlight = true
        stopInFlightStartedAt = ProcessInfo.processInfo.systemUptime  // R3: stuck-guard anchor
        isRecording = false
        lastSegmentError = nil  // F9: Clear residual segment error on stop
        if let cancelReason {
            sessionCancelSilent = cancelReason == .chord
            applyCancellationFence()
            // The capsule shows 「已取消」 immediately; the dwell restarts when the tail completes.
            setSessionOutcome(sessionCancelSilent ? nil : .cancelled(keptChars: keptCharCount))
            statusText = sessionCancelSilent ? "待命" : "正在取消本次听写…"
        } else {
            statusText = "已停止听写"
        }
        onStateChanged?()

        // Stop engine and get remaining audio. A hybrid session is identified by a live controller
        // (not `transcriptionMode`, which a triple-tap downgrade would have left reading `.hybrid`).
        let isHybridSession = provisionalController != nil
        let isRealtimeSession = !isHybridSession && transcriptionMode == .realtime
        let stopResult = await audioRecorder.stopContinuousRecording(timeout: Self.audioStartTimeout)
        guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }

        let stopPayload: ContinuousAudioStopPayload
        switch stopResult {
        case .stopped(let payload):
            stopPayload = payload
        case .timedOut(let payload):
            stopPayload = payload
            markHALUnavailable(status: "已停止听写；音频系统仍在清理")
        case .workerPoisoned:
            markHALUnavailable(status: "无法完成停止；音频系统仍在清理")
            await finishOwnedStopWithoutSessionReset(
                operationID: stopOperationID,
                sessionToken: sessionToken,
                status: statusText
            )
            return
        case .busy:
            await finishOwnedStopWithoutSessionReset(
                operationID: stopOperationID,
                sessionToken: sessionToken,
                status: "无法完成停止；音频操作冲突"
            )
            return
        }
        let remaining = stopPayload.remainingAudio
        if let discard = stopPayload.discard {
            reportSegmentDropped(reason: discard.reason)
        }
        activeInputDevice = nil
        audioRecorder.onSegmentReady = nil
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.onSegmentDiscarded = nil
            recorder.onEngineRecoveryEvent = nil
            recorder.onProvisionalTick = nil
            recorder.onUtteranceCommit = nil
            recorder.onUtteranceDiscarded = nil
            recorder.onSegmentationFallback = nil
            recorder.onInputLevel = nil
        }
        CaretHUDWindow.shared.hide()

        if sessionCancelRequested {
            // Cancel: the tail audio is dropped, never transcribed.
            await completeCancelledStop(stopOperationID: stopOperationID, sessionToken: sessionToken)
            return
        }

        let didProcessFinalSegment = remaining != nil
        var didShowStopOutcome = false

        if isHybridSession {
            await stopHybridSession(remaining: remaining, sessionToken: sessionToken, finalTarget: finalTarget)
            guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
            didShowStopOutcome = true
        } else if isRealtimeSession {
            // REALTIME: Wait for the in-flight chain to finish, then process final segment
            let hasPendingCurrentSessionSend = isAutoSendAfterStopEnabled && (didInsertTextDuringCurrentSession || remaining != nil) && !didAutoSendCurrentSession
            let stopTransition = Self.stopListeningTransition(
                hasRemainingAudio: didProcessFinalSegment,
                hasPendingCurrentSessionSend: hasPendingCurrentSessionSend
            )
            updateRecordingIndicator(
                isRecording: false,
                isProcessingAfterStop: stopTransition.shouldShowProcessingIndicator
            )
            statusText = stopTransition.immediateStatusText
            announceAccessibility("已停止连续监听。")
            onStateChanged?()
            if isRecordingCueEnabled && cuePlayer.isAvailable {
                cuePlayer.play(.stopListening)
            }

            // R3 mechanism A: bound the in-flight chain drain so a wedged segment can't hang stop.
            if let prevTask = currentPolishTask {
                do {
                    try await Self.withBoundedTimeout(
                        seconds: 12,
                        deadlineScheduler: feedbackScheduler
                    ) {
                        await prevTask.value
                    }
                } catch {
                    prevTask.cancel()
                    invalidateCurrentPipeline()
                }
            }
            guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
            currentPolishTask = nil

            if let remaining, !sessionCancelRequested {
                let finalPipelineToken = beginSegmentPipeline(sessionToken: sessionToken)
                realtimeSegmentCount += 1
                await transcribeAndInsert(
                    remaining,
                    source: .manualStopFinalSegment,
                    sessionToken: sessionToken,
                    pipelineToken: finalPipelineToken,
                    target: finalTarget
                )
            } else if await sendCurrentSessionIfNeededAfterStop(sessionToken: sessionToken) {
                statusText = "已发送本次内容"
                onStateChanged?()
                didShowStopOutcome = true
            }
        } else {
            // STANDARD: Wait for the in-flight chain to finish before processing the final segment —
            // do NOT cancel it (round-1 P0 丢尾 fix, mirrors the realtime branch above). The old
            // `currentPolishTask?.cancel()` threw away the last recording-period in-flight segment
            // (CancellationError → markDiscarded → permanent loss); under cloud WS the tail segment was
            // routinely still in its handshake when stop fired. Draining (bounded) instead lets it land
            // in FIFO order before the final segment + finalizeSessionClipboard.
            let hasPendingCurrentSessionSend = isAutoSendAfterStopEnabled && didInsertTextDuringCurrentSession && !didAutoSendCurrentSession
            let stopTransition = Self.stopListeningTransition(
                hasRemainingAudio: didProcessFinalSegment,
                hasPendingCurrentSessionSend: hasPendingCurrentSessionSend
            )
            updateRecordingIndicator(
                isRecording: false,
                isProcessingAfterStop: stopTransition.shouldShowProcessingIndicator
            )
            statusText = stopTransition.immediateStatusText
            announceAccessibility("已停止连续监听。")
            onStateChanged?()
            if isRecordingCueEnabled && cuePlayer.isAvailable {
                cuePlayer.play(.stopListening)
            }

            // R3 mechanism A: bound the in-flight chain drain so a wedged segment can't hang stop.
            // Mirrors the realtime branch: await (do NOT cancel) the recording-period in-flight segment
            // so it lands in FIFO order before the final segment.
            if let prevTask = currentPolishTask {
                do {
                    try await Self.withBoundedTimeout(
                        seconds: 12,
                        deadlineScheduler: feedbackScheduler
                    ) {
                        await prevTask.value
                    }
                } catch {
                    prevTask.cancel()
                    invalidateCurrentPipeline()
                }
            }
            guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
            currentPolishTask = nil

            if let remaining, !sessionCancelRequested {
                onStateChanged?()
                let finalPipelineToken = beginSegmentPipeline(sessionToken: sessionToken)
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.transcribeAndInsert(
                        remaining,
                        source: .manualStopFinalSegment,
                        sessionToken: sessionToken,
                        pipelineToken: finalPipelineToken,
                        target: finalTarget
                    )
                }
                currentPolishTask = task
                // R3 mechanism A: hard 12s ceiling on the final-segment processing.
                do {
                    try await Self.withBoundedTimeout(
                        seconds: 12,
                        deadlineScheduler: feedbackScheduler
                    ) {
                        await task.value
                    }
                } catch {
                    task.cancel()
                    if ownsPipeline(finalPipelineToken) {
                        invalidateCurrentPipeline()
                    }
                }
            } else if await sendCurrentSessionIfNeededAfterStop(sessionToken: sessionToken) {
                statusText = "已发送本次内容"
                onStateChanged?()
                didShowStopOutcome = true
            }
        }

        guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
        if sessionCancelRequested {
            await completeCancelledStop(stopOperationID: stopOperationID, sessionToken: sessionToken)
            return
        }

        if Self.shouldResetStatusToReadyAfterStop(
            didProcessFinalSegment: didProcessFinalSegment,
            didShowStopOutcome: didShowStopOutcome,
            isProcessing: isProcessing
        ) {
            statusText = "待命"
            onStateChanged?()
        }
        // No producer may enqueue after this point. The queue-confined generation change waits for
        // an insertion that already passed its validity check before the session clipboard is made
        // authoritative and before a replacement session can start.
        invalidateSessionWorkSlots()
        sessionInsertionGeneration = await advanceInsertionGeneration()
        guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
        if sessionCancelRequested {
            await completeCancelledStop(stopOperationID: stopOperationID, sessionToken: sessionToken)
            return
        }
        // From here to the reset everything is synchronous: an Esc can no longer cancel (§2.2).
        sessionTerminalReached = true
        finalizeStreamingInsertionProgress()
        finalizeSessionClipboard(sessionToken: sessionToken)
        guard ownsStop(stopOperationID, sessionToken: sessionToken) else { return }
        recordCommittedStopOutcome()
        invalidateCurrentPipeline()
        sessionToken.invalidate()
        currentSessionToken = nil
        resetCurrentSessionState()
        activeStopOperationID = nil
        isStopInFlight = false
        stopInFlightStartedAt = 0
        if !didProcessFinalSegment && !isProcessing {
            updateRecordingIndicator(isRecording: false, isProcessingAfterStop: false)
        }
        onStateChanged?()
        print("[App] Listening mode stopped")
    }

    private func finishOwnedStopWithoutSessionReset(
        operationID: UInt64,
        sessionToken: DictationSessionToken,
        status: String
    ) async {
        guard ownsStop(operationID, sessionToken: sessionToken) else { return }
        sessionToken.invalidate()
        currentSessionToken = nil
        invalidateSessionWorkSlots()
        sessionInsertionGeneration = await advanceInsertionGeneration()
        guard activeStopOperationID == operationID else { return }
        audioRecorder.onSegmentReady = nil
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.onSegmentDiscarded = nil
            recorder.onEngineRecoveryEvent = nil
            recorder.onProvisionalTick = nil
            recorder.onUtteranceCommit = nil
            recorder.onUtteranceDiscarded = nil
            recorder.onSegmentationFallback = nil
            recorder.onInputLevel = nil
        }
        activeStopOperationID = nil
        isStopInFlight = false
        stopInFlightStartedAt = 0
        isProcessing = false
        isPolishing = false
        statusText = status
        resetCurrentSessionState()
        updateRecordingIndicator(isRecording: false, isProcessingAfterStop: false)
        onStateChanged?()
    }

    /// R2: hybrid stop wind-down. Drains the in-flight Layer A, force-commits the last utterance (or
    /// accepts the provisional region as-is when there's no tail audio), drains the commit, then runs
    /// auto-send. All bounded by Round 3's `withBoundedTimeout(12s)` so a wedged request can't hang stop.
    private func stopHybridSession(
        remaining: Data?,
        sessionToken: DictationSessionToken,
        finalTarget: InsertionTarget?
    ) async {
        let stopTransition = Self.stopListeningTransition(
            hasRemainingAudio: remaining != nil,
            hasPendingCurrentSessionSend: isAutoSendAfterStopEnabled && (didInsertTextDuringCurrentSession || remaining != nil) && !didAutoSendCurrentSession
        )
        updateRecordingIndicator(isRecording: false, isProcessingAfterStop: stopTransition.shouldShowProcessingIndicator)
        statusText = stopTransition.immediateStatusText
        announceAccessibility("已停止连续监听。")
        onStateChanged?()
        if isRecordingCueEnabled && cuePlayer.isAvailable {
            cuePlayer.play(.stopListening)
        }

        // 1) Drain any in-flight Layer A so the provisional region is settled. Bump the generation first
        //    so its result is discarded (no keystrokes), then await it (bounded) WITHOUT cancelling —
        //    cancelling mid-flight could desync the controller's provisional string.
        hybridGeneration &+= 1
        if let layerATask {
            try? await Self.withBoundedTimeout(
                seconds: 12,
                deadlineScheduler: feedbackScheduler
            ) { await layerATask.value }
        }
        guard ownsSession(sessionToken) else { return }
        layerATask = nil
        layerAInFlight = false

        // 2) Final utterance: commit the tail audio (drains the in-flight commit chain inside dispatchLayerB),
        //    or, with no tail audio, accept whatever provisional text is already on screen (non-destructive).
        //    The no-tail accept promotes the provisional to a committed insertion (history + lastTranscription
        //    + didInsert flag) exactly like a Layer B success/fail wind-down, so auto-send and history stay
        //    consistent (Interaction G1/G2). Note: with no tail audio we do NOT run a final high-quality ASR;
        //    the last provisional text is accepted as-is (the non-destructive floor). See revised.md.
        if sessionCancelRequested {
            // Cancelled while draining Layer A: the provisional was already handled by the fence.
        } else if let remaining {
            dispatchLayerB(remaining, sessionToken: sessionToken, target: finalTarget)
        } else if let controller = provisionalController, !controller.provisional.isEmpty {
            // Fence off any late prior Layer B: bump the epoch so a still-in-flight earlier commit fails
            // its ownership check and abandons, leaving this stop-time accept as the sole owner.
            hybridCommitEpoch &+= 1
            finalizeProvisionalAsCommitted(controller: controller)
        }
        if let layerBTask {
            try? await Self.withBoundedTimeout(
                seconds: 12,
                deadlineScheduler: feedbackScheduler
            ) { await layerBTask.value }
        }
        guard ownsSession(sessionToken) else { return }
        layerBTask = nil

        // Drain the serial insertion queue so the final commit's backspace/type keystrokes have actually
        // landed (the B task only ENQUEUES them and returns). This keeps the visible cursor state in sync
        // with internal state before teardown, and guarantees auto-send's Return lands strictly after.
        await waitForPendingInsertionOperations()
        guard ownsSession(sessionToken) else { return }

        // 3) auto-send: a Return follows the final commit only (never a provisional). Goes through the
        //    same serial insertion queue, so it lands after the commit's backspace/type keystrokes.
        _ = await sendCurrentSessionIfNeededAfterStop(sessionToken: sessionToken)
        guard ownsSession(sessionToken) else { return }

        // 4) Tear down hybrid session state (indicator phase already exited on commit/accept).
        teardownHybridSafetyHooks()   // R3: detach intervention/frontmost hooks + clear safety latches
        provisionalController?.reset()
        provisionalController = nil
        hybridInProvisionalPhase = false
        recordingIndicator.exitProvisionalPhase()
        // Hybrid stop with tail audio / pending send shows the gray `.processing` dot at the top of this
        // function; the non-hybrid paths hide it via `transcribeAndInsert`, but hybrid's final segment goes
        // through `dispatchLayerB`, so we must explicitly retract the indicator here. `exitProvisionalPhase`
        // alone is a no-op while the dot is in `.processing` mode, leaving the gray circle stuck on screen.
        // No-tail case already set `.hidden` above, so this is idempotent (guarded by indicatorDisplayMode).
        updateRecordingIndicator(isRecording: false, isProcessingAfterStop: false)
        statusText = "待命"
        onStateChanged?()
    }

    /// Transcribe a single audio segment and insert the result at cursor.
    func transcribeAndInsert(
        _ audioData: Data,
        source: TranscriptionSource,
        sessionToken suppliedSessionToken: DictationSessionToken? = nil,
        pipelineToken suppliedPipelineToken: DictationWorkToken? = nil,
        target: InsertionTarget? = nil
    ) async {
        guard let sessionToken = suppliedSessionToken ?? currentSessionToken,
              ownsSession(sessionToken) else { return }
        // C1: nothing of a cancelled session is transcribed (its ledger entries are discarded by the
        // cancel tail).
        guard !sessionCancelRequested else { return }
        let pipelineToken = suppliedPipelineToken ?? beginSegmentPipeline(sessionToken: sessionToken)
        guard ownsPipeline(pipelineToken) else { return }
        let hotwordContext = sessionHotwordContext
        let disfluencyEnabled = effectiveRemoveDisfluencies   // snapshot before the ASR await (no drift)
        let disfluencyTerms = sessionDisfluencyProtectedTerms
        let audioTranscriber = self.audioTranscriber
        let polishStreamer = self.polishStreamer
        let insertionExecutor = self.insertionExecutor
        let insertionActions = self.insertionActions
        let insertionGeneration = sessionInsertionGeneration
        let targetProvider = self.insertionTargetProvider
        let producerFence = sessionProducerFence
        isProcessing = true
        // R4 (T1): open a ledger segment for this transcription and mark it in-flight. Accounting only —
        // does not touch the existing insertion path. Stamped success/empty/failed at the branches below.
        let ledgerSegId = ledger.openSegment(route: ledgerRoute(for: source))
        ledger.markSent(ledgerSegId)
        statusText = Self.processingStatusText(
            phase: .transcribing,
            source: source,
            isRecording: isRecording,
            isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled,
            sessionMode: effectiveAIPolishMode(for: source)
        )
        onStateChanged?()

        do {
            // R3: bound the final segment. realtime stays 8s. The manual-stop final segment (standard)
            // gets a 10s URLSession timeout AND, to dodge the +0.5s+10s retry chain, is wrapped in a
            // hard 12s ceiling — last-segment completeness yields to a responsive stop flow.
            let rawTranscription: String
            if source == .manualStopFinalSegment && transcriptionMode != .realtime {
                rawTranscription = try await Self.withBoundedTimeout(
                    seconds: 12,
                    deadlineScheduler: feedbackScheduler
                ) {
                    try await audioTranscriber(audioData, 10, hotwordContext)
                }
            } else {
                let asrTimeout: TimeInterval? = transcriptionMode == .realtime ? 8 : nil
                rawTranscription = try await audioTranscriber(audioData, asrTimeout, hotwordContext)
            }
            guard ownsPipeline(pipelineToken) else { return }
            print("[App] Transcription: \(rawTranscription)")

            // Reset consecutive error count on success
            if transcriptionMode == .realtime {
                realtimeErrorCount = 0
            }

            // Order: hallucination on the RAW text → disfluency filter → emptiness on the filtered text.
            if isHallucination(rawTranscription) {
                print("[App] Hallucination detected, discarding: \(rawTranscription.prefix(50))")
                ledger.markEmpty(ledgerSegId)
                recordASROutcome(success: true, retryable: false)  // ASR responded → link is healthy
                statusText = isRecording ? listeningStatusText : "待命"
                isProcessing = false
                onStateChanged?()
                return
            }

            // Everything downstream (AI polish input, insertion, history `isPolished` comparison, streaming
            // history original, ledger chars, session clipboard) uses the filtered text.
            let transcription = Self.applyDisfluencyFilter(
                rawTranscription,
                enabled: disfluencyEnabled,
                protectedTerms: disfluencyTerms
            )
            if transcription != rawTranscription {
                print("[Disfluency] filtered \(rawTranscription.count)→\(transcription.count) chars")
            }
            let filteredToEmpty = disfluencyEnabled && transcription.isEmpty && !rawTranscription.isEmpty

            if filteredToEmpty {
                // Only fillers (e.g. 「呃。」): the user spoke, ASR answered, the link is healthy. Silent —
                // no yellow pulse, no "没识别到内容" announcement/status, no LLM call. Refresh link health
                // so T4 doesn't blame the link while the user only says fillers.
                ledger.markEmpty(ledgerSegId, refreshesLinkHealth: true)
                recordASROutcome(success: true, retryable: false)
                noteLinkHealthyWithoutInsertion()
                if source == .manualStopFinalSegment {
                    // Session-level auto-send must still fire for the earlier segments.
                    let didSendCurrentSession = await sendCurrentSessionIfNeededAfterStop(
                        sessionToken: sessionToken,
                        workToken: pipelineToken
                    )
                    guard ownsPipeline(pipelineToken) else { return }
                    statusText = didSendCurrentSession
                        ? "最后一段只有语气词，已发送本次内容"
                        : "最后一段只有语气词"
                } else {
                    statusText = isRecording ? listeningStatusText : "待命"
                }
            } else if !transcription.isEmpty {
                var textToInsert = transcription
                var didStreamInsert = false
                var streamInsertionRejected = false
                var polishStreamFailed = false
                var streamDivertResult: (reason: InsertionWithholdReason, fullText: String, typed: String)?
                var insertionOutcome: InsertionOutcome = .insertedWithoutStreaming
                let sessionMode = effectiveAIPolishMode(for: source)
                let shouldUseAI = shouldUseAIPolish(for: source)
                print("[App] Session AI mode=\(String(describing: sessionMode)), shouldUseAI=\(shouldUseAI)")
                if shouldUseAI {
                    isPolishing = true
                    defer {
                        // Only clear polish state if this task wasn't superseded by a new segment
                        if ownsPipeline(pipelineToken), !Task.isCancelled {
                            isPolishing = false
                        }
                    }
                    statusText = Self.processingStatusText(
                        phase: .waitingForAI,
                        source: source,
                        isRecording: isRecording,
                        isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled,
                        sessionMode: sessionMode
                    )
                    onStateChanged?()

                    var streamedText = ""
                    // P3 (§3.4): once a token is withheld the stream is diverted for good (sticky): later
                    // tokens are only collected, the card receives the complete polished text.
                    var streamDivert: InsertionWithholdReason?
                    var divertedTail = ""
                    var divertedStreamFailed = false
                    let streamHistoryID = UUID()
                    let streamHistoryTimestamp = Date()
                    do {
                        try await polishStreamer(
                            transcription,
                            aiPolishTemplate
                        ) { token in
                            guard !token.isEmpty, pipelineToken.isValid else { return }
                            if streamDivert != nil {
                                divertedTail += token
                                return
                            }
                            let candidateText = streamedText + token
                            let isFirstCommittedToken = streamedText.isEmpty
                            let (receipt, guardOutcome) = await insertionExecutor.performTransaction(
                                generation: insertionGeneration,
                                isValid: { pipelineToken.isValid && producerFence?.isValid != false },
                                operation: {
                                    Self.guardedInsertionOperation(target: target, provider: targetProvider) {
                                        insertionActions.typeToken(token)
                                    }
                                },
                                commit: { [self] (outcome: GuardedInsertionOutcome) -> Bool in
                                    // Withheld token: nothing was typed → no state at all.
                                    guard outcome.decision.isAllowed else { return true }
                                    if let pid = outcome.currentPID { lastInsertedTargetPID = pid }
                                    // Admission on the insertion queue owns this token transaction. Do not
                                    // re-check pipeline ownership here: stop's generation barrier is behind
                                    // this commit and must include state for text already typed on screen.
                                    lastTranscription = candidateText
                                    didInsertTextDuringCurrentSession = true
                                    appendInsertedToSessionBuffer(token)
                                    updateStreamingInsertionProgress(
                                        pipelineToken: pipelineToken,
                                        historyID: streamHistoryID,
                                        historyTimestamp: streamHistoryTimestamp,
                                        originalTranscription: transcription,
                                        actualText: candidateText
                                    )
                                    if isFirstCommittedToken {
                                        ledger.markSuccess(ledgerSegId, chars: candidateText.count)
                                        recordASROutcome(success: true, retryable: false)
                                        statusText = Self.processingStatusText(
                                            phase: .streamingAI,
                                            source: source,
                                            isRecording: isRecording,
                                            isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled,
                                            sessionMode: sessionMode
                                        )
                                        onStateChanged?()
                                    } else {
                                        ledger.updateSuccessCharacterCount(
                                            ledgerSegId,
                                            chars: candidateText.count
                                        )
                                    }
                                    return true
                                }
                            )
                            guard receipt.stateCommitted else {
                                streamInsertionRejected = true
                                return
                            }
                            if case .reject(let reason)? = guardOutcome?.decision {
                                streamDivert = reason
                                divertedTail += token
                                return
                            }
                            streamedText = candidateText
                        }
                        guard ownsPipeline(pipelineToken) else { return }
                        guard !streamInsertionRejected else { return }
                        if !streamedText.isEmpty {
                            textToInsert = streamedText
                            didStreamInsert = true
                            insertionOutcome = .insertedAfterSuccessfulStreaming
                        }
                    } catch is CancellationError {
                        guard ownsPipeline(pipelineToken) else { return }
                        // New segment cancelled this polish — keep partial output, no separator added
                        // (newline would trigger send in IM apps like WeChat)
                        isPolishing = false
                        if !streamedText.isEmpty {
                            textToInsert = streamedText
                            didStreamInsert = true
                            insertionOutcome = .partialStreamingOutput
                        } else {
                            insertionOutcome = .noInsertion
                        }
                    } catch let urlError as URLError where urlError.code == .cancelled {
                        guard ownsPipeline(pipelineToken) else { return }
                        if !streamedText.isEmpty {
                            textToInsert = streamedText
                            didStreamInsert = true
                            insertionOutcome = .partialStreamingOutput
                        } else {
                            insertionOutcome = .noInsertion
                        }
                    } catch {
                        guard ownsPipeline(pipelineToken) else { return }
                        print("[App] Stream polish failed: \(error)")
                        if streamDivert != nil { divertedStreamFailed = true }
                        if streamedText.isEmpty {
                            // Keep the ASR result rather than silently falling back to a
                            // non-streaming polish request, which looks like fake streaming.
                            polishStreamFailed = true
                            insertionOutcome = .insertedAfterFailedStreaming
                            statusText = isRecording ? listeningStatusText : "AI 润色输出中断"
                            onStateChanged?()
                        } else {
                            // Partial output already typed — accept it, don't re-insert
                            textToInsert = streamedText
                            didStreamInsert = true
                            insertionOutcome = .partialStreamingOutput
                        }
                    }
                    if let reason = streamDivert {
                        // Complete polished text for the card. R-9: a stream that failed (before any
                        // token, or midway after the divert) gives the card the complete raw
                        // transcription instead of a truncated polish (mirrors 「回退原文」); the typed
                        // prefix note still tells the user what already landed.
                        let full = streamedText + divertedTail
                        let cardText = (divertedStreamFailed || full.isEmpty) ? transcription : full
                        streamDivertResult = (reason, cardText, streamedText)
                    }
                }
                if let divert = streamDivertResult {
                    // P3 (§3.4): the polish stream was diverted to the card.
                    guard ownsPipeline(pipelineToken) else { return }
                    isPolishing = false
                    if divert.typed.isEmpty {
                        // Nothing typed: the whole segment is withheld (ledger `.withheld`).
                        handleWithheldInsertion(ledgerSegId: ledgerSegId, text: divert.fullText, reason: divert.reason)
                    } else {
                        // k characters already landed in the original app: they stay (ledger success(k),
                        // history draft, sessionInsertedText); the card carries the complete text and the
                        // session clipboard buffer only gets the remainder (no duplicated prefix).
                        finalizeStreamingInsertionProgress(for: pipelineToken)
                        let remainder = divert.fullText.hasPrefix(divert.typed)
                            ? String(divert.fullText.dropFirst(divert.typed.count))
                            : divert.fullText
                        handleWithheldInsertion(
                            ledgerSegId: nil,
                            text: divert.fullText,
                            reason: divert.reason,
                            typedPrefixChars: divert.typed.count,
                            clipboardText: remainder
                        )
                    }
                } else {
                // If cancelled after LLM completed (new segment just arrived), skip state updates
                guard ownsPipeline(pipelineToken) else { return }
                guard !Task.isCancelled else {
                    ledger.markDiscarded(ledgerSegId)  // superseded — account, don't leave in-flight
                    isPolishing = false
                    isProcessing = false
                    onStateChanged?()
                    return
                }
                let shouldAutoSend = Self.shouldAutoSendAfterInsertion(
                    source: source,
                    isAutoSendAfterStopEnabled: isAutoSendAfterStopEnabled,
                    insertionOutcome: insertionOutcome
                )
                let didInsertNonEmptyText = insertionOutcome != .noInsertion
                let didFallBackToRawTranscription = insertionOutcome == .insertedAfterFailedStreaming
                // Tight cancellation gate right before committing keystrokes: if the session was
                // force-reset / a new segment arrived after the LLM await, do NOT insert stale text.
                guard ownsPipeline(pipelineToken) else { return }
                guard !Task.isCancelled else {
                    ledger.markDiscarded(ledgerSegId)  // superseded before keystrokes — account it
                    isPolishing = false
                    isProcessing = false
                    onStateChanged?()
                    return
                }
                let committedText = textToInsert
                let committedOutcome = insertionOutcome
                let committedDidStreamInsert = didStreamInsert
                let committedPolishFallback = polishStreamFailed || didFallBackToRawTranscription
                let (receipt, _) = await enqueueGuardedInsertion(
                    sessionToken: sessionToken,
                    workToken: pipelineToken,
                    target: target,
                    execute: {
                        if committedOutcome == .noInsertion {
                            return
                        } else if committedDidStreamInsert {
                            if shouldAutoSend { insertionActions.pressReturn() }
                        } else {
                            insertionActions.insertText(committedText, shouldAutoSend)
                        }
                    },
                    commit: { [weak self] decision in
                        guard let self else { return }
                        // P3: a withheld paste (target changed / Secure Input) — the text goes to the card.
                        // A streamed segment is already on screen; only its ↵ is withheld.
                        if case .reject(let reason) = decision,
                           committedOutcome != .noInsertion, !committedDidStreamInsert {
                            self.handleWithheldInsertion(ledgerSegId: ledgerSegId, text: committedText, reason: reason)
                            return
                        }
                        let effectiveAutoSend = shouldAutoSend && decision.isAllowed
                        if committedOutcome != .noInsertion && !committedDidStreamInsert {
                            self.lastTranscription = committedText
                            self.historyStore.add(
                                committedText,
                                isPolished: committedText != transcription
                            )
                        } else if committedDidStreamInsert {
                            self.finalizeStreamingInsertionProgress(for: pipelineToken)
                        }
                        if didInsertNonEmptyText && !committedDidStreamInsert {
                            self.didInsertTextDuringCurrentSession = true
                            self.appendInsertedToSessionBuffer(committedText)
                        }
                        if effectiveAutoSend {
                            self.didAutoSendCurrentSession = true
                        }
                        self.statusText = Self.completionStatusText(
                            source: source,
                            insertionOutcome: committedOutcome,
                            textCount: committedText.count,
                            didAutoSend: effectiveAutoSend,
                            isRecording: self.isRecording,
                            isAutoSendAfterStopEnabled: self.isAutoSendAfterStopEnabled,
                            didFallBackToRawTranscription: committedPolishFallback,
                            sessionMode: sessionMode
                        )
                        if didInsertNonEmptyText {
                            if committedDidStreamInsert {
                                self.ledger.updateSuccessCharacterCount(
                                    ledgerSegId,
                                    chars: committedText.count
                                )
                            } else {
                                self.ledger.markSuccess(ledgerSegId, chars: committedText.count)
                                self.recordASROutcome(success: true, retryable: false)
                            }
                            self.reportSuccessfulInsertion(charCount: committedText.count)
                            if committedOutcome == .partialStreamingOutput {
                                // Keep the persistent terminal state honest after the shared success
                                // pulse temporarily writes its generic "transcribed" status.
                                self.statusText = Self.completionStatusText(
                                    source: source,
                                    insertionOutcome: committedOutcome,
                                    textCount: committedText.count,
                                    didAutoSend: effectiveAutoSend,
                                    isRecording: self.isRecording,
                                    isAutoSendAfterStopEnabled: self.isAutoSendAfterStopEnabled,
                                    didFallBackToRawTranscription: committedPolishFallback,
                                    sessionMode: sessionMode
                                )
                                self.onStateChanged?()
                            }
                        } else {
                            self.ledger.markEmpty(ledgerSegId)
                            self.recordASROutcome(success: true, retryable: false)
                        }
                        self.repositionRecordingIndicatorIfVisible()
                    }
                )
                guard receipt.stateCommitted else { return }
                }
            } else {
                // R4: ASR returned but produced nothing — "heard you, no text". Yellow pulse,
                // distinct from the green success and the orange-red failure.
                ledger.markEmpty(ledgerSegId)
                recordASROutcome(success: true, retryable: false)
                recordingIndicator.flashWarning(color: .systemYellow)
                announceAccessibility("没识别到内容", priority: .medium)
                if source == .manualStopFinalSegment {
                    let didSendCurrentSession = await sendCurrentSessionIfNeededAfterStop(
                        sessionToken: sessionToken,
                        workToken: pipelineToken
                    )
                    guard ownsPipeline(pipelineToken) else { return }
                    statusText = didSendCurrentSession
                        ? "最后一段没识别到内容，已发送本次内容"
                        : "最后一段没识别到内容"
                } else {
                    flashTransientStatus("⚠️ 没识别到内容")
                }
            }
        } catch is CancellationError {
            guard ownsPipeline(pipelineToken) else { return }
            // Task was cancelled (new segment arrived or listening stopped). Not a transcription
            // failure — discard the ledger segment so it doesn't sit forever in-flight, and DON'T
            // touch the failover failure counter.
            ledger.markDiscarded(ledgerSegId)
            isPolishing = false
            isProcessing = false
            onStateChanged?()
            return
        } catch {
            guard ownsPipeline(pipelineToken) else { return }
            // R4: orange-red pulse on transcription failure (keeps existing status text unchanged).
            recordingIndicator.flashWarning(color: .systemOrange)
            // R4 (T1/T2/T3): account the failure. Recoverable + still recording → queue a retry and
            // keep the segment as 重试中; otherwise it's terminal. Feed the consecutive-failure counter
            // (only recoverable errors push toward failover; permanent 4xx don't).
            let retryable = ASRService.isRecoverableError(error)
            if retryable && isRecording {
                ledger.markFailed(ledgerSegId, reason: error.localizedDescription, retryable: true)
                enqueueRetry(segId: ledgerSegId, route: ledgerRoute(for: source), audio: audioData, source: source, attempt: 0, target: target)
            } else {
                ledger.markFailed(ledgerSegId, reason: error.localizedDescription, retryable: false)
            }
            recordASROutcome(success: false, retryable: retryable)
            if isRecording {
                lastSegmentError = error.localizedDescription
                if transcriptionMode == .realtime {
                    realtimeErrorCount += 1
                    if realtimeErrorCount >= 3 {
                        statusText = "\u{26A0}\u{FE0F} 多段转写失败（\(realtimeErrorCount) 段）"
                    } else {
                        statusText = "听写中…（上一段转写失败）"
                    }
                } else {
                    statusText = "听写中…（上一段转写失败）"
                }
                announceAccessibility("转写失败，继续监听中")
                onStateChanged?()
                // Auto-recover status after 3 seconds if still recording (only if not persistent warning)
                let currentErrorCount = realtimeErrorCount
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.ownsPipeline(pipelineToken), self.isRecording else { return }
                    if self.lastSegmentError != nil && currentErrorCount < 3 {
                        self.statusText = self.listeningStatusText
                        self.lastSegmentError = nil
                        self.onStateChanged?()
                    }
                }
            } else {
                statusText = "出错：\(error.localizedDescription)"
            }
            print("[App] Transcription error: \(error)")
        }

        // Only update isProcessing if this task hasn't been superseded by a new segment
        guard ownsPipeline(pipelineToken) else { return }
        guard !Task.isCancelled else {
            isPolishing = false
            isProcessing = false
            updateRecordingIndicator(isRecording: isRecording, isProcessingAfterStop: false)
            onStateChanged?()
            return
        }
        isProcessing = false
        updateRecordingIndicator(isRecording: isRecording, isProcessingAfterStop: false)
        onStateChanged?()
    }

    private func isHallucination(_ text: String) -> Bool {
        Self.looksLikeHallucination(text)
    }

    /// Pure: ASR degeneration detector (≥10 whitespace-separated words, one word >75%).
    nonisolated static func looksLikeHallucination(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard words.count >= 10 else { return false }
        let freq = Dictionary(grouping: words, by: { $0 }).mapValues { $0.count }
        let maxCount = freq.values.max() ?? 0
        return Float(maxCount) / Float(words.count) > 0.75
    }

    func checkASR() {
        Task {
            do {
                let config = try ASRService.validatedConfig()
                let result = try await ASRService.checkHealth()
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "ASR 服务连接正常"
                    alert.informativeText = "状态：\(result.status)\n模型：\(result.model)\n健康检查：\(config.healthURL.absoluteString)"
                    alert.alertStyle = result.status == "ok" ? .informational : .warning
                    alert.addButton(withTitle: "确定")
                    alert.runModal()
                }
            } catch {
                let healthURL = (try? ASRService.validatedConfig().healthURL.absoluteString)
                    ?? ASRService.currentEndpointSummary()
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "ASR 服务检查失败"
                    alert.informativeText = "\(error.localizedDescription)\n检查目标：\(healthURL)"
                    alert.alertStyle = .critical
                    alert.addButton(withTitle: "确定")
                    alert.runModal()
                }
            }
        }
    }

    func cleanup() {
        if Thread.isMainThread {
            performCleanup()
            return
        }

        DispatchQueue.main.sync {
            self.performCleanup()
        }
    }

    private func performCleanup() {
        let pendingStartGeneration = audioStartGeneration
        let wasStarting = isStarting
        let wasRecording = isRecording
        audioStartGeneration &+= 1
        activeStartOperationID = nil
        activeStopOperationID = nil
        startupFeedbackDeadline?.cancel()
        startupFeedbackDeadline = nil
        halAvailabilityTask?.cancel()
        halAvailabilityTask = nil
        currentSessionToken?.invalidate()
        currentSessionToken = nil
        Task { [audioRecorder] in
            if wasStarting {
                let cancellation = await audioRecorder.cancelPendingStart(
                    generation: pendingStartGeneration,
                    timeout: Self.audioStartTimeout
                )
                if cancellation == .requiresStop {
                    _ = await audioRecorder.stopContinuousRecording(timeout: Self.audioStartTimeout)
                }
            } else if wasRecording {
                _ = await audioRecorder.stopContinuousRecording(timeout: Self.audioStartTimeout)
            }
        }
        isStarting = false
        isRecording = false
        activeInputDevice = nil
        currentPolishTask?.cancel()
        currentPolishTask = nil
        // R2: cancel + tear down any hybrid orchestration (this is the only guaranteed release point).
        // Bump both staleness counters so any leftover in-flight Layer A/B abandons before touching state.
        hybridGeneration &+= 1
        hybridCommitEpoch &+= 1
        layerATask?.cancel()
        layerATask = nil
        layerBTask?.cancel()
        layerBTask = nil
        layerAInFlight = false
        lastLayerASnapshotBytes = 0
        teardownHybridSafetyHooks()   // R3: detach frontmost observer + clear safety latches (before tap stop)
        provisionalController?.reset()
        provisionalController = nil
        recordingIndicator.exitProvisionalPhase()
        stopHotkeyWatchdog()
        hotkeyManager.stop()
        audioRecorder.onSegmentReady = nil
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.onSegmentDiscarded = nil
            recorder.onEngineRecoveryEvent = nil
            recorder.onProvisionalTick = nil
            recorder.onUtteranceCommit = nil
            recorder.onUtteranceDiscarded = nil
            recorder.onSegmentationFallback = nil
            recorder.onInputLevel = nil
        }
        CaretHUDWindow.shared.hide()
        // Tear down the dot panel itself, not just the state var: `exitProvisionalPhase()` is a no-op while
        // the dot is in `.processing` (gray) mode, so without an explicit hide a gray circle could survive
        // this guaranteed-release cleanup while `indicatorDisplayMode` lies that it's hidden.
        recordingIndicator.hide()
        indicatorDisplayMode = .hidden
        isStopInFlight = false
        stopInFlightStartedAt = 0
        resetCurrentSessionState()
        setSessionOutcome(nil)
        capsulePresenter.render(.hidden)
        sessionEscAllowed = false
        escapeInterceptor.uninstall()
        hotkeyManager.isEscapeInterceptActive = false
    }

    private func withMainThreadHotkeyManager(_ operation: () -> Void) {
        if Thread.isMainThread {
            operation()
            return
        }

        DispatchQueue.main.sync {
            operation()
        }
    }

    private func accessibilityAnnouncementForSessionStart(mode: SessionAIPolishMode) -> String {
        switch mode {
        case .forceDisabled:
            return "已开始连续监听，当前为原始转写模式。"
        case .forceEnabled:
            return "已开始连续监听，当前为 AI 润色模式。"
        case .followGlobalPreference:
            return "已开始连续监听。"
        }
    }

    private static func loadHotkeyPreset() -> HotkeyPreset {
        guard let rawValue = UserDefaults.standard.string(forKey: DefaultsKeys.hotkeyPreset) else {
            return .defaultPreset
        }
        return HotkeyPreset(rawValue: rawValue) ?? .defaultPreset
    }
}
