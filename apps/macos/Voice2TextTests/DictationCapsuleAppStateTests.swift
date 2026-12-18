import Foundation
import AppKit
import Testing
@testable import Voice2Text

/// P1 / P4 / Q1 接线：AppState → 胶囊、光标圆点开关、D2 提示迁移、启动取消、菜单置灰与中文化。
/// 全部注入 fake（胶囊呈现、提示条、录音器、录音指示），不读写 UserDefaults 的「录音指示」键。
@Suite("Dictation capsule wiring", .serialized)
@MainActor
struct DictationCapsuleAppStateTests {

    // MARK: - Fakes

    final class FakeRecorder: ContinuousAudioRecording, @unchecked Sendable {
        /// Not `.preferred`: a preferred device's UID is persisted to the shared UserDefaults, which
        /// races with the parallel AppState suites that assert on that key.
        static let device = ActiveInputDevice(
            id: 7, uid: nil, name: "Capsule Test Mic",
            selectionRole: .systemDefaultFallback, fallbackReason: .preferredUnavailable
        )
        private let lock = NSLock()
        private var storedOnSegmentReady: ((Data) -> Void)?
        private var holdStart = false
        private var pendingStart: CheckedContinuation<ContinuousAudioStartResult, Never>?
        private var storedStartCount = 0
        private var storedStopCount = 0
        private var storedStopResult: ContinuousAudioStopResult = .stopped(
            ContinuousAudioStopPayload(remainingAudio: nil, discard: nil)
        )

        var onSegmentReady: ((Data) -> Void)? {
            get { lock.withLock { storedOnSegmentReady } }
            set { lock.withLock { storedOnSegmentReady = newValue } }
        }
        var activeInputDevice: ActiveInputDevice? { nil }
        var shouldHoldStart: Bool {
            get { lock.withLock { holdStart } }
            set { lock.withLock { holdStart = newValue } }
        }
        var stopResult: ContinuousAudioStopResult {
            get { lock.withLock { storedStopResult } }
            set { lock.withLock { storedStopResult = newValue } }
        }
        var startCount: Int { lock.withLock { storedStartCount } }
        var stopCount: Int { lock.withLock { storedStopCount } }
        var hasPendingStart: Bool { lock.withLock { pendingStart != nil } }

        func startContinuousRecording(request: ContinuousAudioStartRequest) async -> ContinuousAudioStartResult {
            if shouldHoldStart {
                return await withCheckedContinuation { continuation in
                    lock.withLock {
                        pendingStart = continuation
                        storedStartCount += 1
                    }
                }
            }
            lock.withLock { storedStartCount += 1 }
            return .started(Self.device)
        }

        func completeStart(_ result: ContinuousAudioStartResult) {
            let continuation = lock.withLock { () -> CheckedContinuation<ContinuousAudioStartResult, Never>? in
                defer { pendingStart = nil }
                return pendingStart
            }
            continuation?.resume(returning: result)
        }

        func cancelPendingStart(generation: UInt64, timeout: TimeInterval) async -> ContinuousAudioCancellationResult {
            completeStart(.cancelled)
            return .retired
        }

        func stopContinuousRecording(timeout: TimeInterval) async -> ContinuousAudioStopResult {
            let (hold, result) = lock.withLock { () -> (OneShotResult<Void>?, ContinuousAudioStopResult) in
                storedStopCount += 1
                return (storedStopGate, storedStopResult)
            }
            if let hold { await hold.value() }
            return result
        }

        /// When set, `stopContinuousRecording` waits for `releaseStop()` (HAL stop still in flight).
        private var storedStopGate: OneShotResult<Void>?
        func holdNextStop() { lock.withLock { storedStopGate = OneShotResult<Void>() } }
        func releaseStop() {
            let gate = lock.withLock { () -> OneShotResult<Void>? in
                defer { storedStopGate = nil }
                return storedStopGate
            }
            gate?.resolve(())
        }

        func waitUntilHALAvailable() async {}
    }

    final class RecordingPresenter: DictationCapsulePresenting {
        var refreshHandler: (() -> Void)?
        private(set) var states: [DictationCapsuleState] = []
        private(set) var hudAnchors: [Bool] = []
        var last: DictationCapsuleState? { states.last }

