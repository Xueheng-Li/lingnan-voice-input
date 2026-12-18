import AVFoundation
import Foundation
import os

@Observable
final class VoiceMemoSegmentedRecorder {
    private struct PendingASRTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    static let shared = VoiceMemoSegmentedRecorder()

    private var audioEngine = AVAudioEngine()
    private var audioConverter: AVAudioConverter?
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?
    private var segmentDispatchTask: Task<Void, Never>?
    private var pendingASRTasks: [PendingASRTask] = []
    private var nextSegmentIndex: Int = 0
    private(set) var tailSegmentInfo: (startFrame: Int64, samples: [Float])?

    // R3: full-recording audio file sink (WAV, 16k mono Float32).
    // Lock protects audioFile reference + nil-out across audio render thread
    // and main-thread teardown paths.
    private let audioWriteLock = OSAllocatedUnfairLock<AudioFileState>(initialState: .init())
    private struct AudioFileState {
        var file: AVAudioFile?
        var url: URL?
    }
    private(set) var lastRecordedAudioURL: URL?
    private(set) var lastRecordedDuration: TimeInterval?

    var isRecording = false
    var currentRMS: Float = 0
    var liveSegments: [TranscriptSegment] = []
    var interruptionMessage: String?

    private let targetSampleRate: Double = 16000
    private let targetChannels: AVAudioChannelCount = 1
    private let silenceThreshold: Float = 0.01

    private struct InternalState {
        var isActive = false
        var framesWritten: Int64 = 0
        var currentSilenceStart: TimeInterval?
        var segmentBuffer: [Float] = []
        var segmentBufferStartFrame: Int64 = 0
        var pendingSegmentEndFrame: Int64?

        static let minSegmentSamples = 16000 * 5
        static let maxSegmentSamples = 16000 * 45
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: InternalState())

    private init() {}

    func startRecording(audioOutputURL: URL? = nil) throws {
        guard !isRecording else { throw RecorderError.alreadyRecording }

        liveSegments = []
        currentRMS = 0
        interruptionMessage = nil
        nextSegmentIndex = 0
        pendingASRTasks = []
        tailSegmentInfo = nil
        lastRecordedAudioURL = nil
        lastRecordedDuration = nil
        stateLock.withLock { $0 = InternalState() }
        audioWriteLock.withLock { $0 = AudioFileState() }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: false
        ) else {
            throw RecorderError.audioSetupFailed("Cannot create output audio format")
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw RecorderError.audioSetupFailed("Cannot create audio converter")
        }
        audioConverter = converter

