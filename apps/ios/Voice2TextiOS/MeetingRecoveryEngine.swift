import Foundation
import AVFoundation
import Combine
import UIKit

// MARK: - MeetingRecoveryEngine（失败会议重新处理引擎）
//
// 三层结构（round-1 plan.md 裁决）：
//   层 A — 纯函数（enum 命名空间，全 static、零 IO，round-2 单测面）：
//          assessFailure / missingTailRange / nextSegmentIndex / windowPlan /
//          convergedStatus / parseWAVStreamInfo / RecoveryError
//   层 B — 引擎核心（nonisolated static async，可取消、无 UI 依赖）：
//          RecoveryPCMProvider（CAF/WAV 按窗流式解码）+ run(meetingID:onProgress:)
//   层 C — 视图模型 @MainActor MeetingRecoveryModel（镜像 MeetingDiarizationModel 惯例）
//
// 安全红线：
//   * 绝不覆盖已有 index 的段——segments 非空只补尾部缺失区间，
//     新段 index 从 maxExistingIndex + 1 起（appendSegments 是同 index 覆盖语义，
//     全文件重转会砸掉手机录音的真实静音分段 + speaker 标注）。
//   * 状态收敛唯一出口 convergedStatus：覆盖达标（gap ≤ 5s）且 summary 非空才写
//     .completed，否则保持 .failed（诚实语义）。regenerateSummary 修复共用同一函数。
//   * 进行中绝不写盘任何中间 status（对齐「summarizing 不落盘」惯例）。

enum MeetingRecoveryEngine {

    // MARK: 层 A —— 纯函数

    /// 对齐 reconciler 的尾部覆盖容差（WatchIngestReconciler.meetingCoverageComplete）。
    static let coverageTolerance: TimeInterval = 5.0
    /// 补转窗口长度（对齐 WatchAudioIngestor.windowSeconds）。
    static let windowSeconds: TimeInterval = 30.0

    /// 失败会议的形态（决定横幅文案 + 按钮行为）。纯函数、无 IO：
    /// hasAudio 由调用方先探测（MeetingStorage.audioFileURL != nil）后传入。
    enum FailureKind: Equatable {
        case noTranscript                                        // segments 空，有音频 → 全量转写
        case incompleteTranscript(missingSeconds: TimeInterval)  // 尾部 gap > 容差 → 补转
        case missingSummary                                      // 覆盖达标（或无音频可补）但 summary == nil → 只跑摘要
        case readyToConverge                                     // 覆盖达标 + 有摘要但 status 仍 .failed → 一键收敛
        case unrecoverable(NoAudioReason)                        // 无音频且无转写 → 无法恢复
    }

    enum NoAudioReason: Equatable { case audioFileMissing }

    /// 失败形态判定入口。duration 用「音频实际时长与 meeting.duration 的较大值」由调用方传入
    /// （引擎运行时用解码出的权威时长重判一次）。
    static func assessFailure(
        segments: [TranscriptSegment],
        duration: TimeInterval,
        hasSummary: Bool,
        hasAudio: Bool
    ) -> FailureKind {
        let covered = segments.map(\.endTime).max() ?? 0
        let coverageOK = !segments.isEmpty && (duration - covered) <= coverageTolerance
        switch (segments.isEmpty, coverageOK, hasSummary, hasAudio) {
        case (true,  _,     _,     false): return .unrecoverable(.audioFileMissing)
        case (true,  _,     _,     true ): return .noTranscript
        case (false, false, _,     true ): return .incompleteTranscript(missingSeconds: duration - covered)
        case (false, false, false, false),                    // 有部分转写但无音频、无摘要：只能摘要 + 诚实保留
             (false, true,  false, _    ): return .missingSummary
        // 无音频可补 + 覆盖不达标 + 已有摘要：任何重试都修不了（补不了转写、摘要已在），
        // 归 missingSummary 会撒谎「转写已完成」并形成徒劳重试环 → 诚实终态、不给假出路。
        case (false, false, true,  false): return .unrecoverable(.audioFileMissing)
        case (false, true,  true,  _    ): return .readyToConverge
        }
    }

    /// 需要补转的尾部区间；nil = 覆盖达标无需转写。
    /// segments 空 → 0...duration 全量。对齐 reconciler 的 5s 容差。
    /// v1 只做尾部启发式（中间窗口 gap 探测不到——诚实记录在 TODO，不假装解决）。
    static func missingTailRange(
        duration: TimeInterval,
        segments: [TranscriptSegment],
        tolerance: TimeInterval = coverageTolerance
    ) -> ClosedRange<TimeInterval>? {
        guard duration > 0 else { return nil }
        let covered = segments.map(\.endTime).max() ?? 0
        if segments.isEmpty { return 0...duration }
        return (duration - covered) > tolerance ? covered...duration : nil
    }

    /// 新段起始 index：接现有最大 index 之后（防撞既存段；空 segments → 0）。
    static func nextSegmentIndex(existing: [TranscriptSegment]) -> Int {
        (existing.map(\.index).max() ?? -1) + 1
    }

