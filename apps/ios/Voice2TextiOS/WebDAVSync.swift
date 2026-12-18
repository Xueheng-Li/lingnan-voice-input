import Foundation
import Security

extension Notification.Name {
    static let webDAVConfigurationDidChange = Notification.Name("WebDAVConfigurationDidChange")
    static let webDAVSyncStateDidChange = Notification.Name("WebDAVSyncStateDidChange")
    static let webDAVLocalDataDidChange = Notification.Name("WebDAVLocalDataDidChange")
}

struct WebDAVConfiguration: Equatable {
    var baseURL: String
    var username: String
    var hasPassword: Bool

    var isComplete: Bool {
        !baseURL.isEmpty && !username.isEmpty && hasPassword
    }
}

struct WebDAVResolvedConfiguration: Equatable {
    var baseURL: String
    var username: String
    var password: String
}

enum WebDAVModule: String, Codable, CaseIterable {
    case dictation
    case meetings
    case meetingAudio
    case voiceMemos

    var displayName: String {
        switch self {
        case .dictation:
            return "输入记录"
        case .meetings:
            return "会议"
        case .meetingAudio:
            return "会议录音"
        case .voiceMemos:
            return "语音备忘"
        }
    }
}

enum WebDAVOperation: String, Codable {
    case idle
    case upload
    case restore
    case delete
    case mixed
}

struct WebDAVModuleResult: Codable, Equatable {
    var module: WebDAVModule
    var uploadedCount: Int = 0
    var deletedCount: Int = 0
    var restoredCount: Int = 0   // 语义：从云端新增到本机的记录数（不计跳过的远端版本）
    var skippedCount: Int = 0    // 远端记录因本机已有同 id 而被跳过的数量
    var failedCount: Int = 0

    private enum CodingKeys: String, CodingKey {
        case module, uploadedCount, deletedCount, restoredCount, skippedCount, failedCount
    }

    // Memberwise initializer (preserve callsites that rely on default arguments)
    init(module: WebDAVModule,
         uploadedCount: Int = 0,
         deletedCount: Int = 0,
         restoredCount: Int = 0,
         skippedCount: Int = 0,
         failedCount: Int = 0) {
        self.module = module
        self.uploadedCount = uploadedCount
        self.deletedCount = deletedCount
        self.restoredCount = restoredCount
        self.skippedCount = skippedCount
        self.failedCount = failedCount
    }

    // Backward-compatible decoding: tolerate old payloads missing `skippedCount`
    // (and other count fields) so historical WebDAVSyncState JSON keeps loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.module = try c.decode(WebDAVModule.self, forKey: .module)
        self.uploadedCount = try c.decodeIfPresent(Int.self, forKey: .uploadedCount) ?? 0
        self.deletedCount = try c.decodeIfPresent(Int.self, forKey: .deletedCount) ?? 0
        self.restoredCount = try c.decodeIfPresent(Int.self, forKey: .restoredCount) ?? 0
        self.skippedCount = try c.decodeIfPresent(Int.self, forKey: .skippedCount) ?? 0
        self.failedCount = try c.decodeIfPresent(Int.self, forKey: .failedCount) ?? 0
    }
}

struct WebDAVSyncState: Codable, Equatable {
    enum Status: String, Codable {
        case unconfigured
        case pendingInitialSync
        case syncing
        case success
        case failure
    }

    var status: Status
    var currentOperation: WebDAVOperation
    var lastAttemptAt: Date?
    var lastSuccessfulSyncAt: Date?
    var lastRestoreAt: Date?
    var lastErrorSummary: String?
    var lastOperationSummary: String?
    var pendingUploadTaskCount: Int
    var pendingDeleteTaskCount: Int
    var moduleResults: [WebDAVModuleResult]

    static let unconfigured = WebDAVSyncState(
        status: .unconfigured,
        currentOperation: .idle,
        lastAttemptAt: nil,
        lastSuccessfulSyncAt: nil,
        lastRestoreAt: nil,
        lastErrorSummary: nil,
        lastOperationSummary: nil,
        pendingUploadTaskCount: 0,
        pendingDeleteTaskCount: 0,
        moduleResults: []
    )
}

enum WebDAVConfigurationError: LocalizedError {
    case invalidURL
    case missingUsername
    case missingPassword
    case missingConfiguration
    case missingPasswordInKeychain

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "WebDAV 地址格式无效，请填写完整的 https:// 地址"
        case .missingUsername:
            return "请输入 WebDAV 用户名"
        case .missingPassword:
            return "请输入 WebDAV 密码"
        case .missingConfiguration:
            return "请先完成 WebDAV 配置"
        case .missingPasswordInKeychain:
            return "未找到已保存的 WebDAV 密码，请重新输入后保存"
        }
    }
}

final class WebDAVConfigurationStore {
    static let shared = WebDAVConfigurationStore()

    private enum Key {
        static let baseURL = "webdav.baseURL"
        static let username = "webdav.username"
    }

    private let defaults = UserDefaults.standard
    private let keychain = WebDAVKeychain()

    func load() -> WebDAVConfiguration {
        WebDAVConfiguration(
            baseURL: defaults.string(forKey: Key.baseURL) ?? "",
            username: defaults.string(forKey: Key.username) ?? "",
            hasPassword: (try? keychain.loadPassword()) != nil
        )
    }

