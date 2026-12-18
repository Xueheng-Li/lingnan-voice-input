import Foundation
#if os(iOS)

/// R2 — phone-side assembler for progressive (multi-chunk) Watch captures.
///
/// PURE, unit-testable algorithms for reassembling a `captureId`'s chunks (each delivered as a
/// separate `transferFile` with metadata `{seq, isFinal}`) into ONE meeting/memo object:
///   1. global gap-free segment index across chunks (continuation of the running kept-count);
///   2. absolute-timestamp mapping (chunk offset = Σ prior chunk durations + in-window time);
///   3. seq-contiguity / finalization decision.
///
/// It owns NO storage and NO I/O — `WatchAudioIngestor` drives it and persists. Everything here is
/// deterministic and side-effect-free so it can be exercised without the network, disk, or WCSession.
///
/// Invariant relationship to the existing fences (do NOT conflate):
///   - the per-captureId processed fence (`WatchAudioIngestor.isProcessed`) stays the delete-then-replay
///     authority over the WHOLE capture;
///   - this assembler adds a per-(captureId,seq) chunk-idempotency layer ON TOP, never replacing it.
enum WatchChunkAssembler {

    // MARK: - Per-chunk idempotency key

    /// Idempotency key for ONE chunk: `"{captureId}#{seq}"`. Distinct from the per-captureId fence —
    /// this only prevents the SAME chunk (a re-delivered seq) from being appended twice. The capture
    /// as a whole is still governed by the per-captureId processed fence (delete-then-replay).
    static func chunkKey(captureId: UUID, seq: Int) -> String {
        "\(captureId.uuidString)#\(seq)"
    }

    // MARK: - Global gap-free index

    /// The first global segment index a freshly-arriving chunk's segments should start at, given the
    /// number of NON-EMPTY (kept) segments already persisted for this capture. Because each chunk is
    /// transcribed into its own gap-free 0..k-1 local indices, the global index is simply offset by the
    /// running kept-count — preserving a single gap-free 0..N-1 sequence across all chunks.
    ///
    /// - Parameter priorKeptSegmentCount: count of already-persisted (kept) segments for this capture.
    /// - Returns: the global base index for the incoming chunk's first kept segment.
    static func globalIndexBase(priorKeptSegmentCount: Int) -> Int {
        max(0, priorKeptSegmentCount)
    }

    /// Re-stamp a chunk's locally-gap-free segments (local index 0..k-1) into GLOBAL gap-free indices
    /// starting at `base`, and shift their timestamps by `timeOffset` (Σ prior chunk durations).
    /// Local segment ordering is preserved; the local index becomes `base + position`.
    static func globalizeSegments(_ local: [TranscriptSegment],
                                  base: Int,
                                  timeOffset: TimeInterval) -> [TranscriptSegment] {
        local.enumerated().map { offset, s in
            TranscriptSegment(
                index: base + offset,
                startTime: s.startTime + timeOffset,
                endTime: s.endTime + timeOffset,
                text: s.text,
                speaker: s.speaker)        // Watch capture: speaker == nil; preserved as-is
        }
    }

    // MARK: - Absolute timestamp offset

    /// Absolute start offset of chunk `seq`, given the duration of every chunk BEFORE it. The in-window
    /// (chunk-local) time is then ADDED to this on top per segment (see `globalizeSegments`).
    ///
    /// - Parameter priorChunkDurations: durations (seconds) of chunks with a strictly smaller seq,
    ///   in seq order. Missing-but-not-yet-arrived earlier chunks are the caller's concern; in normal
    ///   contiguous arrival the prior durations are all known by the time a chunk is committed.
    /// - Returns: Σ priorChunkDurations.
    static func timeOffset(priorChunkDurations: [TimeInterval]) -> TimeInterval {
        priorChunkDurations.reduce(0, +)
    }

    // MARK: - Finalization decision

    /// Whether a capture is ready to finalize (→ reconciler LLM → `.completed`).
    ///
    /// Ready IFF: the final chunk has arrived (`isFinal` seen for some seq M) AND every seq 0...M is
    /// present (no gap). If `isFinal` arrived before a middle seq (gap below M), or no `isFinal` yet,
    /// the capture stays `.transcribing` and the reconciler backfills the missing chunks.
    ///
    /// - Parameters:
    ///   - presentSeqs: the set of chunk seqs that have arrived for this capture.
    ///   - finalSeq: the seq carrying `isFinal == true`, or nil if no final chunk arrived yet.
    /// - Returns: true only when finalization is safe.
    static func isReadyToFinalize(presentSeqs: Set<Int>, finalSeq: Int?) -> Bool {
        guard let m = finalSeq, m >= 0 else { return false }
        // Every seq 0...m must be present — contiguous, no gap, nothing beyond m matters.
        for s in 0...m where !presentSeqs.contains(s) { return false }
        return true
    }

    /// Convenience over `isReadyToFinalize` for the common path where the caller tracks the max-seen
    /// final flag inline: returns true when `isFinal` is set for `seq` AND 0...seq are all present.
    static func isReadyToFinalize(presentSeqs: Set<Int>, seq: Int, isFinal: Bool) -> Bool {
        isReadyToFinalize(presentSeqs: presentSeqs, finalSeq: isFinal ? seq : nil)
    }
}
#endif
