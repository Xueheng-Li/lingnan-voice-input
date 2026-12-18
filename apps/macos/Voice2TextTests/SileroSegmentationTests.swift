import AVFoundation
import Foundation
import Testing
@testable import Voice2Text

/// Silero VAD 可选切段引擎：设置快照、概率 → 有声 / 静音统计、各模式段尾判定、失败回退、
/// physical-session 切换。全部用注入的假概率源，不加载真实模型、不依赖音频硬件。
@Suite("Silero VAD Segmentation", .serialized)
struct SileroSegmentationTests {

    // MARK: - Fakes

    private enum FakeError: Error { case load, inference }

    /// 内容驱动的假模型：窗首样本幅度 > 0.1 → 0.9（有声），否则 0.0。
    private final class FakeModel: VADProbabilityModel, @unchecked Sendable {
        let windowSize = 512
        private let lock = NSLock()
        private var storedWindows = 0
        private var storedResets = 0
        var failAfterWindows: Int?
        var delayPerWindow: TimeInterval = 0
        /// 窗首样本幅度超过此值记为有声（默认 0.1；低幅度语音测试调低）。
        var speechAbove: Float = 0.1

        func probability(for window: [Float]) throws -> Float {
            lock.lock()
            storedWindows += 1
            let count = storedWindows
            lock.unlock()
            if let failAfterWindows, count > failAfterWindows { throw FakeError.inference }
            if delayPerWindow > 0 { Thread.sleep(forTimeInterval: delayPerWindow) }
            return abs(window[0]) > speechAbove ? 0.9 : 0.0
        }

        func reset() {
            lock.lock()
            storedResets += 1
            lock.unlock()
        }

        var windows: Int { lock.withLock { storedWindows } }
        var resets: Int { lock.withLock { storedResets } }
    }

    private final class FakeSession: AudioHALSession {
        let nativeSampleRate: Double = 16_000
        let inputDevice = SileroSegmentationTests.device
        let shouldPersistUID = false
        func activateForPublication(onConfigurationChange: @escaping () -> Void) -> Bool { true }
        func deactivateConfigurationTracking() {}
        func stopAndRemoveTap() {}
    }

    /// 每次 prepare 返回新 session，记录 tap handler，供测试直接喂 buffer。
    private final class FakePreparer: AudioHALPreparing {
        private let lock = NSLock()
        private var handlers: [(AVAudioPCMBuffer, AVAudioTime) -> Void] = []

        func prepare(
            request: ContinuousAudioStartRequest,
            isValid: () -> Bool,
            tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) throws -> AudioHALSession {
            lock.withLock { handlers.append(tapHandler) }
            return FakeSession()
        }

        func emit(_ buffer: AVAudioPCMBuffer) {
            let handler = lock.withLock { handlers.last }
            handler?(buffer, AVAudioTime(sampleTime: 0, atRate: buffer.format.sampleRate))
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    static let device = ActiveInputDevice(
        id: 1, uid: "fake", name: "Fake Mic", selectionRole: .preferred, fallbackReason: nil
    )

    private static func pcm16k(windows: Int, amplitude: Float) -> Data {
        let sample = Int16(amplitude * Float(Int16.max))
        let samples = [Int16](repeating: sample, count: windows * 512)
        return samples.withUnsafeBytes { Data($0) }
    }

    private static func buffer(amplitude: Float, frames: AVAudioFrameCount = 512, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ptr = buffer.floatChannelData![0]
        for i in 0..<Int(frames) { ptr[i] = amplitude }
        return buffer
    }

    private func makeVAD(_ model: FakeModel, ratioLimit: Double = 0.5, evaluateAfter: TimeInterval = 3) -> DictationSileroVAD {
        DictationSileroVAD(
            queue: DispatchQueue(label: "test.vad"),
            realtimeRatioLimit: ratioLimit,
            realtimeEvaluationAfter: evaluateAfter,
            modelFactory: { model }
        )
    }

    // MARK: - Settings snapshot

    @Test("Settings default to Silero with 0.8 s tier; stored values load; invalid values fall back")
    func settingsLoad() throws {
        let suite = "SileroSegmentationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(DictationSegmentationSettings.load(from: defaults) == .installDefault)
        #expect(DictationSegmentationSettings.installDefault.engine == .silero)
        #expect(DictationSegmentationSettings.installDefault.vadSilenceSeconds == 0.8)
        #expect(DictationSegmentationSettings.energyDefault.engine == .energy)
        #expect(DictationSegmentationSettings.energyDefault.vadSilenceSeconds == 0.8)

        // An explicit 能量法 choice is kept.
        defaults.set("energy", forKey: DictationSegmentationSettings.engineKey)
        #expect(DictationSegmentationSettings.load(from: defaults) == .energyDefault)

        defaults.set("silero", forKey: DictationSegmentationSettings.engineKey)
        defaults.set(1.2, forKey: DictationSegmentationSettings.silenceKey)
        #expect(DictationSegmentationSettings.load(from: defaults)
            == DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 1.2))

