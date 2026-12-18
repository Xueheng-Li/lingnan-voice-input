import AppKit
import Carbon.HIToolbox

// MARK: - P2 Esc 取消：会话级拦截 tap（design_interaction §2.1–2.2，design_tech §1.3，D10）

/// One keyboard event as seen by the Esc tap (plain values, unit-testable).
struct EscKeyEvent: Equatable {
    var isKeyDown: Bool
    var keyCode: Int64
    /// Raw `CGEventFlags` bits (device-dependent bits included, so right ⌥ is distinguishable).
    var rawFlags: UInt64
    var isAutorepeat: Bool
    var userData: Int64

    init(isKeyDown: Bool, keyCode: Int64 = Int64(kVK_Escape), rawFlags: UInt64 = 0,
         isAutorepeat: Bool = false, userData: Int64 = 0) {
        self.isKeyDown = isKeyDown
        self.keyCode = keyCode
        self.rawFlags = rawFlags
        self.isAutorepeat = isAutorepeat
        self.userData = userData
    }
}

/// Session facts the decision needs, read on the main thread when the event arrives.
struct EscCancelContext: Equatable {
    /// `isStarting || isRecording || (isStopInFlight && !terminalReached)`.
    var isCancellable: Bool
    var meetingActive: Bool
    /// Physical Option key permitted with Esc during this session. Zero requires bare Esc.
    var holdOptionDeviceMask: UInt64
    /// Our own menu / window is in front: Esc closes it and must not cancel dictation.
    var isOwnUIActive: Bool

    init(isCancellable: Bool, meetingActive: Bool = false, holdOptionDeviceMask: UInt64 = 0, isOwnUIActive: Bool = false) {
        self.isCancellable = isCancellable
        self.meetingActive = meetingActive
        self.holdOptionDeviceMask = holdOptionDeviceMask
        self.isOwnUIActive = isOwnUIActive
    }
}

enum EscCancelDecision: Equatable {
    case pass
    case swallow
    case swallowAndCancel
}

/// Pure decision table (design_interaction §2.2, rows evaluated in order). Value type: the only state
/// is `swallowedDownPending`, so a swallowed keyDown's keyUp (and its autorepeats) are swallowed too and
/// the frontmost app never sees an orphaned keyUp.
struct EscCancelTapPolicy: Equatable {
    static let escapeKeyCode = Int64(kVK_Escape)   // 53
    static let commandMask: UInt64 = CGEventFlags.maskCommand.rawValue
    static let controlMask: UInt64 = CGEventFlags.maskControl.rawValue
    static let shiftMask: UInt64 = CGEventFlags.maskShift.rawValue
    static let optionMask: UInt64 = CGEventFlags.maskAlternate.rawValue
    private(set) var swallowedDownPending = false

    mutating func decide(_ event: EscKeyEvent, context: EscCancelContext) -> EscCancelDecision {
        if event.userData == InjectionTag.magic { return .pass }
        if event.keyCode != Self.escapeKeyCode { return .pass }
        if !event.isKeyDown {
            guard swallowedDownPending else { return .pass }
            swallowedDownPending = false
            return .swallow
        }
        if swallowedDownPending && event.isAutorepeat { return .swallow }   // no second cancel
        if context.meetingActive { return .pass }
        if context.isOwnUIActive { return .pass }
        if event.rawFlags & (Self.commandMask | Self.controlMask | Self.shiftMask) != 0 { return .pass }
        if event.rawFlags & Self.optionMask != 0,
           event.rawFlags & context.holdOptionDeviceMask == 0 {
            return .pass
        }
        if !context.isCancellable { return .pass }
        swallowedDownPending = true
        return .swallowAndCancel
    }

    /// The tap is being torn down for good (or rebuilt): forget any pending keyUp.
    mutating func reset() { swallowedDownPending = false }
}

/// C7: bookkeeping of the deferred uninstall, bound to an install generation (pure, unit-testable).
/// A swallowed Esc keyDown keeps the tap alive until its keyUp (or 1 s). If a new session re-installs
/// the tap inside that window, the generation moves on and the old deferred teardown becomes a no-op.
struct EscTapUninstallGate: Equatable {
    enum UninstallAction: Equatable {
        case teardownNow
        case deferUntilKeyUp(generation: UInt64)
    }

    private(set) var generation: UInt64 = 0
    private(set) var uninstallRequested = false

    /// install() (also a re-install that takes over a tap whose uninstall is pending).
    mutating func noteInstall() {
        generation &+= 1
        uninstallRequested = false
    }

    mutating func requestUninstall(swallowedDownPending: Bool) -> UninstallAction {
        uninstallRequested = true
        return swallowedDownPending ? .deferUntilKeyUp(generation: generation) : .teardownNow
    }