    /// 把缺失区间切成 30s 窗（绝对时间）。末尾不足 1s 的碎尾并入前窗（防 0 样本窗）。
    struct WindowSpec: Equatable, Sendable {
        let start: TimeInterval
        let end: TimeInterval
    }

    static func windowPlan(range: ClosedRange<TimeInterval>,
                           windowSeconds: TimeInterval = Self.windowSeconds) -> [WindowSpec] {
        var out: [WindowSpec] = []
        var t = range.lowerBound
        while t < range.upperBound - 0.001 {
            let end = min(t + windowSeconds, range.upperBound)
            out.append(WindowSpec(start: t, end: end))
            t = end
        }
        if out.count >= 2, let last = out.last, last.end - last.start < 1.0 {
            let prev = out[out.count - 2]
            out[out.count - 2] = WindowSpec(start: prev.start, end: last.end)
            out.removeLast()
        }
        return out
    }

    /// 状态收敛的唯一规则（诚实语义）：只对 `.failed` 收敛；全覆盖 + 有摘要 → `.completed`，
    /// 否则保持 `.failed`。非 `.failed` 输入恒返回 nil = 不改 status
    /// （regenerateSummary 对正常会议零行为漂移的不变量）。
    static func convergedStatus(
        currentStatus: MeetingStatus,
        coverageComplete: Bool,
        hasSummary: Bool
    ) -> MeetingStatus? {
        guard currentStatus == .failed else { return nil }   // 只收敛失败态，别动其他状态
        return (coverageComplete && hasSummary) ? .completed : .failed
    }

    // MARK: 错误分类

    enum RecoveryError: Error, Equatable {
        // —— permanent（换端点/重试修不了）——
        case audioFileMissing            // 盘上没有音频
        case audioUndecodable            // AVAudioFile 打不开且 WAV 头解析失败（损坏）
        case meetingDeleted              // 运行中会议被删除（Model 静默回 idle，不弹错——视图本身也会消失）
        // —— recoverable（值得重试）——
        case transcriptionIncomplete(committed: Int, expected: Int)  // 部分/全部窗 ASR 失败
        /// LLM 失败。permanent = 鉴权/参数/模型不存在等 4xx 配置类错（重试修不了，
        /// 该去检查设置）；false = 网络/服务瞬断（值得重试）。对齐 macOS
        /// 「永久错不推高 consecutiveASRFailures」的分类哲学（CODE-P2-5）。
        case summaryFailed(message: String, permanent: Bool)
        case storageWriteFailed(message: String)
        /// reconciler/ingest 正持锁。INT-P2-2 后不再进入 Model phase（`run()` 前置拒绝
        /// 走瞬态 toast）；case 保留供未来引擎级互斥复用，文案仍在 userMessage。
        case busy

        var isRecoverable: Bool {
            switch self {
            case .audioFileMissing, .audioUndecodable, .meetingDeleted: return false
            case .summaryFailed(_, let permanent): return !permanent
            case .transcriptionIncomplete, .storageWriteFailed, .busy: return true
            }
        }

        /// 人话化外部错误串：LLM/HTTP 失败可能携带整段 JSON body / request id，对用户是
        /// 噪音——JSON 起始处截断，其余截取首行并限长（完整错误仍在存储的 message 里可查）。
        static func humanized(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let jsonStart = s.firstIndex(where: { $0 == "{" || $0 == "[" }) {
                s = String(s[..<jsonStart]).trimmingCharacters(in: CharacterSet(charactersIn: " :：-("))
            }
            guard !s.isEmpty else { return "AI 服务返回错误，请稍后重试" }
            let firstLine = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
            return firstLine.count > 60 ? String(firstLine.prefix(60)) + "…" : firstLine
        }

        /// 横幅错误行文案（全中文）。
        var userMessage: String {
            switch self {
            case .audioFileMissing:
                return "缺少音频文件，无法重新转写"
            case .audioUndecodable:
                return "音频文件已损坏，无法重新转写"
            case .meetingDeleted:
                return "会议已被删除"
            case .transcriptionIncomplete:
                return "转写服务无法连接或音频无有效语音"
            case .summaryFailed(let m, let permanent):
                return permanent
                    ? "摘要生成失败（配置或模型问题）：\(Self.humanized(m))"
                    : "摘要生成失败：\(Self.humanized(m))"
            case .storageWriteFailed(let m):
                return m
            case .busy:
                return "该会议正在处理中（后台任务或上次操作正在收尾），请稍后再试"
            }
        }

        /// 错误行下的次级提示（nil = 不显示）。
        var userHint: String? {
            switch self {
            case .summaryFailed(_, let permanent):
                // 4xx 配置类错换端点/重试修不了——引导去设置，不误导「检查网络」。
                return permanent ? "请检查 AI 服务设置（地址 / 密钥 / 模型）" : "请检查网络与转写服务后重试"
            case .transcriptionIncomplete:
                return "请检查网络与转写服务后重试"
            case .storageWriteFailed:
                return "请检查磁盘空间与权限后重试"
            case .audioFileMissing, .audioUndecodable, .meetingDeleted, .busy:
                return nil
            }
        }
    }

