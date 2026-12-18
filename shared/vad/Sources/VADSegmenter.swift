import Foundation

/// VAD 切段参数。时长单位为秒，内部按 16 kHz 窗（默认 512 样本 = 32 ms）累计。
///
/// 默认值参考 livekit-plugins-silero（deactivation = activation − 0.15，prefix padding 0.5 s，
/// 概率指数平滑 alpha 0.35），但 minSilence 按听写场景取 0.8 s：实时对话场景常用的 0.4 s 适合短轮次，
/// 用在听写上会把一句话切成碎片、丢掉 ASR 上下文。
struct VADSegmenterConfig: Equatable {
    /// 概率 ≥ 此值视为语音（进入语音态的门槛）。
    var activationThreshold: Float = 0.5
    /// 已在语音态时，概率 > 此值仍视为语音（滞回下沿）。nil = max(activation − 0.15, 0.01)。
    var deactivationThreshold: Float? = nil
    /// 连续语音达到此时长才确认开始一段；更短的突发（咳嗽、敲击）被丢弃。
    var minSpeechDuration: Double = 0.25
    /// 语音态下连续静音达到此时长即结束一段。
    var minSilenceDuration: Double = 0.8
    /// 每段开头保留的语音前音频，防止吞掉起始辅音。
    var prefixPaddingDuration: Double = 0.5
    /// 单段最长时长。超过 `softMaxSegmentDuration` 后遇到短停顿即切，达到此值则强制切。
    var maxSegmentDuration: Double = 20
    /// 软上限：段长超过此值后，连续静音达到 `softCutSilenceDuration` 就提前切段（nil = maxSegment × 0.75）。
    var softMaxSegmentDuration: Double? = nil
    var softCutSilenceDuration: Double = 0.2
    /// 概率指数平滑系数（filtered = alpha·prev + (1−alpha)·p），与 livekit ExpFilter(alpha=0.35) 一致；0 = 不平滑。
    var probabilitySmoothing: Float = 0.35
    /// 漏检统计：段外被丢弃的窗里，平滑概率 ≥ 此值且能量高于动态起音门槛的，记为“疑似语音”
    /// （Silero 对轻声 / 远场 / 带背景音乐的语音常给 0.2–0.5，没到 activation）。低于此值的窗视为环境声，
    /// 同时用来更新噪声底。
    var missedSpeechMinProbability: Float = 0.15
    /// 疑似语音的能量下限（与 macOS 能量法的 `dynamicOnsetFloor` 一致）：起音门槛 =
    /// max(clamp(噪声底 × 1.8, 0.006, 0.045) × 1.6, 此值)。
    var missedSpeechEnergyFloor: Float = 0.012
    /// 采样率与窗长（Silero 16 kHz）。
    var sampleRate: Double = 16_000
    var windowSize: Int = 512

    var effectiveDeactivationThreshold: Float {
        deactivationThreshold ?? max(activationThreshold - 0.15, 0.01)
    }

    var effectiveSoftMaxSegmentDuration: Double {
        softMaxSegmentDuration ?? maxSegmentDuration * 0.75
    }

    /// 听写默认参数（iOS 语音输入 tab 使用）。
    static let dictation = VADSegmenterConfig()
}

/// 切出的一段语音（16 kHz mono Int16）。
struct VADSegment: Equatable {
    /// 本会话内从 0 开始的段序号（只有确认开始的段才占号，被丢弃的短突发不占号）。
    let index: Int
    let samples: [Int16]
    /// 段内第一个样本在整个 16 kHz 流中的位置（含 prefix padding）。
    let startSample: Int
    /// 段结束时是否因超长被提前切开（而非自然静音结束 / flush）。
    let forcedCut: Bool

    var duration: Double { Double(samples.count) / 16_000 }
}

enum VADSegmenterEvent: Equatable {
    case speechStarted(index: Int)
    case speechEnded(VADSegment)
}

/// 纯状态机：输入逐窗语音概率和该窗的 16 kHz PCM，输出段开始 / 段结束事件。
///
/// 语义对齐 livekit-plugins-silero `VADStream._main_task`：
/// - 概率 ≥ activation，或已在语音态且 > deactivation → 记为语音窗，静音计时清零；
///   未在语音态时语音累计 ≥ minSpeech 即确认开始（`speechStarted`）。
/// - 否则记为静音窗，语音计时清零；未在语音态时把缓冲裁剪到 prefix padding；
///   语音态下静音累计 ≥ minSilence 即结束一段（`speechEnded`，段内含开头 padding 与结尾静音）。
///
/// 与 livekit 的差异：
/// - 段结束后作为下一段 prefix 保留的音频不超过本段结尾的静音长度，避免把上一段的语音尾巴重复送进下一段。
/// - 增加 maxSegment：超过软上限后遇短停顿即在停顿处切开（回到静音态）；达到硬上限仍无停顿则强制切，
///   新段从切点无缝接续（保持语音态，不再加 padding）。
/// - 漏检统计：段外被丢弃的疑似语音（语音窗或“概率不低 + 能量过门槛”的窗）累计为 `missedSpeechDuration`，
///   供调用方决定是否用整段录音补转写；`flush(includeUnconfirmed:)` 可在停止时保留未确认的尾词。
///
/// 确定性、无 I/O、无线程：调用方在单一串行队列上使用。
struct VADSegmenter {
    let config: VADSegmenterConfig

