import AppKit
import Foundation

struct AudioSessionFeedbackSpec: Equatable, Sendable {
    let symbolName: String
    let title: String
    let detail: String
    let statusText: String
    let tooltipText: String
    let inputMenuLine: String?
    let accessibilityAnnouncement: String
}

@MainActor
protocol AudioSessionFeedbackPresenting: AnyObject {
    func show(_ spec: AudioSessionFeedbackSpec, kind: CaretHUDWindow.Kind)
    func hide(kind: CaretHUDWindow.Kind)
    func announce(_ message: String, priority: NSAccessibilityPriorityLevel)
    /// R-4: 「已取消」 bubble for a cancelled recording when no capsule is shown (「仅光标圆点」).
    func showSessionCancelled(detail: String?)
}

extension AudioSessionFeedbackPresenting {
    func showSessionCancelled(detail: String?) {}
}

@MainActor
final class SystemAudioSessionFeedbackPresenter: AudioSessionFeedbackPresenting {
    static let shared = SystemAudioSessionFeedbackPresenter()

    private init() {}

    func show(_ spec: AudioSessionFeedbackSpec, kind: CaretHUDWindow.Kind) {
        guard !RuntimeEnvironment.isRunningTests else { return }
        CaretHUDWindow.shared.show(
            symbolName: spec.symbolName,
            text: spec.title,
            subtext: spec.detail,
            tintColor: kind == .startup ? .secondaryLabelColor : .systemOrange,
            kind: kind
        )
    }

    func hide(kind: CaretHUDWindow.Kind) {
        CaretHUDWindow.shared.hide(kind: kind)
    }

    func showSessionCancelled(detail: String?) {
        guard !RuntimeEnvironment.isRunningTests else { return }
        CaretHUDWindow.shared.show(
            symbolName: "xmark.circle",
            text: "已取消",
            subtext: detail,
            autoHideAfter: 1.2,
            tintColor: .secondaryLabelColor,
            kind: .transient
        )
    }

    func announce(_ message: String, priority: NSAccessibilityPriorityLevel) {
        guard !RuntimeEnvironment.isRunningTests else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue
            ]
        )
    }
}

final class DictationSessionToken: @unchecked Sendable {
    let id: UInt64
    private let lock = NSLock()
    private var valid = true

    init(id: UInt64) {
        self.id = id
    }

    var isValid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return valid
    }

    func invalidate() {
        lock.lock()
        valid = false
        lock.unlock()
    }
}

final class DictationWorkToken: @unchecked Sendable {
    let id: UInt64
    let sessionToken: DictationSessionToken
    private let lock = NSLock()
    private var valid = true

    init(id: UInt64, sessionToken: DictationSessionToken) {
        self.id = id
        self.sessionToken = sessionToken
    }

    var isValid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return valid && sessionToken.isValid
    }

    func invalidate() {
        lock.lock()
        valid = false
        lock.unlock()
    }
}

final class DictationOperationSlot {
    private(set) var current: DictationWorkToken?

    var isOccupied: Bool { current != nil }

    @discardableResult
    func begin(_ token: DictationWorkToken) -> Bool {
        guard current == nil else { return false }
        current = token
        return true
    }

    func owns(_ token: DictationWorkToken) -> Bool {
        current === token && token.isValid
    }

    func finishIfOwned(_ token: DictationWorkToken) {
        guard current === token else { return }
        token.invalidate()
        current = nil
    }

    func reset() {
        current?.invalidate()
        current = nil
    }
}

/// Queue-confined generation gate for all text insertion. Advancing the generation is itself a
/// queue barrier: an action already executing finishes before a new session may start, while an old
/// action enqueued after that barrier observes a generation mismatch and is discarded.
final class DictationInsertionExecutor: @unchecked Sendable {
    let queue: DispatchQueue
    private var queueGeneration: UInt64 = 0
    #if DEBUG
    private let debugLock = NSLock()
    private var debugPendingQueueItems = 0
    #endif

    init(queue: DispatchQueue = DispatchQueue(label: "com.voice2text.insertion", qos: .userInitiated)) {
        self.queue = queue
    }

    func advanceGeneration() async -> UInt64 {
        await withCheckedContinuation { continuation in
            #if DEBUG
            self.debugMarkEnqueued()
            #endif
            queue.async {
                #if DEBUG
                defer { self.debugMarkFinished() }
                #endif
                self.queueGeneration &+= 1
                continuation.resume(returning: self.queueGeneration)
            }
        }
    }

    struct Receipt: Equatable, Sendable {
        let accepted: Bool
        let executed: Bool
        let stateCommitted: Bool

        static let rejected = Receipt(accepted: false, executed: false, stateCommitted: false)
        static let executed = Receipt(accepted: true, executed: true, stateCommitted: false)
        static let committed = Receipt(accepted: true, executed: true, stateCommitted: true)
    }