    // MARK: WAV 流式头解析（WAV 兜底后端用；纯函数）

    /// 从 WAV 头部字节（读文件前 64KB 足够）解析流式读取所需信息；不载入样本。
    /// 逻辑派生自 parsePCM16WAV 的 chunk 游走，但只返回偏移；dataLength 为声明值，
    /// 截断文件的 clamp（到实际文件大小）由调用方做。
    struct WAVStreamInfo: Equatable {
        let sampleRate: Int      // 16000 预期，其他值也兼容（换算窗口字节区间）
        let channels: Int        // 1 预期；>1 时抽取声道 0
        let dataOffset: Int      // "data" chunk payload 起始字节
        let dataLength: Int      // payload 声明字节数
    }

    static func parseWAVStreamInfo(headerBytes: Data) -> WAVStreamInfo? {
        guard headerBytes.count >= 44 else { return nil }
        let bytes = [UInt8](headerBytes)
        guard bytes[0...3].elementsEqual("RIFF".utf8),
              bytes[8...11].elementsEqual("WAVE".utf8) else { return nil }

        func u16(_ o: Int) -> Int { Int(bytes[o]) | (Int(bytes[o + 1]) << 8) }
        func u32(_ o: Int) -> Int {
            Int(bytes[o]) | (Int(bytes[o + 1]) << 8) | (Int(bytes[o + 2]) << 16) | (Int(bytes[o + 3]) << 24)
        }

        var sr = 16_000, ch = 1, bits = 16
        var sawFmt = false
        var p = 12
        while p + 8 <= bytes.count {
            let id = bytes[p ..< p + 4]
            let sz = u32(p + 4)
            let body = p + 8
            if id.elementsEqual("fmt ".utf8), body + 16 <= bytes.count {
                ch = u16(body + 2)
                sr = u32(body + 4)
                bits = u16(body + 14)
                sawFmt = true
            } else if id.elementsEqual("data".utf8) {
                guard sawFmt, bits == 16, ch >= 1, sr > 0, sz >= 2 else { return nil }
                return WAVStreamInfo(sampleRate: sr, channels: ch, dataOffset: body, dataLength: sz)
            }
            p = body + sz + (sz & 1)                    // chunks are word-aligned
        }
        return nil
    }
}

// MARK: - 层 B —— RecoveryPCMProvider（CAF/WAV → 按窗 PCM16 WAV Data）

/// 按窗流式提供 PCM16 WAV Data。`@unchecked Sendable`：内部 NSLock 串行化全部
/// seek + read + convert（AVAudioFile / FileHandle 均非线程安全；转写耗时被网络主导，
/// 解码串行化不是瓶颈）。≤4 窗并发时内存 ≈ 4 × ~1MB WAV + 1 × 源窗缓冲，全程不整载文件。
final class RecoveryPCMProvider: @unchecked Sendable {

    private enum Backend {
        /// 截断/非常规 WAV 兜底：字节区间直读（AVAudioFile 打不开时）。
        case wav(FileHandle, MeetingRecoveryEngine.WAVStreamInfo, effectiveDataLength: Int)
        /// CAF/AAC/正常 WAV：AVAudioFile + AVAudioConverter → 16k/mono/Int16。
        case av(AVAudioFile, AVAudioConverter, srcRate: Double)
    }

    private let lock = NSLock()
    private let backend: Backend
    /// 解码侧权威时长（秒）。
    let durationSeconds: TimeInterval

    /// 探测顺序：① AVAudioFile(forReading:)（CAF/AAC/正常 WAV 全吃）；
    /// ② 失败 → 读头 64KB parseWAVStreamInfo + FileHandle（dataLength clamp 到实际文件大小，
    ///    镜像 parsePCM16WAV 的 salvage 语义）；③ 双双失败 → throw .audioUndecodable。
    init(url: URL) throws {
        if let file = try? AVAudioFile(forReading: url) {
            let srcRate = file.processingFormat.sampleRate
            guard srcRate > 0, file.length > 0,
                  let dstFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                sampleRate: 16_000,
                                                channels: 1,
                                                interleaved: true),
                  let converter = AVAudioConverter(from: file.processingFormat, to: dstFormat) else {
                throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
            }
            self.backend = .av(file, converter, srcRate: srcRate)
            self.durationSeconds = Double(file.length) / srcRate
            return
        }

