import Foundation

// MARK: - Settings

/// 语音输入的切段引擎。`energy` = 能量法（`SpeechActivityDetector`，行为不变）；
/// `silero` = 用 Silero VAD 判定“有声 / 静音”（装机默认），各模式原有的计时触发保留（见 `AudioRecorder.checkSilence`）。
enum DictationSegmentationEngine: String, Sendable, CaseIterable {
    case energy
    case silero
}

/// 一次语音输入会话的切段设置。在 `AppState.startListening` 快照一次，经 `ContinuousAudioStartRequest`
/// 传给录音器；录音中不可切换（与 `transcriptionMode` 相同）。
struct DictationSegmentationSettings: Equatable, Sendable {
    static let engineKey = "segmentationEngine"
    static let silenceKey = "vadSilenceSeconds"
    /// 菜单「静音时长」档位（秒），仅 Silero 下生效。
    static let silenceOptions: [TimeInterval] = [0.6, 0.8, 1.2]
    static let defaultSilenceSeconds: TimeInterval = 0.8
    /// 装机默认引擎：`segmentationEngine` 键缺失（从未在菜单里选过）或存储值非法时取此值。
    /// 明确选过「能量法」的用户键里存的是 "energy"，不受影响。
    static let defaultEngine: DictationSegmentationEngine = .silero

    var engine: DictationSegmentationEngine = .energy
    /// Silero 引擎下 standard 模式的段尾静音时长（替代能量法的 1.8 s）。
    var vadSilenceSeconds: TimeInterval = DictationSegmentationSettings.defaultSilenceSeconds

    /// 能量法设置。作为 `AudioRecorder` / 启动请求未传参时的代码级兜底；真实会话由 `AppState` 按 `load()` 快照传入。
    static let energyDefault = DictationSegmentationSettings()

    /// 装机默认设置（UserDefaults 无记录时 `load()` 的结果）：Silero VAD，静音 0.8 s。
    static let installDefault = DictationSegmentationSettings(engine: defaultEngine)

    /// 把任意存储值映射到合法档位：等于某个档位（容差 1 ms）则取该档位，否则（nil / 非法值）回落默认 0.8 s。
    static func normalizedSilence(_ value: Double?) -> TimeInterval {
        guard let value, value.isFinite else { return defaultSilenceSeconds }
        return silenceOptions.first(where: { abs($0 - value) < 0.001 }) ?? defaultSilenceSeconds
    }

    static func load(from defaults: UserDefaults = .standard) -> DictationSegmentationSettings {
        let engine = defaults.string(forKey: engineKey)
            .flatMap(DictationSegmentationEngine.init(rawValue:)) ?? defaultEngine
        let silence = defaults.object(forKey: silenceKey) == nil
            ? defaultSilenceSeconds
            : normalizedSilence(defaults.double(forKey: silenceKey))
        return DictationSegmentationSettings(engine: engine, vadSilenceSeconds: silence)
    }
}

// MARK: - Menu text (pure)

/// 会话级设置菜单（转写模式 / 切段方式 / 静音时长）的父项标题。锁定条件是“会话锁定或处理中”，
/// 覆盖启动中 / 录音中 / 正在结束 / 处理中 / 等待重启，所以统一说“当前会话不可切换”，具体原因在子菜单末行。
enum SessionConfigurationMenuText {
    static let lockedNote = "当前会话不可切换"
    static let segmentationFallbackNote = "本次已回退能量法"
    static let segmentationFallbackDetail = "本次录音 Silero VAD 不可用，已改用能量法切段；下次录音会重新尝试。"

    /// `base（注记，当前会话不可切换）`：注记与锁定说明合并在一个括号里；都没有时原样返回。
    static func parentTitle(_ base: String, note: String? = nil, locked: Bool) -> String {
        let notes = [note, locked ? lockedNote : nil].compactMap { $0 }
        guard !notes.isEmpty else { return base }
        return base + "（" + notes.joined(separator: "，") + "）"
    }
}

// MARK: - Activity tracker (pure)

