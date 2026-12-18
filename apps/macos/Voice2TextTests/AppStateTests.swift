import Foundation
import AppKit
import Carbon.HIToolbox
import Testing
@testable import Voice2Text

@Suite("AppState Tests", .serialized)
@MainActor
struct AppStateTests {

    private func resetDefaults() {
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.aiRefineEnabled)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.autoSendAfterStopEnabled)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.recordingCueEnabled)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.hotkeyPreset)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.preferredInputDeviceUID)
        // transcriptionMode drives listeningStatusText / session AI mode; these tests assume the
        // .standard default, so clear it too — otherwise a leaked "realtime"/"hybrid" value (from the
        // app's own prefs domain or a concurrent test host) makes listeningStatusText assertions fail.
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.transcriptionMode)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.copyFullSessionToClipboardOnStop)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.removeDisfluencies)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.segmentationEngine)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.vadSilenceSeconds)
        UserDefaults.standard.removeObject(forKey: DefaultsKeys.dictationIndicatorStyle)
    }

    @MainActor
    private func resetHotkeyManagerForTesting() {
        HotkeyManager.shared.stop()
        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionDoubleTap,
            isRecordingProvider: nil,
            onAction: nil
        )
    }

    private final class MockAudioRecorder: ContinuousAudioRecording {
        private struct PendingStart {
            let generation: UInt64
            let continuation: CheckedContinuation<ContinuousAudioStartResult, Never>
        }

        static let defaultInputDevice = ActiveInputDevice(
            id: 1,
            uid: "mock-input",
            name: "Mock Microphone",
            selectionRole: .preferred,
            fallbackReason: nil
        )

        private let lock = NSLock()
        private var storedOnSegmentReady: ((Data) -> Void)?
        private var storedActiveInputDevice: ActiveInputDevice?
        private var storedStartShouldSucceed = true
        private var storedStartResult: ContinuousAudioStartResult?
        private var storedShouldHoldStart = false
        private var storedShouldHoldCancellation = false
        private var storedShouldHoldStop = false
        private var storedCancellationResult: ContinuousAudioCancellationResult = .retired
        private var storedStartCallCount = 0
        private var storedStopCallCount = 0
        private var storedInvalidatedGenerations: [UInt64] = []
        private var storedRequests: [ContinuousAudioStartRequest] = []
        private var storedStopResult: ContinuousAudioStopResult = .stopped(
            ContinuousAudioStopPayload(remainingAudio: nil, discard: nil)
        )
        private var pendingStarts: [PendingStart] = []
        private var pendingCancellation: CheckedContinuation<ContinuousAudioCancellationResult, Never>?
        private var pendingStop: CheckedContinuation<ContinuousAudioStopResult, Never>?

        var onSegmentReady: ((Data) -> Void)? {
            get { lock.withLock { storedOnSegmentReady } }
            set { lock.withLock { storedOnSegmentReady = newValue } }
        }

        var activeInputDevice: ActiveInputDevice? {
            lock.withLock { storedActiveInputDevice }
        }

        var startShouldSucceed: Bool {
            get { lock.withLock { storedStartShouldSucceed } }
            set { lock.withLock { storedStartShouldSucceed = newValue } }
        }

        var startResult: ContinuousAudioStartResult? {
            get { lock.withLock { storedStartResult } }
            set { lock.withLock { storedStartResult = newValue } }
        }

        var shouldHoldStart: Bool {
            get { lock.withLock { storedShouldHoldStart } }
            set { lock.withLock { storedShouldHoldStart = newValue } }
        }

        var shouldHoldCancellation: Bool {
            get { lock.withLock { storedShouldHoldCancellation } }
            set { lock.withLock { storedShouldHoldCancellation = newValue } }
        }

        var shouldHoldStop: Bool {
            get { lock.withLock { storedShouldHoldStop } }
            set { lock.withLock { storedShouldHoldStop = newValue } }
        }

        var cancellationResult: ContinuousAudioCancellationResult {
            get { lock.withLock { storedCancellationResult } }
            set { lock.withLock { storedCancellationResult = newValue } }
        }

        var startCallCount: Int {
            lock.withLock { storedStartCallCount }
        }

        var stopCallCount: Int {
            lock.withLock { storedStopCallCount }
        }

        var invalidatedGenerations: [UInt64] {
            lock.withLock { storedInvalidatedGenerations }
        }

        var requests: [ContinuousAudioStartRequest] {
            lock.withLock { storedRequests }
        }

        var stopResult: ContinuousAudioStopResult {
            get { lock.withLock { storedStopResult } }
            set { lock.withLock { storedStopResult = newValue } }
        }

        var pendingStartCount: Int {
            lock.withLock { pendingStarts.count }
        }

        var hasPendingCancellation: Bool {
            lock.withLock { pendingCancellation != nil }
        }

        var hasPendingStop: Bool {
            lock.withLock { pendingStop != nil }
        }

        func startContinuousRecording(request: ContinuousAudioStartRequest) async -> ContinuousAudioStartResult {
            let shouldHold = lock.withLock {
                storedRequests.append(request)
                return storedShouldHoldStart
            }
            if shouldHold {
                return await withCheckedContinuation { continuation in
                    lock.withLock {
                        pendingStarts.append(PendingStart(
                            generation: request.generation,
                            continuation: continuation
                        ))
                        // Publish only after completeStart can observe the continuation.
                        storedStartCallCount += 1
                    }
                }
            }
            return lock.withLock {
                storedStartCallCount += 1
                let result = storedStartResult ?? (storedStartShouldSucceed
                    ? .started(Self.defaultInputDevice)
                    : .failed(.engineStartFailed))
                if case .started(let device) = result { storedActiveInputDevice = device }
                return result
            }
        }

        func cancelPendingStart(
            generation: UInt64,
            timeout: TimeInterval
        ) async -> ContinuousAudioCancellationResult {
            _ = timeout
            let shouldHold = lock.withLock { storedShouldHoldCancellation }
            if shouldHold {
                return await withCheckedContinuation { continuation in
                    lock.withLock {
                        pendingCancellation = continuation
                        // Publish only after completeCancellation can observe the continuation.
                        storedInvalidatedGenerations.append(generation)
                    }
                }
            }
            return lock.withLock {
                storedInvalidatedGenerations.append(generation)
                return storedCancellationResult
            }
        }

        func completeStart(with result: ContinuousAudioStartResult) {
            let pending = lock.withLock { () -> PendingStart? in
                guard !pendingStarts.isEmpty else { return nil }
                if case .started(let device) = result { storedActiveInputDevice = device }
                return pendingStarts.removeFirst()
            }
            pending?.continuation.resume(returning: result)
        }

        func completeStart(generation: UInt64, with result: ContinuousAudioStartResult) {
            let pending = lock.withLock { () -> PendingStart? in
                guard let index = pendingStarts.firstIndex(where: { $0.generation == generation }) else {
                    return nil
                }
                if case .started(let device) = result { storedActiveInputDevice = device }
                return pendingStarts.remove(at: index)
            }
            pending?.continuation.resume(returning: result)
        }

        func completeCancellation(with result: ContinuousAudioCancellationResult) {
            let continuation = lock.withLock {
                let continuation = pendingCancellation
                pendingCancellation = nil
                return continuation
            }
            continuation?.resume(returning: result)
        }

        func stopContinuousRecording(timeout: TimeInterval) async -> ContinuousAudioStopResult {
            _ = timeout
            let shouldHold = lock.withLock {
                storedActiveInputDevice = nil
                return storedShouldHoldStop
            }
            if shouldHold {
                return await withCheckedContinuation { continuation in
                    lock.withLock {
                        pendingStop = continuation
                        // Publish only after completeStop can observe the continuation.
                        storedStopCallCount += 1
                    }
                }
            }
            return lock.withLock {
                storedStopCallCount += 1
                return storedStopResult
            }
        }

        func completeStop(with result: ContinuousAudioStopResult? = nil) {
            let completion = lock.withLock { () -> (
                CheckedContinuation<ContinuousAudioStopResult, Never>?,
                ContinuousAudioStopResult
            ) in
                let continuation = pendingStop
                pendingStop = nil
                return (continuation, result ?? storedStopResult)
            }
            completion.0?.resume(returning: completion.1)
        }

        func waitUntilHALAvailable() async {}
    }

    @MainActor
    private final class MockAudioStartupRecoveryController: AudioStartupRecoveryControlling {
        private(set) var scheduleCallCount = 0
        var result = true
        private var meetingRecordingProvider: (() -> Bool)?
        private var onCancelled: (() -> Void)?

        func scheduleRelaunch(
            meetingRecordingProvider: @escaping () -> Bool,
            onCancelled: @escaping () -> Void
        ) -> Bool {
            self.meetingRecordingProvider = meetingRecordingProvider
            self.onCancelled = onCancelled
            scheduleCallCount += 1
            return result
        }

        func simulateTerminationCheck() {
            if meetingRecordingProvider?() == true {
                onCancelled?()
            }
        }
    }

    private final class MockCuePlayer: RecordingCuePlaying {
        private(set) var events: [RecordingCueEvent] = []
        var isAvailable = true
        var unavailableReason: String?

        func play(_ event: RecordingCueEvent) {
            events.append(event)
        }
    }

    private final class MockRecordingIndicator: RecordingIndicatorControlling {
        private(set) var showRecordingCallCount = 0
        private(set) var showRecoveringCallCount = 0
        private(set) var showProcessingCallCount = 0
        private(set) var hideCallCount = 0
        private(set) var repositionCallCount = 0

        func showRecording() {
            showRecordingCallCount += 1
        }

        func showProcessing() {
            showProcessingCallCount += 1
        }

        func showRecovering() {
            showRecoveringCallCount += 1
        }

        func hide() {
            hideCallCount += 1
        }

        func reposition() {
            repositionCallCount += 1
        }
    }

    private final class MockAudioFeedbackPresenter: AudioSessionFeedbackPresenting {
        private(set) var shown: [(AudioSessionFeedbackSpec, CaretHUDWindow.Kind)] = []
        private(set) var hiddenKinds: [CaretHUDWindow.Kind] = []
        private(set) var announcements: [String] = []
        private(set) var announcementPriorities: [NSAccessibilityPriorityLevel] = []

        func show(_ spec: AudioSessionFeedbackSpec, kind: CaretHUDWindow.Kind) {
            shown.append((spec, kind))
        }

        func hide(kind: CaretHUDWindow.Kind) {
            hiddenKinds.append(kind)
        }

        func announce(_ message: String, priority: NSAccessibilityPriorityLevel) {
            announcements.append(message)
            announcementPriorities.append(priority)
        }
    }

    private final class ManualDeadlineToken: AudioDeadlineCancellation {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private final class ManualDeadlineScheduler: AudioDeadlineScheduling {
        private struct Entry {
            let token: ManualDeadlineToken
            let action: () -> Void
        }

        private let lock = NSLock()
        private var entries: [Entry] = []

        func schedule(
            after delay: TimeInterval,
            _ action: @escaping () -> Void
        ) -> AudioDeadlineCancellation {
            _ = delay
            let token = ManualDeadlineToken()
            lock.lock()
            entries.append(Entry(token: token, action: action))
            lock.unlock()
            return token
        }

        @discardableResult
        func fireNext() -> Bool {
            let entry: Entry?
            lock.lock()
            if let index = entries.firstIndex(where: { !$0.token.isCancelled }) {
                entry = entries.remove(at: index)
            } else {
                entry = nil
            }
            lock.unlock()
            entry?.action()
            return entry != nil
        }
    }

    private enum ControlledPolishError: Error {
        case failed
    }

    private final class ControlledTranscriptionPipeline: @unchecked Sendable {
        let polishEntered = OneShotResult<Void>()
        let polishRelease = OneShotResult<Void>()
        let currentASREntered = OneShotResult<Void>()
        let currentASRRelease = OneShotResult<Void>()
        private let polishError: Error

        init(polishError: Error) {
            self.polishError = polishError
        }

        func transcribe(audioData: Data) async throws -> String {
            if audioData.first == 1 {
                return "old session transcript"
            }
            currentASREntered.resolve(())
            await currentASRRelease.value()
            return "current session transcript"
        }

        func polish() async throws {
            polishEntered.resolve(())
            await polishRelease.value()
            throw polishError
        }
    }

    private final class ControlledHealthChecker: @unchecked Sendable {
        struct Step {
            let entered: OneShotResult<Void>
            let release: OneShotResult<Void>
            let result: Bool
        }

        private let lock = NSLock()
        private var steps: [Step]

        init(steps: [Step]) {
            self.steps = steps
        }

        func check(_ url: URL) async -> Bool {
            _ = url
            let step: Step = lock.withLock {
                steps.removeFirst()
            }
            step.entered.resolve(())
            await step.release.value()
            return step.result
        }
    }

    private final class InsertionActionProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var storedInsertions: [String] = []
        private var storedTokens: [String] = []
        private var storedReturnCount = 0
        private var storedFinalClipboards: [String] = []

        var actions: DictationInsertionActions {
            DictationInsertionActions(
                insertText: { [weak self] text, _ in
                    self?.lock.withLock { self?.storedInsertions.append(text) }
                },
                typeToken: { [weak self] token in
                    self?.lock.withLock { self?.storedTokens.append(token) }
                },
                pressReturn: { [weak self] in
                    self?.lock.withLock { self?.storedReturnCount += 1 }
                },
                finalizeClipboard: { [weak self] text in
                    self?.lock.withLock { self?.storedFinalClipboards.append(text) }
                }
            )
        }

        var insertions: [String] { lock.withLock { storedInsertions } }
        var tokens: [String] { lock.withLock { storedTokens } }
        var returnCount: Int { lock.withLock { storedReturnCount } }
        var finalClipboards: [String] { lock.withLock { storedFinalClipboards } }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Controlled AppState operation did not reach the expected state")
    }

    // MARK: - Icon State Tests

    @Test("Default state shows mic icon")
    func defaultIcon() {
        resetDefaults()
        let state = AppState()
        #expect(state.menuBarIcon == "mic")
        state.cleanup()
    }

    @Test("Recording state shows mic.badge.plus")
    func recordingIcon() {
        resetDefaults()
        let state = AppState()
        // Set property directly to avoid AudioRecorder dependency
        state.isRecording = true
        #expect(state.menuBarIcon == "mic.badge.plus")
        state.isRecording = false
        state.cleanup()
    }

    @Test("Processing state shows ellipsis.message")
    func processingIcon() {
        resetDefaults()
        let state = AppState()
        state.isProcessing = true
        #expect(state.menuBarIcon == "ellipsis.message")
        state.cleanup()
    }

    @Test("Processing + recording shows mic.badge.plus (continuous listening)")
    func processingAndRecording() {
        resetDefaults()
        let state = AppState()
        state.isRecording = true
        state.isProcessing = true
        #expect(state.menuBarIcon == "mic.badge.plus")
        state.cleanup()
    }

    // MARK: - Hotkey/Monitoring Tests

    @Test("HotkeyManager monitors after setupHotkey (requires accessibility)")
    func monitoringAfterSetup() {
        resetDefaults()
        let state = AppState()
        // CGEventTap requires accessibility permission; in CI/test it may not be granted
        // Just verify AppState initializes without crashing
        _ = HotkeyManager.shared.isMonitoring
        state.cleanup()
    }

    @Test("Status menu omits legacy listening toggle items")
    @MainActor
    func statusMenuOmitsLegacyToggleItems() {
        resetDefaults()
        let delegate = AppDelegate()
        let titles = delegate.buildStatusMenu().items.map(\.title)

        #expect(titles.contains("Disable Listening") == false)
        #expect(titles.contains("Enable Listening") == false)
    }

    @Test("Hotkey toggle action starts recording when idle")
    func hotkeyActionStartsRecordingWhenIdle() async {
        resetDefaults()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        await state.handleHotkeyAction(.toggleListening)
        #expect(state.isRecording == true)
        state.cleanup()
    }

    @Test("Option double tap resolves to raw start after confirmation window")
    @MainActor
    func optionDoubleTapStartsRawMode() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionDoubleTap,
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        #expect(actions.isEmpty)

        HotkeyManager.shared.debugFirePendingMultiTapWindow()

        #expect(actions == [.startListening(.raw)])
    }

    @Test("Option triple tap starts AI mode without firing raw first")
    @MainActor
    func optionTripleTapStartsAIMode() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionDoubleTap,
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugSimulatePrimaryModifierTap()

        #expect(actions == [.startListening(.aiPolished)])

        HotkeyManager.shared.debugFirePendingMultiTapWindow()
        #expect(actions == [.startListening(.aiPolished)])
    }

    @Test("Option single tap while recording stops listening")
    @MainActor
    func optionSingleTapStopsWhenRecording() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionDoubleTap,
            isRecordingProvider: { true },
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()

        #expect(actions == [.stopListening])
    }

    @Test("Option double tap is cancelled by competing modifier")
    @MainActor
    func optionDoubleTapCancelledByCompetingModifier() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionDoubleTap,
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugSimulateCompetingModifier(keyCode: Int64(kVK_Command))
        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugFirePendingMultiTapWindow()

        #expect(actions.isEmpty)
    }

    @Test("Option double tap is cancelled by non modifier key activity")
    @MainActor
    func optionDoubleTapCancelledByNonModifier() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionDoubleTap,
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugSimulateNonModifierKey()
        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugFirePendingMultiTapWindow()

        #expect(actions.isEmpty)
    }

    @Test("Command double tap keeps legacy toggle behavior")
    @MainActor
    func commandDoubleTapStillToggles() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .commandDoubleTap,
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()
        HotkeyManager.shared.debugSimulatePrimaryModifierTap()

        #expect(actions == [.toggleListening])
    }

    @Test("Option-command chord keeps legacy toggle behavior")
    @MainActor
    func optionCommandChordStillToggles() {
        var actions: [HotkeyAction] = []
        resetHotkeyManagerForTesting()
        defer { resetHotkeyManagerForTesting() }

        HotkeyManager.shared.debugConfigureForTesting(
            preset: .optionCommandTap,
            onAction: { actions.append($0) }
        )

        HotkeyManager.shared.debugSimulatePrimaryModifierTap()

        #expect(actions == [.toggleListening])
    }

    @Test("startListening in ready state sets isRecording true")
    func startRecordingFromReadyState() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let cuePlayer = MockCuePlayer()
        let indicator = MockRecordingIndicator()
        let state = AppState(audioRecorder: recorder, cuePlayer: cuePlayer, recordingIndicator: indicator)

        await state.startListening()

        #expect(recorder.startCallCount == 1)
        #expect(state.isRecording == true)
        #expect(cuePlayer.events.isEmpty)
        #expect(indicator.showRecordingCallCount == 1)
        state.cleanup()
    }

    @Test("Recording cue preference defaults to off and persists")
    func recordingCuePreferencePersistence() {
        resetDefaults()
        let state = AppState()
        #expect(state.isRecordingCueEnabled == false)

        state.isRecordingCueEnabled = true
        #expect(state.isRecordingCueEnabled == true)

        let reloadedState = AppState()
        #expect(reloadedState.isRecordingCueEnabled == true)

        state.cleanup()
        reloadedState.cleanup()
        resetDefaults()
    }

    @Test("startListening failure does not change state or play cue")
    func startListeningFailureNoCue() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.startShouldSucceed = false
        let cuePlayer = MockCuePlayer()
        let indicator = MockRecordingIndicator()
        let state = AppState(audioRecorder: recorder, cuePlayer: cuePlayer, recordingIndicator: indicator)
        state.isRecordingCueEnabled = true

        await state.startListening()

        #expect(recorder.startCallCount == 1)
        #expect(state.isRecording == false)
        #expect(cuePlayer.events.isEmpty)
        #expect(indicator.showRecordingCallCount == 0)
        #expect(indicator.showProcessingCallCount == 0)
        state.cleanup()
    }

    @Test("Segmentation settings are snapshotted into the start request and locked while recording")
    func segmentationSettingsSnapshot() async {
        resetDefaults()
        defer { resetDefaults() }
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        #expect(state.segmentationEngine == .silero)
        #expect(state.vadSilenceSeconds == 0.8)

        state.setSegmentationEngine(.energy)
        #expect(state.segmentationEngine == .energy)
        state.setSegmentationEngine(.silero)
        state.setVADSilenceSeconds(1.2)
        state.setVADSilenceSeconds(0.7)   // not a tier → ignored
        #expect(state.segmentationSettings == DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 1.2))

        await state.startListening()
        #expect(state.isRecording)
        #expect(recorder.requests.first?.segmentation
            == DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 1.2))

        // Locked during the session: menu setters are no-ops.
        state.setSegmentationEngine(.energy)
        state.setVADSilenceSeconds(0.6)
        #expect(state.segmentationSettings == DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 1.2))
        state.cleanup()
    }

    private final class RecordingKeystrokeSink: ProvisionalKeystrokeSink {
        private let lock = NSLock()
        private var storedBackspaces = 0
        func backspace(_ count: Int) { lock.withLock { storedBackspaces += count } }
        func type(_ text: String) {}
        func performEdit(backspaces: Int, inserted: String) { lock.withLock { storedBackspaces += backspaces } }
        var backspaces: Int { lock.withLock { storedBackspaces } }
    }

    @Test("Hybrid utterance gated out by the recorder: provisional accepted as-is, Layer A baseline reset")
    func hybridDiscardedUtteranceSettlesProvisional() async {
        resetDefaults()
        let historyIDsBefore = Set(TranscriptionHistory.shared.items.map(\.id))
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        defer {
            TranscriptionHistory.shared.items
                .filter { !historyIDsBefore.contains($0.id) }
                .forEach { TranscriptionHistory.shared.remove(id: $0.id) }
            state.cleanup()
        }
        await state.startListening()

        let queue = DispatchQueue(label: "test.hybrid.discard")
        let sink = RecordingKeystrokeSink()
        let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
        controller.updateProvisional(to: "轻声的一句")
        queue.sync {}
        state.debugInstallHybridProvisionalForTesting(controller, lastLayerASnapshotBytes: 96_000)
        let generationBefore = state.debugHybridGeneration
        let epochBefore = state.debugHybridCommitEpoch

        await state.debugSimulateHybridUtteranceDiscarded()
        queue.sync {}

        #expect(controller.provisional.isEmpty)                    // settled, not left orphaned
        #expect(sink.backspaces == 0)                              // never backspaces text the user saw
        #expect(state.lastTranscription == "轻声的一句")             // promoted like a committed insertion
        #expect(state.debugLastLayerASnapshotBytes == 0)           // next utterance's Layer A is not skipped
        #expect(state.debugHybridGeneration == generationBefore &+ 1)   // late Layer A results are stale
        #expect(state.debugHybridCommitEpoch == epochBefore &+ 1)
    }

    @Test("Segmentation fallback is flagged for the session and cleared when the next session starts")
    func segmentationFallbackFlag() async {
        resetDefaults()
        defer { resetDefaults() }
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        state.setSegmentationEngine(.silero)
        await state.startListening()
        #expect(state.sessionSegmentationFellBack == false)
        state.debugNoteSegmentationFallback(reason: "test")
        #expect(state.sessionSegmentationFellBack)
        await state.stopListening()
        #expect(state.sessionSegmentationFellBack)   // still visible in the menu after the session
        await state.startListening()
        #expect(state.sessionSegmentationFellBack == false)
        state.cleanup()
    }

    @Test("Default start request uses Silero segmentation (install default)")
    func segmentationDefaultsToSilero() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        await state.startListening()
        #expect(recorder.requests.first?.segmentation == .installDefault)
        state.cleanup()
    }

    @Test("Pending startup suppresses duplicate starts until the first result arrives")
    func duplicateStartIsSuppressed() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        let cuePlayer = MockCuePlayer()
        let indicator = MockRecordingIndicator()
        let state = AppState(audioRecorder: recorder, cuePlayer: cuePlayer, recordingIndicator: indicator)

        let firstStart = Task { await state.startListening(mode: .forceDisabled) }
        while recorder.startCallCount == 0 { await Task.yield() }

        #expect(state.isStarting == true)
        #expect(state.isRecording == false)
        #expect(indicator.showRecordingCallCount == 0)
        await state.startListening(mode: .forceEnabled)
        #expect(recorder.startCallCount == 1)
        #expect(recorder.requests.first?.transcriptionMode == .standard)

        recorder.completeStart(with: .started(MockAudioRecorder.defaultInputDevice))
        await firstStart.value
        #expect(state.isStarting == false)
        #expect(state.isRecording == true)
        state.cleanup()
    }

    @Test("Hotkey preset remains frozen through startup and recording")
    func hotkeyPresetLocksForSessionLifecycle() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        let original = state.hotkeyPreset
        let start = Task { await state.startListening() }
        while recorder.startCallCount == 0 { await Task.yield() }

        state.updateHotkeyPreset(.commandDoubleTap)
        #expect(state.hotkeyPreset == original)
        recorder.completeStart(with: .started(MockAudioRecorder.defaultInputDevice))
        await start.value
        state.updateHotkeyPreset(.commandDoubleTap)
        #expect(state.hotkeyPreset == original)

        await state.stopListening()
        state.updateHotkeyPreset(.commandDoubleTap)
        #expect(state.hotkeyPreset == .commandDoubleTap)
        state.cleanup()
    }

    @Test("Long Option release cancels its pending start and cannot stop a later session")
    func longOptionReleaseMatchesStartup() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        let state = AppState(audioRecorder: recorder, cuePlayer: MockCuePlayer(), recordingIndicator: MockRecordingIndicator())
        let press = UUID()
        let start = Task { await state.startListening(longOptionPressID: press) }
        while recorder.startCallCount == 0 { await Task.yield() }
        await state.handleHotkeyAction(.endLongOptionPress(UUID()))
        #expect(state.isStarting)
        await state.handleHotkeyAction(.endLongOptionPress(press))
        #expect(!state.isStarting)
        recorder.completeStart(with: .started(MockAudioRecorder.defaultInputDevice))
        await start.value

        recorder.shouldHoldStart = false
        await state.startListening()
        await state.handleHotkeyAction(.endLongOptionPress(press))
        #expect(state.isRecording)
        await state.stopListening()
        state.cleanup()
    }

    @Test("Cancelling startup fences a late successful completion")
    func lateStartCompletionAfterCancelIsIgnored() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        let cuePlayer = MockCuePlayer()
        let indicator = MockRecordingIndicator()
        let state = AppState(audioRecorder: recorder, cuePlayer: cuePlayer, recordingIndicator: indicator)
        state.isRecordingCueEnabled = true

        let start = Task { await state.startListening() }
        while recorder.startCallCount == 0 { await Task.yield() }
        let pendingGeneration = recorder.requests[0].generation

        await state.stopListening()
        #expect(recorder.invalidatedGenerations == [pendingGeneration])
        #expect(state.isStarting == false)
        #expect(state.isRecording == false)

        recorder.completeStart(with: .started(MockAudioRecorder.defaultInputDevice))
        await start.value
        #expect(state.isRecording == false)
        #expect(cuePlayer.events.isEmpty)
        #expect(indicator.showRecordingCallCount == 0)
        state.cleanup()
    }

    @Test("A stale start completion cannot clear replacement startup feedback")
    func staleStartCompletionPreservesReplacementFeedback() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        let feedback = MockAudioFeedbackPresenter()
        let scheduler = ManualDeadlineScheduler()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: feedback,
            feedbackScheduler: scheduler,
            // The caret startup bubble only exists in 「仅光标圆点」; with the capsule on (default) the
            // capsule's warming text replaces it (D2, covered by DictationCapsuleTests).
            indicatorStyleProvider: { .dotOnly }
        )

        let firstStart = Task { await state.startListening() }
        while recorder.startCallCount < 1 { await Task.yield() }
        let firstGeneration = recorder.requests[0].generation
        await state.stopListening()

        let secondStart = Task { await state.startListening() }
        while recorder.startCallCount < 2 { await Task.yield() }
        let secondGeneration = recorder.requests[1].generation
        let hideCountBeforeStaleCompletion = feedback.hiddenKinds.count

        recorder.completeStart(
            generation: firstGeneration,
            with: .started(MockAudioRecorder.defaultInputDevice)
        )
        await firstStart.value

        #expect(state.isStarting == true)
        #expect(state.isRecording == false)
        #expect(feedback.hiddenKinds.count == hideCountBeforeStaleCompletion)
        #expect(scheduler.fireNext())
        for _ in 0..<100 {
            if feedback.shown.contains(where: { $0.1 == .startup }) { break }
            await Task.yield()
        }
        #expect(feedback.shown.contains(where: { $0.1 == .startup }))

        recorder.completeStart(
            generation: secondGeneration,
            with: .started(MockAudioRecorder.defaultInputDevice)
        )
        await secondStart.value
        #expect(state.isRecording == true)
        state.cleanup()
    }

    @Test("Cancelling startup remains busy until the matching cancellation retires")
    func cancellationBlocksReplacementStart() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        recorder.shouldHoldCancellation = true
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )

        let firstStart = Task { await state.startListening() }
        while recorder.startCallCount == 0 { await Task.yield() }
        #expect(recorder.pendingStartCount == 1)
        let cancellation = Task { await state.stopListening() }
        while recorder.invalidatedGenerations.isEmpty { await Task.yield() }
        #expect(recorder.hasPendingCancellation)

        await state.startListening()
        #expect(recorder.startCallCount == 1)
        #expect(state.isSessionConfigurationLocked == true)

        recorder.completeCancellation(with: .retired)
        await cancellation.value
        recorder.completeStart(with: .started(MockAudioRecorder.defaultInputDevice))
        await firstStart.value
        #expect(state.isRecording == false)

        recorder.shouldHoldStart = false
        await state.startListening()
        #expect(recorder.startCallCount == 2)
        #expect(state.isRecording == true)
        state.cleanup()
    }

    @Test("An in-flight stop rejects replacement start until its owned result completes")
    func stoppingSessionBlocksReplacementStart() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStop = true
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        await state.startListening()

        let stop = Task { await state.stopListening() }
        while recorder.stopCallCount == 0 { await Task.yield() }
        #expect(recorder.hasPendingStop)
        await state.startListening()
        #expect(recorder.startCallCount == 1)
        #expect(state.isSessionConfigurationLocked == true)

        recorder.completeStop()
        await stop.value
        recorder.shouldHoldStop = false
        await state.startListening()
        #expect(recorder.startCallCount == 2)
        #expect(state.isRecording == true)
        state.cleanup()
    }

    @Test("A stale cancelled LLM completion cannot mutate the replacement session")
    func staleCancelledLLMCompletionIsReadOnly() async {
        await assertStalePolishCompletionIsReadOnly(
            error: URLError(.cancelled)
        )
    }

    @Test("A stale failed LLM completion cannot mutate the replacement session")
    func staleFailedLLMCompletionIsReadOnly() async {
        await assertStalePolishCompletionIsReadOnly(
            error: ControlledPolishError.failed
        )
    }

    private func assertStalePolishCompletionIsReadOnly(error: Error) async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let indicator = MockRecordingIndicator()
        let pipeline = ControlledTranscriptionPipeline(polishError: error)
        let scheduler = ManualDeadlineScheduler()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: indicator,
            llmConfiguredProvider: { true },
            feedbackScheduler: scheduler,
            audioTranscriber: { audioData, _, _ in
                try await pipeline.transcribe(audioData: audioData)
            },
            polishStreamer: { _, _, _ in
                try await pipeline.polish()
            }
        )

        await state.startListening(mode: .forceEnabled)
        let staleTask = Task {
            await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        }
        await pipeline.polishEntered.value()

        // This task calls the pipeline entry point directly, so it is intentionally not the
        // recorder-owned currentPolishTask. Stopping still invalidates its session/pipeline token.
        await state.stopListening()
        await state.startListening(mode: .forceDisabled)
        let currentTask = Task {
            await state.transcribeAndInsert(Data([2]), source: .silenceSegment)
        }
        await pipeline.currentASREntered.value()

        var stateChangeCount = 0
        state.onStateChanged = { stateChangeCount += 1 }
        let expectedStatus = state.statusText
        let expectedProcessing = state.isProcessing
        let expectedPolishing = state.isPolishing
        let expectedLedger = state.debugLedgerSnapshot
        let expectedIndicatorCalls = (
            indicator.showRecordingCallCount,
            indicator.showProcessingCallCount,
            indicator.hideCallCount
        )

        pipeline.polishRelease.resolve(())
        await staleTask.value

        #expect(state.statusText == expectedStatus)
        #expect(state.isProcessing == expectedProcessing)
        #expect(state.isPolishing == expectedPolishing)
        #expect(state.debugLedgerSnapshot == expectedLedger)
        #expect(stateChangeCount == 0)
        #expect(indicator.showRecordingCallCount == expectedIndicatorCalls.0)
        #expect(indicator.showProcessingCallCount == expectedIndicatorCalls.1)
        #expect(indicator.hideCallCount == expectedIndicatorCalls.2)

        state.onStateChanged = nil
        state.cleanup()
        pipeline.currentASRRelease.resolve(())
        await currentTask.value
    }

    @Test("Stop timeout cancels the old segment and gives the final segment a new pipeline epoch")
    func stopTimeoutFencesLateSegmentFromFinalPipeline() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.stopResult = .stopped(ContinuousAudioStopPayload(
            remainingAudio: Data([2]),
            discard: nil
        ))
        let scheduler = ManualDeadlineScheduler()
        let oldEntered = OneShotResult<Void>()
        let oldRelease = OneShotResult<Void>()
        let oldTranscriberReturned = OneShotResult<Void>()
        let indicator = MockRecordingIndicator()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: indicator,
            feedbackScheduler: scheduler,
            audioTranscriber: { data, _, _ in
                if data.first == 1 {
                    oldEntered.resolve(())
                    await oldRelease.value()
                    oldTranscriberReturned.resolve(())
                    return "stale segment"
                }
                return ""
            }
        )
        await state.startListening(mode: .forceDisabled)
        recorder.onSegmentReady?(Data([1]))
        await oldEntered.value()

        let stop = Task { await state.stopListening() }
        while !scheduler.fireNext() { await Task.yield() }
        await stop.value
        let expectedStatus = state.statusText
        let expectedLastTranscription = state.lastTranscription
        let expectedLedger = state.debugLedgerSnapshot
        let expectedIndicatorCalls = (
            indicator.showRecordingCallCount,
            indicator.showProcessingCallCount,
            indicator.hideCallCount
        )

        oldRelease.resolve(())
        await oldTranscriberReturned.value()
        for _ in 0..<100 { await Task.yield() }

        #expect(state.statusText == expectedStatus)
        #expect(state.lastTranscription == expectedLastTranscription)
        #expect(state.debugLedgerSnapshot == expectedLedger)
        #expect(state.isProcessing == false)
        #expect(state.isPolishing == false)
        #expect(indicator.showRecordingCallCount == expectedIndicatorCalls.0)
        #expect(indicator.showProcessingCallCount == expectedIndicatorCalls.1)
        #expect(indicator.hideCallCount == expectedIndicatorCalls.2)
        state.cleanup()
    }

    @Test("A queued insertion rejected by stop reset leaves no committed state")
    func rejectedInsertionHasNoGhostHistoryLedgerOrClipboardText() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let executor = DictationInsertionExecutor()
        let actions = InsertionActionProbe()
        let scheduler = ManualDeadlineScheduler()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            feedbackScheduler: scheduler,
            audioTranscriber: { _, _, _ in "ghost-\(UUID().uuidString)" },
            insertionExecutor: executor,
            insertionActions: actions.actions
        )
        await state.startListening(mode: .forceDisabled)

        let queueEntered = OneShotResult<Void>()
        let queueRelease = DispatchSemaphore(value: 0)
        executor.debugBlockQueue(entered: queueEntered, release: queueRelease)
        await queueEntered.value()

        recorder.onSegmentReady?(Data([1]))
        await waitUntil { executor.debugPendingItemCount >= 1 }
        let historyIDsBefore = Set(TranscriptionHistory.shared.items.map(\.id))
        #expect(state.lastTranscription.isEmpty)
        #expect(state.sessionInsertedText.isEmpty)

        let stop = Task { await state.stopListening() }
        while !scheduler.fireNext() { await Task.yield() }
        await waitUntil { executor.debugPendingItemCount >= 2 }
        queueRelease.signal()
        await stop.value

        #expect(actions.insertions.isEmpty)
        #expect(actions.tokens.isEmpty)
        #expect(actions.returnCount == 0)
        #expect(state.lastTranscription.isEmpty)
        #expect(state.sessionInsertedText.isEmpty)
        // Only this test's own text counts: other suites run in parallel and add their own history items.
        #expect(!TranscriptionHistory.shared.items.contains {
            !historyIDsBefore.contains($0.id) && $0.text.hasPrefix("ghost-")
        })
        #expect(state.debugLedgerSnapshot.success == 0)
        #expect(state.debugLedgerSnapshot.failed == 0)
        #expect(state.debugLedgerSnapshot.empty == 0)
        #expect(state.debugLedgerSnapshot.inFlight == 0)
        #expect(state.debugLedgerSnapshot.retrying == 0)
        state.cleanup()
    }

    @Test("A committed stream token survives stop timeout while later tokens are rejected")
    func committedStreamTokenSurvivesStopTimeout() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let scheduler = ManualDeadlineScheduler()
        let actions = InsertionActionProbe()
        let firstTokenCommitted = OneShotResult<Void>()
        let streamRelease = OneShotResult<Void>()
        let streamFinished = OneShotResult<Void>()
        let firstToken = "committed partial"
        let rejectedToken = " must not appear"
        let historyIDsBefore = Set(TranscriptionHistory.shared.items.map(\.id))
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true },
            feedbackScheduler: scheduler,
            audioTranscriber: { _, _, _ in "raw transcription" },
            polishStreamer: { _, _, onToken in
                try await onToken(firstToken)
                firstTokenCommitted.resolve(())
                await streamRelease.value()
                try await onToken(rejectedToken)
                streamFinished.resolve(())
            },
            insertionActions: actions.actions
        )
        defer {
            TranscriptionHistory.shared.items
                .filter { !historyIDsBefore.contains($0.id) }
                .forEach { TranscriptionHistory.shared.remove(id: $0.id) }
            state.cleanup()
        }
        state.isAutoSendAfterStopEnabled = true
        await state.startListening(mode: .forceEnabled)

        recorder.onSegmentReady?(Data([1]))
        await firstTokenCommitted.value()

        let committedHistory = TranscriptionHistory.shared.items.filter {
            !historyIDsBefore.contains($0.id)
        }
        #expect(actions.tokens == [firstToken])
        #expect(actions.insertions.isEmpty)
        #expect(state.lastTranscription == firstToken)
        #expect(state.sessionInsertedText == firstToken)
        #expect(state.debugDidInsertTextDuringCurrentSession)
        #expect(committedHistory.isEmpty)
        #expect(state.debugLedgerSnapshot.success == 1)
        #expect(state.debugLedgerSnapshot.successfulCharacters == firstToken.count)
        #expect(state.debugLedgerSnapshot.empty == 0)

        let stop = Task { await state.stopListening() }
        while !scheduler.fireNext() { await Task.yield() }
        await stop.value

        #expect(actions.tokens == [firstToken])
        #expect(actions.insertions.isEmpty)
        #expect(actions.returnCount == 1)
        #expect(actions.finalClipboards == [firstToken])
        #expect(TranscriptionHistory.shared.items.filter {
            !historyIDsBefore.contains($0.id)
        }.map(\.text) == [firstToken])

        streamRelease.resolve(())
        await streamFinished.value()
        for _ in 0..<100 { await Task.yield() }

        #expect(actions.tokens == [firstToken])
        #expect(actions.returnCount == 1)
        #expect(actions.finalClipboards == [firstToken])
        #expect(TranscriptionHistory.shared.items.filter {
            !historyIDsBefore.contains($0.id)
        }.map(\.text) == [firstToken])
    }

    @Test("Cancelled stream partial output commits non-empty session state")
    func partialStreamingOutputCommitsActualText() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let actions = InsertionActionProbe()
        let partialText = "inserted partial"
        let historyIDsBefore = Set(TranscriptionHistory.shared.items.map(\.id))
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true },
            audioTranscriber: { _, _, _ in "raw transcription" },
            polishStreamer: { _, _, onToken in
                try await onToken(partialText)
                throw URLError(.cancelled)
            },
            insertionActions: actions.actions
        )
        defer {
            TranscriptionHistory.shared.items
                .filter { !historyIDsBefore.contains($0.id) }
                .forEach { TranscriptionHistory.shared.remove(id: $0.id) }
            state.cleanup()
        }
        await state.startListening(mode: .forceEnabled)

        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)

        let committedHistory = TranscriptionHistory.shared.items.filter {
            !historyIDsBefore.contains($0.id)
        }
        #expect(actions.tokens == [partialText])
        #expect(actions.insertions.isEmpty)
        #expect(actions.returnCount == 0)
        #expect(state.lastTranscription == partialText)
        #expect(state.sessionInsertedText == partialText)
        #expect(state.debugDidInsertTextDuringCurrentSession)
        #expect(committedHistory.count == 1)
        #expect(committedHistory.first?.text == partialText)
        #expect(state.debugLedgerSnapshot.success == 1)
        #expect(state.debugLedgerSnapshot.successfulCharacters == partialText.count)
        #expect(state.debugLedgerSnapshot.empty == 0)
        #expect(state.statusText.contains("AI 润色中断"))
    }

    @Test("A complete stream commits one history item and one Return without duplicate text")
    func completeStreamingOutputCommitsExactlyOnce() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let actions = InsertionActionProbe()
        let tokens = ["first ", "second"]
        let expectedText = tokens.joined()
        let historyIDsBefore = Set(TranscriptionHistory.shared.items.map(\.id))
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true },
            audioTranscriber: { _, _, _ in "raw transcription" },
            polishStreamer: { _, _, onToken in
                for token in tokens {
                    try await onToken(token)
                }
            },
            insertionActions: actions.actions
        )
        defer {
            TranscriptionHistory.shared.items
                .filter { !historyIDsBefore.contains($0.id) }
                .forEach { TranscriptionHistory.shared.remove(id: $0.id) }
            state.cleanup()
        }
        state.isAutoSendAfterStopEnabled = true
        await state.startListening(mode: .forceEnabled)

        await state.transcribeAndInsert(Data([1]), source: .manualStopFinalSegment)

        let committedHistory = TranscriptionHistory.shared.items.filter {
            !historyIDsBefore.contains($0.id)
        }
        #expect(actions.tokens == tokens)
        #expect(actions.insertions.isEmpty)
        #expect(actions.returnCount == 1)
        #expect(state.lastTranscription == expectedText)
        #expect(state.sessionInsertedText == expectedText)
        #expect(state.debugDidInsertTextDuringCurrentSession)
        #expect(committedHistory.count == 1)
        #expect(committedHistory.first?.text == expectedText)
        #expect(state.debugLedgerSnapshot.success == 1)
        #expect(state.debugLedgerSnapshot.successfulCharacters == expectedText.count)
        #expect(state.debugLedgerSnapshot.empty == 0)
    }

    @Test("A stale retry completion cannot release or mutate the replacement retry")
    func staleRetryCannotClearReplacementSlot() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let staleEntered = OneShotResult<Void>()
        let staleRelease = OneShotResult<Void>()
        let staleReturned = OneShotResult<Void>()
        let currentEntered = OneShotResult<Void>()
        let currentRelease = OneShotResult<Void>()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { data, _, _ in
                if data.first == 1 {
                    staleEntered.resolve(())
                    await staleRelease.value()
                    staleReturned.resolve(())
                    return "must not land"
                }
                currentEntered.resolve(())
                await currentRelease.value()
                return ""
            }
        )

        await state.startListening(mode: .forceDisabled)
        state.debugEnqueueRetryForTesting(Data([1]))
        state.debugPumpRetryQueueForTesting()
        await staleEntered.value()
        #expect(state.debugRetryPumpIsOccupied)

        await state.stopListening()
        await state.startListening(mode: .forceDisabled)
        state.debugEnqueueRetryForTesting(Data([2]))
        state.debugPumpRetryQueueForTesting()
        await currentEntered.value()
        let replacementLedger = state.debugLedgerSnapshot
        let replacementStatus = state.statusText

        staleRelease.resolve(())
        await staleReturned.value()
        for _ in 0..<100 { await Task.yield() }

        #expect(state.debugRetryPumpIsOccupied)
        #expect(state.debugLedgerSnapshot == replacementLedger)
        #expect(state.statusText == replacementStatus)
        #expect(state.lastTranscription != "must not land")

        currentRelease.resolve(())
        await waitUntil { !state.debugRetryPumpIsOccupied }
        state.cleanup()
    }

    @Test("A stale failover probe cannot fail back or release the replacement probe")
    func staleFailoverProbeCannotMutateReplacementSession() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let staleEntered = OneShotResult<Void>()
        let staleRelease = OneShotResult<Void>()
        let currentEntered = OneShotResult<Void>()
        let currentRelease = OneShotResult<Void>()
        let checker = ControlledHealthChecker(steps: [
            .init(entered: staleEntered, release: staleRelease, result: true),
            .init(entered: currentEntered, release: currentRelease, result: false)
        ])
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            asrHealthChecker: { url in await checker.check(url) }
        )

        await state.startListening(mode: .forceDisabled)
        state.debugBeginFailoverProbeForTesting()
        await staleEntered.value()
        #expect(state.debugFailoverProbeIsOccupied)

        await state.stopListening()
        await state.startListening(mode: .forceDisabled)
        state.debugBeginFailoverProbeForTesting()
        await currentEntered.value()
        #expect(state.isASRFailoverActive)

        staleRelease.resolve(())
        for _ in 0..<100 { await Task.yield() }

        #expect(state.debugFailoverProbeIsOccupied)
        #expect(state.isASRFailoverActive)

        currentRelease.resolve(())
        await waitUntil { !state.debugFailoverProbeIsOccupied }
        #expect(state.isASRFailoverActive)
        state.cleanup()
    }

    @Test("Startup timeout schedules one controlled relaunch when no meeting is recording")
    func startupTimeoutSchedulesRelaunch() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.startResult = .timedOut
        let recovery = MockAudioStartupRecoveryController()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioStartupRecoveryController: recovery,
            meetingRecordingProvider: { false }
        )

        await state.startListening()

        #expect(state.isStarting == false)
        #expect(state.isRecording == false)
        #expect(recovery.scheduleCallCount == 1)
        #expect(state.statusText.contains("正在重新启动"))
        await state.startListening()
        #expect(recorder.startCallCount == 1)
        state.cleanup()
    }

    @Test("Startup timeout never relaunches while a meeting is recording")
    func startupTimeoutDuringMeetingDoesNotRelaunch() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.startResult = .timedOut
        let recovery = MockAudioStartupRecoveryController()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioStartupRecoveryController: recovery,
            meetingRecordingProvider: { true }
        )

        await state.startListening()

        #expect(recovery.scheduleCallCount == 0)
        #expect(state.statusText.contains("会议录音中未自动重启"))
        state.cleanup()
    }

    @Test("A meeting that starts after relaunch scheduling cancels termination")
    func meetingStartCancelsPendingRelaunch() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.startResult = .timedOut
        let recovery = MockAudioStartupRecoveryController()
        var meetingIsRecording = false
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioStartupRecoveryController: recovery,
            meetingRecordingProvider: { meetingIsRecording }
        )

        await state.startListening()
        #expect(state.isRelaunchPending == true)
        meetingIsRecording = true
        recovery.simulateTerminationCheck()

        #expect(state.isRelaunchPending == false)
        #expect(state.statusText.contains("会议录音中未自动重启"))
        state.cleanup()
    }

    @Test("Fallback startup reports the actual device without overwriting the preferred UID")
    func fallbackStartupKeepsPreferredUID() async {
        resetDefaults()
        UserDefaults.standard.set("saved-preferred", forKey: DefaultsKeys.preferredInputDeviceUID)
        let recorder = MockAudioRecorder()
        recorder.startResult = .started(ActiveInputDevice(
            id: 2,
            uid: "builtin",
            name: "Mac Microphone",
            selectionRole: .systemDefaultFallback,
            fallbackReason: .preferredUnavailable
        ))
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )

        await state.startListening()

        #expect(recorder.requests.first?.preferredInputDeviceUID == "saved-preferred")
        #expect(state.activeInputDevice?.name == "Mac Microphone")
        #expect(state.inputDeviceMenuLine == "输入：Mac Microphone（系统默认）")
        #expect(UserDefaults.standard.string(forKey: DefaultsKeys.preferredInputDeviceUID) == "saved-preferred")
        state.cleanup()
    }

    @Test("A discovered preferred UID is persisted only after startup publishes success")
    func preferredUIDPersistsOnlyAfterSuccessfulStart() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.shouldHoldStart = true
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        let start = Task { await state.startListening() }
        await waitUntil { recorder.startCallCount == 1 }

        #expect(UserDefaults.standard.string(forKey: DefaultsKeys.preferredInputDeviceUID) == nil)
        recorder.completeStart(with: .started(ActiveInputDevice(
            id: 77,
            uid: "newly-verified-insta",
            name: PreferredInputDeviceResolver.discoveryName,
            selectionRole: .preferred,
            fallbackReason: nil
        )))
        await start.value

        #expect(UserDefaults.standard.string(forKey: DefaultsKeys.preferredInputDeviceUID) == "newly-verified-insta")
        state.cleanup()
    }

    @Test("Recording cues only play on successful start and stop")
    func recordingCuesOnSuccessfulTransitions() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let cuePlayer = MockCuePlayer()
        let indicator = MockRecordingIndicator()
        let state = AppState(audioRecorder: recorder, cuePlayer: cuePlayer, recordingIndicator: indicator)
        state.isRecordingCueEnabled = true

        await state.startListening()
        await state.stopListening()

        #expect(cuePlayer.events == [.startListening, .stopListening])
        #expect(indicator.showRecordingCallCount == 1)
        #expect(indicator.hideCallCount == 1)
        #expect(recorder.stopCallCount == 1)
        state.cleanup()
    }

    @Test("Recording cue toggle suppresses start and stop sounds")
    func recordingCueToggleSuppressesPlayback() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let cuePlayer = MockCuePlayer()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: cuePlayer,
            recordingIndicator: MockRecordingIndicator()
        )
        state.isRecordingCueEnabled = false

        await state.startListening()
        await state.stopListening()

        #expect(state.isRecording == false)
        #expect(cuePlayer.events.isEmpty)
        state.cleanup()
    }

    @Test("Repeated stop does not replay stop cue")
    func repeatedStopDoesNotReplayCue() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let cuePlayer = MockCuePlayer()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: cuePlayer,
            recordingIndicator: MockRecordingIndicator()
        )
        state.isRecordingCueEnabled = true

        await state.startListening()
        await state.stopListening()
        await state.stopListening()

        #expect(cuePlayer.events == [.startListening, .stopListening])
        #expect(recorder.stopCallCount == 1)
        state.cleanup()
    }

    @Test("Recording cue preference is locked for the active session")
    func recordingCuePreferenceLocksDuringSession() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let cuePlayer = MockCuePlayer()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: cuePlayer,
            recordingIndicator: MockRecordingIndicator()
        )
        state.isRecordingCueEnabled = true

        await state.startListening()
        state.isRecordingCueEnabled = false
        await state.stopListening()

        #expect(state.isRecordingCueEnabled == true)
        #expect(cuePlayer.events == [.startListening, .stopListening])
        state.cleanup()
    }

    // MARK: - Auto Send Tests

    @Test("Auto-send preference defaults to off and persists")
    func autoSendPreferencePersistence() {
        resetDefaults()
        let state = AppState()
        #expect(state.isAutoSendAfterStopEnabled == false)

        state.isAutoSendAfterStopEnabled = true
        #expect(state.isAutoSendAfterStopEnabled == true)

        let reloadedState = AppState()
        #expect(reloadedState.isAutoSendAfterStopEnabled == true)

        state.cleanup()
        reloadedState.cleanup()
        resetDefaults()
    }

    @Test("Listening status includes send-on-stop hint only when enabled")
    func listeningStatusHint() {
        resetDefaults()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )
        #expect(state.listeningStatusText == "听写中…")
        #expect(state.secondaryMenuHintText == "停顿时自动转写")
        #expect(state.hotkeyMenuHintText == "热键：长按左 ⌥ 开始说话，松开结束")
        #expect(state.currentHotkeyMenuTitle == "当前：长按左 ⌥ 说话")

        state.isAutoSendAfterStopEnabled = true
        #expect(state.listeningStatusText == "听写中…（结束后发送）")
        #expect(state.secondaryMenuHintText == "停顿时自动转写；结束听写后才发送")

        state.cleanup()
        resetDefaults()
    }

    @Test("Non-default hotkey preset keeps legacy menu hint wording")
    func nonDefaultHotkeyHint() {
        resetDefaults()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )

        state.updateHotkeyPreset(.commandDoubleTap)

        #expect(state.hotkeyMenuHintText == "热键：双击 ⌘ 开始 / 结束听写")
        #expect(state.secondaryMenuHintText == "停顿时自动转写")
        state.cleanup()
    }

    @Test("Unavailable presets fall back to left Option, and saved valid presets survive reload")
    func storedHotkeyPreset() {
        let key = DefaultsKeys.hotkeyPreset
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let cases: [(String, HotkeyPreset)] = [
            ("obsolete", .leftOptionLongPress),
            ("leftOptionLongPress", .leftOptionLongPress),
            ("optionDoubleTap", .optionDoubleTap),
            ("optionLongPress", .optionLongPress),
            ("rightOptionHold", .rightOptionHold)
        ]
        for (stored, expected) in cases {
            UserDefaults.standard.set(stored, forKey: key)
            let state = AppState(
                audioRecorder: MockAudioRecorder(),
                cuePlayer: MockCuePlayer(),
                recordingIndicator: MockRecordingIndicator()
            )
            #expect(state.hotkeyPreset == expected)
            state.cleanup()
        }
    }

    @Test("Idle state keeps double-tap instructions visible when selected")
    func idleStateKeepsSecondaryHint() {
        resetDefaults()
        UserDefaults.standard.set(HotkeyPreset.optionDoubleTap.rawValue, forKey: DefaultsKeys.hotkeyPreset)
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )

        #expect(state.hotkeyMenuHintText == "热键：双击 ⌥ 原文转写，三击 ⌥ AI 润色")
        #expect(state.secondaryMenuHintText == "停顿时自动转写；单击 ⌥ 结束")
        state.cleanup()
    }

    @Test("Double-tap hotkey copy removes AI promise when LLM is unavailable")
    func doubleTapHotkeyCopyWhenLLMUnavailable() {
        resetDefaults()
        UserDefaults.standard.set(HotkeyPreset.optionDoubleTap.rawValue, forKey: DefaultsKeys.hotkeyPreset)
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { false }
        )

        #expect(state.currentHotkeyMenuTitle == "当前：双击 ⌥")
        #expect(state.hotkeyMenuHintText == "热键：双击 ⌥ 原文转写")
        #expect(state.menuTitle(for: .optionDoubleTap) == "双击 ⌥ 原文转写")
        state.cleanup()
    }

    @Test("Forced raw session ignores global AI preference")
    func forcedRawSessionIgnoresGlobalPreference() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )
        state.isAIPolishEnabled = true

        await state.startListening(mode: .forceDisabled)

        #expect(state.currentSessionAIPolishMode == .forceDisabled)
        #expect(state.shouldUseAIPolish(for: .silenceSegment) == false)
        #expect(state.listeningStatusText == "听写中…（原文转写）")
        state.cleanup()
    }

    @Test("Forced AI session ignores global AI preference when configured")
    func forcedAISessionIgnoresGlobalPreference() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )
        state.isAIPolishEnabled = false

        await state.startListening(mode: .forceEnabled)

        #expect(state.currentSessionAIPolishMode == .forceEnabled)
        #expect(state.shouldUseAIPolish(for: .silenceSegment) == true)
        #expect(state.listeningStatusText == "听写中…（AI 润色）")
        state.cleanup()
    }

    @Test("Forced AI session degrades to raw when LLM is unavailable")
    func forcedAISessionDegradesToRaw() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { false }
        )
        state.isAIPolishEnabled = false

        await state.startListening(mode: .forceEnabled)

        #expect(state.currentSessionAIPolishMode == .forceDisabled)
        #expect(state.shouldUseAIPolish(for: .silenceSegment) == false)
        #expect(state.menuBarBadgeText == " RAW")
        #expect(state.statusText == "AI 润色不可用，本次改用原文转写")
        try? await Task.sleep(for: .milliseconds(1300))
        #expect(state.statusText == "听写中…（原文转写）")
        state.cleanup()
    }

    @Test("Follow-global session resolves to effective AI mode")
    func followGlobalSessionResolvesEffectiveMode() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )
        state.isAIPolishEnabled = true

        await state.startListening(mode: .followGlobalPreference)

        #expect(state.currentSessionAIPolishMode == .followGlobalPreference)
        #expect(state.effectiveAIPolishMode(for: .silenceSegment) == .forceEnabled)
        #expect(state.listeningStatusText == "听写中…（AI 润色）")
        state.cleanup()
    }

    @Test("Hotkey action routes raw and AI session overrides")
    func hotkeyActionRoutesSessionModes() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true }
        )

        await state.handleHotkeyAction(.startListening(.raw))
        #expect(state.currentSessionAIPolishMode == .forceDisabled)
        await state.stopListening()

        await state.handleHotkeyAction(.startListening(.aiPolished))
        #expect(state.currentSessionAIPolishMode == .forceEnabled)
        await state.stopListening()

        state.cleanup()
    }

    @Test("Processing status text matches current recording and auto-send states")
    func processingStatusTextVariants() {
        #expect(
            AppState.processingStatusText(
                phase: .transcribing,
                source: .silenceSegment,
                isRecording: true,
                isAutoSendAfterStopEnabled: false,
                sessionMode: .forceDisabled
            ) == "听写中…（正在识别原文）"
        )
        #expect(
            AppState.processingStatusText(
                phase: .transcribing,
                source: .silenceSegment,
                isRecording: true,
                isAutoSendAfterStopEnabled: true,
                sessionMode: .forceEnabled
            ) == "听写中…（等待 AI 润色，结束后发送）"
        )
        #expect(
            AppState.processingStatusText(
                phase: .waitingForAI,
                source: .manualStopFinalSegment,
                isRecording: false,
                isAutoSendAfterStopEnabled: true
            ) == "等待 AI 润色…（最后一段完成后发送）"
        )
        #expect(
            AppState.processingStatusText(
                phase: .finalizingInsertion,
                source: .silenceSegment,
                isRecording: false,
                isAutoSendAfterStopEnabled: false
            ) == "正在完成插入…"
        )
    }

    @Test("startListening failure updates user-visible status")
    func startListeningFailureUpdatesStatus() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.startShouldSucceed = false
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        var stateChangeCount = 0
        state.onStateChanged = {
            stateChangeCount += 1
        }

        await state.startListening()

        #expect(state.statusText == "无法启动麦克风，录音未开始")
        #expect(stateChangeCount == 2)
        state.cleanup()
    }

    @Test("Every startup failure has persistent menu details and visible feedback")
    func startupFailuresHaveReviewableFeedback() async {
        let failures: [ContinuousAudioStartResult] = [
            .failed(.permissionDenied),
            .failed(.noInputDevice),
            .failed(.invalidInputFormat),
            .failed(.deviceBindingFailed),
            .failed(.inputStreamNotReady),
            .failed(.engineStartFailed),
            .workerPoisoned
        ]

        for failure in failures {
            resetDefaults()
            let recorder = MockAudioRecorder()
            recorder.startResult = failure
            let feedback = MockAudioFeedbackPresenter()
            let state = AppState(
                audioRecorder: recorder,
                cuePlayer: MockCuePlayer(),
                recordingIndicator: MockRecordingIndicator(),
                audioFeedbackPresenter: feedback
            )

            await state.startListening()

            #expect(state.lastAudioStartFeedback != nil)
            #expect(state.statusText.contains("录音未开始"))
            #expect(state.menuBarTooltipText.contains("录音未开始"))
            #expect(state.inputDeviceMenuLine != nil)
            #expect(feedback.shown.last?.1 == .transient)
            #expect(feedback.announcements.last?.contains("录音未开始") == true)
            state.cleanup()
        }
    }

    @Test("Missing input callbacks have distinct microphone-not-ready feedback")
    func inputStreamNotReadyFeedbackIsDistinct() {
        let spec = AppState.audioStartFeedbackSpec(for: .failed(.inputStreamNotReady))

        #expect(spec?.symbolName == "mic.slash")
        #expect(spec?.title == "麦克风未就绪")
        #expect(spec?.detail == "录音未开始，请检查输入设备或系统输入设置")
        #expect(spec?.statusText == "麦克风未返回音频，录音未开始")
        #expect(spec?.inputMenuLine == "输入：麦克风未返回音频")
        #expect(spec?.tooltipText.contains("麦克风未返回音频") == true)
        #expect(spec?.accessibilityAnnouncement == "麦克风未就绪，录音未开始，请检查输入设备或系统输入设置")
    }

    @Test("Missing callback startup never exposes recording indicator or start cue")
    func missingCallbackStartupHasNoFalseSuccessUI() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        recorder.startResult = .failed(.inputStreamNotReady)
        let cue = MockCuePlayer()
        let indicator = MockRecordingIndicator()
        let feedback = MockAudioFeedbackPresenter()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: cue,
            recordingIndicator: indicator,
            audioFeedbackPresenter: feedback
        )

        await state.startListening()

        #expect(state.isRecording == false)
        #expect(indicator.showRecordingCallCount == 0)
        #expect(cue.events.isEmpty)
        #expect(feedback.announcementPriorities.last == .high)
        state.cleanup()
    }

    @Test("Recovery state drives orange UI, deduplicates failures, and returns on valid callback")
    func recoveryUIIsHonestAndDeduplicated() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let indicator = MockRecordingIndicator()
        let feedback = MockAudioFeedbackPresenter()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: indicator,
            audioFeedbackPresenter: feedback
        )
        await state.startListening()
        let baselineAnnouncementCount = feedback.announcements.count

        state.handleEngineRecoveryEvent(.recovering(reason: .configChange))

        #expect(state.isRecoveringAudio)
        #expect(state.menuBarIcon == "mic.badge.xmark")
        #expect(NSImage(
            systemSymbolName: state.menuBarIcon,
            accessibilityDescription: nil
        ) != nil)
        #expect(state.menuBarBadgeText == " …")
        #expect(state.menuBarTooltipText.contains("录音中断，正在尝试恢复"))
        #expect(state.menuBarAccessibilityDescription.contains("录音中断，正在尝试恢复"))
        #expect(state.inputDeviceMenuLine == "输入：Mock Microphone（正在恢复）")
        #expect(indicator.showRecoveringCallCount == 1)

        let failure = AudioEngineRecoveryEvent.inputUnavailable(
            reason: .configChange,
            failure: .inputStreamNotReady
        )
        state.handleEngineRecoveryEvent(failure)
        let afterFirstFailure = feedback.announcements.count
        state.handleEngineRecoveryEvent(failure)

        #expect(afterFirstFailure == baselineAnnouncementCount + 2)
        #expect(feedback.announcements.count == afterFirstFailure)
        #expect(indicator.showRecoveringCallCount == 1)
        #expect(state.statusText == "⚠️ 录音中断，正在尝试恢复")

        state.handleEngineRecoveryEvent(.recovered(
            reason: .configChange,
            inputDevice: MockAudioRecorder.defaultInputDevice,
            shouldPersistUID: false
        ))

        #expect(state.isRecoveringAudio == false)
        #expect(indicator.showRecordingCallCount == 2)
        #expect(state.menuBarAccessibilityDescription.contains("正在听写"))
        await state.stopListening()
        state.cleanup()
    }

    @Test("Recovering state suppresses no-speech and transcription-stall watchdogs")
    func recoverySuppressesWatchdogBlame() async {
        resetDefaults()
        let recorder = MockAudioRecorder()
        let feedback = MockAudioFeedbackPresenter()
        let state = AppState(
            audioRecorder: recorder,
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: feedback
        )
        await state.startListening()
        state.handleEngineRecoveryEvent(.recovering(reason: .watchdog))
        let recoveryStatus = state.statusText
        let recoveryFeedback = state.lastTranscriptionFeedback
        let announcementCount = feedback.announcements.count
        let now = ProcessInfo.processInfo.systemUptime

        state.debugSetRecordingWatchdogTimes(
            sessionStartedAt: now - 30,
            lastSpeechAt: now - 30
        )
        state.debugEvaluateWrongMicWatchdog()

        #expect(state.statusText == recoveryStatus)
        #expect(state.lastTranscriptionFeedback == recoveryFeedback)
        #expect(feedback.announcements.count == announcementCount)

        state.debugSetRecordingWatchdogTimes(
            sessionStartedAt: now - 30,
            lastSpeechAt: now
        )
        state.debugEvaluateTranscriptionStallWatchdog()

        #expect(state.statusText == recoveryStatus)
        #expect(state.lastTranscriptionFeedback == recoveryFeedback)
        #expect(feedback.announcements.count == announcementCount)
        #expect(state.isASRFailoverActive == false)
        await state.stopListening()
        state.cleanup()
    }

    @Test("Fallback accessibility distinguishes unavailable from unready preferred input")
    func fallbackAccessibilityReasonIsAccurate() {
        let unavailable = ActiveInputDevice(
            id: 1,
            uid: "default",
            name: "Mac Microphone",
            selectionRole: .systemDefaultFallback,
            fallbackReason: .preferredUnavailable
        )
        let unready = ActiveInputDevice(
            id: 1,
            uid: "default",
            name: "Mac Microphone",
            selectionRole: .systemDefaultFallback,
            fallbackReason: .preferredNotReady
        )

        #expect(AppState.inputAccessibilityAnnouncement(for: unavailable) == "未找到首选输入，已改用系统默认输入 Mac Microphone")
        #expect(AppState.inputAccessibilityAnnouncement(for: unready) == "首选输入未就绪，已改用系统默认输入 Mac Microphone")
    }

    @Test("Enabling recording cue surfaces unavailable resources")
    func recordingCueAvailabilityWarning() {
        resetDefaults()
        let cuePlayer = MockCuePlayer()
        cuePlayer.isAvailable = false
        cuePlayer.unavailableReason = "提示音不可用：missing recording-stop.caf in app bundle"
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: cuePlayer,
            recordingIndicator: MockRecordingIndicator()
        )

        state.isRecordingCueEnabled = true

        #expect(state.statusText == "提示音不可用：missing recording-stop.caf in app bundle")
        state.cleanup()
    }

    @Test("Recording cue menu wording is explicit when resources are available")
    func recordingCueMenuConfigurationAvailable() {
        let configuration = AppState.recordingCueMenuConfiguration(
            isAvailable: true,
            isEnabledPreference: true
        )

        #expect(configuration.title == "连续监听开始/停止提示音")
        #expect(configuration.isEnabled == true)
        #expect(configuration.state == .on)
    }

    @Test("Recording cue menu disables itself when resources are unavailable")
    func recordingCueMenuConfigurationUnavailable() {
        let configuration = AppState.recordingCueMenuConfiguration(
            isAvailable: false,
            isEnabledPreference: true
        )

        #expect(configuration.title == "连续监听开始/停止提示音（不可用）")
        #expect(configuration.isEnabled == false)
        #expect(configuration.state == .off)
    }

    @Test("Silence segments never auto-send")
    func silenceSegmentNeverAutoSends() {
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .silenceSegment,
                isAutoSendAfterStopEnabled: true,
                insertionOutcome: .insertedWithoutStreaming
            ) == false
        )
    }

    @Test("Manual stop final segment auto-sends after non-stream insertion when enabled")
    func manualStopNonStreamingAutoSend() {
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .manualStopFinalSegment,
                isAutoSendAfterStopEnabled: true,
                insertionOutcome: .insertedWithoutStreaming
            ) == true
        )
    }

    @Test("Manual stop final segment auto-sends only after successful full AI stream")
    func manualStopSuccessfulStreamAutoSend() {
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .manualStopFinalSegment,
                isAutoSendAfterStopEnabled: true,
                insertionOutcome: .insertedAfterSuccessfulStreaming
            ) == true
        )
    }

    @Test("Manual stop final segment sends after raw ASR fallback but not partial output")
    func manualStopFallbackAndPartialStreamBehavior() {
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .manualStopFinalSegment,
                isAutoSendAfterStopEnabled: true,
                insertionOutcome: .insertedAfterFailedStreaming
            ) == true
        )
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .manualStopFinalSegment,
                isAutoSendAfterStopEnabled: true,
                insertionOutcome: .partialStreamingOutput
            ) == false
        )
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .manualStopFinalSegment,
                isAutoSendAfterStopEnabled: true,
                insertionOutcome: .noInsertion
            ) == false
        )
    }

    @Test("Final stop statuses stay explicit through transcribe and send phases")
    func finalStopStatuses() {
        #expect(
            AppState.processingStatusText(
                phase: .transcribing,
                source: .manualStopFinalSegment,
                isRecording: false,
                isAutoSendAfterStopEnabled: true
            ) == "正在识别最后一段…"
        )
        #expect(
            AppState.processingStatusText(
                phase: .streamingAI,
                source: .manualStopFinalSegment,
                isRecording: false,
                isAutoSendAfterStopEnabled: true
            ) == "AI 润色输出中…（最后一段完成后发送）"
        )
        #expect(
            AppState.processingStatusText(
                phase: .finalizingInsertion,
                source: .manualStopFinalSegment,
                isRecording: false,
                isAutoSendAfterStopEnabled: true
            ) == "正在完成最后一段并发送…"
        )
    }

    @Test("Indicator mode logic switches from recording to processing to hidden")
    func indicatorDisplayModeLogic() {
        #expect(
            AppState.indicatorDisplayMode(
                isRecording: true,
                isProcessingAfterStop: false
            ) == .recording
        )
        #expect(
            AppState.indicatorDisplayMode(
                isRecording: false,
                isProcessingAfterStop: true
            ) == .processing
        )
        #expect(
            AppState.indicatorDisplayMode(
                isRecording: false,
                isProcessingAfterStop: false
            ) == .hidden
        )
    }

    @Test("Stop transition decides processing indicator immediately after engine stop")
    func stopListeningTransitionLogic() {
        #expect(
            AppState.stopListeningTransition(
                hasRemainingAudio: true,
                hasPendingCurrentSessionSend: false
            ) == StopListeningTransition(
                shouldShowProcessingIndicator: true,
                immediateStatusText: "已停止听写，正在识别最后一段…"
            )
        )
        #expect(
            AppState.stopListeningTransition(
                hasRemainingAudio: false,
                hasPendingCurrentSessionSend: true
            ) == StopListeningTransition(
                shouldShowProcessingIndicator: true,
                immediateStatusText: "已停止听写"
            )
        )
        #expect(
            AppState.stopListeningTransition(
                hasRemainingAudio: false,
                hasPendingCurrentSessionSend: false
            ) == StopListeningTransition(
                shouldShowProcessingIndicator: false,
                immediateStatusText: "已停止听写"
            )
        )
    }

    @Test("Final stop completion status distinguishes sent vs no-send outcomes")
    func finalStopCompletionStatuses() {
        #expect(
            AppState.completionStatusText(
                source: .manualStopFinalSegment,
                insertionOutcome: .insertedAfterFailedStreaming,
                textCount: 12,
                didAutoSend: true,
                isRecording: false,
                isAutoSendAfterStopEnabled: true,
                didFallBackToRawTranscription: true,
                sessionMode: .forceEnabled
            ) == "已插入原文并发送（12 字）"
        )
        #expect(
            AppState.completionStatusText(
                source: .manualStopFinalSegment,
                insertionOutcome: .noInsertion,
                textCount: 0,
                didAutoSend: false,
                isRecording: false,
                isAutoSendAfterStopEnabled: true,
                didFallBackToRawTranscription: false
            ) == "没有可发送的内容"
        )
        #expect(
            AppState.completionStatusText(
                source: .manualStopFinalSegment,
                insertionOutcome: .partialStreamingOutput,
                textCount: 7,
                didAutoSend: false,
                isRecording: false,
                isAutoSendAfterStopEnabled: true,
                didFallBackToRawTranscription: false
            ) == "最后一段插入了部分（7 字，未发送）"
        )
    }

    @Test("Follow-global completion copy uses effective polished mode")
    func followGlobalCompletionStatusUsesEffectiveMode() {
        #expect(
            AppState.completionStatusText(
                source: .silenceSegment,
                insertionOutcome: .insertedWithoutStreaming,
                textCount: 24,
                didAutoSend: false,
                isRecording: false,
                isAutoSendAfterStopEnabled: false,
                didFallBackToRawTranscription: false,
                sessionMode: .forceEnabled
            ) == "已插入润色文本（24 字）"
        )
    }

    @Test("Manual stop final segment does not auto-send when preference is disabled")
    func manualStopNoAutoSendWhenDisabled() {
        #expect(
            AppState.shouldAutoSendAfterInsertion(
                source: .manualStopFinalSegment,
                isAutoSendAfterStopEnabled: false,
                insertionOutcome: .insertedWithoutStreaming
            ) == false
        )
    }

    @Test("Recording completion status preserves will-send hint while still listening")
    func completionStatusKeepsWillSendHintWhileRecording() {
        #expect(
            AppState.completionStatusText(
                source: .silenceSegment,
                insertionOutcome: .insertedWithoutStreaming,
                textCount: 8,
                didAutoSend: false,
                isRecording: true,
                isAutoSendAfterStopEnabled: true,
                didFallBackToRawTranscription: false,
                sessionMode: .forceDisabled
            ) == "听写中…（原文转写，结束后发送）"
        )
    }

    @Test("Stop without final segment keeps stop outcome visible")
    func stopWithoutFinalSegmentKeepsOutcomeVisible() {
        #expect(
            AppState.shouldResetStatusToReadyAfterStop(
                didProcessFinalSegment: false,
                didShowStopOutcome: true,
                isProcessing: false
            ) == false
        )
        #expect(
            AppState.shouldResetStatusToReadyAfterStop(
                didProcessFinalSegment: false,
                didShowStopOutcome: false,
                isProcessing: false
            ) == true
        )
    }

    // MARK: - Disfluency filter (去除语气词和口吃)

    private final class PolishInputProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func record(_ text: String) { lock.withLock { stored.append(text) } }
        var inputs: [String] { lock.withLock { stored } }
    }

    private func historyIDs() -> Set<UUID> {
        Set(TranscriptionHistory.shared.items.map(\.id))
    }

    private func removeHistory(notIn before: Set<UUID>) {
        TranscriptionHistory.shared.items
            .filter { !before.contains($0.id) }
            .forEach { TranscriptionHistory.shared.remove(id: $0.id) }
    }

    @Test("Disfluency filter defaults ON, persists, and is locked while recording")
    func disfluencyPreferenceDefaultsPersistsAndLocks() async {
        resetDefaults()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator()
        )
        #expect(UserDefaults.standard.object(forKey: DefaultsKeys.removeDisfluencies) == nil)
        #expect(state.removeDisfluenciesEnabled)

        state.removeDisfluenciesEnabled = false
        #expect(state.removeDisfluenciesEnabled == false)
        #expect(UserDefaults.standard.object(forKey: DefaultsKeys.removeDisfluencies) as? Bool == false)
        state.removeDisfluenciesEnabled = true
        #expect(state.removeDisfluenciesEnabled)

        await state.startListening(mode: .forceDisabled)
        #expect(state.isSessionConfigurationLocked)
        state.removeDisfluenciesEnabled = false   // ignored while the session configuration is locked
        #expect(state.removeDisfluenciesEnabled)

        await state.stopListening()
        state.cleanup()
        resetDefaults()
    }

    @Test("Standard raw mode inserts the filtered text everywhere and does not mark it polished")
    func disfluencyStandardInsertsCleanText() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { _, _, _ in "呃呃，一些设设计" },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
        }
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)

        let added = TranscriptionHistory.shared.items.filter { !before.contains($0.id) }
        #expect(actions.insertions == ["一些设计"])
        #expect(state.sessionInsertedText == "一些设计")
        #expect(state.lastTranscription == "一些设计")
        #expect(added.map(\.text) == ["一些设计"])
        #expect(added.first?.isPolished == false)
        #expect(state.debugLedgerSnapshot.success == 1)
        #expect(state.debugLedgerSnapshot.successfulCharacters == 4)
        await state.stopListening()
    }

    @Test("Disfluency filter OFF inserts the raw ASR text byte for byte")
    func disfluencyOffIsBaseline() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { _, _, _ in "呃呃，一些设设计" },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
            resetDefaults()
        }
        state.removeDisfluenciesEnabled = false
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)

        #expect(actions.insertions == ["呃呃，一些设设计"])
        #expect(state.debugLedgerSnapshot.successfulCharacters == "呃呃，一些设设计".count)
        await state.stopListening()
    }

    @Test("The session snapshot does not drift when the preference changes mid-session")
    func disfluencySessionSnapshotDoesNotDrift() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { _, _, _ in "呃，设设计" },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
            resetDefaults()
        }
        await state.startListening(mode: .forceDisabled)
        // Bypass the setter's lock (simulates an external write during the session).
        UserDefaults.standard.set(false, forKey: DefaultsKeys.removeDisfluencies)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        #expect(actions.insertions == ["设计"])

        await state.stopListening()
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([2]), source: .silenceSegment)
        #expect(actions.insertions == ["设计", "呃，设设计"])
        await state.stopListening()
    }

    @Test("A filler-only segment is silent: empty ledger entry, link health refreshed, no warning, no T4")
    func disfluencyFillerOnlySegmentIsSilent() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let feedback = MockAudioFeedbackPresenter()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: feedback,
            audioTranscriber: { _, _, _ in "呃。" },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
        }
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)

        let snapshot = state.debugLedgerSnapshot
        #expect(actions.insertions.isEmpty)
        #expect(snapshot.empty == 1)
        #expect(snapshot.success == 0)
        #expect(snapshot.recentSuccessAt > 0)
        #expect(state.sessionInsertedText.isEmpty)
        #expect(TranscriptionHistory.shared.items.filter { !before.contains($0.id) }.isEmpty)
        #expect(!feedback.announcements.contains("没识别到内容"))
        #expect(!state.statusText.contains("没识别到内容"))

        // T4: speech heard just now + a link-health refresh from the filtered segment → no stall.
        let now = ProcessInfo.processInfo.systemUptime
        state.debugSetRecordingWatchdogTimes(sessionStartedAt: now - 30, lastSpeechAt: now)
        state.debugEvaluateTranscriptionStallWatchdog()
        #expect(state.isASRFailoverActive == false)
        #expect(!feedback.announcements.contains { $0.contains("转写连不上") })
        await state.stopListening()
    }

    @Test("Control: a plain ASR-empty segment still warns (baseline unchanged)")
    func disfluencyASREmptyStillWarns() async {
        resetDefaults()
        let feedback = MockAudioFeedbackPresenter()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: feedback,
            audioTranscriber: { _, _, _ in "" },
            insertionActions: InsertionActionProbe().actions
        )
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        #expect(feedback.announcements.contains("没识别到内容"))
        #expect(state.debugLedgerSnapshot.empty == 1)
        #expect(state.debugLedgerSnapshot.recentSuccessAt == 0)
        await state.stopListening()
        state.cleanup()
    }

    @Test("A filler-only final segment still triggers the session auto-send")
    func disfluencyFillerOnlyFinalSegmentStillAutoSends() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { data, _, _ in data.first == 1 ? "呃，一些设设计" : "嗯。" },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
            resetDefaults()
        }
        state.isAutoSendAfterStopEnabled = true
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        await state.transcribeAndInsert(Data([2]), source: .manualStopFinalSegment)

        #expect(actions.insertions == ["一些设计"])
        #expect(actions.returnCount == 1)
        #expect(state.debugLedgerSnapshot.empty == 1)
        await state.stopListening()
    }

    @Test("AI polish receives the filtered text and is skipped for a filler-only segment")
    func disfluencyPolishInputIsClean() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let polishInputs = PolishInputProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            llmConfiguredProvider: { true },
            audioTranscriber: { data, _, _ in data.first == 1 ? "呃呃，一些设设计" : "呃" },
            polishStreamer: { text, _, _ in
                // No tokens → the pipeline falls back to inserting its (filtered) input.
                polishInputs.record(text)
            },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
        }
        await state.startListening(mode: .forceEnabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        await state.transcribeAndInsert(Data([2]), source: .silenceSegment)

        let added = TranscriptionHistory.shared.items.filter { !before.contains($0.id) }
        #expect(polishInputs.inputs == ["一些设计"])
        #expect(actions.insertions == ["一些设计"])
        #expect(added.map(\.text) == ["一些设计"])
        #expect(added.first?.isPolished == false)
        await state.stopListening()
    }

    @Test("Retry re-insert uses the filtered text; a filler-only retry is accounted empty")
    func disfluencyRetryPathFilters() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { data, _, _ in data.first == 1 ? "呃" : "呃呃，一些设设计" },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
        }
        await state.startListening(mode: .forceDisabled)

        state.debugEnqueueRetryForTesting(Data([1]))
        state.debugPumpRetryQueueForTesting()
        await waitUntil { state.debugLedgerSnapshot.empty == 1 && !state.debugRetryPumpIsOccupied }
        #expect(actions.insertions.isEmpty)
        #expect(state.debugLedgerSnapshot.recentSuccessAt > 0)

        state.debugEnqueueRetryForTesting(Data([2]))
        state.debugPumpRetryQueueForTesting()
        await waitUntil { state.debugLedgerSnapshot.success == 1 && !state.debugRetryPumpIsOccupied }
        #expect(actions.insertions == ["一些设计"])
        #expect(state.debugLedgerSnapshot.successfulCharacters == 4)
        #expect(state.sessionInsertedText == "一些设计")
        await state.stopListening()
    }

    @Test("A filler-only segment re-arms the T4 stall latch; a plain ASR-empty segment does not (baseline)")
    func disfluencyFillerOnlySegmentRearmsStallLatch() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: MockAudioFeedbackPresenter(),
            audioTranscriber: { data, _, _ in data.first == 1 ? "呃。" : "" },
            insertionActions: actions.actions
        )
        defer { state.cleanup() }
        await state.startListening(mode: .forceDisabled)
        state.debugMarkTranscriptionStallNoticed()   // as if the 「转写连不上」 HUD had been shown

        await state.transcribeAndInsert(Data([2]), source: .silenceSegment)   // plain ASR empty
        #expect(state.debugDidNoticeTranscriptionStall)

        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)   // only fillers → link healthy
        #expect(state.debugDidNoticeTranscriptionStall == false)
        #expect(actions.insertions.isEmpty)
        await state.stopListening()
    }

    @Test("A filler-only retry also re-arms the T4 stall latch")
    func disfluencyFillerOnlyRetryRearmsStallLatch() async {
        resetDefaults()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: MockAudioFeedbackPresenter(),
            audioTranscriber: { _, _, _ in "嗯，" },
            insertionActions: InsertionActionProbe().actions
        )
        defer { state.cleanup() }
        await state.startListening(mode: .forceDisabled)
        state.debugMarkTranscriptionStallNoticed()
        state.debugEnqueueRetryForTesting(Data([1]))
        state.debugPumpRetryQueueForTesting()
        await waitUntil { state.debugLedgerSnapshot.empty == 1 && !state.debugRetryPumpIsOccupied }
        #expect(state.debugDidNoticeTranscriptionStall == false)
        await state.stopListening()
    }

    @Test("Hallucination is judged on the raw text before the filter: no insertion, no link-health refresh")
    func disfluencyHallucinationJudgedBeforeFilter() async {
        resetDefaults()
        let actions = InsertionActionProbe()
        let raw = "呃 " + Array(repeating: "thank", count: 12).joined(separator: " ")
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioFeedbackPresenter: MockAudioFeedbackPresenter(),
            audioTranscriber: { _, _, _ in raw },
            insertionActions: actions.actions
        )
        defer { state.cleanup() }
        #expect(AppState.looksLikeHallucination(raw))
        await state.startListening(mode: .forceDisabled)
        state.debugMarkTranscriptionStallNoticed()
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        #expect(actions.insertions.isEmpty)
        #expect(state.debugLedgerSnapshot.empty == 1)
        #expect(state.debugLedgerSnapshot.recentSuccessAt == 0)
        #expect(state.debugDidNoticeTranscriptionStall)   // baseline branch: latch untouched
        await state.stopListening()
    }

    @Test("Hotword library entries stay protected when hotword biasing is off; an empty library protects nothing")
    func disfluencyProtectedTermsIgnoreBiasSwitch() async {
        resetDefaults()
        let defaults = UserDefaults.standard
        let savedValues = [HotwordStore.rawTextKey, HotwordStore.enabledKey, HotwordStore.seededKey]
            .map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (key, value) in savedValues {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let actions = InsertionActionProbe()
        let contexts = PolishInputProbe()
        let before = historyIDs()
        let state = AppState(
            audioRecorder: MockAudioRecorder(),
            cuePlayer: MockCuePlayer(),
            recordingIndicator: MockRecordingIndicator(),
            audioTranscriber: { _, _, context in
                contexts.record(context ?? "<nil>")
                return "璐璐说，一些设设计"
            },
            insertionActions: actions.actions
        )
        defer {
            removeHistory(notIn: before)
            state.cleanup()
        }

        defaults.set("璐璐\nClaude Code", forKey: HotwordStore.rawTextKey)
        HotwordStore.setEnabled(false)
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([1]), source: .silenceSegment)
        await state.stopListening()
        #expect(actions.insertions == ["璐璐说，一些设计"])
        #expect(contexts.inputs == ["<nil>"])   // the bias switch still governs the ASR request

        defaults.set("", forKey: HotwordStore.rawTextKey)
        await state.startListening(mode: .forceDisabled)
        await state.transcribeAndInsert(Data([2]), source: .silenceSegment)
        await state.stopListening()
        #expect(actions.insertions == ["璐璐说，一些设计", "璐说，一些设计"])
    }
}
