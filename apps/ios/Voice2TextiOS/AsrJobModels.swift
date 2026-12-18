import Foundation

/// 持久化的异步整段转写 job 引用。挂在 `Meeting` 上作可选字段（nil = 从未走 job 路径）。
/// 每个字段都可选/有默认 → schema 演进继续向后兼容（照抄 `speakerNames`/`watchCaptureId` 先例）。
/// 有意 NOT 进 `Meeting.==`/`hash`：上传进度刷新走 `.meetingDidUpdate`，不触发列表 re-render。
struct AsrJobRef: Codable, Equatable {
    /// 生命周期相位（客户端本地推进，`uploading/uploaded/processing/collected/failed`）。
    enum Phase: String, Codable {
        case uploading   // background 上传进行中（uploadProgress 有意义；jobId 可能仍 nil）
        case uploaded    // 上传完成、已解析 job_id、尚未确认服务端开工（GET 前）
        case processing  // GET 返回 queued|processing（jobProgress 有意义）
        case collected   // GET done、segments 已全量替换落盘、job 已 DELETE；仅剩摘要
        case failed      // 终态失败（error 已上屏；再次上传时清空重来）
    }

    var jobId: String?         // POST 响应前 nil
    var endpoint: String       // 发起上传时快照的 base（含 /v1）；GET/DELETE 一律用它 → 防端点漂移
    var phase: Phase
    var uploadProgress: Double // 0.0...1.0，didSendBodyData 驱动（节流落盘）
    var jobProgress: Double    // 0.0...1.0，GET 的 progress 字段（total_seconds 为 null 时保持 0）
    var submittedAt: Date      // 发起时间——用于 uploading 超时兜底 & 404 宽限判定
    var error: String?         // 失败详情（413/503/ffmpeg/404 过期等）

    enum CodingKeys: String, CodingKey {
        case jobId, endpoint, phase, uploadProgress, jobProgress, submittedAt, error
    }

    init(endpoint: String, phase: Phase = .uploading, submittedAt: Date = Date()) {
        self.jobId = nil
        self.endpoint = endpoint
        self.phase = phase
        self.uploadProgress = 0
        self.jobProgress = 0
        self.submittedAt = submittedAt
        self.error = nil
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        jobId          = try c.decodeIfPresent(String.self, forKey: .jobId)
        endpoint       = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? ASRService.defaultBaseURL
        phase          = try c.decodeIfPresent(Phase.self,  forKey: .phase)  ?? .failed
        uploadProgress = try c.decodeIfPresent(Double.self, forKey: .uploadProgress) ?? 0
        jobProgress    = try c.decodeIfPresent(Double.self, forKey: .jobProgress)    ?? 0
        submittedAt    = try c.decodeIfPresent(Date.self,   forKey: .submittedAt)    ?? Date()
        error          = try c.decodeIfPresent(String.self, forKey: .error)
    }
    // encode 走合成 encoder（无自定义 encode(to:)）——只写 CodingKeys 里的 key。

    /// UI 便利：本 asrJob 是否处于「在途」（禁重复上传、豁免 orphan 时用）。
    var isInFlight: Bool {
        switch phase {
        case .uploading, .uploaded, .processing, .collected: return true
        case .failed: return false
        }
    }
}

// MARK: - AsrJobStatusMapper（纯 static；R3 单测靶；不做任何网络 I/O）

/// 解析出的 job 状态快照（reconciler GET body 解析结果的载体，供分类纯函数消费）。
struct AsrJobPollSnapshot: Equatable {
    var status: String?
    var progress: Double?
    var error: String?
    var segments: [AsrJobSegment]
}

/// job segment 原始形态（{start,end,text}）。绝对时间戳（服务端已加 chunk_offset）。
struct AsrJobSegment: Equatable {
    var start: Double
    var end: Double
    var text: String
}

enum AsrJobStatusMapper {

    // MARK: 上传完成分类

    /// 上传完成分类（didCompleteWithError 后调）：HTTP 状态 + body → 结果。
    enum UploadResult: Equatable {
        case ok(jobId: String)
        case failed(String)
    }

    static func classifyUpload(httpStatus: Int?, body: Data?, transportError: String?) -> UploadResult {
        if let e = transportError { return .failed("上传中断：\(e)") }
        guard httpStatus == 200 else {
            // 优先服务端 JSON error（人话）；否则按状态码给中文人话（413 文件过大 / 503 服务器繁忙 等）。
            // nginx 对 413 常回 HTML（errorMessage 得 nil）→ 走 uploadHTTPMessage 兜底。
            return .failed(errorMessage(fromBody: body) ?? uploadHTTPMessage(status: httpStatus))
        }
        guard let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let id = json["job_id"] as? String, !id.isEmpty
        else { return .failed("服务端未返回 job_id") }
        return .ok(jobId: id)
    }

