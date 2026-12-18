import Testing
import Foundation
import CoreML
@testable import Voice2TextiOS

private final class FixtureBundleToken {}

/// Silero CoreML 模型冒烟：从 App bundle 加载打包的 `SileroVAD16k.mlmodelc`，
/// 静音概率低、语音概率高，并与 livekit / silero-vad 6.2.3 onnx 的逐窗参考概率对齐。
@Suite("SileroVADModel — 打包模型冒烟 + onnx 对齐")
struct SileroVADModelTests {

    private func fixtureURL(_ name: String, _ ext: String) throws -> URL {
        try #require(Bundle(for: FixtureBundleToken.self).url(forResource: name, withExtension: ext))
    }

    private func readWAV16k(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        let pcm = data.subdata(in: 44..<data.count)
        return pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Float($0) / 32767 }
    }

    private func probabilities(_ model: SileroVADModel, _ audio: [Float]) throws -> [Float] {
        try (0..<(audio.count / 512)).map { i in
            try model.probability(for: Array(audio[(i * 512)..<((i + 1) * 512)]))
        }
    }

    @Test("模型随 App 打包且可加载（不下载）")
    func bundled() throws {
        #expect(Bundle.main.url(forResource: SileroVADModel.resourceName, withExtension: "mlmodelc") != nil)
        _ = try SileroVADModel()
    }

    @Test("静音概率低")
    func silenceIsLow() throws {
        let model = try SileroVADModel()
        let probs = try probabilities(model, [Float](repeating: 0, count: 16_000))
        #expect(probs.count == 31)
        #expect((probs.max() ?? 1) < 0.1)
    }

    @Test("中文语音概率高，且与 onnx 参考逐窗一致（|Δ| < 1e-3）")
    func speechMatchesOnnxReference() throws {
        let audio = try readWAV16k(fixtureURL("vad_zh_speech_16k", "wav"))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL("vad_zh_speech_16k.onnx_probs", "json"))) as? [String: Any]
        let reference = try #require(json?["probabilities"] as? [Double])

        let model = try SileroVADModel()
        let probs = try probabilities(model, audio)
        #expect(probs.count == reference.count)
        let mean = probs.reduce(0, +) / Float(probs.count)
        #expect(mean > 0.8)
        let maxDiff = zip(probs, reference).map { abs(Double($0) - $1) }.max() ?? 1
        #expect(maxDiff < 1e-3)

        // reset 后重跑结果一致（流式状态被完全清空）
        model.reset()
        let again = try probabilities(model, audio)
        #expect(again == probs)
    }

    @Test("真实模型 + 48 kHz 输入：静音-语音-静音切出一段，窗数与 16 kHz 时长一致")
    func pipelineWithRealModel() throws {
        let speech = try readWAV16k(fixtureURL("vad_zh_speech_16k", "wav"))
        let silence = [Float](repeating: 0, count: 16_000)
        let audio16k = silence + speech + silence + silence
        // 线性插值上采样到 48 kHz，模拟真机麦克风采样率
        var audio48k: [Float] = []
        audio48k.reserveCapacity(audio16k.count * 3)
        for i in 0..<audio16k.count {
            let a = audio16k[i], b = i + 1 < audio16k.count ? audio16k[i + 1] : a
            audio48k += [a, a + (b - a) / 3, a + 2 * (b - a) / 3]
        }

        let pipeline = VADSegmentationPipeline(model: try SileroVADModel())
        var events: [VADSegmenterEvent] = []
        var k = 0
        while k < audio48k.count {
            let n = min(4800, audio48k.count - k)
            events += try pipeline.push(samples: Array(audio48k[k..<(k + n)]), sampleRate: 48_000)
            k += n
        }
        events += try pipeline.finish()

        let segments = events.compactMap { if case .speechEnded(let s) = $0 { return s } else { return nil } }
        #expect(segments.count == 1)
        #expect(abs(pipeline.windowsProcessed - audio16k.count / 512) <= 1)
        if let s = segments.first {
            // 段覆盖整句（TTS 约 7.5 s），且开头带 prefix padding
            #expect(s.duration > 6)
            #expect(s.startSample < 16_000)
            #expect(s.wavData.count == 44 + s.samples.count * 2)
        }
    }

    @Test("两个实例在不同线程同时推理（共享 MLModel 经推理锁串行）：结果与单线程逐个推理一致")
    func concurrentInstancesMatchSerial() throws {
        let audio = try readWAV16k(fixtureURL("vad_zh_speech_16k", "wav"))
        let serial = try probabilities(try SileroVADModel(), audio)

        let models = [try SileroVADModel(), try SileroVADModel()]
        let lock = NSLock()
        var results: [[Float]] = [[], []]
        DispatchQueue.concurrentPerform(iterations: models.count) { i in
            let r = (try? probabilities(models[i], audio)) ?? []
            lock.lock()
            results[i] = r
            lock.unlock()
        }
        #expect(results[0] == serial)
        #expect(results[1] == serial)
    }

    @Test("计算单元：模拟器用 .all；真机与 macOS 不用 GPU（.cpuAndNeuralEngine）")
    func computeUnits() {
        #if targetEnvironment(simulator)
        #expect(SileroVADModelLoader.computeUnits == .all)
        #else
        #expect(SileroVADModelLoader.computeUnits == .cpuAndNeuralEngine)
        #endif
    }
}
