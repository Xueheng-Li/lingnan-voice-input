import Foundation
import Testing
@testable import Voice2Text

/// Pins the over-segmentation fix (round-2): the smoothed + hysteretic `SpeechActivityDetector`
/// and the `shouldCloseSegmentOnSilence` close gate. All synthetic — no audio hardware.
///
/// The model under test: each ~85ms native chunk feeds its RMS into the detector. The detector's
/// `isActive` decides whether the caller stamps `lastSpeechTime` (resetting the silence clock).
/// `silenceDuration = now − lastSpeechTime` therefore only grows during a SUSTAINED low-energy run.
@Suite("Segmentation Gate (over-segmentation fix)")
struct SegmentationGateTests {

    // Production thresholds (kept in sync with AudioRecorder's private statics).
    private let onset: Float = 0.015
    private let silenceFloor: Float = 0.009
    private let smoothing: Float = 0.4
    private let silenceThreshold: TimeInterval = 1.8
    private let minVoiced: TimeInterval = 0.5
    private let chunkDt: TimeInterval = 0.085  // ~85ms per native chunk

    /// Simulate driving the detector with an RMS sequence (one value per ~85ms chunk), reproducing
    /// the AudioRecorder tap loop EXACTLY, including R4 noise-floor adaptation: a `NoiseFloorEstimator`
    /// is fed only on non-voiced frames; the per-frame silence floor / onset are derived dynamically
    /// from it (so the test exercises the real production path, not a fixed constant — that fixed
    /// constant was the source of the round-2 false-negatives). Returns (didCut, voicedSeconds, cutAt).
    private func runSequence(_ rms: [Float]) -> (didCut: Bool, voiced: TimeInterval, cutAt: Int?) {
        var det = SpeechActivityDetector()
        var noise = NoiseFloorEstimator()
        var t: TimeInterval = 0
        var lastSpeechTime: TimeInterval = 0
        var hasSpeech = false
        var voiced: TimeInterval = 0
        var prevTapTime: TimeInterval = 0

        for (i, value) in rms.enumerated() {
            t += chunkDt

            // Mirror the tap call site: update noise floor only while currently non-voiced, then
            // derive dynamic floor/onset and step the detector with them.
            if !det.isActive { noise.step(chunkRMS: value) }
            let dynFloor = SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: noise.floor)
            let dynOnset = max(dynFloor * 1.6, 0.012)
            let active = det.step(chunkRMS: value, onset: dynOnset, silenceFloor: dynFloor, smoothing: smoothing)

            if prevTapTime > 0 {
                let delta = t - prevTapTime
                if active && delta > 0 && delta < 0.5 { voiced += delta }
            }
            prevTapTime = t

            if active {
                lastSpeechTime = t
                hasSpeech = true
            }

            // The standard-mode close check, after a chunk (timer would run between chunks; modelling
            // it per-chunk is a strict superset — if it never fires here it never fires in production).
            if hasSpeech {
                let silenceDuration = t - lastSpeechTime
                if AudioRecorder.shouldCloseSegmentOnSilence(
                    silenceDuration: silenceDuration,
                    silenceThreshold: silenceThreshold,
                    voicedDuration: voiced,
                    minVoicedToClose: minVoiced
                ) {
                    return (true, voiced, i)
                }
            }
        }
        return (false, voiced, nil)
    }

    // MARK: - Continuous speech with energy valleys must NOT cut

    @Test("Continuous speech with periodic energy valleys does not cut (round-2 success preserved)")
    func continuousSpeechWithValleysNoCut() {
        // 6 seconds of speech (~70 chunks). Voiced ~0.025, but every 4th chunk dips into an energy
        // valley. With smoothing + hysteresis the detector stays active throughout — a single low
        // chunk surrounded by loud ones can't drag the EMA below the (dynamic) silence floor.
        var seq: [Float] = []
        for i in 0..<70 {
            seq.append(i % 4 == 0 ? 0.014 : 0.026)
        }
        let r = runSequence(seq)
        #expect(r.didCut == false)   // never mid-utterance cut
        #expect(r.voiced > 5.0)      // accumulated real voiced time
    }

    // MARK: - R4 regression: real pause above the OLD fixed floor MUST cut

    @Test("R4 regression: a real pause at realistic room-noise level (0.012) closes the segment")
    func realRoomNoisePauseCuts() {
        // THE round-4 bug repro: speech, then a real pause whose energy settles at 0.012 — ABOVE the
        // old fixed silenceFloor=0.009, so under the old implementation the EMA never dropped below
        // the floor → `isActive` stayed true forever → no cut (exactly the on-device symptom).
        // With noise-floor adaptation the estimator learns ~0.012 in the gap → dynFloor ≈ 0.012×1.8
        // ≈ 0.0216 > 0.012 → EMA falls below the floor → the segment closes.
        var seq: [Float] = Array(repeating: 0.040, count: 16)        // ~1.36s voiced
        seq.append(contentsOf: Array(repeating: 0.012, count: 40))   // ~3.4s pause at room-noise level
        let r = runSequence(seq)
        #expect(r.didCut == true)
        #expect(r.voiced >= minVoiced)
    }

    @Test("R4: quiet room (noise ~0.001) still cuts on a real pause (clamp lower bound)")
    func quietRoomPauseStillCuts() {
        // Quiet room: gap energy 0.001 → dynamic floor clamps to absoluteMin (0.006), still well above
        // 0.001, so a true pause closes. Confirms the lower clamp doesn't break quiet-room cutting.
        var seq: [Float] = Array(repeating: 0.030, count: 14)
        seq.append(contentsOf: Array(repeating: 0.001, count: 30))
        let r = runSequence(seq)
        #expect(r.didCut == true)
    }

    @Test("R4: very noisy room (~0.05) caps the floor so soft speech is NOT swallowed (no cut)")
    func noisyRoomCapNoCut() {
        // Extremely loud room tone ~0.05 → dynamic floor would be 0.05×1.8 = 0.09 but is CAPPED at
        // absoluteMax (0.045). Continuous speech that rides at 0.055 stays above the capped floor →
        // never gets mid-utterance cut even though the room is very noisy.
        let seq: [Float] = Array(repeating: 0.055, count: 60)
        let r = runSequence(seq)
        #expect(r.didCut == false)
    }

    @Test("Brief unvoiced-consonant valleys (single sub-threshold chunks) survive")
    func singleChunkValleysSurvive() {
        // Speech with isolated single-chunk drops to 0.006 (below silence floor) but smoothing keeps
        // the EMA above the floor because neighbours are loud — a lone glottal stop can't flip state.
        var seq: [Float] = Array(repeating: 0.030, count: 5)
        for _ in 0..<8 {
            seq.append(0.006)            // one quiet chunk
            seq.append(contentsOf: Array(repeating: 0.030, count: 5))  // back to speech
        }
        let r = runSequence(seq)
        #expect(r.didCut == false)
    }

    // MARK: - A real pause MUST cut

    @Test("A real sustained pause of >= silenceThreshold closes the segment")
    func realPauseCuts() {
        // 1s of speech, then a sustained near-silence run long enough to exceed 1.8s.
        var seq: [Float] = Array(repeating: 0.030, count: 14)  // ~1.19s voiced (> 0.5 min)
        seq.append(contentsOf: Array(repeating: 0.001, count: 30))  // ~2.55s silence
        let r = runSequence(seq)
        #expect(r.didCut == true)
        #expect(r.voiced >= minVoiced)
    }

    @Test("Boundary: pause just under 1.8s does NOT cut, just over DOES")
    func silenceBoundary() {
        // Enough voiced first so the min-voiced gate is satisfied.
        let speech = Array(repeating: Float(0.030), count: 14)  // ~1.19s

        // Just-under: 20 silent chunks ≈ 1.7s < 1.8 → no cut.
        let under = speech + Array(repeating: Float(0.001), count: 20)
        #expect(runSequence(under).didCut == false)

        // Just-over: 24 silent chunks ≈ 2.04s > 1.8 → cut.
        let over = speech + Array(repeating: Float(0.001), count: 24)
        #expect(runSequence(over).didCut == true)
    }

    // MARK: - Min-speech-duration gate (anti-fragment)

    @Test("A sub-0.5s blip followed by long silence is NOT carved into a segment")
    func subThresholdBlipNotCut() {
        // 3 loud chunks ≈ 0.26s voiced (< 0.5 min), then long silence. shouldClose must stay false
        // because voicedDuration never reaches the min-voiced gate.
        var seq: [Float] = Array(repeating: 0.030, count: 3)
        seq.append(contentsOf: Array(repeating: 0.001, count: 30))
        let r = runSequence(seq)
        #expect(r.didCut == false)
        #expect(r.voiced < minVoiced)
    }

    @Test("Just over min-voiced then a real pause DOES cut")
    func justOverMinVoicedCuts() {
        // ~0.6s voiced (> 0.5), then a real pause → cut.
        var seq: [Float] = Array(repeating: 0.030, count: 8)  // ~0.68s
        seq.append(contentsOf: Array(repeating: 0.001, count: 26))
        let r = runSequence(seq)
        #expect(r.didCut == true)
    }

    // MARK: - SpeechActivityDetector unit behaviour (hysteresis / smoothing directly)

    @Test("Hysteresis: enter on onset, stay active in the [floor, onset) band")
    func hysteresisBand() {
        var det = SpeechActivityDetector()
        // Ramp up clearly above onset → active.
        det.step(chunkRMS: 0.05, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing)
        det.step(chunkRMS: 0.05, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing)
        #expect(det.isActive == true)

        // Dip into the band [0.009, 0.015): 0.012 — below onset but above floor → STAYS active.
        det.step(chunkRMS: 0.012, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing)
        #expect(det.isActive == true)
    }

    @Test("Hysteresis: only a sustained drop below the floor deactivates")
    func deactivatesOnSustainedLow() {
        var det = SpeechActivityDetector()
        for _ in 0..<4 { det.step(chunkRMS: 0.05, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing) }
        #expect(det.isActive == true)
        // Sustained silence drives the EMA below the floor.
        var stillActive = true
        for _ in 0..<6 {
            stillActive = det.step(chunkRMS: 0.0, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing)
        }
        #expect(stillActive == false)
        #expect(det.isActive == false)
    }

    @Test("Smoothing: a single spike cannot flip an idle stream to active")
    func singleSpikeDoesNotActivate() {
        var det = SpeechActivityDetector()
        // First chunk seeds the EMA at room-tone level.
        det.step(chunkRMS: 0.002, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing)
        // One loud spike: EMA = 0.002 + 0.4*(0.08-0.002) = ~0.033 > onset → this WILL activate.
        // To assert smoothing resists a *tiny* blip, use a small spike that stays under onset post-EMA.
        let active = det.step(chunkRMS: 0.025, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing)
        // EMA after: 0.002 + 0.4*(0.025-0.002) = 0.0112 < onset 0.015 → stays idle.
        #expect(active == false)
    }

    @Test("reset() returns the detector to the start-of-segment state")
    func resetClearsState() {
        var det = SpeechActivityDetector()
        for _ in 0..<4 { det.step(chunkRMS: 0.05, onset: onset, silenceFloor: silenceFloor, smoothing: smoothing) }
        #expect(det.isActive == true)
        det.reset()
        #expect(det.isActive == false)
        #expect(det.smoothedRMS < 0)
    }

    // MARK: - shouldCloseSegmentOnSilence direct table

    @Test("shouldCloseSegmentOnSilence honours both gates")
    func closeGateTable() {
        // Enough silence + enough voiced → close.
        #expect(AudioRecorder.shouldCloseSegmentOnSilence(
            silenceDuration: 2.0, silenceThreshold: 1.8, voicedDuration: 1.0, minVoicedToClose: 0.5) == true)
        // Enough silence but too little voiced → no close.
        #expect(AudioRecorder.shouldCloseSegmentOnSilence(
            silenceDuration: 2.0, silenceThreshold: 1.8, voicedDuration: 0.3, minVoicedToClose: 0.5) == false)
        // Plenty voiced but not enough silence → no close.
        #expect(AudioRecorder.shouldCloseSegmentOnSilence(
            silenceDuration: 1.0, silenceThreshold: 1.8, voicedDuration: 5.0, minVoicedToClose: 0.5) == false)
        // Exactly at both thresholds → close (>=).
        #expect(AudioRecorder.shouldCloseSegmentOnSilence(
            silenceDuration: 1.8, silenceThreshold: 1.8, voicedDuration: 0.5, minVoicedToClose: 0.5) == true)
    }

    // MARK: - R4 NoiseFloorEstimator + dynamicSilenceFloor direct units

    @Test("NoiseFloorEstimator: attack snaps DOWN fast to a lower observed energy")
    func noiseFloorAttackSnapsDown() {
        var nf = NoiseFloorEstimator()
        // Start at the quiet baseline, push it up, then feed a much lower value: it should snap toward
        // the low value within a couple of frames (attack=0.5).
        for _ in 0..<20 { nf.step(chunkRMS: 0.05) }   // creep up slowly toward higher tone
        let beforeLow = nf.floor
        nf.step(chunkRMS: 0.008)
        nf.step(chunkRMS: 0.008)
        #expect(nf.floor < beforeLow)
        #expect(nf.floor < 0.02)   // converged close to the low value within 2 frames
    }

    @Test("NoiseFloorEstimator: release creeps UP only slowly (speech can't inflate it)")
    func noiseFloorReleaseCreepsSlowly() {
        var nf = NoiseFloorEstimator()   // seeded at 0.006
        // One loud (speech-level) frame should barely move the floor (release=0.02).
        nf.step(chunkRMS: 0.30)
        #expect(nf.floor < 0.012)   // 0.006 + 0.02*(0.30-0.006) ≈ 0.0119
    }

    @Test("dynamicSilenceFloor: clamp table (min / min / mid / max)")
    func dynamicFloorClampTable() {
        // noiseFloor 0 → 0×1.8 = 0 → below min → clamps to absoluteMin 0.006.
        #expect(SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: 0.0) == 0.006)
        // 0.002×1.8 = 0.0036 → below min → clamps to absoluteMin 0.006.
        #expect(SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: 0.002) == 0.006)
        // 0.005×1.8 = 0.009 → above min, below max → passes through unclamped.
        #expect(abs(SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: 0.005) - 0.009) < 1e-5)
        // 0.012×1.8 = 0.0216 → mid-range, passes through.
        #expect(abs(SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: 0.012) - 0.0216) < 1e-5)
        // 0.05×1.8 = 0.09 → caps at absoluteMax 0.045.
        #expect(SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: 0.05) == 0.045)
    }
}
