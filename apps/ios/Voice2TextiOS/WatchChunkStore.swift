import Foundation
#if os(iOS)
import os.log

/// R2 — disk-authoritative per-capture chunk bookkeeping for progressive (multi-chunk) Watch captures.
///
/// For a chunked meeting capture, the minted `Meeting` lives under its meeting dir; the chunk audio +
/// arrival ledger live in a `chunks/` subdir of that same meeting dir:
///   - `<meetingDir>/chunks/{seq}.wav`  — the chunk audio (moved in synchronously by ingest PHASE 1)
///   - `<meetingDir>/chunks/state.json` — `ChunkState` ledger (present seqs, per-seq durations, final flag)
///
/// The ledger is the source of truth for `priorChunkDurations` (timestamp offset) and the
/// finalization decision (all seqs present + isFinal). Persisted so a relaunch mid-capture still
/// reassembles correctly. The reconciler reads it to backfill missing chunks idempotently.
///
/// This is bookkeeping only — it owns NO ASR, NO LLM, NO meeting mutation. It is layered ON TOP of the
/// existing per-captureId processed fence (which remains the delete-then-replay authority).
struct WatchChunkStore {

    /// Persisted ledger for one chunked capture.
    struct ChunkState: Codable, Equatable {
        var captureId: UUID
        /// seq → chunk duration (seconds), as reported by that chunk's metadata. Sparse until all arrive.
        var durations: [Int: Double] = [:]
        /// seqs marked `isFinal == true` (normally exactly one; tolerate >1 defensively).
        var finalSeqs: Set<Int> = []
        /// seqs whose ASR has been COMMITTED (segments appended). Used for backfill idempotency.
        var transcribedSeqs: Set<Int> = []

        var presentSeqs: Set<Int> { Set(durations.keys) }
        var finalSeq: Int? { finalSeqs.min() }
    }

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchChunkStore")
    private let fm = FileManager.default

    init() {}

    /// `chunks/` subdir of a meeting dir (created on demand).
    func chunksDir(meetingDir: URL) -> URL {
        let d = meetingDir.appendingPathComponent("chunks", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func chunkWAVURL(meetingDir: URL, seq: Int) -> URL {
        chunksDir(meetingDir: meetingDir).appendingPathComponent("\(seq).wav")
    }

    private func stateURL(meetingDir: URL) -> URL {
        chunksDir(meetingDir: meetingDir).appendingPathComponent("state.json")
    }

    // MARK: - Ledger I/O (atomic)

    func loadState(meetingDir: URL, captureId: UUID) -> ChunkState {
        let url = stateURL(meetingDir: meetingDir)
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(ChunkState.self, from: data) else {
            return ChunkState(captureId: captureId)
        }
        return s
    }

    func saveState(_ state: ChunkState, meetingDir: URL) {
        let url = stateURL(meetingDir: meetingDir)
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            log.error("chunk state save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Record a newly-arrived chunk (duration + final flag). Idempotent on (seq).
    func recordArrival(meetingDir: URL, captureId: UUID, seq: Int, duration: Double, isFinal: Bool) -> ChunkState {
        var s = loadState(meetingDir: meetingDir, captureId: captureId)
        s.captureId = captureId
        s.durations[seq] = duration
        if isFinal { s.finalSeqs.insert(seq) }
        saveState(s, meetingDir: meetingDir)
        return s
    }

    /// Mark a chunk's ASR committed (its segments are appended to the meeting). Idempotent.
    func markTranscribed(meetingDir: URL, captureId: UUID, seq: Int) {
        var s = loadState(meetingDir: meetingDir, captureId: captureId)
        s.captureId = captureId
        s.transcribedSeqs.insert(seq)
        saveState(s, meetingDir: meetingDir)
    }

    /// Durations of all chunks with seq strictly < `seq`, in ascending seq order. Used as
    /// `WatchChunkAssembler.timeOffset(priorChunkDurations:)`. Missing earlier durations contribute 0
    /// (the reconciler backfills out-of-order arrivals; in contiguous arrival all priors are known).
    func priorChunkDurations(state: ChunkState, before seq: Int) -> [TimeInterval] {
        (0..<max(0, seq)).map { state.durations[$0] ?? 0 }
    }
}
#endif
