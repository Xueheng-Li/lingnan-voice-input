import Testing
import Foundation
@testable import Voice2TextiOS

/// 语音输入逐段转写的纯逻辑：按序拼接（乱序完成）、失败段跳过、迟到作废、并发上限、重试、
/// 以及 `SegmentedDictationController` 端到端（假模型 + 假 ASR，不触网、不碰麦克风）。
@Suite("SegmentTextAssembler — 按序拼接 / 失败段 / 迟到作废")
struct SegmentTextAssemblerTests {

    private func assembler(_ n: Int, generation: Int = 1) -> SegmentTextAssembler {
        var a = SegmentTextAssembler(generation: generation)
        for i in 0..<n { a.markSubmitted(i) }
        return a
    }

    @Test("乱序完成：只显示从第 0 段起连续出结果的前缀，全文按段序")
    func outOfOrder() {
        var a = assembler(3)
        let ok1 = a.record(index: 2, outcome: .text("丙"), generation: 1)
        #expect(ok1)
        #expect(a.displayText == "")
        let ok2 = a.record(index: 0, outcome: .text("甲"), generation: 1)
        #expect(ok2)
        #expect(a.displayText == "甲")
        #expect(!a.isComplete)
        let ok3 = a.record(index: 1, outcome: .text("乙"), generation: 1)
        #expect(ok3)
        #expect(a.displayText == "甲乙丙")
        #expect(a.fullText == "甲乙丙")
        #expect(a.isComplete)
    }

    @Test("失败段：显示与全文都跳过，计数正确，不阻塞后续段显示")
    func failedSegmentSkipped() {
        var a = assembler(3)
        a.record(index: 0, outcome: .text("甲"), generation: 1)
        a.record(index: 2, outcome: .text("丙"), generation: 1)
        #expect(a.displayText == "甲")
        a.record(index: 1, outcome: .failed("超时"), generation: 1)
        #expect(a.displayText == "甲丙")
        #expect(a.fullText == "甲丙")
        #expect(a.failedCount == 1)
        #expect(a.succeededCount == 2)
    }

    @Test("迟到作废：generation 不符 / 重复 / 未提交的结果被忽略")
    func staleIgnored() {
        var a = assembler(2, generation: 7)
        let ok4 = a.record(index: 0, outcome: .text("旧会话"), generation: 6)
        #expect(!ok4)
        #expect(a.resolvedCount == 0)
        let ok5 = a.record(index: 0, outcome: .text("甲"), generation: 7)
        #expect(ok5)
        let ok6 = a.record(index: 0, outcome: .text("重复"), generation: 7)
        #expect(!ok6)
        let ok7 = a.record(index: 5, outcome: .text("未提交"), generation: 7)
        #expect(!ok7)
        #expect(a.fullText == "甲")
    }

    @Test("拼接：中文直接相接，英文单词之间补空格，空段跳过")
    func join() {
        #expect(SegmentTextAssembler.join(["你好", "世界"]) == "你好世界")
        #expect(SegmentTextAssembler.join(["hello", "world"]) == "hello world")
        #expect(SegmentTextAssembler.join(["你好", "world"]) == "你好world")
        #expect(SegmentTextAssembler.join(["  a ", "", "  ", "b"]) == "a b")
        #expect(SegmentTextAssembler.join(["版本 2", "3 号"]) == "版本 2 3 号")
        #expect(SegmentTextAssembler.join(["结束。", "Next"]) == "结束。Next")
    }

    @Test("拼接：英文句末标点 / 逗号 / 右引号 / 右括号后接英文补空格，中文标点不补")
    func joinAfterASCIIPunctuation() {
        #expect(SegmentTextAssembler.join(["I went home.", "Then I slept."]) == "I went home. Then I slept.")
        #expect(SegmentTextAssembler.join(["Yes,", "sure"]) == "Yes, sure")
        #expect(SegmentTextAssembler.join(["He said \"ok\"", "and left"]) == "He said \"ok\" and left")
        #expect(SegmentTextAssembler.join(["(see above)", "Next"]) == "(see above) Next")
        #expect(SegmentTextAssembler.join(["Done.", "然后"]) == "Done.然后")
        #expect(SegmentTextAssembler.join(["好的，", "OK"]) == "好的，OK")
        #expect(SegmentTextAssembler.join(["Wait!", "Why?", "Because."]) == "Wait! Why? Because.")
    }