/// Silero 引擎下 checkSilence 读取的状态快照（音频时间，单位秒）。
struct SileroActivitySnapshot: Equatable, Sendable {
    /// 本段内是否已有确认的语音（连续语音 ≥ minSpeech）。
    var hasConfirmedSpeech = false
    /// 本段内确认后的有声时长（含确认那一段语音）。
    var voicedDuration: TimeInterval = 0
    /// 最后一个有声窗之后的连续静音时长。
    var trailingSilence: TimeInterval = 0
    /// 当前是否处在一段尚未结束的有声窗序列中（含未确认的短突发）。
    var isInSpeechRun = false
    /// 未达到 minSpeech 就结束的短突发次数（自上次被消费以来）。
    var unconfirmedBursts = 0
}

/// 纯状态机：逐窗输入 Silero 语音概率，输出“有声 / 静音”时长统计。只替换能量法的有声判定，
/// 何时切段仍由 `AudioRecorder.checkSilence` 按各模式原有规则决定。
///
/// 判定语义与 SharedVAD 的 `VADSegmenter` 一致：概率按 alpha 0.35 指数平滑；平滑后 ≥ activation（0.5）
/// 记为有声，已确认语音后 > deactivation（activation − 0.15）仍记为有声（滞回）；连续有声 ≥ minSpeech（0.25 s）
/// 才确认本段有语音，更短的突发不占段（由录音器按 discarded 语义丢弃）。
///
/// 确定性、无 I/O、无线程：调用方加锁使用。
struct SileroActivityTracker {
    struct Config: Equatable {
        var activationThreshold: Float = 0.5
        var deactivationThreshold: Float? = nil
        var minSpeechDuration: TimeInterval = 0.25
        var probabilitySmoothing: Float = 0.35
        /// 每窗时长：512 样本 @ 16 kHz = 32 ms。
        var windowDuration: TimeInterval = 512.0 / 16_000.0

        var effectiveDeactivationThreshold: Float {
            deactivationThreshold ?? max(activationThreshold - 0.15, 0.01)
        }
    }

    let config: Config
    private(set) var snapshot = SileroActivitySnapshot()
    private var speechRun: TimeInterval = 0
    private var smoothed: Float?

    private static let eps: TimeInterval = 1e-9

    init(config: Config = Config()) {
        self.config = config
    }

    /// 处理一个窗的原始概率，返回该窗是否记为有声。
    @discardableResult
    mutating func process(probability raw: Float) -> Bool {
        let p = smooth(raw)
        let window = config.windowDuration
        let voiced = p >= config.activationThreshold
            || (snapshot.hasConfirmedSpeech && p > config.effectiveDeactivationThreshold)
        if voiced {
            speechRun += window
            snapshot.trailingSilence = 0
            snapshot.isInSpeechRun = true
            if snapshot.hasConfirmedSpeech {
                snapshot.voicedDuration += window
            } else if speechRun + Self.eps >= config.minSpeechDuration {
                snapshot.hasConfirmedSpeech = true
                snapshot.voicedDuration += speechRun
            }
        } else {
            if speechRun > 0 && !snapshot.hasConfirmedSpeech {
                snapshot.unconfirmedBursts += 1
            }
            speechRun = 0
            snapshot.isInSpeechRun = false
            snapshot.trailingSilence += window
        }
        return voiced
    }

    /// 段边界（录音器 flush 后）：清空段内统计，下一段重新确认语音。平滑状态属于音频流，保留。
    mutating func resetSegment() {
        snapshot = SileroActivitySnapshot()
        speechRun = 0
    }

    /// 物理音频流切换（引擎 restart / 恢复）：新流从零开始平滑与连续语音计数，段内统计保留
    /// （restart 前缓冲的音频仍属于当前段）。
    mutating func resetStream() {
        smoothed = nil
        if !snapshot.hasConfirmedSpeech {
            speechRun = 0
            snapshot.isInSpeechRun = false
        }
    }

    mutating func consumeUnconfirmedBursts() -> Int {
        let count = snapshot.unconfirmedBursts
        snapshot.unconfirmedBursts = 0
        return count
    }

    private mutating func smooth(_ p: Float) -> Float {
        let alpha = config.probabilitySmoothing
        guard alpha > 0 else { return p }
        let value: Float
        if let prev = smoothed {
            value = alpha * prev + (1 - alpha) * p
        } else {
            value = p
        }
        smoothed = value
        return value
    }
}

// MARK: - Segment decisions (pure)