        if let url = audioOutputURL {
            // Ensure parent directory exists.
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // If a stale file exists from a previous session at this exact URL, remove it
            // so AVAudioFile starts a fresh WAV (it would otherwise truncate, but be explicit).
            try? FileManager.default.removeItem(at: url)

            var settings: [String: Any] = outputFormat.settings
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVSampleRateKey] = targetSampleRate
            settings[AVNumberOfChannelsKey] = targetChannels
            settings[AVLinearPCMBitDepthKey] = 32
            settings[AVLinearPCMIsFloatKey] = true
            settings[AVLinearPCMIsBigEndianKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
            do {
                let file = try AVAudioFile(
                    forWriting: url,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                audioWriteLock.withLock {
                    $0.file = file
                    $0.url = url
                }
                lastRecordedAudioURL = url
            } catch {
                audioWriteLock.withLock { $0 = AudioFileState() }
                lastRecordedAudioURL = nil
                os_log("VoiceMemoSegmentedRecorder: failed to create audio file: %{public}@",
                       String(describing: error))
            }
        }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let active = self.stateLock.withLock { $0.isActive }
            guard active else { return }
            self.processBuffer(buffer)
        }

        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            audioConverter = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }

        isRecording = true
        stateLock.withLock { $0.isActive = true }
        startSegmentDispatchLoop()
        setupInterruptionObserver()
        setupConfigChangeObserver()
    }

    func stopRecording() throws {
        guard isRecording else { throw RecorderError.notRecording }

        stateLock.withLock { $0.isActive = false }
        isRecording = false

        segmentDispatchTask?.cancel()
        segmentDispatchTask = nil

        let frames = stateLock.withLock { $0.framesWritten }
        if frames > 0 {
            lastRecordedDuration = Double(frames) / targetSampleRate
        }

        tailSegmentInfo = stateLock.withLock { state in
            guard state.segmentBuffer.isEmpty == false else { return nil }
            return (startFrame: state.segmentBufferStartFrame, samples: state.segmentBuffer)
        }

        tearDownEngine()
    }

    func forceStop() {
        stateLock.withLock { $0.isActive = false }
        isRecording = false
        let frames = stateLock.withLock { $0.framesWritten }
        if frames > 0 {
            lastRecordedDuration = Double(frames) / targetSampleRate
        }
        tearDownEngine()
        segmentDispatchTask?.cancel()
        segmentDispatchTask = nil
        interruptionMessage = nil
        for entry in pendingASRTasks {
            entry.task.cancel()
        }
        pendingASRTasks = []
        tailSegmentInfo = nil
        stateLock.withLock { $0 = InternalState() }
        liveSegments = []
        currentRMS = 0
        nextSegmentIndex = 0
    }

    func awaitAllSegments() async -> [TranscriptSegment] {
        let tasks = pendingASRTasks.map(\.task)
        for task in tasks {
            await task.value
        }
        pendingASRTasks = []

        if let tail = tailSegmentInfo, tail.samples.count >= Int(targetSampleRate * 0.5) {
            let wavData = samplesToWAV(tail.samples)
            let startTime = Double(tail.startFrame) / targetSampleRate
            let endTime = startTime + Double(tail.samples.count) / targetSampleRate
            if let text = try? await ASRService.transcribe(audioData: wavData),
               text.isEmpty == false {
                let segment = TranscriptSegment(
                    index: nextSegmentIndex,
                    startTime: startTime,
                    endTime: endTime,
                    text: text
                )
                await MainActor.run {
                    liveSegments.append(segment)
                }
                nextSegmentIndex += 1
            }
            tailSegmentInfo = nil
        }

        return await MainActor.run {
            liveSegments.sorted { $0.index < $1.index }
        }
    }

    private func processBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let converter = audioConverter else { return }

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

        // R3: persist converted (16k mono Float32) PCM to audio.wav.
        // Lock against teardown nil-out; once a write throws we drop the sink
        // and continue with the in-memory ASR path so transcription is unaffected.
        audioWriteLock.withLock { state in
            guard let file = state.file else { return }
            do {
                try file.write(from: convertedBuffer)
            } catch {
                state.file = nil
            }
        }

        guard let channelData = convertedBuffer.floatChannelData else { return }

        let frameCount = Int(convertedBuffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))

        var sumSquares: Float = 0
        for sample in samples {
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameCount))
        DispatchQueue.main.async {
            self.currentRMS = rms
        }

        stateLock.withLock { state in
            let currentTime = Double(state.framesWritten) / self.targetSampleRate

            if rms < self.silenceThreshold {
                if state.currentSilenceStart == nil {
                    state.currentSilenceStart = currentTime
                }
            } else {
                if let silenceStart = state.currentSilenceStart {
                    let silenceDuration = currentTime - silenceStart
                    if silenceDuration >= 1.0,
                       state.segmentBuffer.count >= InternalState.minSegmentSamples,
                       state.pendingSegmentEndFrame == nil {
                        let silenceMidTime = silenceStart + silenceDuration / 2
                        state.pendingSegmentEndFrame = Int64(silenceMidTime * self.targetSampleRate)
                    }
                    state.currentSilenceStart = nil
                }
            }

            state.segmentBuffer.append(contentsOf: samples)
            state.framesWritten += Int64(frameCount)

            if state.segmentBuffer.count >= InternalState.maxSegmentSamples,
               state.pendingSegmentEndFrame == nil {
                state.pendingSegmentEndFrame = state.framesWritten
            }
        }
    }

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
        let extracted = stateLock.withLock { state -> (samples: [Float], startFrame: Int64, endFrame: Int64)? in
            guard let endFrame = state.pendingSegmentEndFrame else { return nil }
            state.pendingSegmentEndFrame = nil

            let relativeEnd = Int(endFrame - state.segmentBufferStartFrame)
            let sampleCount = min(max(relativeEnd, 0), state.segmentBuffer.count)
            guard sampleCount > 0 else { return nil }

            let samples = Array(state.segmentBuffer.prefix(sampleCount))
            let startFrame = state.segmentBufferStartFrame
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

        let taskID = UUID()
        let task = Task {
            defer {
                Task { @MainActor in
                    self.pendingASRTasks.removeAll { $0.id == taskID }
                }
            }
            guard Task.isCancelled == false else { return }
            let text = try? await ASRService.transcribe(audioData: wavData)
            guard Task.isCancelled == false else { return }
            guard let text, text.isEmpty == false else { return }

            let segment = TranscriptSegment(
                index: segmentIndex,
                startTime: startTime,
                endTime: endTime,
                text: text
            )
            await MainActor.run {
                liveSegments.append(segment)
            }
        }

        pendingASRTasks.append(PendingASRTask(id: taskID, task: task))
    }

    private func setupConfigChangeObserver() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }

            let inputNode = self.audioEngine.inputNode
            inputNode.removeTap(onBus: 0)

            let newInputFormat = inputNode.outputFormat(forBus: 0)
            guard let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: self.targetSampleRate,
                channels: self.targetChannels,
                interleaved: false
            ), let newConverter = AVAudioConverter(from: newInputFormat, to: outputFormat) else {
                return
            }
            self.audioConverter = newConverter

            inputNode.installTap(onBus: 0, bufferSize: 4096, format: newInputFormat) { [weak self] buffer, _ in
                guard let self else { return }
                let active = self.stateLock.withLock { $0.isActive }
                guard active else { return }
                self.processBuffer(buffer)
            }

            try? self.audioEngine.start()
        }
    }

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
                self.stateLock.withLock { $0.isActive = false }
                self.isRecording = false
                self.interruptionMessage = "录音被系统中断，已暂停当前语音备忘会话。"
            case .ended:
                guard let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt else { return }
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                guard options.contains(.shouldResume) else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                try? self.audioEngine.start()
                self.stateLock.withLock { $0.isActive = true }
                self.isRecording = true
                self.interruptionMessage = nil
            @unknown default:
                break
            }
        }
    }

    private func tearDownEngine() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        audioConverter = nil

        // R3: release the AVAudioFile reference. ARC dealloc closes the fd,
        // which finalizes the WAV header (data chunk size). After this point
        // the audio.wav is a valid, playable file.
        audioWriteLock.withLock { state in
            state.file = nil
            // Keep state.url around so callers can still query lastRecordedAudioURL.
        }

        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func samplesToWAV(_ samples: [Float]) -> Data {
        var pcmData = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let int16 = Int16(clamped * Float(Int16.max))
            var littleEndian = int16.littleEndian
            pcmData.append(Data(bytes: &littleEndian, count: 2))
        }

        var wavData = createWAVHeader(dataSize: pcmData.count, sampleRate: UInt32(targetSampleRate))
        wavData.append(pcmData)
        return wavData
    }

    private func createWAVHeader(dataSize: Int, sampleRate: UInt32) -> Data {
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
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        header.append(contentsOf: "data".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Array($0) })
        return header
    }

    enum RecorderError: LocalizedError {
        case alreadyRecording
        case notRecording
        case audioSetupFailed(String)

        var errorDescription: String? {
            switch self {
            case .alreadyRecording:
                return "当前已有语音备忘录音进行中"
            case .notRecording:
                return "当前没有进行中的语音备忘录音"
            case .audioSetupFailed(let message):
                return message
            }
        }
    }
}
