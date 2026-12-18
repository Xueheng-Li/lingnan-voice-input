import Foundation

/// 把麦克风 PCM 变成 VAD 段事件：任意采样率 → 有状态重采样到 16 kHz → 按 512 样本窗喂模型 → `VADSegmenter`。
///
/// 非线程安全：调用方用单一串行队列持有（iOS 语音输入用 `SegmentedDictationController` 的 VAD 队列；
/// 不要在音频 tap 回调或 MainActor 上直接调用 `push`，tap 回调只拷贝样本并入队）。
final class VADSegmentationPipeline {
    private let model: VADProbabilityModel
    private let resampler = StreamingResampler16k()
    private(set) var segmenter: VADSegmenter
    private var pending: [Float] = []
    /// 已推理的窗数（调试 / 测试用）。
    private(set) var windowsProcessed = 0

    /// 段外被丢弃的疑似语音时长（秒），见 `VADSegmenter.missedSpeechDuration`。
    var missedSpeechDuration: Double { segmenter.missedSpeechDuration }

    init(model: VADProbabilityModel, config: VADSegmenterConfig = .dictation) {
        self.model = model
        var cfg = config
        cfg.windowSize = model.windowSize
        cfg.sampleRate = StreamingResampler16k.outputSampleRate
        segmenter = VADSegmenter(config: cfg)
    }

    /// 输入一段 mono Float 样本（[-1, 1]，任意采样率）。模型推理失败时抛错，调用方应放弃 VAD 路径。
    func push(samples: [Float], sampleRate: Double) throws -> [VADSegmenterEvent] {
        let resampled = resampler.process(samples, sampleRate: sampleRate)
        pending.append(contentsOf: resampled)
        return try runWindows()
    }

    /// 停止时调用：排空重采样器、处理剩余完整窗，再 flush 尾段。不足一窗（< 32 ms）的尾巴丢弃。
    /// - Parameter includeUnconfirmedTail: 停止前的短词（未达 minSpeech）也作为尾段输出，默认开启（见 `VADSegmenter.flush`）。
    func finish(includeUnconfirmedTail: Bool = true) throws -> [VADSegmenterEvent] {
        pending.append(contentsOf: resampler.drain())
        var events = try runWindows()
        pending.removeAll()
        if let tail = segmenter.flush(includeUnconfirmed: includeUnconfirmedTail) {
            events.append(.speechEnded(tail))
        }
        return events
    }

    /// 丢弃所有缓冲与流式状态（模型 LSTM state、重采样器、切段状态）。
    func reset() {
        pending.removeAll()
        resampler.reset()
        model.reset()
        segmenter = VADSegmenter(config: segmenter.config)
        windowsProcessed = 0
    }

    private func runWindows() throws -> [VADSegmenterEvent] {
        let size = model.windowSize
        var events: [VADSegmenterEvent] = []
        var offset = 0
        while pending.count - offset >= size {
            let window = Array(pending[offset..<(offset + size)])
            let p = try model.probability(for: window)
            events += segmenter.process(probability: p, frame: VADPCM.int16(from: window[...]))
            windowsProcessed += 1
            offset += size
        }
        if offset > 0 { pending.removeFirst(offset) }
        return events
    }
}