    /// 上传非-200 的中文人话映射（无服务端 JSON error 时的兜底）。终态失败，用户可手动重传。
    static func uploadHTTPMessage(status: Int?) -> String {
        switch status {
        case 401, 403: return "服务器拒绝上传（鉴权失败），请检查设置后重试"
        case 413:      return "录音文件过大，服务器拒绝接收，请重新处理或分段后再试"
        case 429:      return "请求过于频繁，请稍后重试"
        case 500, 502, 503, 504: return "服务器暂时不可用，请稍后重新处理"
        case .some(let c): return "上传失败（HTTP \(c)）"
        case nil:      return "上传失败（服务器无响应）"
        }
    }

    // MARK: GET 轮询分类

    /// GET 轮询分类：HTTP 状态 + job status → 领取动作。
    enum PollAction: Equatable {
        case keepPolling(progress: Double)   // queued|processing
        case collect                         // done：全量替换 + DELETE + 转 collected
        case failed(String)                  // job failed（带 error）
        case expired                         // 404 = 未知/已删/过期 → 会议回 .failed
        case retryLater                      // 网络瞬断/非 200 非 404 → 下轮再试（不改状态）
    }

    static func classifyPoll(httpStatus: Int?, jobStatus: String?,
                             progress: Double?, error: String?) -> PollAction {
        if httpStatus == 404 { return .expired }
        guard httpStatus == 200 else { return .retryLater }
        switch jobStatus {
        case "done":       return .collect
        case "failed":     return .failed(humanizeJobError(error))
        case "processing", "queued": return .keepPolling(progress: progress ?? 0)
        default:           return .retryLater   // total_seconds=null 初期等价 keepPolling
        }
    }

    /// 服务端 job 失败原因转人话：ffmpeg/解码类技术串 → 友好中文；无法识别则原样透传供诊断。
    static func humanizeJobError(_ raw: String?) -> String {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "服务器转写失败，请重新处理"
        }
        let low = raw.lowercased()
        if low.contains("ffmpeg") || low.contains("decode") || low.contains("invalid data")
            || low.contains("moov") || low.contains("codec") {
            return "音频无法解码（文件可能损坏），请重新处理"
        }
        return raw
    }

    // MARK: 段映射

    /// job segments（{start,end,text}）→ TranscriptSegment。index 从 0 连续，speaker=nil（job 无说话人）。
    /// 时间戳为绝对值（服务端已加 chunk_offset），直接用。纯函数——全量替换落盘的输入。
    static func segments(fromJob raw: [AsrJobSegment]) -> [TranscriptSegment] {
        raw.enumerated().map { i, s in
            TranscriptSegment(index: i, startTime: s.start, endTime: s.end, text: s.text, speaker: nil)
        }
    }

    // MARK: 终态判据

    /// 终态判据（镜像 convergedStatus 的 coverageComplete && hasSummary，但从 .transcribing 出发）。
    /// 只在 collected 相位、摘要落定后调。true → 会议可 flip .completed。
    static func canComplete(coverageComplete: Bool, hasSummary: Bool) -> Bool {
        coverageComplete && hasSummary
    }

    // MARK: 错误提取

    /// 从 {"error":"..."} body 提取人话；非 JSON / 缺 key → nil。
    static func errorMessage(fromBody body: Data?) -> String? {
        guard let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let e = json["error"] as? String else { return nil }
        return e
    }

    // MARK: GET body 解析（纯函数）

    /// 解析 `GET /v1/jobs/{id}` 的 state.json body → 状态快照。字段缺失/类型不符宽容降级为 nil。
    static func parsePollBody(_ data: Data?) -> AsrJobPollSnapshot {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return AsrJobPollSnapshot(status: nil, progress: nil, error: nil, segments: []) }

        let status = json["status"] as? String
        let progress = (json["progress"] as? NSNumber)?.doubleValue
        let error = json["error"] as? String
        var segs: [AsrJobSegment] = []
        if let rawSegs = json["segments"] as? [[String: Any]] {
            for s in rawSegs {
                let start = (s["start"] as? NSNumber)?.doubleValue ?? 0
                let end = (s["end"] as? NSNumber)?.doubleValue ?? 0
                let text = (s["text"] as? String) ?? ""
                segs.append(AsrJobSegment(start: start, end: end, text: text))
            }
        }
        return AsrJobPollSnapshot(status: status, progress: progress, error: error, segments: segs)
    }
}
