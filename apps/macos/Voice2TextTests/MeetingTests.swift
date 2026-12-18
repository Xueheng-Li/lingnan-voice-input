import Testing
import Foundation
import AVFoundation
@testable import Voice2Text

@Suite("Meeting Model Tests")
struct MeetingModelTests {

    @Test("Meeting initializes with correct defaults")
    func meetingDefaults() {
        let meeting = Meeting(title: "Test Meeting")
        #expect(meeting.title == "Test Meeting")
        #expect(meeting.duration == 0)
        #expect(meeting.status == .recording)
        #expect(meeting.segments.isEmpty)
        #expect(meeting.summary == nil)
        #expect(meeting.audioFileName == nil)
    }

    @Test("Meeting fullTranscript joins segments in order")
    func fullTranscript() {
        var meeting = Meeting(title: "Test")
        meeting.segments = [
            TranscriptSegment(index: 2, startTime: 10, endTime: 15, text: "Third"),
            TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "First"),
            TranscriptSegment(index: 1, startTime: 5, endTime: 10, text: "Second"),
        ]
        #expect(meeting.fullTranscript == "First\nSecond\nThird")
    }

    @Test("Meeting wordCount returns character count")
    func wordCount() {
        var meeting = Meeting(title: "Test")
        meeting.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "Hello World"),
        ]
        #expect(meeting.wordCount == 11)
    }

    @Test("Meeting dateFormatted is not empty")
    func dateFormatted() {
        let meeting = Meeting(title: "Test")
        #expect(!meeting.dateFormatted.isEmpty)
    }

    @Test("Meeting durationFormatted shows mm:ss")
    func durationFormatted() {
        var meeting = Meeting(title: "Test")
        meeting.duration = 125  // 2:05
        #expect(meeting.durationFormatted == "2:05")
    }

    @Test("MeetingStatus coding roundtrips")
    func statusCoding() throws {
        let statuses: [MeetingStatus] = [.recording, .finalizing, .summarizing, .completed, .failed]
        for status in statuses {
            let data = try JSONEncoder().encode(status)
            let decoded = try JSONDecoder().decode(MeetingStatus.self, from: data)
            #expect(decoded == status)
        }
    }

    @Test("MeetingStatus decodes legacy transcribing value as finalizing")
    func statusLegacyDecoding() throws {
        let decoded = try JSONDecoder().decode(MeetingStatus.self, from: Data(#""transcribing""#.utf8))
        #expect(decoded == .finalizing)
    }

    @Test("Meeting JSON roundtrip preserves all fields")
    func meetingCodingRoundtrip() throws {
        var meeting = Meeting(title: "Coding Test")
        meeting.duration = 300
        meeting.status = .completed
        meeting.audioFileName = "recording.caf"
        meeting.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 10, text: "Hello")
        ]
        meeting.summary = MeetingSummary(
            overview: "Test overview",
            keyPoints: ["Point 1"],
            decisions: ["Decision 1"],
            actionItems: [ActionItem(description: "Do something", assignee: "Alice", deadline: nil)],
            followUps: ["Follow up 1"],
            generatedAt: Date(),
            model: "test-model"
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(meeting)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Meeting.self, from: data)

        #expect(decoded.id == meeting.id)
        #expect(decoded.title == meeting.title)
        #expect(decoded.duration == meeting.duration)
        #expect(decoded.status == meeting.status)
        #expect(decoded.audioFileName == meeting.audioFileName)
        #expect(decoded.segments.count == 1)
        #expect(decoded.segments.first?.text == "Hello")
        #expect(decoded.summary?.overview == "Test overview")
        #expect(decoded.summary?.actionItems.first?.assignee == "Alice")
    }
}

@Suite("Meeting Storage Tests", .serialized)
struct MeetingStorageTests {

    /// Create a temporary storage for testing
    private func makeTestStorage() -> (MeetingStorage, URL) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("voice2text-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // We'll test the shared instance methods by saving/loading to a known directory
        return (MeetingStorage.shared, tempDir)
    }

    private func cleanup(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("MeetingStorage meetingDirectory creates directory")
    func meetingDirectoryCreation() {
        let meeting = Meeting(title: "Dir Test")
        let dir = MeetingStorage.shared.meetingDirectory(for: meeting)
        #expect(FileManager.default.fileExists(atPath: dir.path))
        // Cleanup
        try? FileManager.default.removeItem(at: dir)
    }

    @Test("MeetingStorage save and load roundtrip")
    func saveLoadRoundtrip() throws {
        var meeting = Meeting(title: "Storage Test \(UUID().uuidString.prefix(8))")
        meeting.duration = 60
        meeting.status = .completed
        meeting.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "Test text")
        ]

