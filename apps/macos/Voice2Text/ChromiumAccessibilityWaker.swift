import Cocoa
import ApplicationServices

// MARK: - 光标定位（P1）：唤醒 Electron / Chromium 的辅助功能树

/// The two menu toggles under 「录音指示 ▸」. Not locked during a session: they change no transcription
/// behaviour and take effect at the next app activation.
struct CaretWakeSettings: Equatable, Sendable {
    /// 「在 VS Code、Slack 等应用中定位光标」: `AXManualAccessibility` on Electron apps.
    var wakeElectron: Bool = true
    /// 「在 Chrome、Edge 等浏览器中定位光标」: `AXEnhancedUserInterface` on Chromium browsers
    /// (and on Electron apps that refuse the first attribute). Off by default: it can break window
    /// managers such as Rectangle.
    var wakeChromium: Bool = false

    static let electronKey = "caretWakeElectron"
    static let chromiumKey = "caretWakeChromium"

    /// Missing key → default (Electron on, browsers off).
    static func load(_ defaults: UserDefaults = .standard) -> CaretWakeSettings {
        CaretWakeSettings(
            wakeElectron: defaults.object(forKey: electronKey) as? Bool ?? true,
            wakeChromium: defaults.object(forKey: chromiumKey) as? Bool ?? false
        )
    }
}

enum AppWakeClass: Equatable, Sendable {
    case electron
    case chromiumBrowser
    case other
}

/// Pure classification (design_tech §8). Bundle ids compare lowercased with a dot boundary
/// (`com.electronics.app` is not `com.electron`).
enum CaretWakeClassifier {
    /// `AppState.commitOnlyBundlePrefixes` (not edited here: that list drives hybrid injection) plus
    /// Electron apps that list does not cover.
    static let electronBundlePrefixes: [String] = AppState.commitOnlyBundlePrefixes + [
        "com.todesktop",                    // Cursor and other ToDesktop shells
        "com.exafunction.windsurf",
        "com.anthropic.claudefordesktop",
        "com.linear"
    ]

    static let chromiumBrowserPrefixes: [String] = [
        "com.google.chrome",                // also .beta / .canary
        "com.brave.browser",
        "com.microsoft.edgemac",
        "company.thebrowser.browser",       // Arc
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera",
        "org.chromium.chromium"
    ]

    static func matches(_ bundleId: String?, prefixes: [String]) -> Bool {
        guard let id = bundleId?.lowercased() else { return false }
        return prefixes.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    static func classify(bundleId: String?, hasElectronFramework: Bool) -> AppWakeClass {
        if matches(bundleId, prefixes: chromiumBrowserPrefixes) { return .chromiumBrowser }
        if hasElectronFramework || matches(bundleId, prefixes: electronBundlePrefixes) { return .electron }
        return .other
    }

    static func electronFrameworkPath(bundleURL: URL) -> String {
        bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path
    }
}

/// App-level AX attribute writes (tests inject a recorder).
protocol AXAttributeWriting {
    func setBool(_ attribute: CFString, pid: pid_t, _ value: Bool) -> AXError
    func getBool(_ attribute: CFString, pid: pid_t) -> Bool?
}

struct LiveAXAttributeWriter: AXAttributeWriting {
    private func app(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, LiveAXReader.messagingTimeout)
        return element
    }

    func setBool(_ attribute: CFString, pid: pid_t, _ value: Bool) -> AXError {
        AXUIElementSetAttributeValue(app(pid), attribute, (value ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef)
    }

    func getBool(_ attribute: CFString, pid: pid_t) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app(pid), attribute, &ref) == .success else { return nil }
        return (ref as? NSNumber)?.boolValue
    }
}

/// Wake state the locator reads after `prepare`.
enum WakeState: Equatable, Sendable {
    case notApplicable
    case awake
    /// A wake write is recent; nil results until `until` mean "tree not built yet".
    case warming(until: TimeInterval)
}

struct WakePreparation: Equatable, Sendable {
    var state: WakeState
    /// A write happened in this call (the locator retries once after 60 ms).
    var freshWrite: Bool
}