    @Test("幻觉判定：≥ 10 个词且同一个词占比 > 75%")
    func hallucination() {
        #expect(SegmentTextAssembler.looksLikeHallucination(Array(repeating: "thank you", count: 6).joined(separator: " ")) == false)
        #expect(SegmentTextAssembler.looksLikeHallucination(Array(repeating: "you", count: 12).joined(separator: " ")))
        #expect(SegmentTextAssembler.looksLikeHallucination("今天天气很好") == false)
        #expect(SegmentTextAssembler.looksLikeHallucination("a b c d e f g h i j") == false)
    }
}

/// 记录并发度的计数器（假 ASR 用）。
private actor ConcurrencyProbe {
    private(set) var current = 0
    private(set) var peak = 0
    private(set) var calls: [Int: Int] = [:]

    func enter(_ key: Int) {
        current += 1
        peak = max(peak, current)
        calls[key, default: 0] += 1
    }

    func leave() { current -= 1 }

    func callCount(_ key: Int) -> Int { calls[key] ?? 0 }
}

private struct FakeASRError: LocalizedError {
    var errorDescription: String? { "假 ASR 失败" }
}

@MainActor
@Suite("SegmentTranscriptionQueue — 并发上限 / 重试 / 等待在途 / 取消")
struct SegmentTranscriptionQueueTests {

    /// 段序号编码进 WAV 的第一个字节，假 ASR 据此决定延迟与结果。
    private func wav(_ index: Int) -> Data { Data([UInt8(index)]) }

    @Test("乱序完成仍按序拼接；并发不超过 2；显示文本只追加")
    func orderedWithBoundedConcurrency() async {
        let probe = ConcurrencyProbe()
        var displays: [String] = []
        let queue = SegmentTranscriptionQueue(
            generation: 1,
            transcribe: { data in
                let i = Int(data[0])
                await probe.enter(i)
                // 前面的段更慢：完成顺序与提交顺序相反
                try await Task.sleep(nanoseconds: UInt64(5 - i) * 20_000_000)
                await probe.leave()
                return "段\(i)"
            },
            onUpdate: { displays.append($0.displayText) }
        )
        for i in 0..<5 { queue.submit(index: i, wav: wav(i)) }
        let result = await queue.waitUntilIdle()

        #expect(result.fullText == "段0段1段2段3段4")
        #expect(result.failedCount == 0)
        #expect(await probe.peak == 2)
        #expect(queue.peakConcurrency == 2)
        // 每次刷新的显示文本都是下一次的前缀（只在末尾追加，不中途插入）
        for (prev, next) in zip(displays, displays.dropFirst()) {
            #expect(next.hasPrefix(prev))
        }
        #expect(displays.last == "段0段1段2段3段4")
    }

    @Test("失败重试 2 次：前两次失败第三次成功；一直失败则记为失败段")
    func retries() async {
        let probe = ConcurrencyProbe()
        let queue = SegmentTranscriptionQueue(
            generation: 1,
            retryDelayNanos: { _ in 0 },
            transcribe: { data in
                let i = Int(data[0])
                await probe.enter(i)
                await probe.leave()
                let n = await probe.callCount(i)
                if i == 0 && n < 3 { throw FakeASRError() }
                if i == 1 { throw FakeASRError() }
                return "段\(i)"
            }
        )
        for i in 0..<3 { queue.submit(index: i, wav: wav(i)) }
        let result = await queue.waitUntilIdle()

        #expect(await probe.callCount(0) == 3)
        #expect(await probe.callCount(1) == 3)
        #expect(await probe.callCount(2) == 1)
        #expect(result.fullText == "段0段2")
        #expect(result.failedCount == 1)
        #expect(queue.lastError is FakeASRError)
    }

