import Testing
import Foundation
@testable import Voice2TextiOS

@Suite("WatchAudioIngestor.transcribeWindows (injected fake ASR)")
struct WatchIngestWindowTests {

    private func ramp(_ n: Int) -> [Int16] { (0..<n).map { Int16(truncatingIfNeeded: $0) } }
    private func pcm(_ n: Int) -> PCM16WAV { PCM16WAV(sampleRate: 16000, channels: 1, samples: ramp(n)) }

    private static let win = 30 * 16000

    /// Full-content FNV-1a — maps a window's incoming WAV `Data` back to its absolute window
    /// index regardless of completion order (parallel core may reorder). Collision-free over
    /// the distinct per-window `ramp` content.
    private static func signature(of data: Data) -> Int {
        var hash: UInt64 = 1469598103934665603
        for byte in data { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return Int(bitPattern: UInt(truncatingIfNeeded: hash))
    }

    /// `signature → window index` for a `ramp(totalSamples)` recording, recomputing the EXACT
    /// WAV bytes production `makeWAV(i)` builds (same `pcm16WAV` + 30s slicing).
    private func signatureTable(totalSamples: Int) -> [Int: Int] {
        let samples = ramp(totalSamples)
        let win = Self.win
        let n = totalSamples > 0 ? (totalSamples + win - 1) / win : 0
        var table: [Int: Int] = [:]
        for i in 0..<n {
            let lo = i * win
            let hi = min((i + 1) * win, totalSamples)
            table[Self.signature(of: pcm16WAV(samples: samples[lo..<hi]))] = i
        }
        return table
    }

    /// Deterministic per-call scripting via an actor counter (data-race-clean under Swift Testing).
    private actor Calls {
        private var i = 0
        func next() -> Int { defer { i += 1 }; return i }
        var count: Int { i }
    }

    /// Projection that ignores the per-init random `TranscriptSegment.id`.
    private func proj(_ s: [TranscriptSegment]) -> [[String]] {
        s.map { [String($0.index), String($0.startTime), String($0.endTime), $0.text, $0.speaker ?? "nil"] }
    }

    // MARK: 1. empty PCM → no segments

    @Test("empty samples → []")
    func emptyPCMReturnsNoSegments() async {
        let stub: (Data) async throws -> String = { _ in "x" }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(0), transcribe: stub)
        #expect(out.isEmpty)
    }

    // MARK: 2. single window

    @Test("10s single window → one segment (0,10)")
    func singleWindowOneSegment() async {
        let stub: (Data) async throws -> String = { _ in "hello" }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 10), transcribe: stub)
        #expect(out.count == 1)
        #expect(out[0].index == 0)
        #expect(out[0].startTime == 0)
        #expect(out[0].endTime == 10)
        #expect(out[0].text == "hello")
        #expect(out[0].speaker == nil)
    }

    // MARK: 3. three windows, fixed text

    @Test("65s → 3 segments, indices/starts/ends correct")
    func threeWindowsTimestamps() async {
        let stub: (Data) async throws -> String = { _ in "seg" }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 65), transcribe: stub)
        #expect(out.count == 3)
        #expect(out.map { $0.index } == [0, 1, 2])
        #expect(out.map { $0.startTime } == [0, 30, 60])
        #expect(out.map { $0.endTime } == [30, 60, 65])
        #expect(out.allSatisfy { $0.text == "seg" })
    }

    // MARK: 4. empty middle window dropped + reindexed

    @Test("empty 2nd window dropped; survivors renumbered gap-free; times follow original window")
    func emptyWindowsDroppedAndReindexed() async {
        // The parallel core may complete windows OUT OF ORDER, so the per-window text must be
        // keyed by WINDOW CONTENT, not call order (a `Calls` counter would scramble under reorder).
        let total = 16000 * 65
        let script = ["a", "", "c"]
        let table = signatureTable(totalSamples: total)        // full-content sig → window index
        let stub: @Sendable (Data) async throws -> String = { data in
            let w = table[Self.signature(of: data)] ?? -1
            return w >= 0 ? script[w] : ""
        }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(total), transcribe: stub)
        #expect(out.count == 2)
        #expect(out.map { $0.index } == [0, 1])     // gap-free, NOT [0,2]
        #expect(out.map { $0.text } == ["a", "c"])
        #expect(out[0].startTime == 0); #expect(out[0].endTime == 30)
        #expect(out[1].startTime == 60); #expect(out[1].endTime == 65)
    }

    // MARK: 5. whitespace-only dropped

    @Test("whitespace-only transcription dropped")
    func whitespaceOnlyDropped() async {
        let stub: (Data) async throws -> String = { _ in "   \n" }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 10), transcribe: stub)
        #expect(out.isEmpty)
    }

    // MARK: 6. retry then success (only test that sleeps once)

    @Test("throw on attempt 0, success on attempt 1 → 1 segment")
    func retryThenSuccess() async {
        let calls = Calls()
        let stub: (Data) async throws -> String = { _ in
            let n = await calls.next()
            if n == 0 { throw NSError(domain: "test", code: 1) }
            return "ok"
        }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 10), transcribe: stub)
        #expect(out.count == 1)
        #expect(out[0].text == "ok")
    }

    // MARK: 7. both attempts fail → window dropped

    @Test("both attempts throw (single window) → 0 segments")
    func bothAttemptsFailDropsWindow() async {
        let stub: (Data) async throws -> String = { _ in throw NSError(domain: "test", code: 2) }
        let out = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 10), transcribe: stub)
        #expect(out.isEmpty)
    }

    // MARK: 8. idempotent re-run

    @Test("re-running same input+stub yields identical projection")
    func idempotentReRun() async {
        let stub: (Data) async throws -> String = { _ in "seg" }
        let first = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 65), transcribe: stub)
        let second = await WatchAudioIngestor.shared.transcribeWindows(pcm(16000 * 65), transcribe: stub)
        #expect(proj(first) == proj(second))
    }
}
