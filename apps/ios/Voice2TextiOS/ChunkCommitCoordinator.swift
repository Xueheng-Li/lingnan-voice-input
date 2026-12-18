import Foundation
#if os(iOS)
import os.log

/// R3 — cross-chunk ORDERED-COMMIT coordinator for progressive (multi-chunk) Watch meeting captures.
///
/// ## Why this exists (the R2 race it fixes)
/// In R2, `runChunkASR` computed each chunk's global-index base by reading the meeting's live
/// `segments.count` (the "prior kept count") and then appending. Two `runChunkASR` tasks for the
/// SAME meeting run in parallel (every chunk arrives as its own `transferFile` → its own deferred
/// ASR task). If both read the same `priorCount` BEFORE either appends, they compute the SAME base →
/// overlapping global indices → `MeetingStorage.appendSegments`' index-dedup drops/overwrites the
/// loser → lost or misordered segments. The default (flag-OFF / nil-seq single-file) path never
/// touches this, but the chunked-ON path could.
///
/// ## The guarantee
/// Chunks still TRANSCRIBE in parallel (the R1 `transcribeWindows` core is unchanged). Only the
/// COMMIT is serialized: this actor is the single writer of global indices for a meeting. Commits are
/// applied **strictly in ascending `seq`** — a chunk that finishes ASR out of order is BUFFERED until
/// every lower seq has committed, then the contiguous prefix flushes atomically. Because the actor
/// owns `keptCount`/`timeOffset`/`nextSeqToCommit`, no two flushes can ever read a stale base.
///
/// ## Reseed-after-relaunch / reconciler safety (idempotency)
/// The actor's per-meeting state is in-memory; a relaunch (or the reconciler touching a meeting the
/// ingest task minted in a prior process) loses it. On the FIRST `commit` for a meetingID in this
/// process, the state is SEEDED from persisted truth:
///   - `keptCount = meeting.segments.count` (whatever survived to disk),
///   - `nextSeqToCommit` / `timeOffset` derived from the ledger's ALREADY-transcribed seq set:
///     advance the pointer only over the ASCENDING-CONTIGUOUS prefix `0,1,2,…` of transcribed seqs,
///     summing those seqs' durations into `timeOffset`.
/// Re-committing an already-transcribed seq is therefore a no-op replay: the contiguous-prefix seed
/// has already moved `nextSeqToCommit` past it, so it is dropped as "below the pointer". Even if a
/// duplicate did slip through, `appendSegments` dedups by identical global index → no dupes.
///
/// Owns NO storage writes itself: it RETURNS the globalized segments and lets the caller persist via
/// the existing `appendSegments` path (so the disk-dedup safety net stays in force). Pure decision +
/// running counters, mirroring R1 `WindowResultCollector`'s ordered-commit pattern at the chunk grain.
actor ChunkCommitCoordinator {

    static let shared = ChunkCommitCoordinator()
    private init() {}

    #if DEBUG
    /// Test-only init that INJECTS the seed provider at construction (an actor's init may set its
    /// isolated stored properties; mutating them post-construction from a nonisolated context cannot).
    private init(testSeed: @escaping @Sendable (UUID) -> PersistedSeed) {
        self.seedProvider = { mid, _, _ in testSeed(mid) }
    }
    #endif

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "ChunkCommit")

    /// Per-meeting ordered-commit state. Reseeded from persisted truth on first touch this session.
    private struct MeetingState {
        var nextSeqToCommit: Int = 0
        var keptCount: Int = 0                 // running global gap-free index base
        var timeOffset: TimeInterval = 0       // Σ duration of all committed seqs
        /// Buffered out-of-order chunks awaiting their turn: seq → (localSegs, duration).
        var pending: [Int: (segs: [TranscriptSegment], duration: TimeInterval)] = [:]
    }

    private var states: [UUID: MeetingState] = [:]

    // MARK: - Reseed hook (injectable for tests)

    /// Snapshot of persisted truth used to seed a meeting's coordinator state on first touch.
    struct PersistedSeed {
        /// Current persisted kept-segment count (= `meeting.segments.count`).
        let keptCount: Int
        /// Seqs whose ASR has ALREADY been committed (ledger `transcribedSeqs`).
        let transcribedSeqs: Set<Int>
        /// seq → that chunk's duration (ledger `durations`). Used to rebuild `timeOffset`.
        let durations: [Int: TimeInterval]
    }

    /// Production seed: reads the live meeting + chunk ledger. Injectable so unit tests seed directly.
    private var seedProvider: @Sendable (UUID, URL, UUID) -> PersistedSeed = { meetingID, meetingDir, captureId in
        let keptCount = MeetingStorage.shared.loadMeeting(id: meetingID)?.segments.count ?? 0
        let state = WatchChunkStore().loadState(meetingDir: meetingDir, captureId: captureId)
        return PersistedSeed(
            keptCount: keptCount,
            transcribedSeqs: state.transcribedSeqs,
            durations: state.durations.mapValues { TimeInterval($0) })
    }

    // MARK: - Seed math (pure, unit-tested)

    /// Derive (`nextSeqToCommit`, `timeOffset`) from already-transcribed seqs + durations.
    /// ONLY the ascending-contiguous prefix 0,1,2,… of transcribed seqs advances the pointer (a gap
    /// means a lower seq is still pending → we must not jump past it). `timeOffset` = Σ durations of
    /// exactly those contiguous-prefix seqs. Pure so tests can pin the reseed path.
    static func seedPointer(transcribedSeqs: Set<Int>,
                            durations: [Int: TimeInterval]) -> (nextSeqToCommit: Int, timeOffset: TimeInterval) {
        var seq = 0
        var offset: TimeInterval = 0
        while transcribedSeqs.contains(seq) {
            offset += durations[seq] ?? 0
            seq += 1
        }
        return (seq, offset)
    }

    // MARK: - Ordered commit

    /// Commit ONE chunk's locally-gap-free segments (`localSegs`, local index 0..k-1). Returns the
    /// globally-indexed segments that became committable as a result — STRICTLY in ascending seq, each
    /// flushed seq's segments carrying gap-free global indices and cumulative-offset timestamps. A
    /// chunk whose lower seqs haven't committed yet is BUFFERED and returns `[]` for now (flushed later
    /// when the gap fills). A seq below the pointer (already committed in a prior run / this session)
    /// is dropped → `[]` (idempotent replay).
    ///
    /// - Parameters:
    ///   - meetingID: the meeting this chunk belongs to (the isolation key).
    ///   - seq: this chunk's ordinal.
    ///   - localSegs: this chunk's locally gap-free 0..k-1 segments (may be empty → advances pointer,
    ///     adds nothing).
    ///   - chunkDuration: this chunk's duration (for the running `timeOffset`).
    ///   - meetingDir / captureId: passed through to the seed provider for first-touch reseed.
    func commit(meetingID: UUID,
                seq: Int,
                localSegs: [TranscriptSegment],
                chunkDuration: TimeInterval,
                meetingDir: URL,
                captureId: UUID) -> [TranscriptSegment] {

        // First touch this session → seed from persisted truth (relaunch / reconciler idempotency).
        var st: MeetingState
        if let existing = states[meetingID] {
            st = existing
        } else {
            let seed = seedProvider(meetingID, meetingDir, captureId)
            let (nextSeq, offset) = Self.seedPointer(transcribedSeqs: seed.transcribedSeqs,
                                                     durations: seed.durations)
            st = MeetingState(nextSeqToCommit: nextSeq,
                              keptCount: max(0, seed.keptCount),
                              timeOffset: offset,
                              pending: [:])
            log.notice("seed meeting=\(meetingID.uuidString, privacy: .public) keptCount=\(seed.keptCount) nextSeq=\(nextSeq) offset=\(offset)")
        }

        // Below the pointer → already committed (replay / reseed already accounted for it). Drop.
        guard seq >= st.nextSeqToCommit else {
            states[meetingID] = st
            return []
        }

        // Stage this chunk, then flush the contiguous prefix from `nextSeqToCommit`.
        st.pending[seq] = (localSegs, chunkDuration)
        var flushed: [TranscriptSegment] = []
        while let entry = st.pending[st.nextSeqToCommit] {
            let base = WatchChunkAssembler.globalIndexBase(priorKeptSegmentCount: st.keptCount)
            let globalized = WatchChunkAssembler.globalizeSegments(
                entry.segs, base: base, timeOffset: st.timeOffset)
            flushed.append(contentsOf: globalized)
            st.keptCount += entry.segs.count          // empty chunk advances pointer, adds 0
            st.timeOffset += entry.duration
            st.pending.removeValue(forKey: st.nextSeqToCommit)
            st.nextSeqToCommit += 1
        }

        states[meetingID] = st
        return flushed
    }

    #if DEBUG
    // MARK: - Test seams

    /// Fresh, isolated coordinator with an INJECTED seed (no storage / no ledger I/O). Production
    /// `.shared` always reads real persisted state.
    static func testMake(seed: @escaping @Sendable (UUID) -> PersistedSeed) -> ChunkCommitCoordinator {
        ChunkCommitCoordinator(testSeed: seed)
    }

    /// Convenience for tests that don't exercise reseed: every meeting seeds empty.
    static func testMakeEmpty() -> ChunkCommitCoordinator {
        testMake { _ in PersistedSeed(keptCount: 0, transcribedSeqs: [], durations: [:]) }
    }

    /// Test-only commit that omits the unused dir/captureId (seed is injected, not read from disk).
    func _test_commit(meetingID: UUID, seq: Int,
                      localSegs: [TranscriptSegment], chunkDuration: TimeInterval) -> [TranscriptSegment] {
        commit(meetingID: meetingID, seq: seq, localSegs: localSegs,
               chunkDuration: chunkDuration, meetingDir: URL(fileURLWithPath: "/dev/null"), captureId: UUID())
    }
    #endif
}
#endif
