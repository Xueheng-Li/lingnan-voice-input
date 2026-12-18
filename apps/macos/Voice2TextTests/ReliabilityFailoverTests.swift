import Foundation
import Testing
@testable import Voice2Text

// Round 4 (T1–T5): pure-function + ledger state-machine coverage for the transcription success ledger,
// failed-segment retry staleness/backoff, endpoint failover decision, and the "有声音却无转写" supervisor.

@Suite("R4 Transcription Ledger State Machine")
struct TranscriptionLedgerStateTests {

    @Test("Legal transitions are accepted, illegal rejected")
    func transitions() {
        #expect(LedgerSegmentState.canTransition(from: .captured, to: .sent))
        #expect(LedgerSegmentState.canTransition(from: .sent, to: .success(chars: 5)))
        #expect(LedgerSegmentState.canTransition(from: .sent, to: .failed(reason: "x", retryable: true)))
        #expect(LedgerSegmentState.canTransition(from: .sent, to: .empty))
        // retryable failure can re-enter flight; non-retryable cannot.
        #expect(LedgerSegmentState.canTransition(from: .failed(reason: "x", retryable: true), to: .sent))
        #expect(!LedgerSegmentState.canTransition(from: .failed(reason: "x", retryable: false), to: .sent))
        // failure / sent → discarded allowed; success → sent illegal.
        #expect(LedgerSegmentState.canTransition(from: .failed(reason: "x", retryable: true), to: .discarded))
        #expect(LedgerSegmentState.canTransition(from: .sent, to: .discarded))
        #expect(!LedgerSegmentState.canTransition(from: .success(chars: 3), to: .sent))
        #expect(!LedgerSegmentState.canTransition(from: .captured, to: .success(chars: 1)))
    }

    @MainActor
    @Test("Counts track a typical mixed sequence")
    func counts() {
        let l = TranscriptionLedger()
        let a = l.openSegment(route: .standard, now: 0)
        l.markSent(a, now: 0)
        l.markSuccess(a, chars: 4, now: 1)
        #expect(l.successCount == 1)
        #expect(l.recentSuccessAt == 1)
        #expect(l.inFlightCount == 0)

        let b = l.openSegment(route: .realtime, now: 2)
        l.markSent(b, now: 2)
        l.markFailed(b, reason: "net", retryable: true)
        #expect(l.retryingCount == 1)
        #expect(l.failedCount == 0)

        // retry → re-send → terminal failure
        l.markSent(b, now: 3)               // leaves retrying tally, back in flight
        #expect(l.retryingCount == 0)
        #expect(l.inFlightCount == 1)
        l.markFailed(b, reason: "net", retryable: false)
        #expect(l.failedCount == 1)
        #expect(l.inFlightCount == 0)

        let c = l.openSegment(route: .hybridCommit, now: 4)
        l.markSent(c, now: 4)
        l.markEmpty(c)
        #expect(l.emptyCount == 1)

        // success(1) + empty(1) + failed(1) + retrying(0) = 3 transcribed
        #expect(l.transcribedSegmentCount == 3)
        let snap = l.snapshot
        #expect(snap.success == 1 && snap.empty == 1 && snap.failed == 1 && snap.retrying == 0)
    }

    @MainActor
    @Test("Discarded retry is accounted but not a success/failure")
    func discarded() {
        let l = TranscriptionLedger()
        let a = l.openSegment(route: .standard, now: 0)
        l.markSent(a, now: 0)
        l.markFailed(a, reason: "x", retryable: true)
        #expect(l.retryingCount == 1)
        l.markDiscarded(a)
        #expect(l.retryingCount == 0)
        #expect(l.failedCount == 0)
        #expect(l.successCount == 0)
    }

    @MainActor
    @Test("resetSession clears everything")
    func reset() {
        let l = TranscriptionLedger()
        let a = l.openSegment(route: .standard, now: 0)
        l.markSent(a, now: 0)
        l.markSuccess(a, chars: 9, now: 1)
        l.resetSession()
        #expect(l.successCount == 0)
        #expect(l.recentSuccessAt == 0)
        #expect(l.transcribedSegmentCount == 0)
    }
}

@Suite("R4 Retry Backoff + Staleness")
struct RetryPolicyTests {

    @Test("Exponential backoff with cap")
    func backoff() {
        #expect(AppState.retryBackoffDelay(attempt: 0, base: 0.8, cap: 6) == 0.8)
        #expect(AppState.retryBackoffDelay(attempt: 1, base: 0.8, cap: 6) == 1.6)
        #expect(abs(AppState.retryBackoffDelay(attempt: 2, base: 0.8, cap: 6) - 3.2) < 1e-9)
        // attempt 3 → 6.4, capped to 6.
        #expect(AppState.retryBackoffDelay(attempt: 3, base: 0.8, cap: 6) == 6)
        #expect(AppState.retryBackoffDelay(attempt: 10, base: 0.8, cap: 6) == 6)
    }

