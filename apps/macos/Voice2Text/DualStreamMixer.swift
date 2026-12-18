import Foundation

/// Time-aligned dual-stream (system audio + microphone) mixer.
///
/// Input: two streams of 16 kHz / mono `Float` blocks, each carrying a second-level PTS
/// on a common monotonic timeline. Block sizes / arrival cadence may differ and the two
/// streams may be time-offset.
///
/// Output: per-sample, time-aligned summed blocks, emitted in order, each sample exactly
/// once, no duplication. Missing data is zero-filled; tail is flushed via `flush(drain:)`.
///
/// Thread-safety: NOT thread-safe by design. The caller must serialize all `append` /
/// `flush` access (in Voice2Text this is `MeetingRecorder.fileWriteQueue`). Keeping the
/// core in plain `Float` arrays means it has no AVFoundation dependency and can run headless.
final class DualStreamMixer {

    enum Source { case system, mic }

    struct Config {
        var sampleRate: Double = 16000
        var systemGain: Float = 1.0
        var micGain: Float = 1.0
        /// Allowed lag window (seconds). If one stream lags the other by more than this,
        /// the missing samples are treated as zero-filled silence and force-emitted so a
        /// single stalled stream never blocks output.
        var latencyWindow: TimeInterval = 0.30
        /// Emit block size (samples). 160 ms @ 16k = 2560 → steady file-write cadence.
        var emitBlock: Int = 2560
        var enableSoftClip: Bool = true
    }

    struct MixedBlock {
        /// Absolute time of the first sample of this block (= baseTime + globalIdx / sr).
        let startTime: TimeInterval
        /// Mixed samples, already gain-applied + soft-clipped.
        let samples: [Float]
        /// RMS computed only over real (non zero-filled) system samples.
        let systemRMS: Float
        /// RMS computed only over real (non zero-filled) mic samples.
        let micRMS: Float
    }

    private let cfg: Config

    // Per-source accumulators. Index 0 always corresponds to `nextEmitIndex` (a global
    // sample index). `*Filled[i]` marks whether that index carries real data (vs zero-fill),
    // used to keep per-source RMS honest.
    private var systemBuf: [Float] = []
    private var systemFilled: [Bool] = []
    private var micBuf: [Float] = []
    private var micFilled: [Bool] = []

    /// Time-base anchor. Set ONLY from the first VALID (non-`.nan`) PTS seen on *either*
    /// stream. CMClock host-time PTS are large (thousands of seconds since boot); anchoring
    /// to the first valid PTS keeps the global sample index relative (small) instead of
    /// exploding to ~2e9 (which would zero-fill ~8 GB and OOM). Decoupled from `started`.
    private var baseTime: TimeInterval?
    /// Emit gate. Set true on the FIRST `append` regardless of PTS validity. Lets the
    /// macOS-14 mic-only path (all-`.nan`) emit even though `baseTime` is never anchored.
    private var started = false
    private var nextEmitIndex = 0
    private var systemEndIndex = 0   // absolute global index, exclusive upper bound of system data
    private var micEndIndex = 0
    private var sawSystem = false
    private var sawMic = false

    init(config: Config = Config()) { self.cfg = config }

    /// Reset to a clean state (reused on start / after pause-drain).
    func reset() {
        systemBuf.removeAll(keepingCapacity: true)
        systemFilled.removeAll(keepingCapacity: true)
        micBuf.removeAll(keepingCapacity: true)
        micFilled.removeAll(keepingCapacity: true)
        baseTime = nil
        started = false
        nextEmitIndex = 0
        systemEndIndex = 0
        micEndIndex = 0
        sawSystem = false
        sawMic = false
    }

    // MARK: - Append

    /// Append a block of samples for one source. NOT thread-safe (caller-serialized).
    func append(_ source: Source, samples: [Float], startTime: TimeInterval) {
        guard !samples.isEmpty else { return }
        started = true
        let hasPTS = !startTime.isNaN
        // Anchor the time base ONLY from a valid PTS. A `.nan` first buffer must NOT set
        // baseTime=0 — otherwise a later real CMClock PTS (e.g. 50000s) would map to a
        // gigantic global index and allocate gigabytes of zero-fill (B1).
        if baseTime == nil && hasPTS { baseTime = startTime }

        var startIdx: Int
        if !hasPTS || baseTime == nil {
            // No usable PTS (or time base not yet anchored) → tail-append for this source.
            // This is the single-source / macOS-14 mic-only passthrough path.
            startIdx = max(nextEmitIndex, source == .system ? systemEndIndex : micEndIndex)
        } else {
            startIdx = Int(((startTime - baseTime!) * cfg.sampleRate).rounded()) // nearest sample
            // PTS earlier than already-emitted region → arrived too late; clamp to tail.
            if startIdx < nextEmitIndex {
                startIdx = max(nextEmitIndex, source == .system ? systemEndIndex : micEndIndex)
            }
        }

        switch source {
        case .system:
            sawSystem = true
            writeInto(&systemBuf, &systemFilled, endIndex: &systemEndIndex,
                      startIdx: startIdx, samples: samples)
        case .mic:
            sawMic = true
            writeInto(&micBuf, &micFilled, endIndex: &micEndIndex,
                      startIdx: startIdx, samples: samples)
        }
    }

