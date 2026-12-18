import Foundation
import AppKit
import Testing
@testable import Voice2Text

// MARK: - Fakes

/// `AXReading` over integer node ids. Records every call in `calls`; `onCall` can block or advance
/// a fake clock. Thread-safe (the engine calls it on its queue).
final class FakeAXReader: AXReading, @unchecked Sendable {
    typealias Node = Int

    var focused: Int?
    var focusedError: AXReadError?
    var summaries: [Int: AXNodeSummary] = [:]
    var summaryErrors: [Int: AXReadError] = [:]
    var childrenOf: [Int: [Int]] = [:]
    var bounds: [Int: [AXTextRange: CGRect]] = [:]
    var strings: [Int: [AXTextRange: String]] = [:]
    var markerBounds: [Int: CGRect] = [:]
    var lines: [Int: Int] = [:]
    var lineRanges: [Int: [Int: AXTextRange]] = [:]
    var onCall: ((String) -> Void)?

    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    private func record(_ call: String) {
        lock.lock()
        _calls.append(call)
        lock.unlock()
        onCall?(call)
    }

    func resetCalls() {
        lock.lock()
        _calls = []
        lock.unlock()
    }

    func focusedElement(pid: pid_t) throws -> Int? {
        record("focused")
        if let focusedError { throw focusedError }
        return focused
    }

    func summary(_ node: Int) throws -> AXNodeSummary {
        record("summary:\(node)")
        if let error = summaryErrors[node] { throw error }
        return summaries[node] ?? AXNodeSummary()
    }

    func children(_ node: Int, max: Int) throws -> [Int] {
        record("children:\(node)")
        return Array((childrenOf[node] ?? []).prefix(max))
    }

    func bounds(_ node: Int, range: AXTextRange) throws -> CGRect? {
        record("bounds:\(node):\(range.location),\(range.length)")
        return bounds[node]?[range]
    }

    func string(_ node: Int, range: AXTextRange) throws -> String? {
        record("string:\(node):\(range.location),\(range.length)")
        return strings[node]?[range]
    }

    func selectedTextMarkerRange(_ node: Int) throws -> AnyObject? {
        record("marker:\(node)")
        return markerBounds[node] == nil ? nil : NSString(string: "marker-\(node)")
    }

    func bounds(_ node: Int, markerRange: AnyObject) throws -> CGRect? {
        record("markerBounds:\(node)")
        return markerBounds[node]
    }

    func insertionLine(_ node: Int) throws -> Int? {
        record("line:\(node)")
        return lines[node]
    }

    func rangeForLine(_ node: Int, _ line: Int) throws -> AXTextRange? {
        record("rangeForLine:\(node):\(line)")
        return lineRanges[node]?[line]
    }

    func isSame(_ a: Int, _ b: Int) -> Bool { a == b }
}

final class FakeAXWriter: AXAttributeWriting, @unchecked Sendable {
    struct Write: Equatable {
        let attribute: String
        let pid: pid_t
        let value: Bool
    }

    private(set) var writes: [Write] = []
    /// attribute → result for `setBool` (default `.success`).
    var results: [String: AXError] = [:]
    /// "attribute:pid" → current value for `getBool`.
    var values: [String: Bool] = [:]

    func setBool(_ attribute: CFString, pid: pid_t, _ value: Bool) -> AXError {
        let name = attribute as String
        writes.append(Write(attribute: name, pid: pid, value: value))
        let result = results[name] ?? .success
        if result == .success { values["\(name):\(pid)"] = value }
        return result
    }

    func getBool(_ attribute: CFString, pid: pid_t) -> Bool? {
        values["\(attribute as String):\(pid)"]
    }

    func writes(of attribute: CFString) -> [Write] {
        writes.filter { $0.attribute == attribute as String }
    }
}

/// Thread-safe fake clock.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval

    init(_ start: TimeInterval = 100) { value = start }

    var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ dt: TimeInterval) {
        lock.lock()
        value += dt
        lock.unlock()
    }
}

enum CaretFixtures {
    static let primaryHeight: CGFloat = 1000
    static let screens = [CGRect(x: 0, y: 0, width: 1600, height: 1000)]
    static let env = CaretEnvironment(primaryHeight: primaryHeight, screenFrames: screens, secure: .off)
    static let pid: pid_t = 4242
    /// AX frame of the default text area.
    static let fieldFrame = CGRect(x: 100, y: 100, width: 400, height: 300)

    /// Node 1 = focused text area with the caret at `range`.
    static func textArea(range: AXTextRange? = AXTextRange(5, 0), frame: CGRect = fieldFrame, role: String = "AXTextArea") -> FakeAXReader {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: role, subrole: nil, frame: frame, selectedRange: range)
        return reader
    }

    static func run(_ reader: FakeAXReader, env: CaretEnvironment = env, cachedLeaf: Int? = nil,
                    clock: @escaping () -> TimeInterval = { 0 }) -> CaretLadderOutcome<Int> {
        CaretLadder.run(reader: reader, pid: pid, env: env, cachedLeaf: cachedLeaf, clock: clock)
    }

    static func fix(x: CGFloat = 300, y: CGFloat = 500, h: CGFloat = 18, confidence: CaretFix.Confidence = .caret,
                    pid: pid_t = pid, token: UInt64 = 1) -> CaretFix {
        CaretFix(rect: CGRect(x: x, y: y, width: 0, height: h), confidence: confidence, pid: pid,
                 timestamp: 0, focusToken: token)
    }

    static func context(pid: pid_t = pid, bundleId: String? = "com.apple.TextEdit", secure: SecureInputState = .off) -> CaretRequestContext {
        var e = env
        e.secure = secure
        return CaretRequestContext(
            app: AppIdentity(pid: pid, bundleId: bundleId, bundleURL: nil, launchDate: Date(timeIntervalSince1970: 1)),
            env: e,
            voiceOverEnabled: false
        )
    }
}

/// Records `scheduleOnMain` calls; the test fires them by hand (main thread only).
final class FakeMainScheduler: @unchecked Sendable {
    struct Item {
        let delay: TimeInterval
        let block: () -> Void
    }

    private(set) var items: [Item] = []

