import Foundation

class VoiceMemoStorage {
    static let shared = VoiceMemoStorage()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.voice-memo-storage")

    private var memosBaseDir: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("VoiceMemos")
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Directory Management

    private func memoDirectory(for memo: VoiceMemo) -> URL {
        let dir = memosBaseDir.appendingPathComponent(directoryName(for: memo))
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// R3: exposed so `VoiceMemoRecordingSheet` can compute the audio output URL
    /// to pass into the recorder. Creates the directory if needed.
    func audioOutputURL(for memo: VoiceMemo) -> URL {
        memoDirectory(for: memo).appendingPathComponent("audio.wav")
    }

    private func directoryName(for memo: VoiceMemo) -> String {
        memo.directoryName + "_" + memo.id.uuidString.prefix(8)
    }

    private func memoDirectory(for id: UUID) -> URL? {
        let suffix = "_" + id.uuidString.prefix(8)
        guard let contents = try? fileManager.contentsOfDirectory(
            at: memosBaseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return nil }

        return contents.first { $0.lastPathComponent.hasSuffix(String(suffix)) }
    }

    private func metadataURL(for id: UUID) -> URL? {
        memoDirectory(for: id)?.appendingPathComponent("memo.json")
    }

    // MARK: - CRUD

    private func saveMemoUnlocked(_ memo: VoiceMemo) throws {
        let dir = memoDirectory(for: memo)
        let metadataURL = dir.appendingPathComponent("memo.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(memo)
        try data.write(to: metadataURL, options: .atomic)
    }

    private func loadAllMemosUnlocked() -> [VoiceMemo] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: memosBaseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return [] }

        var memos: [VoiceMemo] = []
        for dir in contents {
            let metadataURL = dir.appendingPathComponent("memo.json")
            guard let data = try? Data(contentsOf: metadataURL) else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let memo = try? decoder.decode(VoiceMemo.self, from: data) {
                memos.append(memo)
            }
        }
        return memos.sorted { $0.createdAt > $1.createdAt }
    }