        // WAV 字节区间兜底
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        let header = (try? fh.read(upToCount: 65_536)) ?? Data()
        guard let info = MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: header) else {
            try? fh.close()
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        let fileSize: Int = {
            if let end = try? fh.seekToEnd() { return Int(end) }
            return info.dataOffset + info.dataLength
        }()
        let effective = max(0, min(info.dataLength, fileSize - info.dataOffset))
        let bytesPerFrame = info.channels * 2
        guard effective >= bytesPerFrame else {
            try? fh.close()
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        self.backend = .wav(fh, info, effectiveDataLength: effective)
        self.durationSeconds = Double(effective / bytesPerFrame) / Double(info.sampleRate)
    }

    deinit {
        if case .wav(let fh, _, _) = backend { try? fh.close() }
    }

    /// 提取 [start, end) 秒的音频，输出 PCM16 canonical WAV（pcm16WAV 包装）。
    /// 解码失败 → throw；调用方（makeWAV）以 try? 包裹 → 空 Data → 该窗记 empty，不炸核心。
    func windowWAV(start: TimeInterval, end: TimeInterval) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard end > start else { return pcm16WAV(samples: ArraySlice<Int16>()) }
        switch backend {
        case let .av(file, converter, srcRate):
            return try avWindowWAV(file: file, converter: converter, srcRate: srcRate,
                                   start: start, end: end)
        case let .wav(fh, info, effective):
            return try wavWindowWAV(fh: fh, info: info, effectiveDataLength: effective,
                                    start: start, end: end)
        }
    }

    // AV 后端：framePosition seek → read 源窗 → AVAudioConverter → Int16/16k/mono。
    // 每窗 converter.reset()（窗界丢几个滤波样本对 ASR 无感）。尾窗读到 EOF 自动短。
    private func avWindowWAV(file: AVAudioFile, converter: AVAudioConverter, srcRate: Double,
                             start: TimeInterval, end: TimeInterval) throws -> Data {
        let startFrame = min(max(0, AVAudioFramePosition(start * srcRate)), file.length)
        let endFrame = min(AVAudioFramePosition(end * srcRate), file.length)
        guard endFrame > startFrame else { return pcm16WAV(samples: ArraySlice<Int16>()) }
        let srcFrames = AVAudioFrameCount(endFrame - startFrame)

        converter.reset()
        file.framePosition = startFrame
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: srcFrames) else {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        do {
            try file.read(into: srcBuf, frameCount: srcFrames)
        } catch {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        guard srcBuf.frameLength > 0 else { return pcm16WAV(samples: ArraySlice<Int16>()) }

        let ratio = 16_000.0 / srcRate
        let dstCapacity = AVAudioFrameCount(Double(srcBuf.frameLength) * ratio) + 64
        guard let dstBuf = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: dstCapacity) else {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }

        var fed = false
        var convError: NSError?
        let status = converter.convert(to: dstBuf, error: &convError) { _, outStatus in
            if fed {
                outStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return srcBuf
        }
        guard status != .error, let channelData = dstBuf.int16ChannelData else {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        let count = Int(dstBuf.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))
        return pcm16WAV(samples: samples[...])
    }

    // WAV 后端：dataOffset + frame 换算的字节区间 seek + read；channels > 1 时抽取声道 0
    // （现实中手表/手机 WAV 均 mono，防御性处理）。输出保持源采样率（我们自己的 WAV 恒 16k）。
    private func wavWindowWAV(fh: FileHandle, info: MeetingRecoveryEngine.WAVStreamInfo,
                              effectiveDataLength: Int,
                              start: TimeInterval, end: TimeInterval) throws -> Data {
        let bytesPerFrame = info.channels * 2
        let totalFrames = effectiveDataLength / bytesPerFrame
        let startFrame = min(max(0, Int(start * Double(info.sampleRate))), totalFrames)
        let endFrame = min(Int(end * Double(info.sampleRate)), totalFrames)
        guard endFrame > startFrame else { return pcm16WAV(samples: ArraySlice<Int16>()) }

        let offset = UInt64(info.dataOffset + startFrame * bytesPerFrame)
        let length = (endFrame - startFrame) * bytesPerFrame
        do {
            try fh.seek(toOffset: offset)
        } catch {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }
        guard let raw = try? fh.read(upToCount: length), raw.count >= 2 else {
            throw MeetingRecoveryEngine.RecoveryError.audioUndecodable
        }

        let bytes = [UInt8](raw)
        let frames = bytes.count / bytesPerFrame
        var samples = [Int16](repeating: 0, count: frames)
        for i in 0..<frames {
            let o = i * bytesPerFrame        // 声道 0 的样本在每帧起始
            samples[i] = Int16(bitPattern: UInt16(Int(bytes[o]) | (Int(bytes[o + 1]) << 8)))
        }
        return pcm16WAV(samples: samples[...], sampleRate: UInt32(info.sampleRate))
    }
}

// MARK: - 层 B —— 引擎主函数

extension MeetingRecoveryEngine {

    struct Progress: Equatable, Sendable {
        enum Stage: Equatable, Sendable {
            case preparing
            case transcribing(done: Int, total: Int)
            case summarizing
        }
        let stage: Stage
    }

    struct Outcome: Equatable, Sendable {
        let appendedSegments: Int
        let coverageComplete: Bool
        let summaryGenerated: Bool
        let finalStatus: MeetingStatus            // convergedStatus 的产物
        let residualMissingSeconds: TimeInterval  // >0 → UI 注明「仍有约 N 分钟未能转写」
    }

