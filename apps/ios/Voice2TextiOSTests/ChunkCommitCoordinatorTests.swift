import Testing
import Foundation
@testable import Voice2TextiOS

/// R3 — cross-chunk ORDERED-COMMIT coordinator.
/// Fixes the R2 race where two concurrent `runChunkASR` for the same meeting read the same
/// `priorCount` → overlapping global indices → lost/misordered segments. These tests pin the
/// coordinator's commit guarantee (ascending-seq, gap-free GLOBAL index, cumulative timestamp
/// offset), out-of-order buffering, gap-blocking, idempotent replay, reseed-from-persisted, and the
/// empty/single degenerate cases. All simulator-runnable; no storage, no network, no WCSession.
@Suite("ChunkCommitCoordinator — ordered cross-chunk commit")
struct ChunkCommitCoordinatorTests {

    private let meetingID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    /// Local (chunk-relative) gap-free segments 0..k-1, each 30s, with the given texts.
    private func localSegs(_ texts: [String]) -> [TranscriptSegment] {
        texts.enumerated().map { i, t in
            TranscriptSegment(index: i, startTime: Double(i) * 30, endTime: Double(i + 1) * 30, text: t)
        }
    }

    /// Projection ignoring the per-init random `TranscriptSegment.id`.
    private func proj(_ s: [TranscriptSegment]) -> [[String]] {
        s.map { [String($0.index), String($0.startTime), String($0.endTime), $0.text] }
    }

    // MARK: 1. seqs complete OUT OF ORDER → committed ascending, gap-free global index, cumulative offset

    @Test("seq2 commits before seq1 → buffered; seq1 then flushes [seq1, seq2] in order")
    func outOfOrderCommitsAscending() async {
        let c = ChunkCommitCoordinator.testMakeEmpty()
        // seq0 first (chunk dur 60s, 2 segs) → flushes immediately.
        let r0 = await c._test_commit(meetingID: meetingID, seq: 0,
                                      localSegs: localSegs(["a0", "a1"]), chunkDuration: 60)
        #expect(r0.map { $0.index } == [0, 1])
        #expect(r0.map { $0.startTime } == [0, 30])

        // seq2 arrives BEFORE seq1 → must buffer (returns []).
        let r2 = await c._test_commit(meetingID: meetingID, seq: 2,
                                      localSegs: localSegs(["c0"]), chunkDuration: 30)
        #expect(r2.isEmpty)

        // seq1 arrives → flushes seq1 THEN buffered seq2, ascending, gap-free, cumulative offset.
        let r1 = await c._test_commit(meetingID: meetingID, seq: 1,
                                      localSegs: localSegs(["b0"]), chunkDuration: 45)
        // seq1 base = 2 (kept so far), offset = 60 (dur of seq0).
        // seq2 base = 3, offset = 60 + 45 = 105.
        #expect(r1.map { $0.index } == [2, 3])
        #expect(r1.map { $0.text } == ["b0", "c0"])
        #expect(r1.map { $0.startTime } == [60, 105])
        #expect(r1.map { $0.endTime } == [90, 135])
    }

    // MARK: 2. gap → buffered, NOT committed until the missing seq arrives

    @Test("seq1 missing → seq2 buffered (not committed) until seq1 arrives")
    func gapBlocksUntilFilled() async {
        let c = ChunkCommitCoordinator.testMakeEmpty()
        // seq0 commits.
        _ = await c._test_commit(meetingID: meetingID, seq: 0, localSegs: localSegs(["x"]), chunkDuration: 30)
        // seq2 arrives with seq1 still missing → buffered.
        let r2 = await c._test_commit(meetingID: meetingID, seq: 2, localSegs: localSegs(["z"]), chunkDuration: 30)
        #expect(r2.isEmpty)
        // seq1 arrives → unblocks seq1 + seq2.
        let r1 = await c._test_commit(meetingID: meetingID, seq: 1, localSegs: localSegs(["y"]), chunkDuration: 30)
        #expect(r1.map { $0.index } == [1, 2])
        #expect(r1.map { $0.text } == ["y", "z"])
    }

    // MARK: 3. idempotent re-run: committing the same seqs again yields identical indices (no dupes)

