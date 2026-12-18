import Foundation
import Testing
@testable import Voice2Text

@Suite("Recording Reliability Pure-Function Tests")
struct RecordingReliabilityTests {

    // MARK: - AudioRecorder.shouldRestartEngine

    private func shouldRestart(
        now: TimeInterval,
        sessionStart: TimeInterval = 0,
        lastCb: TimeInterval = 0,
        callbacks: Int,
        lastRestart: TimeInterval = 0,
        restartCount: Int = 0,
        stall: TimeInterval = 1.8,
        warmup: TimeInterval = 1.0,
        base: TimeInterval = 1.5,
        maxBackoff: TimeInterval = 8.0
    ) -> Bool {
        AudioRecorder.shouldRestartEngine(
            now: now,
            sessionStartTime: sessionStart,
            lastBufferCallbackTime: lastCb,
            totalBufferCallbacks: callbacks,
            lastEngineRestartTime: lastRestart,
            engineRestartCount: restartCount,
            stallThreshold: stall,
            warmupGrace: warmup,
            baseBackoff: base,
            maxBackoff: maxBackoff
        )
    }

    @Test("Warmup grace suppresses any restart very early in the session")
    func warmupGraceSuppresses() {
        // 0 buffers but only 0.8s in (< warmup 1.0) → no restart.
        #expect(shouldRestart(now: 0.8, callbacks: 0) == false)
    }

    @Test("Head-start 0-buffer triggers after the stall threshold")
    func headStartZeroBuffer() {
        // 0 buffers, 2.0s in (> stall 1.8, first attempt) → restart.
        #expect(shouldRestart(now: 2.0, callbacks: 0) == true)
        // Still within stall window → no restart yet.
        #expect(shouldRestart(now: 1.5, callbacks: 0) == false)
    }

    @Test("Mid-session stall triggers when buffers stop flowing")
    func midSessionStall() {
        // Buffers were flowing; last one at t=5, now t=7 → 2s gap > 1.8 → restart.
        #expect(shouldRestart(now: 7.0, sessionStart: 0, lastCb: 5.0, callbacks: 100) == true)
        // Only 1s gap → healthy, no restart.
        #expect(shouldRestart(now: 6.0, sessionStart: 0, lastCb: 5.0, callbacks: 100) == false)
    }

    @Test("Healthy stream (recent buffer) never restarts")
    func healthyStreamNoRestart() {
        #expect(shouldRestart(now: 10.0, sessionStart: 0, lastCb: 9.9, callbacks: 500) == false)
    }

    @Test("Exponential backoff gates repeated restarts")
    func backoffGate() {
        // Stalled (gap = 2s), but a restart happened 0.5s ago and count is 1 → backoff = 1.5s,
        // 0.5 < 1.5 → suppressed.
        #expect(shouldRestart(
            now: 10.0, lastCb: 8.0, callbacks: 50, lastRestart: 9.5, restartCount: 1
        ) == false)
        // Same stall but the last restart was 2s ago → 2.0 >= 1.5 backoff → allowed.
        #expect(shouldRestart(
            now: 10.0, lastCb: 8.0, callbacks: 50, lastRestart: 8.0, restartCount: 1
        ) == true)
    }

    @Test("Backoff is capped at maxBackoff")
    func backoffCap() {
        // High restart count would compute a huge backoff, but it's capped at 8s.
        // last restart 9s ago, count 10 → backoff capped at 8 → 9 >= 8 → allowed.
        #expect(shouldRestart(
            now: 100.0, lastCb: 90.0, callbacks: 50, lastRestart: 91.0, restartCount: 10
        ) == true)
        // last restart only 7s ago, count 10 → 7 < 8 → suppressed.
        #expect(shouldRestart(
            now: 100.0, lastCb: 90.0, callbacks: 50, lastRestart: 93.0, restartCount: 10
        ) == false)
    }

    // MARK: - AppState.shouldForceResetStopInFlight

    @Test("Stop-flight force reset only after the threshold and only when started")
    @MainActor
    func forceResetStopInFlight() {
        // Never started (startedAt == 0) → never force reset.
        #expect(AppState.shouldForceResetStopInFlight(now: 1000, startedAt: 0, threshold: 15) == false)
        // Started 10s ago, threshold 15 → not yet.
        #expect(AppState.shouldForceResetStopInFlight(now: 110, startedAt: 100, threshold: 15) == false)
        // Started 20s ago → force reset.
        #expect(AppState.shouldForceResetStopInFlight(now: 120, startedAt: 100, threshold: 15) == true)
    }

    // MARK: - AppState.shouldWarnWrongMic

    @Test("Wrong-mic warning fires only while recording, past the silent window")
    @MainActor
    func warnWrongMic() {
        // Not recording → never warn.
        #expect(AppState.shouldWarnWrongMic(
            now: 100, sessionStartTime: 0, lastSpeechSegmentAt: 0,
            isRecording: false, warnAfterSilent: 8
        ) == false)

        // Recording, session started at t=0, no speech ever, now t=5 (< 8s) → no warn.
        #expect(AppState.shouldWarnWrongMic(
            now: 5, sessionStartTime: 0, lastSpeechSegmentAt: 0,
            isRecording: true, warnAfterSilent: 8
        ) == false)

        // Recording, no speech, now t=10 (> 8s past session start) → warn.
        #expect(AppState.shouldWarnWrongMic(
            now: 10, sessionStartTime: 0, lastSpeechSegmentAt: 0,
            isRecording: true, warnAfterSilent: 8
        ) == true)

        // Recent successful speech at t=20 resets the clock; now t=25 (only 5s) → no warn.
        #expect(AppState.shouldWarnWrongMic(
            now: 25, sessionStartTime: 0, lastSpeechSegmentAt: 20,
            isRecording: true, warnAfterSilent: 8
        ) == false)

        // Last speech long ago at t=20, now t=30 (> 8s since) → warn again.
        #expect(AppState.shouldWarnWrongMic(
            now: 30, sessionStartTime: 0, lastSpeechSegmentAt: 20,
            isRecording: true, warnAfterSilent: 8
        ) == true)
    }
}