    /// 引擎主入口。调用方负责：已持有 registry 锁、在 Task 内调用（取消经 Task cancellation 贯穿）。
    /// onProgress 为 @Sendable，调用方自行 hop MainActor。
    /// transcribeFn 可注入供单测 stub（默认包装 ASRService.transcribe + 取消检查）。
    ///
    /// 诚实性要点：
    ///   * 进行中绝不写盘任何中间 status；盘上保持 .failed 直至收敛判定；
    ///   * 逐窗 appendSegments 落盘（崩溃安全）；取消 → 已落盘段保留、status 不动；
    ///   * .completed 只在 coverageOK && summaryOK 时写。
    static func run(
        meetingID: UUID,
        onProgress: @Sendable @escaping (Progress) -> Void,
        transcribeFn: @Sendable @escaping (Data) async throws -> String = { data in
            try Task.checkCancellation()                 // 取消后不再发起新请求
            return try await ASRService.transcribe(audioData: data)
        }
    ) async throws -> Outcome {
        // ── 0. 载入 + 判定 ──
        guard let m0 = MeetingStorage.shared.loadMeeting(id: meetingID) else {
            throw RecoveryError.meetingDeleted
        }
        let audioURL = MeetingStorage.shared.audioFileURL(for: m0)
        onProgress(Progress(stage: .preparing))

        let kind = assessFailure(segments: m0.segments,
                                 duration: m0.duration,
                                 hasSummary: m0.summary != nil,
                                 hasAudio: audioURL != nil)

        // ── 1. 补转（noTranscript / incompleteTranscript）──
        var appended = 0
        var attemptedWindowCount = 0
        switch kind {
        case .unrecoverable:
            throw RecoveryError.audioFileMissing

        case .noTranscript, .incompleteTranscript:
            guard let audioURL else { throw RecoveryError.audioFileMissing }
            let provider = try RecoveryPCMProvider(url: audioURL)   // throws .audioUndecodable
            let duration = max(m0.duration, provider.durationSeconds)  // 解码侧权威
            if let range = missingTailRange(duration: duration, segments: m0.segments) {
                let plan = windowPlan(range: range)
                let total = plan.count
                attemptedWindowCount = total
                let base = nextSegmentIndex(existing: m0.segments)   // 快照一次，防撞既存段
                onProgress(Progress(stage: .transcribing(done: 0, total: total)))

                let committed = await WatchAudioIngestor.shared.transcribeWindowsConcurrent(
                    windowCount: total,
                    makeWAV: { i in
                        if Task.isCancelled { return Data() }   // 取消后不再白解码剩余窗口（drain 快速排空）
                        return (try? provider.windowWAV(start: plan[i].start, end: plan[i].end)) ?? Data()
                    },
                    windowTimes: { i in (plan[i].start, plan[i].end) },   // 绝对时间，无需二次偏移
                    onCommit: { seg in
                        // 核心给出的 index 是本次调用内 0..k-1，重映射到 base 之后 —— 绝不触碰既存段。
                        let remapped = TranscriptSegment(index: base + seg.index,
                                                         startTime: seg.startTime,
                                                         endTime: seg.endTime,
                                                         text: seg.text,
                                                         speaker: nil)
                        MeetingStorage.shared.appendSegments([remapped], to: meetingID)  // 逐窗落盘
                        // 主线程投递（与 diarization 惯例对齐）：onReceive 在发帖线程执行，
                        // 后台线程 post + 匹配 object 会让视图 loadMeeting 脱离 MainActor。
                        Task { @MainActor in
                            NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingID)
                        }
                    },
                    onWindowFinished: { done in
                        onProgress(Progress(stage: .transcribing(done: done, total: total)))
                    },
                    transcribe: transcribeFn
                )
                try Task.checkCancellation()   // 取消 → 抛 CancellationError（已落盘段保留，status 不动）
                appended = committed
                // duration 曾为 0 的极端孤儿：用解码侧权威时长修正（否则覆盖判定永不达标）。
                if m0.duration <= 0 {
                    MeetingStorage.shared.updateMeeting(id: meetingID) { $0.duration = duration }
                }
            }

        case .missingSummary, .readyToConverge:
            break   // 跳过转写层
        }

