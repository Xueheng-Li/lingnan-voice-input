import Foundation

class MeetingStorage {
    static let shared = MeetingStorage()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.meeting-storage")

    private var meetingsBaseDir: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Meetings")
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Directory Management

    func meetingDirectory(for meeting: Meeting) -> URL {
        let dir = meetingsBaseDir.appendingPathComponent(directoryName(for: meeting))
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func directoryName(for meeting: Meeting) -> String {
        meeting.directoryName + "_" + meeting.id.uuidString.prefix(8)
    }

    func audioFileURL(for meeting: Meeting) -> URL? {
        let dir = meetingDirectory(for: meeting)

        // If meeting has explicit audio file name, try that first
        if let audioFileName = meeting.audioFileName {
            let url = dir.appendingPathComponent(audioFileName)
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }

        // Try CAF (new AAC format) first, then WAV (legacy)
        let cafURL = dir.appendingPathComponent("recording.caf")
        if fileManager.fileExists(atPath: cafURL.path) {
            return cafURL
        }

        let wavURL = dir.appendingPathComponent("recording.wav")
        if fileManager.fileExists(atPath: wavURL.path) {
            return wavURL
        }

        return nil
    }

    func recordingFileURL(for meeting: Meeting) -> URL {
        let dir = meetingDirectory(for: meeting)
        // Prefer existing file format
        let cafURL = dir.appendingPathComponent("recording.caf")
        if fileManager.fileExists(atPath: cafURL.path) {
            return cafURL
        }
        return dir.appendingPathComponent("recording.wav")
    }

    // MARK: - Internal (queue-protected) primitives

    private func saveMeetingUnlocked(_ meeting: Meeting) throws {
        try WebDAVLocalDataCoordinator.shared.performWrite {
            let dir = meetingDirectory(for: meeting)
            let metadataURL = dir.appendingPathComponent("meeting.json")
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(meeting)
            try data.write(to: metadataURL, options: .atomic)
            WebDAVTaskStore.shared.enqueueUploadReconcile()
        }
    }

    private func loadAllMeetingsUnlocked() -> [Meeting] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: meetingsBaseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return [] }

