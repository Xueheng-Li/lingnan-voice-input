import CoreML
import Foundation

/// 逐窗输出语音概率的模型接口。`VADSegmentationPipeline` 只依赖它，单测可注入假模型。
/// 实现方不要求线程安全：由调用方在单一串行队列上持有和调用。
protocol VADProbabilityModel: AnyObject {
    /// 每次推理消耗的 16 kHz 样本数（Silero 16 kHz 为 512，即 32 ms）。
    var windowSize: Int { get }
    /// 输入 `windowSize` 个 [-1, 1] 的 Float 样本，返回该窗的语音概率 [0, 1]。跨调用保持流式状态。
    func probability(for window: [Float]) throws -> Float
    /// 清空流式状态（LSTM state + context），开始新的独立音频流时调用。
    func reset()
}

/// Silero VAD v6（silero-vad 6.2.3，MIT License）的 CoreML 推理封装，16 kHz。
///
/// 模型 `SileroVAD16k.mlmodelc` 打包在 App bundle 内，运行时不下载。转换脚本与数值对比见
/// `SharedVAD/Tools/convert_silero_coreml.py`：与 livekit-plugins-silero 1.8.3 / silero-vad 6.2.3
/// 的 `silero_vad.onnx` 逐窗概率最大绝对误差约 4e-6。
///
/// 单步接口：`audio_input` (1, 576) = 上一窗末尾 64 样本 context + 本窗 512 样本；
/// `hidden_state` / `cell_state` (1, 128) 为 LSTM 状态，由本类在调用之间保存。
///
/// 非线程安全：一个实例只能被一个串行队列使用。`MLModel` 本身经 `SileroVADModelLoader` 缓存共享，
/// 流式状态（context + LSTM state）在每个实例内独立。同步 `prediction(from:)` 对同一个 `MLModel` 的并发调用
/// 没有文档保证，所以所有实例的推理经 `predictionLock` 串行（单窗约 0.2 ms，两个会话短暂重叠时不构成瓶颈）。
final class SileroVADModel: VADProbabilityModel {
    static let sampleRate: Double = 16_000
    static let windowSamples = 512
    static let contextSamples = 64
    static let stateSize = 128
    static let resourceName = "SileroVAD16k"

    enum ModelError: LocalizedError {
        case resourceMissing
        case badWindowSize(Int)
        case missingOutput(String)

        var errorDescription: String? {
            switch self {
            case .resourceMissing: return "VAD 模型资源缺失（SileroVAD16k.mlmodelc）"
            case .badWindowSize(let n): return "VAD 输入窗长度错误：\(n)，应为 \(SileroVADModel.windowSamples)"
            case .missingOutput(let name): return "VAD 模型输出缺少 \(name)"
            }
        }
    }

    let windowSize = SileroVADModel.windowSamples

    /// 共享 `MLModel` 的推理锁：旧会话取消时其队列上可能仍有一次推理在跑，新会话同时开始推理。
    private static let predictionLock = NSLock()

    private let model: MLModel
    private let audioInput: MLMultiArray
    private var hiddenState: MLMultiArray
    private var cellState: MLMultiArray
    private var context = [Float](repeating: 0, count: SileroVADModel.contextSamples)

    /// 用缓存的已加载模型创建一个独立流式状态的实例。模型加载失败时抛错，调用方据此回退。
    convenience init(bundle: Bundle = .main) throws {
        try self.init(model: SileroVADModelLoader.shared.model(in: bundle))
    }

    init(model: MLModel) throws {
        self.model = model
        audioInput = try MLMultiArray(shape: [1, NSNumber(value: Self.contextSamples + Self.windowSamples)], dataType: .float32)
        hiddenState = try MLMultiArray(shape: [1, NSNumber(value: Self.stateSize)], dataType: .float32)
        cellState = try MLMultiArray(shape: [1, NSNumber(value: Self.stateSize)], dataType: .float32)
        reset()
    }

    func reset() {
        context = [Float](repeating: 0, count: Self.contextSamples)
        Self.fill(hiddenState, with: 0)
        Self.fill(cellState, with: 0)
    }

