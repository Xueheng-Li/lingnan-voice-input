import Testing
import Foundation
import AVFoundation
@testable import Voice2Text

@Suite("Meeting Persistence Tests", .serialized)
struct MeetingPersistenceTests {

    // MARK: - updateMeeting atomic + serial

    @Test("updateMeeting mutates and persists; read-back is consistent")
    func updateMeetingPersists() throws {
        var meeting = Meeting(title: "Update Test \(UUID().uuidString.prefix(8))")
        meeting.status = .recording
        try MeetingStorage.shared.saveMeeting(meeting)
        defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

        let updated = MeetingStorage.shared.updateMeeting(id: meeting.id) { m in
            m.duration = 99
            m.segments = [TranscriptSegment(index: 0, startTime: 0, endTime: 3, text: "hi", source: .system)]
            m.lastFlushedAt = Date()
        }
        #expect(updated != nil)
        #expect(updated?.duration == 99)

        let loaded = MeetingStorage.shared.loadMeeting(id: meeting.id)
        #expect(loaded?.duration == 99)
        #expect(loaded?.segments.count == 1)
        #expect(loaded?.segments.first?.source == .system)
        #expect(loaded?.lastFlushedAt != nil)
    }

    @Test("updateMeeting on missing meeting returns nil (no-op)")
    func updateMeetingMissing() {
        let result = MeetingStorage.shared.updateMeeting(id: UUID()) { $0.duration = 5 }
        #expect(result == nil)
    }

    // MARK: - updateMeetingResult honest outcome (OPEN-6)

    @Test("updateMeetingResult reports .written on a successful disk write")
    func updateResultWritten() throws {
        var meeting = Meeting(title: "Result Written \(UUID().uuidString.prefix(8))")
        meeting.status = .recording
        try MeetingStorage.shared.saveMeeting(meeting)
        defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

        let outcome = MeetingStorage.shared.updateMeetingResult(id: meeting.id) { $0.duration = 42 }
        if case .written(let m) = outcome {
            #expect(m.duration == 42)
        } else {
            Issue.record("expected .written, got \(outcome)")
        }
    }

    @Test("updateMeetingResult reports .notFound for a missing meeting (honest, not a false success)")
    func updateResultNotFound() {
        let outcome = MeetingStorage.shared.updateMeetingResult(id: UUID()) { $0.duration = 1 }
        if case .notFound = outcome { /* ok */ } else {
            Issue.record("expected .notFound, got \(outcome)")
        }
    }