/// Silero 引擎下 checkSilence 的切段判定。纯函数，表驱动单测。
enum SileroSegmentationPolicy {
    /// realtime / hybrid 的计时参数与能量法相同（只替换有声判定，不改各模式的触发时长）。
    static let realtimeSilence: TimeInterval = 0.6
    static let realtimeMaxVoiced: TimeInterval = 3.0
    static let hybridCommitSilence: TimeInterval = 1.5
    static let hybridMaxVoiced: TimeInterval = 9.0
    /// 段前静音裁剪后保留的音频（与 VADSegmenter 的 prefix padding 一致）。
    static let idlePrefixKeep: TimeInterval = 0.5

    private static let eps: TimeInterval = 1e-9

    enum Decision: Equatable {
        case none
        /// standard / realtime：flush 当前段交给 onSegmentReady。
        case flush
        /// hybrid：Layer B 定稿。
        case commit
    }

    /// - Parameter standardSilence: 用户选的静音档位（0.6 / 0.8 / 1.2 s），只用于 standard。
    static func decide(
        mode: TranscriptionMode,
        snapshot: SileroActivitySnapshot,
        standardSilence: TimeInterval
    ) -> Decision {
        guard snapshot.hasConfirmedSpeech else { return .none }
        switch mode {
        case .standard:
            return snapshot.trailingSilence + eps >= standardSilence ? .flush : .none
        case .realtime:
            return snapshot.trailingSilence + eps >= realtimeSilence
                || snapshot.voicedDuration + eps >= realtimeMaxVoiced ? .flush : .none
        case .hybrid:
            return snapshot.trailingSilence + eps >= hybridCommitSilence
                || snapshot.voicedDuration + eps >= hybridMaxVoiced ? .commit : .none
        }
    }

    /// 尚无确认语音、且最近已静音 ≥ prefix 时，可把缓冲裁剪到最后 prefix（+ 尚未分析的音频）。
    /// 短突发（< minSpeech）的音频随之丢弃。
    static func shouldTrimIdleAudio(_ snapshot: SileroActivitySnapshot) -> Bool {
        !snapshot.hasConfirmedSpeech
            && !snapshot.isInSpeechRun
            && snapshot.trailingSilence + eps >= idlePrefixKeep
    }

    /// 段前裁剪的能量保护：要丢弃的音频里，能量超过动态起音门槛的 chunk 累计达到此时长就不裁剪
    /// （Silero 给 < 0.5 的轻声 / 远场语音），留给下一段一起送 ASR。
    static let idleKeepLoudDuration: TimeInterval = 0.4

    /// 从前往后丢弃 rate-tagged chunk，只保留末尾至少 `seconds` 的音频（按 chunk 粒度，跨越边界的 chunk 保留）。
    /// 返回被丢弃的字节数。
    static func trimLeadingChunks(
        _ chunks: inout [AudioRateTaggedPCMChunk],
        keepingTrailing seconds: TimeInterval
    ) -> Int {
        let firstKept = leadingTrimCount(chunks, keepingTrailing: seconds)
        guard firstKept > 0 else { return 0 }
        let removed = chunks[..<firstKept].reduce(0) { $0 + $1.pcmData.count }
        chunks.removeFirst(firstKept)
        return removed
    }

    /// 只保留末尾至少 `seconds` 时要丢弃的前导 chunk 数。
    static func leadingTrimCount(_ chunks: [AudioRateTaggedPCMChunk], keepingTrailing seconds: TimeInterval) -> Int {
        var kept: TimeInterval = 0
        var firstKept = chunks.count
        while firstKept > 0 && kept < seconds {
            firstKept -= 1
            kept += duration(of: chunks[firstKept])
        }
        return firstKept
    }

    /// 是否可以丢弃前 `dropCount` 个 chunk：其中能量过起音门槛的累计 < `idleKeepLoudDuration`，
    /// 或缓冲已达 `maxRetained`（不无限保留）。
    static func shouldTrimIdleChunks(
        _ chunks: [AudioRateTaggedPCMChunk],
        dropCount: Int,
        energyOnset: Float,
        maxRetained: TimeInterval
    ) -> Bool {
        let n = min(max(dropCount, 0), chunks.count)
        guard n > 0 else { return false }
        if bufferedDuration(chunks) + eps >= maxRetained { return true }
        let loud = chunks[..<n].reduce(0.0) { acc, chunk in
            rms(of: chunk) >= energyOnset ? acc + duration(of: chunk) : acc
        }
        return loud + eps < idleKeepLoudDuration
    }