        // ── 2. 重载 + 摘要（missingSummary / 补转后无摘要）──
        guard let m1 = MeetingStorage.shared.loadMeeting(id: meetingID) else {
            throw RecoveryError.meetingDeleted
        }
        let coverageOK = WatchIngestReconciler.meetingCoverageComplete(duration: m1.duration,
                                                                       segments: m1.segments)
        var summaryOK = m1.summary != nil
        if !summaryOK, !m1.segments.isEmpty, LLMService.shared.isConfigured, !m1.fullTranscript.isEmpty {
            try Task.checkCancellation()
            onProgress(Progress(stage: .summarizing))
            do {
                // 镜像 reconciler Phase B：summary 为闸（必需）、title/tags 尽力，两者并发。
                async let summaryTask = LLMService.shared.summarizeMeeting(
                    transcript: m1.fullTranscript,
                    hasSpeakerLabels: m1.speakerCount > 1)
                async let titleTask = LLMService.shared.generateMeetingTitleAndTags(
                    transcript: m1.fullTranscript)
                let summary = try await summaryTask
                let titleTags = try? await titleTask
                try Task.checkCancellation()
                MeetingStorage.shared.updateMeeting(id: meetingID) { mm in
                    mm.summary = summary
                    if let t = titleTags, !t.title.isEmpty { mm.title = t.title }
                    if let t = titleTags, !t.tags.isEmpty { mm.tags = t.tags }
                }
                summaryOK = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 用户取消时 URLSession 常先抛 URLError(.cancelled)/「网络连接中断」而非
                // CancellationError——归入静默取消分支，绝不呈现为真实失败（realrun P2）。
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                // 摘要失败不吞：转写成果已落盘，收敛照跑（保持 .failed），错误上抛给 UI。
                // CODE-P2-5：LLM 4xx 配置类错（鉴权/模型不存在等）归 permanent——
                // 文案引导「检查设置」而非「检查网络」，isRecoverable = false。
                _ = try? convergeStatus(meetingID: meetingID, coverageOK: coverageOK, summaryOK: false)
                let permanent = (error as? LLMError)?.isPermanentConfigurationError ?? false
                throw RecoveryError.summaryFailed(message: error.localizedDescription,
                                                  permanent: permanent)
            }
        }

        // 转写窗全军覆没且盘上无任何段落（网络类）：诚实收敛后抛 recoverable。
        // 既有段落非空时不抛（T5 只限定 committed == 0 且既有 segments 为空）——
        // 让流程自然走到第 3 步收敛，返回 partial Outcome（T4→T6，橙色部分恢复皮肤）。
        if attemptedWindowCount > 0, appended == 0, m1.segments.isEmpty {
            _ = try? convergeStatus(meetingID: meetingID, coverageOK: coverageOK, summaryOK: summaryOK)
            throw RecoveryError.transcriptionIncomplete(committed: 0, expected: attemptedWindowCount)
        }

        // ── 3. 收敛（status 唯一写点）──
        let finalStatus = try convergeStatus(meetingID: meetingID,
                                             coverageOK: coverageOK, summaryOK: summaryOK)
        let residual: TimeInterval = {
            guard !coverageOK else { return 0 }
            let covered = m1.segments.map(\.endTime).max() ?? 0
            return max(0, m1.duration - covered)
        }()
        return Outcome(appendedSegments: appended,
                       coverageComplete: coverageOK,
                       summaryGenerated: summaryOK,
                       finalStatus: finalStatus,
                       residualMissingSeconds: residual)
    }

    /// status 的唯一写出口（引擎内部）。用 updateMeetingResult 拿诚实写盘结果。
    @discardableResult
    private static func convergeStatus(meetingID: UUID,
                                       coverageOK: Bool,
                                       summaryOK: Bool) throws -> MeetingStatus {
        var final = MeetingStatus.failed
        let outcome = MeetingStorage.shared.updateMeetingResult(id: meetingID) { m in
            if let s = convergedStatus(currentStatus: m.status,
                                       coverageComplete: coverageOK,
                                       hasSummary: summaryOK) {
                m.status = s
            }
            final = m.status
        }
        if case .writeFailed(let e) = outcome {
            throw RecoveryError.storageWriteFailed(message: e.localizedDescription)
        }
        if case .notFound = outcome {
            throw RecoveryError.meetingDeleted
        }
        // 主线程投递（与 diarization 惯例对齐；防 onReceive 在后台线程跑 loadMeeting）。
        Task { @MainActor in
            NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingID)
        }
        return final
    }
}

// MARK: - 层 C —— 视图模型（镜像 MeetingDiarizationModel 惯例）

/// Drives one manual recovery job for a failed meeting. Transient UI state ONLY — never
/// persists intermediate status. @MainActor ObservableObject + Phase enum + runID 世代护栏 +
/// task?.cancel() + `.onDisappear` 取消（与 MeetingDiarizationModel 同构）。
@MainActor
final class MeetingRecoveryModel: ObservableObject {

    enum Phase: Equatable {
        case idle
        case running(MeetingRecoveryEngine.Progress.Stage)
        case done(MeetingRecoveryEngine.Outcome)     // 瞬态 ~2.2s → idle
        case failed(MeetingRecoveryEngine.RecoveryError)
    }

    @Published private(set) var phase: Phase = .idle
    /// 最近一次「部分恢复」结果（finalStatus 仍 .failed）——驱动横幅橙色换肤。
    /// 新一次 run / cancel 时清空；完全成功（.completed）不留存。
    @Published private(set) var lastPartialOutcome: MeetingRecoveryEngine.Outcome?

    private var task: Task<Void, Never>?
    /// Generation token：每次 run/cancel 递增；过期任务的迟到回调一律丢弃。
    private var runID = 0
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var bgRunID = 0