/// One Enhanced UI write we still owe a revert for. Persisted so that a relaunched Voice2Text can
/// undo the writes of a run that crashed or was killed (Rectangle / BTT stop moving the browser's
/// windows while Enhanced UI is on).
struct EnhancedUIOwnershipRecord: Equatable, Sendable {
    var bundleId: String?
    var pid: pid_t
    var launchDate: Date

    var key: AppKey { AppKey(pid: pid, launchDate: launchDate) }
}

/// Where the records live. Called on the locator queue only.
protocol EnhancedUIOwnershipStoring: AnyObject {
    func load() -> [EnhancedUIOwnershipRecord]
    func save(_ records: [EnhancedUIOwnershipRecord])
}

/// UserDefaults `caretEnhancedUIOwned`: `[{bundleId, pid, launchDate}]`, the launch date as
/// `timeIntervalSinceReferenceDate` (round-trips exactly, so it still equals `NSRunningApplication.launchDate`).
final class UserDefaultsEnhancedUIOwnershipStore: EnhancedUIOwnershipStoring, @unchecked Sendable {
    static let key = "caretEnhancedUIOwned"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [EnhancedUIOwnershipRecord] {
        guard let raw = defaults.array(forKey: Self.key) as? [[String: Any]] else { return [] }
        return raw.compactMap { item in
            guard let pid = (item["pid"] as? NSNumber)?.int32Value,
                  let launch = (item["launchDate"] as? NSNumber)?.doubleValue else { return nil }
            return EnhancedUIOwnershipRecord(bundleId: item["bundleId"] as? String, pid: pid,
                                             launchDate: Date(timeIntervalSinceReferenceDate: launch))
        }
    }

    func save(_ records: [EnhancedUIOwnershipRecord]) {
        guard !records.isEmpty else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        defaults.set(records.map { record -> [String: Any] in
            var item: [String: Any] = ["pid": Int(record.pid),
                                       "launchDate": record.launchDate.timeIntervalSinceReferenceDate]
            if let bundleId = record.bundleId { item["bundleId"] = bundleId }
            return item
        }, forKey: Self.key)
    }
}

/// Writes `AXManualAccessibility` / `AXEnhancedUserInterface` before the ladder runs. Queue-confined:
/// every method runs on `CaretLocatorEngine.queue`.
///
/// - Electron: Manual re-asserted on every activation epoch (a long-running VS Code keeps its tree
///   dormant). Never reverted. "Unsupported" is cached per `(pid, launchDate)`.
/// - Chromium browser (browser toggle on): Enhanced UI once per `(pid, launchDate)`, because each
///   write restarts Chrome's 2 s debounce. Only written when it was false and VoiceOver is off. A
///   failed write is retried on a later activation or after a bounded backoff. Reverted after a
///   session ends (3 s grace), at once when the browser toggle goes off, at quit, and at the next
///   launch for writes a crashed run left behind.
final class ChromiumAccessibilityWaker<Writer: AXAttributeWriting> {
    struct Entry: Equatable {
        var bundleId: String?
        var lastManualEpoch: UInt64?
        var manualUnsupported = false
        /// Enhanced UI decided for this key: written by us, found on, or unsupported.
        var enhancedChecked = false
        /// We wrote Enhanced UI = true and still owe the revert.
        var enhancedSet = false
        /// Failed Enhanced UI writes in a row (busy app). The next try waits for `enhancedRetryAt`
        /// or a new activation epoch.
        var enhancedFailures = 0
        var enhancedRetryAt: TimeInterval = 0
        var enhancedFailedEpoch: UInt64?
        var warmUntil: TimeInterval = 0
        var everWoken = false
        var lastUsed: TimeInterval = 0
    }

    static var maxEntries: Int { 32 }
    static var manualWarmup: TimeInterval { 2 }
    /// Chrome debounces Enhanced UI by 2 s.
    static var enhancedWarmup: TimeInterval { 2.5 }
    /// Backoff after a failed Enhanced UI write: 2, 4, 8 … s, at most 30 s.
    static var enhancedRetryBase: TimeInterval { 2 }
    static var enhancedRetryCap: TimeInterval { 30 }

