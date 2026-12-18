import Testing
import Foundation
@testable import Voice2TextiOS

/// `VADSegmenter`（SharedVAD，iOS / macOS 共用）的纯状态机测试：合成逐窗概率序列，
/// 每个窗的 PCM 填入窗序号，便于追踪段内样本来自哪个窗。默认关闭概率平滑，按窗精确计数。
/// 窗长 512 样本 = 32 ms：minSpeech 0.25 s = 8 窗，minSilence 0.8 s = 25 窗，prefix 0.5 s = 8000 样本。
@Suite("VADSegmenter — 滞回 / minSpeech / minSilence / prefix / maxSegment / flush")
struct VADSegmenterTests {

    private static let win = 512

    private func config(_ edit: (inout VADSegmenterConfig) -> Void = { _ in }) -> VADSegmenterConfig {
        var c = VADSegmenterConfig.dictation
        c.probabilitySmoothing = 0
        edit(&c)
        return c
    }

    /// 依次喂入 (概率, 窗数) 序列；窗序号从 `firstWindowId` 起连续编号，写进该窗每个样本。
    @discardableResult
    private func feed(
        _ seg: inout VADSegmenter,
        _ runs: [(Float, Int)],
        firstWindowId: Int = 0
    ) -> (events: [VADSegmenterEvent], nextWindowId: Int) {
        var events: [VADSegmenterEvent] = []
        var id = firstWindowId
        for (p, n) in runs {
            for _ in 0..<n {
                let frame = [Int16](repeating: Int16(truncatingIfNeeded: id), count: Self.win)
                events += seg.process(probability: p, frame: frame)
                id += 1
            }
        }
        return (events, id)
    }

    private func segments(_ events: [VADSegmenterEvent]) -> [VADSegment] {
        events.compactMap { if case .speechEnded(let s) = $0 { return s } else { return nil } }
    }

    private func starts(_ events: [VADSegmenterEvent]) -> [Int] {
        events.compactMap { if case .speechStarted(let i) = $0 { return i } else { return nil } }
    }

    @Test("默认参数：deactivation = activation − 0.15，听写 minSilence 0.8 s")
    func defaults() {
        let c = VADSegmenterConfig.dictation
        #expect(c.activationThreshold == 0.5)
        #expect(abs(c.effectiveDeactivationThreshold - 0.35) < 1e-6)
        #expect(c.minSpeechDuration == 0.25)
        #expect(c.minSilenceDuration == 0.8)
        #expect(c.prefixPaddingDuration == 0.5)
        #expect(c.maxSegmentDuration == 20)
    }

    @Test("滞回：语音态下 0.4（介于 0.35 与 0.5）仍算语音；静音态下 0.4 不触发开始")
    func hysteresis() {
        var seg = VADSegmenter(config: config())
        // 静音态下长时间 0.4：不应开始
        var r = feed(&seg, [(0.4, 50)])
        #expect(r.events.isEmpty)

        // 0.9 × 10 → 第 8 窗确认开始；随后 0.4 × 60 保持语音态；0.1 × 25 → 结束
        r = feed(&seg, [(0.9, 10), (0.4, 60), (0.1, 25)], firstWindowId: r.nextWindowId)
        #expect(starts(r.events) == [0])
        let segs = segments(r.events)
        #expect(segs.count == 1)
        #expect(segs.first?.forcedCut == false)
        // 0.4 段没有让静音计时累计：段内含全部 10 + 60 个语音窗与 25 个静音窗（外加 prefix）
        #expect((segs.first?.samples.count ?? 0) >= (10 + 60 + 25) * Self.win)

        // 只差一点：24 窗静音不结束
        var seg2 = VADSegmenter(config: config())
        let r2 = feed(&seg2, [(0.9, 10), (0.3, 24)])
        #expect(segments(r2.events).isEmpty)
        #expect(seg2.isSpeaking)
    }

    @Test("minSpeech：短于 0.25 s 的突发被丢弃，且不占段序号")
    func minSpeechDiscard() {
        var seg = VADSegmenter(config: config())
        var r = feed(&seg, [(0.0, 20), (0.95, 7), (0.0, 40)])
        #expect(r.events.isEmpty)
        #expect(seg.nextSegmentIndex == 0)

        // 恰好 8 窗（0.256 s）确认开始，序号仍为 0
        r = feed(&seg, [(0.95, 8)], firstWindowId: r.nextWindowId)
        #expect(starts(r.events) == [0])
    }

