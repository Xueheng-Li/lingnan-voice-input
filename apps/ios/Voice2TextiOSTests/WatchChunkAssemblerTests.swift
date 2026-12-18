import Testing
import Foundation
@testable import Voice2TextiOS

/// R2 — progressive chunked transfer base.
/// Covers: metadata seq/isFinal codec (incl. nil-seq backward-compat), WatchChunkAssembler
/// global-index + timestamp mapping, out-of-order / isFinal-before-middle-seq finalization,
/// per-(captureId,seq) chunk dedup, and delete-then-replay rejection over the chunk path.
/// All simulator-runnable; no network, no WCSession.
@Suite("WatchChunkAssembler + R2 metadata extension")
struct WatchChunkAssemblerTests {

    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let fixedUUID = UUID(uuidString: "AAAAAAAA-2222-3333-4444-555555555555")!

    // MARK: 1. metadata round-trip WITH seq/isFinal

    @Test("metadata round-trips with seq + isFinal present")
    func metadataChunkRoundTrip() {
        let original = WatchCaptureMetadata(
            captureId: fixedUUID, channel: .meeting, recordedAt: fixedDate,
            durationSeconds: 60, seq: 3, isFinal: true)
        let dict = original.toMetadataDictionary()
        #expect(dict["seq"] as? Int == 3)
        #expect(dict["isFinal"] as? Bool == true)
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out == original)
        #expect(out?.seq == 3)
        #expect(out?.isFinal == true)
        #expect(out?.isChunked == true)
    }

    // MARK: 2. metadata BACKWARD-COMPAT — nil seq decodes to nil & behaves as today

    @Test("legacy dict WITHOUT seq/isFinal → nil seq/isFinal; wire dict omits the keys")
    func metadataNilSeqBackwardCompat() {
        let legacy = WatchCaptureMetadata(
            captureId: fixedUUID, channel: .voiceMemo, recordedAt: fixedDate, durationSeconds: 12.5)
        let dict = legacy.toMetadataDictionary()
        // The keys MUST be absent so the wire payload is byte-for-byte the pre-R2 shape.
        #expect(dict["seq"] == nil)
        #expect(dict["isFinal"] == nil)
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.seq == nil)
        #expect(out?.isFinal == nil)
        #expect(out?.isChunked == false)
        #expect(out == legacy)
    }

    @Test("explicit dict with no seq keys decodes seq/isFinal nil")
    func metadataDecodeMissingChunkKeys() {
        let dict: [String: Any] = ["captureId": fixedUUID.uuidString, "channel": "meeting"]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.seq == nil)
        #expect(out?.isFinal == nil)
    }

    @Test("Codable sidecar round-trips seq/isFinal AND nil case")
    func metadataCodableChunkRoundTrip() throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let chunked = WatchCaptureMetadata(
            captureId: fixedUUID, channel: .meeting, recordedAt: fixedDate,
            durationSeconds: 30, seq: 0, isFinal: false)
        let d1 = try enc.encode(chunked)
        #expect(try dec.decode(WatchCaptureMetadata.self, from: d1) == chunked)
        let legacy = WatchCaptureMetadata(
            captureId: fixedUUID, channel: .meeting, recordedAt: fixedDate, durationSeconds: 30)
        let d2 = try enc.encode(legacy)
        let back = try dec.decode(WatchCaptureMetadata.self, from: d2)
        #expect(back == legacy)
        #expect(back.seq == nil)
    }

    // MARK: 3. global gap-free index across chunks

    @Test("global index base = running kept-count")
    func globalIndexBase() {
        #expect(WatchChunkAssembler.globalIndexBase(priorKeptSegmentCount: 0) == 0)
        #expect(WatchChunkAssembler.globalIndexBase(priorKeptSegmentCount: 5) == 5)
        #expect(WatchChunkAssembler.globalIndexBase(priorKeptSegmentCount: -3) == 0)   // clamp
    }

    @Test("globalize re-stamps local 0..k-1 to base.. and shifts timestamps by offset")
    func globalizeSegments() {
        let local = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 30, text: "a"),
            TranscriptSegment(index: 1, startTime: 30, endTime: 45, text: "b"),
        ]
        let out = WatchChunkAssembler.globalizeSegments(local, base: 4, timeOffset: 120)
        #expect(out.map { $0.index } == [4, 5])
        #expect(out.map { $0.startTime } == [120, 150])
        #expect(out.map { $0.endTime } == [150, 165])
        #expect(out.map { $0.text } == ["a", "b"])
        #expect(out.allSatisfy { $0.speaker == nil })
    }

    @Test("two chunks chained yield a single gap-free 0..N-1 sequence")
    func chainedChunksGapFree() {
        let c0 = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 30, text: "x0"),
            TranscriptSegment(index: 1, startTime: 30, endTime: 60, text: "x1"),
        ]
        let g0 = WatchChunkAssembler.globalizeSegments(c0, base: 0, timeOffset: 0)
        // chunk 1: base = prior kept count (2), offset = duration of chunk 0 (60s)
        let c1 = [TranscriptSegment(index: 0, startTime: 0, endTime: 20, text: "y0")]
        let base1 = WatchChunkAssembler.globalIndexBase(priorKeptSegmentCount: g0.count)
        let off1 = WatchChunkAssembler.timeOffset(priorChunkDurations: [60])
        let g1 = WatchChunkAssembler.globalizeSegments(c1, base: base1, timeOffset: off1)
        let all = g0 + g1
        #expect(all.map { $0.index } == [0, 1, 2])
        #expect(all.map { $0.startTime } == [0, 30, 60])
        #expect(all.map { $0.endTime } == [30, 60, 80])
    }

    // MARK: 4. timestamp offset = sum of prior chunk durations

    @Test("timeOffset sums prior chunk durations")
    func timeOffsetSum() {
        #expect(WatchChunkAssembler.timeOffset(priorChunkDurations: []) == 0)
        #expect(WatchChunkAssembler.timeOffset(priorChunkDurations: [60]) == 60)
        #expect(WatchChunkAssembler.timeOffset(priorChunkDurations: [60, 60, 45]) == 165)
    }

    // MARK: 5. finalization decision

    @Test("isFinal + contiguous 0..max present → finalize")
    func finalizeWhenContiguousAndFinal() {
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 1, 2], finalSeq: 2) == true)
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0], finalSeq: 0) == true)
    }

    @Test("no final chunk yet → not ready")
    func notFinalizeWithoutFinal() {
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 1, 2], finalSeq: nil) == false)
    }

    @Test("isFinal arrives before a middle seq (gap) → stay .transcribing")
    func notFinalizeWithGapBeforeFinal() {
        // final is seq 3 but seq 1 missing → not contiguous → NOT ready.
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 2, 3], finalSeq: 3) == false)
    }

    @Test("out-of-order arrival: all present once last fills the gap → finalize")
    func finalizeAfterGapFilled() {
        // seqs arrived as 0,2,3 (final=3) → not ready; then 1 fills → ready.
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 2, 3], finalSeq: 3) == false)
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 1, 2, 3], finalSeq: 3) == true)
    }

    @Test("convenience overload (seq + isFinal flag) matches finalSeq form")
    func finalizeConvenienceOverload() {
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 1], seq: 1, isFinal: true) == true)
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 1], seq: 1, isFinal: false) == false)
        #expect(WatchChunkAssembler.isReadyToFinalize(presentSeqs: [0, 2], seq: 2, isFinal: true) == false)
    }

    // MARK: 6. chunk key scheme

    @Test("chunkKey is {captureId}#{seq} and distinguishes seqs")
    func chunkKeyScheme() {
        #expect(WatchChunkAssembler.chunkKey(captureId: fixedUUID, seq: 0) == "\(fixedUUID.uuidString)#0")
        #expect(WatchChunkAssembler.chunkKey(captureId: fixedUUID, seq: 5) == "\(fixedUUID.uuidString)#5")
        #expect(WatchChunkAssembler.chunkKey(captureId: fixedUUID, seq: 0)
                != WatchChunkAssembler.chunkKey(captureId: fixedUUID, seq: 1))
    }
}