    private let writer: Writer
    private let fileExists: (String) -> Bool
    private let isAlive: (AppKey) -> Bool
    private let ownershipStore: EnhancedUIOwnershipStoring?
    private(set) var entries: [AppKey: Entry] = [:]
    private var frameworkCache: [String: Bool] = [:]
    private var persistedRecords: [EnhancedUIOwnershipRecord] = []

    init(
        writer: Writer,
        fileExists: @escaping (String) -> Bool,
        isAlive: @escaping (AppKey) -> Bool,
        ownershipStore: EnhancedUIOwnershipStoring? = nil
    ) {
        self.writer = writer
        self.fileExists = fileExists
        self.isAlive = isAlive
        self.ownershipStore = ownershipStore
        // Writes a previous run still owes a revert for are ours, never "someone else's setting".
        let leftovers = ownershipStore?.load() ?? []
        for record in leftovers {
            var entry = Entry()
            entry.bundleId = record.bundleId
            entry.enhancedChecked = true
            entry.enhancedSet = true
            entries[record.key] = entry
        }
        persistedRecords = Self.sorted(leftovers)
    }

    func classify(_ app: AppIdentity) -> AppWakeClass {
        var hasFramework = false
        if let url = app.bundleURL {
            let path = CaretWakeClassifier.electronFrameworkPath(bundleURL: url)
            if let cached = frameworkCache[path] {
                hasFramework = cached
            } else {
                hasFramework = fileExists(path)
                frameworkCache[path] = hasFramework
            }
        }
        return CaretWakeClassifier.classify(bundleId: app.bundleId, hasElectronFramework: hasFramework)
    }

    func prepare(
        app: AppIdentity,
        activationEpoch: UInt64,
        settings: CaretWakeSettings,
        voiceOverEnabled: Bool,
        now: TimeInterval
    ) -> WakePreparation {
        let wakeClass = classify(app)
        guard wakeClass != .other else { return WakePreparation(state: .notApplicable, freshWrite: false) }

        let key = app.key
        var entry = entries[key] ?? Entry()
        entry.bundleId = app.bundleId
        entry.lastUsed = now
        var fresh = false

        switch wakeClass {
        case .electron:
            if settings.wakeElectron, !entry.manualUnsupported, entry.lastManualEpoch != activationEpoch {
                let result = writer.setBool(AXPrivate.manualAccessibility, pid: app.pid, true)
                switch result {
                case .success:
                    entry.lastManualEpoch = activationEpoch
                    entry.warmUntil = now + Self.manualWarmup
                    entry.everWoken = true
                    fresh = true
                case .attributeUnsupported:
                    entry.manualUnsupported = true
                default:
                    break   // busy / failed: try again on the next request
                }
            }
            if entry.manualUnsupported, settings.wakeChromium,
               writeEnhancedIfNeeded(&entry, pid: app.pid, voiceOverEnabled: voiceOverEnabled,
                                     activationEpoch: activationEpoch, now: now) {
                fresh = true
            }
        case .chromiumBrowser:
            if settings.wakeChromium,
               writeEnhancedIfNeeded(&entry, pid: app.pid, voiceOverEnabled: voiceOverEnabled,
                                     activationEpoch: activationEpoch, now: now) {
                fresh = true
            }
        case .other:
            break
        }

        entries[key] = entry
        pruneIfNeeded()
        persistOwnership()

        let state: WakeState
        if entry.warmUntil > now {
            state = .warming(until: entry.warmUntil)
        } else {
            state = entry.everWoken ? .awake : .notApplicable
        }
        return WakePreparation(state: state, freshWrite: fresh)
    }