    func loadResolvedConfiguration() throws -> WebDAVResolvedConfiguration {
        let configuration = load()
        guard configuration.isComplete else {
            throw WebDAVConfigurationError.missingConfiguration
        }
        guard let password = try keychain.loadPassword() else {
            throw WebDAVConfigurationError.missingPasswordInKeychain
        }
        return WebDAVResolvedConfiguration(
            baseURL: configuration.baseURL,
            username: configuration.username,
            password: password
        )
    }

    func save(baseURL: String, username: String, password: String) throws {
        let resolved = try resolvedConfiguration(
            baseURL: baseURL,
            username: username,
            password: password
        )
        let normalizedPassword = Self.normalizedValue(password)

        defaults.set(resolved.baseURL, forKey: Key.baseURL)
        defaults.set(resolved.username, forKey: Key.username)
        if !normalizedPassword.isEmpty {
            try keychain.savePassword(normalizedPassword)
        }

        WebDAVTaskStore.shared.enqueueUploadReconcile()
        WebDAVSyncStateStore.shared.markConfigured()
        NotificationCenter.default.post(name: .webDAVConfigurationDidChange, object: nil)
    }

    func resolvedConfiguration(
        baseURL: String,
        username: String,
        password: String
    ) throws -> WebDAVResolvedConfiguration {
        let normalizedURL = try Self.normalizedBaseURL(baseURL)
        let normalizedUsername = Self.normalizedValue(username)
        let normalizedPassword = Self.normalizedValue(password)

        guard !normalizedUsername.isEmpty else {
            throw WebDAVConfigurationError.missingUsername
        }

        if !normalizedPassword.isEmpty {
            return WebDAVResolvedConfiguration(
                baseURL: normalizedURL,
                username: normalizedUsername,
                password: normalizedPassword
            )
        }

        guard let storedPassword = try keychain.loadPassword(),
              !storedPassword.isEmpty else {
            throw WebDAVConfigurationError.missingPassword
        }

        return WebDAVResolvedConfiguration(
            baseURL: normalizedURL,
            username: normalizedUsername,
            password: storedPassword
        )
    }

