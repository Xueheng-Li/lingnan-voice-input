import Testing
import Foundation
@testable import Voice2Text

@Suite("Diarization Speaker Merge Tests")
struct MeetingSpeakerMergeTests {

    // Helper: build a meeting with N simple segments.
    private func meeting(segments: [TranscriptSegment], names: [String: String]? = nil) -> Meeting {
        var m = Meeting(title: "Merge Test")
        m.status = .completed
        m.segments = segments
        m.speakerNames = names
        return m
    }

    private func seg(_ index: Int, _ text: String, _ source: TranscriptSource = .system,
                     speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(index: index, startTime: Double(index) * 5, endTime: Double(index) * 5 + 5,
                          text: text, source: source, speaker: speaker)
    }

    // MARK: - 1. stamps by index

    @Test("merge stamps speaker by index, default-labels new ids, leaves text/source untouched")
    func mergeStampsByIndex() {
        let m = meeting(segments: [
            seg(0, "hello", .microphone),
            seg(1, "world", .system),
            seg(2, "again", .system),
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
        // text + source untouched
        #expect(out.segments[0].text == "hello")
        #expect(out.segments[0].source == .microphone)
        #expect(out.segments[1].source == .system)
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
        // New run only assigns spk_0; spk_1 no longer referenced.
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
        let m = meeting(segments: [seg(0, "a", .system, speaker: "spk_0"), seg(1, "b")])
        // No assignment for index 0; assign index 99 which doesn't exist.
        let assigns = [SegmentSpeaker(index: 99, speaker: "spk_7")]
        let out = DiarizationService.merge(segmentSpeakers: assigns, into: m)
        #expect(out.segments[0].speaker == "spk_0")   // unchanged
        #expect(out.segments[1].speaker == nil)        // never assigned
    }

    // MARK: - 6. displayName resolution

    @Test("displayName prefers user name, falls back to ordered default, nil for unknown")
    func displayNameResolution() {
        let m = meeting(
            segments: [seg(0, "a", .system, speaker: "spk_0"), seg(1, "b", .system, speaker: "spk_1")],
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
            seg(0, "a", .system, speaker: "spk_5"),
            seg(1, "b", .system, speaker: "spk_2"),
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
            { "id": "\(UUID().uuidString)", "index": 0, "startTime": 0, "endTime": 5, "text": "hi", "source": "system" }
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
}