        defaults.set("bogus", forKey: DictationSegmentationSettings.engineKey)
        defaults.set(0.7, forKey: DictationSegmentationSettings.silenceKey)
        #expect(DictationSegmentationSettings.load(from: defaults) == .installDefault)

        #expect(DictationSegmentationSettings.normalizedSilence(0.6) == 0.6)
        #expect(DictationSegmentationSettings.normalizedSilence(nil) == 0.8)
        #expect(DictationSegmentationSettings.normalizedSilence(.nan) == 0.8)
    }

    @Test("Start request defaults to energy segmentation (existing call sites unchanged)")
    func requestDefaultsToEnergy() {
        let request = ContinuousAudioStartRequest(
            generation: 1, timeout: 5, transcriptionMode: .standard, preferredInputDeviceUID: nil
        )
        #expect(request.segmentation == .energyDefault)
    }

    // MARK: - Tracker

    @Test("Bursts shorter than 0.25 s are not confirmed and are counted for discard")
    func minSpeechGate() {
        var tracker = SileroActivityTracker()
        for _ in 0..<7 { tracker.process(probability: 0.9) }   // 0.224 s
        for _ in 0..<5 { tracker.process(probability: 0) }
        #expect(tracker.snapshot.hasConfirmedSpeech == false)
        #expect(tracker.snapshot.unconfirmedBursts == 1)
        let consumed = tracker.consumeUnconfirmedBursts()
        #expect(consumed == 1)
        #expect(tracker.snapshot.unconfirmedBursts == 0)

        for _ in 0..<8 { tracker.process(probability: 0.9) }   // 0.256 s
        #expect(tracker.snapshot.hasConfirmedSpeech)
        #expect(abs(tracker.snapshot.voicedDuration - 0.256) < 1e-9)
    }

    @Test("Hysteresis keeps a 0.4 dip voiced after confirmation, but not before")
    func hysteresis() {
        var unconfirmed = SileroActivityTracker(config: .init(probabilitySmoothing: 0))
        let dipBeforeConfirm = unconfirmed.process(probability: 0.4)
        #expect(dipBeforeConfirm == false)

        var tracker = SileroActivityTracker(config: .init(probabilitySmoothing: 0))
        for _ in 0..<10 { tracker.process(probability: 0.9) }
        let dipAfterConfirm = tracker.process(probability: 0.4)
        #expect(dipAfterConfirm)
        #expect(tracker.snapshot.trailingSilence == 0)
        let belowDeactivation = tracker.process(probability: 0.3)
        #expect(belowDeactivation == false)
    }

    @Test("Segment reset clears segment stats; stream reset keeps them")
    func resets() {
        var tracker = SileroActivityTracker()
        for _ in 0..<10 { tracker.process(probability: 0.9) }
        tracker.resetStream()
        #expect(tracker.snapshot.hasConfirmedSpeech)
        tracker.resetSegment()
        #expect(tracker.snapshot == SileroActivitySnapshot())
    }

    // MARK: - Silence tier → segment end

    /// 说话 10 窗后静音，返回第几个静音窗时 standard 判定切段。
    private func silentWindowsUntilFlush(tier: TimeInterval) -> Int? {
        var tracker = SileroActivityTracker()
        for _ in 0..<10 { tracker.process(probability: 0.9) }
        for n in 1...100 {
            tracker.process(probability: 0)
            if SileroSegmentationPolicy.decide(mode: .standard, snapshot: tracker.snapshot, standardSilence: tier) == .flush {
                return n
            }
        }
        return nil
    }