    static func normalizedBaseURL(_ raw: String) throws -> String {
        let trimmed = normalizedValue(raw)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              components.host != nil else {
            throw WebDAVConfigurationError.invalidURL
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func normalizedValue(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class WebDAVSyncStateStore {
    static let shared = WebDAVSyncStateStore()

    private enum Key {
        static let payload = "webdav.sync.state"
    }

    private let defaults = UserDefaults.standard

    func load() -> WebDAVSyncState {
        guard let data = defaults.data(forKey: Key.payload),
              let state = try? JSONDecoder().decode(WebDAVSyncState.self, from: data) else {
            return WebDAVConfigurationStore.shared.load().isComplete
                ? WebDAVSyncState(
                    status: .pendingInitialSync,
                    currentOperation: .idle,
                    lastAttemptAt: nil,
                    lastSuccessfulSyncAt: nil,
                    lastRestoreAt: nil,
                    lastErrorSummary: nil,
                    lastOperationSummary: nil,
                    pendingUploadTaskCount: WebDAVTaskStore.shared.pendingUploadTaskCount(),
                    pendingDeleteTaskCount: WebDAVTaskStore.shared.pendingDeleteTaskCount(),
                    moduleResults: []
                )
                : .unconfigured
        }
        return state
    }

    func markConfigured() {
        update { state in
            state.status = .pendingInitialSync
            state.currentOperation = .idle
            state.lastErrorSummary = nil
            state.lastOperationSummary = "配置已保存，尚未同步"
            state.pendingUploadTaskCount = WebDAVTaskStore.shared.pendingUploadTaskCount()
            state.pendingDeleteTaskCount = WebDAVTaskStore.shared.pendingDeleteTaskCount()
        }
    }

    func save(_ state: WebDAVSyncState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Key.payload)
        NotificationCenter.default.post(name: .webDAVSyncStateDidChange, object: nil)
    }

    func update(_ mutate: (inout WebDAVSyncState) -> Void) {
        var state = load()
        mutate(&state)
        save(state)
    }
}

final class WebDAVLocalDataCoordinator {
    static let shared = WebDAVLocalDataCoordinator()

    private let condition = NSCondition()
    private var activeWrites = 0
    private var isRestoreInProgress = false

    private init() {}

    func performWrite<T>(_ block: () throws -> T) throws -> T {
        condition.lock()
        while isRestoreInProgress {
            condition.wait()
        }
        activeWrites += 1
        condition.unlock()

        defer {
            condition.lock()
            activeWrites -= 1
            condition.broadcast()
            condition.unlock()
        }

        return try block()
    }

    func performRestore<T>(_ block: () throws -> T) throws -> T {
        condition.lock()
        while isRestoreInProgress {
            condition.wait()
        }
        isRestoreInProgress = true
        while activeWrites > 0 {
            condition.wait()
        }
        condition.unlock()

        defer {
            condition.lock()
            isRestoreInProgress = false
            condition.broadcast()
            condition.unlock()
        }

        return try block()
    }
}

private final class WebDAVKeychain {
    private static let account = "voice2text.webdav.password"
    private let service = Bundle.main.bundleIdentifier ?? "com.example.lingnanvoice.ios"

    func savePassword(_ password: String) throws {
        let data = Data(password.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: Self.account,
        ]

        SecItemDelete(query as CFDictionary)

        var item = query
        item[kSecValueData] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func loadPassword() throws -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: Self.account,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecReturnData: true,
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum WebDAVTaskKind: String, Codable {
    case reconcileUploads
    case deleteRemotePath
}

struct WebDAVTask: Codable, Equatable, Identifiable {
    var id: UUID
    var kind: WebDAVTaskKind
    var module: WebDAVModule?
    var remotePath: String?
    var createdAt: Date
    var attemptCount: Int
    var lastError: String?
}

final class WebDAVTaskStore {
    static let shared = WebDAVTaskStore()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.webdav-task-store")

    private var baseDirectory: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("WebDAVSync")
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var tasksURL: URL {
        baseDirectory.appendingPathComponent("tasks.json")
    }

    func load() -> [WebDAVTask] {
        queue.sync { loadUnlocked() }
    }

    func pendingUploadTaskCount() -> Int {
        load().filter { $0.kind == .reconcileUploads }.count
    }

    func pendingDeleteTaskCount() -> Int {
        load().filter { $0.kind == .deleteRemotePath }.count
    }

    func enqueueUploadReconcile() {
        queue.sync {
            var tasks = loadUnlocked()
            guard !tasks.contains(where: { $0.kind == .reconcileUploads }) else { return }
            tasks.append(
                WebDAVTask(
                    id: UUID(),
                    kind: .reconcileUploads,
                    module: nil,
                    remotePath: nil,
                    createdAt: Date(),
                    attemptCount: 0,
                    lastError: nil
                )
            )
            saveUnlocked(tasks)
        }
    }

    func enqueueDelete(remotePath: String, module: WebDAVModule) {
        queue.sync {
            var tasks = loadUnlocked()
            guard !tasks.contains(where: { $0.kind == .deleteRemotePath && $0.remotePath == remotePath }) else { return }
            tasks.append(
                WebDAVTask(
                    id: UUID(),
                    kind: .deleteRemotePath,
                    module: module,
                    remotePath: remotePath,
                    createdAt: Date(),
                    attemptCount: 0,
                    lastError: nil
                )
            )
            saveUnlocked(tasks)
        }
    }

    func removeDelete(remotePath: String) {
        queue.sync {
            var tasks = loadUnlocked()
            tasks.removeAll { $0.kind == .deleteRemotePath && $0.remotePath == remotePath }
            saveUnlocked(tasks)
        }
    }

    func save(_ tasks: [WebDAVTask]) {
        queue.sync {
            saveUnlocked(tasks)
        }
    }

    func clearAll() {
        save([])
    }

    private func loadUnlocked() -> [WebDAVTask] {
        guard let data = try? Data(contentsOf: tasksURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WebDAVTask].self, from: data)) ?? []
    }

    private func saveUnlocked(_ tasks: [WebDAVTask]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if tasks.isEmpty {
            try? fileManager.removeItem(at: tasksURL)
            return
        }
        guard let data = try? encoder.encode(tasks) else { return }
        try? data.write(to: tasksURL, options: .atomic)
    }
}

struct WebDAVRemoteMeetingRecord: Codable, Equatable {
    var directory: String
    var audioFileName: String?
}

struct WebDAVRemoteState: Codable, Equatable {
    var dictationExists: Bool
    var meetings: [WebDAVRemoteMeetingRecord]
    var voiceMemos: [String]
    var updatedAt: Date

    static let remoteStatePath = "_voice2text/state.json"
}

struct WebDAVSyncItem: Equatable {
    let module: WebDAVModule
    let localURL: URL
    let remotePath: String
    let contentType: String
}

struct WebDAVLocalSnapshot: Equatable {
    let items: [WebDAVSyncItem]
    let remoteState: WebDAVRemoteState
}

enum WebDAVSyncManifestBuilder {
    static func buildSnapshot(fileManager: FileManager = .default) -> WebDAVLocalSnapshot {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var items: [WebDAVSyncItem] = []
        var meetings: [WebDAVRemoteMeetingRecord] = []
        var voiceMemos: [String] = []
        var dictationExists = false

        let dictationURL = docs.appendingPathComponent("DictationHistory/history.json")
        if fileManager.fileExists(atPath: dictationURL.path) {
            dictationExists = true
            items.append(
                WebDAVSyncItem(
                    module: .dictation,
                    localURL: dictationURL,
                    remotePath: "dictation/history.json",
                    contentType: "application/json"
                )
            )
        }

        let meetingsBaseURL = docs.appendingPathComponent("Meetings")
        if let meetingDirs = try? fileManager.contentsOfDirectory(
            at: meetingsBaseURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) {
            for dir in meetingDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isDirectory = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDirectory else { continue }

                let directoryName = dir.lastPathComponent
                let meetingURL = dir.appendingPathComponent("meeting.json")
                guard fileManager.fileExists(atPath: meetingURL.path) else { continue }

                items.append(
                    WebDAVSyncItem(
                        module: .meetings,
                        localURL: meetingURL,
                        remotePath: "meetings/\(directoryName)/meeting.json",
                        contentType: "application/json"
                    )
                )

                var audioFileName: String?
                for candidate in ["recording.caf", "recording.wav"] {
                    let audioURL = dir.appendingPathComponent(candidate)
                    if fileManager.fileExists(atPath: audioURL.path) {
                        audioFileName = candidate
                        items.append(
                            WebDAVSyncItem(
                                module: .meetingAudio,
                                localURL: audioURL,
                                remotePath: "meetings/\(directoryName)/\(candidate)",
                                contentType: candidate.hasSuffix(".caf") ? "audio/x-caf" : "audio/wav"
                            )
                        )
                        break
                    }
                }

                meetings.append(
                    WebDAVRemoteMeetingRecord(
                        directory: directoryName,
                        audioFileName: audioFileName
                    )
                )
            }
        }

        let memosBaseURL = docs.appendingPathComponent("VoiceMemos")
        if let memoDirs = try? fileManager.contentsOfDirectory(
            at: memosBaseURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) {
            for dir in memoDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isDirectory = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDirectory else { continue }
                let directoryName = dir.lastPathComponent
                let memoURL = dir.appendingPathComponent("memo.json")
                guard fileManager.fileExists(atPath: memoURL.path) else { continue }

                items.append(
                    WebDAVSyncItem(
                        module: .voiceMemos,
                        localURL: memoURL,
                        remotePath: "voice-memos/\(directoryName)/memo.json",
                        contentType: "application/json"
                    )
                )
                voiceMemos.append(directoryName)
            }
        }

        return WebDAVLocalSnapshot(
            items: items,
            remoteState: WebDAVRemoteState(
                dictationExists: dictationExists,
                meetings: meetings.sorted { $0.directory < $1.directory },
                voiceMemos: voiceMemos.sorted(),
                updatedAt: Date()
            )
        )
    }
}

enum WebDAVClientError: LocalizedError, Equatable {
    case invalidBaseURL
    case authenticationFailed
    case pathUnavailable
    case timeout
    case serverError(Int)
    case uploadFailed(String)
    case restoreFailed(String)
    case activeRecordingInProgress

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "WebDAV 地址不可用"
        case .authenticationFailed:
            return "账号或密码错误"
        case .pathUnavailable:
            return "WebDAV 地址不可用"
        case .timeout:
            return "网络超时，请稍后重试"
        case .serverError(let status):
            return "WebDAV 服务返回 HTTP \(status)"
        case .uploadFailed(let path):
            return "上传失败：\(path)"
        case .restoreFailed(let summary):
            return "恢复失败：\(summary)"
        case .activeRecordingInProgress:
            return "请先停止当前录音，再执行从云端合并到本机。"
        }
    }
}