    static func bufferedDuration(_ chunks: [AudioRateTaggedPCMChunk]) -> TimeInterval {
        chunks.reduce(0) { $0 + duration(of: $1) }
    }

    private static func duration(of chunk: AudioRateTaggedPCMChunk) -> TimeInterval {
        guard chunk.sampleRate > 0 else { return 0 }
        return Double(chunk.pcmData.count / MemoryLayout<Int16>.stride) / chunk.sampleRate
    }

    private static func rms(of chunk: AudioRateTaggedPCMChunk) -> Float {
        chunk.pcmData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            guard !samples.isEmpty else { return 0 }
            var sum: Float = 0
            for s in samples {
                let f = Float(s) / Float(Int16.max)
                sum += f * f
            }
            return (sum / Float(samples.count)).squareRoot()
        }
    }
}

// MARK: - Inference worker

/// 一次语音输入会话的 Silero 推理器。
///
/// 线程：`enqueue` 由音频 tap 回调调用，只做加锁计数 + `queue.async`（PCM Data 是 tap 已拷贝好的值）；
/// 模型加载、Int16→Float、16 kHz 重采样、推理全部在专用串行队列上。checkSilence（主线程）只读加锁快照。
///
/// 采样率诚实性：每个 physical session（tap 的 streamID = 启动 / 重启操作 ID，单调递增）一个
/// `StreamingResampler16k`；streamID 变化即新建重采样器、`model.reset()`、清空窗缓冲，restart 前后的音频
/// 不进同一个 converter；比当前 streamID 小的迟到数据直接丢弃。
///
/// 失败：模型加载失败、推理抛错、或推理耗时超过音频时长的一半（处理满 3 s 后评估）→ `hasFailed`，
/// 之后不再处理任何数据；录音器在本会话回退能量法，不切回。
final class DictationSileroVAD: @unchecked Sendable {
    typealias ModelFactory = () throws -> VADProbabilityModel

    static let realtimeRatioLimit: Double = 0.5
    static let realtimeEvaluationAfter: TimeInterval = 3

    private let queue: DispatchQueue
    private let modelFactory: ModelFactory
    private let realtimeRatioLimit: Double
    private let realtimeEvaluationAfter: TimeInterval

    // Guarded by `lock`.
    private let lock = NSLock()
    private var tracker: SileroActivityTracker
    private var failureReason: String?
    private var invalidated = false
    private var enqueuedDuration: TimeInterval = 0
    private var processedDuration: TimeInterval = 0

    // Confined to `queue`.
    private var model: VADProbabilityModel?
    private var resampler: StreamingResampler16k?
    private var currentStreamID: UInt64?
    private var pending: [Float] = []
    private var inferenceSeconds: TimeInterval = 0
    private var inferredAudio: TimeInterval = 0

    init(
        queue: DispatchQueue,
        trackerConfig: SileroActivityTracker.Config = .init(),
        realtimeRatioLimit: Double = DictationSileroVAD.realtimeRatioLimit,
        realtimeEvaluationAfter: TimeInterval = DictationSileroVAD.realtimeEvaluationAfter,
        modelFactory: @escaping ModelFactory
    ) {
        self.queue = queue
        self.modelFactory = modelFactory
        self.realtimeRatioLimit = realtimeRatioLimit
        self.realtimeEvaluationAfter = realtimeEvaluationAfter
        tracker = SileroActivityTracker(config: trackerConfig)
    }

    /// 在推理队列上加载模型（首个音频到达前完成即可，不阻塞调用方）。
    func start() {
        queue.async { [self] in
            guard isUsable else { return }
            loadModelIfNeeded()
        }
    }

    /// tap 线程调用：只计数 + 入队。
    func enqueue(pcm: Data, sampleRate: Double, streamID: UInt64) {
        guard sampleRate > 0, !pcm.isEmpty else { return }
        let duration = Double(pcm.count / MemoryLayout<Int16>.stride) / sampleRate
        lock.lock()
        guard !invalidated, failureReason == nil else {
            lock.unlock()
            return
        }
        enqueuedDuration += duration
        lock.unlock()
        queue.async { [self] in
            process(pcm: pcm, sampleRate: sampleRate, streamID: streamID, duration: duration)
        }
    }