    @Test("取消：等待方立即返回，迟到结果作废、不再刷新界面")
    func cancelDropsLateResults() async throws {
        var updates = 0
        let queue = SegmentTranscriptionQueue(
            generation: 1,
            transcribe: { _ in
                // 不响应取消，模拟已发出的网络请求照常返回
                let start = Date()
                while Date().timeIntervalSince(start) < 0.15 { await Task.yield() }
                return "迟到"
            },
            onUpdate: { _ in updates += 1 }
        )
        queue.submit(index: 0, wav: wav(0))
        queue.submit(index: 1, wav: wav(1))
        queue.cancel()
        let result = await queue.waitUntilIdle()
        #expect(result.resolvedCount == 0)

        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(queue.assembler.resolvedCount == 0)
        #expect(updates == 0)

        // 取消后的提交被忽略
        queue.submit(index: 2, wav: wav(2))
        #expect(queue.assembler.submittedCount == 2)
        #expect(queue.isIdle)
    }

    @Test("无提交时 waitUntilIdle 立即返回")
    func idleImmediately() async {
        let queue = SegmentTranscriptionQueue(generation: 1, transcribe: { _ in "x" })
        let result = await queue.waitUntilIdle()
        #expect(result.submittedCount == 0)
    }

    @Test("重复提交同一段号被忽略，只转写一次")
    func duplicateSubmitIgnored() async {
        let probe = ConcurrencyProbe()
        let queue = SegmentTranscriptionQueue(
            generation: 1,
            transcribe: { data in
                await probe.enter(Int(data[0]))
                await probe.leave()
                return "段"
            }
        )
        queue.submit(index: 0, wav: wav(0))
        queue.submit(index: 0, wav: wav(0))
        let result = await queue.waitUntilIdle()
        #expect(await probe.callCount(0) == 1)
        #expect(result.submittedCount == 1)
        #expect(result.fullText == "段")
    }

    @Test("ASR 退化输出（重复词）按空结果处理，不进入全文")
    func hallucinatedSegmentIsEmpty() async {
        let queue = SegmentTranscriptionQueue(
            generation: 1,
            transcribe: { data in
                Int(data[0]) == 1 ? Array(repeating: "you", count: 15).joined(separator: " ") : "段\(data[0])"
            }
        )
        for i in 0..<3 { queue.submit(index: i, wav: wav(i)) }
        let result = await queue.waitUntilIdle()
        #expect(result.fullText == "段0段2")
        #expect(result.failedCount == 0)
    }
}

/// 假 VAD 模型：窗内平均幅度 > 0.05 视为语音。
private final class EnergyFakeModel: VADProbabilityModel {
    let windowSize = 512
    private(set) var calls = 0
    var failAfter: Int?

    func probability(for window: [Float]) throws -> Float {
        calls += 1
        if let failAfter, calls > failAfter { throw FakeASRError() }
        let mean = window.reduce(0) { $0 + abs($1) } / Float(window.count)
        return mean > 0.05 ? 0.95 : 0.02
    }

    func reset() {}
}

/// 假 VAD 模型：窗内平均幅度 > 0.15 → 0.95（清晰语音）；0.02–0.15 → 0.4（轻声，Silero 常给 0.35–0.5，没到 0.5 门槛）；
/// 否则 0.02。用来模拟 VAD 漏检的轻声 / 远场语音。
private final class SoftSpeechFakeModel: VADProbabilityModel {
    let windowSize = 512

    func probability(for window: [Float]) throws -> Float {
        let mean = window.reduce(0) { $0 + abs($1) } / Float(window.count)
        if mean > 0.15 { return 0.95 }
        if mean > 0.02 { return 0.4 }
        return 0.02
    }

    func reset() {}
}

/// 假 VAD 模型：响亮但概率很低（键盘声、关门声这类非语音噪声）。
private final class LoudNoiseFakeModel: VADProbabilityModel {
    let windowSize = 512

