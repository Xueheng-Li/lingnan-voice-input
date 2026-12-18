import AppKit
import Carbon.HIToolbox

// MARK: - P3 插入安全：目标绑定 + Secure Input（design_interaction §3.1–3.2，design_tech §1.4）

/// The app that should receive a segment's text, captured when the segment is bound (the moment the
/// user finished saying it — not when its ASR result returns seconds later).
struct InsertionTarget: Equatable, Sendable {
    let pid: pid_t
    let bundleId: String?
    let displayName: String?

    init(pid: pid_t, bundleId: String?, displayName: String?) {
        self.pid = pid
        self.bundleId = bundleId
        self.displayName = displayName
    }

    /// Name shown in the fallback card: `localizedName`, else the last bundle-id component.
    var shortName: String {
        if let displayName, !displayName.isEmpty { return displayName }
        if let last = bundleId?.split(separator: ".").last { return String(last) }
        return "原 App"
    }
}

/// Why a segment was not pasted.
enum InsertionWithholdReason: Equatable, Sendable {
    /// The frontmost app changed between binding and insertion.
    case targetChanged(from: InsertionTarget, to: InsertionTarget)
    /// A password field (Secure Event Input) is active in the frontmost app.
    case secureInput
}

enum InsertionTargetDecision: Equatable, Sendable {
    case allow
    case reject(InsertionWithholdReason)

    var isAllowed: Bool { self == .allow }
}

/// Secure Event Input state: whether it is on, and (when the window server reports it) which process
/// holds it.
struct SecureInputState: Equatable, Sendable {
    var isActive: Bool
    var holderPID: pid_t?

    static let off = SecureInputState(isActive: false, holderPID: nil)
}

/// Pure decision (design_interaction §3.2), evaluated inside the insertion transaction right before
/// any physical action.
enum InsertionTargetGuard {
    static func decide(
        bound: InsertionTarget?,
        current: InsertionTarget?,
        secureInput: SecureInputState
    ) -> InsertionTargetDecision {
        if secureInput.isActive {
            // Holder unknown, or the holder is the app we would paste into → never paste.
            // A different app holding Secure Input (e.g. a background terminal with secure keyboard
            // entry) does not make the current target a password field.
            if secureInput.holderPID == nil || secureInput.holderPID == current?.pid {
                return .reject(.secureInput)
            }
        }
        guard let bound, let current else { return .allow }   // unreadable → don't block (old behaviour)
        if bound.pid != current.pid {
            return .reject(.targetChanged(from: bound, to: current))
        }
        return .allow
    }
}

/// Read from the insertion queue (any thread). Tests inject fakes; the live tracker is main-thread fed.
protocol InsertionTargetProviding: AnyObject, Sendable {
    func currentTarget() -> InsertionTarget?
    func secureInputState() -> SecureInputState
}

/// Tests / headless: no target, Secure Input off → every insertion is allowed (pre-P3 behaviour).
final class InertInsertionTargetProvider: InsertionTargetProviding, @unchecked Sendable {
    func currentTarget() -> InsertionTarget? { nil }
    func secureInputState() -> SecureInputState { .off }
}

/// Live frontmost-app tracker. Written on the main thread from `didActivateApplicationNotification`,
/// read under a lock from the insertion queue (cross-thread reads of `NSWorkspace.frontmostApplication`
/// have no documented thread-safety guarantee).
final class FrontmostAppTracker: InsertionTargetProviding, @unchecked Sendable {
    static let shared = FrontmostAppTracker()

    private let lock = NSLock()
    private var latest: InsertionTarget?
    private var observer: NSObjectProtocol?

    private init() {}

    /// Main thread. Seeds the current value and subscribes; idempotent.
    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        store(NSWorkspace.shared.frontmostApplication)
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.store(app ?? NSWorkspace.shared.frontmostApplication)
        }
    }

    private func store(_ app: NSRunningApplication?) {
        let target = app.map(Self.target(for:))
        lock.lock()
        latest = target
        lock.unlock()
    }

    static func target(for app: NSRunningApplication) -> InsertionTarget {
        InsertionTarget(pid: app.processIdentifier, bundleId: app.bundleIdentifier, displayName: app.localizedName)
    }

    func currentTarget() -> InsertionTarget? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func secureInputState() -> SecureInputState {
        guard IsSecureEventInputEnabled() else { return .off }
        var holder: pid_t?
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let pid = dict["kCGSSessionSecureInputPID"] as? Int, pid > 0 {
            holder = pid_t(pid)
        }
        return SecureInputState(isActive: true, holderPID: holder)
    }
}

extension InsertionTarget {
    /// Placeholder when an app could not be read (fallback-card wording only).
    static let unknown = InsertionTarget(pid: -1, bundleId: nil, displayName: "其他 App")
}