    @Test("Stale when generation moved")
    func staleByGeneration() {
        #expect(AppState.shouldDiscardStaleRetry(
            bornGeneration: 1, createdAt: 0, now: 1,
            currentRetryGeneration: 2, staleAfter: 12) == true)
    }

    @Test("Stale when aged past window")
    func staleByAge() {
        #expect(AppState.shouldDiscardStaleRetry(
            bornGeneration: 5, createdAt: 0, now: 13,
            currentRetryGeneration: 5, staleAfter: 12) == true)
    }

    @Test("Fresh when same generation and within window")
    func fresh() {
        #expect(AppState.shouldDiscardStaleRetry(
            bornGeneration: 5, createdAt: 0, now: 5,
            currentRetryGeneration: 5, staleAfter: 12) == false)
    }
}

@Suite("R4 Endpoint Failover Decision")
struct FailoverDecisionTests {

    private func decide(
        onFallback: Bool = false,
        failures: Int = 0,
        retryable: Bool = true,
        probe: Bool? = nil,
        threshold: Int = 3
    ) -> FailoverDecision {
        ASRFailover.decideFailover(
            FailoverInputs(
                onFallback: onFallback,
                consecutiveFailures: failures,
                lastErrorRetryable: retryable,
                primaryProbeHealthy: probe
            ),
            failoverThreshold: threshold
        )
    }

    @Test("Below threshold stays")
    func belowThreshold() {
        #expect(decide(failures: 2) == .stay)
    }

    @Test("At threshold with recoverable errors fails over")
    func failsOver() {
        #expect(decide(failures: 3) == .failoverToFallback)
        #expect(decide(failures: 5) == .failoverToFallback)
    }

    @Test("Permanent (non-recoverable) errors never fail over")
    func permanentErrorStays() {
        #expect(decide(failures: 10, retryable: false) == .stay)
    }

    /// B8-G3 invariant (R5): a permanent (non-recoverable) ASR failure must NOT push up the consecutive
    /// failure counter, and therefore must never tip us over the failover threshold — no matter how many
    /// times it repeats. Pins the implicit coupling between `recordASROutcome` and `decideFailover` so a
    /// future edit can't silently let auth/format errors trigger an endpoint switch that can't help.
    @Test("Permanent errors never advance the counter nor trigger failover (B8-G3)")
    func permanentErrorNeverAdvancesCounter() {
        var failures = 0
        // 50 consecutive permanent failures.
        for _ in 0..<50 {
            failures = AppState.nextConsecutiveFailures(current: failures, success: false, retryable: false)
            #expect(failures == 0)   // never advances
            #expect(decide(failures: failures, retryable: false) == .stay)
        }
        // Contrast: a recoverable failure DOES advance and eventually fails over.
        var rec = 0
        for _ in 0..<3 { rec = AppState.nextConsecutiveFailures(current: rec, success: false, retryable: true) }
        #expect(rec == 3)
        #expect(decide(failures: rec, retryable: true) == .failoverToFallback)
        // And a success resets the counter to zero.
        #expect(AppState.nextConsecutiveFailures(current: 99, success: true, retryable: true) == 0)
    }

    @Test("On fallback, fail back ONLY when probe healthy")
    func failBackGated() {
        #expect(decide(onFallback: true, probe: nil) == .stay)
        #expect(decide(onFallback: true, probe: false) == .stay)
        #expect(decide(onFallback: true, probe: true) == .failBackToPrimary)
    }
}

@Suite("R4 Transcription Stall Supervisor")
struct StallSupervisorTests {