    private(set) var isSpeaking = false
    private(set) var nextSegmentIndex = 0
    /// 已处理的 16 kHz 样本总数。
    private(set) var processedSamples = 0
    /// 段外被丢弃的“疑似语音”样本数（见 `missedSpeechDuration`）。
    private(set) var missedSpeechSamples = 0

    private var buffer: [Int16] = []
    /// `buffer[0]` 在整个流中的样本位置。
    private var bufferStartSample = 0
    private var speechRun = 0.0
    private var silenceRun = 0.0
    /// 当前语音态下连续静音的样本数（用于限制段后保留的 prefix，不吃进语音尾巴）。
    private var silenceRunSamples = 0
    private var smoothed: Float?
    /// 已作为段输出的样本上界（流位置）：此前的样本已送出，丢弃时不计入漏检。
    private var emittedUntilSample = 0
    /// 缓冲中、尚未作为段输出的疑似语音窗（流位置 + 样本数），丢弃时计入 `missedSpeechSamples`。
    private var suspectWindows: [(start: Int, count: Int)] = []
    /// 最后一个记为语音（含未确认短突发）的窗的结束位置。
    private var lastVoicedEndSample = 0
    /// 环境噪声底估计（窗 RMS，EMA-min：快降慢升，只用明显非语音的窗更新），与 macOS `NoiseFloorEstimator` 同参数。
    private var noiseFloor: Float = 0.006

    private let windowDuration: Double
    private let prefixSamples: Int
    private let maxSegmentSamples: Int
    private let softMaxSegmentSamples: Int

    init(config: VADSegmenterConfig = .dictation) {
        self.config = config
        windowDuration = Double(config.windowSize) / config.sampleRate
        prefixSamples = Int(config.prefixPaddingDuration * config.sampleRate)
        maxSegmentSamples = max(config.windowSize, Int(config.maxSegmentDuration * config.sampleRate))
        softMaxSegmentSamples = min(maxSegmentSamples, Int(config.effectiveSoftMaxSegmentDuration * config.sampleRate))
    }

    /// 处理一个窗。`frame` 为该窗对应的 16 kHz PCM（通常 `windowSize` 个样本）。
    mutating func process(probability rawProbability: Float, frame: [Int16]) -> [VADSegmenterEvent] {
        var events: [VADSegmenterEvent] = []
        let p = smooth(rawProbability)

        let frameStart = processedSamples
        buffer.append(contentsOf: frame)
        processedSamples += frame.count

        // 时长按窗数累计（与 livekit 一致）；用 1e-9 容差吸收浮点累加误差
        let eps = 1e-9
        let voiced = p >= config.activationThreshold || (isSpeaking && p > config.effectiveDeactivationThreshold)
        trackEnergy(probability: p, frame: frame, frameStart: frameStart, voiced: voiced)
        if voiced {
            speechRun += windowDuration
            silenceRun = 0
            silenceRunSamples = 0
            if !isSpeaking && speechRun + eps >= config.minSpeechDuration {
                isSpeaking = true
                events.append(.speechStarted(index: nextSegmentIndex))
            }
        } else {
            silenceRun += windowDuration
            speechRun = 0
            if isSpeaking {
                silenceRunSamples += frame.count
            } else {
                trimToPrefix(maxKeep: prefixSamples)
            }
            if isSpeaking && silenceRun + eps >= config.minSilenceDuration {
                events.append(.speechEnded(endSegment(forced: false)))
                // 保留结尾静音的最后一部分作为下一段的 prefix（不超过静音长度，不含语音）
                trimToPrefix(maxKeep: min(prefixSamples, silenceRunSamples))
                silenceRunSamples = 0
                return events
            }
        }

        if isSpeaking {
            if buffer.count >= softMaxSegmentSamples && silenceRun + eps >= config.softCutSilenceDuration {
                // 软上限：段已较长且出现短停顿 → 在停顿处切开，回到静音态（停顿音频留作下一段 prefix）
                events.append(.speechEnded(endSegment(forced: true)))
                trimToPrefix(maxKeep: min(prefixSamples, silenceRunSamples))
                silenceRunSamples = 0
            } else if buffer.count >= maxSegmentSamples {
                // 硬上限：一直没有停顿 → 强制切，紧接着从切点开始新段（仍在语音态，不加 padding 以免重复）
                events.append(.speechEnded(endSegment(forced: true)))
                buffer.removeAll(keepingCapacity: true)
                bufferStartSample = processedSamples
                silenceRunSamples = 0
                isSpeaking = true
                events.append(.speechStarted(index: nextSegmentIndex))
            }
        }
        return events
    }