struct WebDAVClient {
    let configuration: WebDAVResolvedConfiguration
    private let session: URLSession

    init(configuration: WebDAVResolvedConfiguration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    func testConnection() async throws {
        let url = try baseURL()
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.timeoutInterval = 15
        request.setValue("0", forHTTPHeaderField: "Depth")
        setAuthorization(on: &request)
        request.httpBody = davProbeBody()

        _ = try await perform(request, acceptableStatusCodes: [200, 207])
    }

    func uploadFile(localURL: URL, remotePath: String, contentType: String) async throws {
        let data = try Data(contentsOf: localURL)
        try await uploadData(data, remotePath: remotePath, contentType: contentType)
    }

    func uploadData(_ data: Data, remotePath: String, contentType: String) async throws {
        let directoryPath = (remotePath as NSString).deletingLastPathComponent
        if !directoryPath.isEmpty && directoryPath != "." {
            try await ensureDirectory(path: directoryPath)
        }

        let url = try remoteURL(for: remotePath)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 30
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        setAuthorization(on: &request)
        request.httpBody = data

        _ = try await perform(request, acceptableStatusCodes: [200, 201, 204])
    }

    func download(remotePath: String) async throws -> Data {
        let url = try remoteURL(for: remotePath)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        setAuthorization(on: &request)
        return try await perform(request, acceptableStatusCodes: [200])
    }

    func delete(remotePath: String) async throws {
        let url = try remoteURL(for: remotePath)
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 20
        setAuthorization(on: &request)
        _ = try await perform(request, acceptableStatusCodes: [200, 204, 404])
    }

    private func ensureDirectory(path: String) async throws {
        let segments = path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        guard !segments.isEmpty else { return }

        var currentPath = ""
        for segment in segments {
            currentPath = currentPath.isEmpty ? segment : currentPath + "/" + segment
            let url = try remoteURL(for: currentPath)

            var propfindRequest = URLRequest(url: url)
            propfindRequest.httpMethod = "PROPFIND"
            propfindRequest.timeoutInterval = 15
            propfindRequest.setValue("0", forHTTPHeaderField: "Depth")
            setAuthorization(on: &propfindRequest)
            propfindRequest.httpBody = davProbeBody()

            do {
                _ = try await perform(propfindRequest, acceptableStatusCodes: [200, 207])
                continue
            } catch let error as WebDAVClientError where error == .pathUnavailable {
                var mkcolRequest = URLRequest(url: url)
                mkcolRequest.httpMethod = "MKCOL"
                mkcolRequest.timeoutInterval = 15
                setAuthorization(on: &mkcolRequest)
                _ = try await perform(mkcolRequest, acceptableStatusCodes: [201, 405])
            }
        }
    }

    private func perform(_ request: URLRequest, acceptableStatusCodes: Set<Int>) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if let urlError = error as? URLError,
               [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(urlError.code) {
                throw WebDAVClientError.timeout
            }
            throw error
        }

        guard let http = response as? HTTPURLResponse else {
            throw WebDAVClientError.pathUnavailable
        }

        if acceptableStatusCodes.contains(http.statusCode) {
            return data
        }

        switch http.statusCode {
        case 401, 403:
            throw WebDAVClientError.authenticationFailed
        case 404:
            throw WebDAVClientError.pathUnavailable
        default:
            throw WebDAVClientError.serverError(http.statusCode)
        }
    }

