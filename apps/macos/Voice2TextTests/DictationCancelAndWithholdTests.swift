import Foundation
import AppKit
import Testing
@testable import Voice2Text

/// P2 Esc 取消 + P3 插入安全的 AppState 级用例（design_interaction §7 用例 20–30、32–40、43）。
/// 全部注入 fake：Esc tap、前台 App、兜底卡片、录音器、转写、润色、插入动作；不建真实 tap、不读真实前台。
@Suite("Dictation cancel + insertion safety (AppState)", .serialized)
@MainActor
struct DictationCancelAndWithholdTests {
    typealias Capsule = DictationCapsuleAppStateTests

    // MARK: - Fakes

    final class FakeEscape: EscapeKeyIntercepting {
        private(set) var isInstalled = false
        private(set) var isUninstallPending = false
        private(set) var installCount = 0
        private(set) var uninstallCount = 0
        private(set) var refreshCount = 0
        var onTornDown: (() -> Void)?
        /// Simulate a swallowed keyDown whose keyUp has not arrived: uninstall is deferred.
        var defersUninstall = false
        /// Simulate a missing Accessibility permission.
        var installSucceeds = true
        private var onCancel: (() -> Void)?
        private var context: (() -> EscCancelContext)?
        private var policy = EscCancelTapPolicy()

        func install(context: @escaping () -> EscCancelContext, onCancel: @escaping () -> Void) -> Bool {
            installCount += 1
            guard installSucceeds else { return false }
            isInstalled = true
            isUninstallPending = false
            self.context = context
            self.onCancel = onCancel
            return true
        }

        func refreshContext() { refreshCount += 1 }

        /// The handler the tap would dispatch for the current install (to replay it late).
        var cancelHandler: (() -> Void)? { onCancel }

        func uninstall() {
            guard isInstalled else { return }
            uninstallCount += 1
            if defersUninstall {
                isUninstallPending = true
                return
            }
            isInstalled = false
            onTornDown?()
        }

        /// The deferred keyUp / 1 s timer of an old uninstall fires (no-op once re-installed).
        func fireDeferredUninstall() {
            guard isUninstallPending else { return }
            isUninstallPending = false
            isInstalled = false
            onTornDown?()
        }

        /// Simulate a bare Esc keyDown + keyUp through the real decision table.
        @discardableResult
        func pressEscape() -> EscCancelDecision {
            guard isInstalled else { return .pass }
            let decision = policy.decide(EscKeyEvent(isKeyDown: true), context: context?() ?? EscCancelContext(isCancellable: false))
            _ = policy.decide(EscKeyEvent(isKeyDown: false), context: EscCancelContext(isCancellable: false))
            if decision == .swallowAndCancel { onCancel?() }
            return decision
        }
    }

    final class FakeTargets: InsertionTargetProviding, @unchecked Sendable {
        static let a = InsertionTarget(pid: 1001, bundleId: "com.tencent.xinWeChat", displayName: "微信")
        static let b = InsertionTarget(pid: 1002, bundleId: "com.apple.Safari", displayName: "Safari")
        private let lock = NSLock()
        private var storedTarget: InsertionTarget? = FakeTargets.a
        private var storedSecure = SecureInputState.off
        var target: InsertionTarget? {
            get { lock.withLock { storedTarget } }
            set { lock.withLock { storedTarget = newValue } }
        }
        var secure: SecureInputState {
            get { lock.withLock { storedSecure } }
            set { lock.withLock { storedSecure = newValue } }
        }
        func currentTarget() -> InsertionTarget? { target }
        func secureInputState() -> SecureInputState { secure }
    }

    final class FakeCard: InsertFallbackCardPresenting {
        private(set) var items: [InsertFallbackItem] = []
        func present(_ item: InsertFallbackItem) { items.append(item) }
        func reopen() {}
        var recentCount: Int { items.count }
        func dismiss() {}
    }

    /// Ordered log of every physical text action.
    final class ActionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storedEvents: [String] = []
        private var storedInsertions: [String] = []
        private var storedTyped: [String] = []
        private var storedReturns = 0
        private var storedFinalized: [String] = []

