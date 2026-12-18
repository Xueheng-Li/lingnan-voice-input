import Foundation

// MARK: - 语音输入逐段转写
//
// 录音中：AudioRecorder tap → (拷贝入队) → VAD 串行队列（重采样 16 kHz + Silero + VADSegmenter）
//        → 段尾立即编码 WAV → MainActor 上的 SegmentTranscriptionQueue（并发 ≤ 2、失败重试 2 次）
//        → SegmentTextAssembler 按段序拼接（乱序完成也按序显示）→ 实时刷新首页结果文本。
// 停止：flush 尾段（含停止前未达 minSpeech 的短词）→ 等全部在途段 → 全文交回 ContentView，
//       后续润色 / IPC / 历史沿用原流程。录音中的逐段文字是实时预览。
// 会话 generation：新会话开始或取消后，旧会话迟到的结果一律作废。
// 宁可慢一点也不丢字：VAD 不可用、没切出段、有段最终失败、段间丢弃的音频里有可观的疑似语音（VAD 漏检）、
// 逐段结果全空 → `.needsWholeRecording`，用整段 WAV 再转写一次作为最终全文；整段也失败时才退回带缺口的
// 逐段结果并提示（`resolve`）。

/// 按段序拼接逐段转写结果。纯值类型，确定性、可单测。
struct SegmentTextAssembler: Equatable {
    enum Outcome: Equatable {
        case text(String)
        case failed(String)
    }

    let generation: Int
    private(set) var submitted: [Int] = []
    private(set) var outcomes: [Int: Outcome] = [:]

    init(generation: Int) {
        self.generation = generation
    }

    mutating func markSubmitted(_ index: Int) {
        guard !submitted.contains(index) else { return }
        submitted.append(index)
        submitted.sort()
    }

    /// 记录一段的结果。generation 不符（旧会话迟到）、未提交过或已有结果时忽略并返回 false。
    @discardableResult
    mutating func record(index: Int, outcome: Outcome, generation: Int) -> Bool {
        guard generation == self.generation, submitted.contains(index), outcomes[index] == nil else { return false }
        outcomes[index] = outcome
        return true
    }

    var submittedCount: Int { submitted.count }
    var resolvedCount: Int { outcomes.count }
    var pendingCount: Int { submitted.count - outcomes.count }
    var failedCount: Int { outcomes.values.filter { if case .failed = $0 { return true } else { return false } }.count }
    var succeededCount: Int { resolvedCount - failedCount }
    var isComplete: Bool { pendingCount == 0 }

    /// 录音中显示用：从第 0 段起连续已出结果的前缀（失败段跳过）。后面的段即使先完成也等前面的段出结果再显示，
    /// 保证文字只在末尾追加、不会中途插入。
    var displayText: String {
        var parts: [String] = []
        for index in submitted {
            guard let outcome = outcomes[index] else { break }
            if case .text(let t) = outcome { parts.append(t) }
        }
        return Self.join(parts)
    }

    /// 全文：所有成功段按段序拼接（失败段跳过）。
    var fullText: String {
        Self.join(submitted.compactMap { index in
            if case .text(let t)? = outcomes[index] { return t }
            return nil
        })
    }

    /// 拼接各段文本：去首尾空白、跳过空段；右侧以 ASCII 字母数字开头、左侧以 ASCII 字母数字或 ASCII 句读 /
    /// 右引号 / 右括号结尾时补一个空格（英文单词与句子不粘连），中文与中文标点直接相接。
    static func join(_ parts: [String]) -> String {
        var result = ""
        for raw in parts {
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { continue }
            if let last = result.unicodeScalars.last, let first = part.unicodeScalars.first,
               isASCIIAlnum(first), isASCIIAlnum(last) || asciiSpaceBefore.contains(last) {
                result += " "
            }
            result += part
        }
        return result
    }

    /// 这些 ASCII 符号结尾时，后接英文单词需要空格（句末标点、逗号、右引号、右括号）。
    private static let asciiSpaceBefore: Set<Unicode.Scalar> = [".", ",", "!", "?", ";", ":", "\"", "'", ")", "]"]

    private static func isASCIIAlnum(_ s: Unicode.Scalar) -> Bool {
        s.isASCII && (CharacterSet.alphanumerics.contains(s))
    }