        var meetings: [Meeting] = []
        for dir in contents {
            let metadataURL = dir.appendingPathComponent("meeting.json")
            guard let data = try? Data(contentsOf: metadataURL) else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let meeting = try? decoder.decode(Meeting.self, from: data) {
                meetings.append(meeting)
            }
        }
        return meetings.sorted { $0.createdAt > $1.createdAt }
    }

    private func loadMeetingUnlocked(id: UUID) -> Meeting? {
        let suffix = "_" + id.uuidString.prefix(8)
        guard let contents = try? fileManager.contentsOfDirectory(
            at: meetingsBaseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return nil }

        for dir in contents {
            guard dir.lastPathComponent.hasSuffix(suffix) else { continue }
            let metadataURL = dir.appendingPathComponent("meeting.json")
            guard let data = try? Data(contentsOf: metadataURL) else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let meeting = try? decoder.decode(Meeting.self, from: data),
                  meeting.id == id else { continue }
            return meeting
        }
        return nil
    }

    // MARK: - Meeting CRUD (queue-protected, public)

    func saveMeeting(_ meeting: Meeting) throws {
        try queue.sync {
            try saveMeetingUnlocked(meeting)
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        triggerICloudUploadIfReady(meeting)
    }

    func loadAllMeetings() -> [Meeting] {
        queue.sync { loadAllMeetingsUnlocked() }
    }

    func loadMeeting(id: UUID) -> Meeting? {
        queue.sync { loadMeetingUnlocked(id: id) }
    }

    func meetingExists(id: UUID) -> Bool {
        queue.sync {
            let suffix = "_" + id.uuidString.prefix(8)
            guard let contents = try? fileManager.contentsOfDirectory(
                at: meetingsBaseDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: .skipsHiddenFiles
            ) else { return false }
            return contents.contains { $0.lastPathComponent.hasSuffix(suffix) }
        }
    }

    /// Apply an in-place mutation to the meeting on disk and atomically write it back.
    /// Used for incremental auto-save during recording/transcribing.
    func updateMeeting(id: UUID, mutate: (inout Meeting) -> Void) {
        var snapshot: Meeting?
        queue.sync {
            guard var meeting = loadMeetingUnlocked(id: id) else { return }
            mutate(&meeting)
            try? saveMeetingUnlocked(meeting)
            snapshot = meeting
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        if let latest = snapshot {
            triggerICloudUploadIfReady(latest)
        }
    }

    /// Outcome of an honest write attempt. Unlike `updateMeeting` (which swallows write errors with
    /// `try?`), this surfaces whether the atomic write actually succeeded so callers (diarization
    /// merge, speaker rename) never show a success state when the disk write silently failed.
    enum UpdateOutcome {
        case written(Meeting)
        case notFound
        case writeFailed(Error)
    }

    /// Like `updateMeeting`, but returns an honest outcome instead of swallowing write errors.
    /// Used by diarization merge + speaker rename (parity with macOS `updateMeetingResult`).
    func updateMeetingResult(id: UUID, mutate: (inout Meeting) -> Void) -> UpdateOutcome {
        var outcome: UpdateOutcome = .notFound
        queue.sync {
            guard var meeting = loadMeetingUnlocked(id: id) else { outcome = .notFound; return }
            mutate(&meeting)
            do {
                try saveMeetingUnlocked(meeting)
                outcome = .written(meeting)
            } catch {
                outcome = .writeFailed(error)
            }
        }
        if case .written(let m) = outcome {
            Task {
                await WebDAVSyncCoordinator.shared.flushPendingWork()
            }
            triggerICloudUploadIfReady(m)
        }
        return outcome
    }

    /// Merge new transcript segments by `index` (dedupe), preserving any existing ones.
    func appendSegments(_ newSegments: [TranscriptSegment], to meetingID: UUID) {
        guard !newSegments.isEmpty else { return }
        queue.sync {
            guard var meeting = loadMeetingUnlocked(id: meetingID) else { return }
            var byIndex = Dictionary(uniqueKeysWithValues: meeting.segments.map { ($0.index, $0) })
            for s in newSegments { byIndex[s.index] = s }
            meeting.segments = byIndex.values.sorted { $0.index < $1.index }
            try? saveMeetingUnlocked(meeting)
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        // iCloud upload intentionally NOT triggered here:
        // appendSegments fires per-chunk during recording/transcribing — uploading the
        // whole meeting directory each chunk is wasteful. The eventual saveMeeting /
        // updateMeeting that flips status to .completed will trigger the upload once.
    }

    /// R2: 全量替换 segments（异步 job 领取用）。清空旧段整体替换——契合「整段重新转写，服务端权威」，
    /// 区别于 `appendSegments` 的同-index-覆盖补尾。job 无说话人 → speaker 归 nil；旧 `speakerNames`
    /// 映射到已失效的 spk_* id，一并清空（可后续重新 diarize）。iOS 无 source 轴，无需处理。
    /// 诚实写盘（`updateMeetingResult`），写失败可被 caller 感知。
    @discardableResult
    func replaceSegments(_ segments: [TranscriptSegment], for id: UUID) -> UpdateOutcome {
        updateMeetingResult(id: id) { m in
            m.segments = segments
            m.speakerNames = nil          // 重转后旧 speaker 名映射失效
        }
    }

    /// Crash-recovery: any meeting whose status is still `.recording` or
    /// `.transcribing` and whose creation is older than 60 s is treated as an
    /// orphan from a killed session and downgraded to `.failed` so it surfaces
    /// in the list with a warning badge instead of pretending to still record.
    func recoverOrphans() {
        queue.sync {
            let now = Date()
            for meeting in loadAllMeetingsUnlocked() {
                guard meeting.status == .recording || meeting.status == .transcribing else { continue }
                guard now.timeIntervalSince(meeting.createdAt) > 60 else { continue }
                // R2: async job 在途/终态会议由 AsrJobReconciler 管辖，绝不降级为 .failed
                // （在途上传的 .transcribing 会议本就无 segments，会中招）。
                if meeting.asrJob != nil { continue }
                // R6 (F2): never reap an in-flight meeting (Watch ingest / live record) — its id is
                // registry-locked across the ingest+ASR window. Parity with VoiceMemoStorage line 232.
                if ActiveRecordingRegistry.shared.isLocked(meeting: meeting.id) { continue }
                var fixed = meeting
                fixed.status = .failed
                try? saveMeetingUnlocked(fixed)
            }
        }
    }

    /// R2 新增：清理空白 Meeting 草稿（无录音、无转写、无摘要、年代久）。
    /// 必须在 `recoverOrphans` 之后调用：被降级为 .failed 但仍有 transcript / audio 的不会被清。
    func cleanupOrphans() {
        let candidates: [Meeting] = queue.sync {
            loadAllMeetingsUnlocked().filter { isOrphan($0) }
        }
        var removed = 0
        for meeting in candidates {
            do {
                try deleteMeeting(meeting)
                removed += 1
            } catch {
                // 静默
            }
        }
        if removed > 0 {
            print("[MeetingStorage.cleanupOrphans] removed \(removed) orphan meeting(s)")
        }
    }

    private func isOrphan(_ meeting: Meeting) -> Bool {
        // R2: 有 job 引用即非孤儿（上传中/待领取，或失败态待用户重试）——删了音频还在但 job 领取无处落盘。
        if meeting.asrJob != nil { return false }
        // 文本要全空
        guard meeting.segments.isEmpty else { return false }
        guard meeting.summary == nil else { return false }
        guard (meeting.tags ?? []).isEmpty else { return false }

        // 不动正在录音 / 转写 / 摘要中的（recoverOrphans 还没跑完时再保险一次）
        if meeting.status == .recording || meeting.status == .transcribing || meeting.status == .summarizing {
            return false
        }

        // 进程内活跃录音 ID 互斥（ActiveRecordingRegistry 线程安全）
        if ActiveRecordingRegistry.shared.isLocked(meeting: meeting.id) { return false }

        // 时间窗口
        guard Date().timeIntervalSince(meeting.createdAt) > 60 else { return false }

        // 音频文件检测：只要存在 size > 0 的音频就保留
        if let url = audioFileURL(for: meeting), fileManager.fileExists(atPath: url.path) {
            let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0 { return false }
        }

        return true
    }

    func deleteMeeting(_ meeting: Meeting) throws {
        let remotePath = "meetings/\(directoryName(for: meeting))"
        let dirName = directoryName(for: meeting)
        let meetingID = meeting.id

        #if os(iOS)
        // 删会议前取消在途整段上传（隐私：nsurlsessiond 不应继续上传「用户刚决定删除」的录音）
        // + best-effort DELETE 服务端 job（避免无人认领的孤儿 job，靠 7 天兜底清）。
        AsrJobUploader.shared.cancelUpload(meetingID: meetingID)
        if let job = meeting.asrJob, let jobId = job.jobId {
            let base = job.endpoint
            Task.detached {
                var req = URLRequest(url: ASRService.jobStatusURL(base: base, jobId: jobId))
                req.httpMethod = "DELETE"
                req.timeoutInterval = 15
                APIAuth.authorize(&req, override: SharedDefaults.shared.apiAuthToken)
                _ = try? await URLSession.shared.data(for: req)
            }
        }
        #endif

        try queue.sync {
            try WebDAVLocalDataCoordinator.shared.performWrite {
                WebDAVTaskStore.shared.enqueueDelete(remotePath: remotePath, module: .meetings)
                let dir = meetingsBaseDir.appendingPathComponent(directoryName(for: meeting))
                do {
                    if fileManager.fileExists(atPath: dir.path) {
                        try fileManager.removeItem(at: dir)
                    }
                } catch {
                    WebDAVTaskStore.shared.removeDelete(remotePath: remotePath)
                    throw error
                }
            }
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        Task { @MainActor in
            iCloudSyncService.shared.deleteMeetingDirectory(meetingID: meetingID, directoryName: dirName)
        }
    }

    // MARK: - iCloud upload helper

    /// Fire-and-forget iCloud upload trigger. Skips meetings still in flight
    /// (`.recording` / `.transcribing`) to avoid uploading half-written audio.
    private func triggerICloudUploadIfReady(_ meeting: Meeting) {
        switch meeting.status {
        case .recording, .transcribing:
            return
        default:
            break
        }
        let dir = meetingDirectory(for: meeting)
        let id = meeting.id
        Task { @MainActor in
            iCloudSyncService.shared.uploadMeetingDirectory(dir, meetingID: id)
        }
    }

    // MARK: - Export

    func exportFiles(for meeting: Meeting) -> [URL] {
        (try? WebDAVLocalDataCoordinator.shared.performWrite {
            var files: [URL] = []
            let dir = meetingDirectory(for: meeting)

            if let audioURL = audioFileURL(for: meeting) {
                files.append(audioURL)
            }

            let transcript = meeting.fullTranscript
            if !transcript.isEmpty {
                let txtURL = dir.appendingPathComponent("transcript.txt")
                try? transcript.write(to: txtURL, atomically: true, encoding: .utf8)
                files.append(txtURL)
            }

            if let summary = meeting.summary {
                var summaryText = "# 会议摘要\n\n"
                summaryText += "## 概述\n\(summary.overview)\n\n"
                summaryText += "## 要点\n"
                for point in summary.keyPoints { summaryText += "- \(point)\n" }
                summaryText += "\n## 决定事项\n"
                for d in summary.decisions { summaryText += "- \(d)\n" }
                summaryText += "\n## 行动项\n"
                for item in summary.actionItems {
                    summaryText += "- \(item.description)"
                    if let a = item.assignee { summaryText += " (负责人: \(a))" }
                    if let d = item.deadline { summaryText += " [截止: \(d)]" }
                    summaryText += "\n"
                }
                if !summary.followUps.isEmpty {
                    summaryText += "\n## 待跟进\n"
                    for f in summary.followUps { summaryText += "- \(f)\n" }
                }
                let summaryURL = dir.appendingPathComponent("summary.md")
                try? summaryText.write(to: summaryURL, atomically: true, encoding: .utf8)
                files.append(summaryURL)
            }

            return files
        }) ?? []
    }

    // MARK: - Storage Stats

    func totalStorageBytes() -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: meetingsBaseDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return 0 }

        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    func totalStorageFormatted() -> String {
        let bytes = totalStorageBytes()
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