    @Test("No speech recently → not our job (R1 covers it)")
    func noSpeech() {
        #expect(AppState.shouldSuspectTranscriptionStall(
            now: 30, isRecording: true, heardSpeechRecently: false,
            lastSuccessAt: 0, sessionStartedAt: 0, stallWindow: 10) == false)
    }

    @Test("Not recording → no stall")
    func notRecording() {
        #expect(AppState.shouldSuspectTranscriptionStall(
            now: 30, isRecording: false, heardSpeechRecently: true,
            lastSuccessAt: 0, sessionStartedAt: 0, stallWindow: 10) == false)
    }

    @Test("Speech but no success within window → stall")
    func stallFires() {
        // session started at 5, no success, now 20 → 15s since start > 10 window.
        #expect(AppState.shouldSuspectTranscriptionStall(
            now: 20, isRecording: true, heardSpeechRecently: true,
            lastSuccessAt: 0, sessionStartedAt: 5, stallWindow: 10) == true)
    }

    @Test("Recent success suppresses stall")
    func recentSuccessNoStall() {
        #expect(AppState.shouldSuspectTranscriptionStall(
            now: 20, isRecording: true, heardSpeechRecently: true,
            lastSuccessAt: 15, sessionStartedAt: 5, stallWindow: 10) == false)
    }

    /// B1 regression: when segments keep being produced (lastSpeechSegmentAt advances each tick so the
    /// caller's `heardSpeechRecently = now - lastSpeechSegmentAt <= window` stays TRUE) but no ledger
    /// success ever lands, the stall MUST keep firing. Previously lastSpeechSegmentAt only advanced on
    /// success, so heardSpeechRecently flipped false and T4 went silent in the exact failure case.
    @Test("Segments keep producing but success absent → stall still fires (B1)")
    func ongoingSpeechNoSuccessStillStalls() {
        let window: TimeInterval = 10
        // Simulate several watchdog ticks: each tick a fresh segment was produced ~1s ago (so heard),
        // sessionStartedAt is the last success anchor (0), and time keeps advancing well past the window.
        for now in stride(from: 12.0, through: 40.0, by: 4.0) {
            let lastSpeechSegmentAt = now - 1   // a segment was just produced
            let heardSpeechRecently = (now - lastSpeechSegmentAt) <= window
            #expect(heardSpeechRecently == true)
            #expect(AppState.shouldSuspectTranscriptionStall(
                now: now, isRecording: true, heardSpeechRecently: heardSpeechRecently,
                lastSuccessAt: 0, sessionStartedAt: 0, stallWindow: window) == true)
        }
    }

    /// R1 orthogonality: NO segments produced (lastSpeechSegmentAt frozen at session start) → heard闸
    /// goes false past the window → T4 stays silent (this is R1 wrong-mic territory, not a stall).
    @Test("No segments produced → not a stall, leaves it to R1 (B1)")
    func noSegmentsIsNotStall() {
        let window: TimeInterval = 10
        let sessionStart: TimeInterval = 0
        let lastSpeechSegmentAt = sessionStart   // never advanced — nothing was ever heard
        let now: TimeInterval = 30
        let heardSpeechRecently = (now - lastSpeechSegmentAt) <= window
        #expect(heardSpeechRecently == false)
        #expect(AppState.shouldSuspectTranscriptionStall(
            now: now, isRecording: true, heardSpeechRecently: heardSpeechRecently,
            lastSuccessAt: 0, sessionStartedAt: sessionStart, stallWindow: window) == false)
    }
}

@Suite("R4 EndpointFailoverCoordinator")
struct FailoverCoordinatorTests {

    @MainActor
    @Test("Failover saves primary in memory and writes fallback to asrBaseURL")
    func failoverRoundTrip() {
        let d = UserDefaults(suiteName: "R4FC-\(UUID().uuidString)")!
        d.set("http://127.0.0.1:19527", forKey: ASRService.defaultsKey)
        let c = EndpointFailoverCoordinator(defaults: d)

        c.failoverToFallback()
        #expect(c.onFallback)
        #expect(d.string(forKey: ASRService.defaultsKey) == ASRFailover.publicFallbackBaseURL.absoluteString)
        // NOT polluting the manual previous-endpoint sentinel.
        #expect(d.string(forKey: "localASR_previousBaseURL") == nil)

        c.failBackToPrimary()
        #expect(!c.onFallback)
        #expect(d.string(forKey: ASRService.defaultsKey) == "http://127.0.0.1:19527")
    }

    @MainActor
    @Test("Fail back from no saved primary removes the override")
    func failBackToDefault() {
        let d = UserDefaults(suiteName: "R4FC-\(UUID().uuidString)")!
        d.removeObject(forKey: ASRService.defaultsKey)   // local default in effect
        let c = EndpointFailoverCoordinator(defaults: d)
        c.failoverToFallback()
        c.failBackToPrimary()
        #expect(d.string(forKey: ASRService.defaultsKey) == nil)
    }

    @MainActor
    @Test("reset restores primary if on fallback")
    func resetRestores() {
        let d = UserDefaults(suiteName: "R4FC-\(UUID().uuidString)")!
        d.set("http://127.0.0.1:19527", forKey: ASRService.defaultsKey)
        let c = EndpointFailoverCoordinator(defaults: d)
        c.failoverToFallback()
        c.reset()
        #expect(!c.onFallback)
        #expect(d.string(forKey: ASRService.defaultsKey) == "http://127.0.0.1:19527")
    }
}

@Suite("R4 ASRService isRecoverableError classification")
struct RecoverableErrorTests {

    @Test("Network errors are recoverable")
    func networkRecoverable() {
        #expect(ASRService.isRecoverableError(URLError(.timedOut)))
        #expect(ASRService.isRecoverableError(URLError(.cannotConnectToHost)))
        #expect(ASRService.isRecoverableError(URLError(.networkConnectionLost)))
    }

    @Test("5xx / 429 / 408 recoverable; 4xx auth/format not")
    func httpClassification() {
        #expect(ASRService.isRecoverableError(ASRService.ASRError.httpError(statusCode: 503)))
        #expect(ASRService.isRecoverableError(ASRService.ASRError.httpError(statusCode: 429)))
        #expect(!ASRService.isRecoverableError(ASRService.ASRError.httpError(statusCode: 401)))
        #expect(!ASRService.isRecoverableError(ASRService.ASRError.httpError(statusCode: 400)))
        #expect(!ASRService.isRecoverableError(ASRService.ASRError.missingTextField))
    }
}
