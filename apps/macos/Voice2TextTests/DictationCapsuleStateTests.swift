import Foundation
import AppKit
import Testing
@testable import Voice2Text

/// P1 胶囊：状态推导、终态选择、电平映射等纯函数（design_interaction §7 用例 44–46）。
@Suite("Dictation capsule state (pure)")
struct DictationCapsuleStateTests {
    private func inputs(_ configure: (inout DictationCapsuleInputs) -> Void) -> DictationCapsuleInputs {
        var i = DictationCapsuleInputs()
        i.now = 100
        configure(&i)
        return i
    }

    private func face(_ state: DictationCapsuleState) -> CapsuleRecordingFace? {
        if case .recording(let face) = state { return face }
        return nil
    }

    // MARK: - §1.2 映射表逐行

    @Test("Row 1: meeting recording or 「仅光标圆点」 hides the capsule, even with a terminal pending")
    func hiddenForMeetingOrDotOnly() {
        let meeting = inputs { $0.meetingActive = true; $0.isRecording = true; $0.outcome = .empty; $0.outcomeAt = 100 }
        #expect(DictationCapsuleState.derive(meeting) == .hidden)
        let dotOnly = inputs { $0.style = .dotOnly; $0.isStarting = true }
        #expect(DictationCapsuleState.derive(dotOnly) == .hidden)
        let capsuleOnly = inputs { $0.style = .capsuleOnly; $0.isStarting = true }
        #expect(DictationCapsuleState.derive(capsuleOnly) == .warming(slow: false))
    }

    @Test("Row 2: a terminal within its dwell wins; after the dwell it disappears")
    func terminalDwell() {
        let outcome = DictationSessionOutcome.done(insertedChars: 5, copied: true, sent: false)
        let fresh = inputs { $0.outcome = outcome; $0.outcomeAt = 99 }
        #expect(DictationCapsuleState.derive(fresh) == .terminal(outcome))
        let expired = inputs { $0.outcome = outcome; $0.outcomeAt = 97.9 }
        #expect(DictationCapsuleState.derive(expired) == .hidden)
        let cancelled = inputs { $0.outcome = .cancelled(keptChars: 0); $0.outcomeAt = 98.7 }
        #expect(DictationCapsuleState.derive(cancelled) == .hidden)   // 1.2 s dwell
    }

    @Test("Row 3: starting → warming; slow startup switches to the text form")
    func warming() {
        #expect(DictationCapsuleState.derive(inputs { $0.isStarting = true }) == .warming(slow: false))
        #expect(DictationCapsuleState.derive(inputs { $0.isStarting = true; $0.startupSlow = true }) == .warming(slow: true))
        // Cancelling a start shows nothing until the terminal is set.
        #expect(DictationCapsuleState.derive(inputs { $0.isCancellingStartup = true; $0.isStopInFlight = true }) == .hidden)
    }

    @Test("Rows 4–9: recording activity priority")
    func recordingActivities() {
        let base: (inout DictationCapsuleInputs) -> Void = {
            $0.isRecording = true
            $0.recordingStartedAt = 88
            $0.modeLabel = .raw
        }
        let listening = face(DictationCapsuleState.derive(inputs(base)))
        #expect(listening?.activity == .listening)
        #expect(listening?.elapsedSeconds == 12)
        #expect(listening?.shimmer == false)

        // Recovering beats a flash and processing.
        let recovering = inputs { base(&$0); $0.isRecoveringAudio = true; $0.slot = .transcribed(3); $0.slotAt = 99.5; $0.isProcessing = true }
        #expect(face(DictationCapsuleState.derive(recovering))?.activity == .recovering)

        // Flash beats polishing.
        let flash = inputs { base(&$0); $0.slot = .transcribed(18); $0.slotAt = 99; $0.isPolishing = true }
        #expect(face(DictationCapsuleState.derive(flash))?.activity == .slot(.transcribed(18)))

        // Expired flash falls back to the next matching row.
        let expiredFlash = inputs { base(&$0); $0.slot = .transcribed(18); $0.slotAt = 98; $0.isPolishing = true }
        let polishing = face(DictationCapsuleState.derive(expiredFlash))
        #expect(polishing?.activity == .polishing)
        #expect(polishing?.shimmer == true)

        let transcribing = face(DictationCapsuleState.derive(inputs { base(&$0); $0.hasInFlightSegments = true }))
        #expect(transcribing?.activity == .transcribing)
        #expect(transcribing?.shimmer == true)

        // Hybrid never shimmers while recording; provisional phase shows instead.
        let hybrid = inputs { base(&$0); $0.isHybrid = true; $0.isProcessing = true; $0.hybridProvisionalActive = true }
        #expect(face(DictationCapsuleState.derive(hybrid))?.activity == .provisional)
        let hybridIdle = inputs { base(&$0); $0.isHybrid = true; $0.hasInFlightSegments = true }
        #expect(face(DictationCapsuleState.derive(hybridIdle))?.activity == .listening)
    }