    /// ASR 退化输出检测（与 macOS `AppState.looksLikeHallucination` 同规则）：≥ 10 个空白分隔的词，
    /// 且同一个词占比 > 75%。短的噪声段偶尔会被转成这种重复串，按空结果处理。
    static func looksLikeHallucination(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard words.count >= 10 else { return false }
        let freq = Dictionary(grouping: words, by: { $0 }).mapValues { $0.count }
        let maxCount = freq.values.max() ?? 0
        return Float(maxCount) / Float(words.count) > 0.75
    }
}

/// 逐段转写队列：并发上限、失败重试、按序拼接、等待在途段、取消后迟到结果作废。只在 MainActor 上使用。
@MainActor
final class SegmentTranscriptionQueue {
    typealias Transcribe = @Sendable (Data) async throws -> String

    let generation: Int
    private let maxConcurrent: Int
    private let maxAttempts: Int
    private let retryDelayNanos: @Sendable (Int) -> UInt64
    private let transcribe: Transcribe
    private let onUpdate: @MainActor (SegmentTextAssembler) -> Void

    private(set) var assembler: SegmentTextAssembler
    private var waiting: [(index: Int, wav: Data)] = []
    private var running: [Int: Task<Void, Never>] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var isCancelled = false
    private(set) var lastError: Error?
    /// 同时在途的最大请求数（测试观测用）。
    private(set) var peakConcurrency = 0

    init(
        generation: Int,
        maxConcurrent: Int = 2,
        maxAttempts: Int = 3,
        retryDelayNanos: @escaping @Sendable (Int) -> UInt64 = { attempt in UInt64(attempt) * 500_000_000 },
        transcribe: @escaping Transcribe,
        onUpdate: @escaping @MainActor (SegmentTextAssembler) -> Void = { _ in }
    ) {
        self.generation = generation
        self.maxConcurrent = max(1, maxConcurrent)
        self.maxAttempts = max(1, maxAttempts)
        self.retryDelayNanos = retryDelayNanos
        self.transcribe = transcribe
        self.onUpdate = onUpdate
        self.assembler = SegmentTextAssembler(generation: generation)
    }

    var isIdle: Bool { waiting.isEmpty && running.isEmpty }

    func submit(index: Int, wav: Data) {
        // 段号唯一；重复提交同一段号会让 `running` 键冲突、提前判空闲，直接忽略
        guard !isCancelled, !assembler.submitted.contains(index) else { return }
        assembler.markSubmitted(index)
        waiting.append((index, wav))
        pump()
    }

    /// 等到所有已提交的段都有结果（成功或最终失败）。取消后立即返回。
    func waitUntilIdle() async -> SegmentTextAssembler {
        if !isIdle && !isCancelled {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        return assembler
    }

    /// 取消在途请求；之后到达的结果全部丢弃，等待方立即返回。
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        waiting.removeAll()
        for task in running.values { task.cancel() }
        running.removeAll()
        resumeWaiters()
    }

    private func pump() {
        while !isCancelled, running.count < maxConcurrent, !waiting.isEmpty {
            let job = waiting.removeFirst()
            let generation = self.generation
            let transcribe = self.transcribe
            let attempts = self.maxAttempts
            let delay = self.retryDelayNanos
            running[job.index] = Task { [weak self] in
                let result = await Self.transcribeWithRetry(job.wav, attempts: attempts, delay: delay, transcribe: transcribe)
                self?.complete(index: job.index, result: result, generation: generation)
            }
            peakConcurrency = max(peakConcurrency, running.count)
        }
    }

    private func complete(index: Int, result: Result<String, Error>, generation: Int) {
        // 迟到作废：取消后或 generation 不符的结果不落地
        guard !isCancelled, generation == self.generation else { return }
        running[index] = nil
        let outcome: SegmentTextAssembler.Outcome
        switch result {
        case .success(let text):
            if SegmentTextAssembler.looksLikeHallucination(text) {
                print("[SegmentedDictation] Segment \(index) looks like an ASR hallucination, treated as empty")
                outcome = .text("")
            } else {
                outcome = .text(text)
            }
        case .failure(let error):
            lastError = error
            outcome = .failed(error.localizedDescription)
            print("[SegmentedDictation] Segment \(index) failed after retries: \(error.localizedDescription)")
        }
        if assembler.record(index: index, outcome: outcome, generation: generation) {
            onUpdate(assembler)
        }
        pump()
        if isIdle { resumeWaiters() }
    }