    @Test("Concurrent updateMeeting calls serialize without corruption")
    func updateMeetingConcurrent() throws {
        var meeting = Meeting(title: "Concurrent \(UUID().uuidString.prefix(8))")
        meeting.status = .recording
        meeting.duration = 0
        try MeetingStorage.shared.saveMeeting(meeting)
        defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

        let id = meeting.id
        let iterations = 50
        DispatchQueue.concurrentPerform(iterations: iterations) { i in
            MeetingStorage.shared.updateMeeting(id: id) { m in
                m.duration = Double(i)
            }
        }

        // After all serialized writes, the file must still be a valid, fully-decodable Meeting.
        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded != nil)
        #expect(loaded?.id == id)
    }

    // MARK: - Status convergence on successful (re)generate (MAJOR-3)

    /// MAJOR-3: a successful regenerate must converge `.failed`/`.interrupted`/`.summarizing` →
    /// `.completed` (so a recovered/partially-failed meeting that now has a good summary stops
    /// showing a red/orange badge). This exercises the exact mutation the regenerate write-back
    /// applies, asserting the persistence layer stores the converged status.
    @Test("Successful regenerate converges .failed / .interrupted / .summarizing → .completed")
    func regenerateConvergesStatus() throws {
        let cases: [MeetingStatus] = [.failed, .interrupted, .summarizing]
        for start in cases {
            var meeting = Meeting(title: "Converge \(start.rawValue) \(UUID().uuidString.prefix(6))")
            meeting.status = start
            meeting.segments = [TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "内容", source: .system)]
            try MeetingStorage.shared.saveMeeting(meeting)
            defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

            let summary = MeetingSummary(overview: "概述", keyPoints: ["要点"], decisions: [],
                                         actionItems: [], followUps: [], generatedAt: Date(), model: "t")
            _ = MeetingStorage.shared.updateMeeting(id: meeting.id) { m in
                m.summary = summary
                // Mirror the production gate (UI MAJOR-1): `.failed` only converges when there are
                // NO failed segments. These cases have failedSegmentCount nil → all converge.
                switch m.status {
                case .summarizing, .interrupted: m.status = .completed
                case .failed: if !m.hasFailedSegments { m.status = .completed }
                default: break
                }
            }
            let loaded = MeetingStorage.shared.loadMeeting(id: meeting.id)
            #expect(loaded?.status == .completed, "\(start) should converge to .completed")
            #expect(loaded?.summary != nil)
        }
    }

    /// UI MAJOR-1 (R4 review): a `.failed` meeting that lost audio segments (`failedSegmentCount > 0`)
    /// must NOT converge to `.completed` even with a good summary — converging would flip the red
    /// "失败分段" badge to green and HIDE real data loss. It stays `.failed` (its banner persists).
    @Test("Successful regenerate does NOT converge a .failed meeting that has failed segments")
    func regenerateKeepsFailedWhenSegmentsLost() throws {
        var meeting = Meeting(title: "Failed-Segments \(UUID().uuidString.prefix(6))")
        meeting.status = .failed
        meeting.failedSegmentCount = 2  // some audio never transcribed → real loss
        meeting.segments = [TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "保留的内容", source: .system)]
        try MeetingStorage.shared.saveMeeting(meeting)
        defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

        let summary = MeetingSummary(overview: "概述", keyPoints: ["要点"], decisions: [],
                                     actionItems: [], followUps: [], generatedAt: Date(), model: "t")
        _ = MeetingStorage.shared.updateMeeting(id: meeting.id) { m in
            m.summary = summary
            switch m.status {
            case .summarizing, .interrupted: m.status = .completed
            case .failed: if !m.hasFailedSegments { m.status = .completed }
            default: break
            }
        }
        let loaded = MeetingStorage.shared.loadMeeting(id: meeting.id)
        #expect(loaded?.status == .failed, "a .failed meeting with failed segments must stay .failed")
        #expect(loaded?.summary != nil, "the summary is still saved")
        #expect(loaded?.hasFailedSegments == true, "the failed-segment count persists across the write")
    }

    /// A `.completed` meeting that is regenerated stays `.completed` (no spurious downgrade).
    @Test("Regenerate on a .completed meeting keeps it .completed")
    func regenerateCompletedStaysCompleted() throws {
        var meeting = Meeting(title: "Stay Completed \(UUID().uuidString.prefix(6))")
        meeting.status = .completed
        meeting.segments = [TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "x", source: .microphone)]
        try MeetingStorage.shared.saveMeeting(meeting)
        defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

        _ = MeetingStorage.shared.updateMeeting(id: meeting.id) { m in
            switch m.status {
            case .summarizing, .failed, .interrupted: m.status = .completed
            default: break
            }
        }
        #expect(MeetingStorage.shared.loadMeeting(id: meeting.id)?.status == .completed)
    }

    // MARK: - reconcileInterruptedRecordings

    /// Build an orphan meeting directory directly on disk with a chosen createdAt + status, so we
    /// can simulate a session that was killed while still .recording and aged past the 60s guard.
    private func writeOrphan(status: String, createdAt: Date, title: String) throws -> (id: UUID, dir: URL) {
        let id = UUID()
        // Mirror MeetingStorage.directoryName layout: "yyyy-MM-dd_HHmm" + "_" + first 8 of uuid.
        // Pin locale + calendar exactly as Meeting.directoryName does (MINOR-6) so the orphan dir
        // name matches what reconcile's write-back computes regardless of host region.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        let dirName = formatter.string(from: createdAt) + "_" + id.uuidString.prefix(8)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let base = appSupport.appendingPathComponent("Voice2Text/Meetings")
        let dir = base.appendingPathComponent(dirName)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let iso = ISO8601DateFormatter()
        let json = """
        {
          "id":"\(id.uuidString)",
          "title":"\(title)",
          "createdAt":"\(iso.string(from: createdAt))",
          "duration":0,
          "status":"\(status)",
          "audioFileName":"recording.wav",
          "segments":[
            {"id":"\(UUID().uuidString)","index":0,"startTime":0,"endTime":4,"text":"interrupted content","source":"microphone"}
          ]
        }
        """
        try json.write(to: dir.appendingPathComponent("meeting.json"), atomically: true, encoding: .utf8)
        return (id, dir)
    }

    @Test("reconcile downgrades stuck .recording orphan to .interrupted and lists it")
    func reconcileOrphan() throws {
        let oldDate = Date().addingTimeInterval(-3600)  // 1h ago, past the 60s guard
        let (id, dir) = try writeOrphan(status: "recording", createdAt: oldDate, title: "Orphan Recording")
        defer { try? FileManager.default.removeItem(at: dir) }

        MeetingStorage.shared.reconcileInterruptedRecordings()

        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded != nil)
        #expect(loaded?.status == .interrupted)
        #expect(loaded?.segments.count == 1)               // content preserved
        #expect(loaded?.segments.first?.source == .microphone)

        // Appears in the browse list.
        let all = MeetingStorage.shared.loadAllMeetings()
        #expect(all.contains(where: { $0.id == id }))
    }

    @Test("reconcile does not touch completed meetings")
    func reconcileSkipsCompleted() throws {
        let oldDate = Date().addingTimeInterval(-3600)
        let (id, dir) = try writeOrphan(status: "completed", createdAt: oldDate, title: "Done Meeting")
        defer { try? FileManager.default.removeItem(at: dir) }

        MeetingStorage.shared.reconcileInterruptedRecordings()

        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded?.status == .completed)
    }

    /// MAJOR-2 / OPEN-1: the 60s age guard is GONE. A session that crashed <60s after start (a
    /// "recent" `.recording` orphan) must now ALSO be reconciled to `.interrupted` — previously it
    /// was stranded forever as a fake "正在录音" row that could never be deleted. Single-instance app:
    /// reconcile runs at launch before any recording, so a recent `.recording` on disk is always a
    /// crash orphan, never a live recording.
    @Test("reconcile downgrades a recent (<60s) .recording orphan to .interrupted (60s blind spot closed)")
    func reconcileRecentOrphan() throws {
        let recent = Date()  // just now — formerly skipped by the 60s guard
        let (id, dir) = try writeOrphan(status: "recording", createdAt: recent, title: "Fresh Recording")
        defer { try? FileManager.default.removeItem(at: dir) }

        MeetingStorage.shared.reconcileInterruptedRecordings()

        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded?.status == .interrupted)   // no longer stuck at .recording
        #expect(loaded?.segments.count == 1)       // content preserved
        // It is now deletable (canDelete true for .interrupted) and visible in the list.
        #expect(loaded?.status.canDelete == true)
        #expect(MeetingStorage.shared.loadAllMeetings().contains { $0.id == id })
    }

    /// The live recorder's own meeting is excluded from reconcile (defensive — at launch the
    /// recorder is never recording, but a future caller could pass the live id).
    @Test("reconcile excludes the live recorder's meeting id")
    func reconcileExcludesLive() throws {
        let recent = Date()
        let (id, dir) = try writeOrphan(status: "recording", createdAt: recent, title: "Live Recording")
        defer { try? FileManager.default.removeItem(at: dir) }

        MeetingStorage.shared.reconcileInterruptedRecordings(excluding: id)

        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded?.status == .recording)  // excluded → untouched
    }

    // MARK: - Clean-stop status convergence (MAJOR-1)

    /// A cleanly-stopped meeting whose status is converged off `.recording` (to .finalizing, then
    /// .completed) before quit must NOT be reconciled to `.interrupted` on next launch. Only a
    /// session left at `.recording`/`.finalizing`/`.summarizing` past the guard is an orphan.
    @Test("Cleanly completed old meeting is NOT reconciled to .interrupted")
    func cleanCompletedNotInterrupted() throws {
        let oldDate = Date().addingTimeInterval(-3600)
        let (id, dir) = try writeOrphan(status: "completed", createdAt: oldDate, title: "Clean Stop")
        defer { try? FileManager.default.removeItem(at: dir) }

        MeetingStorage.shared.reconcileInterruptedRecordings()

        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded?.status == .completed)
        #expect(loaded?.status != .interrupted)
    }

    /// The terminate path writes the COMPLETE snapshot as `.finalizing`. Simulate that converged
    /// state aged past the guard: reconcile DOES downgrade a `.finalizing` orphan to `.interrupted`
    /// (a clean quit normally proceeds to `.completed` before next launch, but if the process died
    /// during summary we still recover it rather than leaving it stuck).
    @Test("reconcile downgrades a stuck .finalizing orphan to .interrupted")
    func reconcileFinalizingOrphan() throws {
        let oldDate = Date().addingTimeInterval(-3600)
        let (id, dir) = try writeOrphan(status: "finalizing", createdAt: oldDate, title: "Finalizing Orphan")
        defer { try? FileManager.default.removeItem(at: dir) }

        MeetingStorage.shared.reconcileInterruptedRecordings()

        let loaded = MeetingStorage.shared.loadMeeting(id: id)
        #expect(loaded?.status == .interrupted)
        #expect(loaded?.segments.count == 1)  // content preserved
    }

    // MARK: - Recorder-driven autosave (BLOCKER-1)

    /// The recorder-owned synchronous flush writes the current live segments + duration to disk
    /// for the active meeting WITHOUT any window driving it — proving persistence is decoupled from
    /// the SwiftUI view (the "后台继续" data-loss fix). Drives the real headless recorder seam.
    @MainActor
    @Test("Recorder synchronous autosave persists segments without a window")
    func recorderDrivenAutosavePersists() async throws {
        let recorder = MeetingRecorder.shared
        if recorder.isRecording { _ = await recorder.stopRecording() }

        // A stub meeting on disk (mirrors doStartRecording's stub write).
        var meeting = Meeting(title: "Autosave \(UUID().uuidString.prefix(8))")
        meeting.status = .recording
        try MeetingStorage.shared.saveMeeting(meeting)
        defer { try? MeetingStorage.shared.deleteMeeting(meeting) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecorderAutosave_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try recorder.startRecordingForTesting(
            to: tempDir,
            mode: .systemPlusMic,
            meetingID: meeting.id
        )
        // Simulate a finalized live segment (as the realtime coordinator would publish).
        recorder.liveSegments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 4, text: "background segment", source: .system)
        ]

        // No window, no onChange — drive the recorder's own synchronous flush directly.
        let didFlush = recorder.flushAutoSaveSynchronously()
        #expect(didFlush)

        let loaded = MeetingStorage.shared.loadMeeting(id: meeting.id)
        #expect(loaded?.segments.count == 1)
        #expect(loaded?.segments.first?.text == "background segment")
        #expect(loaded?.status == .recording)  // incremental flush never flips status

        _ = await recorder.stopRecording()
    }

    /// With no active meeting the synchronous flush is a safe no-op (returns false).
    @MainActor
    @Test("Recorder synchronous autosave is a no-op when no meeting is active")
    func recorderAutosaveNoMeetingNoOp() async {
        let recorder = MeetingRecorder.shared
        if recorder.isRecording { _ = await recorder.stopRecording() }
        #expect(recorder.flushAutoSaveSynchronously() == false)
    }

    @MainActor
    @Test("Recorder lifecycle retains meeting identity through shared stop and persistence")
    func recorderLifecycleCannotSkipStartingOrStopping() async throws {
        let recorder = MeetingRecorder.shared
        if let activeID = recorder.activeMeetingID {
            _ = await recorder.stopRecording()
            recorder.completeMeetingPersistence(meetingID: activeID)
        }

        let meetingID = UUID()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingLifecycle_\(meetingID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            recorder.completeMeetingPersistence(meetingID: meetingID)
            try? FileManager.default.removeItem(at: directory)
        }

        _ = try recorder.startRecordingForTesting(
            to: directory,
            meetingID: meetingID,
            completeStartImmediately: false,
            autoCompleteLifecycleAfterStop: false
        )
        #expect(recorder.lifecycle == .starting(meetingID))
        #expect(recorder.activeMeetingID == meetingID)

        let startWaiter = Task { @MainActor in
            await recorder.waitForRecordingStartSettlement()
        }
        recorder.completeRecordingStart(meetingID: meetingID)
        #expect(await startWaiter.value == .ready)
        #expect(recorder.lifecycle == .recording(meetingID))

        let stopRelease = OneShotResult<Void>()
        let reusedStopObserved = OneShotResult<Void>()
        recorder.holdStopCompletionForTesting(
            until: stopRelease,
            reusedWaiterObserved: reusedStopObserved
        )
        let firstStopTask = Task { @MainActor in await recorder.stopRecording() }
        while recorder.lifecycle != .stopping(meetingID) {
            await Task.yield()
        }
        let secondStopTask = Task { @MainActor in await recorder.stopRecording() }
        await reusedStopObserved.value()
        stopRelease.resolve(())

        let firstStop = await firstStopTask.value
        let secondStop = await secondStopTask.value
        #expect(firstStop == secondStop)
        #expect(recorder.lifecycle == .stopping(meetingID))
        #expect(recorder.activeMeetingID == meetingID)

        recorder.completeMeetingPersistence(meetingID: meetingID)
        #expect(recorder.lifecycle == .idle)
        #expect(recorder.activeMeetingID == nil)
    }
}
