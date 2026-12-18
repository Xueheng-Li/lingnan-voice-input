import Testing
import Foundation
@testable import Voice2Text

/// REAL-RUN integration test: drives the ACTUAL `DiarizationService.diarize` submit+poll client
/// against the LIVE local service on http://127.0.0.1:19528, then runs the PURE merge on the result.
///
/// Guarded so normal `test` runs SKIP gracefully when the service is down (health probe fails) —
/// this suite must NEVER make the default test run depend on a running diarization service.
@Suite("Diarization LIVE Integration (skips if :19528 down)")
struct DiarizationLiveIntegrationTests {

    private static let liveBaseURL = "http://127.0.0.1:19528"

    /// Optional fixture path provided via environment variable (mono 16k WAV with multiple speakers).
    private static var fixturePath: String {
        ProcessInfo.processInfo.environment["DIARIZATION_TEST_FIXTURE"] ?? ""
    }

    /// Defaults pointed at the live service, bypassing the test-gate in `storedBaseURLString`.
    private func liveDefaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "DiarizationLiveIntegrationTests")!
        d.set(Self.liveBaseURL, forKey: DiarizationService.defaultsKey)
        return d
    }

    /// Health probe — returns true only if the live service answers `status == ok`.
    private func serviceUp(_ defaults: UserDefaults) async -> Bool {
        (try? await DiarizationService.checkHealth(defaults: defaults))?.status == "ok"
    }

    @Test("live diarize submit+poll returns >=2 speakers + per-segment assignments; pure merge stamps by index")
    func liveDiarizeAndMerge() async throws {
        let defaults = liveDefaults()
        defer { UserDefaults().removePersistentDomain(forName: "DiarizationLiveIntegrationTests") }

        // SKIP gracefully if the service isn't running / fixture missing — don't fail the suite.
        guard FileManager.default.fileExists(atPath: Self.fixturePath) else {
            print("[skip] fixture missing at \(Self.fixturePath)")
            return
        }
        guard await serviceUp(defaults) else {
            print("[skip] diarization service down at \(Self.liveBaseURL)")
            return
        }

        let audioData = try Data(contentsOf: URL(fileURLWithPath: Self.fixturePath))

        // A handful of segment time-ranges spanning the ~29.7s clip (mirrors what a real meeting sends).
        let ranges: [SegmentTimeRange] = [
            SegmentTimeRange(index: 0, start: 0.0,  end: 6.0),
            SegmentTimeRange(index: 1, start: 6.0,  end: 12.0),
            SegmentTimeRange(index: 2, start: 12.0, end: 18.0),
            SegmentTimeRange(index: 3, start: 18.0, end: 24.0),
            SegmentTimeRange(index: 4, start: 24.0, end: 29.6),
        ]

        let result = try await DiarizationService.diarize(
            audioData: audioData,
            audioFileName: "multispeaker_zh.wav",
            segments: ranges,
            defaults: defaults)

        // --- Service-level assertions ---
        #expect(result.speaker_count >= 2, "expected >=2 speakers, got \(result.speaker_count)")
        let segSpeakers = result.segment_speakers ?? []
        #expect(!segSpeakers.isEmpty, "expected per-segment speaker assignments")
        print("[live] speaker_count=\(result.speaker_count) segment_speakers=\(segSpeakers.map { "\($0.index):\($0.speaker)" }.joined(separator: ","))")

        // --- Pure merge over a meeting whose segments mirror the ranges (with original text/source) ---
        var meeting = Meeting(title: "Live Diar Integration")
        meeting.status = .completed
        meeting.segments = ranges.map {
            TranscriptSegment(index: $0.index, startTime: $0.start, endTime: $0.end,
                              text: "原始文本-\($0.index)",
                              source: $0.index % 2 == 0 ? .microphone : .system,
                              speaker: nil)
        }
        let originalTexts = meeting.segments.map(\.text)
        let originalSources = meeting.segments.map(\.source)
        let originalTimes = meeting.segments.map { [$0.startTime, $0.endTime] }

        let merged = DiarizationService.merge(segmentSpeakers: segSpeakers, into: meeting)

        // Speaker stamped onto the RIGHT indices.
        let byIndex = Dictionary(segSpeakers.map { ($0.index, $0.speaker) }, uniquingKeysWith: { _, l in l })
        for s in merged.segments {
            let expected = byIndex[s.index]
            if let exp = expected, exp != "unknown", !exp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                #expect(s.speaker == exp, "index \(s.index): expected \(exp), got \(String(describing: s.speaker))")
            } else if expected == "unknown" {
                #expect(s.speaker == nil, "index \(s.index): unknown should map to nil")
            }
        }

        // text / source / times LEFT UNTOUCHED.
        #expect(merged.segments.map(\.text) == originalTexts, "merge must not touch text")
        #expect(merged.segments.map(\.source) == originalSources, "merge must not touch source")
        #expect(merged.segments.map { [$0.startTime, $0.endTime] } == originalTimes, "merge must not touch times")

        // At least one segment got a real speaker → speakerNames non-nil with defaults.
        let stampedIDs = Set(merged.segments.compactMap(\.speaker))
        if !stampedIDs.isEmpty {
            #expect(merged.speakerNames != nil)
            for id in stampedIDs { #expect(merged.speakerNames?[id] != nil, "missing default name for \(id)") }
        }
        print("[live] merged.speakerNames=\(String(describing: merged.speakerNames)) stampedIDs=\(stampedIDs.sorted())")
    }
}