    private func resumeWaiters() {
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// 失败重试：最多 `attempts` 次，第 n 次失败后等待 `delay(n)` 再试；任务被取消则不再重试。
    nonisolated static func transcribeWithRetry(
        _ wav: Data,
        attempts: Int,
        delay: @Sendable (Int) -> UInt64,
        transcribe: Transcribe
    ) async -> Result<String, Error> {
        var lastError: Error = CancellationError()
        for attempt in 1...max(1, attempts) {
            if Task.isCancelled { return .failure(CancellationError()) }
            do {
                return .success(try await transcribe(wav))
            } catch {
                lastError = error
                if attempt < attempts {
                    try? await Task.sleep(nanoseconds: delay(attempt))
                }
            }
        }
        return .failure(lastError)
    }
}

/// VAD 串行队列：持有 `VADSegmentationPipeline`（模型 LSTM state、重采样器、切段状态都只在此队列上访问）。
/// `enqueue` 可在音频 tap 线程调用，只做 async 入队。
///
/// 实时性保护（任一触发即判失败，调用方回退整段转写）：
/// - 推理耗时 > 音频时长 × 0.5（处理满 3 s 音频后评估）；
/// - 队列卡住：有待处理的数据，但距上次完成处理（或模型加载完成）已超过 `maxStallSeconds`
///   （模型首次加载 / 首个 prediction 卡住、磁盘忙）。在 tap 线程入队时和 `finish` 时检查，
///   不依赖被卡住的队列本身；`finish` 遇到卡住立即返回，不等积压。
final class DictationVADStreamer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.ios.dictationVAD", qos: .userInitiated)
    private let makeModel: () throws -> VADProbabilityModel
    private let config: VADSegmenterConfig
    private let maxStallSeconds: Double
    private let onSegment: (VADSegment) -> Void
    private let onFailure: (Error) -> Void

    enum StreamerError: LocalizedError {
        case tooSlow(audioSeconds: Double, inferenceSeconds: Double)
        case stalled(seconds: Double)

        var errorDescription: String? {
            switch self {
            case .tooSlow(let audio, let inference):
                return String(format: "VAD 推理跟不上实时（%.1f s 音频耗时 %.1f s）", audio, inference)
            case .stalled(let seconds):
                return String(format: "VAD 队列 %.1f s 没有进展（模型加载或推理卡住）", seconds)
            }
        }
    }

    /// `finish` 的结果。
    struct FinishResult {
        /// 非 nil = VAD 出过错（调用方放弃逐段结果，回退整段转写）。
        var error: Error?
        /// 段外被丢弃的疑似语音时长（秒），见 `VADSegmenter.missedSpeechDuration`。
        var missedSpeechSeconds: Double = 0
    }

    /// 至少处理这么多秒音频后才评估实时性，避免首次加载 / 预热的抖动误判。
    static let realtimeCheckAfterSeconds: Double = 3
    /// 推理耗时超过音频时长的这个比例即判定跟不上（停止时会长时间等待积压），放弃 VAD 回退整段转写。
    static let maxRealtimeFactor: Double = 0.5
    /// 队列卡住判定：有待处理数据且这么久没有完成任何处理。
    static let defaultMaxStallSeconds: Double = 2

    // 以下状态只在 `queue` 上读写
    private var pipeline: VADSegmentationPipeline?
    private var failure: Error?
    private var closed = false
    private var audioSeconds: Double = 0
    private var inferenceSeconds: Double = 0

    // 以下状态受 `lock` 保护（tap 线程 / 主线程 / VAD 队列都会访问）
    private let lock = NSLock()
    private var pendingBlocks = 0
    private var lastProgressNanos: UInt64
    private var stalledError: StreamerError?
    private var failureReported = false

    /// - Parameters:
    ///   - onSegment: 在 VAD 队列上回调，实现方自行切换线程。
    ///   - onFailure: VAD 判定失败时回调一次（可能在 tap 线程或 VAD 队列），实现方自行切换线程。
    init(
        config: VADSegmenterConfig = .dictation,
        maxStallSeconds: Double = DictationVADStreamer.defaultMaxStallSeconds,
        makeModel: @escaping () throws -> VADProbabilityModel,
        onSegment: @escaping (VADSegment) -> Void,
        onFailure: @escaping (Error) -> Void = { _ in }
    ) {
        self.config = config
        self.maxStallSeconds = maxStallSeconds
        self.makeModel = makeModel
        self.onSegment = onSegment
        self.onFailure = onFailure
        lastProgressNanos = DispatchTime.now().uptimeNanoseconds
        queue.async { [self] in
            do {
                pipeline = VADSegmentationPipeline(model: try makeModel(), config: config)
            } catch {
                fail(error)
            }
            markProgress()
        }
    }