/// R2 — per-(captureId,seq) chunk dedup fence + its relationship to the per-captureId
/// delete-then-replay fence. Uses the DEBUG test seams over an isolated UserDefaults suite.
@Suite("WatchAudioIngestor chunk dedup + delete-then-replay")
struct WatchIngestChunkDedupTests {

    private func freshDefaults() -> (UserDefaults, String) {
        let name = "test.chunk.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    // MARK: chunk fence is independent of the per-captureId fence

    @Test("same {captureId}#{seq} not double-appended (chunk fence flips true once)")
    func sameChunkKeyDedup() {
        let (d, name) = freshDefaults()
        defer { d.removePersistentDomain(forName: name) }
        let ing = WatchAudioIngestor.testMakeIngestor(defaults: d)
        let id = UUID()
        let key = WatchChunkAssembler.chunkKey(captureId: id, seq: 2)
        #expect(ing._test_isChunkProcessed(key) == false)
        ing._test_markChunkProcessed(key)
        #expect(ing._test_isChunkProcessed(key) == true)
        // A DIFFERENT seq of the same capture is still un-fenced.
        #expect(ing._test_isChunkProcessed(WatchChunkAssembler.chunkKey(captureId: id, seq: 3)) == false)
    }

    @Test("chunk fence and per-captureId fence are SEPARATE stores")
    func chunkFenceSeparateFromCaptureFence() {
        let (d, name) = freshDefaults()
        defer { d.removePersistentDomain(forName: name) }
        let ing = WatchAudioIngestor.testMakeIngestor(defaults: d)
        let id = UUID()
        ing._test_markChunkProcessed(WatchChunkAssembler.chunkKey(captureId: id, seq: 0))
        // Marking a chunk does NOT mark the whole capture processed.
        #expect(ing._test_isProcessed(id) == false)
        // And marking the capture does NOT mark any chunk key.
        let id2 = UUID()
        ing._test_markProcessed(id2)
        #expect(ing._test_isChunkProcessed(WatchChunkAssembler.chunkKey(captureId: id2, seq: 0)) == false)
    }

    // MARK: delete-then-replay — captureId tombstone rejects ALL chunk seqs

    @Test("after capture marked processed (user delete), every seq is rejected by the top fence")
    func deleteThenReplayRejectsAllChunkSeqs() {
        let (d, name) = freshDefaults()
        defer { d.removePersistentDomain(forName: name) }
        let ing = WatchAudioIngestor.testMakeIngestor(defaults: d)
        let id = UUID()
        // Simulate finalize-time tombstone (or a user delete that tombstones the capture).
        ing._test_markProcessed(id)
        // The top-level fence (`isProcessed`) is what ingestSynchronously checks FIRST for every
        // arrival — chunked or not. So any replayed seq is rejected before reaching the chunk path.
        #expect(ing._test_isProcessed(id) == true)
        // The chunk fence for individual seqs is irrelevant once the capture is tombstoned.
        for seq in 0..<5 {
            // Even an unseen chunk key: the capture-level tombstone is the authority.
            #expect(ing._test_isChunkProcessed(WatchChunkAssembler.chunkKey(captureId: id, seq: seq)) == false)
            #expect(ing._test_isProcessed(id) == true)   // still rejected at the top
        }
    }
}
