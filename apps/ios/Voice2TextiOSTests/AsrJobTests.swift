import Testing
import Foundation
@testable import Voice2TextiOS

// MARK: - 异步整段上传 + 领取（R3 任务 A）纯函数单测
//
// 覆盖 plan.md 任务 A 列的纯函数面（全部 iOS-target 可跑、零网络、零磁盘）：
//   1. AsrJobStatusMapper.classifyUpload  — 上传完成分类全表
//   2. AsrJobStatusMapper.classifyPoll    — GET 轮询 status(queued/processing/done/failed/404) 投影全表
//   3. AsrJobStatusMapper.segments        — 段映射（index 0 连续 / speaker=nil / 绝对时间 / 空→空护栏）
//   4. AsrJobStatusMapper.canComplete     — 终态判据真值表
//   5. AsrJobStatusMapper.errorMessage    — {"error":...} 提取
//   6. AsrJobStatusMapper.parsePollBody   — state.json body 解析（宽容降级）
//   7. AsrJobRef Codable roundtrip + 旧 JSON（缺字段 / 缺 asrJob）解码兼容 + isInFlight
//   8. Meeting Codable：无 asrJob 旧 JSON 解出 nil；带 asrJob 往返
//   9. AsrJobReconciler.pending           — 手机 job 选取谓词全表（404 宽限 / uploading 超时兜底，Date 可控）
//  10. replaceSegments 全量替换语义（纯变换契约：清旧段 / speaker=nil / 清 speakerNames / 幂等）
//
// 备注：`MeetingStorage.replaceSegments` 本体走磁盘（updateMeetingResult → 落盘），非纯函数，
// 不做磁盘 I/O 无法直接测；本文件以「它施加的变换契约」+「喂给它的 segments(fromJob:) 纯映射」
// 双向锚定其语义（见 §10）。同理 poll() 的写盘门控本体是 actor + 磁盘，此处只测其可抽离的纯判据
// （空-done 护栏 = segments 为空、写成功判据 = UpdateOutcome.written 模式匹配）。

@Suite("AsrJob async-job pure functions")
struct AsrJobTests {

    private typealias M = AsrJobStatusMapper

    // ============================================================
    // MARK: 1. classifyUpload — 上传完成分类
    // ============================================================

    @Test("transport error 优先：任何 http/body 都判失败并带原因")
    func classifyUploadTransportError() {
        let r = M.classifyUpload(httpStatus: 200, body: Data(#"{"job_id":"x"}"#.utf8),
                                 transportError: "connection lost")
        #expect(r == .failed("上传中断：connection lost"))
        // 无 http 也一样
        #expect(M.classifyUpload(httpStatus: nil, body: nil, transportError: "timeout")
                == .failed("上传中断：timeout"))
    }