        func actions(pasteboard: FakePasteboard? = nil) -> DictationInsertionActions {
            DictationInsertionActions(
                insertText: { [self] text, autoSend in
                    if let pasteboard {
                        TextInserter.insertText(text, shouldPressReturnAfterInsert: autoSend, pasteboard: pasteboard,
                                                postPaste: {}, sleep: { _ in }, pressReturn: {})
                    }
                    lock.withLock {
                        storedEvents.append("insert:\(text)")
                        storedInsertions.append(text)
                        if autoSend { storedReturns += 1; storedEvents.append("return") }
                    }
                },
                typeToken: { [self] token in lock.withLock { storedTyped.append(token); storedEvents.append("type:\(token)") } },
                pressReturn: { [self] in lock.withLock { storedReturns += 1; storedEvents.append("return") } },
                finalizeClipboard: { [self] text in
                    pasteboard?.writeString(text)
                    lock.withLock { storedFinalized.append(text); storedEvents.append("finalize:\(text)") }
                }
            )
        }
        var insertions: [String] { lock.withLock { storedInsertions } }
        var typed: [String] { lock.withLock { storedTyped } }
        var returns: Int { lock.withLock { storedReturns } }
        var finalized: [String] { lock.withLock { storedFinalized } }
    }

    final class Transcriber: @unchecked Sendable {
        enum Response { case text(String), gated(OneShotResult<String>) }
        private let lock = NSLock()
        private var responses: [Response]
        private let fallback: String
        private var storedCalls = 0

        init(_ responses: [Response] = [], fallback: String = "") {
            self.responses = responses
            self.fallback = fallback
        }
        var calls: Int { lock.withLock { storedCalls } }
        var closure: DictationAudioTranscriber {
            { [self] _, _, _ in
                let response = lock.withLock { () -> Response in
                    storedCalls += 1
                    return responses.isEmpty ? .text(fallback) : responses.removeFirst()
                }
                switch response {
                case .text(let text): return text
                case .gated(let gate): return await gate.value()
                }
            }
        }
    }

    /// Polish stream: `tokens`, with an optional hook / gate before a token index.
    final class Polish: @unchecked Sendable {
        let tokens: [String]
        let hooks: [Int: @Sendable () -> Void]
        let gateIndex: Int?
        /// Throw a (non-cancellation) error before this token index: the LLM stream breaks midway.
        let throwIndex: Int?
        let gate = OneShotResult<Void>()
        private let lock = NSLock()
        private var storedFinished = false
        struct StreamBroke: Error {}
        init(_ tokens: [String], hooks: [Int: @Sendable () -> Void] = [:], gateIndex: Int? = nil, throwIndex: Int? = nil) {
            self.tokens = tokens
            self.hooks = hooks
            self.gateIndex = gateIndex
            self.throwIndex = throwIndex
        }
        var finished: Bool { lock.withLock { storedFinished } }
        var closure: DictationPolishStreamer {
            { [self] _, _, onToken in
                defer { lock.withLock { storedFinished = true } }
                for (i, token) in tokens.enumerated() {
                    if i == gateIndex { await gate.value() }
                    if i == throwIndex { throw StreamBroke() }
                    hooks[i]?()
                    try await onToken(token)
                }
            }
        }
    }

    final class Sink: ProvisionalKeystrokeSink, @unchecked Sendable {
        private let lock = NSLock()
        private var storedBackspaces = 0
        private var storedTyped = ""
        func backspace(_ count: Int) { lock.withLock { storedBackspaces += count } }
        func type(_ text: String) { lock.withLock { storedTyped += text } }
        var backspaces: Int { lock.withLock { storedBackspaces } }
        var typed: String { lock.withLock { storedTyped } }
    }

    /// In-memory history (never the shared singleton / the user's persisted history).
    final class FakeHistory: TranscriptionHistoryWriting {
        private(set) var entries: [(id: UUID, text: String)] = []
        func add(_ text: String, isPolished: Bool) { entries.append((UUID(), text)) }
        func upsert(id: UUID, timestamp: Date, text: String, isPolished: Bool) {
            if let i = entries.firstIndex(where: { $0.id == id }) {
                entries[i].text = text
            } else {
                entries.append((id, text))
            }
        }
        var texts: [String] { entries.map(\.text) }
    }

    struct Rig {
        let state: AppState
        let recorder: Capsule.FakeRecorder
        let presenter: Capsule.RecordingPresenter
        let feedback: Capsule.Feedback
        let escape: FakeEscape
        let targets: FakeTargets
        let card: FakeCard
        let log: ActionLog
        let transcriber: Transcriber
        let executor: DictationInsertionExecutor
        let history: FakeHistory
    }

    private func makeRig(
        transcriber: Transcriber = Transcriber(),
        polish: Polish? = nil,
        llmConfigured: Bool = false,
        autoSend: Bool = false,
        meetingActive: @escaping () -> Bool = { false },
        holdStart: Bool = false,
        pasteboard: FakePasteboard? = nil,
        targets: FakeTargets = FakeTargets(),
        style: DictationIndicatorStyle = .both
    ) -> Rig {
        let recorder = Capsule.FakeRecorder()
        recorder.shouldHoldStart = holdStart
        let presenter = Capsule.RecordingPresenter()
        let feedback = Capsule.Feedback()
        let escape = FakeEscape()
        let card = FakeCard()
        let log = ActionLog()
        let executor = DictationInsertionExecutor()
        let history = FakeHistory()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: Capsule.Cue(),
            recordingIndicator: Capsule.Indicator(),
            llmConfiguredProvider: { llmConfigured },
            meetingRecordingProvider: meetingActive,
            audioFeedbackPresenter: feedback,
            feedbackScheduler: Capsule.ManualScheduler(),
            audioTranscriber: transcriber.closure,
            polishStreamer: polish?.closure ?? Self.noPolish,
            insertionExecutor: executor,
            insertionActions: log.actions(pasteboard: pasteboard),
            capsulePresenter: presenter,
            indicatorStyleProvider: { style },
            escapeInterceptor: escape,
            insertionTargetProvider: targets,
            fallbackCard: card,
            historyStore: history
        )
        // Per-instance overrides: never touch the shared UserDefaults (other suites run in parallel).
        state.debugAutoSendOverride = autoSend
        state.debugTranscriptionModeOverride = .standard
        return Rig(state: state, recorder: recorder, presenter: presenter, feedback: feedback, escape: escape,
                   targets: targets, card: card, log: log, transcriber: transcriber, executor: executor,
                   history: history)
    }

    private static let noPolish: DictationPolishStreamer = { @Sendable _, _, _ in }

    private func finish(_ rig: Rig) {
        rig.state.cleanup()
    }

    private func waitUntil(_ what: String = "", _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        Issue.record("Condition not reached: \(what)")
    }

    private func waitIdle(_ rig: Rig) async {
        await waitUntil("session idle") { !rig.state.isRecording && !rig.state.isStarting && !rig.state.isProcessing }
        await waitUntil("stop settled") { !rig.state.isSessionConfigurationLocked }
    }

    private func recordingFace(_ state: DictationCapsuleState?) -> CapsuleRecordingFace? {
        if case .recording(let face) = state { return face }
        return nil
    }

    // MARK: - P2 Esc 取消

    @Test("29: Esc tap is installed at start and removed after stop / failed start / cancel / cleanup; never during a meeting")
    func escapeTapLifecycle() async {
        var meeting = false
        let rig = makeRig(meetingActive: { meeting })
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.escape.isInstalled && rig.escape.installCount == 1)
        await rig.state.stopListening()
        #expect(!rig.escape.isInstalled)

        rig.recorder.shouldHoldStart = true
        let failing = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil("pending start") { rig.recorder.hasPendingStart }
        #expect(rig.escape.isInstalled)   // starting is cancellable
        rig.recorder.completeStart(.failed(.engineStartFailed))
        await failing.value
        #expect(!rig.escape.isInstalled)

        rig.recorder.shouldHoldStart = false
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.escape.pressEscape() == .swallowAndCancel)
        await waitIdle(rig)
        #expect(!rig.escape.isInstalled)

        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.escape.isInstalled)
        rig.state.cleanup()
        #expect(!rig.escape.isInstalled)

        meeting = true
        let installsBefore = rig.escape.installCount
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.escape.installCount == installsBefore)
        #expect(!rig.escape.isInstalled)
        finish(rig)
    }

    @Test("20: Esc while starting cancels the pending start → 「已取消」")
    func escapeDuringStartup() async {
        let rig = makeRig(holdStart: true)
        let start = Task { await rig.state.startListening(mode: .forceDisabled) }
        await waitUntil("pending start") { rig.recorder.hasPendingStart }
        #expect(rig.escape.pressEscape() == .swallowAndCancel)
        await start.value
        await waitUntil("cancelled") { rig.state.lastSessionOutcome == .cancelled(keptChars: 0) }
        #expect(!rig.state.isStarting && !rig.state.isRecording)
        #expect(!rig.recorder.hasPendingStart)
        #expect(rig.state.lastAudioStartFeedback?.title == "已取消麦克风启动")
        finish(rig)
    }

    @Test("21/23: Esc while recording drops the tail audio (no ASR), stops once, no clipboard, no ↵, no cue")
    func escapeWhileRecording() async {
        let transcriber = Transcriber(fallback: "不该出现的尾段")
        let rig = makeRig(transcriber: transcriber, autoSend: true)
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([1, 2, 3]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        rig.escape.pressEscape()
        await waitIdle(rig)
        #expect(transcriber.calls == 0)
        #expect(rig.recorder.stopCount == 1)
        #expect(rig.log.insertions.isEmpty && rig.log.finalized.isEmpty && rig.log.returns == 0)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        #expect(rig.presenter.last == .terminal(.cancelled(keptChars: 0)))
        #expect(rig.feedback.announcements.contains { $0.hasPrefix("已取消本次听写") })
        #expect(!rig.escape.isInstalled)
        finish(rig)
    }

    @Test("22/24: landed segment and its history stay; the in-flight segment and the retry are discarded")
    func cancelKeepsLandedText() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.text("第一段文字甲"), .gated(gate)])
        let rig = makeRig(transcriber: transcriber, autoSend: true)
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("first insertion") { rig.log.insertions == ["第一段文字甲"] }
        rig.recorder.onSegmentReady?(Data([2]))
        await waitUntil("second ASR in flight") { transcriber.calls == 2 }
        rig.state.debugEnqueueRetryForTesting(Data([3]))

        rig.escape.pressEscape()
        await waitIdle(rig)
        gate.resolve("第二段不该插入")
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(rig.log.insertions == ["第一段文字甲"])
        #expect(rig.log.finalized.isEmpty)
        #expect(rig.log.returns == 0)
        #expect(rig.state.debugLastCancelDiscardedCount == 1)     // the sent segment (retry discarded by the fence)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 6))
        let texts = rig.history.texts
        #expect(texts.contains("第一段文字甲"))
        #expect(!texts.contains("第二段不该插入"))
        finish(rig)
    }

    @Test("25/D: cancel during the polish stream keeps typed tokens (history + kept chars), later tokens are rejected")
    func cancelDuringPolishStream() async {
        let polish = Polish(["甲", "乙", "丙", "丁"], gateIndex: 2)
        let rig = makeRig(transcriber: Transcriber(fallback: "原文"), polish: polish, llmConfigured: true)
        await rig.state.startListening(mode: .forceEnabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("two tokens typed") { rig.log.typed == ["甲", "乙"] }
        rig.escape.pressEscape()
        await waitIdle(rig)
        polish.gate.resolve(())
        await waitUntil("stream finished") { polish.finished }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(rig.log.typed == ["甲", "乙"])
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 2))
        #expect(rig.history.texts.contains("甲乙"))
        #expect(rig.log.finalized.isEmpty)
        finish(rig)
    }

    @Test("26: Esc while stop waits for the tail → tail result dropped, no ↵, single teardown")
    func cancelDuringStopInFlight() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber, autoSend: true)
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([4]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        let stop = Task { await rig.state.stopListening() }
        await waitUntil("tail ASR in flight") { transcriber.calls == 1 }
        #expect(rig.state.isEscCancellable)
        #expect(rig.escape.pressEscape() == .swallowAndCancel)
        await waitUntil("cancel requested") { rig.state.sessionCancelRequested }
        gate.resolve("尾段")
        await stop.value
        await waitIdle(rig)
        #expect(rig.log.insertions.isEmpty)
        #expect(rig.log.returns == 0)
        #expect(rig.log.finalized.isEmpty)
        #expect(rig.recorder.stopCount == 1)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        finish(rig)
    }

    @Test("27: hybrid provisional is backspaced on cancel; > 64 chars or no-correction targets keep it as inserted")
    func cancelRetractsHybridProvisional() async {
        let long = String(repeating: "长", count: 70)
        for (text, canCorrect, expectedBackspaces, kept) in [
            ("你好", true, 2, 0),
            (long, true, 0, 70),
            ("嗯嗯", false, 0, 2)
        ] {
            let rig = makeRig()
            await rig.state.startListening(mode: .forceDisabled)
            let queue = DispatchQueue(label: "test.cancel.hybrid")
            let sink = Sink()
            let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
            controller.updateProvisional(to: text)
            controller.canCorrect = canCorrect
            queue.sync {}
            rig.state.debugInstallHybridProvisionalForTesting(controller, lastLayerASnapshotBytes: 0)
            rig.escape.pressEscape()
            await waitIdle(rig)
            queue.sync {}
            #expect(sink.backspaces == expectedBackspaces)
            #expect(controller.provisional.isEmpty)
            #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: kept))
            #expect(rig.history.texts.contains(text) == (kept > 0))
            #expect(rig.log.finalized.isEmpty)
            finish(rig)
        }
    }

    @Test("28: producers are fenced before the barrier — a queued insertion is rejected without side effects")
    func fenceBeforeBarrier() async {
        let rig = makeRig(transcriber: Transcriber(fallback: "排队中的段"))
        await rig.state.startListening(mode: .forceDisabled)
        let entered = OneShotResult<Void>()
        let release = DispatchSemaphore(value: 0)
        rig.executor.debugBlockQueue(entered: entered, release: release)
        await entered.value()
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("insertion queued") { rig.executor.debugPendingItemCount == 1 }
        let cancel = Task { await rig.state.cancelListening(reason: .escape) }
        await waitUntil("fence applied") { rig.state.sessionCancelRequested }
        release.signal()
        await cancel.value
        await waitIdle(rig)
        #expect(rig.log.insertions.isEmpty)
        #expect(rig.state.debugLastCancelDiscardedCount == 1)
        #expect(!rig.history.texts.contains("排队中的段"))
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        finish(rig)
    }

    @Test("30/D9: a chord after the session produced output is ignored")
    func chordIgnoredAfterOutput() async {
        let rig = makeRig(transcriber: Transcriber(fallback: "有内容"))
        await rig.state.handleHotkeyAction(.startListening(.followPreference))
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("inserted") { rig.log.insertions == ["有内容"] }
        await rig.state.handleHotkeyAction(.cancelListening(.chord))
        #expect(rig.state.isRecording)
        #expect(rig.recorder.stopCount == 0)
        finish(rig)
    }

    // MARK: - P3 插入安全

    @Test("32/33/34/39/40: segments bound to A are withheld after switching to B; later segments land in B")
    func withheldAfterSwitch() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate), .text("第二段"), .text("第三段")])
        let rig = makeRig(transcriber: transcriber)
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))               // bound A
        await waitUntil("first ASR") { transcriber.calls == 1 }
        rig.recorder.onSegmentReady?(Data([2]))               // bound A while waiting behind segment 1
        try? await Task.sleep(nanoseconds: 20_000_000)
        rig.targets.target = FakeTargets.b                    // user switches apps
        gate.resolve("第一段")
        await waitUntil("two withheld") { rig.card.items.count == 2 }
        #expect(rig.log.insertions.isEmpty)
        #expect(rig.card.items.map(\.text) == ["第一段", "第二段"])
        #expect(rig.card.items.first?.reason == .targetChanged(from: FakeTargets.a, to: FakeTargets.b))
        let snap = rig.state.debugLedgerSnapshot
        #expect(snap.withheld == 2 && snap.success == 0)
        #expect(snap.recentSuccessAt > 0)
        #expect(rig.state.debugSessionInsertedText.isEmpty)
        #expect(rig.presenter.states.contains { recordingFace($0)?.activity == .slot(.withheld) })

        rig.recorder.onSegmentReady?(Data([3]))               // bound B → lands
        await waitUntil("third inserted") { rig.log.insertions == ["第三段"] }
        #expect(rig.state.sessionClipboardText == "第一段第二段第三段")
        #expect(rig.state.debugSessionInsertedText == "第三段")

        await rig.state.stopListening()
        #expect(rig.log.finalized == ["第一段第二段第三段"])
        #expect(rig.state.lastSessionOutcome == .partial(insertedChars: 3, withheldSegments: 2, copied: true))
        let texts = rig.history.texts
        #expect(texts.contains("第三段") && !texts.contains("第一段"))
        finish(rig)
    }

    @Test("35: a retry is judged against the original segment's target")
    func retryUsesOriginalTarget() async {
        let rig = makeRig(transcriber: Transcriber(fallback: "重试文本"))
        await rig.state.startListening(mode: .forceDisabled)
        rig.targets.target = FakeTargets.b
        rig.state.debugEnqueueRetryForTesting(Data([7]), target: FakeTargets.a)
        rig.state.debugPumpRetryQueueForTesting()
        await waitUntil("retry withheld") { rig.card.items.count == 1 }
        #expect(rig.log.insertions.isEmpty)
        #expect(rig.card.items.first?.text == "重试文本")
        #expect(rig.state.debugLedgerSnapshot.withheld == 1)
        finish(rig)
    }

    @Test("Secure Input in the target → withheld with the password-field reason")
    func secureInputWithheld() async {
        let rig = makeRig(transcriber: Transcriber(fallback: "密码框里不能贴"))
        rig.targets.secure = SecureInputState(isActive: true, holderPID: FakeTargets.a.pid)
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("withheld") { rig.card.items.count == 1 }
        #expect(rig.card.items.first?.reason == .secureInput)
        #expect(rig.log.insertions.isEmpty)
        finish(rig)
    }

    @Test("36: a withheld tail presses no ↵ but still reaches the session clipboard")
    func withheldTailNoReturn() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber, autoSend: true)
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([5]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        let stop = Task { await rig.state.stopListening() }   // tail bound to A here
        await waitUntil("tail ASR") { transcriber.calls == 1 }
        rig.targets.target = FakeTargets.b
        gate.resolve("尾段")
        await stop.value
        #expect(rig.log.insertions.isEmpty)
        #expect(rig.log.returns == 0)
        #expect(rig.card.items.map(\.text) == ["尾段"])
        #expect(rig.log.finalized == ["尾段"])
        #expect(rig.state.lastSessionOutcome == .partial(insertedChars: 0, withheldSegments: 1, copied: true))
        finish(rig)
    }

    @Test("36/D12: without a tail, auto-send only fires when the frontmost app is still the last insertion target")
    func autoSendGuard() async {
        for switchAway in [true, false] {
            let rig = makeRig(transcriber: Transcriber(fallback: "已插入的段"), autoSend: true)
            await rig.state.startListening(mode: .forceDisabled)
            rig.recorder.onSegmentReady?(Data([1]))
            await waitUntil("inserted") { rig.log.insertions == ["已插入的段"] }
            await waitUntil("idle processing") { !rig.state.isProcessing }
            if switchAway { rig.targets.target = FakeTargets.b }
            await rig.state.stopListening()
            #expect(rig.log.returns == (switchAway ? 0 : 1))
            #expect(rig.log.finalized == ["已插入的段"])
            finish(rig)
        }
    }

    @Test("37: polish stream — withheld before the first token: nothing typed, the card gets the full polish")
    func polishDivertedBeforeFirstToken() async {
        let targets = FakeTargets()
        let polish = Polish(["甲", "乙", "丙"], hooks: [0: { targets.target = FakeTargets.b }])
        let rig = makeRig(transcriber: Transcriber(fallback: "原文"), polish: polish, llmConfigured: true, targets: targets)
        await rig.state.startListening(mode: .forceEnabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("card") { rig.card.items.count == 1 }
        await waitUntil("processing done") { !rig.state.isProcessing }
        #expect(rig.log.typed.isEmpty)
        #expect(rig.log.insertions.isEmpty)
        #expect(rig.card.items.first?.text == "甲乙丙")
        #expect(rig.card.items.first?.typedPrefixChars == 0)
        #expect(rig.state.debugLedgerSnapshot.withheld == 1)
        finish(rig)
    }

    @Test("37: polish stream — withheld mid-stream: typed prefix stays, card gets the full text, no resume on switching back")
    func polishDivertedMidStream() async {
        let targets = FakeTargets()
        let polish = Polish(["甲", "乙", "丙", "丁"], hooks: [
            2: { targets.target = FakeTargets.b },
            3: { targets.target = FakeTargets.a }      // sticky: switching back does not resume
        ])
        let rig = makeRig(transcriber: Transcriber(fallback: "原文"), polish: polish, llmConfigured: true, targets: targets)
        await rig.state.startListening(mode: .forceEnabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("card") { rig.card.items.count == 1 }
        await waitUntil("processing done") { !rig.state.isProcessing }
        #expect(rig.log.typed == ["甲", "乙"])
        #expect(rig.card.items.first?.text == "甲乙丙丁")
        #expect(rig.card.items.first?.typedPrefixChars == 2)
        #expect(rig.state.sessionClipboardText == "甲乙丙丁")
        #expect(rig.state.debugSessionInsertedText == "甲乙")
        let snap = rig.state.debugLedgerSnapshot
        #expect(snap.success == 1 && snap.successfulCharacters == 2 && snap.withheld == 0)
        #expect(rig.history.texts.contains("甲乙"))
        finish(rig)
    }

    @Test("38/D6: app switch with an EMPTY provisional keeps Layer B alive → its final text goes to the card")
    func hybridEmptyProvisionalSwitch() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber)
        await rig.state.startListening(mode: .forceDisabled)
        rig.state.debugTranscriptionModeOverride = .hybrid   // standard session + hybrid controller (H3 reads the mode)
        let queue = DispatchQueue(label: "test.d6.empty")
        let sink = Sink()
        let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
        rig.state.debugInstallHybridProvisionalForTesting(controller, lastLayerASnapshotBytes: 0)
        rig.state.debugDispatchLayerBForTesting(Data(repeating: 1, count: 32))
        await waitUntil("Layer B ASR") { transcriber.calls == 1 }
        rig.targets.target = FakeTargets.b
        rig.state.debugSimulateFrontmostAppChange(bundleIdentifier: FakeTargets.b.bundleId, target: FakeTargets.b)
        gate.resolve("定稿文字")
        await rig.state.debugAwaitLayerB()
        queue.sync {}
        #expect(rig.card.items.map(\.text) == ["定稿文字"])
        #expect(rig.card.items.first?.reason == .targetChanged(from: FakeTargets.a, to: FakeTargets.b))
        #expect(sink.typed.isEmpty && sink.backspaces == 0)
        #expect(rig.state.debugLedgerSnapshot.withheld == 1)
        #expect(rig.state.sessionClipboardText == "定稿文字")
        finish(rig)
    }

    @Test("38: app switch with a NON-empty provisional keeps the existing H3 behaviour (promote, B abandoned)")
    func hybridNonEmptyProvisionalSwitch() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber)
        await rig.state.startListening(mode: .forceDisabled)
        rig.state.debugTranscriptionModeOverride = .hybrid   // standard session + hybrid controller (H3 reads the mode)
        let queue = DispatchQueue(label: "test.d6.nonempty")
        let sink = Sink()
        let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
        controller.updateProvisional(to: "你好")
        queue.sync {}
        rig.state.debugInstallHybridProvisionalForTesting(controller, lastLayerASnapshotBytes: 0)
        rig.state.debugDispatchLayerBForTesting(Data(repeating: 1, count: 32))
        await waitUntil("Layer B ASR") { transcriber.calls == 1 }
        rig.targets.target = FakeTargets.b
        rig.state.debugSimulateFrontmostAppChange(bundleIdentifier: FakeTargets.b.bundleId, target: FakeTargets.b)
        gate.resolve("你好世界")
        try? await Task.sleep(nanoseconds: 50_000_000)
        queue.sync {}
        #expect(rig.card.items.isEmpty)
        #expect(rig.state.lastTranscription == "你好")
        #expect(sink.backspaces == 0 && sink.typed == "你好")
        #expect(rig.state.debugLedgerSnapshot.discarded == 1)
        finish(rig)
    }

    @Test("43: finalize is the last clipboard write; each segment restored before it, nothing after")
    func finalizeIsLastClipboardWrite() async {
        let pasteboard = FakePasteboard(initial: "原")
        let transcriber = Transcriber([.text("一"), .text("二"), .text("三")])
        let rig = makeRig(transcriber: transcriber, pasteboard: pasteboard)
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([9]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("one") { rig.log.insertions == ["一"] }
        rig.recorder.onSegmentReady?(Data([2]))
        await waitUntil("two") { rig.log.insertions == ["一", "二"] }
        await rig.state.stopListening()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(pasteboard.writes == ["一", "原", "二", "原", "三", "原", "一二三"])
        #expect(pasteboard.current == "一二三")
        finish(rig)
    }
}