    func schedule(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        items.append(Item(delay: delay, block: block))
    }

    /// Run and remove the scheduled blocks (all, or those at `index`).
    func fire(_ index: Int? = nil) {
        if let index {
            items.remove(at: index).block()
        } else {
            let all = items
            items = []
            all.forEach { $0.block() }
        }
    }
}

final class FakeObserver: CaretObserving {
    private(set) var invalidated = false
    func invalidate() { invalidated = true }
}

final class InMemoryOwnershipStore: EnhancedUIOwnershipStoring, @unchecked Sendable {
    var records: [EnhancedUIOwnershipRecord] = []
    private(set) var saves = 0

    func load() -> [EnhancedUIOwnershipRecord] { records }

    func save(_ records: [EnhancedUIOwnershipRecord]) {
        saves += 1
        self.records = records
    }
}

/// Engine with fakes. `context` / `trusted` are set by the test before requesting.
final class EngineHarness: @unchecked Sendable {
    let reader: FakeAXReader
    let writer = FakeAXWriter()
    let clock = FakeClock()
    let scheduler = FakeMainScheduler()
    var context: CaretRequestContext
    var trusted = true
    /// AX observer factory (called on the queue while tracking); nil → no observer.
    var makeObserver: ((pid_t) -> CaretObserving?)?
    private let sleepLock = NSLock()
    private var _sleeps: [TimeInterval] = []
    var sleeps: [TimeInterval] {
        sleepLock.lock()
        defer { sleepLock.unlock() }
        return _sleeps
    }
    private(set) var engine: CaretLocatorEngine<FakeAXReader, FakeAXWriter>!

    init(reader: FakeAXReader, context: CaretRequestContext = CaretFixtures.context(),
         isAlive: @escaping (AppKey) -> Bool = { _ in true }, ownershipStore: EnhancedUIOwnershipStoring? = nil) {
        self.reader = reader
        self.context = context
        let clock = self.clock
        let scheduler = self.scheduler
        engine = CaretLocatorEngine(
            reader: reader,
            writer: writer,
            clock: { clock.now },
            sleeper: { [weak self] dt in self?.recordSleep(dt) },
            contextProvider: { [unowned self] in self.context },
            isTrusted: { [unowned self] in self.trusted },
            fileExists: { _ in false },
            isAlive: isAlive,
            ownPID: 1,
            observerFactory: { [unowned self] pid, _ in self.makeObserver?(pid) },
            ownershipStore: ownershipStore,
            scheduleOnMain: { delay, block in scheduler.schedule(delay, block) }
        )
    }

    /// Wait until every block queued on the locator queue so far has run.
    func flushQueue() {
        engine.queue.sync {}
    }

    private func recordSleep(_ dt: TimeInterval) {
        sleepLock.lock()
        _sleeps.append(dt)
        sleepLock.unlock()
    }

    @MainActor
    func request() async -> CaretReport {
        await withCheckedContinuation { continuation in
            engine.requestFix { continuation.resume(returning: $0) }
        }
    }
}

// MARK: - Geometry (1–7)

@Suite("CaretGeometry")
struct CaretGeometryTests {
    private let h = CaretFixtures.primaryHeight
    private let screens = CaretFixtures.screens

    @Test("1: a zero-width caret of height 18 passes")
    func zeroWidthCaretPasses() {
        #expect(CaretGeometry.isCaretPlausible(CGRect(x: 200, y: 300, width: 0, height: 18), primaryHeight: h, screens: screens, anchor: nil))
    }

    @Test("2: height 0 / 2 / 160 fail; 159 passes")
    func heightBounds() {
        for bad in [CGFloat(0), 2, 160] {
            #expect(!CaretGeometry.isCaretPlausible(CGRect(x: 200, y: 300, width: 0, height: bad), primaryHeight: h, screens: screens, anchor: nil))
        }
        #expect(CaretGeometry.isCaretPlausible(CGRect(x: 200, y: 300, width: 0, height: 159), primaryHeight: h, screens: screens, anchor: nil))
    }

    @Test("3: NaN or infinity fails")
    func nonFinite() {
        #expect(!CaretGeometry.isCaretPlausible(CGRect(x: CGFloat.nan, y: 300, width: 0, height: 18), primaryHeight: h, screens: screens, anchor: nil))
        #expect(!CaretGeometry.isCaretPlausible(CGRect(x: 200, y: CGFloat.infinity, width: 0, height: 18), primaryHeight: h, screens: screens, anchor: nil))
        #expect(!CaretGeometry.isLinePlausible(CGRect(x: 200, y: 300, width: CGFloat.infinity, height: 18), primaryHeight: h, screens: screens, anchor: nil))
    }

    @Test("4: the Electron sentinel (0, primaryHeight) fails")
    func electronSentinel() {
        // A tall screen so the sentinel's centre is on screen: only the sentinel rule rejects it.
        let tall = [CGRect(x: 0, y: -100, width: 1600, height: 1200)]
        #expect(!CaretGeometry.isCaretPlausible(CGRect(x: 0, y: h, width: 0, height: 18), primaryHeight: h, screens: tall, anchor: nil))
        #expect(!CaretGeometry.isCaretPlausible(CGRect(x: 0, y: h + 4, width: 0, height: 18), primaryHeight: h, screens: tall, anchor: nil))
        #expect(CaretGeometry.isCaretPlausible(CGRect(x: 1, y: h - 40, width: 0, height: 18), primaryHeight: h, screens: tall, anchor: nil))
    }

    @Test("5: off-screen fails; secondary screens left of or above the primary pass")
    func screens5() {
        let multi = screens + [CGRect(x: -1920, y: 0, width: 1920, height: 1080), CGRect(x: 0, y: 1000, width: 1600, height: 900)]
        #expect(!CaretGeometry.isCaretPlausible(CGRect(x: 3000, y: 300, width: 0, height: 18), primaryHeight: h, screens: screens, anchor: nil))
        // Left screen: negative x. Above the primary: negative AX y.
        #expect(CaretGeometry.isCaretPlausible(CGRect(x: -500, y: 300, width: 0, height: 18), primaryHeight: h, screens: multi, anchor: nil))
        #expect(CaretGeometry.isCaretPlausible(CGRect(x: 300, y: -500, width: 0, height: 18), primaryHeight: h, screens: multi, anchor: nil))
        #expect(!CaretGeometry.isCaretPlausible(CGRect(x: 300, y: -500, width: 0, height: 18), primaryHeight: h, screens: screens, anchor: nil))
    }