    func probability(for window: [Float]) throws -> Float {
        let mean = window.reduce(0) { $0 + abs($1) } / Float(window.count)
        return mean > 0.15 ? 0.95 : 0.02
    }

    func reset() {}
}

/// 假 VAD 模型：每窗耗时 20 ms（> 32 ms 窗长的 0.5 倍），模拟跟不上实时的设备。
private final class SlowFakeModel: VADProbabilityModel {
    let windowSize = 512

    func probability(for window: [Float]) throws -> Float {
        Thread.sleep(forTimeInterval: 0.02)
        return 0.95
    }

    func reset() {}
}

@MainActor
@Suite("SegmentedDictationController — 端到端（假模型 + 假 ASR）")
struct SegmentedDictationControllerTests {

    private static let rate = 16_000

    private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * Double(Self.rate))) }

    private func tone(_ seconds: Double, amplitude: Double = 0.3) -> [Float] {
        (0..<Int(seconds * Double(Self.rate))).map { Float(amplitude * sin(2 * Double.pi * 220 * Double($0) / Double(Self.rate))) }
    }

    private func expectWhole(
        _ outcome: SegmentedDictationController.Outcome,
        _ reason: SegmentedDictationController.WholeRecordingReason,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> SegmentedDictationController.PartialTranscript? {
        guard case .needsWholeRecording(let got, let partial) = outcome else {
            Issue.record("expected .needsWholeRecording(\(reason)), got \(outcome)", sourceLocation: sourceLocation)
            return nil
        }
        if case .missedSpeech = reason, case .missedSpeech = got {
            return partial
        }
        #expect(got == reason, sourceLocation: sourceLocation)
        return partial
    }

    /// 按 tap 的节奏（每次 1600 样本）喂给旁路。
    private func feed(_ controller: SegmentedDictationController, _ samples: [Float], rate: Double = 16_000) {
        var k = 0
        while k < samples.count {
            let n = min(1600, samples.count - k)
            controller.frameSink(Array(samples[k..<(k + n)]), rate)
            k += n
        }
    }

    @Test("两段语音 → 两段逐段转写，全文按序；录音中实时刷新")
    func twoSegments() async {
        var updates: [String] = []
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { data in "[\((data.count - 44) / 2)]" },
            onTextUpdate: { updates.append($0) }
        )
        feed(controller, silence(1) + tone(1.5) + silence(1.2) + tone(1) + silence(0.3))
        let outcome = await controller.finish()

        guard case .transcribed(let text, let total) = outcome else {
            Issue.record("expected .transcribed, got \(outcome)")
            return
        }
        #expect(total == 2)
        #expect(text.hasPrefix("["))
        #expect(text.components(separatedBy: "][").count == 2)
        #expect(updates.last == text)
    }

    @Test("48 kHz 输入经有状态重采样后同样切出两段")
    func resampledInput() async {
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { _ in "段" },
            onTextUpdate: { _ in }
        )
        let up: ([Float]) -> [Float] = { s in s.flatMap { [$0, $0, $0] } }
        feed(controller, up(silence(1) + tone(1.5) + silence(1.2) + tone(1) + silence(0.3)), rate: 48_000)
        let outcome = await controller.finish()
        guard case .transcribed(let text, let total) = outcome else {
            Issue.record("expected .transcribed, got \(outcome)")
            return
        }
        #expect(total == 2)
        #expect(text == "段段")
    }

    @Test("模型加载失败 → 整段转写（vadUnavailable）")
    func modelLoadFailureFallsBack() async {
        let controller = SegmentedDictationController(
            makeModel: { throw FakeASRError() },
            transcribe: { _ in "x" },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1) + silence(1))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .vadUnavailable)
        #expect(partial == nil)
    }

    @Test("推理中途失败 → 整段转写（放弃逐段结果）")
    func inferenceFailureFallsBack() async {
        let controller = SegmentedDictationController(
            makeModel: { let m = EnergyFakeModel(); m.failAfter = 100; return m },
            transcribe: { _ in "x" },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1) + silence(1) + tone(2))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .vadUnavailable)
        #expect(partial == nil)
    }

    @Test("VAD 推理跟不上实时 → 整段转写（不让停止时长时间等待积压）")
    func tooSlowFallsBack() async {
        let controller = SegmentedDictationController(
            makeModel: { SlowFakeModel() },
            transcribe: { _ in "x" },
            onTextUpdate: { _ in }
        )
        feed(controller, tone(4))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .vadUnavailable)
        #expect(partial == nil)
    }

    @Test("没切出任何段 → 整段转写（noSegments）")
    func noSpeechFallsBack() async {
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { _ in "x" },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(2))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .noSegments)
        #expect(partial == nil)
    }

    @Test("全部段失败 → 整段转写（segmentsFailed），逐段退路为空")
    func allSegmentsFailed() async {
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { _ in throw FakeASRError() },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1) + silence(1))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .segmentsFailed)
        #expect(partial == SegmentedDictationController.PartialTranscript(text: "", failedSegments: 1, totalSegments: 1))
    }

    @Test("部分段最终失败 → 整段转写，逐段结果留作退路")
    func someSegmentsFailed() async {
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { data in
                // 第二段（1 s 语音，比第一段短）失败
                if data.count < 75_000 { throw FakeASRError() }
                return "甲"
            },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1.5) + silence(1.2) + tone(0.6) + silence(1))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .segmentsFailed)
        #expect(partial == SegmentedDictationController.PartialTranscript(text: "甲", failedSegments: 1, totalSegments: 2))
    }

    @Test("停止前停顿后补的短词（< minSpeech）作为尾段送出，不丢")
    func shortTailWordKept() async {
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { data in "[\((data.count - 44) / 2)]" },
            onTextUpdate: { _ in }
        )
        // 一句话 → 1.2 s 停顿（上一段已结束）→ 0.19 s 短词 → 立即停止
        feed(controller, silence(0.5) + tone(1.5) + silence(1.2) + tone(0.19))
        let outcome = await controller.finish()
        guard case .transcribed(let text, let total) = outcome else {
            Issue.record("expected .transcribed, got \(outcome)")
            return
        }
        #expect(total == 2)
        #expect(text.components(separatedBy: "][").count == 2)
    }

    @Test("段间被丢弃的轻声语音（VAD 漏检）→ 整段转写（missedSpeech）")
    func missedSoftSpeechFallsBackToWhole() async {
        let controller = SegmentedDictationController(
            makeModel: { SoftSpeechFakeModel() },
            transcribe: { _ in "段" },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1.5) + silence(1.2))
        feed(controller, tone(1.5, amplitude: 0.06))   // 轻声：概率 0.4，没到门槛，被当成段间静音丢弃
        feed(controller, silence(1.0) + tone(1) + silence(1))
        let outcome = await controller.finish()
        guard case .needsWholeRecording(.missedSpeech(let seconds), let partial) = outcome else {
            Issue.record("expected .missedSpeech, got \(outcome)")
            return
        }
        #expect(seconds >= 0.9)
        #expect(partial?.text == "段段")
    }

    @Test("响亮但概率很低的噪声（键盘声）不算漏检，逐段结果直接交付")
    func loudNoiseIsNotMissedSpeech() async {
        let controller = SegmentedDictationController(
            makeModel: { LoudNoiseFakeModel() },
            transcribe: { _ in "段" },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1.5) + silence(1.2))
        feed(controller, tone(1.5, amplitude: 0.1))    // 能量高但概率 0.02
        feed(controller, silence(1.0) + tone(1) + silence(1))
        let outcome = await controller.finish()
        guard case .transcribed(let text, let total) = outcome else {
            Issue.record("expected .transcribed, got \(outcome)")
            return
        }
        #expect(total == 2)
        #expect(text == "段段")
    }

    @Test("所有段转写为空 → 整段转写（emptyText）")
    func allEmptyFallsBackToWhole() async {
        let controller = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { _ in "  " },
            onTextUpdate: { _ in }
        )
        feed(controller, silence(0.5) + tone(1) + silence(1))
        let outcome = await controller.finish()
        let partial = expectWhole(outcome, .emptyText)
        #expect(partial?.text == "")
    }

    @Test("模型加载卡住：入队数据积压超过上限 → finish 立即返回整段转写，不等加载完成")
    func stalledModelLoadReturnsQuickly() async throws {
        let controller = SegmentedDictationController(
            maxStallSeconds: 0.2,
            makeModel: { Thread.sleep(forTimeInterval: 2); return EnergyFakeModel() },
            transcribe: { _ in "x" },
            onTextUpdate: { _ in }
        )
        feed(controller, tone(0.3))
        try await Task.sleep(nanoseconds: 300_000_000)
        feed(controller, tone(0.3))   // 入队时判定卡住
        let start = Date()
        let outcome = await controller.finish()
        #expect(Date().timeIntervalSince(start) < 1.0)
        _ = expectWhole(outcome, .vadUnavailable)
    }

    @Test("停止后队列卡住：看门狗在上限后让 finish 返回，不等积压")
    func stalledAfterStopReturnsQuickly() async {
        let controller = SegmentedDictationController(
            maxStallSeconds: 0.2,
            makeModel: { Thread.sleep(forTimeInterval: 2); return EnergyFakeModel() },
            transcribe: { _ in "x" },
            onTextUpdate: { _ in }
        )
        feed(controller, tone(0.3))
        let start = Date()
        let outcome = await controller.finish()
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 1.0)
        _ = expectWhole(outcome, .vadUnavailable)
    }

    @Test("新会话的 generation 递增；取消后迟到结果不刷新界面")
    func cancelledSessionIgnoresLateResults() async throws {
        var updates = 0
        let old = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { _ in
                let start = Date()
                while Date().timeIntervalSince(start) < 0.2 { await Task.yield() }
                return "旧"
            },
            onTextUpdate: { _ in updates += 1 }
        )
        feed(old, silence(0.5) + tone(1) + silence(1))
        // 等 VAD 队列把段交给转写队列，再作废旧会话
        try await Task.sleep(nanoseconds: 100_000_000)
        old.cancel()
        let fresh = SegmentedDictationController(
            makeModel: { EnergyFakeModel() },
            transcribe: { _ in "新" },
            onTextUpdate: { _ in }
        )
        #expect(fresh.generation > old.generation)
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(updates == 0)
        fresh.cancel()
    }
}