// MARK: - Round 3: device-switch recovery HUD (reason routing + per-event dedup)

@Suite("Device-Switch Recovery HUD Spec")
struct DeviceSwitchHUDTests {

    @Test("Watchdog self-heals are silent (no HUD), regardless of dedup state or device name")
    func watchdogIsSilent() {
        #expect(AppState.deviceSwitchHUDSpec(
            reason: .watchdog, alreadyNoticedThisEvent: false, inputDeviceName: "MacBook Pro Microphone"
        ) == nil)
        #expect(AppState.deviceSwitchHUDSpec(
            reason: .watchdog, alreadyNoticedThisEvent: true, inputDeviceName: nil
        ) == nil)
    }

    @Test("Config change with a known device name yields '已切换到 <name> · 录音继续'")
    func configChangeNamedDevice() {
        let spec = AppState.deviceSwitchHUDSpec(
            reason: .configChange, alreadyNoticedThisEvent: false, inputDeviceName: "AirPods Pro"
        )
        #expect(spec == AppState.DeviceSwitchHUDSpec(text: "已切换到 AirPods Pro", subtext: "录音继续"))
    }

    @Test("Config change with no resolvable device name falls back to a generic switch line")
    func configChangeUnknownDevice() {
        let nilName = AppState.deviceSwitchHUDSpec(
            reason: .configChange, alreadyNoticedThisEvent: false, inputDeviceName: nil
        )
        #expect(nilName == AppState.DeviceSwitchHUDSpec(text: "已切换输入设备", subtext: "录音继续"))

        let emptyName = AppState.deviceSwitchHUDSpec(
            reason: .configChange, alreadyNoticedThisEvent: false, inputDeviceName: ""
        )
        #expect(emptyName == AppState.DeviceSwitchHUDSpec(text: "已切换输入设备", subtext: "录音继续"))
    }

    @Test("Dedup: a config change already noticed this event yields no second HUD (≤1/event)")
    func dedupPerEvent() {
        #expect(AppState.deviceSwitchHUDSpec(
            reason: .configChange, alreadyNoticedThisEvent: true, inputDeviceName: "AirPods Pro"
        ) == nil)
    }

    @Test("Dedup latch simulation: two configChange fires in one event → exactly one HUD")
    func dedupLatchSimulation() {
        var noticed = false
        var hudCount = 0
        // First fire of the switch event.
        if AppState.deviceSwitchHUDSpec(reason: .configChange, alreadyNoticedThisEvent: noticed, inputDeviceName: "Studio Display Mic") != nil {
            hudCount += 1
            noticed = true
        }
        // Second fire within the same event (configChange can fire repeatedly during a switch).
        if AppState.deviceSwitchHUDSpec(reason: .configChange, alreadyNoticedThisEvent: noticed, inputDeviceName: "Studio Display Mic") != nil {
            hudCount += 1
            noticed = true
        }
        #expect(hudCount == 1)

        // Re-arm (next successful transcription) → a later separate switch notifies once more.
        noticed = false
        if AppState.deviceSwitchHUDSpec(reason: .configChange, alreadyNoticedThisEvent: noticed, inputDeviceName: "Studio Display Mic") != nil {
            hudCount += 1
            noticed = true
        }
        #expect(hudCount == 2)
    }
}