    @Test("6: a rect outside the anchor margin fails; no anchor skips the check")
    func anchorMargin() {
        let anchor = CGRect(x: 100, y: 100, width: 400, height: 300)
        let inside = CGRect(x: 540, y: 200, width: 0, height: 18)      // 40 pt right of the field
        let outside = CGRect(x: 800, y: 200, width: 0, height: 18)
        #expect(CaretGeometry.isCaretPlausible(inside, primaryHeight: h, screens: screens, anchor: anchor))
        #expect(!CaretGeometry.isCaretPlausible(outside, primaryHeight: h, screens: screens, anchor: anchor))
        #expect(CaretGeometry.isCaretPlausible(outside, primaryHeight: h, screens: screens, anchor: nil))
    }

    @Test("7: toCocoa flips with the primary screen's height only")
    func toCocoa() {
        let r = CaretGeometry.toCocoa(CGRect(x: 10, y: 100, width: 0, height: 20), primaryHeight: 1000)
        #expect(r == CGRect(x: 10, y: 880, width: 0, height: 20))
        let screenAX = CaretGeometry.axFrame(ofScreen: CGRect(x: 0, y: 1000, width: 1600, height: 900), primaryHeight: 1000)
        #expect(screenAX == CGRect(x: 0, y: -900, width: 1600, height: 900))
    }
}

// MARK: - Ladder order (8–15)

@Suite("CaretLadder order")
struct CaretLadderOrderTests {
    private let h = CaretFixtures.primaryHeight

    @Test("8: the previous character's maxX comes first; (loc,0) is never asked")
    func previousCharacterFirst() {
        let reader = CaretFixtures.textArea()
        reader.strings[1] = [AXTextRange(4, 1): "a"]
        reader.bounds[1] = [AXTextRange(4, 1): CGRect(x: 200, y: 150, width: 8, height: 18),
                            AXTextRange(5, 0): CGRect(x: 999, y: 150, width: 0, height: 18)]
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.confidence == .caret)
        #expect(out.lookup.fix?.rect == CGRect(x: 208, y: h - 168, width: 0, height: 18))
        #expect(!reader.calls.contains("bounds:1:5,0"))
    }

    @Test("9: a previous newline goes to (loc,0)")
    func newlineSkipsPrevious() {
        let reader = CaretFixtures.textArea()
        reader.strings[1] = [AXTextRange(4, 1): "\n"]
        reader.bounds[1] = [AXTextRange(4, 1): CGRect(x: 480, y: 130, width: 8, height: 18),
                            AXTextRange(5, 0): CGRect(x: 110, y: 170, width: 0, height: 18)]
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.rect.minX == 110)
        #expect(!reader.calls.contains("bounds:1:4,1"))
        #expect(reader.calls.contains("bounds:1:5,0"))
    }

    @Test("10: loc = 0 skips step 4a")
    func locZeroSkipsPrevious() {
        let reader = CaretFixtures.textArea(range: AXTextRange(0, 0))
        reader.bounds[1] = [AXTextRange(0, 0): CGRect(x: 110, y: 110, width: 0, height: 18)]
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.rect.minX == 110)
        #expect(!reader.calls.contains { $0.hasPrefix("string:") })
    }

    @Test("11: (loc,0) with height 0 falls to the marker step's maxX")
    func markerAfterZeroHeight() {
        let reader = CaretFixtures.textArea()
        reader.bounds[1] = [AXTextRange(5, 0): CGRect(x: 110, y: 170, width: 0, height: 0)]
        reader.markerBounds[1] = CGRect(x: 300, y: 150, width: 2, height: 18)
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.confidence == .caret)
        #expect(out.lookup.fix?.rect.minX == 302)
    }

    @Test("12: then (loc,1) minX")
    func nextCharacter() {
        let reader = CaretFixtures.textArea()
        reader.bounds[1] = [AXTextRange(5, 1): CGRect(x: 320, y: 150, width: 8, height: 18)]
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.rect.minX == 320)
        #expect(reader.calls.firstIndex(of: "marker:1")! < reader.calls.firstIndex(of: "bounds:1:5,1")!)
    }

    @Test("13: a selection uses its end")
    func selectionEnd() {
        let reader = CaretFixtures.textArea(range: AXTextRange(3, 4))
        reader.strings[1] = [AXTextRange(6, 1): "x"]
        reader.bounds[1] = [AXTextRange(6, 1): CGRect(x: 250, y: 150, width: 8, height: 18)]
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.rect.minX == 258)
        #expect(reader.calls.contains("string:1:6,1"))
    }

    @Test("14: then .line from the insertion line")
    func lineStep() {
        let reader = CaretFixtures.textArea()
        reader.lines[1] = 2
        reader.lineRanges[1] = [2: AXTextRange(10, 20)]
        reader.bounds[1] = [AXTextRange(10, 20): CGRect(x: 100, y: 160, width: 300, height: 18)]
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.confidence == .line)
        #expect(out.lookup.fix?.rect == CGRect(x: 100, y: h - 178, width: 300, height: 18))
    }

    @Test("15: then .field; a 600 pt tall field gives .noGeometry")
    func fieldStep() {
        let reader = CaretFixtures.textArea()
        let out = CaretFixtures.run(reader)
        #expect(out.lookup.fix?.confidence == .field)
        #expect(out.lookup.fix?.rect == CaretGeometry.toCocoa(CaretFixtures.fieldFrame, primaryHeight: h))

        let tall = CaretFixtures.textArea(frame: CGRect(x: 100, y: 100, width: 400, height: 600))
        #expect(CaretFixtures.run(tall).lookup == .none(.noGeometry))
    }
}

// MARK: - Guards (16–24)

@Suite("CaretLadder guards")
struct CaretLadderGuardTests {
    @Test("16: a secure subrole stops the ladder after summary")
    func secureSubrole() {
        let reader = CaretFixtures.textArea()
        reader.summaries[1]?.subrole = "AXSecureTextField"
        #expect(CaretFixtures.run(reader).lookup == .none(.secureInput))
        #expect(reader.calls == ["focused", "summary:1"])
    }

