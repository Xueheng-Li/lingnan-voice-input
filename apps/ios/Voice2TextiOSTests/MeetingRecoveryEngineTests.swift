import Testing
import Foundation
@testable import Voice2TextiOS

// MARK: - MeetingRecoveryEngine 层 A 纯函数单测（round-2 任务 B）
//
// 覆盖 design_tech.md §9 的纯函数面（items 1–7）+ plan.md B 列的边界：
//   assessFailure 五形态真值表 / missingTailRange 5s 容差边界 + duration≤0 + 乱序稀疏 /
//   nextSegmentIndex max+1（chunked 重映射防撞不变量）/ windowPlan 碎尾并窗 + 绝对时间 /
//   convergedStatus 全边界（非 .failed 恒 nil）/ RecoveryError.isRecoverable 映射 +
//   humanized 截断 / parseWAVStreamInfo（canonical / extra chunk / 奇数 chunk 对齐 / 非法头）。
// 全部零 IO、零网络、零磁盘（segments 手造）；引擎级 run() 面（§9 items 8/9 需
// MeetingStorage 磁盘隔离）不在本任务 B 范围。

@Suite("MeetingRecoveryEngine pure functions")
struct MeetingRecoveryEngineTests {

    // MARK: helpers

    /// 手造 segment（只关心 index / endTime；text 各不相同便于覆盖检查）。
    private func seg(_ index: Int, start: TimeInterval, end: TimeInterval,
                     text: String = "t") -> TranscriptSegment {
        TranscriptSegment(index: index, startTime: start, endTime: end, text: text)
    }

    // ============================================================
    // MARK: 1. assessFailure — 五形态真值表
    // ============================================================

    @Test("空 segments + 无音频 → unrecoverable(.audioFileMissing)")
    func assessEmptyNoAudio() {
        let k = MeetingRecoveryEngine.assessFailure(
            segments: [], duration: 120, hasSummary: false, hasAudio: false)
        #expect(k == .unrecoverable(.audioFileMissing))
        // hasSummary 不改变该判定
        let k2 = MeetingRecoveryEngine.assessFailure(
            segments: [], duration: 120, hasSummary: true, hasAudio: false)
        #expect(k2 == .unrecoverable(.audioFileMissing))
    }

    @Test("空 segments + 有音频 → noTranscript（全量转写）")
    func assessEmptyWithAudio() {
        let k = MeetingRecoveryEngine.assessFailure(
            segments: [], duration: 120, hasSummary: false, hasAudio: true)
        #expect(k == .noTranscript)
        // 有摘要也一样：先补转写
        let k2 = MeetingRecoveryEngine.assessFailure(
            segments: [], duration: 120, hasSummary: true, hasAudio: true)
        #expect(k2 == .noTranscript)
    }

    @Test("尾部 gap > 容差 + 有音频 → incompleteTranscript(missingSeconds)")
    func assessTailGapWithAudio() {
        let segs = [seg(0, start: 0, end: 30), seg(1, start: 30, end: 60)]
        let k = MeetingRecoveryEngine.assessFailure(
            segments: segs, duration: 120, hasSummary: false, hasAudio: true)
        #expect(k == .incompleteTranscript(missingSeconds: 60))
        // 已有摘要也仍然先补转写
        let k2 = MeetingRecoveryEngine.assessFailure(
            segments: segs, duration: 120, hasSummary: true, hasAudio: true)
        #expect(k2 == .incompleteTranscript(missingSeconds: 60))
    }

    @Test("覆盖达标 + 无摘要 → missingSummary（有/无音频一致）")
    func assessMissingSummaryWhenCovered() {
        let segs = [seg(0, start: 0, end: 118)]  // gap 2s ≤ 5s
        for hasAudio in [true, false] {
            let k = MeetingRecoveryEngine.assessFailure(
                segments: segs, duration: 120, hasSummary: false, hasAudio: hasAudio)
            #expect(k == .missingSummary, "hasAudio=\(hasAudio)")
        }
    }