        func render(_ state: DictationCapsuleState) {
            if states.last != state { states.append(state) }
        }
        func setInputLevel(_ rms: Float) {}
        func setHUDAnchoredAboveCapsule(_ enabled: Bool) { hudAnchors.append(enabled) }
    }

    final class Feedback: AudioSessionFeedbackPresenting {
        private(set) var shown: [(AudioSessionFeedbackSpec, CaretHUDWindow.Kind)] = []
        private(set) var announcements: [String] = []
        func show(_ spec: AudioSessionFeedbackSpec, kind: CaretHUDWindow.Kind) { shown.append((spec, kind)) }
        func hide(kind: CaretHUDWindow.Kind) {}
        func announce(_ message: String, priority: NSAccessibilityPriorityLevel) { announcements.append(message) }
        private(set) var cancelledBubbles: [String?] = []
        func showSessionCancelled(detail: String?) { cancelledBubbles.append(detail) }
    }

    final class Indicator: RecordingIndicatorControlling {
        private(set) var calls: [String] = []
        func showRecording() { calls.append("recording") }
        func showRecovering() { calls.append("recovering") }
        func showProcessing() { calls.append("processing") }
        func hide() { calls.append("hide") }
        func reposition() {}
        func flashSuccess() { calls.append("flashSuccess") }
    }

    final class Cue: RecordingCuePlaying {
        var isAvailable = true
        var unavailableReason: String?
        func play(_ event: RecordingCueEvent) {}
    }

    final class ManualScheduler: AudioDeadlineScheduling {
        final class Token: AudioDeadlineCancellation {
            var cancelled = false
            func cancel() { cancelled = true }
        }
        private var entries: [(Token, () -> Void)] = []
        func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> AudioDeadlineCancellation {
            let token = Token()
            entries.append((token, action))
            return token
        }
        @discardableResult
        func fireNext() -> Bool {
            guard let index = entries.firstIndex(where: { !$0.0.cancelled }) else { return false }
            let entry = entries.remove(at: index)
            entry.1()
            return true
        }
    }