    @Test("17: secure input held by the target makes zero calls; held by another pid, the ladder runs")
    func secureInputHolder() {
        let reader = CaretFixtures.textArea()
        var env = CaretFixtures.env
        env.secure = SecureInputState(isActive: true, holderPID: CaretFixtures.pid)
        #expect(CaretFixtures.run(reader, env: env).lookup == .none(.secureInput))
        #expect(reader.calls.isEmpty)

        env.secure = SecureInputState(isActive: true, holderPID: nil)
        #expect(CaretFixtures.run(reader, env: env).lookup == .none(.secureInput))
        #expect(reader.calls.isEmpty)

        env.secure = SecureInputState(isActive: true, holderPID: 77)
        #expect(CaretFixtures.run(reader, env: env).lookup.fix != nil)
        #expect(!reader.calls.isEmpty)
    }

    /// Web area 1 → chain 2, 3, … ; the last node has a selected range and a caret rect.
    private func webArea(leafDepth: Int) -> (FakeAXReader, Int) {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: "AXWebArea", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        var parent = 1
        for depth in 1...leafDepth {
            let node = depth + 1
            reader.childrenOf[parent] = [node]
            reader.summaries[node] = AXNodeSummary(role: "AXGroup", frame: CGRect(x: 100, y: 100, width: 600, height: 300))
            parent = node
        }
        reader.summaries[parent] = AXNodeSummary(role: "AXTextArea", frame: CGRect(x: 100, y: 100, width: 600, height: 300),
                                                 selectedRange: AXTextRange(0, 0))
        reader.bounds[parent] = [AXTextRange(0, 0): CGRect(x: 120, y: 120, width: 0, height: 18)]
        return (reader, parent)
    }

    @Test("18: a web area finds a leaf at depth 3 but not at depth 7")
    func descentDepth() {
        let (shallow, leaf3) = webArea(leafDepth: 3)
        let out = CaretFixtures.run(shallow)
        #expect(out.lookup.fix?.confidence == .caret)
        #expect(out.leaf == leaf3)

        let (deep, leaf7) = webArea(leafDepth: 7)
        let deepOut = CaretFixtures.run(deep)
        #expect(deepOut.lookup.fix == nil)
        #expect(!deep.calls.contains("summary:\(leaf7)"))
    }

    @Test("18b: focused children are tried first")
    func focusedFirst() {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: "AXWebArea", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        reader.childrenOf[1] = [2, 3]
        reader.summaries[2] = AXNodeSummary(role: "AXTextField", frame: CGRect(x: 100, y: 100, width: 300, height: 30), selectedRange: AXTextRange(0, 0))
        reader.summaries[3] = AXNodeSummary(role: "AXTextArea", frame: CGRect(x: 100, y: 300, width: 300, height: 200),
                                            selectedRange: AXTextRange(0, 0), isFocused: true)
        reader.bounds[2] = [AXTextRange(0, 0): CGRect(x: 110, y: 105, width: 0, height: 18)]
        reader.bounds[3] = [AXTextRange(0, 0): CGRect(x: 110, y: 310, width: 0, height: 18)]
        #expect(CaretFixtures.run(reader).leaf == 3)
    }

    @Test("19: with 500 children at most 64 nodes are visited")
    func descentNodeCap() {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        reader.childrenOf[1] = Array(2..<502)
        _ = CaretFixtures.run(reader)
        let visited = reader.calls.filter { $0.hasPrefix("summary:") && $0 != "summary:1" }.count
        #expect(visited <= 64)
        #expect(visited > 0)
    }

    @Test("20: unresponsive aborts; the 2 s backoff then makes zero calls")
    @MainActor
    func unresponsiveBackoff() async {
        let reader = CaretFixtures.textArea()
        reader.focusedError = .unresponsive
        #expect(CaretFixtures.run(reader).lookup == .none(.appUnresponsive))

        let harness = EngineHarness(reader: reader)
        #expect(await harness.request().lookup == .none(.appUnresponsive))
        reader.resetCalls()
        reader.focusedError = nil
        harness.clock.advance(1)
        #expect(await harness.request().lookup == .none(.appUnresponsive))
        #expect(reader.calls.isEmpty)
        harness.clock.advance(1.5)
        #expect(await harness.request().lookup.fix != nil)
    }

    @Test("21: an invalid cached leaf refetches exactly once")
    func invalidCachedLeaf() {
        let reader = CaretFixtures.textArea()
        reader.summaryErrors[7] = .invalidElement
        let out = CaretFixtures.run(reader, cachedLeaf: 7)
        #expect(out.lookup.fix?.confidence == .field)
        #expect(reader.calls.filter { $0 == "focused" }.count == 1)
        #expect(out.leaf == 1)
    }

    @Test("22: untrusted returns .notTrusted with zero calls")
    @MainActor
    func untrusted() async {
        let reader = CaretFixtures.textArea()
        let harness = EngineHarness(reader: reader)
        harness.trusted = false
        let report = await harness.request()
        #expect(report.lookup == .none(.notTrusted))
        #expect(report.pid == CaretFixtures.pid)
        #expect(reader.calls.isEmpty)
    }

    @Test("22b: own app frontmost is never queried")
    @MainActor
    func ownApp() async {
        let reader = CaretFixtures.textArea()
        let harness = EngineHarness(reader: reader, context: CaretFixtures.context(pid: 1))
        #expect(await harness.request().lookup == .none(.ownApp))
        #expect(reader.calls.isEmpty)
    }

    @Test("23: single-flight — 5 requests against a blocked ladder run it at most twice, completions on main")
    @MainActor
    func singleFlight() async {
        let reader = CaretFixtures.textArea()
        let gate = DispatchSemaphore(value: 0)
        reader.onCall = { call in
            if call == "focused" { gate.wait() }
        }
        let harness = EngineHarness(reader: reader)
        let results: [(CaretReport, Bool)] = await withCheckedContinuation { continuation in
            var collected: [(CaretReport, Bool)] = []
            for _ in 0..<5 {
                harness.engine.requestFix { report in
                    collected.append((report, Thread.isMainThread))
                    if collected.count == 5 { continuation.resume(returning: collected) }
                }
            }
            gate.signal()
            gate.signal()
        }
        #expect(results.count == 5)
        #expect(results.allSatisfy { $0.1 })
        #expect(results.allSatisfy { $0.0.lookup.fix != nil })
        #expect(harness.engine.ladderRunCount <= 2)
    }

