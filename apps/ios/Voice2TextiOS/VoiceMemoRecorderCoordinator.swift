import Foundation

@MainActor
final class VoiceMemoRecorderCoordinator {
    enum Owner: Equatable {
        case newMemoSheet(UUID)
        case detailAppend(UUID, UUID)

        var description: String {
            switch self {
            case .newMemoSheet:
                return "新建备忘"
            case .detailAppend:
                return "追加录音"
            }
        }
    }

    enum CoordinatorError: LocalizedError {
        case recorderBusy(String)
        case ownershipLost

        var errorDescription: String? {
            switch self {
            case let .recorderBusy(description):
                return "当前已有\(description)进行中，请先完成当前操作"
            case .ownershipLost:
                return "当前录音任务已失效，请重新开始"
            }
        }
    }

    /// 非抛出版本的尝试获取。返回值用枚举区分：
    /// - .acquired: 已成为 owner，调用方应继续 startRecording 流程
    /// - .alreadyOwned: 自己本来就是 owner（idempotent）
    /// - .busy(holder): 别人持有，UI 自己组合提示 + 提供「重试」按钮
    enum AcquireResult: Equatable {
        case acquired
        case alreadyOwned
        case busy(holder: String)
    }

    static let shared = VoiceMemoRecorderCoordinator()

    let recorder = VoiceMemoSegmentedRecorder.shared
    private var currentOwner: Owner?

    func startRecording(owner: Owner, audioOutputURL: URL? = nil) async throws {
        try acquire(owner: owner)
        do {
            try recorder.startRecording(audioOutputURL: audioOutputURL)
        } catch {
            releaseIfOwned(by: owner)
            throw error
        }
    }

    func stopRecording(owner: Owner) throws {
        guard currentOwner == owner else {
            throw CoordinatorError.ownershipLost
        }
        try recorder.stopRecording()
    }

    func awaitFinalizedSegments(owner: Owner) async throws -> [TranscriptSegment] {
        guard currentOwner == owner else {
            throw CoordinatorError.ownershipLost
        }
        let segments = await recorder.awaitAllSegments()
        releaseIfOwned(by: owner)
        return segments
    }

    func releaseIfOwned(by owner: Owner) {
        guard currentOwner == owner else { return }
        currentOwner = nil
    }

    /// Backward-compat async release. New code should use `releaseOwnership(by:)`.
    func forceStopIfOwned(by owner: Owner) async {
        guard currentOwner == owner else { return }
        recorder.forceStop()
        currentOwner = nil
    }

    // MARK: - New synchronous API (iter-1 fix)

    /// 同步检查 ownership（UI 状态判断专用）。
    func isOwned(by owner: Owner) -> Bool {
        currentOwner == owner
    }

    /// 当前持有者描述（供 UI 显示「XX 正在使用麦克风」的友好提示）。
    /// nil = 当前空闲。
    var currentOwnerDescription: String? {
        currentOwner?.description
    }

    /// 同步、非抛出的「释放并停止」。供 `onDisappear` / 同步 cleanup 使用，
    /// 避免依赖 `Task {}` 跨越 view 销毁。`recorder.forceStop()` 本身就是
    /// `@MainActor`-callable 同步方法，所以这里完全可以同步完成全部 cleanup。
    /// 等价于 `forceStopIfOwned(by:)` 的同步版本。新代码统一用这个。
    func releaseOwnership(by owner: Owner) {
        guard currentOwner == owner else { return }
        recorder.forceStop()
        currentOwner = nil
    }

    /// 「静默释放」：仅清 ownership，不动 recorder。幂等。
    func releaseSilently(by owner: Owner) {
        releaseIfOwned(by: owner)
    }

    /// 尝试获取 ownership，返回业务结果而不是抛错。
    /// 同步的 `releaseOwnership(by:)` 已覆盖所有 teardown 路径，不再做
    /// stale-owner self-heal，避免在 `tryAcquire` 与 `recorder.startRecording`
    /// 之间的异步窗口里把刚获取的 owner 误判为遗弃；偶发竞态由 detail view
    /// 的 120ms 自动重试覆盖。
    func tryAcquire(owner: Owner) -> AcquireResult {
        if let cur = currentOwner {
            if cur == owner { return .alreadyOwned }
            return .busy(holder: cur.description)
        }
        currentOwner = owner
        return .acquired
    }

    private func acquire(owner: Owner) throws {
        switch tryAcquire(owner: owner) {
        case .acquired, .alreadyOwned:
            return
        case .busy(let holder):
            throw CoordinatorError.recorderBusy(holder)
        }
    }
}