    @Test("Standard segment end follows the selected tier (0.6 / 0.8 / 1.2 s at 32 ms windows)")
    func tierMapping() {
        #expect(silentWindowsUntilFlush(tier: 0.6) == 19)   // 0.608 s
        #expect(silentWindowsUntilFlush(tier: 0.8) == 25)   // 0.800 s
        #expect(silentWindowsUntilFlush(tier: 1.2) == 38)   // 1.216 s
    }

    @Test("Realtime and hybrid keep their own timings; nothing closes without confirmed speech")
    func modeTimings() {
        var s = SileroActivitySnapshot(hasConfirmedSpeech: true, voicedDuration: 1, trailingSilence: 0.59)
        #expect(SileroSegmentationPolicy.decide(mode: .realtime, snapshot: s, standardSilence: 0.6) == .none)
        s.trailingSilence = 0.6
        #expect(SileroSegmentationPolicy.decide(mode: .realtime, snapshot: s, standardSilence: 1.2) == .flush)
        #expect(SileroSegmentationPolicy.decide(mode: .hybrid, snapshot: s, standardSilence: 0.6) == .none)
        s.trailingSilence = 1.5
        #expect(SileroSegmentationPolicy.decide(mode: .hybrid, snapshot: s, standardSilence: 0.6) == .commit)

        let longSpeech = SileroActivitySnapshot(hasConfirmedSpeech: true, voicedDuration: 3.0, trailingSilence: 0)
        #expect(SileroSegmentationPolicy.decide(mode: .realtime, snapshot: longSpeech, standardSilence: 0.8) == .flush)
        #expect(SileroSegmentationPolicy.decide(mode: .standard, snapshot: longSpeech, standardSilence: 0.8) == .none)
        #expect(SileroSegmentationPolicy.decide(mode: .hybrid, snapshot: longSpeech, standardSilence: 0.8) == .none)
        let veryLong = SileroActivitySnapshot(hasConfirmedSpeech: true, voicedDuration: 9.0, trailingSilence: 0)
        #expect(SileroSegmentationPolicy.decide(mode: .hybrid, snapshot: veryLong, standardSilence: 0.8) == .commit)

        let noSpeech = SileroActivitySnapshot(hasConfirmedSpeech: false, voicedDuration: 0, trailingSilence: 5)
        for mode in [TranscriptionMode.standard, .realtime, .hybrid] {
            #expect(SileroSegmentationPolicy.decide(mode: mode, snapshot: noSpeech, standardSilence: 0.6) == .none)
        }
        #expect(SileroSegmentationPolicy.shouldTrimIdleAudio(noSpeech))
        #expect(!SileroSegmentationPolicy.shouldTrimIdleAudio(
            SileroActivitySnapshot(hasConfirmedSpeech: false, trailingSilence: 0, isInSpeechRun: true)))
    }

    @Test("Idle trim keeps the trailing prefix at chunk granularity")
    func trimChunks() {
        // 10 chunks × 0.1 s @ 16 kHz
        var chunks = (0..<10).map { i in
            AudioRateTaggedPCMChunk(pcmData: Data(count: 3_200), sampleRate: 16_000, streamID: UInt64(i < 5 ? 1 : 2))
        }
        let removed = SileroSegmentationPolicy.trimLeadingChunks(&chunks, keepingTrailing: 0.45)
        #expect(removed == 5 * 3_200)
        #expect(chunks.count == 5)
        let removedNone = SileroSegmentationPolicy.trimLeadingChunks(&chunks, keepingTrailing: 10)
        #expect(removedNone == 0)
        #expect(chunks.count == 5)
    }

    @Test("Idle-trim energy guard: ≥ 0.4 s of loud audio in the dropped part keeps the buffer, up to the cap")
    func trimEnergyGuard() {
        func chunk(_ amplitude: Float, seconds: Double = 0.1) -> AudioRateTaggedPCMChunk {
            let samples = [Int16](repeating: Int16(amplitude * Float(Int16.max)), count: Int(seconds * 16_000))
            return AudioRateTaggedPCMChunk(pcmData: samples.withUnsafeBytes { Data($0) }, sampleRate: 16_000, streamID: 1)
        }
        let quiet = Array(repeating: chunk(0), count: 10)
        // 0.3 s loud (a cough) → trim allowed
        let cough = Array(repeating: chunk(0.05), count: 3) + quiet
        #expect(SileroSegmentationPolicy.shouldTrimIdleChunks(cough, dropCount: 8, energyOnset: 0.012, maxRetained: 12))
        // 0.5 s loud speech the VAD missed → keep
        let missed = Array(repeating: chunk(0.05), count: 5) + quiet
        #expect(!SileroSegmentationPolicy.shouldTrimIdleChunks(missed, dropCount: 10, energyOnset: 0.012, maxRetained: 12))
        // ...unless the buffer already reached the cap
        #expect(SileroSegmentationPolicy.shouldTrimIdleChunks(missed, dropCount: 10, energyOnset: 0.012, maxRetained: 1.5))
        // Below the onset does not count
        #expect(SileroSegmentationPolicy.shouldTrimIdleChunks(missed, dropCount: 10, energyOnset: 0.06, maxRetained: 12))
        #expect(!SileroSegmentationPolicy.shouldTrimIdleChunks(missed, dropCount: 0, energyOnset: 0.012, maxRetained: 12))
        #expect(SileroSegmentationPolicy.leadingTrimCount(quiet, keepingTrailing: 0.45) == 5)
        #expect(abs(SileroSegmentationPolicy.bufferedDuration(quiet) - 1.0) < 1e-9)
    }

    @Test("Session-config menu titles share one lock suffix; the fallback note merges into the same brackets")
    func menuTitles() {
        #expect(SessionConfigurationMenuText.parentTitle("转写模式：标准", locked: false) == "转写模式：标准")
        #expect(SessionConfigurationMenuText.parentTitle("转写模式：标准", locked: true) == "转写模式：标准（当前会话不可切换）")
        #expect(SessionConfigurationMenuText.parentTitle("静音时长：0.8 秒", locked: true) == "静音时长：0.8 秒（当前会话不可切换）")
        #expect(SessionConfigurationMenuText.parentTitle(
            "切段方式：Silero VAD", note: SessionConfigurationMenuText.segmentationFallbackNote, locked: true
        ) == "切段方式：Silero VAD（本次已回退能量法，当前会话不可切换）")
        #expect(SessionConfigurationMenuText.parentTitle(
            "切段方式：Silero VAD", note: SessionConfigurationMenuText.segmentationFallbackNote, locked: false
        ) == "切段方式：Silero VAD（本次已回退能量法）")
    }

    // MARK: - Inference worker

    @Test("Worker turns PCM into windows and tracks speech; 48 kHz input is resampled to 16 kHz windows")
    func workerProcesses() {
        let model = FakeModel()
        let vad = makeVAD(model)
        vad.start()
        vad.enqueue(pcm: Self.pcm16k(windows: 10, amplitude: 0.5), sampleRate: 16_000, streamID: 1)
        vad.enqueue(pcm: Self.pcm16k(windows: 30, amplitude: 0), sampleRate: 16_000, streamID: 1)
        vad.waitUntilIdle()
        #expect(model.windows == 40)
        let snapshot = vad.snapshot
        #expect(snapshot?.hasConfirmedSpeech == true)
        #expect(abs((snapshot?.trailingSilence ?? 0) - 0.96) < 1e-6)
        #expect(vad.unprocessedDuration < 1e-9)

        let model48 = FakeModel()
        let vad48 = makeVAD(model48)
        // 1 s of 48 kHz audio → ~31 windows of 512 @ 16 kHz (resampler latency may hold back one)
        let samples = [Int16](repeating: 0, count: 48_000)
        vad48.enqueue(pcm: samples.withUnsafeBytes { Data($0) }, sampleRate: 48_000, streamID: 1)
        vad48.waitUntilIdle()
        #expect((29...31).contains(model48.windows))
    }

    @Test("New physical stream resets model state; late callbacks from an older stream are dropped")
    func streamSwitch() {
        let model = FakeModel()
        let vad = makeVAD(model)
        vad.enqueue(pcm: Self.pcm16k(windows: 4, amplitude: 0), sampleRate: 16_000, streamID: 5)
        vad.waitUntilIdle()
        #expect(model.resets == 1)
        vad.enqueue(pcm: Self.pcm16k(windows: 4, amplitude: 0), sampleRate: 16_000, streamID: 7)
        vad.waitUntilIdle()
        #expect(model.resets == 2)
        #expect(model.windows == 8)
        vad.enqueue(pcm: Self.pcm16k(windows: 4, amplitude: 0.5), sampleRate: 16_000, streamID: 5)
        vad.waitUntilIdle()
        #expect(model.windows == 8)
        #expect(model.resets == 2)
        #expect(vad.snapshot?.hasConfirmedSpeech == false)
        #expect(vad.unprocessedDuration < 1e-9)
    }

    @Test("Model load failure, inference error and slow inference all mark the worker failed")
    func workerFailures() {
        let failingLoad = DictationSileroVAD(queue: DispatchQueue(label: "test.vad.load")) { throw FakeError.load }
        failingLoad.start()
        failingLoad.waitUntilIdle()
        #expect(failingLoad.hasFailed)
        #expect(failingLoad.snapshot == nil)

        let throwing = FakeModel()
        throwing.failAfterWindows = 3
        let vad = makeVAD(throwing)
        vad.enqueue(pcm: Self.pcm16k(windows: 10, amplitude: 0.5), sampleRate: 16_000, streamID: 1)
        vad.waitUntilIdle()
        #expect(vad.hasFailed)
        #expect(vad.snapshot == nil)
        // After failure nothing more is processed.
        vad.enqueue(pcm: Self.pcm16k(windows: 10, amplitude: 0.5), sampleRate: 16_000, streamID: 1)
        vad.waitUntilIdle()
        #expect(throwing.windows == 4)

        let slow = FakeModel()
        slow.delayPerWindow = 0.02   // 20 ms per 32 ms window > 0.5 × real time
        let slowVAD = makeVAD(slow, ratioLimit: 0.5, evaluateAfter: 0.1)
        slowVAD.enqueue(pcm: Self.pcm16k(windows: 5, amplitude: 0), sampleRate: 16_000, streamID: 1)
        slowVAD.waitUntilIdle()
        #expect(slowVAD.hasFailed)
    }

    @Test("A stuck model load (queued audio > limit, nothing analysed) marks the worker failed from the caller's thread")
    func workerBacklog() {
        let release = DispatchSemaphore(value: 0)
        let vad = DictationSileroVAD(queue: DispatchQueue(label: "test.vad.backlog")) {
            release.wait()
            return FakeModel()
        }
        vad.start()
        vad.enqueue(pcm: Self.pcm16k(windows: 40, amplitude: 0), sampleRate: 16_000, streamID: 1)   // 1.28 s
        vad.failIfBacklogged(limit: 2)
        #expect(!vad.hasFailed)
        vad.enqueue(pcm: Self.pcm16k(windows: 40, amplitude: 0), sampleRate: 16_000, streamID: 1)   // 2.56 s queued
        vad.failIfBacklogged(limit: 2)
        #expect(vad.hasFailed)
        #expect(vad.snapshot == nil)
        release.signal()
        vad.waitUntilIdle()
        #expect(vad.hasFailed)
    }

    // MARK: - Recorder integration (fake HAL + fake model)

    private func startRecorder(
        settings: DictationSegmentationSettings,
        mode: TranscriptionMode = .standard,
        factory: @escaping DictationSileroVAD.ModelFactory
    ) async -> (AudioRecorder, FakePreparer) {
        let preparer = FakePreparer()
        let recorder = AudioRecorder(halPreparer: preparer, sileroModelFactory: factory)
        let result = await recorder.startContinuousRecording(request: ContinuousAudioStartRequest(
            generation: 1,
            timeout: 5,
            transcriptionMode: mode,
            preferredInputDeviceUID: nil,
            segmentation: settings
        ))
        #expect(result == .started(Self.device))
        return (recorder, preparer)
    }

    @Test("Recorder: Silero standard closes the segment at the selected tier, not 1.8 s")
    func recorderTierClose() async {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.6)
        let (recorder, preparer) = await startRecorder(settings: settings) { FakeModel() }
        #expect(recorder.debugSegmentationSettings == settings)
        #expect(recorder.debugSegmentationEngineInUse == .silero)
        let segments = Counter()
        recorder.onSegmentReady = { _ in segments.increment() }

        for _ in 0..<15 { preparer.emit(Self.buffer(amplitude: 0.5)) }   // 0.48 s speech
        for _ in 0..<18 { preparer.emit(Self.buffer(amplitude: 0)) }     // 0.576 s silence
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(segments.count == 0)

        preparer.emit(Self.buffer(amplitude: 0))                          // 0.608 s silence
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(segments.count == 1)
        #expect(recorder.debugBufferedAudioBytes == 0)

        // Next tick with no new speech does not emit again.
        recorder.debugCheckSilence()
        #expect(segments.count == 1)
        #expect(recorder.debugSegmentationEngineInUse == .silero)
        _ = await recorder.stopContinuousRecording(timeout: 5)
        #expect(recorder.debugSegmentationEngineInUse == .energy)
    }

    @Test("Recorder: a short burst is discarded through onSegmentDiscarded and trimmed from the buffer")
    func recorderBurstDiscard() async {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.8)
        let (recorder, preparer) = await startRecorder(settings: settings) { FakeModel() }
        let segments = Counter()
        var discards: [AudioSegmentDiscardInfo] = []
        let lock = NSLock()
        recorder.onSegmentReady = { _ in segments.increment() }
        recorder.onSegmentDiscarded = { info in lock.withLock { discards.append(info) } }

        for _ in 0..<40 { preparer.emit(Self.buffer(amplitude: 0)) }      // 1.28 s silence
        for _ in 0..<5 { preparer.emit(Self.buffer(amplitude: 0.5)) }     // 0.16 s click
        for _ in 0..<40 { preparer.emit(Self.buffer(amplitude: 0)) }      // 1.28 s silence
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()

        #expect(segments.count == 0)
        let recorded = lock.withLock { discards }
        #expect(recorded.count == 1)
        #expect(recorded.first?.reason == .tooShort)
        // Only the trailing ~0.5 s prefix remains buffered (16 buffers × 1024 bytes).
        #expect(recorder.debugBufferedAudioBytes == 16 * 1_024)
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Recorder: model load failure falls back to energy for the rest of the session")
    func recorderFallback() async {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.6)
        let attempts = Counter()
        let fallbacks = Counter()
        let (recorder, preparer) = await startRecorder(settings: settings) {
            attempts.increment()
            throw FakeError.load
        }
        recorder.onSegmentationFallback = { _ in fallbacks.increment() }
        preparer.emit(Self.buffer(amplitude: 0))
        recorder.debugWaitForVAD()
        #expect(recorder.debugSegmentationEngineInUse == .silero)   // not yet observed by a tick
        recorder.debugCheckSilence()
        #expect(recorder.debugSegmentationEngineInUse == .energy)
        #expect(fallbacks.count == 1)
        // Later ticks never switch back, and no further model loads are attempted in this session.
        preparer.emit(Self.buffer(amplitude: 0.5))
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(recorder.debugSegmentationEngineInUse == .energy)
        #expect(attempts.count == 1)
        #expect(fallbacks.count == 1)   // reported once per session
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Recorder: a stuck model load (VAD queue backlog > 2 s) falls back to energy on the next tick")
    func recorderBacklogFallback() async {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.8)
        let release = DispatchSemaphore(value: 0)
        let (recorder, preparer) = await startRecorder(settings: settings) {
            release.wait()
            return FakeModel()
        }
        let fallbacks = Counter()
        recorder.onSegmentationFallback = { _ in fallbacks.increment() }
        for _ in 0..<70 { preparer.emit(Self.buffer(amplitude: 0)) }   // 2.24 s queued behind the stuck load
        recorder.debugCheckSilence()
        #expect(recorder.debugSegmentationEngineInUse == .energy)
        #expect(fallbacks.count == 1)
        release.signal()
        recorder.debugWaitForVAD()
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Recorder: Silero keeps a quiet confirmed segment (RMS ≈ 0.003) that the 0.005 energy gate would drop")
    func recorderQuietSpeechKept() async {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.6)
        let (recorder, preparer) = await startRecorder(settings: settings) {
            let model = FakeModel()
            model.speechAbove = 0.001
            return model
        }
        let segments = Counter()
        let discards = Counter()
        recorder.onSegmentReady = { _ in segments.increment() }
        recorder.onSegmentDiscarded = { _ in discards.increment() }

        for _ in 0..<40 { preparer.emit(Self.buffer(amplitude: 0.004)) }   // 1.28 s quiet speech
        for _ in 0..<19 { preparer.emit(Self.buffer(amplitude: 0)) }       // 0.608 s silence
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(segments.count == 1)
        #expect(discards.count == 0)
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Recorder: Silero hybrid commit gated out (pure-silence level) fires onUtteranceDiscarded, not commit")
    func recorderHybridGatedCommit() async {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.8)
        let (recorder, preparer) = await startRecorder(settings: settings, mode: .hybrid) {
            let model = FakeModel()
            model.speechAbove = 0.0005
            return model
        }
        let commits = Counter()
        let discardedUtterances = Counter()
        var reasons: [AudioSegmentDiscardReason] = []
        let lock = NSLock()
        recorder.onUtteranceCommit = { _ in commits.increment() }
        recorder.onUtteranceDiscarded = { discardedUtterances.increment() }
        recorder.onSegmentDiscarded = { info in lock.withLock { reasons.append(info.reason) } }

        for _ in 0..<20 { preparer.emit(Self.buffer(amplitude: 0.001)) }   // "speech" below the 0.002 floor
        for _ in 0..<48 { preparer.emit(Self.buffer(amplitude: 0)) }       // 1.536 s silence → commit
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(commits.count == 0)
        #expect(discardedUtterances.count == 1)
        #expect(lock.withLock { reasons } == [.lowEnergy])
        #expect(recorder.debugBufferedAudioBytes == 0)

        // A normal utterance afterwards commits as usual (no discard callback).
        for _ in 0..<20 { preparer.emit(Self.buffer(amplitude: 0.3)) }
        for _ in 0..<48 { preparer.emit(Self.buffer(amplitude: 0)) }
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(commits.count == 1)
        #expect(discardedUtterances.count == 1)
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Recorder: idle trim keeps loud audio the VAD scored as non-speech; an actual trim clears energy counters")
    func recorderTrimEnergyGuard() async throws {
        let settings = DictationSegmentationSettings(engine: .silero, vadSilenceSeconds: 0.8)
        let (recorder, preparer) = await startRecorder(settings: settings) { FakeModel() }

        // 0.64 s of loud audio the (fake) VAD calls non-speech, then silence: kept for the next segment.
        for _ in 0..<20 { preparer.emit(Self.buffer(amplitude: 0.05)) }
        for _ in 0..<40 { preparer.emit(Self.buffer(amplitude: 0)) }
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(recorder.debugBufferedAudioBytes == 60 * 1_024)
        _ = await recorder.stopContinuousRecording(timeout: 5)

        // A short loud blip (0.32 s, spaced in real time so the energy detector accumulates voiced time)
        // is trimmed, and the trim clears the energy detector's per-segment voiced time.
        let (recorder2, preparer2) = await startRecorder(settings: settings) { FakeModel() }
        for _ in 0..<10 {
            preparer2.emit(Self.buffer(amplitude: 0.05))
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        for _ in 0..<40 { preparer2.emit(Self.buffer(amplitude: 0)) }
        recorder2.debugWaitForVAD()
        #expect(recorder2.debugEnergySegmentVoicedDuration > 0)
        recorder2.debugCheckSilence()
        #expect(recorder2.debugBufferedAudioBytes == 16 * 1_024)
        #expect(recorder2.debugEnergySegmentVoicedDuration == 0)
        _ = await recorder2.stopContinuousRecording(timeout: 5)
    }

    @Test("Recorder: energy sessions never create a Silero worker")
    func recorderEnergyDefault() async {
        let attempts = Counter()
        let (recorder, preparer) = await startRecorder(settings: .energyDefault) {
            attempts.increment()
            return FakeModel()
        }
        preparer.emit(Self.buffer(amplitude: 0.5))
        recorder.debugWaitForVAD()
        recorder.debugCheckSilence()
        #expect(recorder.debugSegmentationEngineInUse == .energy)
        #expect(attempts.count == 0)
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }
}