    @Test("200 + 合法 job_id → ok")
    func classifyUploadOK() {
        let r = M.classifyUpload(httpStatus: 200,
                                 body: Data(#"{"job_id":"job-abc"}"#.utf8), transportError: nil)
        #expect(r == .ok(jobId: "job-abc"))
    }

    @Test("200 但缺 job_id / 空 job_id / body 非 JSON → failed(服务端未返回 job_id)")
    func classifyUpload200NoJobId() {
        #expect(M.classifyUpload(httpStatus: 200, body: Data(#"{"foo":1}"#.utf8), transportError: nil)
                == .failed("服务端未返回 job_id"))
        #expect(M.classifyUpload(httpStatus: 200, body: Data(#"{"job_id":""}"#.utf8), transportError: nil)
                == .failed("服务端未返回 job_id"))
        #expect(M.classifyUpload(httpStatus: 200, body: Data("not json".utf8), transportError: nil)
                == .failed("服务端未返回 job_id"))
        #expect(M.classifyUpload(httpStatus: 200, body: nil, transportError: nil)
                == .failed("服务端未返回 job_id"))
    }

    @Test("非 200：body 有 error → 优先用其人话；无 error → uploadHTTPMessage 中文兜底")
    func classifyUploadNon200() {
        // 服务端 JSON error 优先透传
        #expect(M.classifyUpload(httpStatus: 413,
                                 body: Data(#"{"error":"文件过大"}"#.utf8), transportError: nil)
                == .failed("文件过大"))
        // body 无 error（nginx HTML 等）→ 按状态码走中文人话兜底
        #expect(M.classifyUpload(httpStatus: 503, body: nil, transportError: nil)
                == .failed("服务器暂时不可用，请稍后重新处理"))
        #expect(M.classifyUpload(httpStatus: nil, body: nil, transportError: nil)
                == .failed("上传失败（服务器无响应）"))
    }

    @Test("uploadHTTPMessage：状态码 → 中文人话映射全表")
    func uploadHTTPMessageTable() {
        #expect(M.uploadHTTPMessage(status: 401) == "服务器拒绝上传（鉴权失败），请检查设置后重试")
        #expect(M.uploadHTTPMessage(status: 403) == "服务器拒绝上传（鉴权失败），请检查设置后重试")
        #expect(M.uploadHTTPMessage(status: 413) == "录音文件过大，服务器拒绝接收，请重新处理或分段后再试")
        #expect(M.uploadHTTPMessage(status: 429) == "请求过于频繁，请稍后重试")
        for c in [500, 502, 503, 504] {
            #expect(M.uploadHTTPMessage(status: c) == "服务器暂时不可用，请稍后重新处理")
        }
        #expect(M.uploadHTTPMessage(status: 418) == "上传失败（HTTP 418）")   // 未特判码 → 带码
        #expect(M.uploadHTTPMessage(status: nil) == "上传失败（服务器无响应）")
    }

    // ============================================================
    // MARK: 2. classifyPoll — GET 轮询分类全表
    // ============================================================

    @Test("404 → expired（不论 jobStatus）")
    func classifyPoll404() {
        #expect(M.classifyPoll(httpStatus: 404, jobStatus: "done", progress: 1, error: nil) == .expired)
        #expect(M.classifyPoll(httpStatus: 404, jobStatus: nil, progress: nil, error: nil) == .expired)
    }

    @Test("非 200 非 404 → retryLater（不改状态）")
    func classifyPollTransientNon200() {
        #expect(M.classifyPoll(httpStatus: 500, jobStatus: nil, progress: nil, error: nil) == .retryLater)
        #expect(M.classifyPoll(httpStatus: 502, jobStatus: "done", progress: nil, error: nil) == .retryLater)
        // 网络瞬断：http == nil → retryLater
        #expect(M.classifyPoll(httpStatus: nil, jobStatus: nil, progress: nil, error: nil) == .retryLater)
    }

    @Test("200 + done → collect")
    func classifyPollDone() {
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "done", progress: 1, error: nil) == .collect)
    }

    @Test("200 + failed → failed（error 经 humanizeJobError；技术串转人话，其余透传）")
    func classifyPollFailed() {
        // ffmpeg/解码类技术串 → 友好中文
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "failed", progress: nil, error: "ffmpeg 解码失败")
                == .failed("音频无法解码（文件可能损坏），请重新处理"))
        // 无法识别的原因 → 原样透传供诊断
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "failed", progress: nil, error: "磁盘写满")
                == .failed("磁盘写满"))
        // 缺 error → 兜底文案
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "failed", progress: nil, error: nil)
                == .failed("服务器转写失败，请重新处理"))
    }

    @Test("humanizeJobError：技术串关键字命中转人话；空/nil 兜底；其余透传")
    func humanizeJobErrorTable() {
        let decodeMsg = "音频无法解码（文件可能损坏），请重新处理"
        for tech in ["ffmpeg exited 1", "decode error", "Invalid data found",
                     "missing moov atom", "unsupported codec"] {
            #expect(M.humanizeJobError(tech) == decodeMsg, "应命中: \(tech)")
        }
        #expect(M.humanizeJobError(nil) == "服务器转写失败，请重新处理")
        #expect(M.humanizeJobError("   ") == "服务器转写失败，请重新处理")   // 空白视同缺失
        #expect(M.humanizeJobError("模型超时") == "模型超时")               // 非技术串透传
    }

    @Test("200 + queued/processing → keepPolling（progress 缺→0）")
    func classifyPollInProgress() {
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "processing", progress: 0.42, error: nil)
                == .keepPolling(progress: 0.42))
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "queued", progress: nil, error: nil)
                == .keepPolling(progress: 0))
    }

    @Test("200 + 未知/nil status（total_seconds=null 初期）→ retryLater（等价继续等）")
    func classifyPollUnknownStatus() {
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: nil, progress: nil, error: nil) == .retryLater)
        #expect(M.classifyPoll(httpStatus: 200, jobStatus: "weird", progress: nil, error: nil) == .retryLater)
    }

    // ============================================================
    // MARK: 3. segments(fromJob:) — 段映射
    // ============================================================

    @Test("空 job segments → 空（空-done 护栏的纯判据）")
    func segmentsEmpty() {
        #expect(M.segments(fromJob: []).isEmpty)
    }

    @Test("index 从 0 连续重排；speaker 恒 nil；绝对时间戳原样保留")
    func segmentsMapping() {
        let raw = [
            AsrJobSegment(start: 0, end: 3.5, text: "第一句"),
            AsrJobSegment(start: 3.5, end: 8, text: "第二句"),
            AsrJobSegment(start: 100.25, end: 105.5, text: "很后面的一句"),
        ]
        let out = M.segments(fromJob: raw)
        #expect(out.count == 3)
        #expect(out.map(\.index) == [0, 1, 2])            // 0 连续（无视原顺序/稀疏）
        #expect(out.allSatisfy { $0.speaker == nil })     // job 无说话人
        #expect(out[0].startTime == 0 && out[0].endTime == 3.5)
        #expect(out[2].startTime == 100.25 && out[2].endTime == 105.5)  // 绝对时间，未平移
        #expect(out.map(\.text) == ["第一句", "第二句", "很后面的一句"])
    }

    // ============================================================
    // MARK: 4. canComplete — 终态判据真值表
    // ============================================================

    @Test("canComplete = coverage && summary（四象限）")
    func canCompleteTruthTable() {
        #expect(M.canComplete(coverageComplete: true,  hasSummary: true)  == true)
        #expect(M.canComplete(coverageComplete: true,  hasSummary: false) == false)
        #expect(M.canComplete(coverageComplete: false, hasSummary: true)  == false)
        #expect(M.canComplete(coverageComplete: false, hasSummary: false) == false)
    }

    // ============================================================
    // MARK: 5. errorMessage(fromBody:) — 错误提取
    // ============================================================

    @Test("{\"error\":\"...\"} → 人话；非 JSON / 缺 key / nil → nil")
    func errorMessageExtraction() {
        #expect(M.errorMessage(fromBody: Data(#"{"error":"炸了"}"#.utf8)) == "炸了")
        #expect(M.errorMessage(fromBody: Data(#"{"detail":"炸了"}"#.utf8)) == nil)
        #expect(M.errorMessage(fromBody: Data("plain text".utf8)) == nil)
        #expect(M.errorMessage(fromBody: nil) == nil)
        // error 非字符串（类型不符）→ nil
        #expect(M.errorMessage(fromBody: Data(#"{"error":42}"#.utf8)) == nil)
    }

    // ============================================================
    // MARK: 6. parsePollBody — state.json 解析
    // ============================================================

    @Test("完整 body：status/progress/error/segments 全解")
    func parsePollBodyFull() {
        let body = Data(#"""
        {"status":"processing","progress":0.5,"error":null,
         "segments":[{"start":0,"end":2.5,"text":"a"},{"start":2.5,"end":4,"text":"b"}]}
        """#.utf8)
        let snap = M.parsePollBody(body)
        #expect(snap.status == "processing")
        #expect(snap.progress == 0.5)
        #expect(snap.error == nil)
        #expect(snap.segments == [
            AsrJobSegment(start: 0, end: 2.5, text: "a"),
            AsrJobSegment(start: 2.5, end: 4, text: "b"),
        ])
    }

    @Test("nil data / 非 JSON → 全 nil 空快照")
    func parsePollBodyGarbage() {
        let empty = AsrJobPollSnapshot(status: nil, progress: nil, error: nil, segments: [])
        #expect(M.parsePollBody(nil) == empty)
        #expect(M.parsePollBody(Data("<<not json>>".utf8)) == empty)
    }

    @Test("字段缺失/类型不符宽容降级：progress 缺→nil；段字段缺→0/空字符串")
    func parsePollBodyLenient() {
        let body = Data(#"""
        {"status":"done","segments":[{"start":5},{"text":"仅文本"}]}
        """#.utf8)
        let snap = M.parsePollBody(body)
        #expect(snap.status == "done")
        #expect(snap.progress == nil)
        #expect(snap.error == nil)
        // 段字段缺失：start/end 缺 → 0；text 缺 → ""
        #expect(snap.segments == [
            AsrJobSegment(start: 5, end: 0, text: ""),
            AsrJobSegment(start: 0, end: 0, text: "仅文本"),
        ])
    }

    @Test("segments 为 done 但空数组 → 空段（配合 collect 侧空-done 护栏）")
    func parsePollBodyDoneEmptySegments() {
        let snap = M.parsePollBody(Data(#"{"status":"done","segments":[]}"#.utf8))
        #expect(snap.status == "done")
        #expect(snap.segments.isEmpty)
    }

    // ============================================================
    // MARK: 7. AsrJobRef — Codable roundtrip + 旧 JSON 兼容 + isInFlight
    // ============================================================

    @Test("AsrJobRef 往返：所有字段一致")
    func asrJobRefRoundtrip() throws {
        var ref = AsrJobRef(endpoint: "https://asr.example/v1", phase: .processing,
                            submittedAt: Date(timeIntervalSince1970: 1_700_000_000))
        ref.jobId = "job-xyz"
        ref.uploadProgress = 1
        ref.jobProgress = 0.7
        ref.error = nil
        let data = try JSONEncoder().encode(ref)
        let back = try JSONDecoder().decode(AsrJobRef.self, from: data)
        #expect(back == ref)
    }

    @Test("旧 JSON 缺可选字段 → 默认值兜底（endpoint→defaultBaseURL / phase→failed / 进度→0）")
    func asrJobRefLegacyDefaults() throws {
        // 只给 submittedAt（其余全缺）——模拟极简/损坏的历史记录
        let json = Data(#"{"submittedAt": 700000000}"#.utf8)
        let ref = try JSONDecoder().decode(AsrJobRef.self, from: json)
        #expect(ref.jobId == nil)
        #expect(ref.endpoint == ASRService.defaultBaseURL)   // 缺 endpoint → 回落默认
        #expect(ref.phase == .failed)                        // 缺 phase → 保守判失败
        #expect(ref.uploadProgress == 0)
        #expect(ref.jobProgress == 0)
        #expect(ref.error == nil)
    }

    @Test("完全空对象 {} 也能解出（submittedAt 缺→ now，不崩）")
    func asrJobRefEmptyObject() throws {
        let ref = try JSONDecoder().decode(AsrJobRef.self, from: Data("{}".utf8))
        #expect(ref.phase == .failed)
        #expect(ref.endpoint == ASRService.defaultBaseURL)
    }

    @Test("isInFlight：uploading/uploaded/processing/collected → true；failed → false")
    func asrJobRefIsInFlight() {
        func ref(_ p: AsrJobRef.Phase) -> AsrJobRef {
            var r = AsrJobRef(endpoint: "e"); r.phase = p; return r
        }
        #expect(ref(.uploading).isInFlight)
        #expect(ref(.uploaded).isInFlight)
        #expect(ref(.processing).isInFlight)
        #expect(ref(.collected).isInFlight)
        #expect(!ref(.failed).isInFlight)
    }

    // ============================================================
    // MARK: 8. Meeting Codable — 无 asrJob 旧 JSON 兼容 + 带 asrJob 往返
    // ============================================================

    /// 存储层用的 encoder/decoder（iso8601 date），镜像 MeetingStorage。
    private func meetingEncoder() -> JSONEncoder {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }
    private func meetingDecoder() -> JSONDecoder {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }

    @Test("旧 meeting.json（无 asrJob key）解码 → asrJob == nil（字节兼容）")
    func meetingLegacyNoAsrJob() throws {
        let json = Data(#"""
        {"id":"11111111-1111-1111-1111-111111111111","title":"旧会议",
         "createdAt":"2026-01-01T00:00:00Z","duration":120}
        """#.utf8)
        let m = try meetingDecoder().decode(Meeting.self, from: json)
        #expect(m.asrJob == nil)
        #expect(m.status == .completed)   // status 缺 → .completed（既有兼容）
        #expect(m.watchCaptureId == nil)
    }

    @Test("带 asrJob 的 Meeting 往返：asrJob 保真（submittedAt 走 iso8601）")
    func meetingWithAsrJobRoundtrip() throws {
        var m = Meeting(title: "异步会议")
        m.status = .transcribing
        var job = AsrJobRef(endpoint: "https://asr.example/v1", phase: .processing,
                            submittedAt: Date(timeIntervalSince1970: 1_700_000_000))
        job.jobId = "job-777"
        job.jobProgress = 0.3
        m.asrJob = job

        let data = try meetingEncoder().encode(m)
        let back = try meetingDecoder().decode(Meeting.self, from: data)
        #expect(back.asrJob?.jobId == "job-777")
        #expect(back.asrJob?.phase == .processing)
        #expect(back.asrJob?.endpoint == "https://asr.example/v1")
        #expect(back.asrJob?.jobProgress == 0.3)
        #expect(back.asrJob?.submittedAt == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test("asrJob NOT 进 Meeting.==（进度刷新不触发列表 diff）")
    func meetingEqualityIgnoresAsrJob() {
        var a = Meeting(title: "同一会议"); a.status = .transcribing
        var b = a                                   // 复制（同 id/title/status）
        a.asrJob = AsrJobRef(endpoint: "e", phase: .uploading)
        b.asrJob = AsrJobRef(endpoint: "e", phase: .processing)
        #expect(a == b)                             // asrJob 不同但仍相等
    }

    // ============================================================
    // MARK: 9. AsrJobReconciler.pending — 手机 job 选取谓词全表
    // ============================================================

    /// 造一个手机 job 会议（watchCaptureId=nil），可控 phase / jobId / submittedAt / summary。
    private func jobMeeting(phase: AsrJobRef.Phase,
                            jobId: String?,
                            submittedAt: Date = Date(),
                            summary: Bool = false,
                            watch: UUID? = nil) -> Meeting {
        var m = Meeting(title: "t")
        m.watchCaptureId = watch
        var job = AsrJobRef(endpoint: "https://e/v1", phase: phase, submittedAt: submittedAt)
        job.jobId = jobId
        m.asrJob = job
        if summary {
            m.summary = MeetingSummary(overview: "o", keyPoints: [], decisions: [],
                                       actionItems: [], followUps: [],
                                       generatedAt: Date(), model: "m")
        }
        return m
    }

    @Test("手表会议（watchCaptureId != nil）恒不归本 reconciler")
    func pendingRejectsWatchMeeting() {
        let m = jobMeeting(phase: .processing, jobId: "j", watch: UUID())
        #expect(AsrJobReconciler.pending(m) == false)
    }

    @Test("无 asrJob → false")
    func pendingNoJob() {
        var m = Meeting(title: "t")   // asrJob == nil
        m.asrJob = nil
        #expect(AsrJobReconciler.pending(m) == false)
    }

    @Test("uploaded/processing：有 jobId → true（可轮询）；无 jobId → false")
    func pendingPollablePhases() {
        for phase in [AsrJobRef.Phase.uploaded, .processing] {
            #expect(AsrJobReconciler.pending(jobMeeting(phase: phase, jobId: "j")) == true)
            #expect(AsrJobReconciler.pending(jobMeeting(phase: phase, jobId: nil)) == false)
        }
    }

    @Test("collected：无 summary → true（仅剩摘要）；有 summary → false")
    func pendingCollected() {
        #expect(AsrJobReconciler.pending(jobMeeting(phase: .collected, jobId: "j", summary: false)) == true)
        #expect(AsrJobReconciler.pending(jobMeeting(phase: .collected, jobId: "j", summary: true)) == false)
    }

    @Test("uploading 超时兜底：无 jobId 且卡超 30min → true；新近 → false；有 jobId → false")
    func pendingUploadingTimeout() {
        let stale = Date().addingTimeInterval(-(AsrJobReconciler.uploadStallTimeout + 60))
        let fresh = Date().addingTimeInterval(-60)
        // 无 jobId 且过期 → 兜底可推进
        #expect(AsrJobReconciler.pending(
            jobMeeting(phase: .uploading, jobId: nil, submittedAt: stale)) == true)
        // 无 jobId 但新近（background 上传仍在进行）→ 不介入
        #expect(AsrJobReconciler.pending(
            jobMeeting(phase: .uploading, jobId: nil, submittedAt: fresh)) == false)
        // 已有 jobId（上传其实已完成/解析）→ uploading 分支不兜底
        #expect(AsrJobReconciler.pending(
            jobMeeting(phase: .uploading, jobId: "j", submittedAt: stale)) == false)
    }

    @Test("failed 终态 → false（等用户手动重传）")
    func pendingFailed() {
        #expect(AsrJobReconciler.pending(jobMeeting(phase: .failed, jobId: "j")) == false)
        #expect(AsrJobReconciler.pending(jobMeeting(phase: .failed, jobId: nil)) == false)
    }

    // ============================================================
    // MARK: 10. replaceSegments 全量替换语义（纯变换契约）
    // ============================================================
    //
    // MeetingStorage.replaceSegments 本体是磁盘 I/O（updateMeetingResult），无法脱盘直测。
    // 此处锚定其两侧纯语义：
    //   (a) 喂入 = segments(fromJob:) 的纯映射（§3 已证 index 0 连续 / speaker=nil / 绝对时间）；
    //   (b) 施加的变换 = { m.segments = 新段全量替换; m.speakerNames = nil }（清旧段 + 清名映射）。
    // 下面对 Meeting 结构就地施加与 replaceSegments 相同的闭包，验证全量替换 + 幂等，不落盘。

    /// 复刻 `MeetingStorage.replaceSegments` 施加的 in-place 变换（源码闭包：
    /// `m.segments = segments; m.speakerNames = nil`）。
    private func applyReplace(_ segs: [TranscriptSegment], to m: inout Meeting) {
        m.segments = segs
        m.speakerNames = nil
    }

    @Test("全量替换：清空旧段与旧 speakerNames，换为 job 段（speaker=nil）")
    func replaceSegmentsFullReplacement() {
        var m = Meeting(title: "旧会议")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "旧A", speaker: "spk_0"),
            TranscriptSegment(index: 1, startTime: 5, endTime: 9, text: "旧B", speaker: "spk_1"),
            TranscriptSegment(index: 2, startTime: 9, endTime: 12, text: "旧C", speaker: "spk_0"),
        ]
        m.speakerNames = ["spk_0": "张三", "spk_1": "李四"]

        let jobSegs = M.segments(fromJob: [
            AsrJobSegment(start: 0, end: 4, text: "新一"),
            AsrJobSegment(start: 4, end: 7, text: "新二"),
        ])
        applyReplace(jobSegs, to: &m)

        #expect(m.segments.count == 2)                       // 旧 3 段被整体替换为新 2 段（不是叠加）
        #expect(m.segments.map(\.text) == ["新一", "新二"])
        #expect(m.segments.map(\.index) == [0, 1])
        #expect(m.segments.allSatisfy { $0.speaker == nil }) // 说话人清空
        #expect(m.speakerNames == nil)                        // 失效的名映射被清
        #expect(m.hasSpeakerLabels == false)
    }

    @Test("幂等：重复领取同一份 job 段，结果字段级不抖动")
    func replaceSegmentsIdempotent() {
        var m = Meeting(title: "会议")
        let jobSegs = M.segments(fromJob: [
            AsrJobSegment(start: 0, end: 4, text: "一"),
            AsrJobSegment(start: 4, end: 8, text: "二"),
        ])
        applyReplace(jobSegs, to: &m)
        let firstText = m.segments.map(\.text)
        let firstIndex = m.segments.map(\.index)
        let firstTimes = m.segments.map { [$0.startTime, $0.endTime] }

        // 二次领取（同源）——全量替换应产出相同投影
        let jobSegs2 = M.segments(fromJob: [
            AsrJobSegment(start: 0, end: 4, text: "一"),
            AsrJobSegment(start: 4, end: 8, text: "二"),
        ])
        applyReplace(jobSegs2, to: &m)

        #expect(m.segments.count == 2)
        #expect(m.segments.map(\.text) == firstText)
        #expect(m.segments.map(\.index) == firstIndex)
        #expect(m.segments.map { [$0.startTime, $0.endTime] } == firstTimes)
        #expect(m.speakerNames == nil)
    }

    @Test("fullTranscript 由 job 段拼接（无 speaker 前缀）")
    func replaceSegmentsFullTranscript() {
        var m = Meeting(title: "会议")
        applyReplace(M.segments(fromJob: [
            AsrJobSegment(start: 0, end: 4, text: "第一行"),
            AsrJobSegment(start: 4, end: 8, text: "第二行"),
        ]), to: &m)
        #expect(m.fullTranscript == "第一行\n第二行")   // 无 [说话人] 前缀
    }
}
