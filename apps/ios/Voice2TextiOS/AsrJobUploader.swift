import Foundation
#if os(iOS)
import UIKit
import os.log

/// R2: background URLSession 封装，**只管上传**整段音频到 `POST /v1/jobs`。
/// 上传是唯一「熄屏/退出必须续传」的环节（分钟级、几十 MB），交给
/// `URLSessionConfiguration.background`（nsurlsessiond 守护，进程死照传）。
/// GET 轮询 / DELETE 走前台 `URLSession.shared`（见 AsrJobReconciler）。
final class AsrJobUploader: NSObject {
    static let shared = AsrJobUploader()
    static let sessionIdentifier = "com.example.lingnanvoice.ios.asrJobUpload"

    /// 后台上传临时 body 文件名（与音频同目录）。
    static let bodyFileName = "asr_upload_body.multipart"

    /// AppDelegate 存入的系统完成 handler（后台事件全部处理完后调，通知系统可安全挂起）。
    var backgroundCompletionHandler: (() -> Void)?

    /// per-task 累积响应体（background upload 的 job_id JSON 经 dataTask delegate 分片到达）。
    /// key = task.taskIdentifier；rejoin 后系统重放 didReceive→didComplete，字典自然重建。
    private var responseBuffers: [Int: Data] = [:]
    private let bufLock = NSLock()

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "AsrJobUpload")

    /// 单例 background session。lazy → 首次 access（App.init 的 activate() 或 AppDelegate 回调）
    /// 即用同一 identifier 重建，系统把在途/已完成 task 的回调重放给本 delegate。
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        cfg.isDiscretionary = false            // 用户主动发起，别拖延
        cfg.sessionSendsLaunchEvents = true    // app 被杀后完成时唤醒
        cfg.allowsCellularAccess = true
        cfg.timeoutIntervalForResource = 24 * 3600  // 大文件慢网给足续传窗口
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    /// 启动路径调用（App.init）——强制 lazy 求值以 rejoin 会话、认领在途上传。幂等。
    func activate() { _ = session }

    /// 冷启 rejoin 对账（INT-P2-3）：getAllTasks 比对「卡 .uploading 的会议 vs 活 task」，
    /// 无对应活 task 即尽快判失败（不必等 30min uploadStallTimeout）。
    /// **绝不在此重新发起上传**（不重复建 job）——仅 surface 失败供用户手动重传，杜绝重复 POST。
    /// 由 App.init 调用；但 App.init 在「系统后台唤醒投递上传完成事件」时也会跑一遍，此刻磁盘上
    /// 该会议可能仍是 .uploading/jobId==nil（didComplete 的 persist(.ok) 尚未落盘），且已完成的
    /// task 不在 getAllTasks 返回集 → 单看快照会误判失败。**权威护栏是 mutate 闭包内的相位复检**
    /// （读最新落盘态），两种执行序都收敛正确；60s 短宽限只是再降低 getAllTasks 枚举早于系统恢复
    /// 在途 task 的时序 race 概率。
    func reconcileInFlightUploads() {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            let liveIDs = Set(tasks.compactMap { $0.taskDescription })
            let now = Date()
            let stalled = MeetingStorage.shared.loadAllMeetings().filter { m in
                guard let job = m.asrJob, job.phase == .uploading, job.jobId == nil else { return false }
                guard !liveIDs.contains(m.id.uuidString) else { return false }  // 活 task 仍在 → 系统续传
                return now.timeIntervalSince(job.submittedAt) > 60              // 短宽限防枚举时序误判
            }
            guard !stalled.isEmpty else { return }
            self.log.notice("rejoin: \(stalled.count) uploading meeting(s) have no live task → 判失败")
            Task { @MainActor in
                for m in stalled {
                    MeetingStorage.shared.updateMeeting(id: m.id) {
                        // P1-1 竞态复检（TOCTOU）：读磁盘快照与本闭包写入之间，didComplete 的
                        // persistUploadOutcome(.ok) 可能已抢先把该会议推进为 .uploaded + jobId 非空。
                        // updateMeeting 的 mutate 闭包读的是**最新落盘态** → 在此复检谓词：仍卡
                        // .uploading 且 jobId==nil 才判失败，否则放弃（成功上传不被误覆盖）。
                        // 两种执行序均收敛正确：persist 先跑 → guard 拦住；本闭包先跑 → persist
                        // 随后无条件写 .uploaded 纠正。
                        guard $0.asrJob?.phase == .uploading, $0.asrJob?.jobId == nil else { return }
                        $0.status = .failed
                        $0.asrJob?.phase = .failed
                        $0.asrJob?.error = "上传未完成（应用重启后未找到上传任务），请重新处理"
                    }
                    NotificationCenter.default.post(name: .meetingDidUpdate, object: m.id)
                }
            }
        }
    }

    /// 取消某会议在途的上传 task（用户点「取消上传」/删除会议时）。best-effort：按 taskDescription 匹配。
    func cancelUpload(meetingID: UUID) {
        let target = meetingID.uuidString
        session.getAllTasks { tasks in
            for t in tasks where t.taskDescription == target { t.cancel() }
        }
    }

    // MARK: - 发起上传

    /// 为一个会议发起整段上传。构造 multipart body 落盘 → uploadTask(fromFile:) → resume。
    /// 调用前 caller 已把 meeting.asrJob 置为 .uploading 并落盘（幂等去重锚点）。
    func startUpload(meetingID: UUID, audioURL: URL, model: String, context: String?) throws {
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try Self.buildMultipartBodyFile(
            audioURL: audioURL, model: model, context: context, boundary: boundary,
            into: audioURL.deletingLastPathComponent())   // <meetingDir>/asr_upload_body.multipart

        var req = URLRequest(url: ASRService.jobsCreateURL(base: ASRService.resolveBaseURL()))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        APIAuth.authorize(&req, override: SharedDefaults.shared.apiAuthToken)  // header 随 request 持久化

        let task = session.uploadTask(with: req, fromFile: bodyURL)   // background 只能 fromFile
        task.taskDescription = meetingID.uuidString                  // 跨重启把 task 关联回会议
        task.resume()
        log.notice("upload started meeting=\(meetingID.uuidString, privacy: .public)")
    }

    // MARK: - multipart body 落盘（纯函数，R3 单测靶）

    /// 把 [--boundary / file / model / context] 流式拼成 multipart 文件写盘，返回 URL。
    /// 逐字段 append 到 FileHandle（不把整音频读进内存——2h WAV 可达 230MB）。
    static func buildMultipartBodyFile(audioURL: URL, model: String, context: String?,
                                       boundary: String, into dir: URL) throws -> URL {
        let bodyURL = dir.appendingPathComponent(bodyFileName)
        let fm = FileManager.default
        if fm.fileExists(atPath: bodyURL.path) { try? fm.removeItem(at: bodyURL) }
        fm.createFile(atPath: bodyURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bodyURL)
        defer { try? handle.close() }

        func write(_ s: String) throws {
            if let d = s.data(using: .utf8) { try handle.write(contentsOf: d) }
        }

        let filename = audioURL.lastPathComponent.isEmpty ? "audio.caf" : audioURL.lastPathComponent
        // file 段（流式读音频）
        try write("--\(boundary)\r\n")
        try write("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        try write("Content-Type: application/octet-stream\r\n\r\n")
        let audioHandle = try FileHandle(forReadingFrom: audioURL)
        while true {
            let chunk = audioHandle.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
        }
        try? audioHandle.close()
        try write("\r\n")
        // model 段
        try write("--\(boundary)\r\n")
        try write("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        try write("\(model)\r\n")
        // context 段（仅非空时）
        if let context, !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try write("--\(boundary)\r\n")
            try write("Content-Disposition: form-data; name=\"context\"\r\n\r\n")
            try write("\(context)\r\n")
        }
        // 结尾 boundary
        try write("--\(boundary)--\r\n")
        return bodyURL
    }

    // MARK: - 落盘（MainActor，供 delegate 回调 hop）

    @MainActor
    static func persistUploadProgress(meetingID: UUID, progress: Double) {
        // 节流：仅整百分点变化时写盘 + post 通知，避免高频磁盘写与列表抖动。
        let clamped = max(0, min(1, progress))
        guard let m = MeetingStorage.shared.loadMeeting(id: meetingID), let job = m.asrJob,
              job.phase == .uploading else { return }
        let oldPct = Int((job.uploadProgress * 100).rounded())
        let newPct = Int((clamped * 100).rounded())
        guard newPct != oldPct else { return }
        MeetingStorage.shared.updateMeeting(id: meetingID) { $0.asrJob?.uploadProgress = clamped }
        NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingID)
    }

    @MainActor
    static func persistUploadOutcome(meetingID: UUID, result: AsrJobStatusMapper.UploadResult) {
        switch result {
        case .ok(let jobId):
            MeetingStorage.shared.updateMeeting(id: meetingID) {
                $0.asrJob?.jobId = jobId
                $0.asrJob?.phase = .uploaded
                $0.asrJob?.uploadProgress = 1
                $0.asrJob?.error = nil
                // 404 宽限重锚（P2-2）：submittedAt 原为上传**开始**时刻，大文件慢传可能就 >5min，
                // 首次 GET 撞「服务端刚建 job、state.json 未 flush」的 404 时宽限窗已过 → 冤判过期。
                // job_id 落定即把锚点重置为「job 创建时刻」，宽限窗从此刻起算才正确。
                $0.asrJob?.submittedAt = Date()
            }
        case .failed(let msg):
            MeetingStorage.shared.updateMeeting(id: meetingID) {
                $0.status = .failed
                $0.asrJob?.phase = .failed
                $0.asrJob?.error = msg
            }
        }
        NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingID)
    }

    @MainActor
    static func cleanupBodyFile(meetingID: UUID) {
        guard let m = MeetingStorage.shared.loadMeeting(id: meetingID) else { return }
        let dir = MeetingStorage.shared.meetingDirectory(for: m)
        let bodyURL = dir.appendingPathComponent(bodyFileName)
        try? FileManager.default.removeItem(at: bodyURL)
    }
}