    @Test("minSilence：24 窗停顿不切段，25 窗停顿切段")
    func minSilence() {
        var seg = VADSegmenter(config: config())
        let r = feed(&seg, [(0.9, 20), (0.1, 24), (0.9, 20), (0.1, 25)])
        #expect(segments(r.events).count == 1)
        #expect(starts(r.events) == [0])

        var seg2 = VADSegmenter(config: config())
        let r2 = feed(&seg2, [(0.9, 20), (0.1, 25), (0.9, 20), (0.1, 25)])
        let segs = segments(r2.events)
        #expect(segs.map(\.index) == [0, 1])
        #expect(starts(r2.events) == [0, 1])
    }

    @Test("prefix padding：段开头保留语音前 0.5 s（8000 样本），startSample 精确")
    func prefixPadding() throws {
        var seg = VADSegmenter(config: config())
        let r = feed(&seg, [(0.0, 50), (0.9, 20), (0.0, 25)])
        let s = try #require(segments(r.events).first)
        let speechStart = 50 * Self.win
        #expect(s.startSample == speechStart - 8000)
        #expect(s.samples.count == 8000 + (20 + 25) * Self.win)
        // 第一个样本来自窗 34（17600 / 512 = 34.375），语音起点处的样本来自窗 50
        #expect(s.samples.first == 34)
        #expect(s.samples[8000] == 50)
    }

    @Test("prefix 不吃进上一段的语音尾巴（minSilence < prefix 时只保留静音部分）")
    func prefixDoesNotDuplicateSpeech() {
        // minSilence 0.3 s → 10 窗（0.32 s）静音即结束；静音 5120 样本 < prefix 8000
        var seg = VADSegmenter(config: config { $0.minSilenceDuration = 0.3 })
        let r = feed(&seg, [(0.9, 20), (0.0, 10), (0.9, 20), (0.0, 10)])
        let segs = segments(r.events)
        #expect(segs.count == 2)
        let a = segs[0], b = segs[1]
        // 两段样本区间不重叠
        #expect(b.startSample >= a.startSample + a.samples.count - 10 * Self.win)
        #expect(b.startSample == 20 * Self.win)
        // 第二段开头是第一段之后的静音窗（窗 20..29），不是第一段的语音窗（0..19）
        #expect(b.samples.first == 20)
        #expect(b.samples.count == (10 + 20 + 10) * Self.win)
    }

    @Test("maxSegment 硬上限：20 s 连续语音强制切，新段无缝接续、样本不丢不重")
    func maxSegmentHardCut() throws {
        var seg = VADSegmenter(config: config())
        let r = feed(&seg, [(0.9, 700)])  // 22.4 s，无停顿
        let segs = segments(r.events)
        #expect(segs.count == 1)
        let first = try #require(segs.first)
        #expect(first.forcedCut)
        #expect(first.samples.count == 625 * Self.win)   // 20 s = 320000 样本
        #expect(starts(r.events) == [0, 1])
        #expect(seg.isSpeaking)

        let flushed = seg.flush()
        let tail = try #require(flushed)
        #expect(tail.index == 1)
        #expect(tail.forcedCut == false)
        #expect(tail.startSample == first.startSample + first.samples.count)
        #expect(first.samples.count + tail.samples.count == 700 * Self.win)
        #expect(tail.samples.first == 625)
    }

    @Test("maxSegment 软上限：超过 15 s 后遇 0.2 s 停顿即切，回到静音态")
    func maxSegmentSoftCut() {
        var seg = VADSegmenter(config: config())
        // 16 s 语音 + 7 窗（0.224 s）停顿 → 软切；再说 20 窗 → 新段
        let r = feed(&seg, [(0.9, 500), (0.1, 7), (0.9, 20)])
        let segs = segments(r.events)
        #expect(segs.count == 1)
        #expect(segs.first?.forcedCut == true)
        #expect(segs.first?.samples.count == 507 * Self.win)
        #expect(starts(r.events) == [0, 1])

        // 15 s 之前的同样停顿不切
        var seg2 = VADSegmenter(config: config())
        let r2 = feed(&seg2, [(0.9, 300), (0.1, 7), (0.9, 20)])
        #expect(segments(r2.events).isEmpty)
    }

    @Test("flush：语音态输出尾段；静音态 / 未确认的短突发返回 nil；段序号连续")
    func flush() throws {
        var seg = VADSegmenter(config: config())
        feed(&seg, [(0.0, 10), (0.9, 12)])
        let flushed = seg.flush()
        let tail = try #require(flushed)
        #expect(tail.index == 0)
        #expect(tail.forcedCut == false)
        #expect(!seg.isSpeaking)

        // 静音态 flush
        #expect(seg.flush() == nil)

        // 未达 minSpeech 的突发 flush 丢弃
        feed(&seg, [(0.9, 5)])
        #expect(seg.flush() == nil)

        // 后续段序号接着 1
        let r = feed(&seg, [(0.9, 10)])
        #expect(starts(r.events) == [1])
    }