@Suite("SegmentedDictationController.resolve / decide — 整段补转写与退路")
struct SegmentedDictationResolveTests {

    private typealias Controller = SegmentedDictationController

    private func assembler(_ outcomes: [SegmentTextAssembler.Outcome]) -> SegmentTextAssembler {
        var a = SegmentTextAssembler(generation: 1)
        for (i, o) in outcomes.enumerated() {
            a.markSubmitted(i)
            a.record(index: i, outcome: o, generation: 1)
        }
        return a
    }

    @Test("decide：完整成功 → transcribed；有失败 / 漏检 / 全空 / 无段 → 整段转写")
    func decide() {
        guard case .transcribed(let text, let total) = Controller.decide(
            assembler: assembler([.text("甲"), .text("乙")]), missedSpeechSeconds: 0.39
        ) else {
            Issue.record("expected .transcribed")
            return
        }
        #expect(text == "甲乙")
        #expect(total == 2)

        if case .needsWholeRecording(let reason, let partial) = Controller.decide(
            assembler: assembler([.text("甲"), .failed("x"), .text("丙")]), missedSpeechSeconds: 0
        ) {
            #expect(reason == .segmentsFailed)
            #expect(partial == Controller.PartialTranscript(text: "甲丙", failedSegments: 1, totalSegments: 3))
        } else {
            Issue.record("expected segmentsFailed")
        }

        if case .needsWholeRecording(let reason, _) = Controller.decide(
            assembler: assembler([.text("甲")]), missedSpeechSeconds: 0.4
        ) {
            #expect(reason == .missedSpeech(seconds: 0.4))
        } else {
            Issue.record("expected missedSpeech")
        }

        if case .needsWholeRecording(let reason, _) = Controller.decide(
            assembler: assembler([.text(""), .text(" ")]), missedSpeechSeconds: 0
        ) {
            #expect(reason == .emptyText)
        } else {
            Issue.record("expected emptyText")
        }

        if case .needsWholeRecording(let reason, let partial) = Controller.decide(
            assembler: SegmentTextAssembler(generation: 1), missedSpeechSeconds: 0
        ) {
            #expect(reason == .noSegments)
            #expect(partial == nil)
        } else {
            Issue.record("expected noSegments")
        }
    }