    func enqueue(samples: [Float], sampleRate: Double) {
        let stall = registerPending()
        if let stall { reportFailure(stall) }
        queue.async { [self] in
            defer { completePending() }
            if let stall = currentStall() {
                if failure == nil { fail(stall) }
                return
            }
            guard !closed, failure == nil, let pipeline else { return }
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                deliver(try pipeline.push(samples: samples, sampleRate: sampleRate))
            } catch {
                fail(error)
                return
            }
            inferenceSeconds += Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            if sampleRate > 0 { audioSeconds += Double(samples.count) / sampleRate }
            if audioSeconds >= Self.realtimeCheckAfterSeconds,
               inferenceSeconds > audioSeconds * Self.maxRealtimeFactor {
                fail(StreamerError.tooSlow(audioSeconds: audioSeconds, inferenceSeconds: inferenceSeconds))
            }
        }
    }

    /// 停止录音后调用：flush 尾段并关闭；`completion` 只回调一次，在 VAD 队列或（队列卡住时）后台线程上。
    /// 队列卡住超过 `maxStallSeconds` 时不等积压，立即以失败返回，由调用方整段转写。
    func finish(completion: @escaping (FinishResult) -> Void) {
        let once = FinishOnce(completion)
        if let stall = checkStallNow() {
            closeAfterStall(stall, once: once)
            return
        }
        _ = registerPending()   // finish 块本身也是待处理数据：模型加载卡住时由看门狗判定
        queue.async { [self] in
            defer { completePending() }
            var missed: Double = 0
            if currentStall() == nil, !closed, failure == nil, let pipeline {
                do {
                    deliver(try pipeline.finish(includeUnconfirmedTail: true))
                    missed = pipeline.missedSpeechDuration
                } catch {
                    fail(error)
                }
            }
            closed = true
            pipeline = nil
            once.call(FinishResult(error: failure ?? currentStall(), missedSpeechSeconds: missed))
        }
        watchForStall(once)
    }

    private func closeAfterStall(_ stall: StreamerError, once: FinishOnce) {
        reportFailure(stall)
        queue.async { [self] in
            closed = true
            pipeline = nil
        }
        once.call(FinishResult(error: stall))
    }

    /// 停止后的看门狗：finish 块迟迟不跑（队列卡住）时提前返回。
    private func watchForStall(_ once: FinishOnce) {
        let interval = max(0.02, min(0.25, maxStallSeconds / 4))
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + interval) { [self] in
            guard !once.isDone else { return }
            if let stall = checkStallNow() {
                closeAfterStall(stall, once: once)
            } else {
                watchForStall(once)
            }
        }
    }

    /// 只回调一次的完成闭包（VAD 队列与看门狗竞争）。
    private final class FinishOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((FinishResult) -> Void)?

        init(_ completion: @escaping (FinishResult) -> Void) {
            self.completion = completion
        }

        var isDone: Bool {
            lock.lock()
            defer { lock.unlock() }
            return completion == nil
        }

        func call(_ result: FinishResult) {
            lock.lock()
            let completion = self.completion
            self.completion = nil
            lock.unlock()
            completion?(result)
        }
    }

    func cancel() {
        queue.async { [self] in
            closed = true
            pipeline = nil
        }
    }

    private func deliver(_ events: [VADSegmenterEvent]) {
        for event in events {
            if case .speechEnded(let segment) = event, !segment.samples.isEmpty {
                onSegment(segment)
            }
        }
    }

    /// 只在 `queue` 上调用。
    private func fail(_ error: Error) {
        failure = error
        pipeline = nil
        print("[SegmentedDictation] VAD failed, will fall back to whole-recording ASR: \(error.localizedDescription)")
        reportFailure(error)
    }

    private func reportFailure(_ error: Error) {
        lock.lock()
        let first = !failureReported
        failureReported = true
        lock.unlock()
        if first { onFailure(error) }
    }

    // MARK: - Stall bookkeeping (lock)

    private func stallLocked(now: UInt64) -> StreamerError? {
        if let stalledError { return stalledError }
        guard pendingBlocks > 0, now > lastProgressNanos else { return nil }
        let idle = Double(now - lastProgressNanos) / 1e9
        guard idle > maxStallSeconds else { return nil }
        stalledError = .stalled(seconds: idle)
        return stalledError
    }

    /// tap 线程：登记一个待处理块；队列已卡住时返回错误（只在首次判定时返回）。
    private func registerPending() -> StreamerError? {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }
        let wasStalled = stalledError != nil
        let stall = stallLocked(now: now)
        pendingBlocks += 1
        return wasStalled ? nil : stall
    }

    private func checkStallNow() -> StreamerError? {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }
        return stallLocked(now: now)
    }

    private func currentStall() -> StreamerError? {
        lock.lock()
        defer { lock.unlock() }
        return stalledError
    }

    private func completePending() {
        lock.lock()
        pendingBlocks = max(0, pendingBlocks - 1)
        lastProgressNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    private func markProgress() {
        lock.lock()
        lastProgressNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }
}