    private func setAuthorization(on request: inout URLRequest) {
        let credential = "\(configuration.username):\(configuration.password)"
        let encoded = Data(credential.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
    }

    private func baseURL() throws -> URL {
        guard let url = URL(string: configuration.baseURL) else {
            throw WebDAVClientError.invalidBaseURL
        }
        return url
    }

    private func remoteURL(for remotePath: String) throws -> URL {
        let segments = remotePath.split(separator: "/").map(String.init)
        return try segments.reduce(baseURL()) { partial, segment in
            partial.appendingPathComponent(segment, isDirectory: false)
        }
    }

    private func davProbeBody() -> Data {
        Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><d:propfind xmlns:d=\"DAV:\"><d:prop><d:resourcetype/></d:prop></d:propfind>".utf8)
    }
}

actor WebDAVSyncCoordinator {
    static let shared = WebDAVSyncCoordinator()

    private var isSyncing = false
    private var isRestoring = false
    private var needsResync = false

    func scheduleSync(reason: String) {
        guard WebDAVConfigurationStore.shared.load().isComplete else { return }
        WebDAVTaskStore.shared.enqueueUploadReconcile()
        refreshPendingCounts()
        triggerSyncIfNeeded()
    }

    func enqueueRemoteDelete(remotePath: String, module: WebDAVModule) {
        guard WebDAVConfigurationStore.shared.load().isComplete else { return }
        WebDAVTaskStore.shared.enqueueDelete(remotePath: remotePath, module: module)
        refreshPendingCounts()
        triggerSyncIfNeeded()
    }

    func flushPendingWork() async {
        guard WebDAVConfigurationStore.shared.load().isComplete else { return }
        refreshPendingCounts()
        if isSyncing || isRestoring {
            needsResync = true
            return
        }
        guard !WebDAVTaskStore.shared.load().isEmpty else { return }
        isSyncing = true
        await runQueuedSync()
    }

    func testConnection(using configuration: WebDAVResolvedConfiguration? = nil) async throws {
        let resolved = try configuration ?? WebDAVConfigurationStore.shared.loadResolvedConfiguration()
        let client = WebDAVClient(configuration: resolved)
        try await client.testConnection()
    }

    @discardableResult
    func syncNow(using configuration: WebDAVResolvedConfiguration? = nil) async throws -> WebDAVSyncState {
        guard !isRestoring else { return WebDAVSyncStateStore.shared.load() }
        WebDAVTaskStore.shared.enqueueUploadReconcile()
        refreshPendingCounts()
        if isSyncing {
            needsResync = true
            return WebDAVSyncStateStore.shared.load()
        }
        isSyncing = true
        let state = try await performQueuedSync(using: configuration)
        isSyncing = false
        if needsResync {
            needsResync = false
            isSyncing = true
            await runQueuedSync()
        }
        return state
    }

    @discardableResult
    func restoreFromWebDAV() async throws -> WebDAVSyncState {
        guard !isRestoring, !isSyncing else {
            return WebDAVSyncStateStore.shared.load()
        }
        guard !MeetingRecorder.shared.isRecording,
              !VoiceMemoSegmentedRecorder.shared.isRecording else {
            throw WebDAVClientError.activeRecordingInProgress
        }
        isRestoring = true
        defer { isRestoring = false }

        let resolved = try WebDAVConfigurationStore.shared.loadResolvedConfiguration()
        WebDAVSyncStateStore.shared.update { state in
            state.status = .syncing
            state.currentOperation = .restore
            state.lastAttemptAt = Date()
            state.lastErrorSummary = nil
            state.lastOperationSummary = "正在从云端合并到本机"
        }

        let client = WebDAVClient(configuration: resolved)
        do {
            let remoteState = try await fetchRemoteState(using: client)
            let moduleResults = try await WebDAVRestoreCoordinator.restore(remoteState: remoteState, client: client)
            WebDAVTaskStore.shared.clearAll()
            var state = WebDAVSyncStateStore.shared.load()
            state.status = .success
            state.currentOperation = .idle
            state.lastRestoreAt = Date()
            state.lastErrorSummary = nil
            state.lastOperationSummary = summary(for: moduleResults, fallback: "已从云端合并到本机")
            state.pendingUploadTaskCount = 0
            state.pendingDeleteTaskCount = 0
            state.moduleResults = moduleResults
            WebDAVSyncStateStore.shared.save(state)
            NotificationCenter.default.post(name: .webDAVLocalDataDidChange, object: nil)
            return state
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            WebDAVSyncStateStore.shared.update { state in
                state.status = .failure
                state.currentOperation = .idle
                state.lastErrorSummary = message
                state.lastOperationSummary = "合并失败"
                state.pendingUploadTaskCount = WebDAVTaskStore.shared.pendingUploadTaskCount()
                state.pendingDeleteTaskCount = WebDAVTaskStore.shared.pendingDeleteTaskCount()
            }
            throw error
        }
    }

    private func runQueuedSync() async {
        do {
            _ = try await performQueuedSync(using: nil)
        } catch {
            // Keep failure state only.
        }
        isSyncing = false
        if needsResync {
            needsResync = false
            isSyncing = true
            await runQueuedSync()
        }
    }

    private func performQueuedSync(using configuration: WebDAVResolvedConfiguration?) async throws -> WebDAVSyncState {
        let resolved = try configuration ?? WebDAVConfigurationStore.shared.loadResolvedConfiguration()
        let tasks = WebDAVTaskStore.shared.load()
        let hasUploadReconcile = tasks.contains(where: { $0.kind == .reconcileUploads })
        let deleteTasks = tasks.filter { $0.kind == .deleteRemotePath }
        let snapshot = WebDAVSyncManifestBuilder.buildSnapshot()

        WebDAVSyncStateStore.shared.update { state in
            state.status = .syncing
            state.currentOperation = currentOperation(hasUpload: hasUploadReconcile, deleteCount: deleteTasks.count)
            state.lastAttemptAt = Date()
            state.lastErrorSummary = nil
            state.lastOperationSummary = operationSummary(hasUpload: hasUploadReconcile, deleteCount: deleteTasks.count)
            state.pendingUploadTaskCount = WebDAVTaskStore.shared.pendingUploadTaskCount()
            state.pendingDeleteTaskCount = WebDAVTaskStore.shared.pendingDeleteTaskCount()
        }

        var moduleResults = Dictionary(uniqueKeysWithValues: WebDAVModule.allCases.map { ($0, WebDAVModuleResult(module: $0)) })
        var remainingTasks = tasks

        let client = WebDAVClient(configuration: resolved)
        do {
            try await client.testConnection()

            let deletePaths = Set(deleteTasks.compactMap(\.remotePath))
            let filteredItems = snapshot.items.filter { item in
                !deletePaths.contains(where: { item.remotePath == $0 || item.remotePath.hasPrefix($0 + "/") })
            }

            if hasUploadReconcile {
                for item in filteredItems {
                    do {
                        try await client.uploadFile(localURL: item.localURL, remotePath: item.remotePath, contentType: item.contentType)
                        moduleResults[item.module, default: WebDAVModuleResult(module: item.module)].uploadedCount += 1
                    } catch {
                        moduleResults[item.module, default: WebDAVModuleResult(module: item.module)].failedCount += 1
                        throw WebDAVClientError.uploadFailed(item.remotePath)
                    }
                }
            }

            for task in deleteTasks {
                guard let remotePath = task.remotePath else { continue }
                do {
                    try await client.delete(remotePath: remotePath)
                    if let module = task.module {
                        moduleResults[module, default: WebDAVModuleResult(module: module)].deletedCount += 1
                    }
                    remainingTasks.removeAll { $0.id == task.id }
                } catch {
                    throw error
                }
            }

            let stateData = try JSONEncoder.webDAV.encode(snapshot.remoteState)
            try await client.uploadData(
                stateData,
                remotePath: WebDAVRemoteState.remoteStatePath,
                contentType: "application/json"
            )

            if hasUploadReconcile {
                remainingTasks.removeAll { $0.kind == .reconcileUploads }
            }
            WebDAVTaskStore.shared.save(remainingTasks)

            var successState = WebDAVSyncStateStore.shared.load()
            successState.status = .success
            successState.currentOperation = .idle
            successState.lastSuccessfulSyncAt = Date()
            successState.lastErrorSummary = nil
            successState.lastOperationSummary = summary(for: Array(moduleResults.values), fallback: "本机记录已上传到 WebDAV")
            successState.pendingUploadTaskCount = WebDAVTaskStore.shared.pendingUploadTaskCount()
            successState.pendingDeleteTaskCount = WebDAVTaskStore.shared.pendingDeleteTaskCount()
            successState.moduleResults = Array(moduleResults.values)
            WebDAVSyncStateStore.shared.save(successState)
            return successState
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            let updatedTasks = tasks.map { task -> WebDAVTask in
                var copy = task
                copy.attemptCount += 1
                copy.lastError = message
                return copy
            }
            WebDAVTaskStore.shared.save(updatedTasks)

            var failureState = WebDAVSyncStateStore.shared.load()
            failureState.status = .failure
            failureState.currentOperation = .idle
            failureState.lastErrorSummary = message
            failureState.lastOperationSummary = "本轮同步部分失败"
            failureState.pendingUploadTaskCount = WebDAVTaskStore.shared.pendingUploadTaskCount()
            failureState.pendingDeleteTaskCount = WebDAVTaskStore.shared.pendingDeleteTaskCount()
            failureState.moduleResults = Array(moduleResults.values)
            WebDAVSyncStateStore.shared.save(failureState)
            throw error
        }
    }

    private func fetchRemoteState(using client: WebDAVClient) async throws -> WebDAVRemoteState {
        let data = try await client.download(remotePath: WebDAVRemoteState.remoteStatePath)
        return try JSONDecoder.webDAV.decode(WebDAVRemoteState.self, from: data)
    }

    private func triggerSyncIfNeeded() {
        guard !isSyncing, !isRestoring else {
            needsResync = true
            return
        }
        isSyncing = true
        Task {
            await self.runQueuedSync()
        }
    }

    private func refreshPendingCounts() {
        WebDAVSyncStateStore.shared.update { state in
            state.pendingUploadTaskCount = WebDAVTaskStore.shared.pendingUploadTaskCount()
            state.pendingDeleteTaskCount = WebDAVTaskStore.shared.pendingDeleteTaskCount()
            if state.status == .unconfigured, WebDAVConfigurationStore.shared.load().isComplete {
                state.status = .pendingInitialSync
            }
        }
    }

    private func currentOperation(hasUpload: Bool, deleteCount: Int) -> WebDAVOperation {
        switch (hasUpload, deleteCount > 0) {
        case (true, true):
            return .mixed
        case (true, false):
            return .upload
        case (false, true):
            return .delete
        default:
            return .idle
        }
    }

    private func operationSummary(hasUpload: Bool, deleteCount: Int) -> String {
        switch currentOperation(hasUpload: hasUpload, deleteCount: deleteCount) {
        case .mixed:
            return "正在上传并处理待删除任务"
        case .upload:
            return "正在上传本机记录"
        case .delete:
            return "正在同步远端删除"
        case .restore:
            return "正在从云端合并到本机"
        case .idle:
            return "空闲"
        }
    }

    private func summary(for results: [WebDAVModuleResult], fallback: String) -> String {
        let parts = results.compactMap { result -> String? in
            let total = result.uploadedCount + result.deletedCount + result.restoredCount
            guard total > 0 || result.failedCount > 0 else { return nil }
            return "\(result.module.displayName) \(total) 项，失败 \(result.failedCount)"
        }
        return parts.isEmpty ? fallback : parts.joined(separator: "；")
    }
}

