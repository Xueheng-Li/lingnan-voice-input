import AVFoundation
import Foundation
import os

@Observable
class MeetingRecorder {
    static let shared = MeetingRecorder()

    private var audioEngine = AVAudioEngine()
    private var audioFile: AVAudioFile?
    private var audioConverter: AVAudioConverter?
    private var recordingFileURL: URL?
    private var useWAVFallback = false
    private var durationTimer: Timer?
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?

    // Public state (main thread only)
    var isRecording = false
    var isPaused = false
    var duration: TimeInterval = 0
    var currentRMS: Float = 0

    // Live transcription state (main thread only)
    var liveSegments: [TranscriptSegment] = []
    private var segmentDispatchTask: Task<Void, Never>?
    private var pendingASRTasks: [Task<Void, Never>] = []
    private var nextSegmentIndex: Int = 0
    private(set) var tailSegmentInfo: (startFrame: Int64, samples: [Float])?

    private let targetSampleRate: Double = 16000
    private let targetChannels: AVAudioChannelCount = 1
    private let silenceThreshold: Float = 0.01

    // Thread-safe internal state (accessed from audio thread + main thread)
    private struct InternalState {
        var isActive = false
        var isPausedAtomic = false
        var framesWritten: Int64 = 0
        var currentSilenceStart: TimeInterval?

        // Sliding segment buffer: PCM samples for current uncommitted segment
        var segmentBuffer: [Float] = []
        var segmentBufferStartFrame: Int64 = 0

        // Audio thread writes splitFrame, main thread consumes and clears
        var pendingSegmentEndFrame: Int64? = nil

        static let minSegmentSamples = 16000 * 5    // 5s minimum segment
        static let maxSegmentSamples = 16000 * 45   // 45s forced split
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: InternalState())

    private init() {}

    // MARK: - Recording Control

    func startRecording(to directory: URL) throws -> URL {
        guard !isRecording else { throw MeetingRecorderError.alreadyRecording }

        // Reset state
        duration = 0
        isPaused = false
        liveSegments = []
        nextSegmentIndex = 0
        pendingASRTasks = []
        tailSegmentInfo = nil
        stateLock.withLock { $0 = InternalState() }

        // Setup audio session
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
        try session.setActive(true)

        // Setup audio converter (native format → 16kHz mono float32)
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: false
        ) else {
            throw MeetingRecorderError.fileError("Cannot create output audio format")
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw MeetingRecorderError.fileError("Cannot create audio converter")
        }
        audioConverter = converter

        // Try AAC/CAF first, fallback to PCM/WAV
        let fileURL = try createAudioFile(in: directory, outputFormat: outputFormat)
        recordingFileURL = fileURL

