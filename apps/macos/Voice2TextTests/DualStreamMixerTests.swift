import XCTest
@testable import Voice2Text

/// Tests for the time-aligned dual-stream mixer. The mixer is pure Swift (no AVFoundation /
/// ScreenCaptureKit / permission dependency), so these run headless with no entitlements.
final class DualStreamMixerTests: XCTestCase {

    private let sr = 16000.0

    // MARK: - Helpers

    /// Generate a mono sine wave with given starting sample offset (for continuous phase).
    private func sine(freq: Double, count: Int, startSample: Int = 0, amp: Float = 0.5) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(startSample + i) / sr
            out[i] = amp * Float(sin(2.0 * .pi * freq * t))
        }
        return out
    }

    /// Goertzel single-frequency band energy (normalized by length).
    private func bandEnergy(_ x: [Float], freq: Double) -> Double {
        guard !x.isEmpty else { return 0 }
        let n = x.count
        let k = (Double(n) * freq / sr)
        let w = 2.0 * .pi * k / Double(n)
        let cosw = cos(w)
        let coeff = 2.0 * cosw
        var s0 = 0.0, s1 = 0.0, s2 = 0.0
        for sample in x {
            s0 = Double(sample) + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }
        let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        return power / Double(n)
    }

    private func concat(_ blocks: [DualStreamMixer.MixedBlock]) -> [Float] {
        blocks.flatMap { $0.samples }
    }

    // MARK: - Test 1: dual-tone aligned mixing (core)

    func testDualToneAlignedMixing() {
        let mixer = DualStreamMixer()
        let seconds = 3.0
        let micOffset = 0.05 // mic starts 0.05s later

        // system: 440Hz blocks of 1024 samples; mic: 880Hz blocks of 1600 samples, +0.05s.
        let sysBlockSize = 1024
        let micBlockSize = 1600
        let totalSys = Int(seconds * sr)
        let totalMic = Int((seconds - micOffset) * sr)

        var sysPos = 0
        var micPos = 0
        // Interleave appends (system block, then mic block) to exercise out-of-order arrival.
        while sysPos < totalSys || micPos < totalMic {
            if sysPos < totalSys {
                let n = min(sysBlockSize, totalSys - sysPos)
                let block = sine(freq: 440, count: n, startSample: sysPos, amp: 0.4)
                let startTime = Double(sysPos) / sr
                mixer.append(.system, samples: block, startTime: startTime)
                sysPos += n
            }
            if micPos < totalMic {
                let n = min(micBlockSize, totalMic - micPos)
                let block = sine(freq: 880, count: n, startSample: micPos, amp: 0.4)
                let startTime = micOffset + Double(micPos) / sr
                mixer.append(.mic, samples: block, startTime: startTime)
                micPos += n
            }
        }

        let out = concat(mixer.flush(drain: true))

        // (1) Both tones present, the absent 660Hz tone is weak.
        let e440 = bandEnergy(out, freq: 440)
        let e880 = bandEnergy(out, freq: 880)
        let e660 = bandEnergy(out, freq: 660)
        XCTAssertGreaterThan(e440, e660 * 10, "440Hz (system) should be strongly present")
        XCTAssertGreaterThan(e880, e660 * 10, "880Hz (mic) should be strongly present")

        // (2) No duration doubling: output ≈ coverage span (3s), within one emit block.
        let expected = Int(seconds * sr)
        XCTAssertEqual(Double(out.count), Double(expected), accuracy: 2560,
                       "output length must match coverage, not double it")

        // (3) Alignment: in the first 0.05s only 440Hz is present (mic hasn't started).
        let preCount = Int(micOffset * sr)
        let preSegment = Array(out.prefix(preCount))
        let pre440 = bandEnergy(preSegment, freq: 440)
        let pre880 = bandEnergy(preSegment, freq: 880)
        XCTAssertGreaterThan(pre440, pre880 * 10,
                             "before mic onset, only 440Hz should be present")

        // After mic onset both tones present.
        let postSegment = Array(out[(preCount + 800)..<min(out.count, preCount + 8000)])
        XCTAssertGreaterThan(bandEnergy(postSegment, freq: 880), bandEnergy(postSegment, freq: 660) * 10,
                             "after mic onset, 880Hz should appear")
    }

    // MARK: - Test 2: single-source passthrough

    func testSingleSourcePassthrough() {
        let mixer = DualStreamMixer()
        let total = Int(2.0 * sr)
        var pos = 0
        while pos < total {
            let n = min(1024, total - pos)
            mixer.append(.mic, samples: sine(freq: 880, count: n, startSample: pos),
                         startTime: Double(pos) / sr)
            pos += n
        }
        let out = concat(mixer.flush(drain: true))
        XCTAssertEqual(out.count, total, "single-source passthrough must preserve sample count")
        XCTAssertGreaterThan(bandEnergy(out, freq: 880), bandEnergy(out, freq: 440) * 10)
    }

    // MARK: - Test 3: missing-data zero-fill / lagging stream

    func testZeroFillForLaggingStream() {
        let mixer = DualStreamMixer()
        let twoSec = Int(2.0 * sr)
        let oneSec = Int(1.0 * sr)

        // system filled 0..2s
        var pos = 0
        while pos < twoSec {
            let n = min(1024, twoSec - pos)
            mixer.append(.system, samples: sine(freq: 440, count: n, startSample: pos),
                         startTime: Double(pos) / sr)
            pos += n
        }
        // mic filled only 0..1s
        pos = 0
        while pos < oneSec {
            let n = min(1024, oneSec - pos)
            mixer.append(.mic, samples: sine(freq: 880, count: n, startSample: pos),
                         startTime: Double(pos) / sr)
            pos += n
        }

        let out = concat(mixer.flush(drain: true))
        // total length follows system (2s), mic gap zero-filled (no dropped system data)
        XCTAssertEqual(Double(out.count), Double(twoSec), accuracy: 2560)

        // 0..1s: both tones; 1..2s: only system.
        let seg01 = Array(out.prefix(oneSec))
        let seg12 = Array(out[oneSec..<min(out.count, twoSec)])
        XCTAssertGreaterThan(bandEnergy(seg01, freq: 880), bandEnergy(seg01, freq: 660) * 10,
                             "first second should contain mic tone")
        XCTAssertGreaterThan(bandEnergy(seg12, freq: 440), bandEnergy(seg12, freq: 880) * 5,
                             "second second should be system-dominant (mic zero-filled)")
    }

    func testLaggingStreamReleasedWithoutDrain() {
        // system far ahead of mic; flush(drain:false) must still release system beyond window.
        var cfg = DualStreamMixer.Config()
        cfg.latencyWindow = 0.3
        let mixer = DualStreamMixer(config: cfg)

        // mic only 0..0.1s
        mixer.append(.mic, samples: sine(freq: 880, count: Int(0.1 * sr)), startTime: 0)
        // system 0..2s
        let twoSec = Int(2.0 * sr)
        var pos = 0
        while pos < twoSec {
            let n = min(2048, twoSec - pos)
            mixer.append(.system, samples: sine(freq: 440, count: n, startSample: pos),
                         startTime: Double(pos) / sr)
            pos += n
        }
        let released = concat(mixer.flush(drain: false))
        // hi=2s, lo≈0.1s, window=0.3s → release up to hi-window = 1.7s → > 0.
        XCTAssertGreaterThan(released.count, Int(1.0 * sr),
                             "lagging mic must not block system release")
    }

    // MARK: - Test 4: gain / soft clip

    func testSoftClipEngages() {
        var cfg = DualStreamMixer.Config()
        cfg.enableSoftClip = true
        let mixer = DualStreamMixer(config: cfg)

        let n = Int(0.5 * sr)
        // both 0.8 amplitude, same phase → raw sum 1.6, soft clip should keep peak ≤ 1.
        let s = sine(freq: 200, count: n, amp: 0.8)
        mixer.append(.system, samples: s, startTime: 0)
        mixer.append(.mic, samples: s, startTime: 0)
        let out = concat(mixer.flush(drain: true))
        let peak = out.map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 1.0, "soft clip must not exceed 1.0")
        XCTAssertGreaterThan(peak, 0.9, "soft clip should reach near full scale")
    }

    func testHardClipWhenSoftClipDisabled() {
        var cfg = DualStreamMixer.Config()
        cfg.enableSoftClip = false
        let mixer = DualStreamMixer(config: cfg)
        let n = Int(0.2 * sr)
        let s = sine(freq: 200, count: n, amp: 0.8)
        mixer.append(.system, samples: s, startTime: 0)
        mixer.append(.mic, samples: s, startTime: 0)
        let out = concat(mixer.flush(drain: true))
        let peak = out.map { abs($0) }.max() ?? 0
        XCTAssertEqual(peak, 1.0, accuracy: 0.0001, "hard clip should saturate exactly at 1.0")
    }

    // MARK: - Test 6: B1 — all-`.nan` mic-only path (macOS 14 separate-mic fallback)

    /// macOS 14 separate mic capture has no CMSampleBuffer PTS → every block arrives with
    /// `pts: .nan`. The mixer must still emit (gated on `started`, not `baseTime`) and
    /// preserve the full duration. Under the pre-fix `guard baseTime != nil` this produced
    /// ZERO output once `.nan` no longer forced `baseTime = 0`.
    func testNaNOnlyMicOnlyProducesOutput() {
        let mixer = DualStreamMixer()
        let total = Int(2.0 * sr)
        var pos = 0
        while pos < total {
            let n = min(4096, total - pos)
            mixer.append(.mic, samples: sine(freq: 880, count: n, startSample: pos, amp: 0.4),
                         startTime: .nan)
            pos += n
        }
        let out = concat(mixer.flush(drain: true))
        XCTAssertFalse(out.isEmpty, "all-.nan mic-only must produce output (macOS 14 path)")
        XCTAssertEqual(out.count, total, "duration preserved for .nan tail-append")
        XCTAssertGreaterThan(bandEnergy(out, freq: 880), bandEnergy(out, freq: 440) * 10,
                             "mic tone present and in order")
    }

    // MARK: - Test 7: B1 — large CMClock host-time PTS must not explode the global index

    /// Real PTS come from CMClock host time: large values (thousands–tens of thousands of
    /// seconds since boot). `baseTime` must anchor to the first valid PTS so the global sample
    /// index stays relative (small). The pre-fix code could anchor `baseTime = 0` (from a
    /// `.nan` first buffer) and then map a real ~50000s PTS to ~8e8 samples → ~3 GB zero-fill.
    func testLargeHostTimePTSBounded() {
        let mixer = DualStreamMixer()
        let basePTS = 50000.0
        let micOffset = 0.05
        let seconds = 2.0
        let totalSys = Int(seconds * sr)
        let totalMic = Int((seconds - micOffset) * sr)
        var sysPos = 0, micPos = 0
        while sysPos < totalSys || micPos < totalMic {
            if sysPos < totalSys {
                let n = min(1024, totalSys - sysPos)
                mixer.append(.system, samples: sine(freq: 440, count: n, startSample: sysPos, amp: 0.4),
                             startTime: basePTS + Double(sysPos) / sr)
                sysPos += n
            }
            if micPos < totalMic {
                let n = min(1600, totalMic - micPos)
                mixer.append(.mic, samples: sine(freq: 880, count: n, startSample: micPos, amp: 0.4),
                             startTime: basePTS + micOffset + Double(micPos) / sr)
                micPos += n
            }
        }
        let out = concat(mixer.flush(drain: true))
        // Bounded to the stream span (~2s), NOT basePTS*sr (~8e8 samples).
        XCTAssertLessThan(out.count, Int(seconds * sr) + 2560,
                          "output must be bounded to stream duration under large PTS (no OOM)")
        XCTAssertGreaterThan(out.count, Int(seconds * sr) - 2560, "output not truncated")
        XCTAssertGreaterThan(bandEnergy(out, freq: 440), bandEnergy(out, freq: 660) * 10)
        XCTAssertGreaterThan(bandEnergy(out, freq: 880), bandEnergy(out, freq: 660) * 10)
        let pre = Array(out.prefix(Int(micOffset * sr)))
        XCTAssertGreaterThan(bandEnergy(pre, freq: 440), bandEnergy(pre, freq: 880) * 10,
                             "cross-stream offset preserved under large PTS")
    }

    // MARK: - Test 8: B1 — system at large PTS, then `.nan` mic fallback tail-append

    func testLargePTSSystemThenNaNMicTail() {
        let mixer = DualStreamMixer()
        let basePTS = 50000.0
        let oneSec = Int(1.0 * sr)
        var pos = 0
        while pos < oneSec {
            let n = min(1024, oneSec - pos)
            mixer.append(.system, samples: sine(freq: 440, count: n, startSample: pos, amp: 0.4),
                         startTime: basePTS + Double(pos) / sr)
            pos += n
        }
        pos = 0
        while pos < oneSec {
            let n = min(4096, oneSec - pos)
            mixer.append(.mic, samples: sine(freq: 880, count: n, startSample: pos, amp: 0.4),
                         startTime: .nan)
            pos += n
        }
        let out = concat(mixer.flush(drain: true))
        XCTAssertLessThan(out.count, oneSec * 2 + 2560,
                          "mixed output bounded — large baseTime must not blow up .nan mic tail")
        XCTAssertGreaterThan(bandEnergy(out, freq: 440), bandEnergy(out, freq: 660) * 10)
        XCTAssertGreaterThan(bandEnergy(out, freq: 880), bandEnergy(out, freq: 660) * 10)
    }

    // MARK: - Test 5: no duplication / ordering (ramp)

    func testRampNoDuplicationOrdering() {
        let mixer = DualStreamMixer()
        let total = 8000
        // single source ramp fed in odd-sized blocks. Keep amplitude inside the soft-clip
        // linear region (|x| < 0.7 knee) so passthrough is sample-exact.
        var ramp = [Float](repeating: 0, count: total)
        for i in 0..<total { ramp[i] = Float(i) / Float(total) * 0.6 }

        var pos = 0
        let blockSizes = [333, 1000, 777, 2048, 999]
        var bi = 0
        while pos < total {
            let n = min(blockSizes[bi % blockSizes.count], total - pos)
            mixer.append(.system, samples: Array(ramp[pos..<pos+n]), startTime: Double(pos) / sr)
            pos += n
            bi += 1
        }
        let out = concat(mixer.flush(drain: true))
        XCTAssertEqual(out.count, total, "every sample emitted exactly once")
        for i in 0..<total {
            XCTAssertEqual(out[i], ramp[i], accuracy: 1e-5, "sample \(i) must match input ramp in order")
        }
    }
}