/// 一次语音输入录音的逐段转写会话。ContentView 每次开始录音新建一个，停止时 `finish()`，再用 `resolve` 得到最终全文。
@MainActor
final class SegmentedDictationController {
    /// 需要用整段录音补转写的原因。
    enum WholeRecordingReason: Equatable {
        /// VAD 模型加载 / 推理失败、跟不上实时或队列卡住。
        case vadUnavailable
        /// 一个段都没切出来。
        case noSegments
        /// 有段重试后仍失败。
        case segmentsFailed
        /// 段间被丢弃的音频里有可观的疑似语音（VAD 漏检）。
        case missedSpeech(seconds: Double)
        /// 所有段的转写都为空。
        case emptyText
        /// 会话已取消。
        case cancelled
        /// 逐段转写已关闭（SharedDefaults `segmentedDictationEnabled = false`），走原整段转写。
        case segmentationDisabled
    }

    /// 逐段转写已拿到的结果（整段补转写失败时退回它）。
    struct PartialTranscript: Equatable {
        let text: String
        let failedSegments: Int
        let totalSegments: Int
    }

    enum Outcome {
        /// 逐段转写完整：所有段成功、没有可观的漏检。
        case transcribed(text: String, totalSegments: Int)
        /// 用整段录音再转写一次作为最终全文；`partial` 为整段也失败时的退路（nil = 没有可用的逐段结果）。
        case needsWholeRecording(WholeRecordingReason, partial: PartialTranscript?)
    }

    /// 最终交付的全文。`note` 非 nil 表示结果可能不完整（整段补转写失败、退回了带缺口的逐段结果），用于状态栏提示。
    struct FinalTranscript: Equatable {
        let text: String
        let note: String?
    }

    /// 段间丢弃的疑似语音累计达到此时长即判定 VAD 漏检，用整段录音补转写。
    static let defaultMissedSpeechFallbackSeconds: Double = 0.4

    private static var generationCounter = 0

    let generation: Int
    private let streamer: DictationVADStreamer
    private let transcriptionQueue: SegmentTranscriptionQueue
    private let missedSpeechFallbackSeconds: Double
    private var isCancelled = false

    /// 交给 `AudioRecorder.setFrameSink` 的旁路：在音频线程调用，只入队。
    nonisolated let frameSink: AudioRecorder.FrameSink

