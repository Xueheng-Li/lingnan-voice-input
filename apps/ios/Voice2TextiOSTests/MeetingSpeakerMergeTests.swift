import Testing
import Foundation
@testable import Voice2TextiOS

@Suite("Diarization Speaker Merge Tests (iOS)")
struct MeetingSpeakerMergeTests {

    // Helper: build a meeting with N simple segments.
    private func meeting(segments: [TranscriptSegment], names: [String: String]? = nil) -> Meeting {
        var m = Meeting(title: "Merge Test")
        m.status = .completed
        m.segments = segments
        m.speakerNames = names
        return m
    }

    // iOS TranscriptSegment has NO `source:` parameter (mic-only; no dual-stream).
    private func seg(_ index: Int, _ text: String, speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(index: index, startTime: Double(index) * 5, endTime: Double(index) * 5 + 5,
                          text: text, speaker: speaker)
    }

    // MARK: - 1. stamps by index

    @Test("merge stamps speaker by index, default-labels new ids, leaves text untouched")
    func mergeStampsByIndex() {
        let m = meeting(segments: [
            seg(0, "hello"),
            seg(1, "world"),
            seg(2, "again"),
        ])
        let assigns = [
            SegmentSpeaker(index: 0, speaker: "spk_0"),
            SegmentSpeaker(index: 1, speaker: "spk_1"),
            SegmentSpeaker(index: 2, speaker: "spk_0"),
        ]
        let out = DiarizationService.merge(segmentSpeakers: assigns, into: m)

        #expect(out.segments[0].speaker == "spk_0")
        #expect(out.segments[1].speaker == "spk_1")
        #expect(out.segments[2].speaker == "spk_0")
        // text untouched
        #expect(out.segments[0].text == "hello")
        #expect(out.segments[1].text == "world")
        // default names by appearance order
        #expect(out.speakerNames?["spk_0"] == "说话人 1")
        #expect(out.speakerNames?["spk_1"] == "说话人 2")
    }

    // MARK: - 2. unknown → nil

    @Test("merge maps unknown speaker to nil and excludes from speakerNames")
    func mergeUnknownToNil() {
        let m = meeting(segments: [seg(0, "a"), seg(1, "b"), seg(2, "c")])
        let assigns = [
            SegmentSpeaker(index: 0, speaker: "spk_0"),
            SegmentSpeaker(index: 1, speaker: "unknown"),
            SegmentSpeaker(index: 2, speaker: "spk_0"),
        ]
        let out = DiarizationService.merge(segmentSpeakers: assigns, into: m)
        #expect(out.segments[0].speaker == "spk_0")
        #expect(out.segments[1].speaker == nil)
        #expect(out.segments[2].speaker == "spk_0")
        #expect(out.speakerNames?["unknown"] == nil)
        #expect(out.speakerNames?.count == 1)
    }

    // MARK: - 3. preserve user names on re-diarize

    @Test("merge preserves existing user names; default-labels only new ids")
    func mergePreservesUserNames() {
        let m = meeting(
            segments: [seg(0, "a"), seg(1, "b")],
            names: ["spk_0": "张三"]
        )
        let assigns = [
            SegmentSpeaker(index: 0, speaker: "spk_0"),
            SegmentSpeaker(index: 1, speaker: "spk_1"),
        ]
        let out = DiarizationService.merge(segmentSpeakers: assigns, into: m)
        #expect(out.speakerNames?["spk_0"] == "张三")          // preserved
        #expect(out.speakerNames?["spk_1"] == "说话人 2")        // new id default-labeled
    }

    // MARK: - 4. re-diarize keeps a name even when its id stops appearing

    @Test("re-diarize keeps user names for ids no longer present")
    func mergeKeepsVanishedNames() {
        let m = meeting(
            segments: [seg(0, "a"), seg(1, "b")],
            names: ["spk_0": "张三", "spk_1": "李四"]
        )
        let assigns = [
            SegmentSpeaker(index: 0, speaker: "spk_0"),
            SegmentSpeaker(index: 1, speaker: "spk_0"),
        ]
        let out = DiarizationService.merge(segmentSpeakers: assigns, into: m)
        #expect(out.segments[0].speaker == "spk_0")
        #expect(out.segments[1].speaker == "spk_0")
        #expect(out.speakerNames?["spk_0"] == "张三")
        #expect(out.speakerNames?["spk_1"] == "李四")   // kept (harmless), not deleted
    }

    // MARK: - 5. missing index keeps prior value (idempotent)