    @Test("24: going over the 0.6 s budget gives .appUnresponsive")
    func budget() {
        let reader = CaretFixtures.textArea()
        let clock = FakeClock()
        reader.onCall = { _ in clock.advance(0.2) }
        let out = CaretFixtures.run(reader, clock: { clock.now })
        #expect(out.lookup == .none(.appUnresponsive))
    }

    @Test("24b: the cached leaf is reused while focus is unchanged")
    @MainActor
    func cachedLeafReuse() async {
        let reader = CaretFixtures.textArea()
        let harness = EngineHarness(reader: reader)
        _ = await harness.request()
        reader.resetCalls()
        let second = await harness.request()
        #expect(second.lookup.fix != nil)
        #expect(!reader.calls.contains("focused"))
    }
}

// MARK: - Placement machine

@Suite("CaretPlacementMachine")
struct CaretPlacementMachineTests {
    private let pid = CaretFixtures.pid

    private func report(_ lookup: CaretLookup, pid: pid_t? = CaretFixtures.pid) -> CaretReport {
        CaretReport(lookup: lookup, pid: pid)
    }

    @Test("A valid fix anchors at once; nil holds the last fix for 1.2 s, then hides")
    func holdThenHide() {
        var m = CaretPlacementMachine()
        let fix = CaretFixtures.fix()
        #expect(m.apply(report(.fix(fix)), now: 0) == .caret(fix))
        #expect(m.apply(report(.none(.noGeometry)), now: 0.5) == .caret(fix))
        #expect(m.apply(report(.none(.warmingUp)), now: 1.0) == .caret(fix))
        #expect(m.apply(report(.none(.noFocus)), now: 1.6) == .caret(fix))
        #expect(m.apply(report(.none(.noGeometry)), now: 1.75) == .hidden)
    }

    @Test("Alternating valid / nil never flickers")
    func alternating() {
        var m = CaretPlacementMachine()
        let fix = CaretFixtures.fix()
        for i in 0..<10 {
            let t = Double(i) * 0.5
            let lookup: CaretLookup = i.isMultiple(of: 2) ? .fix(fix) : .none(.noGeometry)
            #expect(m.apply(report(lookup), now: t) == .caret(fix))
        }
    }

    @Test("A downgrade on the same element needs 2 consecutive results; a new element switches at once")
    func downgrade() {
        var m = CaretPlacementMachine()
        let caret = CaretFixtures.fix(token: 1)
        let field = CaretFixtures.fix(x: 100, y: 400, h: 30, confidence: .field, token: 1)
        m.apply(report(.fix(caret)), now: 0)
        #expect(m.apply(report(.fix(field)), now: 0.5) == .caret(caret))
        #expect(m.apply(report(.fix(field)), now: 1.0) == .caret(field))

        var n = CaretPlacementMachine()
        n.apply(report(.fix(caret)), now: 0)
        let otherField = CaretFixtures.fix(x: 100, y: 400, h: 30, confidence: .field, token: 2)
        #expect(n.apply(report(.fix(otherField)), now: 0.5) == .caret(otherField))
    }

    @Test("A single downgrade between good fixes is ignored")
    func flakyDowngrade() {
        var m = CaretPlacementMachine()
        let caret = CaretFixtures.fix(token: 1)
        let line = CaretFixtures.fix(x: 100, y: 500, confidence: .line, token: 1)
        m.apply(report(.fix(caret)), now: 0)
        #expect(m.apply(report(.fix(line)), now: 0.5) == .caret(caret))
        #expect(m.apply(report(.fix(caret)), now: 1.0) == .caret(caret))
        #expect(m.apply(report(.fix(line)), now: 1.5) == .caret(caret))
    }

    @Test("An upgrade applies at once; moves under 2 pt are ignored")
    func upgradeAndJitter() {
        var m = CaretPlacementMachine()
        let field = CaretFixtures.fix(x: 100, y: 400, h: 30, confidence: .field)
        let caret = CaretFixtures.fix()
        m.apply(report(.fix(field)), now: 0)
        #expect(m.apply(report(.fix(caret)), now: 0.5) == .caret(caret))
        let jitter = CaretFixtures.fix(x: 301, y: 500.5)
        #expect(m.apply(report(.fix(jitter)), now: 1.0) == .caret(caret))
        let moved = CaretFixtures.fix(x: 310)
        #expect(m.apply(report(.fix(moved)), now: 1.5) == .caret(moved))
    }

    @Test("A pid change, secure input or own app hides at once")
    func immediateLoss() {
        let fix = CaretFixtures.fix()
        var a = CaretPlacementMachine()
        a.apply(report(.fix(fix)), now: 0)
        #expect(a.apply(report(.none(.noGeometry), pid: 99), now: 0.1) == .hidden)

        var b = CaretPlacementMachine()
        b.apply(report(.fix(fix)), now: 0)
        #expect(b.apply(report(.none(.secureInput)), now: 0.1) == .hidden)

        var c = CaretPlacementMachine()
        c.apply(report(.fix(fix)), now: 0)
        #expect(c.apply(report(.none(.ownApp)), now: 0.1) == .hidden)

        var d = CaretPlacementMachine()
        d.apply(report(.fix(fix)), now: 0)
        let other = CaretFixtures.fix(x: 50, y: 50, pid: 99)
        #expect(d.apply(report(.fix(other), pid: 99), now: 0.1) == .caret(other))
    }

    @Test("Lost → parked when the session has no capsule, hidden otherwise")
    func parkedVersusHidden() {
        var m = CaretPlacementMachine()
        #expect(m.placement == .hidden)
        m.allowsHiddenDot = false
        #expect(m.placement == .parked)
        let fix = CaretFixtures.fix()
        #expect(m.apply(report(.fix(fix)), now: 0) == .caret(fix))
        #expect(m.apply(report(.none(.secureInput)), now: 0.1) == .parked)
        m.reset()
        #expect(m.placement == .parked)
    }
}