    /// A deferred teardown (keyUp arrived / 1 s elapsed) may run only for the install it was scheduled for.
    func shouldTeardown(scheduledGeneration: UInt64) -> Bool {
        uninstallRequested && scheduledGeneration == generation
    }

    mutating func noteTornDown() {
        uninstallRequested = false
    }
}

/// Installed only while a dictation session can be cancelled; AppState drives install / uninstall
/// from `refreshSessionChrome()` (single sync point). Tests inject a fake.
@MainActor
protocol EscapeKeyIntercepting: AnyObject {
    var isInstalled: Bool { get }
    /// An uninstall was requested but is deferred until the swallowed Esc keyUp (or 1 s). A new session
    /// must call `install` again to take the tap over (C7).
    var isUninstallPending: Bool { get }
    /// Called on the main thread after the tap was really torn down (AppState re-syncs the hotkey tap).
    var onTornDown: (() -> Void)? { get set }
    /// Returns false when the tap cannot be created (no Accessibility permission) — the session then
    /// simply has no Esc cancel (no NSEvent fallback: a local monitor cannot swallow global keys).
    /// `context` is read on the main thread only; the tap thread decides on the latest snapshot.
    @discardableResult
    func install(context: @escaping () -> EscCancelContext, onCancel: @escaping () -> Void) -> Bool
    /// Re-read `context` (main thread) into the snapshot the tap thread decides on.
    func refreshContext()
    /// Idempotent. Deferred until the pending keyUp (or 1 s) when a keyDown was just swallowed.
    func uninstall()
}

/// State shared between the main thread (install / uninstall / context pushes) and the tap thread
/// (event decisions). Everything behind one lock; the tap thread never touches AppState.
private final class EscTapShared: @unchecked Sendable {
    let lock = NSLock()
    var tap: CFMachPort?
    var policy = EscCancelTapPolicy()
    var gate = EscTapUninstallGate()
    var context = EscCancelContext(isCancellable: false)
    var onCancel: (() -> Void)?
}

/// Dedicated thread whose run loop hosts the Esc tap (G-2 / R-8): a `.defaultTap` blocks delivery of
/// every key event until its callback returns, so it must not wait behind a busy main thread.
private final class EscTapThread: Thread {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storedRunLoop: CFRunLoop?

    var runLoop: CFRunLoop? {
        lock.lock()
        defer { lock.unlock() }
        return storedRunLoop
    }

    override func main() {
        let current = CFRunLoopGetCurrent()
        lock.lock()
        storedRunLoop = current
        lock.unlock()
        // Keep the run loop alive with no sources installed.
        RunLoop.current.add(Port(), forMode: .default)
        ready.signal()
        while !isCancelled {
            RunLoop.current.run(mode: .default, before: .distantFuture)
        }
    }

    /// Start once and wait until the run loop is available.
    func startAndWait() -> CFRunLoop? {
        start()
        ready.wait()
        return runLoop
    }
}

/// Live session-level `.defaultTap` (the only tap that may swallow events; the hotkey tap stays
/// listen-only). Lives on a dedicated thread's run loop; the callback reads a locked context snapshot,
/// decides, and hops the cancel to the main queue asynchronously. AppState pushes the snapshot on every
/// state refresh; app activation and the status menu refresh it too (`isOwnUIActive`).
@MainActor
final class EscapeKeyInterceptor: EscapeKeyIntercepting {
    static let shared = EscapeKeyInterceptor()

    private let state = EscTapShared()
    private var source: CFRunLoopSource?
    private var thread: EscTapThread?
    private var threadRunLoop: CFRunLoop?
    private var contextProvider: (() -> EscCancelContext)?
    private var activationObservers: [NSObjectProtocol] = []
    var onTornDown: (() -> Void)?

    private init() {}

