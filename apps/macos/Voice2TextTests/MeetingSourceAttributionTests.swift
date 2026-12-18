import Testing
import Foundation
@testable import Voice2Text

@Suite("Transcript Source Attribution Tests")
struct MeetingSourceAttributionTests {

    // MARK: - decideSegmentSource pure function

    @Test("Mic-dominant segment → .microphone")
    func micDominant() {
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 0.001, micEnergy: 1.0,
            sysActive: 0, micActive: 20, blockCount: 20
        )
        #expect(source == .microphone)
    }

    @Test("System-dominant segment → .system")
    func systemDominant() {
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 1.0, micEnergy: 0.001,
            sysActive: 20, micActive: 0, blockCount: 20
        )
        #expect(source == .system)
    }

    @Test("Both clearly active → .mixed")
    func bothActiveMixed() {
        // Weak active / strong active = 16/20 = 0.8 ≥ 0.25 → mixed.
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 0.5, micEnergy: 0.4,
            sysActive: 20, micActive: 16, blockCount: 20
        )
        #expect(source == .mixed)
    }

    @Test("Near-silent segment → .unknown")
    func nearSilentUnknown() {
        // Active ratio = 1/20 = 0.05 < 0.10 → unknown.
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 0.0001, micEnergy: 0.0001,
            sysActive: 1, micActive: 0, blockCount: 20
        )
        #expect(source == .unknown)
    }

    @Test("Zero blocks → .unknown")
    func zeroBlocksUnknown() {
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 0, micEnergy: 0,
            sysActive: 0, micActive: 0, blockCount: 0
        )
        #expect(source == .unknown)
    }

    @Test("Dominance ratio boundary: exactly 2x system → .system")
    func dominanceBoundarySystem() {
        // sysEnergy = micEnergy * 2.0 exactly; weak active ratio below mixed threshold.
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 2.0, micEnergy: 1.0,
            sysActive: 20, micActive: 2, blockCount: 20  // 2/20 = 0.10 < 0.25 → not mixed
        )
        #expect(source == .system)
    }

    @Test("Close energies but active → falls back to larger energy (not unknown)")
    func closeEnergiesFallback() {
        // Active gate passed (sys active ratio 1.0), weak/strong = 1/20 = 0.05 < 0.25 (not mixed),
        // neither energy ≥ 2x the other → fall back to larger.
        let sysLarger = MeetingRecorder.decideSegmentSource(
            sysEnergy: 1.2, micEnergy: 1.0,
            sysActive: 20, micActive: 1, blockCount: 20
        )
        #expect(sysLarger == .system)
        let micLarger = MeetingRecorder.decideSegmentSource(
            sysEnergy: 1.0, micEnergy: 1.2,
            sysActive: 1, micActive: 20, blockCount: 20
        )
        #expect(micLarger == .microphone)
    }

    @Test("micOnly-like input (system energy zero) → .microphone")
    func micOnlyLike() {
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 0, micEnergy: 0.8,
            sysActive: 0, micActive: 18, blockCount: 20
        )
        #expect(source == .microphone)
    }

    @Test("systemOnly-like input (mic energy zero) → .system")
    func systemOnlyLike() {
        let source = MeetingRecorder.decideSegmentSource(
            sysEnergy: 0.8, micEnergy: 0,
            sysActive: 18, micActive: 0, blockCount: 20
        )
        #expect(source == .system)
    }

    // MARK: - TranscriptSource backward-compat decode

    @Test("TranscriptSource decodes known raw values")
    func sourceKnownDecode() throws {
        let cases: [(String, TranscriptSource)] = [
            ("microphone", .microphone), ("system", .system), ("mixed", .mixed), ("unknown", .unknown)
        ]
        for (raw, expected) in cases {
            let decoded = try JSONDecoder().decode(TranscriptSource.self, from: Data("\"\(raw)\"".utf8))
            #expect(decoded == expected)
        }
    }

    @Test("TranscriptSource unknown raw value → .unknown (no throw)")
    func sourceUnknownDecode() throws {
        let decoded = try JSONDecoder().decode(TranscriptSource.self, from: Data(#""speaker_3""#.utf8))
        #expect(decoded == .unknown)
    }

    @Test("TranscriptSegment legacy JSON (no source) decodes to .unknown")
    func segmentLegacyDecode() throws {
        // Old segment JSON without a `source` key.
        let legacy = """
        {"id":"\(UUID().uuidString)","index":0,"startTime":0,"endTime":5,"text":"hello"}
        """
        let decoded = try JSONDecoder().decode(TranscriptSegment.self, from: Data(legacy.utf8))
        #expect(decoded.source == .unknown)
        #expect(decoded.text == "hello")
    }

    @Test("TranscriptSegment with source roundtrips")
    func segmentSourceRoundtrip() throws {
        let seg = TranscriptSegment(index: 1, startTime: 0, endTime: 5, text: "hi", source: .system)
        let data = try JSONEncoder().encode(seg)
        let decoded = try JSONDecoder().decode(TranscriptSegment.self, from: data)
        #expect(decoded.source == .system)
        #expect(decoded.index == 1)
    }
}

@Suite("MeetingStatus / Meeting Backward-Compat Decode Tests")
struct MeetingStatusCompatTests {

    @Test("MeetingStatus decodes .interrupted")
    func interruptedDecode() throws {
        let decoded = try JSONDecoder().decode(MeetingStatus.self, from: Data(#""interrupted""#.utf8))
        #expect(decoded == .interrupted)
    }

    @Test("MeetingStatus unknown raw value → .completed (no throw)")
    func statusUnknownDecode() throws {
        let decoded = try JSONDecoder().decode(MeetingStatus.self, from: Data(#""future_state""#.utf8))
        #expect(decoded == .completed)
    }

    @Test("MeetingStatus all known cases roundtrip")
    func statusRoundtrip() throws {
        let all: [MeetingStatus] = [.recording, .finalizing, .summarizing, .completed, .failed, .interrupted]
        for s in all {
            let data = try JSONEncoder().encode(s)
            let decoded = try JSONDecoder().decode(MeetingStatus.self, from: data)
            #expect(decoded == s)
        }
    }

    @Test("Meeting legacy JSON (no status, no lastFlushedAt, no source) decodes safely")
    func meetingLegacyDecode() throws {
        let id = UUID().uuidString
        let legacy = """
        {
          "id":"\(id)",
          "title":"Legacy Meeting",
          "createdAt":"2024-01-01T00:00:00Z",
          "duration":120,
          "segments":[
            {"id":"\(UUID().uuidString)","index":0,"startTime":0,"endTime":5,"text":"old text"}
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let m = try decoder.decode(Meeting.self, from: Data(legacy.utf8))
        #expect(m.title == "Legacy Meeting")
        #expect(m.status == .completed)          // missing status → .completed
        #expect(m.lastFlushedAt == nil)
        #expect(m.duration == 120)
        #expect(m.segments.count == 1)
        #expect(m.segments.first?.source == .unknown)  // missing source → .unknown
        #expect(m.audioFileName == nil)
        #expect(m.summary == nil)
    }

    @Test("Meeting with lastFlushedAt + source roundtrips")
    func meetingNewFieldsRoundtrip() throws {
        var m = Meeting(title: "New Fields")
        m.duration = 60
        m.status = .interrupted
        m.lastFlushedAt = Date(timeIntervalSince1970: 1_700_000_000)
        m.segments = [TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "x", source: .microphone)]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(m)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Meeting.self, from: data)

        #expect(decoded.status == .interrupted)
        #expect(decoded.lastFlushedAt == m.lastFlushedAt)
        #expect(decoded.segments.first?.source == .microphone)
    }
}