    /// 停止时调用：语音态则输出尾段。之后状态复位（段序号继续递增）。
    ///
    /// - Parameter includeUnconfirmed: 为 true 时（用户点停止），缓冲里还有未送出的语音窗（未达 minSpeech 的
    ///   短词，如停顿后补的“对。”）或疑似语音窗，也作为尾段输出，不丢字；ASR 判空的尾段由调用方跳过。
    ///   为 false 时未确认的短突发丢弃（计入漏检统计）。
    mutating func flush(includeUnconfirmed: Bool = false) -> VADSegment? {
        defer { resetStream() }
        guard !buffer.isEmpty else { return nil }
        if isSpeaking { return endSegment(forced: false) }
        if includeUnconfirmed && hasUnemittedSpeechLikeAudio {
            return endSegment(forced: false)
        }
        accountDropped(upTo: bufferStartSample + buffer.count)
        return nil
    }

    /// 清空缓冲与计时（不重置段序号、样本计数与漏检统计）。
    mutating func resetStream() {
        isSpeaking = false
        buffer.removeAll(keepingCapacity: true)
        bufferStartSample = processedSamples
        speechRun = 0
        silenceRun = 0
        silenceRunSamples = 0
        smoothed = nil
        suspectWindows.removeAll()
    }

    /// 段外被丢弃的疑似语音总时长（秒）：VAD 没有确认、也没有送进任何段的语音样音频。
    /// 调用方据此判断是否需要用整段录音补一次转写。
    var missedSpeechDuration: Double { Double(missedSpeechSamples) / config.sampleRate }

    // MARK: - Private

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

    private mutating func endSegment(forced: Bool) -> VADSegment {
        let segment = VADSegment(index: nextSegmentIndex, samples: buffer, startSample: bufferStartSample, forcedCut: forced)
        nextSegmentIndex += 1
        isSpeaking = false
        speechRun = 0
        silenceRun = 0
        emittedUntilSample = max(emittedUntilSample, bufferStartSample + buffer.count)
        suspectWindows.removeAll()
        return segment
    }

    private mutating func trimToPrefix(maxKeep: Int) {
        let keep = max(0, maxKeep)
        guard buffer.count > keep else { return }
        let drop = buffer.count - keep
        accountDropped(upTo: bufferStartSample + drop)
        buffer.removeFirst(drop)
        bufferStartSample += drop
    }

    /// 缓冲里是否还有未送出的语音窗或疑似语音窗。
    private var hasUnemittedSpeechLikeAudio: Bool {
        let lower = max(bufferStartSample, emittedUntilSample)
        if lastVoicedEndSample > lower { return true }
        return suspectWindows.contains { $0.start + $0.count > lower }
    }

    /// 丢弃流位置 `end` 之前的缓冲：其中尚未送出的疑似语音样本计入漏检。
    private mutating func accountDropped(upTo end: Int) {
        guard !suspectWindows.isEmpty else { return }
        let lower = max(bufferStartSample, emittedUntilSample)
        var remaining: [(start: Int, count: Int)] = []
        for window in suspectWindows {
            let windowEnd = window.start + window.count
            let overlap = min(windowEnd, end) - max(window.start, lower)
            if overlap > 0 { missedSpeechSamples += overlap }
            if windowEnd > end {
                let start = max(window.start, end)
                remaining.append((start, windowEnd - start))
            }
        }
        suspectWindows = remaining
    }

    /// 能量侧统计：更新噪声底；记录未在语音态内的疑似语音窗（语音窗，或概率不低且能量过起音门槛的窗）。
    private mutating func trackEnergy(probability p: Float, frame: [Int16], frameStart: Int, voiced: Bool) {
        guard !frame.isEmpty else { return }
        var sumSquares: Float = 0
        for sample in frame {
            let f = Float(sample) / 32_768
            sumSquares += f * f
        }
        let rms = (sumSquares / Float(frame.count)).squareRoot()

        if voiced { lastVoicedEndSample = frameStart + frame.count }

        if p < config.missedSpeechMinProbability {
            // 快降慢升（attack 0.5 / release 0.02），与 macOS NoiseFloorEstimator 一致
            noiseFloor += (rms < noiseFloor ? 0.5 : 0.02) * (rms - noiseFloor)
        }
        guard !isSpeaking else { return }   // 语音态内的窗随段送出，不会被丢弃
        let silenceFloor = min(max(noiseFloor * 1.8, 0.006), 0.045)
        let onset = max(silenceFloor * 1.6, config.missedSpeechEnergyFloor)
        let suspect = voiced || (p >= config.missedSpeechMinProbability && rms >= onset)
        if suspect {
            suspectWindows.append((frameStart, frame.count))
        }
    }
}