    @Test("部分转写 + 无音频 + 无摘要 → missingSummary（只能摘要 + 诚实保留）")
    func assessPartialNoAudioNoSummary() {
        let segs = [seg(0, start: 0, end: 30)]  // gap 90s，但无音频可补
        let k = MeetingRecoveryEngine.assessFailure(
            segments: segs, duration: 120, hasSummary: false, hasAudio: false)
        #expect(k == .missingSummary)
    }

    @Test("部分转写 + 无音频 + 已有摘要 → unrecoverable（诚实终态，不给假出路）")
    func assessPartialNoAudioWithSummary() {
        let segs = [seg(0, start: 0, end: 30)]
        let k = MeetingRecoveryEngine.assessFailure(
            segments: segs, duration: 120, hasSummary: true, hasAudio: false)
        #expect(k == .unrecoverable(.audioFileMissing))
    }

    @Test("覆盖达标 + 有摘要 → readyToConverge（有/无音频一致）")
    func assessReadyToConverge() {
        let segs = [seg(0, start: 0, end: 120)]
        for hasAudio in [true, false] {
            let k = MeetingRecoveryEngine.assessFailure(
                segments: segs, duration: 120, hasSummary: true, hasAudio: hasAudio)
            #expect(k == .readyToConverge, "hasAudio=\(hasAudio)")
        }
    }

    @Test("容差边界：gap == 5.0s 判覆盖达标；gap == 5.1s 判尾洞")
    func assessToleranceBoundary() {
        // gap 恰 5.0：coverageOK（≤ 容差）
        let atBoundary = [seg(0, start: 0, end: 115)]
        let k1 = MeetingRecoveryEngine.assessFailure(
            segments: atBoundary, duration: 120, hasSummary: false, hasAudio: true)
        #expect(k1 == .missingSummary)
        // gap 5.1：过界 → 补转
        let overBoundary = [seg(0, start: 0, end: 114.9)]
        let k2 = MeetingRecoveryEngine.assessFailure(
            segments: overBoundary, duration: 120, hasSummary: false, hasAudio: true)
        guard case .incompleteTranscript(let missing) = k2 else {
            Issue.record("expected incompleteTranscript, got \(k2)")
            return
        }
        #expect(abs(missing - 5.1) < 0.0001)
    }

    @Test("乱序稀疏 segments：取最大 endTime 判覆盖，不假设有序")
    func assessUnorderedSegments() {
        // endTime 最大的段不在末位
        let segs = [seg(3, start: 90, end: 118), seg(0, start: 0, end: 30)]
        let k = MeetingRecoveryEngine.assessFailure(
            segments: segs, duration: 120, hasSummary: true, hasAudio: true)
        #expect(k == .readyToConverge)
    }

    // ============================================================
    // MARK: 2. missingTailRange — 缺失区间计算
    // ============================================================