// MARK: - Delegate

extension AsrJobUploader: URLSessionDataDelegate {

    // 上传进度 → asrJob.uploadProgress（节流落盘在 persistUploadProgress 内部）
    func urlSession(_ s: URLSession, task: URLSessionTask,
                    didSendBodyData sent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend expected: Int64) {
        guard expected > 0, let mid = meetingID(task) else { return }
        let p = Double(totalBytesSent) / Double(expected)
        Task { @MainActor in AsrJobUploader.persistUploadProgress(meetingID: mid, progress: p) }
    }

    // 响应体分片累积（job_id JSON）
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bufLock.lock()
        responseBuffers[dataTask.taskIdentifier, default: Data()].append(data)
        bufLock.unlock()
    }

    // 完成：解析 job_id → asrJob.phase=.uploaded/.failed；清理 body 文件；踢一次 reconcile。
    // 断网自动重试契约：background session（timeoutIntervalForResource=24h）对瞬态网络中断由
    // nsurlsessiond **内部续传**，本回调仅在最终成败时触发一次 → 此处的 transportError 即终态失败，
    // 判 .failed 正确、不会与系统续传打架。且**绝不在此重新发起上传**（不重复建 job）——重传只经
    // 用户显式 retryJobUpload（先清 asrJob）；rejoin 对账也只判失败不重传。
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError err: Error?) {
        bufLock.lock()
        let body = responseBuffers.removeValue(forKey: task.taskIdentifier)
        bufLock.unlock()
        guard let mid = meetingID(task) else { return }
        let http = (task.response as? HTTPURLResponse)?.statusCode
        let result = AsrJobStatusMapper.classifyUpload(
            httpStatus: http, body: body, transportError: err?.localizedDescription)
        Task { @MainActor in
            AsrJobUploader.persistUploadOutcome(meetingID: mid, result: result)
            AsrJobUploader.cleanupBodyFile(meetingID: mid)
            // 上传成功即尝试领取（app 若被唤醒，reconcile 一轮）；GET 轮询走前台/后台 reconciler。
            if case .ok = result { await AsrJobReconciler.shared.reconcile() }
        }
    }

    // 后台事件全部回放完 → 调系统 completionHandler（AppDelegate 存的那个）。
    // ⚠️ 顺序契约（load-bearing，P2-4）：本 handler 必须**晚于** persistUploadOutcome 的落盘。
    // didComplete 先于 didFinishEvents 触发 → 二者的 `Task { @MainActor }` 按 FIFO 入队 →
    // job_id 先落盘、再告知系统「可挂起」。若有人把 handler 改成同步调用或调整回调结构，会踩
    // 「持久化前告诉系统 done → 系统不再重放 → job_id 永久丢失」窗口。改此处务必保持 outcome 先落盘。
    func urlSessionDidFinishEvents(forBackgroundURLSession s: URLSession) {
        Task { @MainActor in
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }

    private func meetingID(_ task: URLSessionTask) -> UUID? {
        task.taskDescription.flatMap(UUID.init)
    }
}
#endif