        // Install tap at native format — we convert in processBuffer
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            // Read flags from lock-protected state (avoids data race with main thread)
            let active = self.stateLock.withLock { $0.isActive && !$0.isPausedAtomic }
            guard active else { return }
            self.processBuffer(buffer)
        }

        try audioEngine.start()
        isRecording = true
        stateLock.withLock { $0.isActive = true }

        // Duration timer — must run on main thread for @Observable safety
        DispatchQueue.main.async {
            self.durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, !self.isPaused else { return }
                self.duration += 0.1
            }
        }

        // Start silence-triggered segment dispatch loop
        startSegmentDispatchLoop()

        setupInterruptionObserver()
        setupConfigChangeObserver()
        return fileURL
    }

    private func createAudioFile(in directory: URL, outputFormat: AVAudioFormat) throws -> URL {
        // Try AAC first (5x compression)
        do {
            let cafURL = directory.appendingPathComponent("recording.caf")
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            audioFile = try AVAudioFile(
                forWriting: cafURL,
                settings: aacSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            useWAVFallback = false
            return cafURL
        } catch {
            // Fallback to PCM WAV (16kHz AAC may not be supported on all devices)
            let wavURL = directory.appendingPathComponent("recording.wav")
            let wavSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
            ]
            audioFile = try AVAudioFile(
                forWriting: wavURL,
                settings: wavSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            useWAVFallback = true
            return wavURL
        }
    }

    func stopRecording() -> (url: URL, duration: TimeInterval)? {
        guard isRecording, let url = recordingFileURL else { return nil }

        // Set flags to false FIRST to stop the audio tap from writing
        stateLock.withLock { $0.isActive = false; $0.isPausedAtomic = false }
        isRecording = false
        isPaused = false

        // Stop segment dispatch loop
        segmentDispatchTask?.cancel()
        segmentDispatchTask = nil

        // Extract remaining segment buffer as tail
        let tailInfo = stateLock.withLock { state -> (startFrame: Int64, samples: [Float])? in
            guard state.segmentBuffer.count > 0 else { return nil }
            return (startFrame: state.segmentBufferStartFrame, samples: state.segmentBuffer)
        }
        tailSegmentInfo = tailInfo

        // Clean up
        durationTimer?.invalidate()
        durationTimer = nil

        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()

        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }

        // Close audio file — setting to nil flushes and closes the file
        audioFile = nil
        audioConverter = nil

        // Deactivate audio session
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        return (url: url, duration: duration)
    }

    func pauseRecording() {
        guard isRecording, !isPaused else { return }
        isPaused = true
        stateLock.withLock { $0.isPausedAtomic = true }
    }

    func resumeRecording() {
        guard isRecording, isPaused else { return }
        isPaused = false
        stateLock.withLock { $0.isPausedAtomic = false }
    }

    // MARK: - Audio Processing

    private func processBuffer(_ buffer: AVAudioPCMBuffer) {
        // Capture audioFile locally to prevent race with stopRecording() nil-out
        guard let converter = audioConverter, let currentFile = audioFile else { return }

        // Convert native format → 16kHz mono float32
        let ratio = buffer.format.sampleRate / targetSampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) / ratio))
        guard let convertedBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: capacity
        ) else { return }

        var error: NSError?
        var hasData = true
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if hasData {
                hasData = false
                outStatus.pointee = .haveData
                return buffer
            } else {
                outStatus.pointee = .noDataNow
                return nil
            }
        }

        converter.convert(to: convertedBuffer, error: &error, withInputFrom: inputBlock)
        guard error == nil, convertedBuffer.frameLength > 0 else { return }

        guard let channelData = convertedBuffer.floatChannelData else { return }
        let frameCount = Int(convertedBuffer.frameLength)

        // Copy samples to a safe Array before crossing thread boundaries
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))

        // Calculate RMS for visualization
        var sumSquares: Float = 0
        for s in samples {
            sumSquares += s * s
        }
        let rms = sqrt(sumSquares / Float(frameCount))
        DispatchQueue.main.async { self.currentRMS = rms }

        // Thread-safe: track silence + append to segment buffer + count frames
        stateLock.withLock { state in
            let currentTime = Double(state.framesWritten) / self.targetSampleRate

            // Track silence and trigger segment splits
            if rms < self.silenceThreshold {
                if state.currentSilenceStart == nil {
                    state.currentSilenceStart = currentTime
                }
            } else {
                if let start = state.currentSilenceStart {
                    let silenceDuration = currentTime - start
                    if silenceDuration >= 1.0 {
                        // Silence ended — check if we should split
                        let bufferSamples = state.segmentBuffer.count
                        if bufferSamples >= InternalState.minSegmentSamples && state.pendingSegmentEndFrame == nil {
                            // Split at silence midpoint
                            let silenceMidTime = start + silenceDuration / 2
                            let splitFrame = Int64(silenceMidTime * self.targetSampleRate)
                            state.pendingSegmentEndFrame = splitFrame
                        }
                    }
                    state.currentSilenceStart = nil
                }
            }

            // Append to segment buffer
            state.segmentBuffer.append(contentsOf: samples)
            state.framesWritten += Int64(frameCount)

            // Force-split if buffer exceeds max segment duration (no pending split yet)
            if state.segmentBuffer.count >= InternalState.maxSegmentSamples && state.pendingSegmentEndFrame == nil {
                state.pendingSegmentEndFrame = state.framesWritten
            }
        }

        // Write to file (AAC or WAV) — uses locally captured reference
        try? currentFile.write(from: convertedBuffer)
    }

    // MARK: - Segment Dispatch

    private func startSegmentDispatchLoop() {
        segmentDispatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { break }
                await self.checkAndDispatchSegment()
            }
        }
    }

    @MainActor
    private func checkAndDispatchSegment() {
        // Read and clear pending signal + extract committed samples
        let extracted = stateLock.withLock { state -> (samples: [Float], startFrame: Int64, endFrame: Int64)? in
            guard let endFrame = state.pendingSegmentEndFrame else { return nil }
            state.pendingSegmentEndFrame = nil

            // Calculate how many samples belong to the committed segment
            let segmentEndRelative = Int(endFrame - state.segmentBufferStartFrame)
            let sampleCount = min(max(segmentEndRelative, 0), state.segmentBuffer.count)
            guard sampleCount > 0 else { return nil }

            let samples = Array(state.segmentBuffer.prefix(sampleCount))
            let startFrame = state.segmentBufferStartFrame

            // Remove committed samples from buffer
            state.segmentBuffer.removeFirst(sampleCount)
            state.segmentBufferStartFrame += Int64(sampleCount)

            return (samples: samples, startFrame: startFrame, endFrame: endFrame)
        }

        guard let extracted else { return }

        let segmentIndex = nextSegmentIndex
        nextSegmentIndex += 1

        let startTime = Double(extracted.startFrame) / targetSampleRate
        let endTime = Double(extracted.endFrame) / targetSampleRate
        let wavData = samplesToWAV(extracted.samples)

        let task = Task {
            var text: String?
            // Try up to 2 times (1 retry)
            for attempt in 0..<2 {
                if Task.isCancelled { return }
                do {
                    text = try await ASRService.transcribe(audioData: wavData)
                    break
                } catch {
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                }
            }

            if Task.isCancelled { return }

            await MainActor.run {
                let segText = (text?.isEmpty == false) ? text! : "[转写失败]"
                let segment = TranscriptSegment(
                    index: segmentIndex,
                    startTime: startTime,
                    endTime: endTime,
                    text: segText
                )
                self.liveSegments.append(segment)
            }
        }

        pendingASRTasks.append(task)
    }

    // MARK: - Final Segments

    /// Finalize the live segment pipeline by waiting for in-flight segment ASR
    /// work and optionally transcribing the leftover tail audio. This does not
    /// rerun ASR over the full meeting recording.
    func awaitAllSegments() async -> [TranscriptSegment] {
        // 1. Wait for all recording-time ASR tasks
        for task in pendingASRTasks {
            await task.value
        }
        pendingASRTasks = []

        // 2. Transcribe tail segment (≥0.5s)
        if let tail = tailSegmentInfo, tail.samples.count >= Int(targetSampleRate * 0.5) {
            let wavData = samplesToWAV(tail.samples)
            let startTime = Double(tail.startFrame) / targetSampleRate
            let endTime = startTime + Double(tail.samples.count) / targetSampleRate
            if let text = try? await ASRService.transcribe(audioData: wavData), text.isEmpty == false {
                let seg = TranscriptSegment(
                    index: nextSegmentIndex,
                    startTime: startTime,
                    endTime: endTime,
                    text: text
                )
                await MainActor.run { liveSegments.append(seg) }
            }
            tailSegmentInfo = nil
        }

        // 3. Return sorted segments
        return await MainActor.run {
            liveSegments.sorted { $0.index < $1.index }
        }
    }

    // MARK: - Audio Engine Config Change (device plug/unplug, Bluetooth switch)

    private func setupConfigChangeObserver() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            print("[MeetingRecorder] Audio configuration changed, restarting engine...")

            let inputNode = self.audioEngine.inputNode
            inputNode.removeTap(onBus: 0)

            // Recreate converter with new input format
            let newInputFormat = inputNode.outputFormat(forBus: 0)
            guard let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: self.targetSampleRate,
                channels: self.targetChannels,
                interleaved: false
            ), let newConverter = AVAudioConverter(from: newInputFormat, to: outputFormat) else {
                print("[MeetingRecorder] Failed to recreate audio converter after config change")
                return
            }
            self.audioConverter = newConverter

            // Reinstall tap with new input format
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: newInputFormat) { [weak self] buffer, _ in
                guard let self else { return }
                let active = self.stateLock.withLock { $0.isActive && !$0.isPausedAtomic }
                guard active else { return }
                self.processBuffer(buffer)
            }

            do {
                try self.audioEngine.start()
                print("[MeetingRecorder] Engine restarted after config change")
            } catch {
                print("[MeetingRecorder] Failed to restart engine: \(error)")
            }
        }
    }

    // MARK: - Interruption Handling

    private func setupInterruptionObserver() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

            switch type {
            case .began:
                self.pauseRecording()
            case .ended:
                if let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if options.contains(.shouldResume) {
                        try? AVAudioSession.sharedInstance().setActive(true)
                        try? self.audioEngine.start()
                        self.resumeRecording()
                    }
                }
            @unknown default:
                break
            }
        }
    }

    // MARK: - WAV Conversion Helpers

    /// Convert raw float samples to 16-bit WAV data
    private func samplesToWAV(_ samples: [Float]) -> Data {
        let sampleRate = UInt32(targetSampleRate)

        var pcmData = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let int16 = Int16(clamped * Float(Int16.max))
            var le = int16.littleEndian
            pcmData.append(Data(bytes: &le, count: 2))
        }

        var wavData = createWAVHeader(dataSize: pcmData.count, sampleRate: sampleRate)
        wavData.append(pcmData)
        return wavData
    }

    private func createWAVHeader(dataSize: Int, sampleRate: UInt32 = 16000) -> Data {
        var header = Data()
        let totalSize = 36 + dataSize
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        header.append(contentsOf: "RIFF".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(totalSize).littleEndian) { Array($0) })
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) }) // PCM
        header.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        header.append(contentsOf: "data".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Array($0) })

        return header
    }
}

enum MeetingRecorderError: LocalizedError {
    case alreadyRecording
    case notRecording
    case fileError(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "Already recording"
        case .notRecording: return "Not recording"
        case .fileError(let msg): return "File error: \(msg)"
        }
    }
}
