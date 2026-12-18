import Foundation
#if os(iOS)
import os.log

/// R7 deferred-AI reconciler. Scans persisted storage for **Watch-origin**
/// (`watchCaptureId != nil`) memos/meetings that ingest (R5/R6) left at
/// `.transcribing`/`.failed` without the LLM step, and advances them to
/// `.completed`. The front-end 兜底: guarantees every Watch capture eventually
/// reaches `.completed` even if no BGProcessingTask ever fires.
///
/// Safe to call repeatedly (idempotent). Never double-summarizes. Never
/// fabricates a broken `.completed` (LLM/ASR failure → item stays retryable).
/// Honors `ActiveRecordingRegistry` locks (won't touch an item ingest owns).
/// Honors `Task` cancellation (stops between items / between phases when the
/// app leaves foreground), but any item it is mid-writing is left consistent.
actor WatchIngestReconciler {

    static let shared = WatchIngestReconciler()
    private init() {}

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchReconcile")

    /// Reconciler-owned in-flight guard. Separate from ActiveRecordingRegistry
    /// so concurrent reconcile runs (scenePhase + BGTask) never double-process
    /// the *same* item, while still cooperating with ingest's registry locks.
    private var inFlight: Set<UUID> = []

    /// True while a reconcile pass is running (for the BGTask handler / caller
    /// to avoid stacking passes). Actor isolation makes this read-after-await safe.
    private(set) var isRunning = false

    // MARK: - Entry point

    /// Scan + advance all pending Watch-origin items. Returns the number of
    /// items it *attempted* (for logging / scheduling decisions). Cancellation-aware.
    ///
    /// `onChunkProgress`（INT-P2-5，可选、默认 nil = 零行为变化）：chunk backfill 的
    /// chunk 粒度进度回调 `(meetingID, done, total)`——手动恢复（MeetingRecoveryModel
    /// 的 chunked 委托路径）用它把「正在处理手表分段…」升级为确定进度。回调在 actor
    /// 上下文触发，接收方自行 hop MainActor 并按 meetingID 过滤。
    @discardableResult
    func reconcile(
        onChunkProgress: (@Sendable (_ meetingID: UUID, _ done: Int, _ total: Int) -> Void)? = nil
    ) async -> Int {
        guard !isRunning else { return 0 }     // single pass at a time per actor
        isRunning = true
        defer { isRunning = false }

        // Snapshot storage ONCE (loadAll* is O(n) disk scan). Re-filter against
        // live status inside each advance (storage is the source of truth on write).
        let memos = VoiceMemoStorage.shared.loadAllMemos()
            .filter(Self.voiceMemoPending)
            .sorted { $0.createdAt < $1.createdAt }      // oldest first
        let meetings = MeetingStorage.shared.loadAllMeetings()
            .filter(Self.meetingPending)
            .sorted { $0.createdAt < $1.createdAt }      // oldest first
        var attempted = 0

        for memo in memos {
            if Task.isCancelled { break }                 // app left foreground
            guard claim(memo: memo.id) else { continue }
            await advanceVoiceMemo(id: memo.id)
            release(memo: memo.id)
            attempted += 1
        }
        for meeting in meetings {
            if Task.isCancelled { break }
            guard claim(meeting: meeting.id) else { continue }
            await advanceMeeting(id: meeting.id, onChunkProgress: onChunkProgress)
            release(meeting: meeting.id)
            attempted += 1
        }
        log.notice("reconcile pass done: attempted=\(attempted)")
        return attempted
    }

    // MARK: - Selection predicates (pure, nonisolated so the scheduler can reuse them)

    /// VoiceMemo: pending iff watch-origin AND not-yet-completed AND some advance is possible.
    nonisolated static func voiceMemoPending(_ m: VoiceMemo) -> Bool {
        guard m.watchCaptureId != nil else { return false }          // watch-origin ONLY
        guard m.status == .transcribing || m.status == .failed else { return false }
        let raw = m.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let org = (m.organizedContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Advanceable if: (a) no transcript yet but audio exists (resume ASR), OR
        //                 (b) transcript present but not organized (resume LLM).
        let needsASR = raw.isEmpty && VoiceMemoStorage.shared.hasAudioFile(for: m)
        let needsLLM = !raw.isEmpty && org.isEmpty
        return needsASR || needsLLM
    }

    /// Meeting: pending iff watch-origin AND not-yet-completed AND advanceable.
    nonisolated static func meetingPending(_ m: Meeting) -> Bool {
        guard m.watchCaptureId != nil else { return false }          // watch-origin ONLY
        guard m.status == .transcribing || m.status == .failed else { return false }
        let hasAudio = MeetingStorage.shared.audioFileURL(for: m) != nil
        let covered = m.segments.map(\.endTime).max() ?? 0
        let segmentsIncomplete = hasAudio
            && (m.segments.isEmpty || (m.duration - covered) > MeetingRecoveryEngine.coverageTolerance)
        let needsSummary = !m.segments.isEmpty && m.summary == nil
        // R2: a progressive (multi-chunk) capture has no single recording.wav; instead it has on-disk
        // chunk WAVs under <meetingDir>/chunks/. If any present chunk hasn't been transcribed yet, the
        // meeting is advanceable (backfill that chunk). Idempotent — already-transcribed seqs are skipped.
        let hasUntranscribedChunks = chunkBackfillNeeded(for: m)
        return segmentsIncomplete || needsSummary || hasUntranscribedChunks
    }

    /// Pure-ish helper (storage read only): does this meeting have on-disk chunks awaiting ASR?
    nonisolated static func chunkBackfillNeeded(for m: Meeting) -> Bool {
        guard let captureId = m.watchCaptureId else { return false }
        let store = WatchChunkStore()
        let dir = MeetingStorage.shared.meetingDirectory(for: m)
        let state = store.loadState(meetingDir: dir, captureId: captureId)
        // Any present chunk seq not yet in the transcribed set → backfill candidate.
        return !state.presentSeqs.subtracting(state.transcribedSeqs).isEmpty
    }

    /// Pure helper (test seam): is a meeting's transcript coverage complete?
    /// 容差单一来源 `MeetingRecoveryEngine.coverageTolerance`——assess（判定入口）与
    /// converge（收敛出口）永远同值，杜绝「按钮说不完整、一跑就 done」的双源漂移。
    nonisolated static func meetingCoverageComplete(duration: TimeInterval, segments: [TranscriptSegment]) -> Bool {
        let covered = segments.map(\.endTime).max() ?? 0
        return !segments.isEmpty && (duration - covered) <= MeetingRecoveryEngine.coverageTolerance
    }

    // MARK: - Per-item claim / release (idempotency)

    /// Try to claim a memo for advancing. Fails if ingest / manual recovery owns it OR
    /// another reconcile pass already claimed it. Caller MUST `release` on every path.
    /// `inFlight` 先查（actor 私有状态，无竞态）；registry 走原子 test-and-set —— 消灭旧
    /// check-then-register 与手动恢复（tryRegisterMeeting）之间的微秒级双跑窗口。
    /// 语义保持：已被注册 → false → 跳过该条目。
    private func claim(memo id: UUID) -> Bool {
        if inFlight.contains(id) { return false }
        // Atomic take of the registry lock so re-ingest / recoverOrphans / manual
        // recovery treat it as in-flight while we mutate it.
        guard ActiveRecordingRegistry.shared.tryRegisterMemo(id) else { return false }
        inFlight.insert(id)
        return true
    }
    private func release(memo id: UUID) {
        ActiveRecordingRegistry.shared.unregisterMemo(id)
        inFlight.remove(id)
    }
    private func claim(meeting id: UUID) -> Bool {
        if inFlight.contains(id) { return false }
        guard ActiveRecordingRegistry.shared.tryRegisterMeeting(id) else { return false }
        inFlight.insert(id)
        return true
    }
    private func release(meeting id: UUID) {
        ActiveRecordingRegistry.shared.unregisterMeeting(id)
        inFlight.remove(id)
    }

    // MARK: - Advance one VoiceMemo

    private func advanceVoiceMemo(id: UUID) async {
        // Re-load fresh under the claim (status may have changed since the snapshot).
        guard let m = VoiceMemoStorage.shared.loadMemo(id: id), m.watchCaptureId != nil else { return }
        let raw = m.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)

        // PHASE A — ASR backfill (R5 ingest failed/expired before filling rawTranscript).
        // R1: chunk via the SAME 30s-window bounded(4) parallel core as ingest so long
        // memos don't time out on the whole-file call. PHASE A only runs when rawTranscript
        // is empty and overwrites it wholesale, so re-running is safe (last write wins; same
        // audio → same ordered text).
        if raw.isEmpty {
            guard VoiceMemoStorage.shared.hasAudioFile(for: m) else { return }   // nothing to do
            let audioURL = VoiceMemoStorage.shared.audioOutputURL(for: m)        // <memoDir>/audio.wav
            guard let wavBytes = try? Data(contentsOf: audioURL),
                  let pcm = parsePCM16WAV(wavBytes) else {
                // Audio unreadable → leave .transcribing for a later pass (audio intact).
                return
            }
            let joined = await WatchAudioIngestor.shared.transcribeWholeOrdered(pcm)
            guard !joined.isEmpty else { return }     // empty ASR (silence/all-fail) → leave retryable
            _ = try? VoiceMemoStorage.shared.updateMemo(id: id) { memo in
                memo.rawTranscript = joined
                memo.status = .transcribing
            }
            NotificationCenter.default.post(name: .voiceMemoDidUpdate, object: nil)
            return   // do LLM on the NEXT pass — keeps each pass short & restartable
        }

        // PHASE B — LLM organize + title/tags → .completed.
        if (m.organizedContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard LLMService.shared.isConfigured else { return }   // not configured → stay retryable
            do {
                // Run organize + title concurrently to halve latency. organize is the gate
                // (required); title/tags are best-effort and run off the RAW transcript so they
                // don't have to wait for organize to finish.
                async let organizedTask = LLMService.shared.organizeVoiceMemo(text: m.rawTranscript)
                async let titleTask = LLMService.shared.generateMemoTitleAndTags(text: m.rawTranscript)
                let organized = try await organizedTask          // throws → catch (stay retryable)
                let tt = try? await titleTask                    // best-effort
                _ = try VoiceMemoStorage.shared.updateMemo(id: id) { memo in
                    memo.organizedContent = organized
                    memo.organizingModel = "LLM"
                    if let tt, !tt.title.isEmpty { memo.title = tt.title }
                    if let tt, !tt.tags.isEmpty { memo.tags = tt.tags }
                    memo.status = .completed                 // ← single terminal transition (last statement)
                }
                NotificationCenter.default.post(name: .voiceMemoDidUpdate, object: nil)
                log.notice("memo completed id=\(id.uuidString, privacy: .public)")
            } catch {
                log.error("memo organize failed id=\(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return   // organize is the gate; never write .completed without organizedContent
            }
        }
    }

    // MARK: - Advance one Meeting

    private func advanceMeeting(
        id: UUID,
        onChunkProgress: (@Sendable (_ meetingID: UUID, _ done: Int, _ total: Int) -> Void)? = nil
    ) async {
        guard let m = MeetingStorage.shared.loadMeeting(id: id), m.watchCaptureId != nil else { return }

        // PHASE A.0 — R2 progressive-chunk backfill. A multi-chunk capture stores chunk WAVs under
        // <meetingDir>/chunks/ instead of a single recording.wav. Backfill any present-but-not-yet-
        // transcribed chunk via the SAME globalize-by-base + time-offset path as ingest. Idempotent:
        // appendSegments dedups by global index AND the chunk's transcribed-set entry guards re-runs.
        if Self.chunkBackfillNeeded(for: m) {
            await backfillChunks(meeting: m, onChunkProgress: onChunkProgress)
            return   // re-load with fresh segments on the NEXT pass (summary deferred)
        }

        // PHASE A — segment ASR backfill (R6 windows incomplete). Reuse R6 window logic.
        let covered = m.segments.map(\.endTime).max() ?? 0
        if let audioURL = MeetingStorage.shared.audioFileURL(for: m),
           m.segments.isEmpty || (m.duration - covered) > MeetingRecoveryEngine.coverageTolerance {
            guard let wavBytes = try? Data(contentsOf: audioURL),
                  let pcm = parsePCM16WAV(wavBytes) else {
                // Audio unreadable → leave .transcribing for a later pass (audio intact).
                return
            }
            // Reuse the pure window transcriber; appendSegments dedups by index (idempotent),
            // so re-running over the WHOLE file is safe — already-present indices are no-ops.
            let segs = await WatchAudioIngestor.shared.transcribeWindows(pcm)
            if !segs.isEmpty {
                MeetingStorage.shared.appendSegments(segs, to: id)              // index-dedup
                NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
            }
            return   // summary on the NEXT pass (re-load with fresh segments)
        }

        // PHASE B — summary + title/tags → .completed.
        if !m.segments.isEmpty, m.summary == nil {
            guard LLMService.shared.isConfigured, !m.fullTranscript.isEmpty else { return }
            do {
                // hasSpeakerLabels:false — Watch capture is mic-only (speaker == nil).
                // summary (gate) + title/tags (best-effort) run concurrently — both off fullTranscript.
                async let summaryTask = LLMService.shared.summarizeMeeting(
                    transcript: m.fullTranscript, hasSpeakerLabels: false)
                async let titleTask = LLMService.shared.generateMeetingTitleAndTags(transcript: m.fullTranscript)
                let summary = try await summaryTask
                let tt = try? await titleTask
                MeetingStorage.shared.updateMeeting(id: id) { meeting in
                    meeting.summary = summary
                    if let tt, !tt.title.isEmpty { meeting.title = tt.title }
                    if let tt, !tt.tags.isEmpty { meeting.tags = tt.tags }
                    meeting.status = .completed              // ← single terminal transition (last statement)
                }
                NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
                log.notice("meeting completed id=\(id.uuidString, privacy: .public)")
            } catch {
                log.error("meeting summarize failed id=\(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return   // never write .completed without a summary
            }
        }
    }

    // MARK: - R2 progressive-chunk backfill

    /// Transcribe every present-but-not-yet-transcribed chunk of a multi-chunk capture, in seq order,
    /// appending each chunk's segments at a GLOBAL gap-free index (continuation of the running kept-
    /// count) with timestamps shifted by Σ prior chunk durations — the SAME mapping ingest uses.
    /// Idempotent: a chunk already in the transcribed set is skipped; appendSegments dedups by index.
    private func backfillChunks(
        meeting m: Meeting,
        onChunkProgress: (@Sendable (_ meetingID: UUID, _ done: Int, _ total: Int) -> Void)? = nil
    ) async {
        guard let captureId = m.watchCaptureId else { return }
        let store = WatchChunkStore()
        let dir = MeetingStorage.shared.meetingDirectory(for: m)
        var state = store.loadState(meetingDir: dir, captureId: captureId)

        let pending = state.presentSeqs.subtracting(state.transcribedSeqs).sorted()
        let total = pending.count
        onChunkProgress?(m.id, 0, total)
        for (i, seq) in pending.enumerated() {
            if Task.isCancelled { break }
            // 每 chunk 结束（含 unreadable-continue 路径）都推进计数；取消 break 不推进。
            defer { onChunkProgress?(m.id, i + 1, total) }
            let wavURL = store.chunkWAVURL(meetingDir: dir, seq: seq)
            guard let bytes = try? Data(contentsOf: wavURL), let pcm = parsePCM16WAV(bytes) else {
                continue   // unreadable chunk → leave for a later pass (audio intact)
            }
            let localSegs = await WatchAudioIngestor.shared.transcribeWindows(pcm)
            // R3: route the commit through the SAME ordered-commit coordinator as `runChunkASR`, so a
            // reconciler backfill running concurrently with a late live `runChunkASR` (or its own loop)
            // can never reintroduce the stale-`priorCount` race. The coordinator reseeds from the
            // persisted segments + ledger on first touch this session, so a fresh-process reconciler
            // continues the global index at the right base; appendSegments still dedups by index.
            let globalSegs = await ChunkCommitCoordinator.shared.commit(
                meetingID: m.id, seq: seq, localSegs: localSegs,
                chunkDuration: state.durations[seq] ?? 0, meetingDir: dir, captureId: captureId)
            if !globalSegs.isEmpty {
                MeetingStorage.shared.appendSegments(globalSegs, to: m.id)   // index-dedup safety net
                NotificationCenter.default.post(name: .meetingDidUpdate, object: nil)
            }
            store.markTranscribed(meetingDir: dir, captureId: captureId, seq: seq)
            state = store.loadState(meetingDir: dir, captureId: captureId)
        }
        log.notice("chunk backfill done id=\(m.id.uuidString, privacy: .public) committed=\(state.transcribedSeqs.count)")
    }

    // MARK: - Scheduler predicate

    /// Cheap predicate for the scheduler: is there any pending Watch-origin work?
    /// Storage-only, no network. `nonisolated` so the launch path / BG scheduler
    /// can call it without `await` (it only touches thread-safe storage singletons).
    nonisolated func hasPendingWork() -> Bool {
        if VoiceMemoStorage.shared.loadAllMemos().contains(where: Self.voiceMemoPending) { return true }
        return MeetingStorage.shared.loadAllMeetings().contains(where: Self.meetingPending)
    }
}

#if DEBUG
extension WatchIngestReconciler {
    /// TEST ONLY. Seed a Watch-origin VoiceMemo with rawTranscript present but no
    /// organizedContent, at .transcribing. Returns its id. Reconcile should drive
    /// it to .completed (LLM network permitting).
    static func seedPendingMemo(transcript: String = "测试备忘录内容，需要 AI 整理。") -> UUID {
        let memo = VoiceMemo(watchCaptureId: UUID(), createdAt: Date(), duration: 12,
                             status: .transcribing, rawTranscript: transcript)
        try? VoiceMemoStorage.shared.saveMemo(memo)
        return memo.id
    }

    /// TEST ONLY. Seed a Watch-origin Meeting with one segment present but summary nil.
    static func seedPendingMeeting(text: String = "今天讨论了项目排期和下周分工。") -> UUID {
        let m = Meeting(watchCaptureId: UUID(), createdAt: Date(), duration: 30, status: .transcribing)
        try? MeetingStorage.shared.saveMeeting(m)
        MeetingStorage.shared.appendSegments(
            [TranscriptSegment(index: 0, startTime: 0, endTime: 30, text: text, speaker: nil)], to: m.id)
        return m.id
    }
}
#endif
#endif