    @Test("duration ≤ 0 → nil（0 与负值）")
    func tailRangeNonPositiveDuration() {
        #expect(MeetingRecoveryEngine.missingTailRange(duration: 0, segments: []) == nil)
        #expect(MeetingRecoveryEngine.missingTailRange(duration: -3, segments: []) == nil)
        // 即便有 segments 也一样
        #expect(MeetingRecoveryEngine.missingTailRange(
            duration: 0, segments: [seg(0, start: 0, end: 10)]) == nil)
    }

    @Test("空 segments → 0...duration 全量")
    func tailRangeEmptySegments() {
        let r = MeetingRecoveryEngine.missingTailRange(duration: 87.5, segments: [])
        #expect(r == 0...87.5)
    }

    @Test("gap == 容差(5s) → nil 不补；gap 略超 → covered...duration")
    func tailRangeToleranceBoundary() {
        let atBoundary = [seg(0, start: 0, end: 115)]
        #expect(MeetingRecoveryEngine.missingTailRange(duration: 120, segments: atBoundary) == nil)

        let overBoundary = [seg(0, start: 0, end: 114.9)]
        let r = MeetingRecoveryEngine.missingTailRange(duration: 120, segments: overBoundary)
        #expect(r == 114.9...120)
    }

    @Test("覆盖完全（covered == duration）→ nil")
    func tailRangeFullCoverage() {
        let segs = [seg(0, start: 0, end: 120)]
        #expect(MeetingRecoveryEngine.missingTailRange(duration: 120, segments: segs) == nil)
    }

    @Test("乱序稀疏 index：区间下界取全体最大 endTime")
    func tailRangeUnorderedSparse() {
        // index 稀疏 [7, 0, 3]，endTime 乱序——lowerBound 必须是 60（最大 endTime）
        let segs = [seg(7, start: 30, end: 60), seg(0, start: 0, end: 25), seg(3, start: 25, end: 40)]
        let r = MeetingRecoveryEngine.missingTailRange(duration: 120, segments: segs)
        #expect(r == 60...120)
    }

    @Test("自定义容差参数生效")
    func tailRangeCustomTolerance() {
        let segs = [seg(0, start: 0, end: 110)]
        // gap 10s：默认容差 5 → 需补
        #expect(MeetingRecoveryEngine.missingTailRange(duration: 120, segments: segs) != nil)
        // 容差 10 → 不补
        #expect(MeetingRecoveryEngine.missingTailRange(
            duration: 120, segments: segs, tolerance: 10) == nil)
    }

    // ============================================================
    // MARK: 3. nextSegmentIndex — max+1（防撞既存段核心不变量）
    // ============================================================

    @Test("空 → 0")
    func nextIndexEmpty() {
        #expect(MeetingRecoveryEngine.nextSegmentIndex(existing: []) == 0)
    }

    @Test("非连续 index [0,3,7] → 8")
    func nextIndexSparse() {
        let segs = [seg(0, start: 0, end: 10), seg(3, start: 10, end: 20), seg(7, start: 20, end: 30)]
        #expect(MeetingRecoveryEngine.nextSegmentIndex(existing: segs) == 8)
    }

    @Test("乱序 [7,0,3] → 8（不依赖顺序）")
    func nextIndexUnordered() {
        let segs = [seg(7, start: 20, end: 30), seg(0, start: 0, end: 10), seg(3, start: 10, end: 20)]
        #expect(MeetingRecoveryEngine.nextSegmentIndex(existing: segs) == 8)
    }

    @Test("chunked 重映射不变量：base + 核心局部 index(0..k-1) 与既存 index 集合零相交")
    func remappedIndicesNeverCollide() {
        let existing = [seg(0, start: 0, end: 10), seg(3, start: 10, end: 20), seg(7, start: 20, end: 30)]
        let base = MeetingRecoveryEngine.nextSegmentIndex(existing: existing)
        let coreLocal = [0, 1, 2]                       // 核心给出的本次调用内局部 index
        let remapped = Set(coreLocal.map { base + $0 }) // 引擎 run() 的重映射规则
        #expect(remapped == Set([8, 9, 10]))
        #expect(remapped.isDisjoint(with: Set(existing.map(\.index))))
    }

    // ============================================================
    // MARK: 4. windowPlan — 30s 切窗 + 碎尾并窗 + 绝对时间
    // ============================================================

    @Test("整除：0...60 → [0,30] + [30,60]")
    func windowPlanExactMultiple() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 0...60)
        #expect(plan == [
            MeetingRecoveryEngine.WindowSpec(start: 0, end: 30),
            MeetingRecoveryEngine.WindowSpec(start: 30, end: 60),
        ])
    }

    @Test("碎尾 < 1s 并入前窗：0...60.5 → [0,30] + [30,60.5]")
    func windowPlanFragmentTailMerged() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 0...60.5)
        #expect(plan == [
            MeetingRecoveryEngine.WindowSpec(start: 0, end: 30),
            MeetingRecoveryEngine.WindowSpec(start: 30, end: 60.5),
        ])
    }

    @Test("尾窗 ≥ 1s 不并：0...61 → 三窗，末窗 [60,61]")
    func windowPlanTailKeptWhenAtLeastOneSecond() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 0...61)
        #expect(plan.count == 3)
        #expect(plan.last == MeetingRecoveryEngine.WindowSpec(start: 60, end: 61))
    }

    @Test("单窗短区间：10...15 → [(10,15)]")
    func windowPlanSingleShortWindow() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 10...15)
        #expect(plan == [MeetingRecoveryEngine.WindowSpec(start: 10, end: 15)])
    }

    @Test("单窗 < 1s 区间不触发并窗（count < 2 保护）")
    func windowPlanSingleTinyWindow() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 0...0.5)
        #expect(plan == [MeetingRecoveryEngine.WindowSpec(start: 0, end: 0.5)])
    }

    @Test("退化区间 5...5 → 空计划")
    func windowPlanDegenerateRange() {
        #expect(MeetingRecoveryEngine.windowPlan(range: 5...5).isEmpty)
    }

    @Test("绝对时间：非零起点 100...170 → 窗首尾贴合 range 且相邻无缝")
    func windowPlanAbsoluteTimes() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 100...170)
        #expect(plan == [
            MeetingRecoveryEngine.WindowSpec(start: 100, end: 130),
            MeetingRecoveryEngine.WindowSpec(start: 130, end: 160),
            MeetingRecoveryEngine.WindowSpec(start: 160, end: 170),
        ])
        // 通用不变量：首窗 = lowerBound、末窗 = upperBound、相邻窗无缝无叠
        #expect(plan.first?.start == 100)
        #expect(plan.last?.end == 170)
        for i in 1..<plan.count {
            #expect(plan[i].start == plan[i - 1].end)
        }
    }

    @Test("自定义窗长参数生效：0...25 窗长 10 → [0,10][10,20][20,25]")
    func windowPlanCustomWindowSeconds() {
        let plan = MeetingRecoveryEngine.windowPlan(range: 0...25, windowSeconds: 10)
        #expect(plan == [
            MeetingRecoveryEngine.WindowSpec(start: 0, end: 10),
            MeetingRecoveryEngine.WindowSpec(start: 10, end: 20),
            MeetingRecoveryEngine.WindowSpec(start: 20, end: 25),
        ])
    }

    // ============================================================
    // MARK: 5. convergedStatus — 收敛全边界
    // ============================================================

    @Test(".failed 四象限：仅 coverage && summary 双真 → .completed，其余保持 .failed")
    func convergedStatusFailedQuadrants() {
        typealias E = MeetingRecoveryEngine
        #expect(E.convergedStatus(currentStatus: .failed, coverageComplete: true,  hasSummary: true)  == .completed)
        #expect(E.convergedStatus(currentStatus: .failed, coverageComplete: true,  hasSummary: false) == .failed)
        #expect(E.convergedStatus(currentStatus: .failed, coverageComplete: false, hasSummary: true)  == .failed)
        #expect(E.convergedStatus(currentStatus: .failed, coverageComplete: false, hasSummary: false) == .failed)
    }

    @Test("非 .failed 输入恒 nil（regenerateSummary 零行为漂移不变量）")
    func convergedStatusNonFailedAlwaysNil() {
        let others: [MeetingStatus] = [.recording, .transcribing, .summarizing, .completed]
        for status in others {
            for coverage in [true, false] {
                for summary in [true, false] {
                    let out = MeetingRecoveryEngine.convergedStatus(
                        currentStatus: status, coverageComplete: coverage, hasSummary: summary)
                    #expect(out == nil, "\(status) coverage=\(coverage) summary=\(summary)")
                }
            }
        }
    }

    @Test("取消语义（纯函数部分）：中途取消 → 无摘要 → 收敛必须保持 .failed 不得写 .completed")
    func cancelSemanticsKeepFailed() {
        // 取消后引擎收敛时 summaryOK == false（摘要未写入），即便覆盖已达标，
        // convergedStatus 也必须返回 .failed —— 已落盘段保留但 status 不动的纯函数保证。
        let out = MeetingRecoveryEngine.convergedStatus(
            currentStatus: .failed, coverageComplete: true, hasSummary: false)
        #expect(out == .failed)
    }

    // ============================================================
    // MARK: 6. RecoveryError — isRecoverable 映射 + humanized + 文案
    // ============================================================

    @Test("isRecoverable 映射表：permanent 三种 false，recoverable 四种 true")
    func recoveryErrorIsRecoverable() {
        typealias E = MeetingRecoveryEngine.RecoveryError
        // permanent
        #expect(!E.audioFileMissing.isRecoverable)
        #expect(!E.audioUndecodable.isRecoverable)
        #expect(!E.meetingDeleted.isRecoverable)
        // recoverable
        #expect(E.transcriptionIncomplete(committed: 0, expected: 4).isRecoverable)
        #expect(E.summaryFailed(message: "x", permanent: false).isRecoverable)
        #expect(!E.summaryFailed(message: "x", permanent: true).isRecoverable)
        #expect(E.storageWriteFailed(message: "x").isRecoverable)
        #expect(E.busy.isRecoverable)
    }

    @Test("humanized：JSON body 从起始处截断，残留分隔符被剥除")
    func humanizedTruncatesJSON() {
        typealias E = MeetingRecoveryEngine.RecoveryError
        #expect(E.humanized(#"Error 500: {"error": {"message": "boom"}}"#) == "Error 500")
        #expect(E.humanized(#"请求失败 - ["a","b"]"#) == "请求失败")
    }

    @Test("humanized：纯 JSON / 空串 → 兜底中文文案")
    func humanizedFallback() {
        typealias E = MeetingRecoveryEngine.RecoveryError
        let fallback = "AI 服务返回错误，请稍后重试"
        #expect(E.humanized(#"{"error": "boom"}"#) == fallback)
        #expect(E.humanized("") == fallback)
        #expect(E.humanized("   \n  ") == fallback)
    }

    @Test("humanized：多行取首行；超 60 字符截断加省略号")
    func humanizedFirstLineAndLength() {
        typealias E = MeetingRecoveryEngine.RecoveryError
        #expect(E.humanized("first line\nsecond line") == "first line")
        let long = String(repeating: "a", count: 100)
        let out = E.humanized(long)
        #expect(out == String(repeating: "a", count: 60) + "…")
    }

    @Test("userMessage/userHint：summaryFailed 携带 humanized 文案；permanent + busy 无 hint")
    func recoveryErrorUserFacingText() {
        typealias E = MeetingRecoveryEngine.RecoveryError
        let sf = E.summaryFailed(message: #"Bad gateway: {"code":502}"#, permanent: false)
        #expect(sf.userMessage == "摘要生成失败：Bad gateway")
        #expect(sf.userHint != nil)
        #expect(E.transcriptionIncomplete(committed: 1, expected: 3).userHint != nil)
        #expect(E.storageWriteFailed(message: "disk full").userMessage == "disk full")
        #expect(E.audioFileMissing.userHint == nil)
        #expect(E.audioUndecodable.userHint == nil)
        #expect(E.meetingDeleted.userHint == nil)
        #expect(E.busy.userHint == nil)
    }

    // ============================================================
    // MARK: 7. parseWAVStreamInfo — WAV 头解析
    // ============================================================

    private func u16le(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func u32le(_ v: Int) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    private func fmtBody(sr: Int = 16_000, ch: Int = 1, bits: Int = 16) -> [UInt8] {
        var b: [UInt8] = []
        b.append(contentsOf: u16le(1))                        // audioFormat = PCM
        b.append(contentsOf: u16le(ch))
        b.append(contentsOf: u32le(sr))
        b.append(contentsOf: u32le(sr * ch * bits / 8))       // byteRate
        b.append(contentsOf: u16le(ch * bits / 8))            // blockAlign
        b.append(contentsOf: u16le(bits))
        return b
    }

    /// canonical 44 字节头（fmt + data），data 声明 declaredDataLen 字节、不含 payload。
    private func canonicalHeader(sr: Int = 16_000, ch: Int = 1, bits: Int = 16,
                                 declaredDataLen: Int,
                                 leadingChunks: [(id: String, body: [UInt8])] = []) -> Data {
        var out: [UInt8] = []
        out.append(contentsOf: Array("RIFF".utf8))
        out.append(contentsOf: u32le(36 + declaredDataLen))
        out.append(contentsOf: Array("WAVE".utf8))
        var chunks = leadingChunks
        chunks.insert(("fmt ", fmtBody(sr: sr, ch: ch, bits: bits)), at: 0)
        for c in chunks {
            out.append(contentsOf: Array(c.id.utf8))
            out.append(contentsOf: u32le(c.body.count))
            out.append(contentsOf: c.body)
            if c.body.count & 1 == 1 { out.append(0) }
        }
        out.append(contentsOf: Array("data".utf8))
        out.append(contentsOf: u32le(declaredDataLen))       // 声明值，payload 不入 header
        return Data(out)
    }

    @Test("canonical 44 字节头：sr/ch/dataOffset/dataLength 全正确")
    func wavCanonicalHeader() {
        let header = canonicalHeader(declaredDataLen: 320_000)
        #expect(header.count == 44)
        let info = MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: header)
        #expect(info == MeetingRecoveryEngine.WAVStreamInfo(
            sampleRate: 16_000, channels: 1, dataOffset: 44, dataLength: 320_000))
    }

    @Test("非常规采样率/双声道也兼容解析")
    func wavNonCanonicalFormat() {
        let header = canonicalHeader(sr: 44_100, ch: 2, declaredDataLen: 1_000)
        let info = MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: header)
        #expect(info == MeetingRecoveryEngine.WAVStreamInfo(
            sampleRate: 44_100, channels: 2, dataOffset: 44, dataLength: 1_000))
    }

    @Test("fmt 与 data 之间夹 extra chunk（LIST 10B）→ dataOffset 顺延到 62")
    func wavExtraChunkBeforeData() {
        let header = canonicalHeader(declaredDataLen: 640,
                                     leadingChunks: [("LIST", [UInt8](repeating: 0, count: 10))])
        // 12 (RIFF/WAVE) + 24 (fmt) + 18 (LIST 8+10) + 8 (data hdr) = 62
        let info = MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: header)
        #expect(info?.dataOffset == 62)
        #expect(info?.dataLength == 640)
    }

    @Test("奇数长度 chunk 按 word 对齐补 1 字节 pad 后继续游走")
    func wavOddSizedChunkPadding() {
        let header = canonicalHeader(declaredDataLen: 320,
                                     leadingChunks: [("junk", [UInt8](repeating: 0, count: 3))])
        // 12 + 24 + (8+3+1 pad) + 8 = 56
        let info = MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: header)
        #expect(info?.dataOffset == 56)
    }

    @Test("截断文件：函数只回声明 dataLength（clamp 是调用方职责）")
    func wavTruncatedDeclaredLength() {
        // 声明 320000 字节 payload，但 header 后无任何 payload 字节 —— 声明值原样返回
        let header = canonicalHeader(declaredDataLen: 320_000)
        let info = MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: header)
        #expect(info?.dataLength == 320_000)
    }

    @Test("非法头全部 nil：非 RIFF / 非 WAVE / 不足 44 字节")
    func wavInvalidHeaders() {
        typealias E = MeetingRecoveryEngine
        // 非 RIFF
        var junk = canonicalHeader(declaredDataLen: 100)
        junk.replaceSubrange(0..<4, with: Array("JUNK".utf8))
        #expect(E.parseWAVStreamInfo(headerBytes: junk) == nil)
        // RIFF 但非 WAVE
        var notWave = canonicalHeader(declaredDataLen: 100)
        notWave.replaceSubrange(8..<12, with: Array("AVI ".utf8))
        #expect(E.parseWAVStreamInfo(headerBytes: notWave) == nil)
        // 不足 44 字节
        #expect(E.parseWAVStreamInfo(headerBytes: Data(repeating: 0, count: 43)) == nil)
        #expect(E.parseWAVStreamInfo(headerBytes: Data()) == nil)
    }

    @Test("data 先于 fmt（sawFmt=false）→ nil")
    func wavDataBeforeFmt() {
        var out: [UInt8] = []
        out.append(contentsOf: Array("RIFF".utf8))
        out.append(contentsOf: u32le(4 + 8 + 40))
        out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("data".utf8))
        out.append(contentsOf: u32le(40))
        out.append(contentsOf: [UInt8](repeating: 0, count: 40))   // 凑满 ≥44 字节
        #expect(MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: Data(out)) == nil)
    }

    @Test("bits != 16 → nil；data 声明 < 2 字节 → nil")
    func wavUnsupportedFormatGuards() {
        let bits24 = canonicalHeader(bits: 24, declaredDataLen: 100)
        #expect(MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: bits24) == nil)
        let tinyData = canonicalHeader(declaredDataLen: 1)
        #expect(MeetingRecoveryEngine.parseWAVStreamInfo(headerBytes: tinyData) == nil)
    }
}