    @discardableResult
    func perform(
        generation: UInt64,
        isValid: @escaping @Sendable () -> Bool,
        _ operation: @escaping @Sendable () -> Void
    ) async -> Receipt {
        await withCheckedContinuation { continuation in
            #if DEBUG
            self.debugMarkEnqueued()
            #endif
            queue.async {
                #if DEBUG
                defer { self.debugMarkFinished() }
                #endif
                guard self.queueGeneration == generation, isValid() else {
                    continuation.resume(returning: .rejected)
                    return
                }
                operation()
                continuation.resume(returning: .executed)
            }
        }
    }

    /// Execute one insertion and commit its AppState effects as a single generation transaction.
    /// The queue remains occupied until the MainActor commit finishes, so a stop/reset barrier cannot
    /// finalize the clipboard or open a replacement session between the paste and its bookkeeping.
    @discardableResult
    func performTransaction(
        generation: UInt64,
        isValid: @escaping @Sendable () -> Bool,
        operation: @escaping @Sendable () -> Void,
        commit: @escaping @MainActor @Sendable () -> Bool
    ) async -> Receipt {
        await withCheckedContinuation { continuation in
            #if DEBUG
            self.debugMarkEnqueued()
            #endif
            queue.async {
                #if DEBUG
                defer { self.debugMarkFinished() }
                #endif
                guard self.queueGeneration == generation, isValid() else {
                    continuation.resume(returning: .rejected)
                    return
                }
                operation()

                let commitFinished = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    let committed = commit()
                    continuation.resume(returning: committed ? .committed : .executed)
                    commitFinished.signal()
                }
                commitFinished.wait()
            }
        }
    }

    /// P3: transaction whose queue-side operation returns a value (e.g. the insertion-target decision)
    /// that the MainActor commit consumes. Same admission / barrier semantics as `performTransaction`:
    /// the decision and the physical action happen in one queue closure, and the queue stays occupied
    /// until the commit finishes. Returns the operation's value when admitted, nil when rejected.
    func performTransaction<Outcome: Sendable>(
        generation: UInt64,
        isValid: @escaping @Sendable () -> Bool,
        operation: @escaping @Sendable () -> Outcome,
        commit: @escaping @MainActor @Sendable (Outcome) -> Bool
    ) async -> (receipt: Receipt, outcome: Outcome?) {
        await withCheckedContinuation { continuation in
            #if DEBUG
            self.debugMarkEnqueued()
            #endif
            queue.async {
                #if DEBUG
                defer { self.debugMarkFinished() }
                #endif
                guard self.queueGeneration == generation, isValid() else {
                    continuation.resume(returning: (Receipt.rejected, nil))
                    return
                }
                let outcome = operation()

                let commitFinished = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    let committed = commit(outcome)
                    continuation.resume(returning: (committed ? Receipt.committed : Receipt.executed, outcome))
                    commitFinished.signal()
                }
                commitFinished.wait()
            }
        }
    }

    func enqueue(
        generation: UInt64,
        isValid: @escaping @Sendable () -> Bool,
        _ operation: @escaping @Sendable () -> Void
    ) {
        queue.async {
            guard self.queueGeneration == generation, isValid() else { return }
            operation()
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Must be called by work already executing on `queue`, which makes check + keystroke atomic
    /// relative to `advanceGeneration()`.
    func isCurrentOnQueue(_ generation: UInt64) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return queueGeneration == generation
    }

    #if DEBUG
    var debugPendingItemCount: Int {
        debugLock.lock()
        defer { debugLock.unlock() }
        return debugPendingQueueItems
    }

    func debugBlockQueue(entered: OneShotResult<Void>, release: DispatchSemaphore) {
        queue.async {
            entered.resolve(())
            release.wait()
        }
    }

    private func debugMarkEnqueued() {
        debugLock.lock()
        debugPendingQueueItems += 1
        debugLock.unlock()
    }

    private func debugMarkFinished() {
        debugLock.lock()
        debugPendingQueueItems -= 1
        debugLock.unlock()
    }
    #endif
}

final class SessionBoundProvisionalKeystrokeSink: ProvisionalKeystrokeSink {
    private let sessionToken: DictationSessionToken
    private let base: ProvisionalKeystrokeSink
    private let isExecutionCurrent: @Sendable () -> Bool

    init(
        sessionToken: DictationSessionToken,
        base: ProvisionalKeystrokeSink,
        isExecutionCurrent: @escaping @Sendable () -> Bool = { true }
    ) {
        self.sessionToken = sessionToken
        self.base = base
        self.isExecutionCurrent = isExecutionCurrent
    }

    func backspace(_ count: Int) {
        guard sessionToken.isValid, isExecutionCurrent() else { return }
        base.backspace(count)
    }

    func type(_ text: String) {
        guard sessionToken.isValid, isExecutionCurrent() else { return }
        base.type(text)
    }

    func performEdit(backspaces: Int, inserted: String) {
        guard sessionToken.isValid, isExecutionCurrent() else { return }
        // The edit is indivisible after this entrance check. A reset may invalidate the token while
        // backspaces are being emitted, but its generation barrier waits for the whole queue closure.
        if backspaces > 0 { base.backspace(backspaces) }
        if !inserted.isEmpty { base.type(inserted) }
    }
}