    @Test("resolve：逐段完整时不调用整段转写")
    func transcribedSkipsWhole() async throws {
        var calls = 0
        let result = try await Controller.resolve(.transcribed(text: "甲乙", totalSegments: 2)) {
            calls += 1
            return "整段"
        }
        #expect(result == Controller.FinalTranscript(text: "甲乙", note: nil))
        #expect(calls == 0)
    }

    @Test("resolve：有段失败时整段转写成功 → 用整段结果，无提示")
    func wholeReplacesPartial() async throws {
        let partial = Controller.PartialTranscript(text: "甲丙", failedSegments: 1, totalSegments: 3)
        let result = try await Controller.resolve(.needsWholeRecording(.segmentsFailed, partial: partial)) { "甲乙丙" }
        #expect(result == Controller.FinalTranscript(text: "甲乙丙", note: nil))
    }

    @Test("resolve：整段也失败 → 退回带缺口的逐段结果并提示")
    func wholeFailsKeepsPartial() async throws {
        let partial = Controller.PartialTranscript(text: "甲丙", failedSegments: 1, totalSegments: 3)
        let result = try await Controller.resolve(.needsWholeRecording(.segmentsFailed, partial: partial)) {
            throw FakeASRError()
        }
        #expect(result == Controller.FinalTranscript(text: "甲丙", note: "有 1 句没转出来（共 3 句）"))

        let missed = Controller.PartialTranscript(text: "甲", failedSegments: 0, totalSegments: 1)
        let result2 = try await Controller.resolve(.needsWholeRecording(.missedSpeech(seconds: 1), partial: missed)) {
            throw FakeASRError()
        }
        #expect(result2 == Controller.FinalTranscript(text: "甲", note: "可能有部分内容没转出来"))
    }