    var isRunning: Bool { if case .running = phase { return true }; return false }

    private enum EntryShape: Sendable {
        case missing                       // 会议已被删除
        case chunked(segmentsBefore: Int)  // 手表渐进分块（无单文件音频）→ 委托 reconciler
        case regular                       // 单文件音频 / 只补摘要 → 引擎
    }

    /// 启动一次手动恢复。返回 false = reconciler/ingest 正持锁（busy）——**未进入任何
    /// 运行态、phase 零变化**，由调用方弹瞬态 toast（INT-P2-2：busy 是环境的瞬态事实，
    /// 不是本次操作的失败结果，不该以持久错误条 +「重试」呈现）。
    /// claim 提前到置 running 之前：tryRegisterMeeting O(1) 无 IO，MainActor 可调。
    @discardableResult
    func run(meetingID: UUID) -> Bool {
        guard !isRunning else { return true }   // 重复点击防抖（已在跑，不算 busy 拒绝）
        // 双跑互斥：原子 test-and-set。失败即拒绝——不排队、不轮询、不改 phase。
        guard ActiveRecordingRegistry.shared.tryRegisterMeeting(meetingID) else { return false }
        runID += 1
        let myID = runID
        lastPartialOutcome = nil
        phase = .running(.preparing)
        beginBGTask(myID)                  // 轻量兜底：锁屏后 ~30s 收尾窗口；到期协作取消

        task = Task { [weak self] in
            let shape = await Self.detectShape(meetingID: meetingID)
            guard let self, self.runID == myID else {
                // model 已释放 / 本次 run 已被 cancel 顶替：claim 仍归本次 run 所有，须归还。
                ActiveRecordingRegistry.shared.unregisterMeeting(meetingID)
                return
            }
            switch shape {
            case .missing:
                ActiveRecordingRegistry.shared.unregisterMeeting(meetingID)
                self.phase = .idle          // 会议已删，视图本身也会消失，不弹错
            case .chunked(let before):
                // reconciler 自带 claim（要求锁空闲）→ 先归还本次 claim 再委托。归还与
                // reconciler claim 之间的微秒窗口被 ingest 抢走是良性的：reconcile 幂等
                // 跳过该条目，outcome 评估照跑（下轮 reconcile 兜底）。
                ActiveRecordingRegistry.shared.unregisterMeeting(meetingID)
                await self.runChunkedRecovery(meetingID: meetingID, segmentsBefore: before, myID: myID)
            case .regular:
                await self.runEngineRecovery(meetingID: meetingID, myID: myID)   // defer 内释放
            }
            self.endBGTask(myID)
        }
        return true
    }

    func cancel() {
        task?.cancel()
        task = nil
        runID += 1
        phase = .idle
        lastPartialOutcome = nil
        endBGTaskUnconditionally()
    }

    deinit { task?.cancel() }

    // MARK: 形态探测（磁盘读，绝不在 MainActor 执行）

    nonisolated private static func detectShape(meetingID: UUID) async -> EntryShape {
        await Task.detached(priority: .userInitiated) { () -> EntryShape in
            guard let m = MeetingStorage.shared.loadMeeting(id: meetingID) else { return .missing }
            // 手表渐进分块失败会议：无单文件 recording.wav，chunks/ 有未转写 seq →
            // 委托 reconciler（ChunkCommitCoordinator/ledger 的 seq 语义留在原地，零回归）。
            if MeetingStorage.shared.audioFileURL(for: m) == nil,
               m.watchCaptureId != nil,
               WatchIngestReconciler.chunkBackfillNeeded(for: m) {
                return .chunked(segmentsBefore: m.segments.count)
            }
            return .regular
        }.value
    }

    // MARK: 常规路径 —— 引擎

    /// 前置条件：`run()` 已原子持有 registry claim（INT-P2-2 提前 claim）；
    /// 本函数在退出时释放——常规路径的唯一释放点。
    private func runEngineRecovery(meetingID: UUID, myID: Int) async {
        defer { ActiveRecordingRegistry.shared.unregisterMeeting(meetingID) }   // 唯一释放点

        do {
            let outcome = try await MeetingRecoveryEngine.run(
                meetingID: meetingID,
                onProgress: { p in
                    Task { @MainActor [weak self] in
                        guard let self, self.runID == myID, self.isRunning else { return }
                        // 单调钳制：窗回调按完成顺序触发 + hop 入队乱序，done 计数可能
                        // 瞬时回跳（5→4）——同 total 下只接受不减的计数（纯 UI 平滑）。
                        if case .running(.transcribing(let old, let oldTotal)) = self.phase,
                           case .transcribing(let new, let newTotal) = p.stage,
                           oldTotal == newTotal, new < old { return }
                        self.phase = .running(p.stage)
                    }
                })
            guard runID == myID else { return }
            finishDone(outcome)
        } catch is CancellationError {
            if runID == myID { phase = .idle }   // 已落盘段保留，status 不动，不弹错
        } catch {
            guard runID == myID else { return }
            // 用户取消的余波（URLError.cancelled 等先于 CancellationError 到达）→ 静默回 idle。
            if Task.isCancelled { phase = .idle; return }
            let re = (error as? MeetingRecoveryEngine.RecoveryError)
                ?? .storageWriteFailed(message: error.localizedDescription)
            // 运行中会议被删除：静默 idle（视图本身也会消失），不弹错误条（设计 §2.2）。
            if re == .meetingDeleted { phase = .idle; return }
            phase = .failed(re)
        }
    }