    /// 依次喂入 (概率, 幅度, 窗数)：每窗是幅度恒定的 PCM（RMS = 幅度）。
    @discardableResult
    private func feedLevels(_ seg: inout VADSegmenter, _ runs: [(Float, Float, Int)]) -> [VADSegmenterEvent] {
        var events: [VADSegmenterEvent] = []
        for (p, amplitude, n) in runs {
            let frame = [Int16](repeating: Int16(amplitude * 32_767), count: Self.win)
            for _ in 0..<n { events += seg.process(probability: p, frame: frame) }
        }
        return events
    }

    private static let windowSeconds = 512.0 / 16_000

    @Test("flush(includeUnconfirmed:)：段结束后的短词（6 窗 = 0.192 s < minSpeech）紧接停止 → 输出尾段")
    func flushKeepsUnconfirmedTail() throws {
        var seg = VADSegmenter(config: config())
        let r = feed(&seg, [(0.0, 10), (0.9, 12), (0.0, 30), (0.9, 6)])
        #expect(segments(r.events).count == 1)
        var plain = seg
        #expect(plain.flush() == nil)   // 默认：未确认的短突发丢弃

        let flushed = seg.flush(includeUnconfirmed: true)
        let tail = try #require(flushed)
        #expect(tail.index == 1)
        // 尾段末尾正是这 6 个语音窗（窗序号 52...57）
        let lastWindows = Array(tail.samples.suffix(6 * Self.win))
        #expect(lastWindows.first == 52)
        #expect(lastWindows.last == 57)
    }

    @Test("flush(includeUnconfirmed:)：段结束后只有静音 → 不重复输出")
    func flushUnconfirmedSilenceOnly() {
        var seg = VADSegmenter(config: config())
        feed(&seg, [(0.0, 10), (0.9, 12), (0.0, 30)])
        #expect(seg.flush(includeUnconfirmed: true) == nil)
    }

    @Test("漏检统计：段外概率不低（0.4）且能量过门槛的窗被丢弃 → 计入 missedSpeechDuration")
    func missedSoftSpeechCounted() {
        var seg = VADSegmenter(config: config())
        let events = feedLevels(&seg, [(0.0, 0, 20), (0.4, 0.03, 40), (0.0, 0, 30)])
        #expect(segments(events).isEmpty)
        #expect(abs(seg.missedSpeechDuration - 40 * Self.windowSeconds) < 1e-9)
    }

    @Test("漏检统计：低概率噪声、过轻的声音、已送出的段都不计入")
    func missedSpeechIgnoresNoiseAndEmitted() {
        var noise = VADSegmenter(config: config())
        feedLevels(&noise, [(0.05, 0.1, 40), (0.0, 0, 30)])          // 响亮但概率低（键盘声）
        #expect(noise.missedSpeechDuration == 0)

        var quiet = VADSegmenter(config: config())
        feedLevels(&quiet, [(0.0, 0, 20), (0.4, 0.003, 40), (0.0, 0, 30)])   // 低于起音门槛
        #expect(quiet.missedSpeechDuration == 0)

        var emitted = VADSegmenter(config: config())
        let events = feedLevels(&emitted, [(0.0, 0, 10), (0.9, 0.2, 20), (0.4, 0.2, 10), (0.0, 0, 40)])
        #expect(segments(events).count == 1)
        #expect(emitted.missedSpeechDuration == 0)
    }

    @Test("漏检统计：被丢弃的未确认短突发（语音窗）计入")
    func droppedBurstCounted() {
        var seg = VADSegmenter(config: config())
        feedLevels(&seg, [(0.0, 0, 10), (0.9, 0.2, 5), (0.0, 0, 30)])
        #expect(abs(seg.missedSpeechDuration - 5 * Self.windowSeconds) < 1e-9)
        // 停止时 flush 缓冲里没送出的突发也计入
        var tail = VADSegmenter(config: config())
        feedLevels(&tail, [(0.0, 0, 10), (0.9, 0.2, 5)])
        #expect(tail.flush() == nil)
        #expect(abs(tail.missedSpeechDuration - 5 * Self.windowSeconds) < 1e-9)
    }

    @Test("概率平滑（alpha 0.35，与 livekit 一致）：单窗尖峰不足以确认开始")
    func smoothingMatchesLivekit() {
        var seg = VADSegmenter(config: .dictation)
        // 0 → 1：平滑后 0.65 ≥ 0.5，只累计 1 窗；随后 0：平滑后 0.2275 → 静音，语音计时清零
        let r = feed(&seg, [(0.0, 5), (1.0, 1), (0.0, 30)])
        #expect(r.events.isEmpty)
        let r2 = feed(&seg, [(1.0, 8)], firstWindowId: r.nextWindowId)
        #expect(starts(r2.events) == [0])
    }
}
