import Testing
import Foundation
@testable import Voice2TextiOS

/// R1 — parallel (bounded-concurrency, ordered-commit) window transcriber.
/// Exercises `WatchAudioIngestor.transcribeWindows` (meeting/segment seam) and
/// `transcribeWholeOrdered` (voiceMemo join seam) through the same injected
/// fake-ASR closure used by the serial tests, now with VARIABLE LATENCY so
/// windows complete out of order. Asserts the ordered-commit guarantees:
/// gap-free `index` (0..k-1), ordering by window index regardless of completion
/// order, bounded concurrency, retry-within-window, and determinism (idempotent
/// re-run — the reconciler-safety keystone). No test touches the network.
@Suite("WatchAudioIngestor — parallel ordering & safety")
struct WatchIngestParallelTests {

    private static let win = 30 * 16000

    private func ramp(_ n: Int) -> [Int16] { (0..<n).map { Int16(truncatingIfNeeded: $0) } }
    private func pcm(_ n: Int) -> PCM16WAV { PCM16WAV(sampleRate: 16000, channels: 1, samples: ramp(n)) }

    /// Projection that ignores the per-init random `TranscriptSegment.id`.
    private func proj(_ s: [TranscriptSegment]) -> [[String]] {
        s.map { [String($0.index), String($0.startTime), String($0.endTime), $0.text, $0.speaker ?? "nil"] }
    }

    /// Deterministic content signature for window `i` of a `ramp(totalSamples)` PCM.
    /// Recomputes the EXACT WAV bytes the production `makeWAV(i)` builds (same `pcm16WAV`
    /// + same 30s slicing) and hashes them — so the test can map a window's incoming WAV
    /// `Data` back to its absolute window index `i` REGARDLESS of completion order. This
    /// keeps per-window scripting deterministic across runs (the keystone for
    /// `idempotentReRunParallel`), unlike a first-seen-order assignment.
    ///
    /// Full-content FNV-1a over EVERY byte. A previous sparse sampler read only even
    /// offsets (low bytes of little-endian Int16) at positions `44 + 60000·k`; for a
    /// `ramp` PCM those low bytes are `(i·480000 + j) mod 256` and since `480000 ≡ 0
    /// (mod 256)` the window term `i` cancelled → ALL windows collided to one signature,
    /// collapsing `sigToWindow` to the last-inserted window. Hashing all bytes is
    /// collision-free for the distinct per-window content and still fast at test sizes.
    private static func signature(of data: Data) -> Int {
        var hash: UInt64 = 1469598103934665603        // FNV-1a 64-bit offset basis
        for byte in data { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return Int(bitPattern: UInt(truncatingIfNeeded: hash))
    }

    /// Precompute `signature → window index` for a `ramp(totalSamples)` recording.
    private func signatureTable(totalSamples: Int) -> [Int: Int] {
        let samples = ramp(totalSamples)
        let win = Self.win
        let n = totalSamples > 0 ? (totalSamples + win - 1) / win : 0
        var table: [Int: Int] = [:]
        for i in 0..<n {
            let lo = i * win
            let hi = min((i + 1) * win, totalSamples)
            let wav = pcm16WAV(samples: samples[lo..<hi])
            table[Self.signature(of: wav)] = i
        }
        return table
    }

    /// Per-window scripted ASR keyed by the DETERMINISTIC content signature → window index.
    /// Latency, scripted text, and a leading throw-count are all per-window. Tracks the
    /// observed max-in-flight to verify the concurrency bound.
    private actor WindowScript {
        private let texts: [String]
        private let throwAttempts: [Int]      // per-window: how many leading attempts throw
        private let latencyNs: [UInt64]       // per-window completion delay
        private let sigToWindow: [Int: Int]
        private var attemptCount: [Int: Int] = [:]   // window -> attempts seen
        private var maxInFlight = 0
        private var inFlight = 0

        init(texts: [String], sigToWindow: [Int: Int],
             throwAttempts: [Int]? = nil, latencyNs: [UInt64]? = nil) {
            self.texts = texts
            self.sigToWindow = sigToWindow
            self.throwAttempts = throwAttempts ?? Array(repeating: 0, count: texts.count)
            self.latencyNs = latencyNs ?? Array(repeating: 0, count: texts.count)
        }

        func run(sig: Int) async throws -> String {
            guard let w = sigToWindow[sig] else {
                // Unknown signature (should never happen) — fail loudly via empty result.
                return ""
            }
            inFlight += 1; maxInFlight = max(maxInFlight, inFlight)
            defer { inFlight -= 1 }
            let seen = attemptCount[w, default: 0]
            attemptCount[w] = seen + 1
            if seen < throwAttempts[w] {
                throw NSError(domain: "test", code: 1)   // still in the throwing prefix for this window
            }
            if latencyNs[w] > 0 { try? await Task.sleep(nanoseconds: latencyNs[w]) }
            return texts[w]
        }

        var observedMaxInFlight: Int { maxInFlight }
    }

    /// Build a fake-ASR closure that resolves each incoming WAV to its window via the
    /// deterministic signature table, then defers to the `WindowScript`.
    private func makeStub(_ script: WindowScript) -> @Sendable (Data) async throws -> String {
        return { data in try await script.run(sig: Self.signature(of: data)) }
    }

    /// Convenience: build script + stub for a `ramp(totalSamples)` recording.
    private func scriptedStub(totalSamples: Int, texts: [String],
                              throwAttempts: [Int]? = nil, latencyNs: [UInt64]? = nil)
        -> (WindowScript, @Sendable (Data) async throws -> String) {
        let table = signatureTable(totalSamples: totalSamples)
        let s = WindowScript(texts: texts, sigToWindow: table,
                             throwAttempts: throwAttempts, latencyNs: latencyNs)
        return (s, makeStub(s))
    }

    // MARK: 1. out-of-order completion preserves index order

    @Test("out-of-order completion → segments ordered by window index")
    func outOfOrderCompletionPreservesIndexOrder() async {
        // 4 windows (120s); window 0 slowest, window 3 fastest → completion reversed.
        let n = 16000 * 120
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["w0", "w1", "w2", "w3"],
                                     latencyNs: [40_000_000, 30_000_000, 20_000_000, 10_000_000])
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        #expect(out.map { $0.index } == [0, 1, 2, 3])
        #expect(out.map { $0.text } == ["w0", "w1", "w2", "w3"])
        #expect(out.map { $0.startTime } == [0, 30, 60, 90])
    }