enum WebDAVRestoreCoordinator {
    static func restore(remoteState: WebDAVRemoteState, client: WebDAVClient, fileManager: FileManager = .default) async throws -> [WebDAVModuleResult] {
        let tempRoot = fileManager.temporaryDirectory.appendingPathComponent("WebDAVRestore-\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempRoot) }

        // 下载阶段：仅把云端文件落到 tempRoot；不再在此累计 restoredCount。
        // 真正的 restoredCount / skippedCount 由 commitRestore 中的合并 helper 写入。
        var results = Dictionary(uniqueKeysWithValues: WebDAVModule.allCases.map { ($0, WebDAVModuleResult(module: $0)) })

        if remoteState.dictationExists {
            let data = try await client.download(remotePath: "dictation/history.json")
            _ = try JSONDecoder.webDAV.decode([DictationHistoryItem].self, from: data)
            let dir = tempRoot.appendingPathComponent("DictationHistory")
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent("history.json"), options: .atomic)
        }

        if !remoteState.meetings.isEmpty {
            let meetingsDir = tempRoot.appendingPathComponent("Meetings")
            try fileManager.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
            for meeting in remoteState.meetings {
                let localDir = meetingsDir.appendingPathComponent(meeting.directory)
                try fileManager.createDirectory(at: localDir, withIntermediateDirectories: true)
                let meetingData = try await client.download(remotePath: "meetings/\(meeting.directory)/meeting.json")
                _ = try JSONDecoder.webDAV.decode(Meeting.self, from: meetingData)
                try meetingData.write(to: localDir.appendingPathComponent("meeting.json"), options: .atomic)

                if let audioFileName = meeting.audioFileName {
                    let audioData = try await client.download(remotePath: "meetings/\(meeting.directory)/\(audioFileName)")
                    try audioData.write(to: localDir.appendingPathComponent(audioFileName), options: .atomic)
                }
            }
        }

        if !remoteState.voiceMemos.isEmpty {
            let memosDir = tempRoot.appendingPathComponent("VoiceMemos")
            try fileManager.createDirectory(at: memosDir, withIntermediateDirectories: true)
            for memoDirectory in remoteState.voiceMemos {
                let localDir = memosDir.appendingPathComponent(memoDirectory)
                try fileManager.createDirectory(at: localDir, withIntermediateDirectories: true)
                let memoData = try await client.download(remotePath: "voice-memos/\(memoDirectory)/memo.json")
                _ = try JSONDecoder.webDAV.decode(VoiceMemo.self, from: memoData)
                try memoData.write(to: localDir.appendingPathComponent("memo.json"), options: .atomic)
            }
        }

        try WebDAVLocalDataCoordinator.shared.performRestore {
            try commitRestore(from: tempRoot, results: &results, fileManager: fileManager)
        }
        return Array(results.values)
    }