    @Test("merge skips entries whose index has no matching segment; absent indices keep prior speaker")
    func mergeMissingIndex() {
        let m = meeting(segments: [seg(0, "a", speaker: "spk_0"), seg(1, "b")])
        let assigns = [SegmentSpeaker(index: 99, speaker: "spk_7")]
        let out = DiarizationService.merge(segmentSpeakers: assigns, into: m)
        #expect(out.segments[0].speaker == "spk_0")   // unchanged
        #expect(out.segments[1].speaker == nil)        // never assigned
    }

    // MARK: - 6. displayName resolution

    @Test("displayName prefers user name, falls back to ordered default, nil for unknown")
    func displayNameResolution() {
        let m = meeting(
            segments: [seg(0, "a", speaker: "spk_0"), seg(1, "b", speaker: "spk_1")],
            names: ["spk_0": "张三"]
        )
        #expect(m.displayName(forSpeaker: "spk_0") == "张三")
        #expect(m.displayName(forSpeaker: "spk_1") == "说话人 2")
        #expect(m.displayName(forSpeaker: "unknown") == nil)
        #expect(m.displayName(forSpeaker: nil) == nil)
    }

    // MARK: - 7. colorIndex stable by appearance order

    @Test("colorIndex is order-based and stable; nil for unknown")
    func colorIndexStable() {
        let m = meeting(segments: [
            seg(0, "a", speaker: "spk_5"),
            seg(1, "b", speaker: "spk_2"),
        ])
        #expect(m.colorIndex(forSpeaker: "spk_5") == 0)   // first appearance
        #expect(m.colorIndex(forSpeaker: "spk_2") == 1)   // second appearance
        #expect(m.colorIndex(forSpeaker: "unknown") == nil)
        #expect(m.colorIndex(forSpeaker: nil) == nil)
    }

    // MARK: - 8. backward-compat decode (legacy JSON without speaker keys)

    @Test("legacy meeting.json without speaker/speakerNames keys decodes cleanly")
    func legacyDecode() throws {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "title": "Legacy",
          "createdAt": "2026-01-01T00:00:00Z",
          "duration": 10,
          "status": "completed",
          "segments": [
            { "id": "\(UUID().uuidString)", "index": 0, "startTime": 0, "endTime": 5, "text": "hi" }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let m = try decoder.decode(Meeting.self, from: Data(json.utf8))
        #expect(m.segments.first?.speaker == nil)
        #expect(m.speakerNames == nil)
        #expect(m.hasSpeakerLabels == false)

        // round-trip: encode → decode keeps the same (no field loss, speaker key omitted when nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(m)
        let m2 = try decoder.decode(Meeting.self, from: data)
        #expect(m2.segments.first?.text == "hi")
        #expect(m2.segments.first?.speaker == nil)
        #expect(m2.speakerNames == nil)
    }

    // MARK: - 9. iOS-specific: legacy stored speakerCount / diarizationStatus / diarizationJobId

    @Test("legacy JSON with stored speakerCount/diarizationStatus decodes (keys ignored, not re-encoded)")
    func legacyVestigialFields() throws {
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "title": "Legacy Vestigial",
          "createdAt": "2026-01-01T00:00:00Z",
          "duration": 10,
          "status": "completed",
          "speakerCount": 3,
          "diarizationStatus": "completed",
          "diarizationJobId": "job-123",
          "segments": [
            { "id": "\(UUID().uuidString)", "index": 0, "startTime": 0, "endTime": 5, "text": "hi", "speaker": "spk_0" },
            { "id": "\(UUID().uuidString)", "index": 1, "startTime": 5, "endTime": 10, "text": "yo", "speaker": "spk_1" }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let m = try decoder.decode(Meeting.self, from: Data(json.utf8))

        // legacy stored speakerCount ignored; computed value derives from actual segment speakers
        #expect(m.speakerCount == 2)
        #expect(m.detectedSpeakerIDs == ["spk_0", "spk_1"])

        // re-encode must NOT contain the vestigial keys
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(m)
        let str = String(data: data, encoding: .utf8) ?? ""
        #expect(!str.contains("speakerCount"))
        #expect(!str.contains("diarizationStatus"))
        #expect(!str.contains("diarizationJobId"))
        // but the speakers survive
        let m2 = try decoder.decode(Meeting.self, from: data)
        #expect(m2.segments[0].speaker == "spk_0")
        #expect(m2.segments[1].speaker == "spk_1")
    }
}
