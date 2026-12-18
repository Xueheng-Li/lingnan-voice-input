import Foundation
import os

/// Process-wide registry of currently-recording memo / meeting IDs.
/// Used by `cleanupOrphans` paths to skip in-flight placeholders so a long
/// (>60s) active recording is never wiped by the launch / scenePhase scanner.
///
/// Thread-safe (OSAllocatedUnfairLock); cleanup runs on `Task.detached(.utility)`,
/// so this MUST be callable from any thread.
final class ActiveRecordingRegistry {
    static let shared = ActiveRecordingRegistry()

    private struct State {
        var memoIDs: Set<UUID> = []
        var meetingIDs: Set<UUID> = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    private init() {}

    func registerMemo(_ id: UUID) {
        lock.withLock { $0.memoIDs.insert(id) }
    }

    /// Atomic test-and-set（镜像 `tryRegisterMeeting`）：memo 未被持锁时注册并返回 true。
    func tryRegisterMemo(_ id: UUID) -> Bool {
        lock.withLock { $0.memoIDs.insert(id).inserted }
    }

    func unregisterMemo(_ id: UUID) {
        lock.withLock { _ = $0.memoIDs.remove(id) }
    }

    func registerMeeting(_ id: UUID) {
        lock.withLock { $0.meetingIDs.insert(id) }
    }

    /// Atomic test-and-set: registers the meeting id iff it is not already locked.
    /// Returns `true` when THIS caller acquired the lock. Eliminates the
    /// check-then-register race between the manual recovery path (MainActor) and
    /// the reconciler / ingest (actor / detached threads).
    func tryRegisterMeeting(_ id: UUID) -> Bool {
        lock.withLock { $0.meetingIDs.insert(id).inserted }
    }

    func unregisterMeeting(_ id: UUID) {
        lock.withLock { _ = $0.meetingIDs.remove(id) }
    }

    func isLocked(memo id: UUID) -> Bool {
        lock.withLock { $0.memoIDs.contains(id) }
    }

    func isLocked(meeting id: UUID) -> Bool {
        lock.withLock { $0.meetingIDs.contains(id) }
    }
}
