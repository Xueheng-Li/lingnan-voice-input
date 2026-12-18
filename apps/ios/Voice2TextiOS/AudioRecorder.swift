import AVFoundation
import Foundation
import UIKit

@Observable
class AudioRecorder {
    static let shared = AudioRecorder()
    private var audioEngine = AVAudioEngine()
    private var audioData = Data()
    private(set) var isRecording = false
    /// Whether the engine is running in standby mode (mic active but not saving).
    private(set) var isStandby = false
    /// Controls whether audio tap data is saved. Only true during active recording.
    private var isCapturing = false
    private let lock = NSLock()
    private let targetSampleRate: Double = 16000
    private let targetChannels: AVAudioChannelCount = 1
    private var nativeSampleRate: Double = 48000
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?

    /// 逐 buffer 的 mono Float 样本旁路：(样本, 本 buffer 的实际采样率)。语音输入逐段转写用它把音频送进 VAD。
    /// 在音频 tap 线程上调用，实现方只能拷贝并入队（不得做推理 / 网络 / 访问 MainActor）。
    typealias FrameSink = ([Float], Double) -> Void
    /// 受 `lock` 保护；只在 capture 期间（非 standby 闲置）被调用。
    private var frameSink: FrameSink?

    /// 设置 / 清除 VAD 旁路。整段 WAV 照常累积，旁路只是额外拷贝一份，回退路径不受影响。
    func setFrameSink(_ sink: FrameSink?) {
        lock.lock()
        frameSink = sink
        lock.unlock()
    }

    // MARK: - Standby Mode (keeps engine alive for background)

    /// Start the audio engine in standby mode. Mic is active (keeping the app alive
    /// in background), but audio data is NOT being saved until startCapture() is called.
    func startStandby() throws {
        guard !isRecording else { return }

        if isStandby {
            try ensureStandbyEngineReady()
            setupInterruptionObserver()
            setupConfigChangeObserver()
            return
        }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
        try session.setActive(true)

        try restartStandbyEngine()
        isStandby = true
        setupInterruptionObserver()
        setupConfigChangeObserver()
    }