    init(
        config: VADSegmenterConfig = .dictation,
        maxStallSeconds: Double = DictationVADStreamer.defaultMaxStallSeconds,
        missedSpeechFallbackSeconds: Double = SegmentedDictationController.defaultMissedSpeechFallbackSeconds,
        makeModel: @escaping () throws -> VADProbabilityModel = { try SileroVADModel() },
        transcribe: @escaping SegmentTranscriptionQueue.Transcribe = { try await ASRService.transcribe(audioData: $0) },
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) {
        Self.generationCounter += 1
        let generation = Self.generationCounter
        self.generation = generation
        self.missedSpeechFallbackSeconds = missedSpeechFallbackSeconds

        let queue = SegmentTranscriptionQueue(
            generation: generation,
            transcribe: transcribe,
            onUpdate: { assembler in onTextUpdate(assembler.displayText) }
        )
        transcriptionQueue = queue

        // 段尾回调在 VAD 队列：编码 WAV 后切到主线程提交；DispatchQueue.main 保持 FIFO，
        // 因此 finish 的完成回调一定排在所有段之后
        let streamer = DictationVADStreamer(
            config: config,
            maxStallSeconds: maxStallSeconds,
            makeModel: makeModel,
            onSegment: { [weak queue] segment in
                let wav = segment.wavData
                let index = segment.index
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        queue?.submit(index: index, wav: wav)
                    }
                }
            },
            onFailure: { [weak queue] _ in
                // VAD 一旦失败，停止时一定整段重转：立即取消在途的逐段请求，不再占用带宽与服务端推理槽
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        queue?.cancel()
                    }
                }
            }
        )
        self.streamer = streamer
        frameSink = { samples, sampleRate in
            streamer.enqueue(samples: samples, sampleRate: sampleRate)
        }
    }

    /// 停止录音（引擎已停、旁路已摘）后调用：flush 尾段 → 等全部在途段 → 返回结果。
    func finish() async -> Outcome {
        let vad: DictationVADStreamer.FinishResult = await withCheckedContinuation { continuation in
            streamer.finish { result in
                DispatchQueue.main.async { continuation.resume(returning: result) }
            }
        }
        guard !isCancelled else { return .needsWholeRecording(.cancelled, partial: nil) }

        if vad.error != nil {
            // VAD 中途失败：已切出的段可能不完整，放弃逐段结果，整段重转
            transcriptionQueue.cancel()
            return .needsWholeRecording(.vadUnavailable, partial: nil)
        }

        let assembler = await transcriptionQueue.waitUntilIdle()
        guard !isCancelled else { return .needsWholeRecording(.cancelled, partial: nil) }
        return Self.decide(
            assembler: assembler,
            missedSpeechSeconds: vad.missedSpeechSeconds,
            missedSpeechFallbackSeconds: missedSpeechFallbackSeconds
        )
    }

    /// 纯判定：逐段结果是否可以直接作为最终全文。
    nonisolated static func decide(
        assembler: SegmentTextAssembler,
        missedSpeechSeconds: Double,
        missedSpeechFallbackSeconds: Double = defaultMissedSpeechFallbackSeconds
    ) -> Outcome {
        guard assembler.submittedCount > 0 else { return .needsWholeRecording(.noSegments, partial: nil) }
        let partial = PartialTranscript(
            text: assembler.fullText,
            failedSegments: assembler.failedCount,
            totalSegments: assembler.submittedCount
        )
        if partial.failedSegments > 0 {
            return .needsWholeRecording(.segmentsFailed, partial: partial)
        }
        if missedSpeechSeconds + 1e-9 >= missedSpeechFallbackSeconds {
            return .needsWholeRecording(.missedSpeech(seconds: missedSpeechSeconds), partial: partial)
        }
        if partial.text.isEmpty {
            return .needsWholeRecording(.emptyText, partial: partial)
        }
        return .transcribed(text: partial.text, totalSegments: partial.totalSegments)
    }

    /// 由逐段结果得到最终全文：需要时用整段录音再转写一次；整段失败才退回带缺口的逐段结果并给出提示，
    /// 没有可用的逐段文字则抛出整段转写的错误。
    nonisolated static func resolve(
        _ outcome: Outcome,
        transcribeWhole: () async throws -> String
    ) async throws -> FinalTranscript {
        switch outcome {
        case .transcribed(let text, _):
            return FinalTranscript(text: text, note: nil)
        case .needsWholeRecording(let reason, let partial):
            print("[SegmentedDictation] Re-transcribing the whole recording (\(reason))")
            do {
                return FinalTranscript(text: try await transcribeWhole(), note: nil)
            } catch {
                guard let partial, !partial.text.isEmpty else { throw error }
                print("[SegmentedDictation] Whole-recording ASR failed, keeping segment results: \(error.localizedDescription)")
                return FinalTranscript(text: partial.text, note: partialNote(partial))
            }
        }
    }

    /// 带缺口结果的状态栏提示（用户语言用“句”，不用内部概念“段”）。
    nonisolated static func partialNote(_ partial: PartialTranscript) -> String {
        if partial.failedSegments > 0 {
            return "有 \(partial.failedSegments) 句没转出来（共 \(partial.totalSegments) 句）"
        }
        return "可能有部分内容没转出来"
    }

    /// 放弃本会话：停止 VAD、取消在途请求，之后的迟到结果不再刷新界面。
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        streamer.cancel()
        transcriptionQueue.cancel()
    }
}