    private static func commitRestore(from tempRoot: URL,
                                      results: inout [WebDAVModule: WebDAVModuleResult],
                                      fileManager: FileManager) throws {
        // 上次中断的 staged 残留先清理（合并是非破坏性的，无需回滚）
        try WebDAVRestoreRecovery.recoverIfNeeded(fileManager: fileManager)

        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let moduleNames = ["DictationHistory", "Meetings", "VoiceMemos"]
        let recoveryRoot = WebDAVRestoreRecovery.recoveryRoot(in: docs)
        let stagedRoot = recoveryRoot.appendingPathComponent("staged", isDirectory: true)

        try? fileManager.removeItem(at: recoveryRoot)
        try fileManager.createDirectory(at: stagedRoot, withIntermediateDirectories: true)

        for name in moduleNames {
            let src = tempRoot.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: src.path) else { continue }
            try fileManager.moveItem(at: src, to: stagedRoot.appendingPathComponent(name))
        }

        try WebDAVRestoreRecovery.saveMarker(moduleNames: moduleNames, in: docs, fileManager: fileManager)

        let stagedMeetings = stagedRoot.appendingPathComponent("Meetings")
        let stagedMemos    = stagedRoot.appendingPathComponent("VoiceMemos")
        let stagedHistory  = stagedRoot
            .appendingPathComponent("DictationHistory", isDirectory: true)
            .appendingPathComponent("history.json")

        let mAdded = mergeUUIDDirectories(
            stagedDir: stagedMeetings,
            targetDir: docs.appendingPathComponent("Meetings", isDirectory: true),
            fileManager: fileManager
        )
        results[.meetings, default: WebDAVModuleResult(module: .meetings)].restoredCount += mAdded.added
        results[.meetings, default: WebDAVModuleResult(module: .meetings)].skippedCount  += mAdded.skipped
        // 会议音频随子目录 move 一并搬入；统计上记入 meetings，meetingAudio 计数维持 0
        // （UI 用 module displayName 已对齐，不再重复计 audio）