    /// Stop standby mode and release the audio engine.
    func stopStandby() {
        guard isStandby else { return }
        isCapturing = false
        isRecording = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()
        isStandby = false
        removeInterruptionObserver()
        removeConfigChangeObserver()
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            print("[AudioRecorder] Failed to deactivate session: \(error)")
        }
    }

    /// Begin capturing audio data (engine must already be in standby).
    func startCapture() throws {
        try ensureStandbyEngineReady()
        lock.lock()
        audioData = Data()
        lock.unlock()
        isCapturing = true
        isRecording = true
    }

    /// Stop capturing and return WAV data. Engine stays running in standby.
    func stopCapture() -> Data? {
        isCapturing = false
        isRecording = false

        lock.lock()
        let rawPCM = audioData
        audioData = Data()
        lock.unlock()

        guard rawPCM.count > 1000 else { return nil }

        let finalPCM: Data
        if abs(nativeSampleRate - targetSampleRate) > 1.0 {
            finalPCM = resample(rawPCM, from: nativeSampleRate, to: targetSampleRate)
        } else {
            finalPCM = rawPCM
        }

        return createWAVData(from: finalPCM)
    }

    // MARK: - Standalone Recording (for main app UI button)

    func startRecording() async throws {
        guard !isRecording else { return }

        // If already in standby, just start capturing
        if isStandby {
            try startCapture()
            return
        }

        // Configure AVAudioSession for iOS
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)

        lock.lock()
        audioData = Data()
        lock.unlock()

        installInputTap()

        do {
            try audioEngine.start()
            isRecording = true
            setupInterruptionObserver()
            setupConfigChangeObserver()
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = true
            }
        } catch {
            isRecording = false
            throw error
        }
    }

    func stopRecording() async -> Data? {
        // If in standby mode, just stop capture (keep engine running)
        if isStandby {
            return stopCapture()
        }

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()
        isRecording = false
        removeInterruptionObserver()
        removeConfigChangeObserver()
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }

        // Deactivate audio session
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            print("[AudioRecorder] Failed to deactivate session: \(error)")
        }

        lock.lock()
        let rawPCM = audioData
        audioData = Data()
        lock.unlock()

        guard rawPCM.count > 1000 else { return nil }

        let finalPCM: Data
        if abs(nativeSampleRate - targetSampleRate) > 1.0 {
            finalPCM = resample(rawPCM, from: nativeSampleRate, to: targetSampleRate)
        } else {
            finalPCM = rawPCM
        }

        return createWAVData(from: finalPCM)
    }

    // MARK: - Audio Engine Config Change (device plug/unplug, Bluetooth switch)

    private func installInputTap() {
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        nativeSampleRate = format.sampleRate
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            // Standby mode: skip unless actively capturing
            if self.isStandby && !self.isCapturing { return }
            guard let floatData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            var monoSamples = [Int16](repeating: 0, count: frameCount)
            var monoFloat = [Float](repeating: 0, count: frameCount)
            for i in 0..<frameCount {
                var sample: Float = 0
                for ch in 0..<channelCount { sample += floatData[ch][i] }
                sample /= Float(channelCount)
                let clamped = max(-1.0, min(1.0, sample))
                monoFloat[i] = clamped
                monoSamples[i] = Int16(clamped * Float(Int16.max))
            }
            let data = monoSamples.withUnsafeBytes { Data($0) }
            self.lock.lock()
            self.audioData.append(data)
            let sink = self.frameSink
            self.lock.unlock()
            // 采样率取本 buffer 自身的格式（设备切换后可能变化），由 VAD 侧的有状态重采样器处理换率
            sink?(monoFloat, buffer.format.sampleRate)
        }
    }

    private func ensureStandbyEngineReady() throws {
        guard isStandby else { return }
        guard !audioEngine.isRunning else { return }

        print("[AudioRecorder] Standby capture requested while engine is stopped, rebuilding standby pipeline...")
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
        try session.setActive(true)
        try restartStandbyEngine()
        setupInterruptionObserver()
        setupConfigChangeObserver()
    }

    private func restartStandbyEngine() throws {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()
        installInputTap()
        try audioEngine.start()
    }

    private func setupConfigChangeObserver() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording || self.isStandby else { return }
            print("[AudioRecorder] Audio configuration changed, restarting engine...")
            self.audioEngine.inputNode.removeTap(onBus: 0)
            self.installInputTap()
            do {
                try self.audioEngine.start()
                print("[AudioRecorder] Engine restarted after config change")
            } catch {
                print("[AudioRecorder] Failed to restart engine: \(error)")
            }
        }
    }

    private func removeConfigChangeObserver() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
    }

    // MARK: - AVAudioSession Interruption Handling

    private func setupInterruptionObserver() {
        removeInterruptionObserver()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
    }

    private func removeInterruptionObserver() {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            print("[AudioRecorder] Audio session interrupted")
        case .ended:
            print("[AudioRecorder] Audio session interruption ended, restarting engine")
            guard let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            if options.contains(.shouldResume) {
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    try audioEngine.start()
                    print("[AudioRecorder] Engine restarted after interruption")
                } catch {
                    print("[AudioRecorder] Failed to restart engine: \(error)")
                }
            } else if isStandby {
                print("[AudioRecorder] Standby interruption ended without shouldResume; capture path will self-heal on next use")
            }
        @unknown default:
            break
        }
    }

    // Linear interpolation resampling
    private func resample(_ data: Data, from srcRate: Double, to dstRate: Double) -> Data {
        let srcSamples = data.count / 2
        let ratio = srcRate / dstRate
        let dstSamples = Int(Double(srcSamples) / ratio)
        var result = [Int16](repeating: 0, count: dstSamples)

        data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            let src = ptr.bindMemory(to: Int16.self)
            for i in 0..<dstSamples {
                let srcPos = Double(i) * ratio
                let srcIdx = Int(srcPos)
                let frac = srcPos - Double(srcIdx)
                let s0 = srcIdx < src.count ? Float(src[srcIdx]) : 0
                let s1 = (srcIdx + 1) < src.count ? Float(src[srcIdx + 1]) : s0
                let interpolated = s0 + Float(frac) * (s1 - s0)
                result[i] = Int16(max(Float(Int16.min), min(Float(Int16.max), interpolated)))
            }
        }

        return result.withUnsafeBytes { Data($0) }
    }

    private func createWAVData(from pcmData: Data) -> Data {
        let sampleRate: UInt32 = UInt32(targetSampleRate)
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample) / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        var header = Data()
        // RIFF chunk
        header.append(contentsOf: "RIFF".utf8)
        header.appendUInt32LE(chunkSize)
        header.append(contentsOf: "WAVE".utf8)
        // fmt sub-chunk
        header.append(contentsOf: "fmt ".utf8)
        header.appendUInt32LE(16)           // subchunk1 size
        header.appendUInt16LE(1)            // PCM format
        header.appendUInt16LE(UInt16(channels))
        header.appendUInt32LE(sampleRate)
        header.appendUInt32LE(byteRate)
        header.appendUInt16LE(UInt16(blockAlign))
        header.appendUInt16LE(bitsPerSample)
        // data sub-chunk
        header.append(contentsOf: "data".utf8)
        header.appendUInt32LE(dataSize)

        return header + pcmData
    }
}

private extension Data {
    mutating func appendUInt32LE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendUInt16LE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