// MARK: - 审查修复（C1–C8、交互 R-2/R-3/R-4/R-9、程序 G-4，交互 §7 缺口）

extension DictationCancelAndWithholdTests {
    /// Hybrid rig: standard session + an installed provisional controller (H3 / H1 read the mode).
    private func installHybrid(_ rig: Rig, provisional: String, regionPID: pid_t?) -> (ProvisionalTextController, Sink, DispatchQueue) {
        rig.state.debugTranscriptionModeOverride = .hybrid
        let queue = DispatchQueue(label: "test.review.hybrid.\(UUID().uuidString)")
        let sink = Sink()
        let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
        if !provisional.isEmpty { controller.updateProvisional(to: provisional) }
        queue.sync {}
        rig.state.debugInstallHybridProvisionalForTesting(controller, lastLayerASnapshotBytes: 0)
        rig.state.debugSetProvisionalTargetPIDForTesting(regionPID)
        return (controller, sink, queue)
    }

    @Test("C1: three segments queued, Esc while stop waits for the chain → the waiting links never transcribe or insert")
    func cancelDuringStopWithQueuedChain() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate), .text("第二段"), .text("第三段")])
        let rig = makeRig(transcriber: transcriber, autoSend: true)
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("first ASR") { transcriber.calls == 1 }
        rig.recorder.onSegmentReady?(Data([2]))
        rig.recorder.onSegmentReady?(Data([3]))
        try? await Task.sleep(nanoseconds: 30_000_000)        // both waiting links exist
        let stop = Task { await rig.state.stopListening() }
        await waitUntil("stop in flight") { rig.state.debugIsStopInFlight }
        #expect(rig.escape.pressEscape() == .swallowAndCancel)
        await waitUntil("fence") { rig.state.sessionCancelRequested }
        gate.resolve("第一段")
        await stop.value
        await waitIdle(rig)
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(transcriber.calls == 1)
        #expect(rig.log.insertions.isEmpty && rig.log.returns == 0 && rig.log.finalized.isEmpty)
        #expect(rig.history.texts.isEmpty)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        finish(rig)
    }

    @Test("C1: Esc while recording with a backlog, HAL stop still running → the waiting links stay fenced")
    func cancelWhileRecordingWithQueuedChain() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate), .text("第二段"), .text("第三段")])
        let rig = makeRig(transcriber: transcriber)
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("first ASR") { transcriber.calls == 1 }
        rig.recorder.onSegmentReady?(Data([2]))
        rig.recorder.onSegmentReady?(Data([3]))
        try? await Task.sleep(nanoseconds: 30_000_000)
        rig.recorder.holdNextStop()
        rig.escape.pressEscape()
        await waitUntil("fence") { rig.state.sessionCancelRequested }
        gate.resolve("第一段")
        try? await Task.sleep(nanoseconds: 80_000_000)        // the session token is still valid here
        #expect(transcriber.calls == 1)
        #expect(rig.log.insertions.isEmpty)
        rig.recorder.releaseStop()
        await waitIdle(rig)
        #expect(rig.history.texts.isEmpty)
        finish(rig)
    }

    @Test("C2: during the stop flow an app switch / keystroke / silent switch keeps the provisional; no switch backspaces it")
    func cancelDuringHybridStopRespectsOwnership() async {
        enum Variant: CaseIterable { case switchNotified, intervention, silentSwitch, control }
        for variant in Variant.allCases {
            let gate = OneShotResult<String>()
            let transcriber = Transcriber([.gated(gate)])
            let rig = makeRig(transcriber: transcriber)
            rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([9]), discard: nil))
            await rig.state.startListening(mode: .forceDisabled)
            let (controller, sink, queue) = installHybrid(rig, provisional: "你好", regionPID: FakeTargets.a.pid)
            let stop = Task { await rig.state.stopListening() }
            await waitUntil("tail Layer B ASR") { transcriber.calls == 1 }
            switch variant {
            case .switchNotified:
                rig.targets.target = FakeTargets.b
                rig.state.debugSimulateFrontmostAppChange(bundleIdentifier: FakeTargets.b.bundleId, target: FakeTargets.b)
            case .intervention:
                rig.state.debugSimulateUserIntervention()
            case .silentSwitch:
                rig.targets.target = FakeTargets.b
            case .control:
                break
            }
            #expect(rig.escape.pressEscape() == .swallowAndCancel)
            await waitUntil("fence") { rig.state.sessionCancelRequested }
            gate.resolve("你好世界")
            await stop.value
            await waitIdle(rig)
            queue.sync {}
            #expect(controller.provisional.isEmpty)
            #expect(rig.card.items.isEmpty, "Layer B after the cancel publishes nothing (\(variant))")
            if variant == .control {
                #expect(sink.backspaces == 2)
                #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
            } else {
                #expect(sink.backspaces == 0, "\(variant)")
                #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 2), "\(variant)")
                #expect(rig.history.texts.contains("你好"))
            }
            #expect(sink.typed == "你好")                     // the Layer B final never typed
            finish(rig)
        }
    }

    @Test("C3: a Layer A result is not typed under Secure Input or after the region's app lost the front")
    func layerARechecksAfterASR() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        let (controller, sink, queue) = installHybrid(rig, provisional: "", regionPID: nil)
        rig.targets.secure = SecureInputState(isActive: true, holderPID: FakeTargets.a.pid)
        rig.state.debugApplyLayerAHypothesisForTesting("密码")
        queue.sync {}
        #expect(controller.provisional.isEmpty && sink.typed.isEmpty)

        rig.targets.secure = .off
        rig.state.debugApplyLayerAHypothesisForTesting("你好")
        queue.sync {}
        #expect(controller.provisional == "你好" && sink.typed == "你好")

        rig.targets.target = FakeTargets.b                     // caret now in another app, no H3 yet
        rig.state.debugApplyLayerAHypothesisForTesting("你好世界")
        queue.sync {}
        #expect(controller.provisional == "你好" && sink.typed == "你好")
        finish(rig)
    }

    @Test("C4: an auto-send ↵ queued behind a paste is dropped by Esc and by an app switch at the queue")
    func autoSendGuardedAtQueue() async {
        for cancel in [true, false] {
            let rig = makeRig(transcriber: Transcriber(fallback: "已插入"), autoSend: true)
            await rig.state.startListening(mode: .forceDisabled)
            rig.recorder.onSegmentReady?(Data([1]))
            await waitUntil("inserted") { rig.log.insertions == ["已插入"] }
            await waitUntil("idle processing") { !rig.state.isProcessing }
            let entered = OneShotResult<Void>()
            let release = DispatchSemaphore(value: 0)
            rig.executor.debugBlockQueue(entered: entered, release: release)
            await entered.value()
            let stop = Task { await rig.state.stopListening() }
            await waitUntil("↵ queued") { rig.executor.debugPendingItemCount == 1 }
            if cancel {
                #expect(rig.escape.pressEscape() == .swallowAndCancel)
                await waitUntil("fence") { rig.state.sessionCancelRequested }
            } else {
                rig.targets.target = FakeTargets.b
            }
            release.signal()
            await stop.value
            await waitIdle(rig)
            #expect(rig.log.returns == 0, "cancel=\(cancel)")
            if cancel {
                #expect(rig.log.finalized.isEmpty)
                #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 3))
            } else {
                #expect(rig.log.finalized == ["已插入"])
            }
            finish(rig)
        }
    }

    @Test("C4: the queue-side ↵ check refuses Secure Input and a changed target")
    func autoSendExecutionPure() {
        let a = FakeTargets.a
        #expect(AppState.autoSendExecutionAllowed(lastInsertedPID: a.pid, current: a, secureInput: .off))
        #expect(!AppState.autoSendExecutionAllowed(lastInsertedPID: a.pid, current: FakeTargets.b, secureInput: .off))
        #expect(!AppState.autoSendExecutionAllowed(lastInsertedPID: a.pid, current: a,
                                                   secureInput: SecureInputState(isActive: true, holderPID: a.pid)))
        #expect(!AppState.autoSendExecutionAllowed(lastInsertedPID: a.pid, current: a,
                                                   secureInput: SecureInputState(isActive: true, holderPID: nil)))
        #expect(AppState.autoSendExecutionAllowed(lastInsertedPID: a.pid, current: a,
                                                  secureInput: SecureInputState(isActive: true, holderPID: 999)))
        #expect(AppState.autoSendExecutionAllowed(lastInsertedPID: nil, current: nil, secureInput: .off))
    }

    @Test("C5: a provisional promoted in A by H3 records A — stopping in B sends no ↵; unknown region target sends none either")
    func promotedProvisionalRecordsTarget() async {
        for (regionPID, switchAway, expectedReturns) in [
            (Optional(FakeTargets.a.pid), true, 0),
            (nil, true, 0),
            (Optional(FakeTargets.a.pid), false, 1)
        ] {
            let rig = makeRig(autoSend: true)
            await rig.state.startListening(mode: .forceDisabled)
            _ = installHybrid(rig, provisional: "你好", regionPID: regionPID)
            if switchAway {
                rig.targets.target = FakeTargets.b
                rig.state.debugSimulateFrontmostAppChange(bundleIdentifier: FakeTargets.b.bundleId, target: FakeTargets.b)
            }
            await rig.state.stopListening()
            await waitIdle(rig)
            #expect(rig.log.returns == expectedReturns, "region=\(String(describing: regionPID)) switch=\(switchAway)")
            #expect(rig.history.texts.contains("你好"))
            #expect(rig.log.finalized == ["你好"])
            finish(rig)
        }
    }

    @Test("C6: a D6 Layer B returning after Esc (HAL stop still running) publishes no card and no buffer")
    func d6LayerBAfterCancel() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber)
        await rig.state.startListening(mode: .forceDisabled)
        _ = installHybrid(rig, provisional: "", regionPID: nil)
        rig.state.debugDispatchLayerBForTesting(Data(repeating: 1, count: 32))
        await waitUntil("Layer B ASR") { transcriber.calls == 1 }
        rig.targets.target = FakeTargets.b
        rig.state.debugSimulateFrontmostAppChange(bundleIdentifier: FakeTargets.b.bundleId, target: FakeTargets.b)
        rig.recorder.holdNextStop()
        rig.escape.pressEscape()
        await waitUntil("fence") { rig.state.sessionCancelRequested }
        gate.resolve("定稿文字")
        await rig.state.debugAwaitLayerB()
        #expect(rig.card.items.isEmpty)
        #expect(rig.state.sessionClipboardText.isEmpty)
        #expect(rig.state.debugLedgerSnapshot.withheld == 0)
        rig.recorder.releaseStop()
        await waitIdle(rig)
        #expect(rig.card.items.isEmpty)
        finish(rig)
    }

    @Test("C7: a new session inside the deferred-uninstall window takes the Esc tap over; the old teardown is a no-op")
    func escTapTakeoverAfterDeferredUninstall() async {
        let rig = makeRig()
        rig.escape.defersUninstall = true
        await rig.state.startListening(mode: .forceDisabled)
        rig.escape.pressEscape()
        await waitIdle(rig)
        #expect(rig.escape.isUninstallPending)
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.escape.installCount == 2)
        #expect(rig.escape.isInstalled && !rig.escape.isUninstallPending)
        rig.escape.fireDeferredUninstall()                    // the old keyUp / 1 s timer
        #expect(rig.escape.isInstalled)
        #expect(rig.escape.pressEscape() == .swallowAndCancel)
        await waitIdle(rig)
        rig.escape.fireDeferredUninstall()
        #expect(!rig.escape.isInstalled)
        finish(rig)
    }

    @Test("C7: EscTapUninstallGate binds the deferred teardown to its install generation")
    func uninstallGatePure() {
        var gate = EscTapUninstallGate()
        gate.noteInstall()
        #expect(gate.requestUninstall(swallowedDownPending: false) == .teardownNow)
        gate.noteTornDown()
        gate.noteInstall()
        let action = gate.requestUninstall(swallowedDownPending: true)
        guard case .deferUntilKeyUp(let scheduled) = action else {
            Issue.record("expected a deferred uninstall")
            return
        }
        #expect(gate.shouldTeardown(scheduledGeneration: scheduled))
        gate.noteInstall()                                    // new session takes the tap over
        #expect(!gate.uninstallRequested)
        #expect(!gate.shouldTeardown(scheduledGeneration: scheduled))
        let next = gate.requestUninstall(swallowedDownPending: true)
        #expect(next == .deferUntilKeyUp(generation: scheduled + 1))
        #expect(!gate.shouldTeardown(scheduledGeneration: scheduled))
    }

    @Test("C8: a meeting started and ended mid-dictation removes then re-installs the Esc tap and restores the capsule; a failed install is not retried")
    func meetingMidSessionRestoresEscAndCapsule() async {
        var meeting = false
        let rig = makeRig(meetingActive: { meeting })
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.escape.isInstalled && rig.escape.installCount == 1)
        meeting = true
        rig.state.refreshSessionChrome()
        #expect(!rig.escape.isInstalled)
        #expect(rig.presenter.last == .hidden)
        meeting = false
        rig.state.refreshSessionChrome()
        #expect(rig.escape.isInstalled && rig.escape.installCount == 2)
        #expect(recordingFace(rig.presenter.last) != nil)
        await rig.state.stopListening()
        await waitIdle(rig)

        rig.escape.installSucceeds = false
        await rig.state.startListening(mode: .forceDisabled)
        let attempts = rig.escape.installCount
        rig.state.refreshSessionChrome()
        rig.state.refreshSessionChrome()
        #expect(rig.escape.installCount == attempts)
        finish(rig)
    }

    @Test("Gap 3: forceReset of a stuck stop removes the Esc tap")
    func forceResetRemovesTap() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.holdNextStop()
        let stop = Task { await rig.state.stopListening() }
        await waitUntil("stop in flight") { rig.state.debugIsStopInFlight }
        #expect(rig.escape.isInstalled)
        await rig.state.debugForceResetStopInFlight()
        #expect(!rig.escape.isInstalled)
        rig.recorder.releaseStop()
        await stop.value
        finish(rig)
    }

    @Test("R-2: Esc during the stop flow keeps 「已取消」 on the capsule until the tail completes (never 「识别中…」)")
    func cancelledFaceHeldDuringStop() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber)
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([4]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        let stop = Task { await rig.state.stopListening() }
        await waitUntil("tail ASR") { transcriber.calls == 1 }
        rig.escape.pressEscape()
        await waitUntil("fence") { rig.state.sessionCancelRequested }
        let mark = rig.presenter.states.count
        rig.state.refreshSessionChrome()
        rig.state.refreshSessionChrome()
        #expect(rig.presenter.last == .terminal(.cancelled(keptChars: 0)))
        gate.resolve("尾段")
        await stop.value
        let after = rig.presenter.states.dropFirst(mark)
        #expect(!after.contains { if case .finishing = $0 { return true } else { return false } })
        finish(rig)
    }

    @Test("R-3: a chord abort during recording goes straight to hidden — no 「识别中…」 frame while the HAL stop runs")
    func chordAbortHidesImmediately() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.holdNextStop()
        let mark = rig.presenter.states.count
        let cancel = Task { await rig.state.cancelListening(reason: .chord) }
        await waitUntil("stop in flight") { rig.state.debugIsStopInFlight }
        rig.state.refreshSessionChrome()
        #expect(rig.presenter.last == .hidden)
        rig.recorder.releaseStop()
        await cancel.value
        await waitIdle(rig)
        let after = rig.presenter.states.dropFirst(mark)
        #expect(!after.contains { if case .finishing = $0 { return true } else { return false } })
        #expect(rig.state.lastSessionOutcome == nil)
        #expect(rig.feedback.cancelledBubbles.isEmpty)
        finish(rig)
    }

    @Test("R-4: 「仅光标圆点」 shows a 「已取消」 bubble on Esc; with the capsule there is none")
    func dotOnlyCancelBubble() async {
        for style in [DictationIndicatorStyle.dotOnly, .both] {
            let rig = makeRig(style: style)
            await rig.state.startListening(mode: .forceDisabled)
            rig.escape.pressEscape()
            await waitIdle(rig)
            #expect(rig.feedback.cancelledBubbles.count == (style == .dotOnly ? 1 : 0), "\(style)")
            finish(rig)
        }
    }

    @Test("R-9: a diverted polish stream that breaks midway gives the card the complete raw transcription")
    func divertedStreamFailureUsesRaw() async {
        let targets = FakeTargets()
        let polish = Polish(["甲", "乙", "丙"], hooks: [0: { targets.target = FakeTargets.b }], throwIndex: 2)
        let rig = makeRig(transcriber: Transcriber(fallback: "原始转写"), polish: polish, llmConfigured: true, targets: targets)
        await rig.state.startListening(mode: .forceEnabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("card") { rig.card.items.count == 1 }
        await waitUntil("processing done") { !rig.state.isProcessing }
        #expect(rig.log.typed.isEmpty)
        #expect(rig.card.items.first?.text == "原始转写")
        finish(rig)
    }

    @Test("G-4: a Secure Input withheld segment goes to the card but not into the session clipboard")
    func secureInputNotInSessionClipboard() async {
        let rig = makeRig(transcriber: Transcriber(fallback: "密码框里说的话"))
        rig.targets.secure = SecureInputState(isActive: true, holderPID: FakeTargets.a.pid)
        await rig.state.startListening(mode: .forceDisabled)
        rig.recorder.onSegmentReady?(Data([1]))
        await waitUntil("withheld") { rig.card.items.count == 1 }
        #expect(rig.state.sessionClipboardText.isEmpty)
        await rig.state.stopListening()
        #expect(rig.log.finalized.isEmpty)
        #expect(rig.state.lastSessionOutcome == .partial(insertedChars: 0, withheldSegments: 1, copied: false))
        finish(rig)
    }

    // MARK: - 第二轮修复（Codex 复审 r2）

    @Test("Round 2 / C2: target changes after the fence's check but before the queued backspaces → the text stays and is counted")
    func refusedRetractionIsCounted() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        rig.state.debugTranscriptionModeOverride = .hybrid
        let sink = Sink()
        let controller = ProvisionalTextController(insertionQueue: rig.executor.queue, sink: sink)
        controller.updateProvisional(to: "你好")
        await rig.executor.drain()
        rig.state.debugInstallHybridProvisionalForTesting(controller, lastLayerASnapshotBytes: 0)
        rig.state.debugSetProvisionalTargetPIDForTesting(FakeTargets.a.pid)
        let entered = OneShotResult<Void>()
        let release = DispatchSemaphore(value: 0)
        rig.executor.debugBlockQueue(entered: entered, release: release)
        await entered.value()
        #expect(rig.escape.pressEscape() == .swallowAndCancel)   // pre-check passes: front is still A
        await waitUntil("fence") { rig.state.sessionCancelRequested }
        rig.targets.target = FakeTargets.b                       // switch before the backspaces run
        release.signal()
        await waitIdle(rig)
        await rig.executor.drain()
        #expect(sink.backspaces == 0)
        #expect(rig.state.debugRefusedRetractionCount == 1)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 2))
        #expect(rig.history.texts.contains("你好"))
        #expect(rig.log.finalized.isEmpty)
        finish(rig)
    }

    @Test("Round 2: provisional promoted + its final withheld → the session clipboard holds the final once, not both")
    func withheldFinalReplacesProvisionalInClipboard() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate)])
        let rig = makeRig(transcriber: transcriber)
        rig.recorder.stopResult = .stopped(ContinuousAudioStopPayload(remainingAudio: Data([9]), discard: nil))
        await rig.state.startListening(mode: .forceDisabled)
        _ = installHybrid(rig, provisional: "你好", regionPID: FakeTargets.a.pid)
        let stop = Task { await rig.state.stopListening() }
        await waitUntil("tail Layer B ASR") { transcriber.calls == 1 }
        rig.targets.target = FakeTargets.b
        rig.state.debugSimulateFrontmostAppChange(bundleIdentifier: FakeTargets.b.bundleId, target: FakeTargets.b)
        gate.resolve("你好世界")
        await stop.value
        await waitIdle(rig)
        #expect(rig.log.finalized == ["你好世界"])
        #expect(rig.card.items.map(\.text) == ["你好世界"])
        #expect(rig.history.texts.contains("你好"))              // what is on screen in A stays recorded
        #expect(!rig.history.texts.contains("你好世界"))
        finish(rig)
    }

    @Test("Round 2: an Esc handler dispatched late for an ended session does not cancel the next session")
    func lateEscapeHandlerIgnoredForNextSession() async {
        let rig = makeRig()
        await rig.state.startListening(mode: .forceDisabled)
        let staleHandler = rig.escape.cancelHandler
        let staleSerial = rig.state.dictationSessionSerial
        await rig.state.stopListening()
        await waitIdle(rig)
        await rig.state.startListening(mode: .forceDisabled)
        #expect(rig.state.dictationSessionSerial == staleSerial + 1)
        staleHandler?()
        rig.state.handleEscapeCancel(armedSession: staleSerial)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(rig.state.isRecording)
        #expect(!rig.state.sessionCancelRequested)
        #expect(rig.escape.pressEscape() == .swallowAndCancel)    // the current session's handler still works
        await waitIdle(rig)
        #expect(rig.state.lastSessionOutcome == .cancelled(keptChars: 0))
        finish(rig)
    }

    @Test("Round 2: a Layer B queued behind another when Esc arrives sends no ASR request")
    func queuedLayerBSendsNoRequestAfterCancel() async {
        let gate = OneShotResult<String>()
        let transcriber = Transcriber([.gated(gate), .text("第二句")])
        let rig = makeRig(transcriber: transcriber)
        await rig.state.startListening(mode: .forceDisabled)
        _ = installHybrid(rig, provisional: "", regionPID: nil)
        rig.state.debugDispatchLayerBForTesting(Data(repeating: 1, count: 32))
        await waitUntil("first Layer B ASR") { transcriber.calls == 1 }
        rig.state.debugDispatchLayerBForTesting(Data(repeating: 2, count: 32))
        rig.recorder.holdNextStop()
        rig.escape.pressEscape()
        await waitUntil("fence") { rig.state.sessionCancelRequested }
        gate.resolve("第一句")
        await rig.state.debugAwaitLayerB()
        #expect(transcriber.calls == 1)
        rig.recorder.releaseStop()
        await waitIdle(rig)
        #expect(rig.card.items.isEmpty && rig.log.insertions.isEmpty)
        finish(rig)
    }
}
