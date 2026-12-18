import AVFoundation
import XCTest
@testable import Voice2Text

/// End-to-end integration test for the REAL `MeetingRecorder` pipeline, driven WITHOUT a live
/// `SCStream` / screen-recording permission. It feeds hand-built 48 kHz PCM buffers through the
/// actual delegate entry points (`didOutputSystemAudio` / `didOutputMicrophoneAudio`), exercising
/// the production resample (`AVAudioConverter`) → `DualStreamMixer` → file-write → drain path, then
/// reads the written audio file back and asserts both tones survived with the correct duration.
///
/// Headless: uses the `startRecordingForTesting` seam (DEBUG-only) which performs the exact
/// production session setup but omits the SCStream + standalone AVAudioEngine (hardware/permission
/// dependent). No screen-recording or microphone permission is required to run this.
final class MeetingRecorderIntegrationTests: XCTestCase {

    private let systemSampleRate = 48000.0   // SCStream config: 48 kHz / stereo
    private let outputSampleRate = 16000.0   // recorder writes 16 kHz mono

    // MARK: - Buffer construction helpers

    /// Build a 48 kHz interleaved/deinterleaved float PCM buffer of a sine tone.
    /// - channels: 2 → stereo (system audio), 1 → mono (microphone).
    private func makeSineBuffer(
        freq: Double,
        frameCount: Int,
        startSample: Int,
        channels: AVAudioChannelCount,
        amp: Float = 0.4
    ) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: systemSampleRate,
            channels: channels,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let data = buffer.floatChannelData!
        for ch in 0..<Int(channels) {
            for i in 0..<frameCount {
                let t = Double(startSample + i) / systemSampleRate
                data[ch][i] = amp * Float(sin(2.0 * .pi * freq * t))
            }
        }
        return buffer
    }

    /// Goertzel single-frequency band energy (normalized by length), on 16 kHz output samples.
    private func bandEnergy(_ x: [Float], freq: Double, sampleRate: Double) -> Double {
        guard !x.isEmpty else { return 0 }
        let n = x.count
        let k = Double(n) * freq / sampleRate
        let w = 2.0 * .pi * k / Double(n)
        let coeff = 2.0 * cos(w)
        var s1 = 0.0, s2 = 0.0
        for sample in x {
            let s0 = Double(sample) + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }
        let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        return power / Double(n)
    }

    private func readAllSamples(_ url: URL) throws -> (samples: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            return ([], format.sampleRate)
        }
        try file.read(into: buffer)
        guard let channelData = buffer.floatChannelData else { return ([], format.sampleRate) }
        let n = Int(buffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: n))
        return (samples, format.sampleRate)
    }

    // MARK: - Core: real pipeline end-to-end

    @MainActor
    func testRealPipelineMixesBothTonesAtCorrectDuration() async throws {
        let recorder = MeetingRecorder.shared
        // Guard against leftover state from any prior test using the shared singleton.
        if recorder.isRecording { _ = await recorder.stopRecording() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRecorderIntegration_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // A dummy (never-started) capture object — the delegate signatures require one, but the
        // recorder's feed() never touches it. We do NOT call startRecording (which would wire the
        // SCStream/engine); we use the test seam, then drive the delegate methods directly.
        let dummyCapture = SystemAudioCapture()

        let fileURL = try recorder.startRecordingForTesting(to: tempDir, mode: .systemPlusMic)

        // Feed ~2 s of audio. System: 440 Hz stereo in 2048-frame blocks. Mic: 880 Hz mono in
        // 1500-frame blocks (deliberately different cadence) starting ~0.05 s later (cross-stream
        // offset). PTS increase realistically on a common timeline (seconds).
        let totalSeconds = 2.0
        let micOffset = 0.05
        let totalSystemFrames = Int(totalSeconds * systemSampleRate)
        let totalMicFrames = Int((totalSeconds - micOffset) * systemSampleRate)
        let systemBlock = 2048
        let micBlock = 1500
        // Anchor PTS at a realistic large CMClock host-time value (thousands of seconds).
        let basePTS = 12345.0

        var sysPos = 0
        var micPos = 0
        while sysPos < totalSystemFrames || micPos < totalMicFrames {
            if sysPos < totalSystemFrames {
                let n = min(systemBlock, totalSystemFrames - sysPos)
                let buf = makeSineBuffer(freq: 440, frameCount: n, startSample: sysPos, channels: 2)
                let pts = basePTS + Double(sysPos) / systemSampleRate
                recorder.systemAudioCapture(dummyCapture, didOutputSystemAudio: buf, pts: pts)
                sysPos += n
            }
            if micPos < totalMicFrames {
                let n = min(micBlock, totalMicFrames - micPos)
                let buf = makeSineBuffer(freq: 880, frameCount: n, startSample: micPos, channels: 1)
                let pts = basePTS + micOffset + Double(micPos) / systemSampleRate
                recorder.systemAudioCapture(dummyCapture, didOutputMicrophoneAudio: buf, pts: pts)
                micPos += n
            }
        }

        let stopResult = await recorder.stopRecording()
        XCTAssertNotNil(stopResult.payload, "stopRecording must return a result for an active test session")

        // The file is fully drained synchronously inside stopRecording (fileWriteQueue.sync).
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path),
                      "recording file must exist after stop")

        let (samples, sr) = try readAllSamples(fileURL)
        XCTAssertEqual(sr, outputSampleRate, accuracy: 1, "file must be 16 kHz mono output")

        // (A) Non-trivially long: ~2 s at 16 kHz ≈ 32000 samples. AAC priming/encoder edges and
        // the mixer latency window can trim/pad a little; require well over 1 s of real audio.
        XCTAssertGreaterThan(samples.count, Int(1.5 * outputSampleRate),
                             "output must be non-trivially long (>1.5 s)")

        // (B) Duration NOT doubled: must be close to the 2 s coverage span, not 4 s.
        let measuredDuration = Double(samples.count) / outputSampleRate
        XCTAssertLessThan(measuredDuration, totalSeconds + 0.5,
                          "duration must match coverage (~2 s), not be doubled")
        XCTAssertGreaterThan(measuredDuration, totalSeconds - 0.5,
                             "duration must not be truncated well below coverage")

        // (C) Both tones present with significant energy; the absent 660 Hz control is weak.
        let e440 = bandEnergy(samples, freq: 440, sampleRate: outputSampleRate)
        let e880 = bandEnergy(samples, freq: 880, sampleRate: outputSampleRate)
        let e660 = bandEnergy(samples, freq: 660, sampleRate: outputSampleRate)
        XCTAssertGreaterThan(e440, e660 * 8,
                             "440 Hz (system) must be strongly present — system stream not lost")
        XCTAssertGreaterThan(e880, e660 * 8,
                             "880 Hz (mic) must be strongly present — mic stream not lost")
        // Absolute floor so a near-silent file can't pass on ratios alone.
        XCTAssertGreaterThan(e440, 1e-4, "440 Hz must carry real energy")
        XCTAssertGreaterThan(e880, 1e-4, "880 Hz must carry real energy")

        // (D) Cross-stream offset preserved: the first ~0.05 s contains 440 Hz (system) but the
        // mic (880 Hz) has not started yet → system dominates the leading window.
        let preCount = Int(micOffset * outputSampleRate)
        if samples.count > preCount {
            let pre = Array(samples.prefix(preCount))
            let pre440 = bandEnergy(pre, freq: 440, sampleRate: outputSampleRate)
            let pre880 = bandEnergy(pre, freq: 880, sampleRate: outputSampleRate)
            XCTAssertGreaterThan(pre440, pre880,
                                 "before mic onset the leading window should be system-dominant")
        }

        // The crash-safe default writes WAV — confirm the produced file is .wav.
        XCTAssertEqual(fileURL.pathExtension.lowercased(), "wav",
                       "R4 crash-safe default must record WAV/PCM")

        // Diagnostics for the report.
        print("[IntegrationTest] file=\(fileURL.lastPathComponent) samples=\(samples.count) " +
              "duration=\(String(format: "%.3f", measuredDuration))s " +
              "e440=\(String(format: "%.3e", e440)) e880=\(String(format: "%.3e", e880)) " +
              "e660=\(String(format: "%.3e", e660))")
    }

    // MARK: - Source attribution accuracy through the REAL pipeline (R4 §2.3)

    /// Feed TEMPORALLY ALTERNATING single-source tones (system-only window, then mic-only window,
    /// then both) through the real resample → mixer → segmentation chain, then assert the recorder's
    /// `decideSegmentSource` produced the right labels — via the DEBUG `lastDecidedSources` probe,
    /// which records each decided source inside the same stateLock critical section. This bypasses
    /// ASR entirely (sine tones never transcribe), verifying "real RMS → real accumulation → real
    /// decision" headlessly. Covers .system, .microphone, and .mixed in one run.
    @MainActor
    func testSegmentSourceAttributionAlternatingSingleSource() async throws {
        let recorder = MeetingRecorder.shared
        if recorder.isRecording { _ = await recorder.stopRecording() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceAccuracy_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dummyCapture = SystemAudioCapture()
        _ = try recorder.startRecordingForTesting(to: tempDir, mode: .systemPlusMic)

        let basePTS = 5000.0
        let block = 2048

        // Feed `seconds` on a shared timeline. BOTH streams are always fed (so the mixer aligns by
        // PTS and per-source RMS stays honest); the inactive source is fed real SILENCE (amp 0)
        // rather than skipped, otherwise the mixer would zero-fill and the segment over the whole
        // run would collapse to one .mixed. `sysAmp`/`micAmp` set each source's level this window.
        var cursor = 0
        func feed(seconds: Double, sysAmp: Float, micAmp: Float) {
            let frames = Int(seconds * systemSampleRate)
            var pos = 0
            while pos < frames {
                let n = min(block, frames - pos)
                let sBuf = makeSineBuffer(freq: 440, frameCount: n, startSample: cursor, channels: 2, amp: sysAmp)
                recorder.systemAudioCapture(dummyCapture, didOutputSystemAudio: sBuf,
                                            pts: basePTS + Double(cursor) / systemSampleRate)
                let mBuf = makeSineBuffer(freq: 880, frameCount: n, startSample: cursor, channels: 1, amp: micAmp)
                recorder.systemAudioCapture(dummyCapture, didOutputMicrophoneAudio: mBuf,
                                            pts: basePTS + Double(cursor) / systemSampleRate)
                cursor += n
                pos += n
            }
        }

        // Window 1: ~7s system-only (440 Hz strong, mic silent) → expect .system.
        feed(seconds: 7.0, sysAmp: 0.5, micAmp: 0.0)
        // Silence gap (both silent) ≥ minSilenceDuration to force a segment boundary.
        feed(seconds: 0.6, sysAmp: 0.0, micAmp: 0.0)
        // Window 2: ~7s mic-only (880 Hz strong, system silent) → expect .microphone.
        feed(seconds: 7.0, sysAmp: 0.0, micAmp: 0.5)
        feed(seconds: 0.6, sysAmp: 0.0, micAmp: 0.0)
        // Window 3: ~7s both strong → expect .mixed.
        feed(seconds: 7.0, sysAmp: 0.5, micAmp: 0.5)

        // Force the final partial segment to flush.
        _ = await recorder.stopRecording()

        let decided = recorder.lastDecidedSources
        print("[SourceAccuracy] decidedSources=\(decided.map { $0.rawValue })")

        // Tolerate leading/trailing .unknown (silence) segments; assert the ORDERED non-unknown
        // sources contain the expected system → microphone → mixed progression.
        let meaningful = decided.filter { $0 != .unknown }
        XCTAssertTrue(meaningful.contains(.system), "system-only window must yield a .system segment")
        XCTAssertTrue(meaningful.contains(.microphone), "mic-only window must yield a .microphone segment")
        XCTAssertTrue(meaningful.contains(.mixed), "both-active window must yield a .mixed segment")
        // Order: first meaningful is .system, last is .mixed.
        XCTAssertEqual(meaningful.first, .system, "first window is system-dominant")
        XCTAssertEqual(meaningful.last, .mixed, "last window is cross-talk → mixed")
        // .microphone must appear AFTER the first .system and BEFORE the .mixed.
        if let sIdx = meaningful.firstIndex(of: .system),
           let mIdx = meaningful.firstIndex(of: .microphone),
           let xIdx = meaningful.lastIndex(of: .mixed) {
            XCTAssertLessThan(sIdx, mIdx, "system window precedes mic window")
            XCTAssertLessThan(mIdx, xIdx, "mic window precedes mixed window")
        } else {
            XCTFail("expected all three sources present in order; got \(meaningful)")
        }
    }

    /// Degrade-boundary case (MAJOR-1): a segment that begins with system energy then degrades to
    /// mic-only must NOT be mislabeled `.system`/`.mixed`. We feed system audio, call
    /// `degradeToMicOnly()` (which now zeroes the per-segment accumulators), feed mic-only, and
    /// assert the post-degrade segment resolves `.microphone`.
    @MainActor
    func testDegradeBoundaryResetsSourceAccumulators() async throws {
        let recorder = MeetingRecorder.shared
        if recorder.isRecording { _ = await recorder.stopRecording() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DegradeBoundary_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dummyCapture = SystemAudioCapture()
        _ = try recorder.startRecordingForTesting(to: tempDir, mode: .systemPlusMic)

        let basePTS = 9000.0
        let block = 2048
        var cursor = 0
        func feed(seconds: Double, sysAmp: Float, micAmp: Float) {
            let frames = Int(seconds * systemSampleRate)
            var pos = 0
            while pos < frames {
                let n = min(block, frames - pos)
                let sBuf = makeSineBuffer(freq: 440, frameCount: n, startSample: cursor, channels: 2, amp: sysAmp)
                recorder.systemAudioCapture(dummyCapture, didOutputSystemAudio: sBuf,
                                            pts: basePTS + Double(cursor) / systemSampleRate)
                let mBuf = makeSineBuffer(freq: 880, frameCount: n, startSample: cursor, channels: 1, amp: micAmp)
                recorder.systemAudioCapture(dummyCapture, didOutputMicrophoneAudio: mBuf,
                                            pts: basePTS + Double(cursor) / systemSampleRate)
                cursor += n
                pos += n
            }
        }

        // ~3s of system energy accumulates in the current (in-flight) segment.
        feed(seconds: 3.0, sysAmp: 0.5, micAmp: 0.0)
        // Degrade: SCStream dies → switch to mic-only. The fix zeroes seg* accumulators so the
        // system energy captured above does NOT bleed into the next segment's decision.
        // The test seam executes the same mode flip + accumulator reset without opening hardware.
        // After degrade `feed` continues calling didOutputSystemAudio, but the .micOnly effectiveMode
        // gate drops those system buffers — exactly as production does — so only mic is captured.
        recorder.transitionToMicOnlyForTesting()
        // Silence gap to cleanly close the pre-degrade segment.
        feed(seconds: 0.6, sysAmp: 0.0, micAmp: 0.0)
        // ~7s mic-only AFTER degrade → this becomes a full segment that must resolve .microphone.
        feed(seconds: 7.0, sysAmp: 0.0, micAmp: 0.5)

        _ = await recorder.stopRecording()

        let decided = recorder.lastDecidedSources.filter { $0 != .unknown }
        print("[DegradeBoundary] decidedSources=\(recorder.lastDecidedSources.map { $0.rawValue })")
        // The post-degrade mic-only content must be attributed .microphone (NOT .system/.mixed).
        XCTAssertTrue(decided.contains(.microphone),
                      "post-degrade mic-only segment must be attributed .microphone")
        XCTAssertEqual(decided.last, .microphone,
                       "the final (post-degrade) segment must resolve .microphone, not bleed system energy")
    }
}