// MARK: - Dot layout

@Suite("CaretDotLayout")
struct CaretDotLayoutTests {
    private let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    @Test("Caret and line: 11 pt right of the rect's right edge, vertically centred")
    func caretAndLine() {
        let caret = CaretFixtures.fix(x: 300, y: 500, h: 18)
        #expect(CaretDotLayout.centre(for: caret, screenFrame: screen) == CGPoint(x: 311, y: 509))
        let line = CaretFix(rect: CGRect(x: 100, y: 500, width: 400, height: 20), confidence: .line, pid: 1, timestamp: 0)
        #expect(CaretDotLayout.centre(for: line, screenFrame: screen) == CGPoint(x: 511, y: 510))
        #expect(CaretDotLayout.diameter(for: .caret) == 14)
        #expect(CaretDotLayout.diameter(for: .line) == 14)
    }

    @Test("Field: inside the top-right corner, 10 pt dot; short fields centre vertically")
    func field() {
        let tall = CaretFix(rect: CGRect(x: 100, y: 100, width: 400, height: 200), confidence: .field, pid: 1, timestamp: 0)
        #expect(CaretDotLayout.centre(for: tall, screenFrame: screen) == CGPoint(x: 489, y: 289))
        let short = CaretFix(rect: CGRect(x: 100, y: 100, width: 400, height: 20), confidence: .field, pid: 1, timestamp: 0)
        #expect(CaretDotLayout.centre(for: short, screenFrame: screen) == CGPoint(x: 489, y: 110))
        #expect(CaretDotLayout.diameter(for: .field) == 10)
    }

    @Test("Right screen edge: the dot mirrors to the left of the caret")
    func rightEdgeMirror() {
        let caret = CaretFixtures.fix(x: 1595, y: 500, h: 18)
        #expect(CaretDotLayout.centre(for: caret, screenFrame: screen) == CGPoint(x: 1584, y: 509))
    }

    @Test("Parked: where the capsule's centre would be; panel origin centres the 28 pt panel")
    func parked() {
        let visible = CGRect(x: 0, y: 40, width: 1600, height: 900)
        #expect(CaretDotLayout.parkedCentre(visibleFrame: visible, bottomOffset: 30) == CGPoint(x: 800, y: 70))
        #expect(CaretDotLayout.panelOrigin(centre: CGPoint(x: 800, y: 70)) == CGPoint(x: 786, y: 56))
    }

    @Test("HUD below the dot: clamped into the screen, flipped above near the bottom")
    func hudBelowDot() {
        let visible = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let dot = CGRect(x: 300, y: 500, width: 14, height: 14)
        #expect(CaretHUDWindow.originBelowDot(dot: dot, width: 200, height: 44, visibleFrame: visible) == CGPoint(x: 296, y: 446))
        let low = CGRect(x: 1590, y: 20, width: 14, height: 14)
        #expect(CaretHUDWindow.originBelowDot(dot: low, width: 200, height: 44, visibleFrame: visible) == CGPoint(x: 1392, y: 44))
    }
}

// MARK: - Review fixes: descent

@Suite("CaretLadder descent")
struct CaretLadderDescentTests {
    @Test("A deeper focused node with a selected range beats a shallower unfocused one")
    func focusedDeeperWins() {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: "AXWebArea", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        reader.childrenOf[1] = [2, 3]
        // Page search box: selected range, not focused, depth 1.
        reader.summaries[2] = AXNodeSummary(role: "AXTextField", frame: CGRect(x: 100, y: 20, width: 300, height: 30),
                                            selectedRange: AXTextRange(0, 0))
        reader.summaries[3] = AXNodeSummary(role: "AXGroup", frame: CGRect(x: 0, y: 100, width: 1200, height: 800))
        reader.childrenOf[3] = [4]
        // Focused editor, depth 2.
        reader.summaries[4] = AXNodeSummary(role: "AXTextArea", frame: CGRect(x: 100, y: 300, width: 600, height: 300),
                                            selectedRange: AXTextRange(0, 0), isFocused: true)
        reader.bounds[2] = [AXTextRange(0, 0): CGRect(x: 110, y: 25, width: 0, height: 18)]
        reader.bounds[4] = [AXTextRange(0, 0): CGRect(x: 110, y: 310, width: 0, height: 18)]
        #expect(CaretFixtures.run(reader).leaf == 4)

        // With no focused hit, the unfocused one is the fallback.
        reader.summaries[4]?.isFocused = false
        reader.summaries[4]?.selectedRange = nil
        #expect(CaretFixtures.run(reader).leaf == 2)
    }

    @Test("The budget is checked per child: a slow wide level stops early")
    func budgetPerChild() {
        let reader = FakeAXReader()
        reader.focused = 1
        reader.summaries[1] = AXNodeSummary(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        reader.childrenOf[1] = Array(2..<62)
        let clock = FakeClock()
        reader.onCall = { _ in clock.advance(0.05) }
        let out = CaretFixtures.run(reader, clock: { clock.now })
        #expect(out.lookup == .none(.appUnresponsive))
        let visited = reader.calls.filter { $0.hasPrefix("summary:") && $0 != "summary:1" }.count
        #expect(visited < 20)
    }
}

// MARK: - Review fixes: engine cache, token, observer

@Suite("CaretLocator engine cache")
struct CaretEngineCacheTests {
    @Test("The cached leaf expires 3 s after its step-1 fetch even while it keeps being reused")
    @MainActor
    func cacheExpiresFromFirstFetch() async {
        let reader = CaretFixtures.textArea()
        let harness = EngineHarness(reader: reader)
        #expect(await harness.request().lookup.fix != nil)
        reader.resetCalls()
        harness.clock.advance(1)
        _ = await harness.request()
        harness.clock.advance(1)
        _ = await harness.request()
        #expect(!reader.calls.contains("focused"))
        harness.clock.advance(1.5)   // 3.5 s since the fetch, 1.5 s since the last reuse
        #expect(await harness.request().lookup.fix != nil)
        #expect(reader.calls.contains("focused"))
    }

