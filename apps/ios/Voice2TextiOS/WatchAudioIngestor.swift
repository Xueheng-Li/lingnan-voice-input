import Foundation
#if os(iOS)
import UIKit
import os.log

/// iPhone-side ingest of a Watch capture file (channel = .voiceMemo this round).
///
/// Contract with `WCSessionDelegate.session(_:didReceive file:)`:
///   - `ingestSynchronously(...)` MUST run to completion inside the delegate
///     callback (the temp `file.fileURL` is reclaimed the moment the delegate
///     returns). It decodes metadata, dedups, mints a `.transcribing` memo,
///     persists `memo.json`, and MOVES the WAV into the memo dir as `audio.wav`.
///   - It then returns an opaque `IngestJob` whose `runASR()` the caller kicks
///     off as an async background task. ASR/network is NEVER done in the callback.
///
/// Background-woken correctness: no UI dependency. Only touches
/// VoiceMemoStorage / ASRService / NotificationCenter / ActiveRecordingRegistry,
/// all of which are launch-path-safe singletons.
final class WatchAudioIngestor {

    static let shared = WatchAudioIngestor()
    private init() {}

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchIngest")

    /// Result of the synchronous phase. `.skipped` = dedup/decode failure, no async work.
    /// `.created` carries everything `runASR()` needs.
    enum IngestOutcome {
        case skipped                          // duplicate or decode failure (temp already cleaned)
        case created(IngestJob)               // memo minted + wav moved; caller must runASR()
        case createdMeeting(MeetingIngestJob) // R6 — meeting minted + wav moved; caller must runMeetingASR()
        case chunk(ChunkIngestJob)            // R2 — progressive chunk staged; caller must runChunkASR()

        var isSkipped: Bool { if case .skipped = self { return true } else { return false } }
    }

    /// R2: deferred ASR phase for ONE progressive chunk (seq) of a multi-chunk capture.
    /// The meeting registry lock is acquired per-chunk for that chunk's ingest+ASR window; the
    /// per-(captureId,seq) chunk fence prevents a re-delivered seq from re-acquiring or double-appending.
    struct ChunkIngestJob {
        let meetingID: UUID
        let captureId: UUID
        let seq: Int
        let isFinal: Bool
        let chunkAudioURL: URL      // <meetingDir>/chunks/{seq}.wav
        let meetingDir: URL
        let duration: TimeInterval  // THIS chunk's duration (from metadata)
    }

    /// Opaque handle for the deferred ASR phase. Holds the registry lock token
    /// (the memo id) so the async task releases it in exactly one place.
    struct IngestJob {
        let memoID: UUID
        let audioURL: URL            // <memoDir>/audio.wav (already on disk)
        let captureId: UUID
    }

    /// R6: deferred multi-segment ASR phase for a Watch *meeting* capture.
    /// Holds the registry lock token (the meeting id) released in exactly one place.
    struct MeetingIngestJob {
        let meetingID: UUID
        let audioURL: URL          // <meetingDir>/recording.wav (already on disk)
        let captureId: UUID
        let duration: TimeInterval // from metadata; window math fallback if header unreadable
    }

    // MARK: - Phase 1 — synchronous (called INSIDE didReceive)

    /// Synchronous. Decode → route → dedup → mint memo → move WAV.
    /// MUST complete before `didReceive` returns. Never throws across the
    /// boundary; failures are logged + degrade to `.skipped`.
    func ingestSynchronously(tempFileURL: URL, metadata: [String: Any]) -> IngestOutcome {
        // 1. Decode envelope. captureId is the only fatal-missing field.
        guard let meta = WatchCaptureMetadata(metadata: metadata) else {
            log.error("ingest: undecodable metadata (no captureId); dropping temp file.")
            try? FileManager.default.removeItem(at: tempFileURL)   // nothing we can do
            return .skipped
        }

        // 1b. R8 dedup fence (second闸, in ADDITION to the per-channel "scan existing items" check):
        //     a captureId we have ALREADY processed is never rebuilt — even if the user later DELETED
        //     the resulting memo/meeting and the OS layer replayed the transfer. Honors the delete.
        if isProcessed(meta.captureId) {
            log.notice("ingest: already-processed captureId=\(meta.captureId.uuidString, privacy: .public); dropping temp.")
            try? FileManager.default.removeItem(at: tempFileURL)
            return .skipped
        }

        // 1c. R2 progressive-chunk route. A capture carrying `seq` is ONE chunk of a multi-chunk take.
        //     The per-captureId fence above already rejected any seq if the user deleted the capture
        //     (delete-then-replay): captureId in processed → every replayed seq is dropped, no rebuild.
        //     Only the meeting channel uses progressive chunking this round; a chunked .voiceMemo
        //     degrades to the single-file path (treated as a whole take) for safety.
        if let seq = meta.seq, meta.channel == .meeting {
            return ingestMeetingChunkSync(tempFileURL: tempFileURL, meta: meta, seq: seq)
        }

        // 2. Route by channel. nil-seq (legacy single-file) captures take the UNCHANGED path below.
        switch meta.channel {
        case .voiceMemo:
            return ingestVoiceMemoSync(tempFileURL: tempFileURL, meta: meta)
        case .meeting:
            return ingestMeetingSync(tempFileURL: tempFileURL, meta: meta)
        }
    }

