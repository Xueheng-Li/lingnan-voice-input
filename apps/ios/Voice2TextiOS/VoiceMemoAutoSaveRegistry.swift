import Foundation

/// Tracks per-memo auto-save flows that outlive the originating view.
///
/// Used by `VoiceMemoDetailView.performAutoSaveOnDisappear` to ensure that
/// rapid re-entry into the same memo (or rapid tab-switch back) doesn't spawn
/// a duplicate auto-save task or double-fire the success toast.
///
/// Lives on `@MainActor` because all detail-view state transitions hit the
/// main thread and the detached save task hops to MainActor before checking
/// in / checking out. In-memory only — App relaunch resets the set, which is
/// fine: the storage write itself is idempotent and the toast is informational.
@MainActor
final class VoiceMemoAutoSaveRegistry {
    static let shared = VoiceMemoAutoSaveRegistry()

    private var inFlight: Set<UUID> = []

    private init() {}

    /// Returns true if registration succeeded; false if a save is already in
    /// flight for this memo (caller should skip spawning a duplicate task).
    @discardableResult
    func register(memoId: UUID) -> Bool {
        if inFlight.contains(memoId) { return false }
        inFlight.insert(memoId)
        return true
    }

    func unregister(memoId: UUID) {
        inFlight.remove(memoId)
    }

    func isInFlight(memoId: UUID) -> Bool {
        inFlight.contains(memoId)
    }
}
