import Foundation
import AppKit
import Testing
@testable import Voice2Text

// MARK: - Electron / Chromium 唤醒（design_tech §10 用例 25–32）

@Suite("ChromiumWaker")
struct ChromiumWakerTests {
    private static let launch = Date(timeIntervalSince1970: 1000)
    private static let on = CaretWakeSettings(wakeElectron: true, wakeChromium: true)
    private static let electronOnly = CaretWakeSettings(wakeElectron: true, wakeChromium: false)

    private func app(_ bundleId: String?, pid: pid_t = 500, url: URL? = nil, launch: Date = Self.launch) -> AppIdentity {
        AppIdentity(pid: pid, bundleId: bundleId, bundleURL: url, launchDate: launch)
    }

    private func makeWaker(
        _ writer: FakeAXWriter,
        fileExists: @escaping (String) -> Bool = { _ in false },
        isAlive: @escaping (AppKey) -> Bool = { _ in true }
    ) -> ChromiumAccessibilityWaker<FakeAXWriter> {
        ChromiumAccessibilityWaker(writer: writer, fileExists: fileExists, isAlive: isAlive)
    }

    @Test("25: Electron gets one Manual write per activation epoch")
    func electronOncePerEpoch() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        let vscode = app("com.microsoft.VSCode")
        let first = waker.prepare(app: vscode, activationEpoch: 1, settings: Self.electronOnly, voiceOverEnabled: false, now: 0)
        #expect(first.freshWrite)
        #expect(first.state == .warming(until: 2))
        _ = waker.prepare(app: vscode, activationEpoch: 1, settings: Self.electronOnly, voiceOverEnabled: false, now: 0.5)
        #expect(writer.writes(of: AXPrivate.manualAccessibility).count == 1)
        let next = waker.prepare(app: vscode, activationEpoch: 2, settings: Self.electronOnly, voiceOverEnabled: false, now: 10)
        #expect(next.freshWrite)
        #expect(writer.writes(of: AXPrivate.manualAccessibility).count == 2)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).isEmpty)
        // After the warm-up window the app reads as awake.
        let later = waker.prepare(app: vscode, activationEpoch: 2, settings: Self.electronOnly, voiceOverEnabled: false, now: 20)
        #expect(later.state == .awake)
        #expect(!later.freshWrite)
    }

    @Test("25b: Electron toggle off → no writes")
    func electronToggleOff() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        let off = CaretWakeSettings(wakeElectron: false, wakeChromium: false)
        _ = waker.prepare(app: app("com.tinyspeck.slackmacgap"), activationEpoch: 1, settings: off, voiceOverEnabled: false, now: 0)
        #expect(writer.writes.isEmpty)
    }

    @Test("26: an unknown bundle shipping Electron Framework counts as Electron")
    func electronByFramework() {
        let writer = FakeAXWriter()
        var checked: [String] = []
        let waker = makeWaker(writer, fileExists: { path in
            checked.append(path)
            return path.hasSuffix("Contents/Frameworks/Electron Framework.framework")
        })
        let unknown = app("com.example.shell", url: URL(fileURLWithPath: "/Applications/Shell.app"))
        #expect(waker.classify(unknown) == .electron)
        _ = waker.prepare(app: unknown, activationEpoch: 1, settings: Self.electronOnly, voiceOverEnabled: false, now: 0)
        #expect(writer.writes(of: AXPrivate.manualAccessibility).count == 1)
        // The file check runs once per bundle path.
        _ = waker.classify(unknown)
        #expect(checked.count == 1)
    }

    @Test("27: Chrome — no writes with the browser toggle off; one Enhanced UI write per (pid, launchDate)")
    func chromeEnhancedUI() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        let chrome = app("com.google.Chrome")
        _ = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.electronOnly, voiceOverEnabled: false, now: 0)
        #expect(writer.writes.isEmpty)

        let first = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 1)
        #expect(first.freshWrite)
        _ = waker.prepare(app: chrome, activationEpoch: 2, settings: Self.on, voiceOverEnabled: false, now: 2)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).count == 1)
        #expect(writer.writes(of: AXPrivate.manualAccessibility).isEmpty)   // never Manual on Chrome

        // Same pid, new launch date (pid reuse): a fresh process starts with Enhanced UI off.
        writer.values = [:]
        let relaunched = app("com.google.Chrome", launch: Date(timeIntervalSince1970: 2000))
        _ = waker.prepare(app: relaunched, activationEpoch: 3, settings: Self.on, voiceOverEnabled: false, now: 3)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).count == 2)
        #expect(waker.classify(app("com.google.Chrome.canary")) == .chromiumBrowser)
    }

    @Test("27b: Enhanced UI already on, or VoiceOver running → no write and nothing to revert")
    func enhancedUIRespectsOthers() {
        let writer = FakeAXWriter()
        writer.values["AXEnhancedUserInterface:500"] = true
        let waker = makeWaker(writer)
        _ = waker.prepare(app: app("com.brave.Browser"), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        #expect(writer.writes.isEmpty)
        waker.revertEnhancedUI()
        #expect(writer.writes.isEmpty)

        let voiceOverWriter = FakeAXWriter()
        let voiceOverWaker = makeWaker(voiceOverWriter)
        _ = voiceOverWaker.prepare(app: app("com.microsoft.edgemac"), activationEpoch: 1, settings: Self.on, voiceOverEnabled: true, now: 0)
        #expect(voiceOverWriter.writes.isEmpty)
    }

    @Test("28: Electron answering unsupported falls back to Enhanced UI only when the browser toggle is on")
    func electronUnsupportedFallback() {
        let writer = FakeAXWriter()
        writer.results[AXPrivate.manualAccessibility as String] = .attributeUnsupported
        let waker = makeWaker(writer)
        let codex = app("com.electron.codex")
        _ = waker.prepare(app: codex, activationEpoch: 1, settings: Self.electronOnly, voiceOverEnabled: false, now: 0)
        #expect(writer.writes(of: AXPrivate.manualAccessibility).count == 1)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).isEmpty)
        // Unsupported is cached: no more Manual writes on later activations.
        _ = waker.prepare(app: codex, activationEpoch: 2, settings: Self.electronOnly, voiceOverEnabled: false, now: 1)
        #expect(writer.writes(of: AXPrivate.manualAccessibility).count == 1)

        let fallback = waker.prepare(app: codex, activationEpoch: 3, settings: Self.on, voiceOverEnabled: false, now: 2)
        #expect(fallback.freshWrite)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).count == 1)
    }

    @Test("29: a fresh wake whose focus is AXWindow retries once after 60 ms, then reports .warmingUp")
    @MainActor
    func warmRetry() async {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        let harness = EngineHarness(reader: reader, context: CaretFixtures.context(bundleId: "com.microsoft.VSCode"))
        let report = await harness.request()
        #expect(report.lookup == .none(.warmingUp))
        #expect(harness.sleeps == [0.06])
        #expect(reader.calls.filter { $0 == "focused" }.count == 2)
        #expect(harness.writer.writes(of: AXPrivate.manualAccessibility).count == 1)

        // Same epoch, still warming: no new write, no retry, still .warmingUp.
        harness.clock.advance(0.5)
        #expect(await harness.request().lookup == .none(.warmingUp))
        #expect(harness.sleeps == [0.06])
        // After the warm-up window the miss is reported as it is.
        harness.clock.advance(2)
        #expect(await harness.request().lookup == .none(.noGeometry))
    }

    @Test("29b: once the tree answers, the fix comes through on the retry")
    @MainActor
    func warmRetrySucceeds() async {
        let reader = FakeAXReader()
        var calls = 0
        reader.focused = nil
        reader.summaries[2] = AXNodeSummary(role: "AXTextArea", frame: CGRect(x: 100, y: 100, width: 400, height: 300),
                                            selectedRange: AXTextRange(0, 0))
        reader.bounds[2] = [AXTextRange(0, 0): CGRect(x: 120, y: 120, width: 0, height: 18)]
        reader.onCall = { call in
            if call == "focused" {
                calls += 1
                if calls == 2 { reader.focused = 2 }   // tree built during the 60 ms sleep
            }
        }
        let harness = EngineHarness(reader: reader, context: CaretFixtures.context(bundleId: "md.obsidian"))
        let report = await harness.request()
        #expect(report.lookup.fix?.confidence == .caret)
        #expect(harness.sleeps == [0.06])
    }

    @Test("30: TextEdit gets zero writes")
    func nativeAppUntouched() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        let result = waker.prepare(app: app("com.apple.TextEdit"), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        #expect(result == WakePreparation(state: .notApplicable, freshWrite: false))
        #expect(writer.writes.isEmpty)
    }

    @Test("31: turning the browser toggle off reverts every key that had Enhanced UI set")
    func toggleOffReverts() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        _ = waker.prepare(app: app("com.google.Chrome", pid: 600), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        _ = waker.prepare(app: app("company.thebrowser.Browser", pid: 601), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        waker.settingsChanged(from: Self.on, to: Self.electronOnly)
        let reverts = writer.writes(of: AXPrivate.enhancedUserInterface).filter { !$0.value }
        #expect(Set(reverts.map(\.pid)) == [600, 601])
        // Nothing left to revert.
        waker.revertEnhancedUI()
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).filter { !$0.value }.count == 2)
    }

    @Test("31b: the session-end revert skips apps that quit or relaunched; Manual is never reverted")
    func sessionEndRevert() {
        let writer = FakeAXWriter()
        let alive: Set<pid_t> = [700]
        let waker = makeWaker(writer, isAlive: { alive.contains($0.pid) })
        _ = waker.prepare(app: app("com.google.Chrome", pid: 700), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        _ = waker.prepare(app: app("com.vivaldi.Vivaldi", pid: 701), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        _ = waker.prepare(app: app("com.microsoft.VSCode", pid: 702), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        waker.revertEnhancedUI()
        let reverts = writer.writes.filter { !$0.value }
        #expect(reverts == [FakeAXWriter.Write(attribute: AXPrivate.enhancedUserInterface as String, pid: 700, value: false)])
        // Reverted keys write again next session.
        _ = waker.prepare(app: app("com.google.Chrome", pid: 700), activationEpoch: 2, settings: Self.on, voiceOverEnabled: false, now: 10)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).filter { $0.value }.count == 3)
    }

    @Test("32: com.electronics.app is not Electron (dot boundary)")
    func dotBoundary() {
        #expect(CaretWakeClassifier.classify(bundleId: "com.electronics.app", hasElectronFramework: false) == .other)
        #expect(CaretWakeClassifier.classify(bundleId: "com.electron.app", hasElectronFramework: false) == .electron)
        #expect(CaretWakeClassifier.classify(bundleId: "com.todesktop.230313mzl4w4u92", hasElectronFramework: false) == .electron)
        #expect(CaretWakeClassifier.classify(bundleId: "com.google.chromecast", hasElectronFramework: false) == .other)
    }

    @Test("Settings: missing keys → Electron on, browsers off")
    func settingsDefaults() {
        let suite = "CaretWakeSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(CaretWakeSettings.load(defaults) == CaretWakeSettings(wakeElectron: true, wakeChromium: false))
        defaults.set(false, forKey: CaretWakeSettings.electronKey)
        defaults.set(true, forKey: CaretWakeSettings.chromiumKey)
        #expect(CaretWakeSettings.load(defaults) == CaretWakeSettings(wakeElectron: false, wakeChromium: true))
    }

    // MARK: Review fixes

    private static let eui = AXPrivate.enhancedUserInterface as String

    private func setAttempts(_ writer: FakeAXWriter) -> Int {
        writer.writes(of: AXPrivate.enhancedUserInterface).filter { $0.value }.count
    }

    @Test("A failed Enhanced UI write is retried after a backoff or on a later activation, not never")
    func failedWriteRetries() {
        let writer = FakeAXWriter()
        writer.results[Self.eui] = .cannotComplete
        let waker = makeWaker(writer)
        let chrome = app("com.google.Chrome")
        _ = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        #expect(setAttempts(writer) == 1)
        _ = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 1)
        #expect(setAttempts(writer) == 1)          // same activation, inside the 2 s backoff
        _ = waker.prepare(app: chrome, activationEpoch: 2, settings: Self.on, voiceOverEnabled: false, now: 1.5)
        #expect(setAttempts(writer) == 2)          // a later activation retries at once
        writer.results[Self.eui] = nil
        _ = waker.prepare(app: chrome, activationEpoch: 2, settings: Self.on, voiceOverEnabled: false, now: 3)
        #expect(setAttempts(writer) == 2)          // second backoff is 4 s
        let ok = waker.prepare(app: chrome, activationEpoch: 2, settings: Self.on, voiceOverEnabled: false, now: 6)
        #expect(setAttempts(writer) == 3)
        #expect(ok.freshWrite)
        #expect(waker.entries[chrome.key]?.enhancedSet == true)
    }

    @Test("Enhanced UI unsupported is decided once and never retried")
    func unsupportedNotRetried() {
        let writer = FakeAXWriter()
        writer.results[Self.eui] = .attributeUnsupported
        let waker = makeWaker(writer)
        let chrome = app("com.google.Chrome")
        _ = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        _ = waker.prepare(app: chrome, activationEpoch: 2, settings: Self.on, voiceOverEnabled: false, now: 60)
        #expect(setAttempts(writer) == 1)
    }

    @Test("A failed revert keeps the debt and is retried on the next revert")
    func failedRevertRetried() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        let chrome = app("com.google.Chrome")
        _ = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        writer.results[Self.eui] = .cannotComplete
        waker.revertEnhancedUI()
        #expect(waker.entries[chrome.key]?.enhancedSet == true)
        writer.results[Self.eui] = nil
        waker.revertEnhancedUI()
        #expect(waker.entries[chrome.key]?.enhancedSet == false)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).filter { !$0.value }.count == 2)
    }

    @Test("With VoiceOver running, the revert hands Enhanced UI over without writing")
    func revertLeavesVoiceOver() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer)
        let chrome = app("com.google.Chrome")
        _ = waker.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        waker.revertEnhancedUI(voiceOverEnabled: true)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).filter { !$0.value }.isEmpty)
        #expect(waker.entries[chrome.key]?.enhancedSet == false)
    }

    @Test("The toggle-off revert skips a pid that now belongs to another process")
    func toggleOffChecksAlive() {
        let writer = FakeAXWriter()
        let waker = makeWaker(writer, isAlive: { _ in false })
        _ = waker.prepare(app: app("com.google.Chrome", pid: 610), activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        waker.settingsChanged(from: Self.on, to: Self.electronOnly)
        #expect(writer.writes(of: AXPrivate.enhancedUserInterface).filter { !$0.value }.isEmpty)
        #expect(waker.entries.isEmpty)
    }

    @Test("Our own leftover from a previous run is reverted, not treated as someone else's setting")
    func leftoverIsOurs() {
        let store = InMemoryOwnershipStore()
        let first = makeWakerWithStore(FakeAXWriter(), store: store)
        let chrome = app("com.google.Chrome", pid: 620)
        _ = first.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        #expect(store.records == [EnhancedUIOwnershipRecord(bundleId: "com.google.Chrome", pid: 620, launchDate: Self.launch)])

        // Relaunch: Chrome still reads true. The new waker neither rewrites nor calls it foreign.
        let writer = FakeAXWriter()
        writer.values["AXEnhancedUserInterface:620"] = true
        let second = makeWakerWithStore(writer, store: store)
        _ = second.prepare(app: chrome, activationEpoch: 1, settings: Self.on, voiceOverEnabled: false, now: 0)
        #expect(writer.writes.isEmpty)
        second.revertEnhancedUI()
        #expect(writer.writes == [FakeAXWriter.Write(attribute: Self.eui, pid: 620, value: false)])
        #expect(store.records.isEmpty)
    }

    @Test("UserDefaults ownership store round-trips the launch date exactly")
    func defaultsStoreRoundTrip() {
        let suite = "CaretEnhancedUIOwnershipTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsEnhancedUIOwnershipStore(defaults: defaults)
        #expect(store.load().isEmpty)
        let launch = Date(timeIntervalSinceReferenceDate: 812_345_678.123_456_7)
        let records = [EnhancedUIOwnershipRecord(bundleId: "com.google.Chrome", pid: 77, launchDate: launch),
                       EnhancedUIOwnershipRecord(bundleId: nil, pid: 78, launchDate: launch)]
        store.save(records)
        #expect(store.load() == records)
        #expect(store.load().first?.key == AppKey(pid: 77, launchDate: launch))
        store.save([])
        #expect(defaults.object(forKey: UserDefaultsEnhancedUIOwnershipStore.key) == nil)
    }

    private func makeWakerWithStore(_ writer: FakeAXWriter, store: InMemoryOwnershipStore) -> ChromiumAccessibilityWaker<FakeAXWriter> {
        ChromiumAccessibilityWaker(writer: writer, fileExists: { _ in false }, isAlive: { _ in true }, ownershipStore: store)
    }
}