    @Test("re-committing already-committed seqs (post-reseed) returns [] → appendSegments no dupes")
    func idempotentReplayAfterReseed() async {
        // First process: commit seq0, seq1.
        let c1 = ChunkCommitCoordinator.testMakeEmpty()
        let a0 = await c1._test_commit(meetingID: meetingID, seq: 0, localSegs: localSegs(["a", "b"]), chunkDuration: 60)
        let a1 = await c1._test_commit(meetingID: meetingID, seq: 1, localSegs: localSegs(["c"]), chunkDuration: 30)
        #expect(a0.map { $0.index } == [0, 1])
        #expect(a1.map { $0.index } == [2])

        // Simulate relaunch: NEW coordinator seeded from persisted truth (3 segments kept; seq0,seq1
        // transcribed with their durations). Re-committing seq0/seq1 must be a no-op (below pointer).
        let seeded = ChunkCommitCoordinator.testMake { _ in
            .init(keptCount: 3, transcribedSeqs: [0, 1], durations: [0: 60, 1: 30])
        }
        let replay0 = await seeded._test_commit(meetingID: meetingID, seq: 0,
                                                localSegs: localSegs(["a", "b"]), chunkDuration: 60)
        let replay1 = await seeded._test_commit(meetingID: meetingID, seq: 1,
                                                localSegs: localSegs(["c"]), chunkDuration: 30)
        #expect(replay0.isEmpty)
        #expect(replay1.isEmpty)

        // And the NEXT real chunk (seq2) continues at base 3 with offset 90 (= 60+30).
        let r2 = await seeded._test_commit(meetingID: meetingID, seq: 2,
                                           localSegs: localSegs(["d"]), chunkDuration: 30)
        #expect(r2.map { $0.index } == [3])
        #expect(r2.map { $0.startTime } == [90])
    }

    // MARK: 4. reseed-from-persisted: continues base at N

    @Test("coordinator seeded with N existing segments continues global base at N")
    func reseedContinuesAtN() async {
        // 5 segments already persisted; seqs 0,1 already transcribed (durs 30,30 → offset 60).
        let c = ChunkCommitCoordinator.testMake { _ in
            .init(keptCount: 5, transcribedSeqs: [0, 1], durations: [0: 30, 1: 30])
        }
        // The next un-transcribed chunk is seq2.
        let r = await c._test_commit(meetingID: meetingID, seq: 2,
                                     localSegs: localSegs(["new0", "new1"]), chunkDuration: 30)
        #expect(r.map { $0.index } == [5, 6])          // continues at N = 5
        #expect(r.map { $0.startTime } == [60, 90])    // offset = 60 (dur of seq0+seq1)
        #expect(r.map { $0.text } == ["new0", "new1"])
    }

    @Test("seedPointer advances only over the ascending-contiguous transcribed prefix")
    func seedPointerContiguousOnly() {
        // 0,1,2 contiguous then a gap at 3 (4 present but non-contiguous) → pointer stops at 3.
        let (next, offset) = ChunkCommitCoordinator.seedPointer(
            transcribedSeqs: [0, 1, 2, 4], durations: [0: 10, 1: 20, 2: 30, 4: 99])
        #expect(next == 3)
        #expect(offset == 60)        // 10 + 20 + 30 ; seq4's 99 NOT counted (non-contiguous)
        // Empty set → start at 0, offset 0.
        let (n0, o0) = ChunkCommitCoordinator.seedPointer(transcribedSeqs: [], durations: [:])
        #expect(n0 == 0)
        #expect(o0 == 0)
    }

    // MARK: 5. single chunk degenerate; empty-localSegs chunk advances pointer without adding segments

    @Test("single chunk commits immediately at base 0")
    func singleChunkDegenerate() async {
        let c = ChunkCommitCoordinator.testMakeEmpty()
        let r = await c._test_commit(meetingID: meetingID, seq: 0,
                                     localSegs: localSegs(["only"]), chunkDuration: 30)
        #expect(r.map { $0.index } == [0])
        #expect(r.map { $0.startTime } == [0])
        #expect(r.map { $0.text } == ["only"])
    }

    @Test("empty-localSegs chunk advances the pointer + timeOffset but adds NO segment")
    func emptyChunkAdvancesPointerNoSegments() async {
        let c = ChunkCommitCoordinator.testMakeEmpty()
        // seq0 empty (silence/all-fail) but 30s long → adds nothing, but offset advances.
        let r0 = await c._test_commit(meetingID: meetingID, seq: 0, localSegs: [], chunkDuration: 30)
        #expect(r0.isEmpty)
        // seq1 has content → base still 0 (seq0 kept nothing), but offset = 30 (seq0 duration).
        let r1 = await c._test_commit(meetingID: meetingID, seq: 1,
                                      localSegs: localSegs(["w"]), chunkDuration: 30)
        #expect(r1.map { $0.index } == [0])            // gap-free base unaffected by empty chunk
        #expect(r1.map { $0.startTime } == [30])       // but timestamp shifted by seq0's 30s
    }

    @Test("two meetings are isolated (no cross-talk on shared coordinator)")
    func meetingsIsolated() async {
        let c = ChunkCommitCoordinator.testMakeEmpty()
        let mA = UUID(); let mB = UUID()
        let a = await c._test_commit(meetingID: mA, seq: 0, localSegs: localSegs(["a0", "a1"]), chunkDuration: 30)
        let b = await c._test_commit(meetingID: mB, seq: 0, localSegs: localSegs(["b0"]), chunkDuration: 30)
        #expect(a.map { $0.index } == [0, 1])
        #expect(b.map { $0.index } == [0])             // B's base is independent of A
    }
}