    @Test("resolve：整段失败且没有可用的逐段文字 → 抛出整段转写的错误")
    func wholeFailsWithoutPartialThrows() async {
        await #expect(throws: FakeASRError.self) {
            _ = try await Controller.resolve(.needsWholeRecording(.vadUnavailable, partial: nil)) { throw FakeASRError() }
        }
        let empty = Controller.PartialTranscript(text: "", failedSegments: 1, totalSegments: 1)
        await #expect(throws: FakeASRError.self) {
            _ = try await Controller.resolve(.needsWholeRecording(.segmentsFailed, partial: empty)) { throw FakeASRError() }
        }
    }
}

@Suite("SharedDefaults — 逐段转写开关")
struct SegmentedDictationSettingTests {
    @Test("segmentedDictationEnabled 未设置时默认开启，可关闭")
    func defaultOn() {
        let defaults = UserDefaults(suiteName: SharedDefaults.appGroupID)
        let key = "segmentedDictationEnabled"
        let saved = defaults?.object(forKey: key)
        defer {
            if let saved { defaults?.set(saved, forKey: key) } else { defaults?.removeObject(forKey: key) }
        }
        defaults?.removeObject(forKey: key)
        #expect(SharedDefaults.shared.segmentedDictationEnabled)
        SharedDefaults.shared.segmentedDictationEnabled = false
        #expect(SharedDefaults.shared.segmentedDictationEnabled == false)
        SharedDefaults.shared.segmentedDictationEnabled = true
        #expect(SharedDefaults.shared.segmentedDictationEnabled)
    }
}