    @Test("Recording face carries mode, public-endpoint chip and hold-to-talk lock")
    func recordingFaceFields() {
        let i = inputs {
            $0.isRecording = true
            $0.modeLabel = .hybrid
            $0.onFallbackEndpoint = true
            $0.isHoldToTalkLocked = true
        }
        let f = face(DictationCapsuleState.derive(i))
        #expect(f?.mode == .hybrid)
        #expect(f?.onFallback == true)
        #expect(f?.locked == true)
        // The public chip only labels; it does not change the activity.
        #expect(f?.activity == .listening)
    }

    @Test("Row 10: after stop, processing shows finishing (transcribing / polishing)")
    func finishing() {
        #expect(DictationCapsuleState.derive(inputs { $0.isStopInFlight = true }) == .finishing(polishing: false, onFallback: false))
        #expect(DictationCapsuleState.derive(inputs { $0.isStopInFlight = true; $0.isPolishing = true; $0.onFallbackEndpoint = true })
            == .finishing(polishing: true, onFallback: true))
        #expect(DictationCapsuleState.derive(inputs { _ in }) == .hidden)
    }

    @Test("A new session's warming replaces an old terminal only once the outcome is cleared")
    func newSessionClearsTerminal() {
        // AppState clears the outcome at startListening; with it cleared, warming shows immediately.
        #expect(DictationCapsuleState.derive(inputs { $0.isStarting = true; $0.outcome = nil }) == .warming(slow: false))
    }

    // MARK: - §1.4 终态选择与文案

    @Test("Outcome selection order: cancelled → partial → done → failed → empty")
    func outcomeSelection() {
        func pick(cancelled: Bool = false, kept: Int = 0, inserted: Int = 0, copied: Bool = false,
                  sent: Bool = false, withheld: Int = 0, failed: Int = 0) -> DictationSessionOutcome {
            DictationSessionOutcome.select(cancelled: cancelled, keptChars: kept, insertedChars: inserted, copied: copied,
                                           sent: sent, withheldSegments: withheld, terminalFailedSegments: failed)
        }
        #expect(pick(cancelled: true, kept: 7, inserted: 7, withheld: 1, failed: 2) == .cancelled(keptChars: 7))
        #expect(pick(inserted: 4, withheld: 2, failed: 1) == .partial(insertedChars: 4, withheldSegments: 2, copied: false))
        #expect(pick(inserted: 4, copied: true, withheld: 2) == .partial(insertedChars: 4, withheldSegments: 2, copied: true))
        #expect(pick(inserted: 4, copied: true, failed: 1) == .done(insertedChars: 4, copied: true, sent: false))
        #expect(pick(failed: 1) == .failed(.transcriptionFailed))
        #expect(pick() == .empty)
    }

    @Test("Outcome copy and dwell")
    func outcomeCopy() {
        #expect(DictationSessionOutcome.done(insertedChars: 18, copied: true, sent: false).text == "已插入 18 字 · 全文已复制")
        #expect(DictationSessionOutcome.done(insertedChars: 18, copied: false, sent: false).text == "已插入 18 字")
        #expect(DictationSessionOutcome.done(insertedChars: 18, copied: true, sent: true).text == "已插入 18 字并发送 · 全文已复制")
        #expect(DictationSessionOutcome.partial(insertedChars: 3, withheldSegments: 2, copied: false).text == "已插入 3 字 · 2 段见右下角")
        // UI 审查 G1: the session clipboard holds the withheld segments too — say so.
        #expect(DictationSessionOutcome.partial(insertedChars: 24, withheldSegments: 2, copied: true).text
                == "已插入 24 字 · 2 段见右下角 · 全文已复制")
        #expect(DictationSessionOutcome.empty.text == "没识别到内容")
        #expect(DictationSessionOutcome.failed(.transcriptionFailed).text == "转写失败，没有插入内容")
        #expect(DictationSessionOutcome.cancelled(keptChars: 0).text == "已取消")
        #expect(DictationSessionOutcome.cancelled(keptChars: 9).text == "已取消 · 已输入的 9 字保留")
        #expect(DictationSessionOutcome.done(insertedChars: 1, copied: true, sent: false).dwell == 2.0)
        #expect(DictationSessionOutcome.partial(insertedChars: 1, withheldSegments: 1, copied: true).dwell == 2.5)
        #expect(DictationSessionOutcome.cancelled(keptChars: 0).dwell == 1.2)
        #expect(DictationSessionOutcome.failed(.transcriptionFailed).tone == .error)
        #expect(CapsuleSlotNotice.transcribed(18).text == "已转写 18 字")
        #expect(CapsuleSlotNotice.transcribed(18).dwell == 1.5)
    }

    // MARK: - 取消收尾期间（交互审查 R-2 / R-3 / R-10）

    @Test("Cancel during an in-flight stop keeps 「已取消」 past its dwell, never falls back to 「识别中…」")
    func cancelledDuringStopDoesNotFallBack() {
        let i = inputs {
            $0.isStopInFlight = true
            $0.isProcessing = true
            $0.cancelRequested = true
            $0.outcome = .cancelled(keptChars: 5)
            $0.outcomeAt = 90            // dwell (1.2 s) long expired
        }
        #expect(DictationCapsuleState.derive(i) == .terminal(.cancelled(keptChars: 5)))
        // Without the cancel flag the same inputs would read as finishing (the bug).
        var plain = i
        plain.cancelRequested = false
        #expect(DictationCapsuleState.derive(plain) == .finishing(polishing: false, onFallback: false))
        // Missing outcome while cancelling → still 「已取消」.
        var noOutcome = i
        noOutcome.outcome = nil
        #expect(DictationCapsuleState.derive(noOutcome) == .terminal(.cancelled(keptChars: 0)))
    }

    @Test("Silent (.chord) cancel hides the capsule during the stop / startup-cancel tail — no 「识别中…」 frame")
    func silentCancelHides() {
        let stop = inputs { $0.isStopInFlight = true; $0.cancelRequested = true; $0.cancelSilent = true }
        #expect(DictationCapsuleState.derive(stop) == .hidden)
        let startup = inputs {
            $0.isCancellingStartup = true; $0.isStopInFlight = true
            $0.cancelRequested = true; $0.cancelSilent = true
            $0.outcome = .cancelled(keptChars: 0); $0.outcomeAt = 100
        }
        #expect(DictationCapsuleState.derive(startup) == .hidden)
        // Once the tail completed (no longer in flight) the normal terminal dwell applies again.
        let done = inputs { $0.cancelRequested = true; $0.outcome = .cancelled(keptChars: 2); $0.outcomeAt = 99.5 }
        #expect(DictationCapsuleState.derive(done) == .terminal(.cancelled(keptChars: 2)))
        let expired = inputs { $0.cancelRequested = true; $0.outcome = .cancelled(keptChars: 2); $0.outcomeAt = 90 }
        #expect(DictationCapsuleState.derive(expired) == .hidden)
    }

    @Test("Meeting still wins over a cancelling session")
    func meetingWinsOverCancel() {
        let i = inputs { $0.meetingActive = true; $0.isStopInFlight = true; $0.cancelRequested = true }
        #expect(DictationCapsuleState.derive(i) == .hidden)
    }

    // MARK: - 其他纯函数

    @Test("Level meter: dB mapping edges and asymmetric smoothing")
    func levelMeter() {
        #expect(CapsuleLevelMeter.normalized(rms: 0) == 0)
        #expect(CapsuleLevelMeter.normalized(rms: 0.0017) == 0)          // ≈ −55 dBFS
        #expect(CapsuleLevelMeter.normalized(rms: 0.178) > 0.99)         // ≈ −15 dBFS
        #expect(CapsuleLevelMeter.normalized(rms: 1) == 1)
        let mid = CapsuleLevelMeter.normalized(rms: 0.0316)              // −30 dBFS
        #expect(abs(mid - 0.625) < 0.01)
        let rise = CapsuleLevelMeter.smoothed(previous: 0, target: 1, dt: 1.0 / 30)
        let fall = 1 - CapsuleLevelMeter.smoothed(previous: 1, target: 0, dt: 1.0 / 30)
        #expect(rise > fall)                                              // fast attack, slow release
        #expect(CapsuleLevelMeter.smoothed(previous: 0.4, target: 1, dt: 0) == 0.4)
        #expect(CapsuleLevelMeter.barHeight(level: 0, index: 4, wobble: 1) == CapsuleLevelMeter.minBarHeight)
        #expect(CapsuleLevelMeter.barHeight(level: 1, index: 4, wobble: 1) == CapsuleLevelMeter.maxBarHeight)
    }

    @Test("Elapsed text: m:ss and h:mm:ss")
    func elapsedText() {
        #expect(DictationCapsuleState.elapsedText(0) == "0:00")
        #expect(DictationCapsuleState.elapsedText(72) == "1:12")
        #expect(DictationCapsuleState.elapsedText(3725) == "1:02:05")
    }

    @Test("Mode label follows the session snapshot")
    func modeLabel() {
        #expect(CapsuleModeLabel.resolve(sessionTranscriptionMode: .hybrid, resolvedPolishMode: .forceDisabled, globalAIPolishActive: true) == .hybrid)
        #expect(CapsuleModeLabel.resolve(sessionTranscriptionMode: .realtime, resolvedPolishMode: .forceDisabled, globalAIPolishActive: true) == .realtime)
        #expect(CapsuleModeLabel.resolve(sessionTranscriptionMode: .standard, resolvedPolishMode: .forceEnabled, globalAIPolishActive: false) == .ai)
        #expect(CapsuleModeLabel.resolve(sessionTranscriptionMode: .standard, resolvedPolishMode: .forceDisabled, globalAIPolishActive: true) == .raw)
        #expect(CapsuleModeLabel.resolve(sessionTranscriptionMode: .standard, resolvedPolishMode: .followGlobalPreference, globalAIPolishActive: true) == .ai)
        #expect(CapsuleModeLabel.resolve(sessionTranscriptionMode: .standard, resolvedPolishMode: .followGlobalPreference, globalAIPolishActive: false) == .raw)
        #expect(CapsuleModeLabel.ai.title == "AI")
        #expect(CapsuleModeLabel.raw.title == "原文")
    }

    @Test("「录音指示」 persistence: missing or invalid → both")
    func indicatorStyleLoad() {
        let suite = "Voice2TextTests.indicatorStyle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DictationIndicatorStyle.load(defaults) == .both)
        defaults.set("bogus", forKey: DictationIndicatorStyle.defaultsKey)
        #expect(DictationIndicatorStyle.load(defaults) == .both)
        defaults.set("capsuleOnly", forKey: DictationIndicatorStyle.defaultsKey)
        #expect(DictationIndicatorStyle.load(defaults) == .capsuleOnly)
        #expect(DictationIndicatorStyle.capsuleOnly.showsCapsule && !DictationIndicatorStyle.capsuleOnly.showsCaretDot)
        #expect(!DictationIndicatorStyle.dotOnly.showsCapsule && DictationIndicatorStyle.dotOnly.showsCaretDot)
        #expect(DictationIndicatorStyle.both.showsCapsule && DictationIndicatorStyle.both.showsCaretDot)
        #expect(DefaultsKeys.dictationIndicatorStyle == "dictationIndicatorStyle")
    }

    @Test("HUD above the capsule: centred 8 pt above, clamped into the visible frame")
    func hudOriginAboveCapsule() {
        let visible = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let capsule = NSRect(x: 450, y: 14, width: 100, height: 32)
        let origin = CaretHUDWindow.originAboveCapsule(capsule: capsule, width: 200, height: 44, visibleFrame: visible)
        #expect(origin == NSPoint(x: 400, y: 54))
        let nearEdge = NSRect(x: 0, y: 14, width: 64, height: 32)
        let clamped = CaretHUDWindow.originAboveCapsule(capsule: nearEdge, width: 300, height: 44, visibleFrame: visible)
        #expect(clamped.x == 8)
    }
}