    @Test("A miss and a window element are never cached")
    @MainActor
    func missesAndWindowsNotCached() async {
        let tall = CaretFixtures.textArea(frame: CGRect(x: 100, y: 100, width: 400, height: 600))
        let missHarness = EngineHarness(reader: tall)
        #expect(await missHarness.request().lookup == .none(.noGeometry))
        tall.resetCalls()
        _ = await missHarness.request()
        #expect(tall.calls.contains("focused"))

        let window = FakeAXReader()
        window.focused = 1
        window.summaries[1] = AXNodeSummary(role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        window.markerBounds[1] = CGRect(x: 300, y: 150, width: 2, height: 18)
        let windowHarness = EngineHarness(reader: window)
        #expect(await windowHarness.request().lookup.fix?.confidence == .caret)
        window.resetCalls()
        _ = await windowHarness.request()
        #expect(window.calls.contains("focused"))
    }

    @Test("A transient miss does not change the focus token of the same element")
    @MainActor
    func tokenSurvivesTransientMiss() async {
        let reader = CaretFixtures.textArea()
        reader.bounds[1] = [AXTextRange(5, 0): CGRect(x: 110, y: 110, width: 0, height: 18)]
        let harness = EngineHarness(reader: reader)
        guard let caret = await harness.request().lookup.fix else {
            Issue.record("no caret fix")
            return
        }
        #expect(caret.confidence == .caret)
        reader.summaryErrors[1] = .unresponsive
        #expect(await harness.request().lookup == .none(.appUnresponsive))
        reader.summaryErrors[1] = nil
        reader.bounds = [:]
        harness.clock.advance(2.5)   // past the unresponsive backoff
        let field = await harness.request().lookup.fix
        #expect(field?.confidence == .field)
        #expect(field?.focusToken == caret.focusToken)
    }

    @Test("A failed AX observer is retried for the same pid after 2 s, and created after the wake write")
    @MainActor
    func observerRetry() async {
        let reader = CaretFixtures.textArea()
        let harness = EngineHarness(reader: reader, context: CaretFixtures.context(bundleId: "com.microsoft.VSCode"))
        var attempts = 0
        var manualWritesAtFirstAttempt: Int?
        harness.makeObserver = { [unowned harness] _ in
            attempts += 1
            if attempts == 1 {
                manualWritesAtFirstAttempt = harness.writer.writes(of: AXPrivate.manualAccessibility).count
                return nil
            }
            return FakeObserver()
        }
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        #expect(attempts == 1)
        #expect(manualWritesAtFirstAttempt == 1)
        harness.clock.advance(1)
        _ = await harness.request()
        #expect(attempts == 1)       // throttled
        harness.clock.advance(1.5)
        _ = await harness.request()
        #expect(attempts == 2)
        harness.clock.advance(1)
        _ = await harness.request()
        #expect(attempts == 2)       // created: kept for this pid
        harness.engine.endTracking()
        harness.flushQueue()
    }

    @Test("beginTracking right after a pre-warm does not write Manual a second time")
    @MainActor
    func prewarmSkipsEpochBump() async {
        let reader = CaretFixtures.textArea()
        let harness = EngineHarness(reader: reader, context: CaretFixtures.context(bundleId: "com.microsoft.VSCode"))
        harness.engine.prewarm()
        harness.flushQueue()
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        #expect(harness.writer.writes(of: AXPrivate.manualAccessibility).count == 1)
        harness.engine.endTracking()
        harness.flushQueue()
    }
}

// MARK: - Review fixes: Enhanced UI revert scheduling

@Suite("CaretLocator Enhanced UI revert")
struct CaretEngineRevertTests {
    private static let browserOn = CaretWakeSettings(wakeElectron: true, wakeChromium: true)

    @MainActor
    private func chromeHarness(store: EnhancedUIOwnershipStoring? = nil) -> EngineHarness {
        let harness = EngineHarness(reader: CaretFixtures.textArea(),
                                    context: CaretFixtures.context(bundleId: "com.google.Chrome"),
                                    ownershipStore: store)
        harness.engine.updateSettings(Self.browserOn)
        return harness
    }

    private func reverts(_ harness: EngineHarness) -> Int {
        harness.writer.writes(of: AXPrivate.enhancedUserInterface).filter { !$0.value }.count
    }

    private func sets(_ harness: EngineHarness) -> Int {
        harness.writer.writes(of: AXPrivate.enhancedUserInterface).filter { $0.value }.count
    }

    @Test("endTracking schedules the revert after the 3 s grace; a new tracking span cancels it")
    @MainActor
    func graceRevert() async {
        let harness = chromeHarness()
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        #expect(sets(harness) == 1)
        harness.engine.endTracking()
        #expect(harness.scheduler.items.map(\.delay) == [3])
        harness.scheduler.fire()
        harness.flushQueue()
        #expect(reverts(harness) == 1)

        // Back-to-back: the next session starts inside the grace → no revert.
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        harness.engine.endTracking()
        harness.engine.beginTracking { _ in }
        harness.scheduler.fire()
        harness.flushQueue()
        #expect(reverts(harness) == 1)
        harness.engine.endTracking()
        harness.flushQueue()
    }

    @Test("A pre-warm with no tracking span reverts after the startup window plus the grace")
    @MainActor
    func prewarmWithoutSessionReverts() async {
        let harness = chromeHarness()
        harness.engine.prewarm()
        harness.flushQueue()
        #expect(sets(harness) == 1)
        #expect(harness.scheduler.items.map(\.delay) == [8])
        harness.scheduler.fire()
        harness.flushQueue()
        #expect(reverts(harness) == 1)
    }

    @Test("A pre-warm does not cancel the previous session's revert; a tracking span that begins cancels both")
    @MainActor
    func prewarmKeepsPreviousRevert() async {
        let harness = chromeHarness()
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        harness.engine.endTracking()
        harness.engine.prewarm()            // the next start, whose mic then fails
        harness.flushQueue()
        harness.scheduler.fire(0)           // the previous session's grace revert still runs
        harness.flushQueue()
        #expect(reverts(harness) == 1)

        let second = chromeHarness()
        second.engine.beginTracking { _ in }
        _ = await second.request()
        second.engine.endTracking()
        second.engine.prewarm()
        second.engine.beginTracking { _ in }   // this start succeeded
        second.scheduler.fire()
        second.flushQueue()
        #expect(reverts(second) == 0)
        second.engine.endTracking()
        second.flushQueue()
    }