    // MARK: 2. empty middle window → gap-free renumber under reorder

    @Test("empty middle window dropped; survivors gap-free [0,1,2] not [0,2,3]; times follow original")
    func outOfOrderWithEmptyMiddleRenumbersGapFree() async {
        // windows: a, "", c, d ; randomize latency so the empty resolves early.
        let n = 16000 * 120
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["a", "", "c", "d"],
                                     latencyNs: [30_000_000, 5_000_000, 20_000_000, 10_000_000])
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        #expect(out.count == 3)
        #expect(out.map { $0.index } == [0, 1, 2])          // gap-free, NOT [0,2,3]
        #expect(out.map { $0.text } == ["a", "c", "d"])
        #expect(out.map { $0.startTime } == [0, 60, 90])     // times derive from ORIGINAL window i
    }

    // MARK: 3. concurrency bounded to max (and actually parallel)

    @Test("in-flight count stays <= 4 and proves parallelism (>= 2)")
    func concurrencyBoundedToMax() async {
        // 10 windows (300s); each sleeps so overlap is observable.
        let n = 16000 * 300
        let texts = (0..<10).map { "w\($0)" }
        let (s, stub) = scriptedStub(totalSamples: n, texts: texts,
                                     latencyNs: Array(repeating: 15_000_000, count: 10))
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        let maxInFlight = await s.observedMaxInFlight
        #expect(maxInFlight <= 4)       // bounded
        #expect(maxInFlight >= 2)       // actually parallelized (not accidentally serial)
        #expect(out.map { $0.index } == Array(0..<10))
    }

    // MARK: 4. all windows fail → all dropped

    @Test("all windows throw all attempts → 0 segments")
    func allWindowsFailDropsAll() async {
        // 3 windows; every attempt throws (throwAttempts > asrRetries+1).
        let n = 16000 * 90
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["x", "y", "z"], throwAttempts: [9, 9, 9])
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        #expect(out.isEmpty)
    }

    // MARK: 5. mixed fail + success keeps survivors ordered & gap-free

    @Test("windows 1 & 3 fail; survivors [0,1,2] = w0,w2,w4; times keep ORIGINAL window")
    func mixedFailAndSuccessKeepsSurvivorsOrdered() async {
        // 5 windows (150s); windows 1 and 3 fail all attempts, others succeed.
        let n = 16000 * 150
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["w0", "w1", "w2", "w3", "w4"],
                                     throwAttempts: [0, 9, 0, 9, 0])
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        #expect(out.map { $0.index } == [0, 1, 2])
        #expect(out.map { $0.text } == ["w0", "w2", "w4"])
        // survivor timestamps reflect ORIGINAL windows 0, 2, 4.
        #expect(out.map { $0.startTime } == [0, 60, 120])
    }

    // MARK: 6. retry within a window works under concurrency

    @Test("each window throws once then succeeds → all 4 kept, ordered")
    func retryWithinWindowIndependentOfConcurrency() async {
        let n = 16000 * 120
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["w0", "w1", "w2", "w3"],
                                     throwAttempts: [1, 1, 1, 1])   // 1 leading throw each; retry recovers
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        #expect(out.count == 4)
        #expect(out.map { $0.index } == [0, 1, 2, 3])
        #expect(out.map { $0.text } == ["w0", "w1", "w2", "w3"])
    }

    // MARK: 7. single window degenerate

    @Test("single 10s window → one segment (0,10) — same as serial")
    func singleWindowParallelPathSameAsSerial() async {
        let stub: @Sendable (Data) async throws -> String = { _ in "hello" }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 10), transcribe: stub)
        #expect(out.count == 1)
        #expect(out[0].index == 0)
        #expect(out[0].startTime == 0)
        #expect(out[0].endTime == 10)
        #expect(out[0].text == "hello")
    }

    // MARK: 8. zero windows

    @Test("empty PCM → []")
    func zeroWindowEmptyPCM() async {
        let stub: @Sendable (Data) async throws -> String = { _ in "x" }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(0), transcribe: stub)
        #expect(out.isEmpty)
    }

    // MARK: 9. KEYSTONE — idempotent re-run (reconciler safety)

    @Test("re-running same input+stub (with latency) yields identical projection")
    func idempotentReRunParallel() async {
        // 70s = 3 windows; reversed latency so completion is out of order both runs.
        let n = 16000 * 70
        func freshStub() -> @Sendable (Data) async throws -> String {
            scriptedStub(totalSamples: n, texts: ["one", "two", "three"],
                         latencyNs: [30_000_000, 20_000_000, 10_000_000]).1
        }
        let first = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: freshStub())
        let second = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: freshStub())
        #expect(proj(first) == proj(second))
        #expect(first.map { $0.index } == [0, 1, 2])
    }

    // MARK: 10. last short window endTime clamped under reorder

    @Test("65s → window 2 (5s tail) endTime clamped to 65 even when it finishes first")
    func lastShortWindowEndTimeClamped() async {
        // window 2 (the 5s tail) finishes FIRST; must still clamp end to 65.
        let n = 16000 * 65
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["w0", "w1", "w2"],
                                     latencyNs: [30_000_000, 20_000_000, 5_000_000])
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(n), transcribe: stub)
        #expect(out.count == 3)
        #expect(out.map { $0.startTime } == [0, 30, 60])
        #expect(out.map { $0.endTime } == [30, 60, 65])     // tail clamped to duration
    }

    // MARK: - VoiceMemo chunked-join tests

    @Test("voiceMemo chunked join preserves order despite reversed latency")
    func voiceMemoChunkedJoinPreservesOrder() async {
        // 90s = 3 windows; reversed latency.
        let n = 16000 * 90
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["one", "two", "three"],
                                     latencyNs: [30_000_000, 20_000_000, 10_000_000])
        let joined = await WatchAudioIngestor.shared.transcribeWholeOrdered(pcm(n), transcribe: stub)
        #expect(joined == "one\ntwo\nthree")
    }

    @Test("voiceMemo empty windows skipped in join (no blank lines / double separators)")
    func voiceMemoEmptyWindowsSkippedInJoin() async {
        let n = 16000 * 90
        let (_, stub) = scriptedStub(totalSamples: n, texts: ["a", "", "c"])
        let joined = await WatchAudioIngestor.shared.transcribeWholeOrdered(pcm(n), transcribe: stub)
        #expect(joined == "a\nc")
    }

    @Test("voiceMemo single short chunk → single string (n=1 degenerate, no regression)")
    func voiceMemoSingleChunkUnchanged() async {
        let stub: @Sendable (Data) async throws -> String = { _ in "only" }
        let joined = await WatchAudioIngestor.shared.transcribeWholeOrdered(pcm(16000 * 20), transcribe: stub)
        #expect(joined == "only")
    }
}