    /// nil = 已失败（调用方回退能量法）。
    var snapshot: SileroActivitySnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return failureReason == nil ? tracker.snapshot : nil
    }

    var hasFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failureReason != nil
    }

    var failureDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return failureReason
    }

    /// 已入队但尚未完成推理的音频时长（裁剪段前静音时多保留这部分）。
    var unprocessedDuration: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return max(0, enqueuedDuration - processedDuration)
    }

    func resetSegment() {
        lock.lock()
        tracker.resetSegment()
        lock.unlock()
    }

    /// 已入队未推理的音频超过 `limit`（模型加载 / 首个 prediction 卡住、磁盘忙）→ 标记失败，录音器本会话回退能量法。
    /// 在 checkSilence（主线程）调用，不依赖被卡住的推理队列。
    func failIfBacklogged(limit: TimeInterval) {
        lock.lock()
        let backlog = max(0, enqueuedDuration - processedDuration)
        let shouldFail = !invalidated && failureReason == nil && backlog > limit
        if shouldFail {
            failureReason = String(format: "Silero VAD backlog %.1fs (model load or inference stuck)", backlog)
        }
        lock.unlock()
        if shouldFail {
            print("[DictationSileroVAD] queue backlog \(String(format: "%.1f", backlog))s over \(limit)s; giving up")
        }
    }

    func consumeUnconfirmedBursts() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return tracker.consumeUnconfirmedBursts()
    }

    /// 会话结束：之后入队与已排队的数据都不再处理。
    func invalidate() {
        lock.lock()
        invalidated = true
        lock.unlock()
    }

    /// 测试用：等推理队列排空。
    func waitUntilIdle() {
        queue.sync {}
    }

    // MARK: - Queue-confined

    private var isUsable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !invalidated && failureReason == nil
    }

    private func markFailed(_ reason: String) {
        lock.lock()
        let first = failureReason == nil
        if first { failureReason = reason }
        lock.unlock()
        model = nil
        resampler = nil
        pending.removeAll()
        if first {
            print("[DictationSileroVAD] \(reason)")
        }
    }

    @discardableResult
    private func loadModelIfNeeded() -> Bool {
        if model != nil { return true }
        do {
            model = try modelFactory()
            return true
        } catch {
            markFailed("Silero VAD model load failed: \(error.localizedDescription)")
            return false
        }
    }

    private func process(pcm: Data, sampleRate: Double, streamID: UInt64, duration: TimeInterval) {
        defer {
            lock.lock()
            processedDuration += duration
            lock.unlock()
        }
        guard isUsable, loadModelIfNeeded(), let model else { return }

        if streamID != currentStreamID {
            if let current = currentStreamID, streamID < current {
                // 旧 physical session 的迟到 callback：不进当前流的重采样器与模型状态。
                return
            }
            model.reset()
            resampler = StreamingResampler16k()
            pending.removeAll()
            currentStreamID = streamID
            lock.lock()
            tracker.resetStream()
            lock.unlock()
        }
        guard let resampler else { return }

        let floats: [Float] = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Float($0) / Float(Int16.max) }
        }
        pending.append(contentsOf: resampler.process(floats, sampleRate: sampleRate))

        let size = model.windowSize
        var probabilities: [Float] = []
        var offset = 0
        let began = ProcessInfo.processInfo.systemUptime
        do {
            while pending.count - offset >= size {
                probabilities.append(try model.probability(for: Array(pending[offset..<(offset + size)])))
                offset += size
            }
        } catch {
            markFailed("Silero VAD inference failed: \(error.localizedDescription)")
            return
        }
        if offset > 0 { pending.removeFirst(offset) }
        guard !probabilities.isEmpty else { return }

        inferenceSeconds += ProcessInfo.processInfo.systemUptime - began
        inferredAudio += Double(probabilities.count * size) / StreamingResampler16k.outputSampleRate

        lock.lock()
        if !invalidated {
            for p in probabilities {
                tracker.process(probability: p)
            }
        }
        lock.unlock()

        if inferredAudio >= realtimeEvaluationAfter,
           inferenceSeconds > inferredAudio * realtimeRatioLimit {
            markFailed(String(
                format: "Silero VAD too slow (%.2fs inference for %.2fs audio)",
                inferenceSeconds, inferredAudio
            ))
        }
    }

    /// 后台预热共享模型缓存（选择 Silero 时 / 启动时调用，失败静默，会话开始时会再次尝试并按失败回退）。
    static func prewarm() {
        DispatchQueue.global(qos: .utility).async {
            _ = try? SileroVADModelLoader.shared.model()
        }
    }
}