    // MARK: 手表渐进分块路径 —— 委托 reconciler

    /// chunked 会议不长期持有 registry claim（reconciler claim 需要锁空闲）——`run()` 的
    /// 提前 claim 已在委托前归还。reconcile() 自带 claim/release + 幂等；
    /// 跑两遍：第一遍 chunk backfill、第二遍 Phase B 摘要。
    /// INT-P2-5：backfill 遍传入 onChunkProgress（chunk 粒度计数）；回调到达前保持
    /// total = 0 的不确定文案（「正在处理手表分段…」）。
    private func runChunkedRecovery(meetingID: UUID, segmentsBefore: Int, myID: Int) async {
        phase = .running(.transcribing(done: 0, total: 0))
        await WatchIngestReconciler.shared.reconcile(onChunkProgress: { [weak self] mid, done, total in
            guard mid == meetingID else { return }   // 同一 pass 可能推进别的会议——只认自己的
            Task { @MainActor [weak self] in
                guard let self, self.runID == myID, self.isRunning else { return }
                // 单调钳制（镜像引擎路径）：hop 入队乱序时丢弃回跳计数。
                if case .running(.transcribing(let old, let oldTotal)) = self.phase,
                   oldTotal == total, done < old { return }
                self.phase = .running(.transcribing(done: done, total: total))
            }
        })
        if Task.isCancelled { if runID == myID { phase = .idle }; return }
        guard runID == myID else { return }
        phase = .running(.summarizing)
        await WatchIngestReconciler.shared.reconcile()
        if Task.isCancelled { if runID == myID { phase = .idle }; return }
        guard runID == myID else { return }

        let outcome = await Self.assessChunkedOutcome(meetingID: meetingID,
                                                      segmentsBefore: segmentsBefore)
        guard runID == myID else { return }
        if let outcome {
            finishDone(outcome)
        } else {
            phase = .idle
        }
    }

    nonisolated private static func assessChunkedOutcome(
        meetingID: UUID, segmentsBefore: Int
    ) async -> MeetingRecoveryEngine.Outcome? {
        await Task.detached(priority: .userInitiated) { () -> MeetingRecoveryEngine.Outcome? in
            guard let m = MeetingStorage.shared.loadMeeting(id: meetingID) else { return nil }
            let coverageOK = WatchIngestReconciler.meetingCoverageComplete(duration: m.duration,
                                                                           segments: m.segments)
            let covered = m.segments.map(\.endTime).max() ?? 0
            return MeetingRecoveryEngine.Outcome(
                appendedSegments: max(0, m.segments.count - segmentsBefore),
                coverageComplete: coverageOK,
                summaryGenerated: m.summary != nil,
                finalStatus: m.status,
                residualMissingSeconds: coverageOK ? 0 : max(0, m.duration - covered))
        }.value
    }

    // MARK: done → idle（镜像 finishDone 的 doneID guard）

    private func finishDone(_ outcome: MeetingRecoveryEngine.Outcome) {
        task = nil
        lastPartialOutcome = (outcome.finalStatus == .failed) ? outcome : nil
        let doneID = runID
        phase = .done(outcome)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self, self.runID == doneID else { return }
            if case .done = self.phase { self.phase = .idle }
        }
    }

    // MARK: 后台任务兜底（不注册 BGTask、不做后台续跑承诺 —— 幂等续传就是兜底）

    private func beginBGTask(_ myID: Int) {
        endBGTaskUnconditionally()
        bgRunID = myID
        // 到期 handler 经局部 id 收尾、不依赖 self（镜像 WatchAudioIngestor.runChunkASR 的
        // 局部 bgTask 捕获范式）：self 已释放时也能 endBackgroundTask，杜绝 watchdog 泄漏。
        var localID: UIBackgroundTaskIdentifier = .invalid
        localID = UIApplication.shared.beginBackgroundTask(withName: "MeetingRecovery") { [weak self] in
            // 到期回调在主线程投递：先无条件 end（无需 self），再协作取消，窗口边界干净退出。
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(localID)
                guard let self else { return }
                if self.bgTaskID == localID { self.bgTaskID = .invalid }   // 防后续二次 end
                self.task?.cancel()
            }
        }
        bgTaskID = localID
    }

    private func endBGTask(_ myID: Int) {
        guard bgRunID == myID else { return }
        endBGTaskUnconditionally()
    }

    private func endBGTaskUnconditionally() {
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }
}