    /// Write Enhanced UI only when it reads false, and never while VoiceOver runs (VoiceOver owns it).
    /// A failed write (busy app) leaves the key undecided: it is tried again on a later activation,
    /// or within the same one after a bounded backoff, so one timeout does not disable the wake for
    /// the process's lifetime.
    private func writeEnhancedIfNeeded(
        _ entry: inout Entry,
        pid: pid_t,
        voiceOverEnabled: Bool,
        activationEpoch: UInt64,
        now: TimeInterval
    ) -> Bool {
        guard !entry.enhancedChecked, !voiceOverEnabled else { return false }
        if entry.enhancedFailures > 0, entry.enhancedFailedEpoch == activationEpoch, now < entry.enhancedRetryAt {
            return false
        }
        if writer.getBool(AXPrivate.enhancedUserInterface, pid: pid) == true {
            // Someone else turned it on (our own writes, including a crashed run's, are already in
            // `entries`): leave it, and never revert it.
            entry.enhancedChecked = true
            return false
        }
        switch writer.setBool(AXPrivate.enhancedUserInterface, pid: pid, true) {
        case .success:
            entry.enhancedChecked = true
            entry.enhancedSet = true
            entry.enhancedFailures = 0
            entry.enhancedFailedEpoch = nil
            entry.everWoken = true
            entry.warmUntil = max(entry.warmUntil, now + Self.enhancedWarmup)
            return true
        case .attributeUnsupported:
            entry.enhancedChecked = true
            return false
        default:
            entry.enhancedFailures += 1
            let backoff = Self.enhancedRetryBase * pow(2, Double(min(entry.enhancedFailures - 1, 8)))
            entry.enhancedRetryAt = now + min(backoff, Self.enhancedRetryCap)
            entry.enhancedFailedEpoch = activationEpoch
            return false
        }
    }

    /// Browser toggle turned off: revert every key we set, at once (the window manager recovers).
    func settingsChanged(from old: CaretWakeSettings, to new: CaretWakeSettings, voiceOverEnabled: Bool = false) {
        if old.wakeChromium, !new.wakeChromium {
            revertEnhancedUI(voiceOverEnabled: voiceOverEnabled)
        }
    }

    /// Set Enhanced UI back to false on every key we set whose `(pid, launchDate)` still matches a
    /// running app; dead keys are dropped (the pid may belong to another process now).
    /// - A failed revert write keeps the debt and is retried on the next revert (`.invalidUIElement`
    ///   means the app is gone, which counts as done).
    /// - With VoiceOver running, VoiceOver needs Enhanced UI: the debt is dropped without a write.
    /// - Every surviving key is undecided again, so the next session re-reads the attribute.
    func revertEnhancedUI(voiceOverEnabled: Bool = false) {
        for (key, entry) in entries {
            guard isAlive(key) else {
                entries[key] = nil
                continue
            }
            var updated = entry
            if entry.enhancedSet {
                if voiceOverEnabled {
                    updated.enhancedSet = false
                } else {
                    switch writer.setBool(AXPrivate.enhancedUserInterface, pid: key.pid, false) {
                    case .success, .invalidUIElement:
                        updated.enhancedSet = false
                        updated.warmUntil = 0
                    default:
                        break
                    }
                }
            }
            if !updated.enhancedSet {
                updated.enhancedChecked = false
                updated.enhancedFailures = 0
                updated.enhancedRetryAt = 0
                updated.enhancedFailedEpoch = nil
            }
            entries[key] = updated
        }
        persistOwnership()
    }

    private func pruneIfNeeded() {
        guard entries.count > Self.maxEntries else { return }
        let overflow = entries.count - Self.maxEntries
        let oldest = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(overflow)
        for (key, entry) in oldest where !entry.enhancedSet {
            entries[key] = nil
        }
    }

    /// Save the keys we owe a revert for, when that set changed. Keys without a launch date cannot
    /// be told apart from a later process with the same pid, so they are not recorded.
    private func persistOwnership() {
        guard let ownershipStore else { return }
        let records = Self.sorted(entries.compactMap { key, entry -> EnhancedUIOwnershipRecord? in
            guard entry.enhancedSet, let launchDate = key.launchDate else { return nil }
            return EnhancedUIOwnershipRecord(bundleId: entry.bundleId, pid: key.pid, launchDate: launchDate)
        })
        guard records != persistedRecords else { return }
        persistedRecords = records
        ownershipStore.save(records)
    }

    private static func sorted(_ records: [EnhancedUIOwnershipRecord]) -> [EnhancedUIOwnershipRecord] {
        records.sorted { ($0.pid, $0.launchDate) < ($1.pid, $1.launchDate) }
    }
}