    @Test("A revert queued behind a running ladder does not run once a new session began")
    @MainActor
    func revertRecheckedOnQueue() async {
        let harness = chromeHarness()
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        harness.engine.endTracking()
        let gate = DispatchSemaphore(value: 0)
        harness.engine.queue.async { gate.wait() }   // a ladder still running
        harness.scheduler.fire()                     // passes the main-thread check, queues the revert
        harness.engine.beginTracking { _ in }
        gate.signal()
        harness.flushQueue()
        #expect(reverts(harness) == 0)
        harness.engine.endTracking()
        harness.flushQueue()
    }

    @Test("revertEnhancedUINow reverts at once; a relaunched engine reverts what a crashed run left")
    @MainActor
    func quitAndRelaunch() async {
        let store = InMemoryOwnershipStore()
        let harness = chromeHarness(store: store)
        harness.engine.beginTracking { _ in }
        _ = await harness.request()
        harness.flushQueue()
        #expect(store.records.map(\.pid) == [CaretFixtures.pid])
        #expect(store.records.first?.bundleId == "com.google.Chrome")
        harness.engine.revertEnhancedUINow()
        #expect(reverts(harness) == 1)
        #expect(store.records.isEmpty)

        // Crash: the record survives; the next launch reverts it although the value now reads true.
        store.records = [EnhancedUIOwnershipRecord(bundleId: "com.google.Chrome", pid: 900,
                                                   launchDate: Date(timeIntervalSince1970: 5))]
        let relaunched = EngineHarness(reader: CaretFixtures.textArea(), ownershipStore: store)
        relaunched.writer.values["AXEnhancedUserInterface:900"] = true
        relaunched.engine.revertLeftoverEnhancedUI()
        relaunched.flushQueue()
        #expect(relaunched.writer.writes == [FakeAXWriter.Write(attribute: "AXEnhancedUserInterface", pid: 900, value: false)])
        #expect(store.records.isEmpty)

        // A recorded process that is gone (or whose pid was reused) is dropped without a write.
        store.records = [EnhancedUIOwnershipRecord(bundleId: "com.google.Chrome", pid: 901,
                                                   launchDate: Date(timeIntervalSince1970: 6))]
        let dead = EngineHarness(reader: CaretFixtures.textArea(), isAlive: { _ in false }, ownershipStore: store)
        dead.engine.revertLeftoverEnhancedUI()
        dead.flushQueue()
        #expect(dead.writer.writes.isEmpty)
        #expect(store.records.isEmpty)
    }
}

// MARK: - Review fixes: layout clamps and HUD clearance

@Suite("CaretDotLayout clamps")
struct CaretDotLayoutClampTests {
    private let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    @Test("A full-width .line at the right edge pins the dot inside the edge, not at the line's start")
    func fullWidthLine() {
        let line = CaretFix(rect: CGRect(x: 0, y: 500, width: 1600, height: 20), confidence: .line, pid: 1, timestamp: 0)
        #expect(CaretDotLayout.centre(for: line, screenFrame: screen) == CGPoint(x: 1591, y: 510))
    }

    @Test("A mirrored caret dot never leaves the screen's left edge")
    func mirroredCaretClamped() {
        let narrow = CGRect(x: 0, y: 0, width: 20, height: 1000)
        let caret = CaretFixtures.fix(x: 8, y: 500, h: 18)
        let centre = CaretDotLayout.centre(for: caret, screenFrame: narrow)
        #expect(centre.x >= 7)
        #expect(centre.x <= 13)
    }

    @Test("A field badge whose corner is off the screen is clamped below the menu bar and inside the edge")
    func fieldClamped() {
        let visible = CGRect(x: 0, y: 0, width: 1600, height: 975)
        let high = CaretFix(rect: CGRect(x: 100, y: 980, width: 400, height: 100), confidence: .field, pid: 1, timestamp: 0)
        #expect(CaretDotLayout.centre(for: high, screenFrame: screen, visibleFrame: visible) == CGPoint(x: 489, y: 970))
        let right = CaretFix(rect: CGRect(x: 1500, y: 100, width: 200, height: 200), confidence: .field, pid: 1, timestamp: 0)
        #expect(CaretDotLayout.centre(for: right, screenFrame: screen, visibleFrame: visible) == CGPoint(x: 1595, y: 289))
    }

    @Test("HUD below a 40 pt caret clears the caret line, and flips above it near the bottom")
    func hudClearsTallCaret() {
        let visible = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let caret = CGRect(x: 300, y: 480, width: 0, height: 40)
        let dot = CGRect(x: 304, y: 493, width: 14, height: 14)
        #expect(CaretHUDWindow.originBelowDot(dot: dot, anchor: caret, width: 200, height: 44, visibleFrame: visible)
                == CGPoint(x: 300, y: 426))
        let lowCaret = CGRect(x: 300, y: 20, width: 0, height: 40)
        let lowDot = CGRect(x: 304, y: 33, width: 14, height: 14)
        #expect(CaretHUDWindow.originBelowDot(dot: lowDot, anchor: lowCaret, width: 200, height: 44, visibleFrame: visible)
                == CGPoint(x: 300, y: 70))
    }
}

// MARK: - Review fixes: standalone flash

@Suite("RecordingIndicatorWindow standalone flash")
struct StandaloneFlashTests {
    @Test("Two flashes after stop within 0.36 s still tear the transient dot down")
    @MainActor
    func doubleFlashTearsDown() async throws {
        guard !NSScreen.screens.isEmpty else { return }   // headless: nothing to place
        let window = RecordingIndicatorWindow()
        window.setParksWhenCaretLost(true)                 // no fresh fix in tests → parked spot
        window.flashSuccess()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(window.visibleDot != nil)
        window.flashWarning(color: .systemOrange)
        try await Task.sleep(nanoseconds: 900_000_000)
        #expect(window.visibleDot == nil)
    }
}
