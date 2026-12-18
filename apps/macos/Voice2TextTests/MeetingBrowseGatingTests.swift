import Testing
import Foundation
@testable import Voice2Text

/// R3 revision: delete-status gating (BLOCKER B1) + per-segment tap-to-seek mapping (MAJOR M3).
@Suite("Meeting browse gating + seek mapping")
struct MeetingBrowseGatingTests {

    // MARK: Delete gating (B1) — pure predicate on MeetingStatus

    @Test("Active recording / finalizing meetings cannot be deleted")
    func activeSessionsAreNotDeletable() {
        // Recorder is still writing the directory → deleting would corrupt it.
        #expect(MeetingStatus.recording.canDelete == false)
        #expect(MeetingStatus.finalizing.canDelete == false)
        #expect(MeetingStatus.recording.isActiveRecordingSession == true)
        #expect(MeetingStatus.finalizing.isActiveRecordingSession == true)
    }

    @Test("Settled meetings are deletable")
    func settledSessionsAreDeletable() {
        #expect(MeetingStatus.completed.canDelete == true)
        #expect(MeetingStatus.summarizing.canDelete == true)   // summarize is post-recording
        #expect(MeetingStatus.failed.canDelete == true)
        #expect(MeetingStatus.interrupted.canDelete == true)   // recovered orphan, recorder gone

        #expect(MeetingStatus.completed.isActiveRecordingSession == false)
        #expect(MeetingStatus.interrupted.isActiveRecordingSession == false)
    }

    @Test("canDelete is exactly the inverse of isActiveRecordingSession for every status")
    func canDeleteIsInverseOfActive() {
        let all: [MeetingStatus] = [.recording, .finalizing, .summarizing, .completed, .failed, .interrupted]
        for s in all {
            #expect(s.canDelete == !s.isActiveRecordingSession)
        }
    }

    // MARK: Per-segment tap-to-seek mapping (M3)

    /// Every transcript row must carry its OWN startTime so each bubble seeks to its own segment —
    /// not just the source-change header row. We assert the row→startTime mapping is 1:1 with the
    /// (sorted) segments, including legacy all-`.unknown` and consecutive same-source runs.
    @Test("activeIndex maps each segment time back to its own row (per-segment seek correctness)")
    func perSegmentSeekMapping() {
        // 4 rows: legacy unknown, then a run of two consecutive same-source (system), then me.
        let rows = [
            TranscriptRow(id: UUID(), segmentIndex: 0, timeLabel: "0:00", startTime: 0,  endTime: 5,  source: .unknown,    showSourceLabel: true,  text: "legacy"),
            TranscriptRow(id: UUID(), segmentIndex: 1, timeLabel: "0:05", startTime: 5,  endTime: 12, source: .system,     showSourceLabel: true,  text: "对方一"),
            TranscriptRow(id: UUID(), segmentIndex: 2, timeLabel: "0:12", startTime: 12, endTime: 20, source: .system,     showSourceLabel: false, text: "对方二"),
            TranscriptRow(id: UUID(), segmentIndex: 3, timeLabel: "0:20", startTime: 20, endTime: 30, source: .microphone, showSourceLabel: true,  text: "我"),
        ]
        // Seeking to each row's own startTime resolves back to that exact row — even the consecutive
        // same-source row (index 2) and the legacy unknown row (index 0).
        for (i, r) in rows.enumerated() {
            #expect(MeetingDetailView.activeIndex(in: rows, at: r.startTime) == i)
        }
    }
}
