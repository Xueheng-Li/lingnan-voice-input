import Foundation

enum ASRRemoteServiceState: Equatable {
    case unknown          // 初始/无法判断
    case checking         // 正在查询
    case active           // 服务运行中
    case inactive         // 服务已停止
    case starting         // 正在启动（start 命令已发出，尚未确认 active）
    case stopping         // 正在停止（stop 命令已发出，尚未确认 inactive）
    case unreachable      // SSH 连接失败
}

/// 远程 ASR 服务管理器（SSH 控制 systemd 服务）
/// 所有属性和方法在 @MainActor 上下文中读写，线程安全
@MainActor
final class ASRServiceManager {
    /// 当前服务状态，只在主线程读写
    private(set) var serviceState: ASRRemoteServiceState = .unknown

    static let sshHostDefaultsKey = "asrRemoteSSHHost"

    // 远程 SSH 目标：通过 UserDefaults (`asrRemoteSSHHost`) 或环境变量 `ASR_REMOTE_SSH_HOST` 配置（格式 user@host）
    private var sshHost: String {
        if let saved = UserDefaults.standard.string(forKey: Self.sshHostDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        return ProcessInfo.processInfo.environment["ASR_REMOTE_SSH_HOST"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    private let sshPath = "/usr/bin/ssh"

    // 超时配置
    private let checkTimeoutSec: Double = 10
    private let controlTimeoutSec: Double = 15

    /// 状态变化时的回调，在主线程执行
    var onStateChanged: (() -> Void)?

    // MARK: - Public API

    /// 查询当前服务状态
    func refreshStatus() async {
        serviceState = .checking
        onStateChanged?()

        let (code, output) = await runSSH(
            "systemctl --user is-active vllm-asr",
            timeout: checkTimeoutSec
        )

        if Self.isSSHError(code) {
            serviceState = .unreachable
        } else if output == "active" {
            serviceState = .active
        } else {
            // is-active 对 inactive/failed/unknown 均返回非 0
            serviceState = .inactive
        }
        onStateChanged?()
    }

    /// 启动服务，然后轮询健康检查确认就绪
    func startService() async {
        serviceState = .starting
        onStateChanged?()

        let (code, _) = await runSSH(
            "systemctl --user start vllm-asr",
            timeout: controlTimeoutSec
        )

        if Self.isSSHError(code) {
            serviceState = .unreachable
            onStateChanged?()
            return
        }

        // start 命令只触发启动信号，用健康检查轮询确认服务就绪
        // 先检查再 sleep，服务快速就绪时无需等待；每 4 秒最多 15 次（60 秒上限）
        let maxAttempts = 15
        let intervalNanoseconds: UInt64 = 4_000_000_000  // 4s

        for _ in 0..<maxAttempts {
            // 如果状态被外部改变（例如用户触发停止），停止轮询
            guard serviceState == .starting else { return }

            let isHealthy = await checkHealthOnce()
            if isHealthy {
                serviceState = .active
                onStateChanged?()
                return
            }

            do {
                try await Task.sleep(nanoseconds: intervalNanoseconds)
            } catch {
                // Task 被取消，立即退出轮询
                return
            }
        }

        // 超时仍未就绪，回退到 refreshStatus() 获取实际状态
        await refreshStatus()
    }

    /// 停止服务，然后确认已停止
    func stopService() async {
        serviceState = .stopping
        onStateChanged?()

        let (code, _) = await runSSH(
            "systemctl --user stop vllm-asr",
            timeout: controlTimeoutSec
        )

        if Self.isSSHError(code) {
            serviceState = .unreachable
            onStateChanged?()
        } else {
            // systemctl stop 是同步等待退出的，命令成功即视为 inactive
            // 直接设状态，避免额外一次 SSH 往返（约 10s 延迟）
            serviceState = .inactive
            onStateChanged?()
        }
    }

    // MARK: - Private Helpers

    /// 执行单次 HTTP 健康检查，返回是否成功
    private func checkHealthOnce() async -> Bool {
        do {
            _ = try await ASRService.checkHealth()
            return true
        } catch {
            return false
        }
    }

    /// 执行 SSH 命令，返回 (exitCode, stdout)
    /// SSH 出错（连接失败/认证失败/超时）判断
    /// exitCode: -1 = Process 启动失败, -2 = 超时, 255 = SSH 协议错误（auth/connection）
    private static func isSSHError(_ code: Int32) -> Bool {
        code == -1 || code == -2 || code == 255
    }

    /// 执行 SSH 命令，返回 (exitCode, stdout)
    /// exitCode -1 = 启动失败；exitCode -2 = 超时被 terminate；255 = SSH 协议错误
    private func runSSH(_ remoteCmd: String, timeout: Double) async -> (Int32, String) {
        let host = self.sshHost
        guard !host.isEmpty else {
            return (255, "")
        }
        return await withCheckedContinuation { continuation in
            Task.detached(priority: .utility) { [sshPath = self.sshPath, sshHost = host] in
                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()  // 丢弃 stderr，但必须接管避免缓冲区满挂起

                process.executableURL = URL(fileURLWithPath: sshPath)
                process.arguments = [
                    "-o", "ConnectTimeout=5",
                    "-o", "BatchMode=yes",
                    "-o", "StrictHostKeyChecking=no",
                    sshHost,
                    remoteCmd
                ]
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (-1, ""))
                    return
                }

                // 超时保护：在 detached 后台线程用 Thread.sleep 轮询
                let deadline = Date().addingTimeInterval(timeout)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                }

                if process.isRunning {
                    process.terminate()
                    // 等待真正退出，防止僵尸进程
                    process.waitUntilExit()
                    continuation.resume(returning: (-2, ""))
                    return
                }

                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (process.terminationStatus, output))
            }
        }
    }
}