    var isInstalled: Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.tap != nil
    }

    var isUninstallPending: Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.tap != nil && state.gate.uninstallRequested
    }

    @discardableResult
    func install(context: @escaping () -> EscCancelContext, onCancel: @escaping () -> Void) -> Bool {
        contextProvider = context
        let snapshot = context()
        state.lock.lock()
        state.onCancel = onCancel
        state.context = snapshot
        state.gate.noteInstall()          // also cancels any deferred teardown of a previous install
        let alreadyInstalled = state.tap != nil
        state.lock.unlock()
        if alreadyInstalled { return true }
        guard !RuntimeEnvironment.isRunningTests else { return false }

        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let state = Unmanaged<EscTapShared>.fromOpaque(userInfo).takeUnretainedValue()
            return EscapeKeyInterceptor.handle(state: state, type: type, event: event)
        }
        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(state).toOpaque()
        ) else {
            print("[EscTap] Could not create the Esc tap (Accessibility permission?) — Esc cancel unavailable")
            return false
        }
        guard let runLoop = tapRunLoop() else {
            CFMachPortInvalidate(machPort)
            print("[EscTap] Tap thread unavailable — Esc cancel unavailable")
            return false
        }
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0)
        state.lock.lock()
        state.tap = machPort
        state.policy.reset()
        state.lock.unlock()
        CFRunLoopAddSource(runLoop, runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)
        CFRunLoopWakeUp(runLoop)
        source = runLoopSource
        observeOwnUIActivation()
        return true
    }

    func refreshContext() {
        guard let contextProvider else { return }
        let snapshot = contextProvider()
        state.lock.lock()
        state.context = snapshot
        state.lock.unlock()
    }

    func uninstall() {
        state.lock.lock()
        guard state.tap != nil else {
            state.lock.unlock()
            return
        }
        let wasPending = state.gate.uninstallRequested
        let action = state.gate.requestUninstall(swallowedDownPending: state.policy.swallowedDownPending)
        state.lock.unlock()
        switch action {
        case .teardownNow:
            teardown()
        case .deferUntilKeyUp(let generation):
            // A keyDown was swallowed; keep the tap until its keyUp arrives (or 1 s) so the frontmost app
            // never receives an orphaned Esc keyUp. Bound to this install's generation (C7).
            guard !wasPending else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                MainActor.assumeIsolated {
                    self?.teardownIfStillRequested(generation: generation)
                }
            }
        }
    }

    fileprivate func teardownIfStillRequested(generation: UInt64) {
        state.lock.lock()
        let should = state.gate.shouldTeardown(scheduledGeneration: generation)
        state.lock.unlock()
        if should { teardown() }
    }

    private func teardown() {
        state.lock.lock()
        let tap = state.tap
        state.tap = nil
        state.gate.noteTornDown()
        state.policy.reset()
        state.onCancel = nil
        state.context = EscCancelContext(isCancellable: false)
        state.lock.unlock()
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source, let threadRunLoop { CFRunLoopRemoveSource(threadRunLoop, source, .commonModes) }
        CFMachPortInvalidate(tap)
        source = nil
        contextProvider = nil
        for observer in activationObservers { NotificationCenter.default.removeObserver(observer) }
        activationObservers.removeAll()
        onTornDown?()
    }

    private func tapRunLoop() -> CFRunLoop? {
        if let threadRunLoop { return threadRunLoop }
        let thread = EscTapThread()
        thread.name = "com.voice2text.esc-tap"
        thread.qualityOfService = .userInteractive
        let runLoop = thread.startAndWait()
        self.thread = thread
        threadRunLoop = runLoop
        return runLoop
    }

    /// `isOwnUIActive` changes without an AppState transition (our window comes to front); refresh the
    /// snapshot then. The status menu calls `refreshContext()` through AppState.
    private func observeOwnUIActivation() {
        guard activationObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            activationObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshContext() }
            })
        }
    }

    /// Tap thread. Only the locked snapshot is read; the cancel and a keyUp-completed teardown hop to main.
    private nonisolated static func handle(state: EscTapShared, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            state.lock.lock()
            let tap = state.tap
            state.lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown || type == .keyUp else { return Unmanaged.passUnretained(event) }
        // Cheap early exit for every non-Esc key: no lock, no context.
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == EscCancelTapPolicy.escapeKeyCode else { return Unmanaged.passUnretained(event) }
        let keyEvent = EscKeyEvent(
            isKeyDown: type == .keyDown,
            keyCode: keyCode,
            rawFlags: event.flags.rawValue,
            isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            userData: event.getIntegerValueField(.eventSourceUserData)
        )
        state.lock.lock()
        let decision = state.policy.decide(keyEvent, context: state.context)
        let teardownAfterKeyUp = decision == .swallow && state.gate.uninstallRequested
            && !state.policy.swallowedDownPending
        let generation = state.gate.generation
        let handler = state.onCancel
        state.lock.unlock()
        switch decision {
        case .pass:
            return Unmanaged.passUnretained(event)
        case .swallow:
            if teardownAfterKeyUp {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        EscapeKeyInterceptor.shared.teardownIfStillRequested(generation: generation)
                    }
                }
            }
            return nil
        case .swallowAndCancel:
            DispatchQueue.main.async { handler?() }
            return nil
        }
    }
}

/// Whether the status-bar menu is open (AppDelegate menuWillOpen / menuDidClose). Esc then closes the
/// menu instead of cancelling dictation.
@MainActor
enum StatusMenuTracking {
    static var isOpen = false
}