    private func loadMemoUnlocked(id: UUID) -> VoiceMemo? {
        guard let metadataURL = metadataURL(for: id) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: metadataURL) else { return nil }
        return try? decoder.decode(VoiceMemo.self, from: data)
    }

    func saveMemo(_ memo: VoiceMemo) throws {
        try queue.sync {
            try WebDAVLocalDataCoordinator.shared.performWrite {
                try saveMemoUnlocked(memo)
                WebDAVTaskStore.shared.enqueueUploadReconcile()
            }
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        triggerICloudUploadIfReady(memo)
    }

    func loadAllMemos() -> [VoiceMemo] {
        queue.sync {
            loadAllMemosUnlocked()
        }
    }

    func loadMemo(id: UUID) -> VoiceMemo? {
        queue.sync {
            loadMemoUnlocked(id: id)
        }
    }

    func updateMemo(id: UUID, mutate: (inout VoiceMemo) throws -> Void) throws -> VoiceMemo {
        let memo = try queue.sync {
            try WebDAVLocalDataCoordinator.shared.performWrite {
                guard var memo = loadMemoUnlocked(id: id) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                try mutate(&memo)
                try saveMemoUnlocked(memo)
                WebDAVTaskStore.shared.enqueueUploadReconcile()
                return memo
            }
        }
        Task {
            await WebDAVSyncCoordinator.shared.flushPendingWork()
        }
        triggerICloudUploadIfReady(memo)
        return memo
    }

    func deleteMemo(_ memo: VoiceMemo) throws {
        let dirName = directoryName(for: memo)
        let memoID = memo.id
        try queue.sync {
            let remotePath = "voice-memos/\(dirName)"
            try WebDAVLocalDataCoordinator.shared.performWrite {
                WebDAVTaskStore.shared.enqueueDelete(remotePath: remotePath, module: .voiceMemos)
                let dir = memosBaseDir.appendingPathComponent(dirName)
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
            iCloudSyncService.shared.deleteVoiceMemoDirectory(memoID: memoID, directoryName: dirName)
        }
    }

    // MARK: - iCloud upload helper

    /// Fire-and-forget iCloud upload trigger. Skips memos still in flight
    /// (`.recording` / `.transcribing`) to avoid uploading half-written audio.
    private func triggerICloudUploadIfReady(_ memo: VoiceMemo) {
        switch memo.status {
        case .recording, .transcribing:
            return
        default:
            break
        }
        let dir = memoDirectory(for: memo)
        let id = memo.id
        Task { @MainActor in
            iCloudSyncService.shared.uploadVoiceMemoDirectory(dir, memoID: id)
        }
    }

    // MARK: - Audio File Detection

    /// Lightweight check for "does this memo have a real audio file on disk?"
    /// Returns true iff some known audio file exists with size > 0 bytes.
    /// Used by the list view (per-row) and isOrphan; FileManager attribute
    /// lookup is fast enough for typical list sizes.
    func hasAudioFile(for memo: VoiceMemo) -> Bool {
        guard let dir = memoDirectory(for: memo.id) else { return false }
        let candidates = audioFileCandidateURLs(in: dir, memo: memo)
        for url in candidates where fileManager.fileExists(atPath: url.path) {
            let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0 { return true }
        }
        return false
    }

    private func audioFileCandidateURLs(in dir: URL, memo: VoiceMemo) -> [URL] {
        var urls: [URL] = []
        if let name = memo.audioFileName {
            urls.append(dir.appendingPathComponent(name))
        }
        urls.append(dir.appendingPathComponent("audio.caf"))
        urls.append(dir.appendingPathComponent("audio.wav"))
        urls.append(dir.appendingPathComponent("recording.caf"))
        urls.append(dir.appendingPathComponent("recording.wav"))
        // Fallback: any audio extension in the memo dir
        if let extra = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let exts: Set<String> = ["caf", "wav", "m4a", "mp3", "aac"]
            for u in extra where exts.contains(u.pathExtension.lowercased()) {
                if !urls.contains(u) { urls.append(u) }
            }
        }
        return urls
    }

    // MARK: - Orphan Recovery (R2)

    /// Crash-recovery (parallel to MeetingStorage.recoverOrphans):
    /// Any memo whose status is still `.recording` or `.transcribing` and
    /// whose `createdAt` is older than 60 s is treated as an orphan from a
    /// killed session and downgraded to `.failed` so the list shows a
    /// failure badge instead of pretending to still record.
    ///
    /// R3: returns the number of memos demoted; mutually exclusive with
    /// `ActiveRecordingRegistry` (a memo whose ID is currently locked by an
    /// in-flight recording sheet is skipped — defensive guard for the case
    /// where this is called outside startup, e.g. on scenePhase active).
    @discardableResult
    func recoverOrphans() -> Int {
        queue.sync {
            let now = Date()
            var demoted = 0
            for memo in loadAllMemosUnlocked() {
                guard memo.status == .recording || memo.status == .transcribing else { continue }
                guard now.timeIntervalSince(memo.createdAt) > 60 else { continue }
                if ActiveRecordingRegistry.shared.isLocked(memo: memo.id) { continue }
                var fixed = memo
                fixed.status = .failed
                do {
                    try saveMemoUnlocked(fixed)
                    demoted += 1
                } catch {
                    // Silently ignore — next launch will retry.
                }
            }
            if demoted > 0 {
                print("[VoiceMemoStorage.recoverOrphans] demoted \(demoted) memo(s) to .failed")
            }
            return demoted
        }
    }

    // MARK: - Orphan Cleanup (R2)

    /// 启动期 / scenePhase active 调用：清理空白 placeholder 草稿。
    /// 满足以下全部条件才删：
    ///   1. rawTranscript 去空白后为空
    ///   2. organizedContent 为 nil 或空
    ///   3. tags 为 nil 或空
    ///   4. createdAt 距今 > 60s（隔离正在录音的活跃 placeholder）
    ///   5. 无音频文件 OR 音频文件 size == 0
    ///   6. status != .recording / .transcribing（互斥保护，结合 recoverOrphans）
    ///   7. ID 未被 ActiveRecordingRegistry 锁定（process-wide in-flight 保护）
    func cleanupOrphans() {
        let candidates: [VoiceMemo] = queue.sync {
            loadAllMemosUnlocked().filter { isOrphan($0) }
        }
        var removed = 0
        for memo in candidates {
            do {
                try deleteMemo(memo)
                removed += 1
            } catch {
                // 静默忽略——下次启动会再扫
            }
        }
        if removed > 0 {
            print("[VoiceMemoStorage.cleanupOrphans] removed \(removed) orphan memo(s)")
        }
    }

    private func isOrphan(_ memo: VoiceMemo) -> Bool {
        let raw = memo.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.isEmpty else { return false }

        let org = (memo.organizedContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard org.isEmpty else { return false }

        guard (memo.tags ?? []).isEmpty else { return false }

        // 时间窗口：避免清掉刚刚 onAppear 但还没拿到 audioFile 的 placeholder
        guard Date().timeIntervalSince(memo.createdAt) > 60 else { return false }

        // 互斥：录音 / 转写中状态不删
        if memo.status == .recording || memo.status == .transcribing { return false }

        // 互斥：进程内活跃录音的 ID 跳过（即使 status 字段写错或还没写入，
        // 只要 sheet 还活着就保护它）。ActiveRecordingRegistry 是线程安全的。
        if ActiveRecordingRegistry.shared.isLocked(memo: memo.id) { return false }

        // 检查音频文件：只要存在 size > 0 的音频就保留。
        if let dir = memoDirectory(for: memo.id) {
            for url in audioFileCandidateURLs(in: dir, memo: memo)
                where fileManager.fileExists(atPath: url.path) {
                let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                if size > 0 { return false }
            }
        }

        return true
    }

    // MARK: - Storage Stats

    func totalStorageFormatted() -> String {
        queue.sync {
            guard let enumerator = fileManager.enumerator(
                at: memosBaseDir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: .skipsHiddenFiles
            ) else { return "0 bytes" }

            var total: Int64 = 0
            while let url = enumerator.nextObject() as? URL {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                total += Int64(size)
            }
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return formatter.string(fromByteCount: total)
        }
    }
}