    private func writeInto(_ buf: inout [Float], _ filled: inout [Bool],
                           endIndex: inout Int, startIdx: Int, samples: [Float]) {
        let localStart = startIdx - nextEmitIndex
        let neededLen = localStart + samples.count
        if neededLen > buf.count {
            buf.append(contentsOf: repeatElement(0, count: neededLen - buf.count))
            filled.append(contentsOf: repeatElement(false, count: neededLen - filled.count))
        }
        for i in 0..<samples.count {
            let p = localStart + i
            guard p >= 0 else { continue } // landed in already-emitted region → drop
            buf[p] += samples[i]           // same index written twice → accumulate (rare, safe)
            filled[p] = true
        }
        endIndex = max(endIndex, startIdx + samples.count)
    }

    // MARK: - Flush

    /// Pull all blocks that are now safe to emit. `drain == true` emits everything remaining
    /// (end-of-stream).
    func flush(drain: Bool = false) -> [MixedBlock] {
        // Gate on `started`, NOT `baseTime`: the macOS-14 mic-only path never anchors
        // baseTime (all PTS are `.nan`) yet must still emit. `startTime` of each block
        // falls back to `baseTime ?? 0` in makeBlock.
        guard started else { return [] }
        let available = emittableEndIndex(drain: drain)
        var out: [MixedBlock] = []
        while true {
            let localEnd = available - nextEmitIndex
            let take = drain ? localEnd : (localEnd >= cfg.emitBlock ? cfg.emitBlock : 0)
            guard take > 0 else { break }
            out.append(makeBlock(localCount: take))
            dropFront(take)
            if drain && (available - nextEmitIndex) <= 0 { break }
        }
        return out
    }

    private func emittableEndIndex(drain: Bool) -> Int {
        if drain { return max(systemEndIndex, micEndIndex) }
        // Single source: passthrough up to that source's end.
        if sawSystem && !sawMic { return systemEndIndex }
        if sawMic && !sawSystem { return micEndIndex }
        // Dual source: default to both-ready minimum; if one lags beyond the window,
        // release up to hi - window so the laggard's gap is zero-filled.
        let lo = min(systemEndIndex, micEndIndex)
        let hi = max(systemEndIndex, micEndIndex)
        let window = Int(cfg.latencyWindow * cfg.sampleRate)
        if hi - lo > window {
            return hi - window
        }
        return lo
    }

    private func makeBlock(localCount: Int) -> MixedBlock {
        let n = localCount
        var samples = [Float](repeating: 0, count: n)
        var sysSumSq: Float = 0
        var sysCount = 0
        var micSumSq: Float = 0
        var micCount = 0

        for i in 0..<n {
            let sysSample = i < systemBuf.count ? systemBuf[i] : 0
            let micSample = i < micBuf.count ? micBuf[i] : 0
            if i < systemFilled.count, systemFilled[i] {
                sysSumSq += sysSample * sysSample
                sysCount += 1
            }
            if i < micFilled.count, micFilled[i] {
                micSumSq += micSample * micSample
                micCount += 1
            }
            let mixed = sysSample * cfg.systemGain + micSample * cfg.micGain
            samples[i] = softClip(mixed)
        }

        let sysRMS = sysCount > 0 ? (sysSumSq / Float(sysCount)).squareRoot() : 0
        let micRMS = micCount > 0 ? (micSumSq / Float(micCount)).squareRoot() : 0
        let startTime = (baseTime ?? 0) + Double(nextEmitIndex) / cfg.sampleRate
        return MixedBlock(startTime: startTime, samples: samples, systemRMS: sysRMS, micRMS: micRMS)
    }

    private func dropFront(_ n: Int) {
        systemBuf.removeFirst(min(n, systemBuf.count))
        systemFilled.removeFirst(min(n, systemFilled.count))
        micBuf.removeFirst(min(n, micBuf.count))
        micFilled.removeFirst(min(n, micFilled.count))
        nextEmitIndex += n
        // `removeFirst` keeps the historical capacity high-water mark. Over a long meeting a
        // transient backlog (a briefly-stalled stream) could leave the accumulators holding a
        // large unused capacity. Shrink back when capacity dwarfs the live count so steady-state
        // memory does not ratchet up across a 1-hour session. (Steady state ≈ latencyWindow.)
        shrinkIfSparse(&systemBuf)
        shrinkIfSparse(&systemFilled)
        shrinkIfSparse(&micBuf)
        shrinkIfSparse(&micFilled)
    }

    @inline(__always)
    private func shrinkIfSparse<T>(_ buf: inout [T]) {
        if buf.capacity > 8192, buf.capacity > buf.count * 4 {
            buf = Array(buf) // fresh allocation sized to count → releases excess capacity
        }
    }

    @inline(__always)
    private func softClip(_ x: Float) -> Float {
        if !cfg.enableSoftClip { return max(-1, min(1, x)) }
        let knee: Float = 0.7
        if x > knee { return knee + (1 - knee) * tanh((x - knee) / (1 - knee)) }
        if x < -knee { return -knee + (1 - knee) * tanh((x + knee) / (1 - knee)) }
        return x
    }
}
