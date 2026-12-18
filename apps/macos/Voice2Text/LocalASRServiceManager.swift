import Foundation

enum LocalASRServiceState: Equatable {
    case stopped
    case starting(detail: String)
    case loadingModel(detail: String)
    case running
    case stopping
    case error(String)
}

extension LocalASRServiceState {
    var isError: Bool {
        if case .error = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .starting, .loadingModel, .stopping:
            return true
        case .stopped, .running, .error:
            return false
        }
    }

    var detailText: String? {
        switch self {
        case .starting(let detail), .loadingModel(let detail):
            return detail
        case .error(let detail):
            return detail
        case .stopped, .running, .stopping:
            return nil
        }
    }
}

@MainActor
final class LocalASRServiceManager {

    nonisolated static let localPort: Int = 19527
    nonisolated static let localBaseURL = URL(string: "http://127.0.0.1:19527")!

    private(set) var state: LocalASRServiceState = .stopped
    var onStateChanged: (() -> Void)?

    private var serverProcess: Process?
    private var observedProcessPID: Int32?
    private var processMonitorTask: Task<Void, Never>?
    private var logFileHandle: FileHandle?

    nonisolated private static let defaultsKeyPreviousBaseURL = "localASR_previousBaseURL"
    nonisolated private static let defaultsKeyPreviousBaseURLSentinel = "__DEFAULT__"
    /// Path to the Python interpreter for the local MLX ASR service.
    /// Respects `LINGNAN_ASR_PYTHON` first, then auto-detects common Conda/Homebrew locations.
    nonisolated static let condaPython: String = {
        if let envPy = ProcessInfo.processInfo.environment["LINGNAN_ASR_PYTHON"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPy.isEmpty,
           FileManager.default.fileExists(atPath: envPy) {
            return envPy
        }
        let home = NSHomeDirectory()
        let candidates = [
            home + "/miniconda3/envs/lingnan-asr/bin/python",
            home + "/anaconda3/envs/lingnan-asr/bin/python",
            home + "/miniforge3/envs/lingnan-asr/bin/python",
            home + "/miniconda3/envs/sci/bin/python",
            home + "/anaconda3/envs/sci/bin/python",
            home + "/miniforge3/envs/sci/bin/python",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
    }()

    /// Locally-downloaded MLX ASR model (via ModelScope). When present, the app-started
    /// service points `MLX_ASR_MODEL` here to avoid any HuggingFace fetch on launch.
    nonisolated private static let localModelDir = NSHomeDirectory() + "/models/Qwen3-ASR-1.7B-8bit"
    private static let maxStartupAttempts = 150  // 300s for first-time model download
    private static let startupPollIntervalNanoseconds: UInt64 = 2_000_000_000

    func startService() async {
        guard !state.isBusy else { return }

        guard let serviceDir = serviceDirPath() else {
            transition(to: .error("找不到 local-asr-service 目录"))
            return
        }

        guard FileManager.default.fileExists(atPath: Self.condaPython) else {
            transition(to: .error("找不到 conda sci 环境: \(Self.condaPython)"))
            return
        }

        if await checkHealthOnce() {
            // Service already running — transition immediately, find PID in background
            transition(to: .running)
            Task.detached { [weak self] in
                let pid = await Self.findServicePID()
                await MainActor.run {
                    guard let self, self.state == .running else { return }
                    self.observedProcessPID = pid
                    if let pid {
                        self.startObservedProcessMonitor(pid: pid)
                    }
                }
            }
            return
        }

        transition(to: .starting(detail: "检查本地 ASR 环境…"))

        if let preflightError = await dependencyPreflightError(serviceDir: serviceDir) {
            transition(to: .error(preflightError))
            return
        }

        if let existingPID = await existingServicePID() {
            observedProcessPID = existingPID
            let detail = Self.statusDetail(from: readLogTail(serviceDir: serviceDir)) ?? "检测到已有本地 ASR 进程，等待模型就绪…"
            transition(to: .loadingModel(detail: detail))
            await waitUntilReady(serviceDir: serviceDir, managedProcess: nil, observedPID: existingPID)
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.condaPython)
        process.arguments = [
            "-m", "uvicorn", "server:app",
            "--host", "127.0.0.1",
            "--port", "\(Self.localPort)",
            "--log-level", "info",
        ]
        process.currentDirectoryURL = URL(fileURLWithPath: serviceDir)
        var environment = ProcessInfo.processInfo.environment
        // Strip proxy env vars so HF downloads go direct to mirror
        for key in ["ALL_PROXY", "HTTPS_PROXY", "HTTP_PROXY", "all_proxy", "https_proxy", "http_proxy", "NO_PROXY", "no_proxy"] {
            environment.removeValue(forKey: key)
        }
        // Use HF mirror for China network (server.py also sets this as fallback)
        if environment["HF_ENDPOINT"] == nil {
            environment["HF_ENDPOINT"] = "https://hf-mirror.com"
        }
        // Prefer a locally-downloaded model (ModelScope) so launch never hits HF.
        if environment["MLX_ASR_MODEL"] == nil,
           FileManager.default.fileExists(atPath: Self.localModelDir) {
            environment["MLX_ASR_MODEL"] = Self.localModelDir
        }
        process.environment = environment
        configureLogging(for: process, serviceDir: serviceDir)

        do {
            try process.run()
            serverProcess = process
        } catch {
            closeLogHandle()
            transition(to: .error("启动失败: \(error.localizedDescription)"))
            return
        }

        startProcessMonitor(process)
        transition(to: .starting(detail: "本地 ASR 服务已启动，等待模型加载…"))
        await waitUntilReady(serviceDir: serviceDir, managedProcess: process, observedPID: nil)
    }

    func stopService() async {
        guard state == .running || state.isError || state.isBusy else { return }

        transition(to: .stopping)
        processMonitorTask?.cancel()

        if let process = serverProcess, process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        if let observedProcessPID, isProcessRunning(observedProcessPID) {
            kill(observedProcessPID, SIGTERM)
            let deadline = Date().addingTimeInterval(5)
            while isProcessRunning(observedProcessPID) && Date() < deadline {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if isProcessRunning(observedProcessPID) {
                kill(observedProcessPID, SIGKILL)
            }
        }

        closeLogHandle()
        serverProcess = nil
        observedProcessPID = nil
        if Self.isLocalEndpointSelected() {
            Self.restorePreviousEndpoint()
        }
        transition(to: .stopped)
    }

    func switchToLocalEndpoint() {
        guard state == .running else { return }
        Self.switchToLocalEndpoint()
        onStateChanged?()
    }

    func switchBackToPreviousEndpoint() {
        Self.restorePreviousEndpoint()
        onStateChanged?()
    }

    func terminate() {
        if let process = serverProcess, process.isRunning {
            process.terminate()
        }
        observedProcessPID = nil
        processMonitorTask?.cancel()
        closeLogHandle()
    }

    var isUsingLocalEndpoint: Bool {
        Self.isLocalEndpointSelected()
    }

    var canSwitchToLocalEndpoint: Bool {
        state == .running && !isUsingLocalEndpoint
    }

    var canSwitchBackToPreviousEndpoint: Bool {
        isUsingLocalEndpoint && Self.hasPreviousEndpoint()
    }

    nonisolated static func isLocalEndpointSelected(in defaults: UserDefaults = .standard) -> Bool {
        guard let config = try? ASRService.validatedConfig(from: defaults) else { return false }
        return config.baseURL == localBaseURL
    }

    nonisolated static func hasPreviousEndpoint(in defaults: UserDefaults = .standard) -> Bool {
        defaults.string(forKey: defaultsKeyPreviousBaseURL) != nil
    }

    nonisolated static func switchToLocalEndpoint(in defaults: UserDefaults = .standard) {
        let currentURL = defaults.string(forKey: ASRService.defaultsKey)
        if currentURL != localBaseURL.absoluteString {
            if let currentURL, !currentURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defaults.set(currentURL, forKey: defaultsKeyPreviousBaseURL)
            } else {
                defaults.set(defaultsKeyPreviousBaseURLSentinel, forKey: defaultsKeyPreviousBaseURL)
            }
        }
        defaults.set(localBaseURL.absoluteString, forKey: ASRService.defaultsKey)
    }

    nonisolated static func restorePreviousEndpoint(in defaults: UserDefaults = .standard) {
        let previous = defaults.string(forKey: defaultsKeyPreviousBaseURL)
        if previous == defaultsKeyPreviousBaseURLSentinel || previous?.isEmpty == true || previous == nil {
            defaults.removeObject(forKey: ASRService.defaultsKey)
        } else if let previous {
            defaults.set(previous, forKey: ASRService.defaultsKey)
        }
        defaults.removeObject(forKey: defaultsKeyPreviousBaseURL)
    }

    nonisolated static func statusDetail(from logTail: String) -> String? {
        let trimmed = logTail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowercased = trimmed.lowercased()
        if lowercased.contains("no module named uvicorn") {
            return "缺少 Python 依赖 uvicorn，请检查 sci 环境"
        }
        if lowercased.contains("no module named 'mlx_audio'") || lowercased.contains("no module named mlx_audio") || lowercased.contains("no module named 'mlx'") {
            return "缺少 Python 依赖 mlx-audio，请在 sci 环境安装: pip install mlx-audio[stt]"
        }
        if lowercased.contains("fetching") {
            return "首次加载模型中，正在下载权重…"
        }
        if lowercased.contains("loading mlx model") {
            return "正在加载本地 MLX ASR 模型…"
        }
        if lowercased.contains("downloading") && (lowercased.contains("qwen") || lowercased.contains("mlx-community")) {
            return "正在下载 MLX 模型（约 2.3 GB，仅首次）…"
        }
        if lowercased.contains("application startup failed") {
            return "本地 ASR 启动失败，请查看日志"
        }
        if lowercased.contains("traceback") {
            return "本地 ASR 启动报错，请查看日志"
        }

        let lastLine = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty }
        return lastLine
    }

    private func transition(to newState: LocalASRServiceState) {
        state = newState
        onStateChanged?()
    }

    private func waitUntilReady(serviceDir: String, managedProcess: Process?, observedPID: Int32?) async {
        for _ in 1...Self.maxStartupAttempts {
            guard state.isBusy else { return }

            if await checkHealthOnce() {
                if let observedPID {
                    observedProcessPID = observedPID
                    startObservedProcessMonitor(pid: observedPID)
                }
                transition(to: .running)
                return
            }

            let logTail = readLogTail(serviceDir: serviceDir)
            if let fatalError = fatalStartupError(from: logTail) {
                cleanupAfterFailedStart(process: managedProcess)
                transition(to: .error(fatalError))
                return
            }

            if let process = managedProcess, !process.isRunning {
                cleanupAfterFailedStart(process: process)
                transition(to: .error(exitSummary(from: logTail, fallback: "本地 ASR 进程意外退出")))
                return
            }

            if let observedPID, !isProcessRunning(observedPID) {
                cleanupAfterFailedStart(process: nil)
                transition(to: .error(exitSummary(from: logTail, fallback: "检测到已有本地 ASR 进程退出")))
                return
            }

            let detail = Self.statusDetail(from: logTail) ?? "正在等待本地 ASR 模型就绪…"
            transition(to: .loadingModel(detail: detail))
            try? await Task.sleep(nanoseconds: Self.startupPollIntervalNanoseconds)
        }

        let logTail = readLogTail(serviceDir: serviceDir)
        cleanupAfterFailedStart(process: managedProcess)
        let detail = Self.statusDetail(from: logTail) ?? "启动超时（本地模型仍未就绪）"
        transition(to: .error(detail))
    }

    private func cleanupAfterFailedStart(process: Process?) {
        processMonitorTask?.cancel()
        if let process, process.isRunning {
            process.terminate()
        }
        closeLogHandle()
        serverProcess = nil
        observedProcessPID = nil
    }

    private func startProcessMonitor(_ process: Process) {
        processMonitorTask?.cancel()
        processMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }

                if !process.isRunning {
                    await MainActor.run {
                        guard let self else { return }
                        guard self.state == .running else { return }
                        let logTail = self.readLogTail(serviceDir: self.serviceDirPath() ?? "")
                        self.serverProcess = nil
                        self.transition(to: .error(self.exitSummary(from: logTail, fallback: "本地 ASR 进程意外退出")))
                    }
                    return
                }
            }
        }
    }

    private func startObservedProcessMonitor(pid: Int32) {
        processMonitorTask?.cancel()
        processMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                guard self?.isProcessRunning(pid) == true else {
                    await MainActor.run {
                        guard let self else { return }
                        guard self.state == .running else { return }
                        self.observedProcessPID = nil
                        if Self.isLocalEndpointSelected() {
                            Self.restorePreviousEndpoint()
                        }
                        self.transition(to: .error("本地 ASR 进程已退出"))
                    }
                    return
                }
            }
        }
    }

    private func checkHealthOnce() async -> Bool {
        let url = Self.localBaseURL.appendingPathComponent("v1/models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return false
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dataArray = json["data"] as? [[String: Any]],
                  !dataArray.isEmpty else {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    private func dependencyPreflightError(serviceDir: String) async -> String? {
        let script = "import fastapi, uvicorn, mlx_audio; from mlx_audio.stt.utils import load_model; print('ok')"
        let result = await Self.runProcess(
            executablePath: Self.condaPython,
            arguments: ["-c", script],
            currentDirectoryPath: serviceDir
        )

        switch result {
        case .failure(let error):
            return "无法执行 sci 环境 Python: \(error.localizedDescription)"
        case .success(let payload):
            guard payload.status == 0 else {
                return Self.statusDetail(from: payload.output) ?? "本地 ASR 依赖检查失败"
            }
            return nil
        }
    }

    private func configureLogging(for process: Process, serviceDir: String) {
        let logPath = serviceDir + "/server.log"
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        closeLogHandle()
        if let logHandle = FileHandle(forWritingAtPath: logPath) {
            logHandle.seekToEndOfFile()
            process.standardOutput = logHandle
            process.standardError = logHandle
            logFileHandle = logHandle
        }
    }

    private func closeLogHandle() {
        try? logFileHandle?.close()
        logFileHandle = nil
    }

    private func readLogTail(serviceDir: String, lineLimit: Int = 40) -> String {
        guard !serviceDir.isEmpty else { return "" }
        let logPath = serviceDir + "/server.log"
        guard let content = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            return ""
        }
        let lines = content.components(separatedBy: .newlines).suffix(lineLimit)
        return lines.joined(separator: "\n")
    }

    private func fatalStartupError(from logTail: String) -> String? {
        let detail = Self.statusDetail(from: logTail)
        let lowercased = logTail.lowercased()
        if lowercased.contains("no module named") || lowercased.contains("application startup failed") {
            return detail ?? "本地 ASR 启动失败"
        }
        return nil
    }

    private func exitSummary(from logTail: String, fallback: String) -> String {
        Self.statusDetail(from: logTail) ?? fallback
    }

    nonisolated static func matchingLocalASRPID(in psOutput: String) -> Int32? {
        for line in psOutput.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains(condaPython),
                  trimmed.contains("-m uvicorn"),
                  trimmed.contains("server:app"),
                  trimmed.contains("--port \(localPort)") else {
                continue
            }

            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            if let pidString = parts.first, let pid = Int32(String(pidString)) {
                return pid
            }
        }
        return nil
    }

    private func existingServicePID() async -> Int32? {
        let result = await Self.runProcess(
            executablePath: "/bin/ps",
            arguments: ["-axo", "pid=,command="],
            currentDirectoryPath: nil
        )
        guard case .success(let payload) = result else {
            return nil
        }
        return Self.matchingLocalASRPID(in: payload.output)
    }

    /// Non-MainActor version for background PID lookup
    nonisolated private static func findServicePID() async -> Int32? {
        let result = await runProcess(
            executablePath: "/bin/ps",
            arguments: ["-axo", "pid=,command="],
            currentDirectoryPath: nil
        )
        guard case .success(let payload) = result else {
            return nil
        }
        return matchingLocalASRPID(in: payload.output)
    }

    private func isProcessRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    private func serviceDirPath() -> String? {
        var candidates: [String] = []
        if let envDir = ProcessInfo.processInfo.environment["LINGNAN_ASR_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envDir.isEmpty {
            candidates.append(envDir)
        }
        let home = NSHomeDirectory()
        candidates.append(contentsOf: [
            home + "/lingnan-voice-input/services/local-asr",
            home + "/PythonProjects/lingnan-voice-input/services/local-asr",
            Bundle.main.bundlePath + "/../../../services/local-asr",
            Bundle.main.bundlePath + "/../../../../services/local-asr",
        ])
        for path in candidates {
            if FileManager.default.fileExists(atPath: path + "/server.py") {
                return path
            }
        }
        return nil
    }

    private nonisolated static func runProcess(
        executablePath: String,
        arguments: [String],
        currentDirectoryPath: String?
    ) async -> Result<(output: String, status: Int32), Error> {
        await Task.detached(priority: .utility) {
            let output = runProcessSync(
                executablePath: executablePath,
                arguments: arguments,
                currentDirectoryPath: currentDirectoryPath
            )
            if let output {
                return .success((output: output.output, status: output.status))
            }
            return .failure(NSError(domain: "LocalASRServiceManager", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "进程启动失败"
            ]))
        }.value
    }

    private nonisolated static func runProcessSync(
        executablePath: String,
        arguments: [String],
        currentDirectoryPath: String?
    ) -> (output: String, status: Int32)? {
        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let currentDirectoryPath {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectoryPath)
        }
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return (output, process.terminationStatus)
    }
}
