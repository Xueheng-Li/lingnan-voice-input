import Foundation
#if os(iOS)
import os.log

/// R2 async-job reconciler. Mirrors `WatchIngestReconciler` structure. Scans persisted meetings that
/// carry an `asrJob` (phone-recorded, `watchCaptureId == nil`) whose phase still needs advancing,
/// polls `GET /v1/jobs/{id}` on the FOREGROUND `URLSession.shared`, collects `done` results (全量替换
/// segments + speaker=nil), triggers LLM 摘要, flips `.transcribing → .completed`, and DELETEs the job.
///
/// Idempotent (safe to call repeatedly). Never double-collects (phase gate). Never fabricates a broken
/// `.completed` (摘要失败 → stays collected, retried next pass). Honors `ActiveRecordingRegistry` locks
/// and `Task` cancellation. Background uploads are owned by `AsrJobUploader` (nsurlsessiond); this
/// reconciler only polls/collects once a jobId exists, plus an uploading-stall timeout backstop.
actor AsrJobReconciler {

    static let shared = AsrJobReconciler()
    private init() {}

    /// 上传卡死兜底阈值：会议卡 .uploading 超此时长（无 jobId）→ 判上传丢失 → .failed。
    static let uploadStallTimeout: TimeInterval = 30 * 60
    /// GET 404 宽限：距 submittedAt 短于此则视为「服务端刚建 job 尚未可见」，下轮再试；否则判过期。
    static let expiredGrace: TimeInterval = 5 * 60

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "AsrJobReconcile")

    private var inFlight: Set<UUID> = []
    private(set) var isRunning = false

    // MARK: - Selection predicate (pure, nonisolated — scheduler / hasPendingWork reuse)

    /// 手机录制的 job 会议、仍需推进相位。手表会议（watchCaptureId != nil）走逐窗 backfill，此处硬过滤。
    nonisolated static func pending(_ m: Meeting) -> Bool {
        guard m.watchCaptureId == nil else { return false }   // 手表会议不归本 reconciler
        guard let job = m.asrJob else { return false }
        switch job.phase {
        case .uploaded, .processing:
            return job.jobId != nil                            // 可轮询
        case .collected:
            return m.summary == nil                            // 仅剩摘要
        case .uploading:
            // 上传由 background session 托管；仅做超时兜底（无 jobId 且卡太久）。
            return job.jobId == nil
                && Date().timeIntervalSince(job.submittedAt) > Self.uploadStallTimeout
        case .failed:
            return false                                       // 终态，等用户手动重传
        }
    }

    // MARK: - Entry point

    @discardableResult
    func reconcile() async -> Int {
        guard !isRunning else { return 0 }
        isRunning = true
        defer { isRunning = false }

        let jobs = MeetingStorage.shared.loadAllMeetings()
            .filter(Self.pending)
            .sorted { $0.createdAt < $1.createdAt }
        var attempted = 0
        for m in jobs {
            if Task.isCancelled { break }
            guard claim(m.id) else { continue }
            await advance(id: m.id)
            release(m.id)
            attempted += 1
        }
        log.notice("asr-job reconcile pass done: attempted=\(attempted)")
        return attempted
    }

    // MARK: - claim / release

    private func claim(_ id: UUID) -> Bool {
        if inFlight.contains(id) { return false }
        guard ActiveRecordingRegistry.shared.tryRegisterMeeting(id) else { return false }
        inFlight.insert(id)
        return true
    }
    private func release(_ id: UUID) {
        ActiveRecordingRegistry.shared.unregisterMeeting(id)
        inFlight.remove(id)
    }

    // MARK: - Advance one meeting

    private func advance(id: UUID) async {
        guard let m = MeetingStorage.shared.loadMeeting(id: id), let job = m.asrJob else { return }
        switch job.phase {
        case .uploaded, .processing:
            await poll(meeting: m, job: job)
        case .collected:
            await summarize(meeting: m)
        case .uploading:
            // 超时兜底：卡 .uploading 太久且无 jobId → 判上传丢失。
            if job.jobId == nil,
               Date().timeIntervalSince(job.submittedAt) > Self.uploadStallTimeout {
                MeetingStorage.shared.updateMeeting(id: id) {
                    $0.status = .failed
                    $0.asrJob?.phase = .failed
                    $0.asrJob?.error = "上传超时未完成，请重新处理"
                }
                post(id)
            }
        case .failed:
            break
        }
    }

    // MARK: - Poll (GET → classify → collect / keep / fail / expire / retry)

    private func poll(meeting m: Meeting, job: AsrJobRef) async {
        guard let jobId = job.jobId else { return }
        let url = ASRService.jobStatusURL(base: job.endpoint, jobId: jobId)   // 用快照 endpoint
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        APIAuth.authorize(&req, override: SharedDefaults.shared.apiAuthToken)

        let data: Data?
        let http: Int?
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            data = d
            http = (resp as? HTTPURLResponse)?.statusCode
        } catch {
            data = nil
            http = nil   // 网络瞬断 → classifyPoll 判 retryLater
        }
        let parsed = AsrJobStatusMapper.parsePollBody(data)
        switch AsrJobStatusMapper.classifyPoll(httpStatus: http, jobStatus: parsed.status,
                                               progress: parsed.progress, error: parsed.error) {
        case .keepPolling(let p):
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.asrJob?.phase = .processing
                $0.asrJob?.jobProgress = p
            }
            post(m.id)

        case .collect:
            let segs = AsrJobStatusMapper.segments(fromJob: parsed.segments)
            // 空-done 护栏（P2）：done 但零段（schema 漂移/纯静音/嵌套 key 换名）→ 不清既有段、不 DELETE，
            // 下轮再试。避免「replaceSegments([]) 清空 → DELETE → 无处重取」的毁尸灭迹组合。
            guard !segs.isEmpty else {
                log.error("asr-job collect got empty segments id=\(m.id.uuidString, privacy: .public) — 保留 job，下轮重试")
                return
            }
            // 写盘确认成功后才推进 .collected + DELETE（P1）：服务端 job 是唯一副本，落盘前不可删。
            // replaceSegments 走 updateMeetingResult 返回诚实 UpdateOutcome；写失败（磁盘满/atomic 失败）→
            // 保留 job、保持可重试、绝不 DELETE，杜绝「段没落盘却删掉服务端结果」的双丢失。
            guard case .written = MeetingStorage.shared.replaceSegments(segs, for: m.id) else {
                log.error("asr-job collect write failed id=\(m.id.uuidString, privacy: .public) — 保留 job，下轮重试")
                return
            }
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.asrJob?.phase = .collected
                $0.asrJob?.jobProgress = 1
            }
            await deleteJob(base: job.endpoint, jobId: jobId)             // 领取后 DELETE（best-effort）
            post(m.id)
            // 立刻续摘要（重载带新 segments 的会议）
            if let fresh = MeetingStorage.shared.loadMeeting(id: m.id) {
                await summarize(meeting: fresh)
            }

        case .failed(let e):
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.status = .failed
                $0.asrJob?.phase = .failed
                $0.asrJob?.error = e
            }
            post(m.id)

        case .expired:
            // 404 宽限：距 submittedAt 短于阈值 → 服务端刚建、尚未可见 → 下轮再试；否则判过期失败。
            if Date().timeIntervalSince(job.submittedAt) < Self.expiredGrace { return }
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.status = .failed
                $0.asrJob?.phase = .failed
                $0.asrJob?.error = "转写任务已过期（服务器保留期已过），请重新处理"
            }
            post(m.id)

        case .retryLater:
            break   // 不改状态，下轮再试
        }
    }

    // MARK: - Summarize (collected + summary==nil → 摘要 → canComplete → .completed + 清 asrJob)

    private func summarize(meeting m: Meeting) async {
        guard m.asrJob?.phase == .collected, m.summary == nil, !m.segments.isEmpty else { return }

        // LLM 未配置（P2）→ 与普通转写路径对齐：有转写即算完成（summary 留 nil），无条件收敛 .completed
        // 并清 asrJob。否则会永久卡 .collected（summary==nil → pending 恒 true，每轮重试却永远失败）。
        guard LLMService.shared.isConfigured, !m.fullTranscript.isEmpty else {
            MeetingStorage.shared.updateMeeting(id: m.id) {
                $0.status = .completed
                $0.asrJob = nil
            }
            post(m.id)
            log.notice("asr-job meeting completed (no LLM) id=\(m.id.uuidString, privacy: .public)")
            return
        }
        do {
            async let summaryTask = LLMService.shared.summarizeMeeting(
                transcript: m.fullTranscript, hasSpeakerLabels: false)
            async let titleTask = LLMService.shared.generateMeetingTitleAndTags(transcript: m.fullTranscript)
            let summary = try await summaryTask
            let tt = try? await titleTask
            // job = 整文件服务端权威转写；服务端 status==done 本身就是「转完」的权威。client 端 coverage
            // 数学（尾静音距 duration >5s 即 false）是为逐窗分块路径设计的，对整文件 job 不适用且是
            // foot-gun（手机会议尾静音常触发）→ 摘要成功即无条件收敛，杜绝「摘要已写却卡 .transcribing
            // 且详情页无动作」的死锁。
            MeetingStorage.shared.updateMeeting(id: m.id) { meeting in
                meeting.summary = summary
                if let tt, !tt.title.isEmpty { meeting.title = tt.title }
                if let tt, !tt.tags.isEmpty  { meeting.tags  = tt.tags }
                meeting.status = .completed
                meeting.asrJob = nil          // ← 生命周期终点：清引用（列表回归普通 completed）
            }
            post(m.id)
            log.notice("asr-job meeting completed id=\(m.id.uuidString, privacy: .public)")
        } catch {
            log.error("asr-job summarize failed id=\(m.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return   // 摘要失败 → 留 collected，下轮再试（segments 已安全落盘）
        }
    }

    // MARK: - DELETE job (best-effort)

    private func deleteJob(base: String, jobId: String) async {
        let url = ASRService.jobStatusURL(base: base, jobId: jobId)
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.timeoutInterval = 15
        APIAuth.authorize(&req, override: SharedDefaults.shared.apiAuthToken)
        _ = try? await URLSession.shared.data(for: req)   // 失败无妨（7 天服务端兜底清理）
    }

    // MARK: - Notify

    private func post(_ id: UUID) {
        NotificationCenter.default.post(name: .meetingDidUpdate, object: id)
    }

    // MARK: - Scheduler predicate

    /// 廉价谓词（storage-only，无网络）：是否有待推进的 async-job 会议。
    nonisolated func hasPendingWork() -> Bool {
        MeetingStorage.shared.loadAllMeetings().contains(where: Self.pending)
    }
}
#endif