    func probability(for window: [Float]) throws -> Float {
        guard window.count == Self.windowSamples else { throw ModelError.badWindowSize(window.count) }

        let input = audioInput.dataPointer.bindMemory(to: Float.self, capacity: Self.contextSamples + Self.windowSamples)
        for i in 0..<Self.contextSamples { input[i] = context[i] }
        for i in 0..<Self.windowSamples { input[Self.contextSamples + i] = window[i] }

        let features = try MLDictionaryFeatureProvider(dictionary: [
            "audio_input": MLFeatureValue(multiArray: audioInput),
            "hidden_state": MLFeatureValue(multiArray: hiddenState),
            "cell_state": MLFeatureValue(multiArray: cellState),
        ])
        Self.predictionLock.lock()
        let predicted = Result { try model.prediction(from: features) }
        Self.predictionLock.unlock()
        let output = try predicted.get()

        guard let prob = output.featureValue(for: "vad_output")?.multiArrayValue else {
            throw ModelError.missingOutput("vad_output")
        }
        guard let newHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue else {
            throw ModelError.missingOutput("new_hidden_state")
        }
        guard let newCell = output.featureValue(for: "new_cell_state")?.multiArrayValue else {
            throw ModelError.missingOutput("new_cell_state")
        }

        // 只有整步成功才推进状态：context 取本窗末尾 64 样本，LSTM state 用模型新输出
        Self.copy(newHidden, into: hiddenState)
        Self.copy(newCell, into: cellState)
        context = Array(window[(Self.windowSamples - Self.contextSamples)...])
        return prob[0].floatValue
    }

    // MARK: - MLMultiArray helpers

    private static func fill(_ array: MLMultiArray, with value: Float) {
        let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        for i in 0..<array.count { ptr[i] = value }
    }

    /// 输出数组的 dataType / strides 不保证与输入一致，按元素下标拷贝最稳妥（128 个元素，开销可忽略）。
    private static func copy(_ source: MLMultiArray, into destination: MLMultiArray) {
        let dst = destination.dataPointer.bindMemory(to: Float.self, capacity: destination.count)
        let n = min(source.count, destination.count)
        if source.dataType == .float32 {
            let src = source.dataPointer.bindMemory(to: Float.self, capacity: source.count)
            for i in 0..<n { dst[i] = src[i] }
        } else {
            for i in 0..<n { dst[i] = source[i].floatValue }
        }
    }
}

/// 进程内缓存已加载的 `MLModel`（加载 + 编译后约几十毫秒，录音开始时不重复付出）。线程安全。
final class SileroVADModelLoader {
    static let shared = SileroVADModelLoader()

    /// 真机与 macOS 不用 GPU：iOS 锁屏 / 切到后台后不能提交 GPU 任务，菜单栏常驻的 macOS 每 32 ms 调度一次 GPU
    /// 也不划算。模型以 FLOAT32 精度转换，ANE 只跑 fp16、不会被选用，所以 `.cpuAndNeuralEngine` 实际走 CPU
    /// （macOS 实测单窗约 0.2–0.3 ms）。模拟器的 CPU 路径走慢速实现（10–50 ms/窗，跟不上实时），
    /// 只在模拟器上用 `.all`（约 0.2 ms/窗，与 onnx 逐窗误差 < 1e-6）。
    static var computeUnits: MLComputeUnits {
        #if targetEnvironment(simulator)
        return .all
        #else
        return .cpuAndNeuralEngine
        #endif
    }

    private let lock = NSLock()
    private var cached: MLModel?

    func model(in bundle: Bundle = .main) throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        guard let url = bundle.url(forResource: SileroVADModel.resourceName, withExtension: "mlmodelc") else {
            throw SileroVADModel.ModelError.resourceMissing
        }
        let config = MLModelConfiguration()
        config.computeUnits = Self.computeUnits
        let model = try MLModel(contentsOf: url, configuration: config)
        cached = model
        return model
    }
}
