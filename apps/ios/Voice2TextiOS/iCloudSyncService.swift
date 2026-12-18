import Foundation
import Combine

/// Aggregated counters for a manual download+merge operation.
/// Codable kept for future telemetry; current use is Equatable for view-model `onChange`.
struct MergeResult: Equatable, Codable, Sendable {
    var addedMeetings: Int = 0
    var skippedMeetings: Int = 0
    var addedMemos: Int = 0
    var skippedMemos: Int = 0
    var addedDictation: Int = 0
    var skippedDictation: Int = 0

    var totalAdded: Int   { addedMeetings + addedMemos + addedDictation }
    var totalSkipped: Int { skippedMeetings + skippedMemos + skippedDictation }
}

/// Top-level state machine for the manual sync button on Settings.
enum iCloudSyncState: Equatable {
    case idle
    case syncing
    case done(MergeResult)
    case failed(String)
}

/// State machine for the one-shot "push all local data to iCloud" button.
enum PushAllState: Equatable {
    case idle
    case running(scanned: Int, total: Int)   // total may be 0 when unknown; scanned grows live
    case done(pushed: Int)
    case failed(String)
}

/// iCloud Drive sync service for Meeting / VoiceMemo / DictationHistory.
///
/// iter-1 scope: foundation + Meeting **upload only** (one-way local → iCloud).
/// VoiceMemo / DictationHistory APIs are stubs; download/merge is iter-2.
///
/// Threading model:
/// - `@MainActor` for state (`availability` is `@Published`) so SwiftUI can observe.
/// - All ubiquity container probing and `NSFileCoordinator` IO is dispatched off-main
///   via `Task.detached(priority: .utility)` and a private `actor iCloudIOActor`.
@MainActor
final class iCloudSyncService: ObservableObject {

    static let shared = iCloudSyncService()

    enum Availability: Equatable {
        case unknown
        case bootstrapping
        case available(URL)                       // ubiquity Documents URL
        case accountUnavailable
        case containerUnavailable(reason: String)

        static func == (lhs: Availability, rhs: Availability) -> Bool {
            switch (lhs, rhs) {
            case (.unknown, .unknown),
                 (.bootstrapping, .bootstrapping),
                 (.accountUnavailable, .accountUnavailable):
                return true
            case let (.available(a), .available(b)):
                return a == b
            case let (.containerUnavailable(a), .containerUnavailable(b)):
                return a == b
            default:
                return false
            }
        }
    }

    @Published private(set) var availability: Availability = .unknown
    @Published private(set) var syncState: iCloudSyncState = .idle
    @Published private(set) var pushAllState: PushAllState = .idle

    // MARK: - UI-observable metadata
    @Published private(set) var usedBytes: Int64? = nil          // nil = 计算中 / 未知
    @Published private(set) var lastSyncedAt: Date? = nil         // nil = 从未同步
    @Published private(set) var lastErrorMessage: String? = nil   // nil = 上次成功

    private static let kLastSyncedAt = "iCloudLastSyncedAt"
    private static let kLastErrorMessage = "iCloudLastErrorMessage"
    private static let kAutoSyncEnabled = "iCloudAutoSyncEnabled"

    /// 是否启用 iCloud 自动同步（NSMetadataQuery 监听 + 静默 catch-up）。
    /// 关闭后手动同步按钮仍可用。默认 true。
    @Published private(set) var isAutoSyncEnabled: Bool = true

    private let containerID = "iCloud.com.example.lingnanvoice.ios"
    private let io = iCloudIOActor()
    private var identityObserver: NSObjectProtocol?

    // MARK: - Auto-listen state (NSMetadataQuery)
    private var metadataQuery: NSMetadataQuery?
    private var metadataObservers: [NSObjectProtocol] = []
    private var debounceTask: Task<Void, Never>?
    private var isAppActive: Bool = true
    private var hasFiredInitialCatchUp: Bool = false
    private var pendingCatchUp: Bool = false
    private var lastSilentSyncAttemptAt: Date? = nil