        let vAdded = mergeUUIDDirectories(
            stagedDir: stagedMemos,
            targetDir: docs.appendingPathComponent("VoiceMemos", isDirectory: true),
            fileManager: fileManager
        )
        results[.voiceMemos, default: WebDAVModuleResult(module: .voiceMemos)].restoredCount += vAdded.added
        results[.voiceMemos, default: WebDAVModuleResult(module: .voiceMemos)].skippedCount  += vAdded.skipped

        let dAdded = mergeDictationHistory(
            stagedFile: stagedHistory,
            targetFile: docs
                .appendingPathComponent("DictationHistory", isDirectory: true)
                .appendingPathComponent("history.json"),
            fileManager: fileManager
        )
        results[.dictation, default: WebDAVModuleResult(module: .dictation)].restoredCount += dAdded.added
        results[.dictation, default: WebDAVModuleResult(module: .dictation)].skippedCount  += dAdded.skipped

        // 含 marker 一起清掉
        try? fileManager.removeItem(at: recoveryRoot)
    }

    /// 合并 staged 子目录到 target：以子目录名末段（id8）为身份键，本机已有 → 跳过；远端独有 → move 进 target。
    private static func mergeUUIDDirectories(stagedDir: URL,
                                             targetDir: URL,
                                             fileManager: FileManager) -> (added: Int, skipped: Int) {
        guard fileManager.fileExists(atPath: stagedDir.path) else { return (0, 0) }
        try? fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let localNames = (try? fileManager.contentsOfDirectory(atPath: targetDir.path)) ?? []
        var localIDs = Set<String>()
        for name in localNames { localIDs.insert(idSuffix(name)) }

        let stagedNames = (try? fileManager.contentsOfDirectory(atPath: stagedDir.path)) ?? []
        var added = 0
        var skipped = 0
        for name in stagedNames {
            let src = stagedDir.appendingPathComponent(name)
            let id8 = idSuffix(name)
            if localIDs.contains(id8) {
                try? fileManager.removeItem(at: src)
                skipped += 1
            } else {
                let dst = targetDir.appendingPathComponent(name)
                do {
                    try fileManager.moveItem(at: src, to: dst)
                    added += 1
                    localIDs.insert(id8)
                } catch {
                    try? fileManager.removeItem(at: src)
                }
            }
        }
        return (added, skipped)
    }

    /// directoryName 形如 `<slug>_<id8>`；取最后一个 `_` 之后部分小写化。无下划线则退化为整名。
    private static func idSuffix(_ name: String) -> String {
        if let r = name.range(of: "_", options: .backwards) {
            return String(name[r.upperBound...]).lowercased()
        }
        return name.lowercased()
    }

    /// DictationHistory 合并：按 id 求并集，本地已有的 id 保留本地版本，远端独有追加；按 createdAt 降序写回。
    private static func mergeDictationHistory(stagedFile: URL,
                                              targetFile: URL,
                                              fileManager: FileManager) -> (added: Int, skipped: Int) {
        guard fileManager.fileExists(atPath: stagedFile.path) else { return (0, 0) }
        let decoder = JSONDecoder.webDAV
        let stagedItems: [DictationHistoryItem] = (try? Data(contentsOf: stagedFile))
            .flatMap { try? decoder.decode([DictationHistoryItem].self, from: $0) } ?? []
        let localItems: [DictationHistoryItem] = (try? Data(contentsOf: targetFile))
            .flatMap { try? decoder.decode([DictationHistoryItem].self, from: $0) } ?? []
        if stagedItems.isEmpty { return (0, 0) }

        let localIDs = Set(localItems.map { $0.id })
        var merged = localItems
        var added = 0
        var skipped = 0
        for item in stagedItems {
            if localIDs.contains(item.id) {
                skipped += 1
            } else {
                merged.append(item)
                added += 1
            }
        }
        merged.sort { $0.createdAt > $1.createdAt }

        try? fileManager.createDirectory(at: targetFile.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
        if let data = try? JSONEncoder.webDAV.encode(merged) {
            try? data.write(to: targetFile, options: .atomic)
        }
        return (added, skipped)
    }
}

private struct WebDAVRestoreMarker: Codable {
    let moduleNames: [String]
}

enum WebDAVRestoreRecovery {
    static func recoverIfNeeded(fileManager: FileManager = .default) throws {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let recoveryRoot = recoveryRoot(in: docs)
        let markerURL = markerURL(in: docs)

        // 合并式 restore 不再做整目录替换，本地数据始终在原位。
        // 见到 marker 表示上次合并被中断 → 直接清掉 staged 残留即可，本地仍 consistent。
        guard fileManager.fileExists(atPath: markerURL.path) else { return }
        try? fileManager.removeItem(at: recoveryRoot)
    }

    static func saveMarker(moduleNames: [String], in docs: URL, fileManager: FileManager) throws {
        let marker = WebDAVRestoreMarker(moduleNames: moduleNames)
        let data = try JSONEncoder().encode(marker)
        let recoveryRoot = recoveryRoot(in: docs)
        try fileManager.createDirectory(at: recoveryRoot, withIntermediateDirectories: true)
        try data.write(to: markerURL(in: docs), options: .atomic)
    }

    static func recoveryRoot(in docs: URL) -> URL {
        docs
            .appendingPathComponent("WebDAVSync", isDirectory: true)
            .appendingPathComponent("RestoreRecovery", isDirectory: true)
    }

    static func markerURL(in docs: URL) -> URL {
        recoveryRoot(in: docs).appendingPathComponent("restore-marker.json")
    }
}

private extension JSONDecoder {
    static var webDAV: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension JSONEncoder {
    static var webDAV: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