    final class InsertionProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var storedInsertions: [String] = []
        private var storedClipboards: [String] = []
        var actions: DictationInsertionActions {
            DictationInsertionActions(
                insertText: { [weak self] text, _ in self?.lock.withLock { self?.storedInsertions.append(text) } },
                typeToken: { _ in },
                pressReturn: {},
                finalizeClipboard: { [weak self] text in self?.lock.withLock { self?.storedClipboards.append(text) } }
            )
        }
        var insertions: [String] { lock.withLock { storedInsertions } }
        var clipboards: [String] { lock.withLock { storedClipboards } }
    }

    struct Rig {
        let state: AppState
        let recorder: FakeRecorder
        let presenter: RecordingPresenter
        let feedback: Feedback
        let indicator: Indicator
        let scheduler: ManualScheduler
        let probe: InsertionProbe
    }

    private func makeRig(
        style: DictationIndicatorStyle = .both,
        meetingActive: @escaping () -> Bool = { false },
        transcript: String = "",
        holdStart: Bool = false
    ) -> Rig {
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.transcriptionMode)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.autoSendAfterStopEnabled)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.copyFullSessionToClipboardOnStop)
        let recorder = FakeRecorder()
        recorder.shouldHoldStart = holdStart
        let presenter = RecordingPresenter()
        let feedback = Feedback()
        let indicator = Indicator()
        let scheduler = ManualScheduler()
        let probe = InsertionProbe()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: Cue(),
            recordingIndicator: indicator,
            llmConfiguredProvider: { false },
            meetingRecordingProvider: meetingActive,
            audioFeedbackPresenter: feedback,
            feedbackScheduler: scheduler,
            audioTranscriber: { _, _, _ in transcript },
            insertionActions: probe.actions,
            capsulePresenter: presenter,
            indicatorStyleProvider: { style },
            historyStore: DictationCancelAndWithholdTests.FakeHistory()   // never the shared history
        )
        return Rig(state: state, recorder: recorder, presenter: presenter, feedback: feedback,
                   indicator: indicator, scheduler: scheduler, probe: probe)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Condition not reached")
    }

    private func recordingFace(_ state: DictationCapsuleState?) -> CapsuleRecordingFace? {
        if case .recording(let face) = state { return face }
        return nil
    }

    // MARK: - 胶囊生命周期 + D2

    @Test("Capsule on: warming → slow text instead of the caret startup bubble → recording")
    func startupUsesCapsuleNotCaretBubble() async {
        let rig = makeRig(holdStart: true)
        let start = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil { rig.recorder.hasPendingStart }
        #expect(rig.presenter.last == .warming(slow: false))

        #expect(rig.scheduler.fireNext())
        await waitUntil { rig.presenter.last == .warming(slow: true) }
        #expect(!rig.feedback.shown.contains { $0.1 == .startup })
        #expect(rig.feedback.announcements.contains { $0.contains("正在准备麦克风") })

        rig.recorder.completeStart(.started(FakeRecorder.device))
        await start.value
        let face = recordingFace(rig.presenter.last)
        #expect(face?.activity == .listening)
        #expect(face?.mode == .raw)
        #expect(rig.presenter.hudAnchors.last == true)
        rig.state.cleanup()
    }

    @Test("「仅光标圆点」: no capsule, caret startup bubble unchanged, HUD stays at the caret")
    func dotOnlyKeepsCaretBubble() async {
        let rig = makeRig(style: .dotOnly, holdStart: true)
        let start = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil { rig.recorder.hasPendingStart }
        #expect(rig.scheduler.fireNext())
        await waitUntil { rig.feedback.shown.contains { $0.1 == .startup } }
        rig.recorder.completeStart(.started(FakeRecorder.device))
        await start.value
        #expect(rig.presenter.states.allSatisfy { $0 == .hidden })
        #expect(rig.presenter.hudAnchors.last == false)
        #expect(rig.indicator.calls.contains("recording"))
        rig.state.cleanup()
    }

    @Test("「仅底部胶囊」 silences the caret dot; a meeting recording forces the dot back and hides the capsule")
    func capsuleOnlyFiltersDotAndMeetingRestoresIt() async {
        var meeting = false
        let rig = makeRig(style: .capsuleOnly, meetingActive: { meeting })
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.state.isRecording)
        #expect(!rig.indicator.calls.contains("recording"))
        #expect(recordingFace(rig.presenter.last) != nil)

        meeting = true
        rig.state.refreshSessionChrome()
        #expect(rig.presenter.last == .hidden)
        #expect(rig.indicator.calls.last == "recording")   // replayed onto the real dot
        rig.state.cleanup()
    }

    @Test("Stop with an inserted final segment → 「已插入 N 字 · 全文已复制」 terminal")
    func stopShowsDoneTerminal() async {
        let rig = makeRig(transcript: "你好世界")
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([1, 2]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        await rig.state.stopListening()
        let expected = DictationSessionOutcome.done(insertedChars: 4, copied: true, sent: false)
        #expect(rig.probe.clipboards == ["你好世界"])
        #expect(rig.state.lastSessionOutcome == expected)
        #expect(rig.presenter.last == .terminal(expected))
        #expect(rig.presenter.states.contains(.finishing(polishing: false, onFallback: false)))
        rig.state.cleanup()
        #expect(rig.presenter.last == .hidden)
    }

    @Test("Stop with nothing recognized → 「没识别到内容」, clipboard untouched")
    func stopShowsEmptyTerminal() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        await rig.state.stopListening()
        #expect(rig.probe.clipboards.isEmpty)
        #expect(rig.state.lastSessionOutcome == .empty)
        #expect(rig.presenter.last == .terminal(.empty))
        rig.state.cleanup()
    }

    @Test("A successful segment while recording flashes 「已转写 N 字」 in the slot")
    func segmentSuccessFlashesSlot() async {
        let rig = makeRig(transcript: "测试一下")
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([9]))
        await waitUntil { rig.probe.insertions == ["测试一下"] }
        await waitUntil { recordingFace(rig.presenter.last)?.activity == .slot(.transcribed(4)) }
        rig.state.cleanup()
    }

    @Test("A new session clears the previous terminal")
    func newSessionReplacesTerminal() async {
        let rig = makeRig(holdStart: false)
        await rig.state.startListening(mode: .forceDisabled)
        await rig.state.stopListening()
        #expect(rig.presenter.last == .terminal(.empty))
        rig.recorder.shouldHoldStart = true
        let start = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil { rig.recorder.hasPendingStart }
        #expect(rig.state.lastSessionOutcome == nil)
        #expect(rig.presenter.last == .warming(slow: false))
        rig.recorder.completeStart(.started(FakeRecorder.device))
        await start.value
        rig.state.cleanup()
    }

    // MARK: - 启动取消 / Q1 动作

    @Test("Hotkey stop during startup → 「已取消」 terminal; no extra caret bubble, announcement kept")
    func startupCancelShowsCancelledTerminal() async {
        let rig = makeRig(holdStart: true)
        let start = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil { rig.recorder.hasPendingStart }
        await rig.state.stopListening()
        await start.value
        #expect(!rig.state.isStarting && !rig.state.isRecording)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        #expect(rig.presenter.last == .terminal(.cancelled(keptChars: 0)))
        #expect(rig.feedback.shown.isEmpty)
        #expect(rig.feedback.announcements.contains { $0.contains("已取消麦克风启动") })
        rig.state.cleanup()
    }

    @Test("「仅光标圆点」: startup cancel keeps the caret bubble")
    func startupCancelDotOnlyKeepsBubble() async {
        let rig = makeRig(style: .dotOnly, holdStart: true)
        let start = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil { rig.recorder.hasPendingStart }
        await rig.state.stopListening()
        await start.value
        #expect(rig.feedback.shown.contains { $0.1 == .transient && $0.0.title == "已取消麦克风启动" })
        rig.state.cleanup()
    }

    @Test("Q1 chord abort during startup is silent: no terminal, no HUD, no announcement")
    func chordCancelDuringStartupIsSilent() async {
        let rig = makeRig(holdStart: true)
        let start = Task { await rig.state.handleHotkeyAction(.startListening(.followPreference)) }
        await waitUntil { rig.recorder.hasPendingStart }
        let announcementsBefore = rig.feedback.announcements.count
        await rig.state.handleHotkeyAction(.cancelListening(.chord))
        await start.value
        #expect(!rig.state.isStarting && !rig.state.isRecording)
        #expect(rig.state.lastSessionOutcome == nil)
        #expect(rig.state.lastAudioStartFeedback == nil)
        #expect(rig.state.statusText == "待命")
        #expect(rig.feedback.shown.isEmpty)
        #expect(rig.feedback.announcements.count == announcementsBefore)
        #expect(rig.presenter.last == .hidden)
        rig.state.cleanup()
    }

    @Test("Recording: chord before any output cancels silently; Esc cancels with the 「已取消」 terminal")
    func cancelWhileRecording() async {
        let rig = makeRig()
        await rig.state.handleHotkeyAction(.startListening(.followPreference))
        #expect(rig.state.isRecording)
        let announcementsBefore = rig.feedback.announcements.count
        await rig.state.handleHotkeyAction(.cancelListening(.chord))
        #expect(!rig.state.isRecording)
        #expect(rig.recorder.stopCount == 1)
        #expect(rig.state.lastSessionOutcome == nil)
        #expect(rig.feedback.announcements.count == announcementsBefore)

        await rig.state.handleHotkeyAction(.startListening(.followPreference))
        await rig.state.handleHotkeyAction(.cancelListening(.escape))
        #expect(!rig.state.isRecording)
        #expect(rig.recorder.stopCount == 2)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        #expect(rig.presenter.last == .terminal(.cancelled(keptChars: 0)))
        rig.state.cleanup()
    }

    @Test("「录音指示」 is locked during a session (D3)")
    func indicatorStyleLockedWhileRecording() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        rig.state.setDictationIndicatorStyle(.dotOnly)
        #expect(rig.state.dictationIndicatorStyle == .both)
        rig.state.cleanup()
    }

    // MARK: - P4 菜单

    private func allItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item -> [NSMenuItem] in
            [item] + (item.submenu.map(allItems) ?? [])
        }
    }

    private func allMenus(_ menu: NSMenu) -> [NSMenu] {
        [menu] + menu.items.compactMap(\.submenu).flatMap(allMenus)
    }

    /// Items that intentionally stay clickable while recording (design_interaction §4「不置灰」).
    /// The two caret-location toggles under 「录音指示 ▸」 change no transcription setting and apply at
    /// the next app switch, so they are not session-locked (caret tracking plan, decision 2).
    private static let alwaysEnabledActions: Set<String> = [
        "toggleRecordingCue", "openHistoryWindow", "openMeetingRecording",
        "stopMeetingRecording", "openMeetingNotes", "quitApp",
        "toggleCaretWakeElectron", "toggleCaretWakeChromium"
    ]

    @Test("Root menu and every submenu disable auto-enabling")
    func menusDisableAutoenable() {
        let rig = makeRig()
        let delegate = AppDelegate(debugAppState: rig.state)
        let menus = allMenus(delegate.buildStatusMenu())
        #expect(menus.count >= 6)   // root + 热键 / 录音指示 / 转写模式 / 切段方式 / 静音时长
        #expect(menus.allSatisfy { $0.autoenablesItems == false })
        let titles = allItems(delegate.buildStatusMenu()).map(\.title)
        #expect(titles.contains { $0.hasPrefix("录音指示：") })
        #expect(titles.contains("按住右 ⌥ 说话（短按切换）"))
        #expect(titles.contains("长按 ⌥ 说话（松开结束）"))
        #expect(titles.contains("长按左 ⌥ 说话（松开结束）"))
        rig.state.cleanup()
    }

    @Test("While recording every session setting is greyed out; the 「不置灰」 group stays enabled")
    func recordingGreysOutSessionSettings() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        let delegate = AppDelegate(debugAppState: rig.state)
        let items = allItems(delegate.buildStatusMenu())
        // Submenu parents carry AppKit's implicit `submenuAction:`; they stay openable so the lock reason
        // inside is readable — their titles carry 「（当前会话不可切换）」 instead.
        let actionable = items.filter { $0.action != nil && $0.submenu == nil }
        #expect(!actionable.isEmpty)
        for item in actionable {
            let name = NSStringFromSelector(item.action!).replacingOccurrences(of: ":", with: "")
            if Self.alwaysEnabledActions.contains(name) {
                if name != "toggleRecordingCue" {
                    #expect(item.isEnabled, "\(item.title) should stay enabled")
                }
            } else {
                #expect(!item.isEnabled, "\(item.title) (\(name)) should be greyed out while recording")
            }
        }
        let parents = items.filter { $0.submenu != nil }.map(\.title)
        #expect(parents.contains { $0.hasPrefix("听写热键") && $0.contains("当前会话不可切换") })
        #expect(parents.contains { $0.hasPrefix("录音指示") && $0.contains("当前会话不可切换") })
        rig.state.cleanup()
    }

    @Test("Idle: session settings are clickable again")
    func idleMenuEnabled() {
        let rig = makeRig()
        let delegate = AppDelegate(debugAppState: rig.state)
        let items = allItems(delegate.buildStatusMenu())
        let names = items.compactMap { $0.action.map(NSStringFromSelector) }
        #expect(names.contains("selectIndicatorStyle:"))
        for item in items where item.action.map(NSStringFromSelector) == "selectIndicatorStyle:"
            || item.action.map(NSStringFromSelector) == "openLLMSettings"
            || item.action.map(NSStringFromSelector) == "selectHotkeyPreset:" {
            #expect(item.isEnabled, "\(item.title) should be enabled when idle")
        }
        rig.state.cleanup()
    }

    @Test("Menu and status copy no longer use the English strings")
    func menuHasNoEnglishCopy() async {
        let rig = makeRig()
        let banned = ["Listening", "Restore Default", "Start Meeting", "Meeting Notes", "Quit ",
                      "Last:", "Ready", "Hotkey", "Double", "Current:", "Option:", "Press ", "Transcrib",
                      "Stopped", "Inserted", "..."]
        for phase in 0..<2 {
            if phase == 1 { await rig.state.startListening(mode: .forceDisabled) }
            let delegate = AppDelegate(debugAppState: rig.state)
            for title in allItems(delegate.buildStatusMenu()).map(\.title) {
                for word in banned {
                    #expect(!title.contains(word), "menu title \"\(title)\" still contains \"\(word)\"")
                }
            }
        }
        #expect(rig.state.statusText.hasPrefix("听写中"))
        rig.state.cleanup()
        let fresh = AppState(capsulePresenter: RecordingPresenter(), indicatorStyleProvider: { .both })
        #expect(fresh.statusText == "待命")
        fresh.cleanup()
    }
}