    private init() {
        subscribeToIdentityChange()
        let d = UserDefaults.standard
        if d.object(forKey: Self.kLastSyncedAt) != nil {
            self.lastSyncedAt = Date(timeIntervalSince1970: d.double(forKey: Self.kLastSyncedAt))
        }
        self.lastErrorMessage = d.string(forKey: Self.kLastErrorMessage)
        if let v = d.object(forKey: Self.kAutoSyncEnabled) as? Bool {
            self.isAutoSyncEnabled = v
        } else {
            self.isAutoSyncEnabled = true
        }
    }

    /// 用户在设置页切换"自动同步"开关时调用。
    /// on  -> startMetadataQuery + 一次 catch-up（如 availability == .available）
    /// off -> stopMetadataQuery + cancel debounce
    func setAutoSyncEnabled(_ enabled: Bool) {
        guard enabled != isAutoSyncEnabled else { return }
        isAutoSyncEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.kAutoSyncEnabled)
        if enabled {
            if case .available = availability {
                startMetadataQuery()
                Task { @MainActor [weak self] in
                    await self?.performSilentSync()
                }
            }
        } else {
            stopMetadataQuery()
            debounceTask?.cancel()
            debounceTask = nil
        }
    }

    deinit {
        if let observer = identityObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Bootstrap

    /// Probe ubiquity container availability. Safe to call multiple times.
    /// Always returns immediately on the calling actor; real work is detached.
    func bootstrap() {
        availability = .bootstrapping
        onAvailabilityChanged()
        let id = containerID
        // Capture only the container id; hop back to MainActor via the shared singleton
        // to avoid Swift 6 sendable warnings about capturing `self` in a detached task.
        Task.detached(priority: .utility) {
            // ubiquityIdentityToken & url(forUbiquityContainerIdentifier:) can block — must be off main.
            let token = FileManager.default.ubiquityIdentityToken
            guard token != nil else {
                await MainActor.run {
                    iCloudSyncService.shared.availability = .accountUnavailable
                    iCloudSyncService.shared.onAvailabilityChanged()
                }
                return
            }
            guard let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: id) else {
                await MainActor.run {
                    iCloudSyncService.shared.availability = .containerUnavailable(reason: "container url nil")
                    iCloudSyncService.shared.onAvailabilityChanged()
                }
                return
            }
            let docs = containerURL.appendingPathComponent("Documents", isDirectory: true)
            // best-effort root creation; failure does not block availability
            try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
            // pre-create Meetings subdir so first upload doesn't race
            let meetings = docs.appendingPathComponent("Meetings", isDirectory: true)
            try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            await MainActor.run {
                iCloudSyncService.shared.availability = .available(docs)
                iCloudSyncService.shared.onAvailabilityChanged()
                Task { await iCloudSyncService.shared.refreshUsedBytes() }
            }
        }
    }

    // MARK: - Auto-listen lifecycle

    /// Called after every `availability` write. Starts/stops NSMetadataQuery and fires
    /// the one-shot startup catch-up when the container first becomes available.
    private func onAvailabilityChanged() {
        switch availability {
        case .available:
            guard isAutoSyncEnabled else {
                stopMetadataQuery()
                return
            }
            startMetadataQuery()
            if !hasFiredInitialCatchUp {
                hasFiredInitialCatchUp = true
                Task { @MainActor [weak self] in
                    await self?.performSilentSync()
                }
            }
        default:
            stopMetadataQuery()
        }
    }

    private func startMetadataQuery() {
        guard metadataQuery == nil else { return }
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)

        let center = NotificationCenter.default
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMetadataUpdate()
            }
        }
        metadataObservers.append(center.addObserver(
            forName: .NSMetadataQueryDidFinishGathering,
            object: query,
            queue: .main,
            using: handler))
        metadataObservers.append(center.addObserver(
            forName: .NSMetadataQueryDidUpdate,
            object: query,
            queue: .main,
            using: handler))
        query.enableUpdates()
        query.start()
        metadataQuery = query
        NSLog("[iCloud] metadata query started")
    }

    private func stopMetadataQuery() {
        debounceTask?.cancel()
        debounceTask = nil
        if let q = metadataQuery {
            q.disableUpdates()
            q.stop()
        }
        metadataObservers.forEach { NotificationCenter.default.removeObserver($0) }
        metadataObservers.removeAll()
        metadataQuery = nil
        hasFiredInitialCatchUp = false
        pendingCatchUp = false
    }

    private func handleMetadataUpdate() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.isAppActive else {
                self.pendingCatchUp = true
                return
            }
            await self.performSilentSync()
        }
    }

    /// Silent merge path. Doesn't touch `syncState` so manual sync UI is unaffected.
    func performSilentSync() async {
        guard case let .available(docs) = availability else { return }
        if syncState == .syncing { return }
        NSLog("[iCloud-sync] silent start")
        lastSilentSyncAttemptAt = Date()
        let ioActor = io
        do {
            let result = try await ioActor.downloadAndMerge(docs: docs)
            NSLog("[iCloud-sync] silent done added=%d skipped=%d",
                  result.totalAdded, result.totalSkipped)
            if result.totalAdded > 0 {
                NotificationCenter.default.post(name: .webDAVLocalDataDidChange, object: nil)
                NSLog("[iCloud] silent merge added=%d skipped=%d",
                      result.totalAdded, result.totalSkipped)
            }
            recordSyncSuccess()
        } catch {
            NSLog("[iCloud-sync] silent failed: %@", String(describing: error))
            // 静默失败不写 lastErrorMessage，避免后台任务把错误详情弹给用户。
        }
    }

    // MARK: - Sync metadata helpers

    @MainActor
    private func recordSyncSuccess() {
        let now = Date()
        lastSyncedAt = now
        lastErrorMessage = nil
        let d = UserDefaults.standard
        d.set(now.timeIntervalSince1970, forKey: Self.kLastSyncedAt)
        d.removeObject(forKey: Self.kLastErrorMessage)
        Task { [weak self] in await self?.refreshUsedBytes() }
    }

    @MainActor
    private func recordSyncFailure(_ msg: String) {
        lastErrorMessage = msg
        UserDefaults.standard.set(msg, forKey: Self.kLastErrorMessage)
    }

    @MainActor
    func refreshUsedBytes() async {
        guard case let .available(docs) = availability else {
            usedBytes = nil
            return
        }
        usedBytes = nil
        let bytes = await io.computeUsedBytes(container: docs)
        usedBytes = bytes
    }

    // MARK: - Foreground / background hooks (called from scenePhase)

    func handleAppBecameActive() {
        isAppActive = true
        if case .available = availability {
            guard isAutoSyncEnabled else { return }
            if metadataQuery == nil {
                startMetadataQuery()
            }
            let shouldFire: Bool
            if pendingCatchUp {
                shouldFire = true
            } else if let last = lastSilentSyncAttemptAt, Date().timeIntervalSince(last) < 30 {
                shouldFire = false
            } else {
                shouldFire = true
            }
            pendingCatchUp = false
            if shouldFire {
                Task { @MainActor [weak self] in
                    await self?.performSilentSync()
                }
            }
        }
    }

    func handleAppEnteredBackground() {
        isAppActive = false
        // Do not stop the query and do not cancel the debounce: when the timer fires
        // in background it will set pendingCatchUp = true and return; the next
        // foregrounding will drain it. This avoids missing changes that arrive while
        // the app is suspended.
    }

    // MARK: - Public upload APIs

    /// Upload a meeting directory to iCloud. Local is source of truth — overwrites remote.
    /// Fire-and-forget; errors are logged, never thrown.
    func uploadMeetingDirectory(_ localDir: URL, meetingID: UUID) {
        guard case let .available(docs) = availability else { return }
        let dirName = localDir.lastPathComponent
        let remote = docs
            .appendingPathComponent("Meetings", isDirectory: true)
            .appendingPathComponent(dirName, isDirectory: true)
        let ioActor = io
        Task.detached(priority: .utility) {
            await ioActor.uploadDirectory(local: localDir, remote: remote)
        }
    }

    /// Delete a meeting directory from iCloud. Idempotent — silently no-ops if missing.
    func deleteMeetingDirectory(meetingID: UUID, directoryName: String) {
        guard case let .available(docs) = availability else { return }
        let remote = docs
            .appendingPathComponent("Meetings", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
        let ioActor = io
        Task.detached(priority: .utility) {
            await ioActor.deleteDirectory(remote: remote)
        }
    }

    // MARK: - VoiceMemo upload / delete (iter-2)

    /// Upload a voice-memo directory to iCloud. Local is source of truth — overwrites remote.
    /// Fire-and-forget; errors are logged, never thrown.
    func uploadVoiceMemoDirectory(_ localDir: URL, memoID: UUID) {
        guard case let .available(docs) = availability else { return }
        let dirName = localDir.lastPathComponent
        let remote = docs
            .appendingPathComponent("VoiceMemos", isDirectory: true)
            .appendingPathComponent(dirName, isDirectory: true)
        let ioActor = io
        Task.detached(priority: .utility) {
            await ioActor.uploadDirectory(local: localDir, remote: remote)
        }
    }

    /// Delete a voice-memo directory from iCloud. Idempotent — silently no-ops if missing.
    func deleteVoiceMemoDirectory(memoID: UUID, directoryName: String) {
        guard case let .available(docs) = availability else { return }
        let remote = docs
            .appendingPathComponent("VoiceMemos", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
        let ioActor = io
        Task.detached(priority: .utility) {
            await ioActor.deleteDirectory(remote: remote)
        }
    }

    // MARK: - DictationHistory upload (iter-2)

    /// Upload the single `history.json` file to iCloud. Coordinated `.forReplacing` write.
    /// Fire-and-forget; errors are logged, never thrown.
    func uploadDictationHistoryFile(_ localFile: URL) {
        guard case let .available(docs) = availability else { return }
        let remote = docs
            .appendingPathComponent("DictationHistory", isDirectory: true)
            .appendingPathComponent("history.json")
        let ioActor = io
        Task.detached(priority: .utility) {
            await ioActor.uploadFile(local: localFile, remote: remote)
        }
    }

    // MARK: - Manual download + merge

    /// Manually triggered iCloud → local merge. Pulls Meetings/, VoiceMemos/, and
    /// DictationHistory/history.json from the ubiquity container; missing-on-local
    /// items are appended, existing items are kept. Local is never overwritten.
    /// Idempotent and re-entrant: redundant invocations during a syncing run are no-ops.
    func performManualSync() async {
        // syncing 守卫优先：双击不会被 availability 抖动改写为 .failed。
        if syncState == .syncing { return }
        // 把 availability snapshot 直接转写进 syncState，
        // 让 SettingsView 只 watch syncState 一个变量即可决定按钮文案 / alert。
        guard case let .available(docs) = availability else {
            syncState = .failed("iCloud 不可用")
            // 顺手探测一次，让用户下次按按钮拿到新状态。
            bootstrap()
            return
        }
        NSLog("[iCloud-sync] manual start")
        syncState = .syncing
        let ioActor = io
        do {
            let result = try await ioActor.downloadAndMerge(docs: docs)
            NSLog("[iCloud-sync] manual done added=%d skipped=%d",
                  result.totalAdded, result.totalSkipped)
            syncState = .done(result)
            recordSyncSuccess()
            NotificationCenter.default.post(name: .webDAVLocalDataDidChange, object: nil)
        } catch {
            NSLog("[iCloud-sync] manual failed: %@", String(describing: error))
            syncState = .failed(error.localizedDescription)
            recordSyncFailure(error.localizedDescription)
            // 失败原因可能是 token / 容器变化，重新探测 availability。
            bootstrap()
        }
    }

    /// Reset state back to idle. Called by the view after consuming a `.done` / `.failed` event.
    func acknowledgeSyncState() {
        switch syncState {
        case .done, .failed:
            syncState = .idle
        default:
            break
        }
    }

    // MARK: - Push all local data to iCloud (one-shot bulk push)

    /// One-shot bulk push: enumerate all local Meetings/, VoiceMemos/ subdirectories
    /// and DictationHistory/history.json, and upload to iCloud. Used after first
    /// enabling iCloud, when previously-saved local data wasn't fan-out uploaded.
    /// Local always wins — overwrites remote files. Re-entrant safe.
    func pushAllLocalData() async {
        guard case let .available(docs) = availability else {
            pushAllState = .failed("iCloud 不可用")
            return
        }
        if case .running = pushAllState { return }
        pushAllState = .running(scanned: 0, total: 0)
        let ioActor = io
        let result = await ioActor.pushAllLocalToICloud(container: docs)
        // 三态分流：
        // - failures > 0 && pushed == 0 → 整体失败，进入 .failed
        // - failures > 0 && pushed > 0 → 部分成功，仍进入 .done(pushed)（未来可加 partial state，TODO）
        // - failures == 0 → 全部成功，.done(pushed)
        if result.failures > 0 && result.pushed == 0 {
            pushAllState = .failed("全部失败")
            recordSyncFailure("pushAll: \(result.failures) failures")
        } else {
            pushAllState = .done(pushed: result.pushed)
            recordSyncSuccess()
        }
    }

    /// Reset push-all state back to idle. Called by the view after consuming `.done` / `.failed`.
    func acknowledgePushAllState() {
        switch pushAllState {
        case .done, .failed:
            pushAllState = .idle
        default:
            break
        }
    }

    // MARK: - Identity change

    private func subscribeToIdentityChange() {
        identityObserver = NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Apple delivers on main queue when we pass .main; hop to MainActor explicitly for Swift concurrency safety.
            Task { @MainActor in
                self?.bootstrap()
            }
        }
    }
}