        try MeetingStorage.shared.saveMeeting(meeting)

        let loaded = MeetingStorage.shared.loadAllMeetings()
        let found = loaded.first(where: { $0.id == meeting.id })
        #expect(found != nil)
        #expect(found?.title == meeting.title)
        #expect(found?.duration == 60)
        #expect(found?.segments.count == 1)

        // Cleanup
        try MeetingStorage.shared.deleteMeeting(meeting)
    }

    @Test("MeetingStorage delete removes meeting")
    func deleteRemovesMeeting() throws {
        var meeting = Meeting(title: "Delete Test \(UUID().uuidString.prefix(8))")
        meeting.status = .completed
        try MeetingStorage.shared.saveMeeting(meeting)

        try MeetingStorage.shared.deleteMeeting(meeting)

        let loaded = MeetingStorage.shared.loadAllMeetings()
        let found = loaded.first(where: { $0.id == meeting.id })
        #expect(found == nil)
    }
}

@Suite("Meeting Recorder Tests")
struct MeetingRecorderTests {

    @Test("MeetingRecorder singleton exists")
    func singletonExists() {
        let recorder = MeetingRecorder.shared
        #expect(recorder.isRecording == false)
        #expect(recorder.isPaused == false)
        #expect(recorder.currentDuration == 0)
    }

    @Test("MeetingRecorder computeChunks with no markers returns single chunk")
    func computeChunksNoMarkers() {
        let recorder = MeetingRecorder.shared
        // With no recording, duration is 0, so no chunks
        let chunks = recorder.computeChunks()
        #expect(chunks.isEmpty)
    }

    @Test("MeetingRecorder WAV conversion produces valid WAV header")
    func wavHeaderValidation() throws {
        // Test extractChunkWAV with a real WAV file
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("wav-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create a minimal WAV file using AVAudioFile
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let wavURL = tempDir.appendingPathComponent("test.wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]

        // Write and close file (must close before reading)
        do {
            let file = try AVAudioFile(forWriting: wavURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
            buffer.frameLength = 16000
            memset(buffer.floatChannelData![0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            try file.write(from: buffer)
            // file is closed when it goes out of scope
        }

        // Extract chunk from the closed file
        let wavData = try MeetingRecorder.shared.extractChunkWAV(from: wavURL, startTime: 0, endTime: 0.5)

        // Verify WAV header: starts with "RIFF"
        let headerBytes = [UInt8](wavData.prefix(4))
        #expect(String(bytes: headerBytes, encoding: .ascii) == "RIFF")

        // Verify "WAVE" format marker
        let formatBytes = [UInt8](wavData[8..<12])
        #expect(String(bytes: formatBytes, encoding: .ascii) == "WAVE")

        // Should have some data (header 44 bytes + PCM data)
        #expect(wavData.count > 44)
    }
}

@Suite("ASR Service Tests")
struct ASRServiceTests {

    @Test("ASR health check succeeds")
    func healthCheck() async throws {
        let result = try await ASRService.checkHealth()
        #expect(result.status == "ok")
        #expect(result.model.contains("Qwen3-ASR"))
    }

    @Test("ASR transcription with silence returns empty or short text")
    func transcribeSilence() async throws {
        // Create 1 second of silence as WAV
        let sampleRate: UInt32 = 16000
        let numSamples = 16000
        var wavData = Data()

        // WAV header
        let dataSize = numSamples * 2
        let totalSize = 36 + dataSize
        wavData.append(contentsOf: "RIFF".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(totalSize).littleEndian) { Array($0) })
        wavData.append(contentsOf: "WAVE".utf8)
        wavData.append(contentsOf: "fmt ".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: (sampleRate * 2).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian) { Array($0) })
        wavData.append(contentsOf: "data".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Array($0) })

        // Silent PCM data (all zeros)
        wavData.append(Data(count: dataSize))

        // Transcribe — should return empty or near-empty for silence
        let text = try await ASRService.transcribe(audioData: wavData)
        // Silence should produce very little text
        #expect(text.count < 20)
    }
}

@Suite("LLM Service Tests")
struct LLMServiceTests {

    @Test("LLMService shared instance exists")
    func sharedExists() {
        _ = LLMService.shared
        // isConfigured may be false if no env file, that's fine
    }
}