    // MARK: VoiceMemo synchronous ingest

    private func ingestVoiceMemoSync(tempFileURL: URL, meta: WatchCaptureMetadata) -> IngestOutcome {
        let fm = FileManager.default

        // 2a. DEDUP — has a memo with this watchCaptureId already been ingested?
        if let existing = existingMemoID(forCaptureId: meta.captureId) {
            log.notice("ingest: duplicate captureId=\(meta.captureId.uuidString, privacy: .public) → memo \(existing.uuidString, privacy: .public); dropping temp.")
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // 2b. Mint a .transcribing memo with createdAt = recordedAt and the
        //     watchCaptureId stamped.
        let memo = VoiceMemo(
            watchCaptureId: meta.captureId,
            createdAt: meta.recordedAt,
            duration: meta.durationSeconds,
            status: .transcribing
        )

        // 2c. LOCK the id for the whole ingest+ASR window so neither
        //     recoverOrphans nor cleanupOrphans can reap it (Risk 3).
        ActiveRecordingRegistry.shared.registerMemo(memo.id)

        // 2d. Persist memo.json FIRST. A crash here leaves a .transcribing
        //     placeholder we can recover, never a stray wav with no memo.json.
        do {
            try VoiceMemoStorage.shared.saveMemo(memo)
        } catch {
            log.error("ingest: saveMemo failed: \(error.localizedDescription, privacy: .public)")
            ActiveRecordingRegistry.shared.unregisterMemo(memo.id)
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // 2e. MOVE the temp WAV into place as <memoDir>/audio.wav.
        let dest = VoiceMemoStorage.shared.audioOutputURL(for: memo)
        do {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            // moveItem is preferred (atomic same-volume rename), but the WCSession
            // temp file MAY live on a different volume → fall back to copy. Either
            // way the bytes are ours before didReceive returns.
            do { try fm.moveItem(at: tempFileURL, to: dest) }
            catch {
                try fm.copyItem(at: tempFileURL, to: dest)
                try? fm.removeItem(at: tempFileURL)
            }
        } catch {
            log.error("ingest: WAV move failed: \(error.localizedDescription, privacy: .public)")
            // .transcribing memo with no audio → mark .failed so it doesn't
            // masquerade as in-flight forever, release lock, drop temp.
            _ = try? VoiceMemoStorage.shared.updateMemo(id: memo.id) { $0.status = .failed }
            ActiveRecordingRegistry.shared.unregisterMemo(memo.id)
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // 2f. Stamp audioFileName so hasAudioFile / iCloud upload find it.
        _ = try? VoiceMemoStorage.shared.updateMemo(id: memo.id) { $0.audioFileName = "audio.wav" }

        // 2g. R8: mark the captureId processed AFTER the memo + WAV are durably on disk. A move-failure
        //     path above returns .skipped WITHOUT marking, so it can still be retried/rebuilt.
        markProcessed(meta.captureId)
        log.notice("ingest: created memo \(memo.id.uuidString, privacy: .public) for capture \(meta.captureId.uuidString, privacy: .public); WAV staged.")
        return .created(IngestJob(memoID: memo.id, audioURL: dest, captureId: meta.captureId))
    }

    // MARK: - Phase 2 — async ASR (background task)

    /// Run ASR for a staged job. Reads audio.wav from disk (temp URL is long
    /// gone), transcribes, fills rawTranscript, KEEPS status .transcribing
    /// (LLM summary/title = R7), posts .voiceMemoDidUpdate, releases the lock.
    func runASR(_ job: IngestJob) {
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "WatchIngestASR-\(job.captureId.uuidString)") {
            // Expiration handler: end the task; leave memo at .transcribing so
            // R7 retries. Lock released here too (process about to suspend).
            ActiveRecordingRegistry.shared.unregisterMemo(job.memoID)
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
        }

        Task.detached(priority: .utility) { [weak self] in
            defer {
                ActiveRecordingRegistry.shared.unregisterMemo(job.memoID)
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid
                }
            }
            guard let self else { return }

            // R1: chunk long memos into 30s windows + bounded(4) parallel ASR.
            // A single whole-file call times out (30s per-request budget) on long
            // takes; windowing + concurrency cuts wall-clock and survives long memos.
            guard let wavBytes = try? Data(contentsOf: job.audioURL),
                  let pcm = parsePCM16WAV(wavBytes) else {
                // Unreadable WAV: leave .transcribing so R7 reconciler owns the retry
                // (parity with the meeting path). Do NOT mark .failed (audio intact).
                self.log.error("ingest ASR unreadable WAV memo=\(job.memoID.uuidString, privacy: .public); leaving .transcribing for R7.")
                NotificationCenter.default.post(name: .voiceMemoDidUpdate, object: nil)
                return
            }

            let joined = await self.transcribeWholeOrdered(pcm)

            if joined.isEmpty {
                // Whole-file silence OR all-windows-failed → leave .transcribing so
                // R7 re-runs the chunked ASR (parity w/ today: a failed ASR also left
                // .transcribing). Do NOT fabricate an empty rawTranscript.
                self.log.error("ingest ASR empty memo=\(job.memoID.uuidString, privacy: .public): leaving .transcribing for R7.")
            } else {
                _ = try? VoiceMemoStorage.shared.updateMemo(id: job.memoID) { memo in
                    memo.rawTranscript = joined
                    // KEEP .transcribing — R7 reconciler does LLM summary/title
                    // then transitions to .completed.
                    memo.status = .transcribing
                }
                self.log.notice("ingest ASR ok memo=\(job.memoID.uuidString, privacy: .public) chars=\(joined.count)")
            }
            NotificationCenter.default.post(name: .voiceMemoDidUpdate, object: nil)
        }
    }

    // MARK: - R8 processed-id fence (delete-then-replay protection)

    /// UserDefaults key holding the ordered list of captureId.uuidString we have already processed.
    /// Survives relaunch; ordered oldest→newest so the cap prunes the oldest.
    /// `internal` (R3) so `@testable import` can assert the persisted array directly.
    static let processedKey = "watch.ingest.processedCaptureIds"
    /// Bound growth: keep the most-recent N. Far above any plausible personal backlog; the fence's
    /// job is to reject a *recent* replay, not to remember forever.
    /// `internal` (R3) so tests can reference the cap.
    static let processedCap = 2000

    /// Injectable store so unit tests can use an isolated `UserDefaults(suiteName:)`.
    var processedDefaults: UserDefaults = .standard

    /// Pure: append `id` (no-op if already present) then prune to the most-recent `cap`,
    /// preserving oldest→newest order. Extracted (R3) as the unit-tested surface of the dedup fence.
    static func prunedProcessedList(_ existing: [String], adding id: String, cap: Int) -> [String] {
        guard !existing.contains(id) else { return existing }
        var arr = existing
        arr.append(id)
        if arr.count > cap { arr.removeFirst(arr.count - cap) }
        return arr
    }

    private func isProcessed(_ captureId: UUID) -> Bool {
        let arr = processedDefaults.stringArray(forKey: Self.processedKey) ?? []
        return arr.contains(captureId.uuidString)
    }

    private func markProcessed(_ captureId: UUID) {
        let arr = processedDefaults.stringArray(forKey: Self.processedKey) ?? []
        let next = Self.prunedProcessedList(arr, adding: captureId.uuidString, cap: Self.processedCap)
        if next.count != arr.count { processedDefaults.set(next, forKey: Self.processedKey) }
    }

    // MARK: - R2 per-(captureId,seq) chunk fence (ADDITIVE — layered on top of the per-captureId fence)

    /// UserDefaults key holding the ordered list of `"{captureId}#{seq}"` chunk keys already committed.
    /// SEPARATE from `processedKey`: this only stops the SAME chunk (a re-delivered seq) from being
    /// appended twice. The per-captureId `processedKey` fence stays the delete-then-replay authority
    /// over the WHOLE capture (a deleted+replayed capture is rejected at the top of `ingestSynchronously`
    /// once its captureId is marked processed — which a chunked capture does at finalization).
    static let processedChunkKey = "watch.ingest.processedChunkKeys"
    static let processedChunkCap = 20_000   // far above any plausible chunk backlog

    private func isChunkProcessed(_ key: String) -> Bool {
        let arr = processedDefaults.stringArray(forKey: Self.processedChunkKey) ?? []
        return arr.contains(key)
    }

    private func markChunkProcessed(_ key: String) {
        let arr = processedDefaults.stringArray(forKey: Self.processedChunkKey) ?? []
        let next = Self.prunedProcessedList(arr, adding: key, cap: Self.processedChunkCap)
        if next.count != arr.count { processedDefaults.set(next, forKey: Self.processedChunkKey) }
    }

    #if DEBUG
    /// Test seam (R3): a fresh ingestor wired to an isolated `UserDefaults` suite. Never used in
    /// production (`WatchAudioIngestor.shared` keeps `.standard`).
    static func testMakeIngestor(defaults: UserDefaults) -> WatchAudioIngestor {
        let ing = WatchAudioIngestor()      // private init reachable in-type
        ing.processedDefaults = defaults
        return ing
    }
    /// Test seam (R3): expose the two private fence methods for the thin wiring tests.
    func _test_markProcessed(_ id: UUID) { markProcessed(id) }
    func _test_isProcessed(_ id: UUID) -> Bool { isProcessed(id) }
    /// Test seam (R2): expose the chunk fence for unit tests.
    func _test_markChunkProcessed(_ key: String) { markChunkProcessed(key) }
    func _test_isChunkProcessed(_ key: String) -> Bool { isChunkProcessed(key) }
    #endif

    // MARK: - Dedup lookup

    /// Scan persisted memos for one already carrying this watchCaptureId.
    /// Source of truth = the memo.json files themselves (survives relaunch,
    /// no separate index to keep coherent). O(n); runs once per incoming transfer.
    private func existingMemoID(forCaptureId captureId: UUID) -> UUID? {
        VoiceMemoStorage.shared.loadAllMemos()
            .first { $0.watchCaptureId == captureId }?
            .id
    }

    // MARK: - R6 Meeting synchronous ingest

    /// Synchronous phase for a Watch *meeting* capture. Mirrors `ingestVoiceMemoSync`:
    /// dedup → mint `.transcribing` Meeting → lock id → persist meeting.json FIRST →
    /// MOVE the WAV into <meetingDir>/recording.wav → stamp audioFileName. Returns a
    /// `.createdMeeting` job the caller hands to `runMeetingASR`.
    private func ingestMeetingSync(tempFileURL: URL, meta: WatchCaptureMetadata) -> IngestOutcome {
        let fm = FileManager.default

        // (a) DEDUP by watchCaptureId across persisted meeting.json files.
        if let existing = existingMeetingID(forCaptureId: meta.captureId) {
            log.notice("ingest(meeting): dup capture=\(meta.captureId.uuidString, privacy: .public) → meeting \(existing.uuidString, privacy: .public); drop temp.")
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // (b) MINT a .transcribing Meeting. createdAt = recordedAt, duration from metadata,
        //     watchCaptureId stamped, segments empty, no summary, mic-only (no speakers).
        let meeting = Meeting(
            watchCaptureId: meta.captureId,
            createdAt: meta.recordedAt,
            duration: meta.durationSeconds,
            status: .transcribing
        )

        // (c) LOCK the id for the whole ingest+ASR window. recoverOrphans (after the R6
        //     F2 patch) and cleanupOrphans both honor this → no reaping mid-ingest.
        ActiveRecordingRegistry.shared.registerMeeting(meeting.id)

        // (d) Persist meeting.json FIRST. Crash here = a recoverable .transcribing orphan,
        //     never a stray wav with no meeting.json.
        do {
            try MeetingStorage.shared.saveMeeting(meeting)
        } catch {
            log.error("ingest(meeting): saveMeeting failed: \(error.localizedDescription, privacy: .public)")
            ActiveRecordingRegistry.shared.unregisterMeeting(meeting.id)
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // (e) MOVE temp WAV into <meetingDir>/recording.wav (move → copy fallback for
        //     cross-volume WCSession temp, same as the voiceMemo path).
        let dest = MeetingStorage.shared.recordingFileURL(for: meeting)   // .../recording.wav
        do {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            do { try fm.moveItem(at: tempFileURL, to: dest) }
            catch {
                try fm.copyItem(at: tempFileURL, to: dest)
                try? fm.removeItem(at: tempFileURL)
            }
        } catch {
            log.error("ingest(meeting): WAV move failed: \(error.localizedDescription, privacy: .public)")
            MeetingStorage.shared.updateMeeting(id: meeting.id) { $0.status = .failed }
            ActiveRecordingRegistry.shared.unregisterMeeting(meeting.id)
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // (f) Stamp audioFileName so audioFileURL / iCloud find it; post first update so the
        //     row appears immediately as 转写中.
        MeetingStorage.shared.updateMeeting(id: meeting.id) { $0.audioFileName = "recording.wav" }
        NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)

        // R8: mark processed AFTER the meeting + WAV are durably staged (move-failure path returns
        // .skipped WITHOUT marking → still retryable).
        markProcessed(meta.captureId)
        log.notice("ingest(meeting): created \(meeting.id.uuidString, privacy: .public) cap=\(meta.captureId.uuidString, privacy: .public); WAV staged.")
        return .createdMeeting(MeetingIngestJob(
            meetingID: meeting.id, audioURL: dest,
            captureId: meta.captureId, duration: meta.durationSeconds))
    }

    /// Scan persisted meetings for one already carrying this watchCaptureId.
    /// Source of truth = the meeting.json files (survives relaunch; no side index).
    private func existingMeetingID(forCaptureId captureId: UUID) -> UUID? {
        MeetingStorage.shared.loadAllMeetings()
            .first { $0.watchCaptureId == captureId }?
            .id
    }

    // MARK: - R2 progressive multi-chunk meeting ingest (ADDITIVE)

    private let chunkStore = WatchChunkStore()

    /// Synchronous phase for ONE progressive chunk (seq) of a meeting capture. Mirrors the single-file
    /// meeting mint, but:
    ///   - seq 0 → MINT a `.transcribing` Meeting (same mint+save-json-FIRST order as single-file);
    ///   - seq > 0 → find the SAME meeting by captureId and append this chunk to it.
    /// Either way the chunk WAV is MOVED synchronously into `<meetingDir>/chunks/{seq}.wav` and the
    /// chunk ledger records the arrival. Returns a `.chunk` job the caller runs ASR on.
    private func ingestMeetingChunkSync(tempFileURL: URL, meta: WatchCaptureMetadata, seq: Int) -> IngestOutcome {
        let fm = FileManager.default
        let captureId = meta.captureId

        // (a) Per-(captureId,seq) chunk fence: a re-delivered SAME chunk is dropped (no double-append).
        let key = WatchChunkAssembler.chunkKey(captureId: captureId, seq: seq)
        if isChunkProcessed(key) {
            log.notice("ingest(chunk): already-processed \(key, privacy: .public); dropping temp.")
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // (b) Resolve / mint the parent meeting. seq 0 mints; later seqs MUST find the existing one.
        let meetingID: UUID
        if let existing = existingMeetingID(forCaptureId: captureId) {
            meetingID = existing
        } else if seq == 0 {
            let meeting = Meeting(
                watchCaptureId: captureId,
                createdAt: meta.recordedAt,
                duration: meta.durationSeconds,     // refined as later chunks arrive
                status: .transcribing)
            ActiveRecordingRegistry.shared.registerMeeting(meeting.id)
            do {
                try MeetingStorage.shared.saveMeeting(meeting)   // persist meeting.json FIRST
            } catch {
                log.error("ingest(chunk): mint saveMeeting failed: \(error.localizedDescription, privacy: .public)")
                ActiveRecordingRegistry.shared.unregisterMeeting(meeting.id)
                try? fm.removeItem(at: tempFileURL)
                return .skipped
            }
            ActiveRecordingRegistry.shared.unregisterMeeting(meeting.id)   // re-acquired by runChunkASR
            meetingID = meeting.id
            NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
            log.notice("ingest(chunk): minted meeting \(meeting.id.uuidString, privacy: .public) cap=\(captureId.uuidString, privacy: .public)")
        } else {
            // A non-zero seq arrived before seq 0 minted the meeting (out-of-order first delivery).
            // Drop THIS chunk's temp but keep it un-fenced so a later re-delivery (after seq 0 mints)
            // can still attach it. The reconciler / re-flush handles the eventual ordering.
            log.notice("ingest(chunk): seq \(seq) before mint (no meeting yet) cap=\(captureId.uuidString, privacy: .public); deferring.")
            try? fm.removeItem(at: tempFileURL)
            return .skipped
        }

        // (c) Resolve the meeting dir + chunks/ subdir; MOVE the chunk WAV in synchronously.
        guard let meeting = MeetingStorage.shared.loadMeeting(id: meetingID) else {
            try? fm.removeItem(at: tempFileURL); return .skipped
        }
        let meetingDir = MeetingStorage.shared.meetingDirectory(for: meeting)
        let dest = chunkStore.chunkWAVURL(meetingDir: meetingDir, seq: seq)
        do {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            do { try fm.moveItem(at: tempFileURL, to: dest) }
            catch {
                try fm.copyItem(at: tempFileURL, to: dest)
                try? fm.removeItem(at: tempFileURL)
            }
        } catch {
            log.error("ingest(chunk): WAV move failed: \(error.localizedDescription, privacy: .public)")
            try? fm.removeItem(at: tempFileURL)
            return .skipped   // un-fenced → retryable on re-delivery
        }

        // (d) Record arrival in the ledger (duration + final flag). Do NOT fence the chunk yet — the
        //     fence is set only AFTER ASR commits its segments (so a move-only crash is retryable).
        let isFinal = meta.isFinal ?? false
        _ = chunkStore.recordArrival(meetingDir: meetingDir, captureId: captureId,
                                     seq: seq, duration: meta.durationSeconds, isFinal: isFinal)

        log.notice("ingest(chunk): staged seq=\(seq) final=\(isFinal) meeting=\(meetingID.uuidString, privacy: .public)")
        return .chunk(ChunkIngestJob(
            meetingID: meetingID, captureId: captureId, seq: seq, isFinal: isFinal,
            chunkAudioURL: dest, meetingDir: meetingDir, duration: meta.durationSeconds))
    }

    /// Async ASR for ONE staged chunk. Transcribes via the SAME bounded(4) parallel core, then appends
    /// the chunk's segments at a GLOBAL gap-free index (continuation of the running kept-count) with
    /// timestamps shifted by Σ prior chunk durations. On the final-and-contiguous chunk, leaves the
    /// meeting `.transcribing` for the reconciler to summarize (parity with single-file meeting).
    func runChunkASR(_ job: ChunkIngestJob) {
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "WatchChunkASR-\(job.captureId.uuidString)-\(job.seq)") {
            ActiveRecordingRegistry.shared.unregisterMeeting(job.meetingID)
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
        }
        ActiveRecordingRegistry.shared.registerMeeting(job.meetingID)

        Task.detached(priority: .utility) { [weak self] in
            defer {
                ActiveRecordingRegistry.shared.unregisterMeeting(job.meetingID)
                if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
            }
            guard let self else { return }

            guard let wavBytes = try? Data(contentsOf: job.chunkAudioURL),
                  let pcm = parsePCM16WAV(wavBytes) else {
                // Unreadable chunk → leave it un-fenced (retryable by reconciler); audio intact on disk.
                self.log.error("ingest(chunk): unreadable WAV seq=\(job.seq) meeting=\(job.meetingID.uuidString, privacy: .public).")
                NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
                return
            }

            // 1) Transcribe THIS chunk into chunk-local gap-free segments (0..k-1) — STILL parallel.
            let localSegs = await self.transcribeWindows(pcm)

            // 2) R3: hand (seq, localSegs, duration) to the ordered-commit coordinator. It is the
            //    SINGLE writer of global indices for this meeting: chunks transcribe in parallel but
            //    COMMIT strictly in ascending seq, so two concurrent runChunkASR can no longer read the
            //    same stale `priorCount` and collide. The coordinator buffers an out-of-order seq until
            //    its predecessors commit, then returns the globalized contiguous prefix. Reseeds from
            //    persisted segments + ledger on first touch (relaunch / reconciler) → idempotent.
            let globalSegs = await ChunkCommitCoordinator.shared.commit(
                meetingID: job.meetingID, seq: job.seq, localSegs: localSegs,
                chunkDuration: job.duration, meetingDir: job.meetingDir, captureId: job.captureId)

            if !globalSegs.isEmpty {
                MeetingStorage.shared.appendSegments(globalSegs, to: job.meetingID)   // index-dedup safety net
                NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
            }

            // 3) Mark this chunk committed: per-(captureId,seq) fence + ledger transcribed set.
            //    (The ledger transcribed set is what the coordinator's reseed reads after relaunch.)
            self.markChunkProcessed(WatchChunkAssembler.chunkKey(captureId: job.captureId, seq: job.seq))
            self.chunkStore.markTranscribed(meetingDir: job.meetingDir, captureId: job.captureId, seq: job.seq)

            // 4) Finalization: if the final chunk has arrived AND 0...max are all present, mark the
            //    whole capture processed (delete-then-replay tombstone) and leave .transcribing for R7.
            let after = self.chunkStore.loadState(meetingDir: job.meetingDir, captureId: job.captureId)
            if WatchChunkAssembler.isReadyToFinalize(presentSeqs: after.presentSeqs, finalSeq: after.finalSeq) {
                self.markProcessed(job.captureId)   // whole capture now tombstoned for replay-after-delete
                self.log.notice("ingest(chunk): capture finalized cap=\(job.captureId.uuidString, privacy: .public) segs=\(after.transcribedSeqs.count)")
            }
            NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
        }
    }

    // MARK: - R6 Meeting async ASR (background task)

    private static let windowSeconds = 30.0
    private static let windowSamples = 30 * 16_000   // 480_000 samples @16k

    /// Run multi-segment ASR for a staged meeting job. Reads recording.wav from disk,
    /// slices into fixed 30s windows, transcribes each (1 retry), appends non-empty
    /// segments incrementally (per-window persistence survives a bg-expiry kill mid-loop),
    /// keeps `.transcribing` (summary/title = R7). All-empty → `.failed` (audio kept).
    func runMeetingASR(_ job: MeetingIngestJob) {
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "WatchMeetingASR-\(job.captureId.uuidString)") {
            // Expiry: leave .transcribing for R7; release lock (process about to suspend).
            ActiveRecordingRegistry.shared.unregisterMeeting(job.meetingID)
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
        }

        Task.detached(priority: .utility) { [weak self] in
            defer {
                ActiveRecordingRegistry.shared.unregisterMeeting(job.meetingID)
                if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
            }
            guard let self else { return }

            guard let wavBytes = try? Data(contentsOf: job.audioURL),
                  let pcm = parsePCM16WAV(wavBytes) else {
                // Unreadable/corrupt beyond salvage: audio is intact on disk; leave .transcribing
                // so R7 reconciler owns the retry. Do NOT mark .failed (audio is recoverable).
                self.log.error("ingest(meeting): unreadable WAV meeting=\(job.meetingID.uuidString, privacy: .public); leaving .transcribing for R7.")
                NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
                return
            }

            // R1: bounded(4) parallel ASR with ORDERED-COMMIT incremental persistence.
            // Windows complete out of order but each non-empty window's segment is
            // appendSegments-persisted strictly in ascending window index as the
            // contiguous ready-prefix advances — preserving per-window crash safety
            // (a bg-kill keeps a gap-free prefix on disk) AND gap-free `keptIndex`.
            let total = pcm.samples.count
            let durationSec = total > 0 ? Double(total) / 16_000.0 : job.duration
            let win = Self.windowSamples
            let n = total > 0 ? (total + win - 1) / win : 0

            let committed = await self.transcribeWindowsConcurrent(
                windowCount: n,
                makeWAV: { i in
                    let lo = i * win
                    let hi = min((i + 1) * win, total)
                    return pcm16WAV(samples: pcm.samples[lo..<hi])   // ArraySlice = zero-copy view
                },
                windowTimes: { i in
                    (Double(i) * Self.windowSeconds,
                     min(Double(i + 1) * Self.windowSeconds, durationSec))
                },
                onCommit: { seg in
                    // index = gap-free keptIndex assigned at the commit point (deterministic).
                    MeetingStorage.shared.appendSegments([seg], to: job.meetingID)
                    NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
                }
            )

            if committed == 0 {
                // Empty capture (silence / mic-denied / all-windows-failed): terminal
                // .failed but KEEP the audio. (Identical to today's all-empty rule; an
                // all-network-fail meeting is still re-picked by the reconciler via
                // meetingPending(segments.isEmpty && hasAudio) → recovers.)
                MeetingStorage.shared.updateMeeting(id: job.meetingID) { $0.status = .failed }
                self.log.notice("ingest(meeting): empty transcript meeting=\(job.meetingID.uuidString, privacy: .public) → .failed (audio kept).")
            } else {
                // KEEP .transcribing — R7 reconciler does LLM summary + title → .completed.
                self.log.notice("ingest(meeting) ASR done meeting=\(job.meetingID.uuidString, privacy: .public) segs=\(committed)")
            }
            NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
        }
    }

    // MARK: - R1 shared parallel transcription core

    /// Max simultaneous in-flight ASR requests (mirrors macOS `MeetingTranscriber.maxConcurrent`).
    private static let maxConcurrentASR = 4
    /// Per-chunk retry count (2 retries → 3 attempts; upgrades the watch path from 1 retry to
    /// match macOS `MeetingTranscriber`).
    private static let asrRetries = 2

    /// Bounded-concurrency, ordered-commit parallel window transcriber — the single shared core
    /// used by `runMeetingASR`, `runASR` (voiceMemo), and the pure `transcribeWindows` test seam.
    ///
    /// - windows complete OUT OF ORDER (a sliding window of `maxConcurrentASR` tasks);
    /// - results land in an actor (`WindowResultCollector`) keyed by absolute window index `i`;
    /// - `onCommit` is invoked **exactly once per NON-EMPTY window, strictly in ascending `i`**,
    ///   as the contiguous ready-prefix advances. Each committed segment carries a **gap-free
    ///   `index` (0..k-1)** assigned deterministically AT THE COMMIT POINT (all lower-index
    ///   windows are resolved by then, so the kept-count is known exactly — byte-equivalent to the
    ///   old serial `keptIndex`). Empty / all-retries-failed windows advance the pointer but
    ///   consume NO `index` and trigger NO `onCommit` (the drop-empty rule).
    ///
    /// - makeWAV: lazily builds the per-window WAV INSIDE each task (≤4 coexist → bounded memory).
    /// - windowTimes: (start,end) for window `i`, derived from the ORIGINAL ordinal `i`.
    /// - onWindowFinished: ADDITIVE progress hook (default nil = zero behavior change). Invoked once
    ///   per window as it finishes — INCLUDING empty / all-retries-failed windows — with the running
    ///   count of finished windows (1...n). Silence-heavy recordings therefore still show progress
    ///   (onCommit alone would stall on empty windows). Ordering across threads follows completion,
    ///   not window index; the count itself is monotonic (actor-assigned).
    /// - Returns the count of committed (non-empty, gap-free) segments.
    @discardableResult
    func transcribeWindowsConcurrent(
        windowCount n: Int,
        makeWAV: @Sendable @escaping (Int) -> Data,
        windowTimes: @Sendable @escaping (Int) -> (start: TimeInterval, end: TimeInterval),
        onCommit: @Sendable @escaping (TranscriptSegment) -> Void,
        onWindowFinished: (@Sendable (Int) -> Void)? = nil,
        transcribe: @Sendable @escaping (Data) async throws -> String = ASRService.transcribe
    ) async -> Int {
        guard n > 0 else { return 0 }
        let collector = WindowResultCollector(total: n)

        await withTaskGroup(of: Void.self) { group in   // non-throwing: per-window retry swallows errors
            var next = 0
            func spawn(_ i: Int) {
                group.addTask {
                    let wav = makeWAV(i)
                    let text = await Self.transcribeChunkRetrying(wav, transcribe: transcribe)  // nil on all-fail
                    let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let outcome: WindowResultCollector.Outcome
                    if trimmed.isEmpty {
                        outcome = .empty                  // empty OR all-retries-failed → gap (no index)
                    } else {
                        let t = windowTimes(i)
                        outcome = .text(originalIndex: i, startTime: t.start, endTime: t.end, text: trimmed)
                    }
                    // Hand to the actor; it returns the committable prefix as gap-free segments.
                    let result = await collector.complete(i, outcome)
                    for seg in result.flush { onCommit(seg) }    // ordered, per-window
                    onWindowFinished?(result.finishedCount)      // progress incl. empty windows
                }
            }
            for _ in 0..<min(Self.maxConcurrentASR, n) { spawn(next); next += 1 }
            for await _ in group {
                if next < n { spawn(next); next += 1 }    // keep ≤ maxConcurrentASR in flight
            }
        }
        return await collector.committedKeptCount
    }

    /// Per-chunk retry with exponential backoff (1s, 2s). Errors swallowed → `nil` on exhaustion.
    /// (Matches macOS `MeetingTranscriber.transcribeChunk`: 2 retries, `2^attempt` s backoff.)
    private static func transcribeChunkRetrying(
        _ wav: Data,
        transcribe: @Sendable (Data) async throws -> String
    ) async -> String? {
        for attempt in 0...asrRetries {
            do { return try await transcribe(wav) }
            catch {
                if attempt < asrRetries {
                    try? await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
                }
            }
        }
        return nil
    }

    /// Pure, injectable variant of the window transcriber: PCM16 → ordered [TranscriptSegment].
    /// Drops empty-text windows and renumbers kept windows to a **gap-free 0..k-1 `index`**.
    /// `transcribe` is injectable so unit tests can stub ASR (no network) and inject variable
    /// latency to exercise out-of-order completion. Production `runMeetingASR` and `runASR` share
    /// the SAME `transcribeWindowsConcurrent` core, so this seam stays algorithmically identical.
    func transcribeWindows(
        _ wav: PCM16WAV,
        transcribe: @Sendable @escaping (Data) async throws -> String = ASRService.transcribe
    ) async -> [TranscriptSegment] {
        let total = wav.samples.count
        guard total > 0 else { return [] }
        let durationSec = Double(total) / 16_000.0
        let win = Self.windowSamples
        let n = (total + win - 1) / win
        let samples = wav.samples

        let sink = OrderedSegmentSink()
        _ = await transcribeWindowsConcurrent(
            windowCount: n,
            makeWAV: { i in
                let lo = i * win
                let hi = min((i + 1) * win, total)
                return pcm16WAV(samples: samples[lo..<hi])
            },
            windowTimes: { i in
                (Double(i) * Self.windowSeconds,
                 min(Double(i + 1) * Self.windowSeconds, durationSec))
            },
            onCommit: { seg in sink.append(seg) },
            transcribe: transcribe
        )
        return sink.segments()
    }

    /// Pure, injectable whole-recording transcriber for the voiceMemo path: PCM16 → ordered text.
    /// Chunks into the SAME 30s windows + bounded(4) parallel core, then joins committed (non-empty)
    /// windows in ascending order with "\n". Empty windows are never committed → no blank lines.
    func transcribeWholeOrdered(
        _ wav: PCM16WAV,
        transcribe: @Sendable @escaping (Data) async throws -> String = ASRService.transcribe
    ) async -> String {
        let total = wav.samples.count
        guard total > 0 else { return "" }
        let win = Self.windowSamples
        let n = (total + win - 1) / win
        let samples = wav.samples

        let textBox = OrderedTextAccumulator()
        _ = await transcribeWindowsConcurrent(
            windowCount: n,
            makeWAV: { i in
                let lo = i * win
                let hi = min((i + 1) * win, total)
                return pcm16WAV(samples: samples[lo..<hi])
            },
            windowTimes: { _ in (0, 0) },     // unused for memo
            onCommit: { seg in textBox.append(seg.text) },
            transcribe: transcribe
        )
        return textBox.joined()
    }
}

// MARK: - R1 ordered-commit collector + accumulators

/// Actor: ordered-commit gate. Records each window's outcome keyed by absolute ordinal `i`,
/// advances a sliding `committed` pointer over the contiguous ready-prefix, and releases the
/// newly-committable NON-EMPTY windows as `TranscriptSegment`s carrying a **gap-free `index`
/// (0..k-1)** assigned at the commit point. The actor IS the synchronization for the gap-free
/// counter — no external lock, no data race.
private actor WindowResultCollector {
    enum Outcome {
        case text(originalIndex: Int, startTime: TimeInterval, endTime: TimeInterval, text: String)
        case empty   // empty/whitespace OR all-retries-failed → drop (consumes no gap-free index)
    }
    private var results: [Int: Outcome] = [:]
    private var committed = 0          // next ABSOLUTE window index awaiting commit
    private var keptIndex = 0          // next GAP-FREE index to assign to a kept window
    private var finished = 0           // count of windows that have COMPLETED (any outcome)
    private let total: Int
    private(set) var committedKeptCount = 0
    init(total: Int) { self.total = total }

    /// Record window `i`, return the newly-committable segments (gap-free index) in ascending order
    /// plus the monotonic finished-window count (progress incl. empty windows).
    func complete(_ i: Int, _ outcome: Outcome) -> (flush: [TranscriptSegment], finishedCount: Int) {
        results[i] = outcome
        finished += 1
        var flush: [TranscriptSegment] = []
        while committed < total, let o = results[committed] {
            if case let .text(_, start, end, text) = o {
                flush.append(TranscriptSegment(
                    index: keptIndex, startTime: start, endTime: end, text: text, speaker: nil))
                keptIndex += 1
                committedKeptCount += 1
            }
            results.removeValue(forKey: committed)   // free the WAV-derived outcome promptly
            committed += 1
        }
        return (flush, finished)
    }
}

/// Lock-guarded ordered text accumulator for the voiceMemo join. `onCommit` already fires in
/// ascending order; the lock is belt-and-suspenders thread safety (storage threads).
private final class OrderedTextAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []
    func append(_ s: String) { lock.lock(); parts.append(s); lock.unlock() }
    func joined() -> String { lock.lock(); defer { lock.unlock() }; return parts.joined(separator: "\n") }
}

/// Lock-guarded ordered segment sink for the pure `transcribeWindows` test seam.
private final class OrderedSegmentSink: @unchecked Sendable {
    private let lock = NSLock()
    private var segs: [TranscriptSegment] = []
    func append(_ s: TranscriptSegment) { lock.lock(); segs.append(s); lock.unlock() }
    func segments() -> [TranscriptSegment] { lock.lock(); defer { lock.unlock() }; return segs }
}
#endif