/// Off-main actor that serialises all NSFileCoordinator IO. iter-1: no NSFilePresenter
/// (we are upload-only and don't need to react to remote changes).
actor iCloudIOActor {

    private let fm = FileManager.default

    /// Recursively sum allocated size of files actually present on this device.
    /// Skips placeholder ubiquitous items (status not in {current, downloaded}).
    func computeUsedBytes(container: URL) -> Int64? {
        let keys: [URLResourceKey] = [
            .fileSizeKey,
            .totalFileAllocatedSizeKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey
        ]
        guard let it = fm.enumerator(at: container,
                                     includingPropertiesForKeys: keys,
                                     options: [.skipsHiddenFiles]) else {
            return nil
        }
        var total: Int64 = 0
        for case let url as URL in it {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            // 占位文件（未下载到本机）不计入实际占用
            if let status = v.ubiquitousItemDownloadingStatus,
               status != .current, status != .downloaded {
                continue
            }
            if let sz = v.totalFileAllocatedSize ?? v.fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    /// Bulk push: enumerate all local Meetings/, VoiceMemos/ subdirs and the
    /// DictationHistory/history.json file, and upload each to iCloud. Returns
    /// `(pushed, failures)` — pushed counts items successfully copied (each subdir = 1,
    /// history = 1); failures counts items that errored out. Per-item errors are
    /// still swallowed (one failure does not abort the whole sweep), but failures
    /// are surfaced so the service layer can distinguish "all failed" from "all
    /// succeeded" at the UI/state-machine boundary.
    func pushAllLocalToICloud(container: URL) async -> (pushed: Int, failures: Int) {
        let localDocs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        var meetingsPushed = 0
        var memosPushed = 0
        var dictationPushed = 0
        var failures = 0

        // Meetings
        let localMeetingsRoot = localDocs.appendingPathComponent("Meetings", isDirectory: true)
        if let children = try? fm.contentsOfDirectory(at: localMeetingsRoot,
                                                      includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsHiddenFiles]) {
            for child in children {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let remote = container
                    .appendingPathComponent("Meetings", isDirectory: true)
                    .appendingPathComponent(child.lastPathComponent, isDirectory: true)
                let before = meetingsPushed
                await uploadDirectoryReporting(local: child, remote: remote, success: &meetingsPushed)
                if meetingsPushed == before { failures += 1 }
            }
        }

        // VoiceMemos
        let localMemosRoot = localDocs.appendingPathComponent("VoiceMemos", isDirectory: true)
        if let children = try? fm.contentsOfDirectory(at: localMemosRoot,
                                                      includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsHiddenFiles]) {
            for child in children {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let remote = container
                    .appendingPathComponent("VoiceMemos", isDirectory: true)
                    .appendingPathComponent(child.lastPathComponent, isDirectory: true)
                let before = memosPushed
                await uploadDirectoryReporting(local: child, remote: remote, success: &memosPushed)
                if memosPushed == before { failures += 1 }
            }
        }

        // DictationHistory/history.json
        let localHistory = localDocs.appendingPathComponent("DictationHistory", isDirectory: true)
                                    .appendingPathComponent("history.json")
        if fm.fileExists(atPath: localHistory.path) {
            let remote = container.appendingPathComponent("DictationHistory", isDirectory: true)
                                  .appendingPathComponent("history.json")
            let ok = await uploadFileReporting(local: localHistory, remote: remote)
            if ok { dictationPushed += 1 } else { failures += 1 }
        }

        let total = meetingsPushed + memosPushed + dictationPushed
        NSLog("[iCloud-pushAll] meetings: %d / memos: %d / dictation: %d / failures: %d",
              meetingsPushed, memosPushed, dictationPushed, failures)
        return (pushed: total, failures: failures)
    }

    /// Variant of `uploadDirectory` that reports success via inout counter.
    private func uploadDirectoryReporting(local: URL, remote: URL, success: inout Int) async {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordErr: NSError?
        var ok = false
        coordinator.coordinate(writingItemAt: remote,
                               options: .forReplacing,
                               error: &coordErr) { writeURL in
            do {
                let parent = writeURL.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: writeURL.path) {
                    try fm.removeItem(at: writeURL)
                }
                try fm.copyItem(at: local, to: writeURL)
                ok = true
            } catch {
                NSLog("[iCloud-pushAll] dir upload failed for %@: %@",
                      remote.lastPathComponent, String(describing: error))
            }
        }
        if let err = coordErr {
            NSLog("[iCloud-pushAll] dir coord err for %@: %@",
                  remote.lastPathComponent, String(describing: err))
        }
        if ok { success += 1 }
    }

    /// Variant of `uploadFile` that returns success bool.
    private func uploadFileReporting(local: URL, remote: URL) async -> Bool {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordErr: NSError?
        var ok = false
        coordinator.coordinate(writingItemAt: remote,
                               options: .forReplacing,
                               error: &coordErr) { writeURL in
            do {
                let parent = writeURL.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: writeURL.path) {
                    try fm.removeItem(at: writeURL)
                }
                try fm.copyItem(at: local, to: writeURL)
                ok = true
            } catch {
                NSLog("[iCloud-pushAll] file upload failed for %@: %@",
                      remote.lastPathComponent, String(describing: error))
            }
        }
        if let err = coordErr {
            NSLog("[iCloud-pushAll] file coord err for %@: %@",
                  remote.lastPathComponent, String(describing: err))
        }
        return ok
    }

    /// Coordinated copy `local` → `remote`. Replaces remote if it exists.
    func uploadDirectory(local: URL, remote: URL) async {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordErr: NSError?
        coordinator.coordinate(writingItemAt: remote,
                               options: .forReplacing,
                               error: &coordErr) { writeURL in
            do {
                let parent = writeURL.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: writeURL.path) {
                    try fm.removeItem(at: writeURL)
                }
                try fm.copyItem(at: local, to: writeURL)
            } catch {
                NSLog("[iCloud] upload failed for %@: %@",
                      remote.lastPathComponent, String(describing: error))
            }
        }
        if let err = coordErr {
            NSLog("[iCloud] upload coordinator error for %@: %@",
                  remote.lastPathComponent, String(describing: err))
        }
    }

    /// Coordinated single-file write `local` → `remote`. Replaces remote if it exists.
    /// Ensures parent directory exists before writing.
    func uploadFile(local: URL, remote: URL) async {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordErr: NSError?
        coordinator.coordinate(writingItemAt: remote,
                               options: .forReplacing,
                               error: &coordErr) { writeURL in
            do {
                let parent = writeURL.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: writeURL.path) {
                    try fm.removeItem(at: writeURL)
                }
                try fm.copyItem(at: local, to: writeURL)
            } catch {
                NSLog("[iCloud] upload file failed for %@: %@",
                      remote.lastPathComponent, String(describing: error))
            }
        }
        if let err = coordErr {
            NSLog("[iCloud] upload file coordinator error for %@: %@",
                  remote.lastPathComponent, String(describing: err))
        }
    }

    // MARK: - Download + merge (manual)

    /// Pull all three modules from `docs` and merge into local Documents.
    /// Errors per-item are swallowed (logged) — only structural failures throw.
    /// Currently the body is fully `try?`-guarded; `throws` reserved for future use.
    func downloadAndMerge(docs: URL) async throws -> MergeResult {
        var result = MergeResult()
        let meetingsRoot = docs.appendingPathComponent("Meetings", isDirectory: true)
        let memosRoot    = docs.appendingPathComponent("VoiceMemos", isDirectory: true)
        let historyFile  = docs.appendingPathComponent("DictationHistory", isDirectory: true)
                              .appendingPathComponent("history.json")

        _ = await mergeUUIDDirsModule(remoteRoot: meetingsRoot,
                                      localSubdir: "Meetings",
                                      added: &result.addedMeetings,
                                      skipped: &result.skippedMeetings)
        _ = await mergeUUIDDirsModule(remoteRoot: memosRoot,
                                      localSubdir: "VoiceMemos",
                                      added: &result.addedMemos,
                                      skipped: &result.skippedMemos)
        _ = await mergeDictationHistoryFile(remoteFile: historyFile,
                                            added: &result.addedDictation,
                                            skipped: &result.skippedDictation)
        return result
    }

    /// directoryName 形如 `<slug>_<id8>`；取最后一个 `_` 之后部分小写化。
    /// 与 `WebDAVSync.idSuffix` 行为完全一致：无 `_` 时退化为整名 lowercased，
    /// 保证两端 dedup 集合可对齐。
    static func idSuffix(_ name: String) -> String {
        if let r = name.range(of: "_", options: .backwards) {
            return String(name[r.upperBound...]).lowercased()
        }
        return name.lowercased()
    }

    private func mergeUUIDDirsModule(remoteRoot: URL,
                                     localSubdir: String,
                                     added: inout Int,
                                     skipped: inout Int) async -> (remoteExists: Bool, remoteCount: Int, localCount: Int) {
        let remoteExists = fm.fileExists(atPath: remoteRoot.path)
        NSLog("[iCloud-merge] %@: remote=%@ exists=%d",
              localSubdir, remoteRoot.path, remoteExists ? 1 : 0)
        guard remoteExists else {
            NSLog("[iCloud-merge] %@: added=%d skipped=%d", localSubdir, added, skipped)
            return (false, 0, 0)
        }

        let localDocs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localRoot = localDocs.appendingPathComponent(localSubdir, isDirectory: true)
        try? fm.createDirectory(at: localRoot, withIntermediateDirectories: true)

        let localIDs: Set<String> = (try? fm.contentsOfDirectory(atPath: localRoot.path))
            .map { Set($0.map { iCloudIOActor.idSuffix($0) }) } ?? []

        let remoteChildren = (try? fm.contentsOfDirectory(at: remoteRoot,
                                                          includingPropertiesForKeys: nil,
                                                          options: [.skipsHiddenFiles])) ?? []
        NSLog("[iCloud-merge] %@: localIDs=%d remoteChildren=%d",
              localSubdir, localIDs.count, remoteChildren.count)
        for childRemote in remoteChildren {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: childRemote.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let name = childRemote.lastPathComponent
            let id8 = iCloudIOActor.idSuffix(name)
            NSLog("[iCloud-merge] %@: child %@ id8=%@ inLocal=%d",
                  localSubdir, name, id8, localIDs.contains(id8) ? 1 : 0)
            if localIDs.contains(id8) { skipped += 1; continue }

            // Trigger ubiquity download for the directory and recursively for files inside.
            try? fm.startDownloadingUbiquitousItem(at: childRemote)
            triggerDownloadRecursively(at: childRemote)

            let dstURL = localRoot.appendingPathComponent(name, isDirectory: true)
            let coord = NSFileCoordinator(filePresenter: nil)
            var coordErr: NSError?
            var copyOK = false
            coord.coordinate(readingItemAt: childRemote,
                             options: [.withoutChanges],
                             error: &coordErr) { srcURL in
                do {
                    if fm.fileExists(atPath: dstURL.path) {
                        try? fm.removeItem(at: dstURL)
                    }
                    try fm.copyItem(at: srcURL, to: dstURL)
                    copyOK = true
                } catch {
                    NSLog("[iCloud] merge copy failed %@: %@",
                          name, String(describing: error))
                }
            }
            if let e = coordErr {
                NSLog("[iCloud] merge coord err %@: %@", name, e.localizedDescription)
            }
            if copyOK { added += 1 }
        }
        NSLog("[iCloud-merge] %@: added=%d skipped=%d", localSubdir, added, skipped)
        return (true, remoteChildren.count, localIDs.count)
    }

    private func triggerDownloadRecursively(at url: URL) {
        guard let it = fm.enumerator(at: url,
                                     includingPropertiesForKeys: [.isUbiquitousItemKey],
                                     options: [.skipsHiddenFiles]) else { return }
        for case let f as URL in it {
            try? fm.startDownloadingUbiquitousItem(at: f)
        }
    }

    private func mergeDictationHistoryFile(remoteFile: URL,
                                           added: inout Int,
                                           skipped: inout Int) async -> Bool {
        // 兜底：无论远端是否存在，都先确保本地 DictationHistory/ 目录存在，
        // 避免 ContentView/keyboard 首次 append 因父目录缺失而失败。
        let localDocs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localFile = localDocs.appendingPathComponent("DictationHistory", isDirectory: true)
                                 .appendingPathComponent("history.json")
        try? fm.createDirectory(at: localFile.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        let remoteExists = fm.fileExists(atPath: remoteFile.path)
        guard remoteExists else { return false }
        try? fm.startDownloadingUbiquitousItem(at: remoteFile)

        var remoteData: Data?
        let readCoord = NSFileCoordinator(filePresenter: nil)
        var rErr: NSError?
        readCoord.coordinate(readingItemAt: remoteFile,
                             options: [.withoutChanges],
                             error: &rErr) { url in
            remoteData = try? Data(contentsOf: url)
        }
        if let e = rErr {
            NSLog("[iCloud] history coord err: %@", e.localizedDescription)
        }
        guard let data = remoteData else { return true }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let remoteItems = try? decoder.decode([DictationHistoryItem].self, from: data) else { return true }

        var localItems: [DictationHistoryItem] = []
        if let d = try? Data(contentsOf: localFile),
           let arr = try? decoder.decode([DictationHistoryItem].self, from: d) {
            localItems = arr
        }
        let localIDs = Set(localItems.map { $0.id })

        var merged = localItems
        for item in remoteItems {
            if localIDs.contains(item.id) {
                skipped += 1
            } else {
                merged.append(item)
                added += 1
            }
        }
        guard added > 0 else { return true }
        merged.sort { $0.createdAt > $1.createdAt }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let out = try? encoder.encode(merged) else { return true }

        let writeCoord = NSFileCoordinator(filePresenter: nil)
        var wErr: NSError?
        writeCoord.coordinate(writingItemAt: localFile,
                              options: .forReplacing,
                              error: &wErr) { url in
            try? out.write(to: url, options: .atomic)
        }
        if let e = wErr {
            NSLog("[iCloud] history write coord err: %@", e.localizedDescription)
        }
        return true
    }

    /// Coordinated delete of `remote`. Missing target is not an error.
    func deleteDirectory(remote: URL) async {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordErr: NSError?
        coordinator.coordinate(writingItemAt: remote,
                               options: .forDeleting,
                               error: &coordErr) { url in
            guard fm.fileExists(atPath: url.path) else { return }
            do {
                try fm.removeItem(at: url)
            } catch let nsErr as NSError where nsErr.domain == NSCocoaErrorDomain
                && nsErr.code == NSFileNoSuchFileError {
                // already gone — OK
            } catch {
                NSLog("[iCloud] delete failed for %@: %@",
                      remote.lastPathComponent, String(describing: error))
            }
        }
        if let err = coordErr {
            NSLog("[iCloud] delete coordinator error for %@: %@",
                  remote.lastPathComponent, String(describing: err))
        }
    }
}
