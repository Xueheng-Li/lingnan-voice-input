import Cocoa
import ApplicationServices

// MARK: - 光标定位（P0）：类型

/// One caret location. `rect` is in Cocoa coordinates (bottom-left origin, primary screen);
/// for `.caret` its width is 0 (the caret line itself).
struct CaretFix: Equatable, Sendable {
    /// How much of the caret we know: only the text field, the caret's line, or the caret itself.
    /// Ordered so `<` means "less precise".
    enum Confidence: Int, Sendable, Comparable {
        case field, line, caret

        static func < (lhs: Confidence, rhs: Confidence) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let rect: CGRect
    let confidence: Confidence
    let pid: pid_t
    /// `ProcessInfo.systemUptime` when the fix was read.
    let timestamp: TimeInterval
    /// Changes when the locator sees a different focused element (same element → same token).
    /// The placement machine uses it to tell "same field, flaky step" from "user moved focus".
    var focusToken: UInt64 = 0
}

enum CaretMissReason: Equatable, Sendable {
    case notTrusted
    case secureInput
    case noFocus
    case noGeometry
    /// A Chromium / Electron tree was just woken and is not built yet: hold the last fix.
    case warmingUp
    case appUnresponsive
    /// Voice2Text itself is frontmost: never query our own pid (the AX request would need our main thread).
    case ownApp
}

/// Ladder result. There is no mouse fallback: `.none` hides (or parks) the dot.
enum CaretLookup: Equatable, Sendable {
    case fix(CaretFix)
    case none(CaretMissReason)

    var fix: CaretFix? {
        if case .fix(let f) = self { return f }
        return nil
    }
}

/// What a `requestFix` caller gets: the lookup plus the frontmost pid it was taken for
/// (nil when no frontmost app could be read).
struct CaretReport: Equatable, Sendable {
    let lookup: CaretLookup
    let pid: pid_t?
}

/// Why the locator thinks the caret may have moved (AX observer / app activation).
enum CaretMoveCause: Equatable, Sendable {
    case focusChanged
    case selectionChanged
    case activation
}

// MARK: - AX 属性名

/// Private WebKit / Chromium / Electron attribute names, kept in one place.
enum AXPrivate {
    static let selectedTextMarkerRange = "AXSelectedTextMarkerRange" as CFString
    static let boundsForTextMarkerRange = "AXBoundsForTextMarkerRange" as CFString
    static let manualAccessibility = "AXManualAccessibility" as CFString
    static let enhancedUserInterface = "AXEnhancedUserInterface" as CFString
}

/// `CFRange` without the C struct, so summaries stay `Equatable`.
struct AXTextRange: Hashable, Sendable {
    var location: Int
    var length: Int

    init(_ location: Int, _ length: Int) {
        self.location = location
        self.length = length
    }

    var end: Int { location + length }
}

/// The attributes the ladder needs from one node, read in one IPC call.
struct AXNodeSummary: Equatable, Sendable {
    var role: String?
    var subrole: String?
    /// AX coordinates (top-left origin, primary screen).
    var frame: CGRect?
    var selectedRange: AXTextRange?
    var isFocused: Bool = false
}

// MARK: - AX 读取抽象（测试注入假实现）

enum AXReadError: Error, Equatable {
    /// `.cannotComplete`: the app did not answer within the messaging timeout.
    case unresponsive
    /// `.invalidUIElement`: the element is gone.
    case invalidElement
}

/// AX reads the ladder makes. Live: `AXUIElement`; tests: integer node ids.
/// Every call runs on the locator queue, never on main.
protocol AXReading {
    associatedtype Node
    func focusedElement(pid: pid_t) throws -> Node?
    func summary(_ node: Node) throws -> AXNodeSummary
    func children(_ node: Node, max: Int) throws -> [Node]
    func bounds(_ node: Node, range: AXTextRange) throws -> CGRect?
    func string(_ node: Node, range: AXTextRange) throws -> String?
    func selectedTextMarkerRange(_ node: Node) throws -> AnyObject?
    func bounds(_ node: Node, markerRange: AnyObject) throws -> CGRect?
    func insertionLine(_ node: Node) throws -> Int?
    func rangeForLine(_ node: Node, _ line: Int) throws -> AXTextRange?
    func isSame(_ a: Node, _ b: Node) -> Bool
}

/// Value snapshot taken on main for one ladder run (`NSScreen` is not read off main).
struct CaretEnvironment: Equatable, Sendable {
    var primaryHeight: CGFloat
    /// Cocoa frames of every screen.
    var screenFrames: [CGRect]
    var secure: SecureInputState
}

// MARK: - 几何校验（纯函数，AX 左上原点坐标）

enum CaretGeometry {
    static let minHeight: CGFloat = 2
    static let maxHeight: CGFloat = 160
    static let maxCaretWidth: CGFloat = 200
    static let maxFieldHeight: CGFloat = 500
    static let anchorMargin: CGFloat = 48

    /// A Cocoa screen frame in AX coordinates.
    static func axFrame(ofScreen f: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }

    /// AX rect → Cocoa rect. Uses the primary screen's height only (`NSScreen.screens[0]`).
    static func toCocoa(_ r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func isFinite(_ r: CGRect) -> Bool {
        r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
    }

    /// Electron's "no caret" answer: `(0, primaryHeight)`.
    static func isElectronSentinel(_ r: CGRect, primaryHeight: CGFloat) -> Bool {
        r.minX == 0 && abs(r.minY - primaryHeight) < 5
    }

    static func centreIsOnScreen(_ r: CGRect, primaryHeight: CGFloat, screens: [CGRect]) -> Bool {
        let c = CGPoint(x: r.midX, y: r.midY)
        return screens.contains { axFrame(ofScreen: $0, primaryHeight: primaryHeight).contains(c) }
    }

    static func isNearAnchor(_ r: CGRect, anchor: CGRect?) -> Bool {
        guard let anchor, isFinite(anchor), anchor.width > 0, anchor.height > 0 else { return true }
        let margin = max(anchorMargin, 2 * r.height)
        return anchor.insetBy(dx: -anchorMargin, dy: -margin).contains(CGPoint(x: r.midX, y: r.midY))
    }

    /// A caret / character rect: checks height, not `isEmpty` (a real caret has zero width).
    static func isCaretPlausible(_ r: CGRect, primaryHeight: CGFloat, screens: [CGRect], anchor: CGRect?) -> Bool {
        guard isFinite(r), r.height > minHeight, r.height < maxHeight,
              r.width >= 0, r.width < maxCaretWidth else { return false }
        return passesPlacementChecks(r, primaryHeight: primaryHeight, screens: screens, anchor: anchor)
    }

    /// A line rect: same rules without the width cap.
    static func isLinePlausible(_ r: CGRect, primaryHeight: CGFloat, screens: [CGRect], anchor: CGRect?) -> Bool {
        guard isFinite(r), r.height > minHeight, r.height < maxHeight, r.width >= 0 else { return false }
        return passesPlacementChecks(r, primaryHeight: primaryHeight, screens: screens, anchor: anchor)
    }

    /// A text field frame: ≤ 500 pt tall (taller is a document / window, not a field) and on screen.
    static func isFieldPlausible(_ r: CGRect, primaryHeight: CGFloat, screens: [CGRect]) -> Bool {
        guard isFinite(r), r.width > 0, r.height > minHeight, r.height <= maxFieldHeight else { return false }
        guard !isElectronSentinel(r, primaryHeight: primaryHeight) else { return false }
        return centreIsOnScreen(r, primaryHeight: primaryHeight, screens: screens)
    }

    private static func passesPlacementChecks(_ r: CGRect, primaryHeight: CGFloat, screens: [CGRect], anchor: CGRect?) -> Bool {
        guard !isElectronSentinel(r, primaryHeight: primaryHeight) else { return false }
        guard centreIsOnScreen(r, primaryHeight: primaryHeight, screens: screens) else { return false }
        return isNearAnchor(r, anchor: anchor)
    }
}

// MARK: - 查询阶梯（纯逻辑，泛型于 AXReading）

struct CaretLadderOutcome<Node> {
    var lookup: CaretLookup
    /// The element the answer came from (cached for the next poll).
    var leaf: Node?
    /// Role of the element step 1 returned (the wake-up retry checks for AXWindow / AXApplication).
    var focusedRole: String?
    /// Role of `leaf` (the engine never caches a window / application element).
    var leafRole: String?
    /// The answer came from the cached leaf (step 1 was skipped).
    var fromCache = false
}

/// Steps 0–7 of design_tech §5. Runs on the locator queue.
struct CaretLadder<R: AXReading> {
    static var budget: TimeInterval { 0.6 }
    static var maxDescentDepth: Int { 6 }
    static var maxDescentNodes: Int { 64 }
    static var containerRoles: Set<String> { ["AXWebArea", "AXGroup", "AXWindow", "AXScrollArea"] }
    /// Roles whose frame is not a text field (no `.field` answer from them).
    static var nonFieldRoles: Set<String> { ["AXWindow", "AXApplication", "AXWebArea"] }

    private struct BudgetExceeded: Error {}

    let reader: R
    let pid: pid_t
    let env: CaretEnvironment
    let clock: () -> TimeInterval
    let startedAt: TimeInterval

    static func run(
        reader: R,
        pid: pid_t,
        env: CaretEnvironment,
        cachedLeaf: R.Node?,
        clock: @escaping () -> TimeInterval
    ) -> CaretLadderOutcome<R.Node> {
        // 0. Secure input held by the target (or by an unknown holder): zero AX calls.
        if env.secure.isActive, env.secure.holderPID == nil || env.secure.holderPID == pid {
            return CaretLadderOutcome(lookup: .none(.secureInput), leaf: nil, focusedRole: nil)
        }
        let ladder = CaretLadder(reader: reader, pid: pid, env: env, clock: clock, startedAt: clock())
        do {
            if let cachedLeaf {
                do {
                    var outcome = try ladder.locate(from: cachedLeaf)
                    outcome.fromCache = true
                    return outcome
                } catch AXReadError.invalidElement {
                    // Stale cached element: drop it and refetch from step 1, once.
                }
            }
            // 1. Focused element of the target app (never the system-wide element).
            guard let focused = try reader.focusedElement(pid: pid) else {
                return CaretLadderOutcome(lookup: .none(.noFocus), leaf: nil, focusedRole: nil)
            }
            try ladder.checkBudget()
            return try ladder.locate(from: focused)
        } catch AXReadError.invalidElement {
            return CaretLadderOutcome(lookup: .none(.noFocus), leaf: nil, focusedRole: nil)
        } catch {
            // `.unresponsive` or the 0.6 s budget ran out.
            return CaretLadderOutcome(lookup: .none(.appUnresponsive), leaf: nil, focusedRole: nil)
        }
    }

    private func checkBudget() throws {
        if clock() - startedAt > Self.budget { throw BudgetExceeded() }
    }

    private func outcome(_ lookup: CaretLookup, leaf: R.Node?, role: String?, leafRole: String?) -> CaretLadderOutcome<R.Node> {
        CaretLadderOutcome(lookup: lookup, leaf: leaf, focusedRole: role, leafRole: leafRole)
    }

    private func locate(from node: R.Node) throws -> CaretLadderOutcome<R.Node> {
        let summary = try reader.summary(node)
        let role = summary.role
        // 2. Password field.
        if summary.subrole == (kAXSecureTextFieldSubrole as String) {
            return outcome(.none(.secureInput), leaf: nil, role: role, leafRole: nil)
        }
        var leaf = node
        var leafSummary = summary
        var triedMarkerOnLeaf = false

        // 3. Container with no selection: web areas answer the marker step directly; otherwise
        // look for a descendant that has a selected range.
        if let role, Self.containerRoles.contains(role), summary.selectedRange == nil {
            triedMarkerOnLeaf = true
            if let fix = try markerCaret(node, anchor: summary.frame) {
                return outcome(.fix(fix), leaf: node, role: role, leafRole: role)
            }
            try checkBudget()
            if let hit = try descend(from: node) {
                let (child, childSummary) = hit
                if childSummary.subrole == (kAXSecureTextFieldSubrole as String) {
                    return outcome(.none(.secureInput), leaf: nil, role: role, leafRole: nil)
                }
                leaf = child
                leafSummary = childSummary
                triedMarkerOnLeaf = false
            }
            try checkBudget()
        }

        // 4. Caret steps.
        if let range = leafSummary.selectedRange {
            if let fix = try caretSteps(leaf, range: range, anchor: leafSummary.frame) {
                return outcome(.fix(fix), leaf: leaf, role: role, leafRole: leafSummary.role)
            }
        } else if !triedMarkerOnLeaf {
            if let fix = try markerCaret(leaf, anchor: leafSummary.frame) {
                return outcome(.fix(fix), leaf: leaf, role: role, leafRole: leafSummary.role)
            }
        }
        try checkBudget()

        // 5. Line.
        if let fix = try lineFix(leaf, anchor: leafSummary.frame) {
            return outcome(.fix(fix), leaf: leaf, role: role, leafRole: leafSummary.role)
        }
        try checkBudget()

        // 6. Field.
        if let frame = leafSummary.frame,
           !Self.nonFieldRoles.contains(leafSummary.role ?? ""),
           CaretGeometry.isFieldPlausible(frame, primaryHeight: env.primaryHeight, screens: env.screenFrames) {
            let fix = makeFix(CaretGeometry.toCocoa(frame, primaryHeight: env.primaryHeight), .field)
            return outcome(.fix(fix), leaf: leaf, role: role, leafRole: leafSummary.role)
        }

        // 7.
        return outcome(.none(.noGeometry), leaf: leaf, role: role, leafRole: leafSummary.role)
    }

    private func caretSteps(_ leaf: R.Node, range: AXTextRange, anchor: CGRect?) throws -> CaretFix? {
        let loc = range.end
        // a. The character before the caret, right edge. Fixes empty fields / end of text / the
        //    TextKit "one line too high at the end" bug. Skipped after a line break.
        if loc > 0,
           let previous = try reader.string(leaf, range: AXTextRange(loc - 1, 1)),
           !previous.isEmpty, !Self.isLineBreak(previous),
           let r = try reader.bounds(leaf, range: AXTextRange(loc - 1, 1)),
           caretPlausible(r, anchor: anchor) {
            return caretFix(edge: r.maxX, r)
        }
        try checkBudget()
        // b. The caret itself.
        if let r = try reader.bounds(leaf, range: AXTextRange(loc, 0)), caretPlausible(r, anchor: anchor) {
            return caretFix(edge: r.minX, r)
        }
        try checkBudget()
        // c. WebKit / Chromium text markers.
        if let fix = try markerCaret(leaf, anchor: anchor) {
            return fix
        }
        try checkBudget()
        // d. The character after the caret, left edge.
        if let r = try reader.bounds(leaf, range: AXTextRange(loc, 1)), caretPlausible(r, anchor: anchor) {
            return caretFix(edge: r.minX, r)
        }
        return nil
    }

    private func markerCaret(_ node: R.Node, anchor: CGRect?) throws -> CaretFix? {
        guard let marker = try reader.selectedTextMarkerRange(node),
              let r = try reader.bounds(node, markerRange: marker),
              caretPlausible(r, anchor: anchor) else { return nil }
        return caretFix(edge: r.maxX, r)
    }

    private func lineFix(_ leaf: R.Node, anchor: CGRect?) throws -> CaretFix? {
        guard let line = try reader.insertionLine(leaf), line >= 0,
              let lineRange = try reader.rangeForLine(leaf, line),
              let r = try reader.bounds(leaf, range: lineRange),
              CaretGeometry.isLinePlausible(r, primaryHeight: env.primaryHeight, screens: env.screenFrames, anchor: anchor)
        else { return nil }
        return makeFix(CaretGeometry.toCocoa(r, primaryHeight: env.primaryHeight), .line)
    }

    /// Breadth-first search for a node with a selected range, focused children first.
    /// Depth ≤ 6 below the container, at most 64 nodes summarised. A focused node with a selected
    /// range wins at any depth; the first unfocused one is only the fallback when the walk ends
    /// without a focused hit (a page's search box must not beat the focused editor below it).
    private func descend(from container: R.Node) throws -> (R.Node, AXNodeSummary)? {
        var frontier: [(node: R.Node, depth: Int)] = [(container, 0)]
        var visited = 0
        var fallback: (R.Node, AXNodeSummary)?
        while !frontier.isEmpty {
            let (node, depth) = frontier.removeFirst()
            guard depth < Self.maxDescentDepth else { continue }
            let remaining = Self.maxDescentNodes - visited
            guard remaining > 0 else { break }
            let kids: [R.Node]
            do {
                kids = try reader.children(node, max: remaining)
            } catch AXReadError.invalidElement {
                continue
            }
            var summaries: [(R.Node, AXNodeSummary)] = []
            for kid in kids {
                guard visited < Self.maxDescentNodes else { break }
                visited += 1
                do {
                    summaries.append((kid, try reader.summary(kid)))
                } catch AXReadError.invalidElement {
                    continue
                }
                // A slow but answering tree must not run one level past the budget.
                try checkBudget()
            }
            let ordered = summaries.filter { $0.1.isFocused } + summaries.filter { !$0.1.isFocused }
            if let hit = ordered.first(where: { $0.1.isFocused && $0.1.selectedRange != nil }) {
                return hit
            }
            if fallback == nil, let hit = ordered.first(where: { $0.1.selectedRange != nil }) {
                fallback = hit
            }
            frontier.append(contentsOf: ordered.map { (node: $0.0, depth: depth + 1) })
            try checkBudget()
        }
        return fallback
    }

    private func caretPlausible(_ r: CGRect, anchor: CGRect?) -> Bool {
        CaretGeometry.isCaretPlausible(r, primaryHeight: env.primaryHeight, screens: env.screenFrames, anchor: anchor)
    }

    /// `.caret` fix: a zero-width line at `edge`, converted to Cocoa coordinates.
    private func caretFix(edge: CGFloat, _ r: CGRect) -> CaretFix {
        let ax = CGRect(x: edge, y: r.minY, width: 0, height: r.height)
        return makeFix(CaretGeometry.toCocoa(ax, primaryHeight: env.primaryHeight), .caret)
    }

    private func makeFix(_ cocoaRect: CGRect, _ confidence: CaretFix.Confidence) -> CaretFix {
        CaretFix(rect: cocoaRect, confidence: confidence, pid: pid, timestamp: clock())
    }

    static func isLineBreak(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { CharacterSet.newlines.contains($0) }
    }
}

// MARK: - 圆点位置（纯函数，Cocoa 坐标）

/// Where the dot goes for a fix (design_ui §2/§4). Positions are dot centres.
enum CaretDotLayout {
    static let caretDotDiameter: CGFloat = 14
    static let fieldDotDiameter: CGFloat = 10
    /// 4 pt gap + 7 pt dot radius.
    static let caretGap: CGFloat = 11
    static let fieldInset: CGFloat = 11
    static let panelSize: CGFloat = 28
    static let discDiameter: CGFloat = 24

    static func diameter(for confidence: CaretFix.Confidence) -> CGFloat {
        confidence == .field ? fieldDotDiameter : caretDotDiameter
    }

    /// `.caret` / `.line`: 4 pt right of the caret (line end), vertically centred. At the screen's
    /// right edge a `.caret` dot mirrors to the caret's left; a `.line` dot is pinned inside the edge
    /// (a line rect can span the whole editor, so its left end is nowhere near the insertion point).
    /// `.field`: inside the field's top-right corner, kept below the menu bar (`visibleFrame`).
    /// Every dot is clamped into its screen so it never straddles two displays (UI §2).
    static func centre(for fix: CaretFix, screenFrame: CGRect?, visibleFrame: CGRect? = nil) -> CGPoint {
        let r = fix.rect
        switch fix.confidence {
        case .caret, .line:
            let d = caretDotDiameter
            var x = r.maxX + caretGap
            if let screenFrame, x + d / 2 > screenFrame.maxX {
                x = fix.confidence == .caret ? r.minX - caretGap : screenFrame.maxX - d / 2 - 2
            }
            return clamp(CGPoint(x: x, y: r.midY), diameter: d, screenFrame: screenFrame, visibleFrame: nil)
        case .field:
            let y = r.height < 24 ? r.midY : r.maxY - fieldInset
            return clamp(CGPoint(x: r.maxX - fieldInset, y: y), diameter: fieldDotDiameter,
                         screenFrame: screenFrame, visibleFrame: visibleFrame)
        }
    }

    /// Keep a dot of `diameter` fully inside `screenFrame`; with `visibleFrame`, also below its top
    /// (the menu bar).
    private static func clamp(_ p: CGPoint, diameter d: CGFloat, screenFrame: CGRect?, visibleFrame: CGRect?) -> CGPoint {
        guard let s = screenFrame, s.width > d, s.height > d else { return p }
        var maxY = s.maxY - d / 2
        if let v = visibleFrame, v.height > d { maxY = min(maxY, v.maxY - d / 2) }
        return CGPoint(x: min(max(p.x, s.minX + d / 2), s.maxX - d / 2),
                       y: min(max(p.y, s.minY + d / 2), maxY))
    }

    /// Parked dot: where the capsule would sit (centre of a capsule `bottomOffset` above the bottom).
    static func parkedCentre(visibleFrame: CGRect, bottomOffset: CGFloat) -> CGPoint {
        CGPoint(x: visibleFrame.midX, y: visibleFrame.minY + bottomOffset)
    }

    /// Panel origin for a dot centre (panel is `panelSize` square, rounded to whole points).
    static func panelOrigin(centre: CGPoint) -> CGPoint {
        CGPoint(x: (centre.x - panelSize / 2).rounded(), y: (centre.y - panelSize / 2).rounded())
    }
}

// MARK: - 位置状态机（迟滞，纯逻辑）

/// What the dot shows: at a caret fix, parked at the bottom of the screen, or nothing.
enum CaretDotPlacement: Equatable {
    case caret(CaretFix)
    case parked
    case hidden
}

/// Result → placement reducer (design_interaction §3).
/// - A valid fix anchors at once; moves < 2 pt are ignored; upgrades apply at once.
/// - A downgrade on the same pid and element needs 2 consecutive lower results.
/// - nil on the same pid holds the last fix for 1.2 s, then loses it.
/// - pid change, secure input, own app, not trusted: lose at once.
/// - Lost → `.hidden`, or `.parked` when the session has no capsule (`allowsHiddenDot == false`).
struct CaretPlacementMachine: Equatable {
    enum State: Equatable {
        case anchored(CaretFix)
        case holding(CaretFix, since: TimeInterval)
        case lost
    }

    static let holdDuration: TimeInterval = 1.2
    static let jitterTolerance: CGFloat = 2
    static let downgradeConfirmations = 2

    private(set) var state: State = .lost
    var allowsHiddenDot = true
    private var downgradeStreak = 0

    var placement: CaretDotPlacement {
        switch state {
        case .anchored(let fix), .holding(let fix, _):
            return .caret(fix)
        case .lost:
            return allowsHiddenDot ? .hidden : .parked
        }
    }

    private var currentFix: CaretFix? {
        switch state {
        case .anchored(let fix), .holding(let fix, _): return fix
        case .lost: return nil
        }
    }

    /// pid of the fix the dot shows (nil when lost).
    var currentPid: pid_t? { currentFix?.pid }

    mutating func reset() {
        state = .lost
        downgradeStreak = 0
    }

    @discardableResult
    mutating func apply(_ report: CaretReport, now: TimeInterval) -> CaretDotPlacement {
        if let current = currentFix, current.pid != report.pid {
            lose()
        }
        switch report.lookup {
        case .fix(let fix):
            accept(fix)
        case .none(let reason):
            if Self.losesImmediately(reason) {
                lose()
            } else {
                switch state {
                case .anchored(let fix):
                    state = .holding(fix, since: now)
                case .holding(_, let since):
                    if now - since >= Self.holdDuration { lose() }
                case .lost:
                    break
                }
            }
        }
        return placement
    }

    static func losesImmediately(_ reason: CaretMissReason) -> Bool {
        switch reason {
        case .secureInput, .ownApp, .notTrusted: return true
        case .noFocus, .noGeometry, .warmingUp, .appUnresponsive: return false
        }
    }

    private mutating func lose() {
        state = .lost
        downgradeStreak = 0
    }

    private mutating func accept(_ fix: CaretFix) {
        guard let current = currentFix, current.pid == fix.pid else {
            downgradeStreak = 0
            state = .anchored(fix)
            return
        }
        if fix.confidence < current.confidence, fix.focusToken == current.focusToken {
            downgradeStreak += 1
            if downgradeStreak < Self.downgradeConfirmations {
                state = .anchored(current)
                return
            }
        }
        downgradeStreak = 0
        if fix.confidence == current.confidence, Self.isJitter(fix.rect, current.rect) {
            state = .anchored(current)
            return
        }
        state = .anchored(fix)
    }

    static func isJitter(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < jitterTolerance && abs(a.minY - b.minY) < jitterTolerance
            && abs(a.maxX - b.maxX) < jitterTolerance && abs(a.maxY - b.maxY) < jitterTolerance
    }
}

// MARK: - 定位器：线程、单飞、缓存、观察者

/// Frontmost app as the locator / waker see it.
struct AppIdentity: Equatable, Sendable {
    let pid: pid_t
    let bundleId: String?
    let bundleURL: URL?
    let launchDate: Date?

    var key: AppKey { AppKey(pid: pid, launchDate: launchDate) }
}

/// `(pid, launchDate)`: pids are reused, so the launch date makes the key unique.
struct AppKey: Hashable, Sendable {
    let pid: pid_t
    let launchDate: Date?
}

/// Everything one request needs, snapshotted on main.
struct CaretRequestContext: Sendable {
    var app: AppIdentity?
    var env: CaretEnvironment
    var voiceOverEnabled: Bool
}

/// Live observer handle; `invalidate()` runs on the locator queue.
protocol CaretObserving: AnyObject {
    func invalidate()
}

/// Runs a block on main after a delay. Live: `DispatchQueue.main.asyncAfter`; tests record and fire.
typealias CaretMainScheduler = (TimeInterval, @escaping () -> Void) -> Void

/// Background caret locator (design_tech §7). Main-thread API: `beginTracking` / `endTracking` /
/// `prewarm` / `requestFix` / `cachedFix` / `updateSettings` / `revertEnhancedUINow` /
/// `revertLeftoverEnhancedUI`. Every AX call runs on the serial `queue` with a 0.25 s per-element
/// messaging timeout; results come back on main.
final class CaretLocatorEngine<Reader: AXReading, Writer: AXAttributeWriting>: @unchecked Sendable {
    let queue: DispatchQueue

    // Injected dependencies.
    private let reader: Reader
    private let waker: ChromiumAccessibilityWaker<Writer>
    private let clock: () -> TimeInterval
    private let sleeper: (TimeInterval) -> Void
    private let contextProvider: () -> CaretRequestContext
    private let isTrusted: () -> Bool
    private let ownPID: pid_t
    private let observerFactory: ((pid_t, @escaping (String) -> Void) -> CaretObserving?)?
    private let activationCenter: NotificationCenter?
    private let scheduleOnMain: CaretMainScheduler
    private let revertGrace: TimeInterval
    private let prewarmStartupWindow: TimeInterval

    // Main-thread state.
    private var isTracking = false
    private var onCaretMaybeMoved: ((CaretMoveCause) -> Void)?
    private var activationObserver: NSObjectProtocol?
    private var settings = CaretWakeSettings()
    private var lastPrewarmAt: TimeInterval?

    // Lock-protected (main ↔ queue).
    private let lock = NSLock()
    private struct PendingRequest {
        var context: CaretRequestContext
        var activationEpoch: UInt64
        var settings: CaretWakeSettings
    }
    private var pending: PendingRequest?
    private var waiters: [(CaretReport) -> Void] = []
    private var drainScheduled = false
    private var lastFix: CaretFix?
    private var focusEpoch: UInt64 = 0
    private var activationEpoch: UInt64 = 0
    /// Bumped by `beginTracking` only. A scheduled Enhanced UI revert runs only if no tracking span
    /// began since it was scheduled (checked on main and again on the queue).
    private var trackingGeneration: UInt64 = 0
    /// Number of times the ladder ran (tests).
    private var ladderRuns = 0

    // Queue-confined state (AX objects never leave `queue`).
    private var cachedLeaf: Reader.Node?
    private var cachedPid: pid_t?
    private var cachedFocusEpoch: UInt64 = 0
    /// When the cached leaf was fetched by step 1. Not refreshed on reuse.
    private var cachedAt: TimeInterval = 0
    /// Last element that produced a fix, kept only to derive `focusToken`. Survives `dropCache`
    /// (a transient miss must not look like a new element); reset on a pid or focus-epoch change.
    private var tokenLeaf: Reader.Node?
    private var tokenPid: pid_t?
    private var tokenFocusEpoch: UInt64 = 0
    private var focusToken: UInt64 = 0
    private var unresponsiveUntil: [pid_t: TimeInterval] = [:]
    private var trusted: Bool?
    private var observer: CaretObserving?
    private var observerPid: pid_t?
    /// A failed observer creation is retried for the same pid after `observerRetryDelay`.
    private var observerRetry: (pid: pid_t, at: TimeInterval)?
    private var queueTracking = false

    static var cacheLifetime: TimeInterval { 3 }
    static var unresponsiveBackoff: TimeInterval { 2 }
    static var warmRetryDelay: TimeInterval { 0.06 }
    static var observerRetryDelay: TimeInterval { 2 }
    static var defaultRevertGrace: TimeInterval { 3 }
    /// A pre-warm with no tracking span within this window (Esc during start, mic failure, start
    /// timeout) still gets the grace revert.
    static var defaultPrewarmStartupWindow: TimeInterval { 5 }
    /// Never cached: an Electron window answers before its tree is built, and the editor ends up
    /// deeper than the descent reaches from the window.
    static var nonCacheableRoles: Set<String> { ["AXWindow", "AXApplication"] }

    init(
        reader: Reader,
        writer: Writer,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleeper: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        contextProvider: @escaping () -> CaretRequestContext,
        isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isAlive: @escaping (AppKey) -> Bool = { _ in true },
        ownPID: pid_t = getpid(),
        observerFactory: ((pid_t, @escaping (String) -> Void) -> CaretObserving?)? = nil,
        activationCenter: NotificationCenter? = nil,
        ownershipStore: EnhancedUIOwnershipStoring? = nil,
        scheduleOnMain: @escaping CaretMainScheduler = { delay, block in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
        },
        revertGrace: TimeInterval = 3,             // `defaultRevertGrace`
        prewarmStartupWindow: TimeInterval = 5,    // `defaultPrewarmStartupWindow`
        queueLabel: String = "com.example.lingnanvoice.macos.caret"
    ) {
        self.queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.reader = reader
        self.waker = ChromiumAccessibilityWaker(writer: writer, fileExists: fileExists, isAlive: isAlive,
                                                ownershipStore: ownershipStore)
        self.clock = clock
        self.sleeper = sleeper
        self.contextProvider = contextProvider
        self.isTrusted = isTrusted
        self.ownPID = ownPID
        self.observerFactory = observerFactory
        self.activationCenter = activationCenter
        self.scheduleOnMain = scheduleOnMain
        self.revertGrace = revertGrace
        self.prewarmStartupWindow = prewarmStartupWindow
    }

    // MARK: Main-thread API

    /// Start a tracking span (the dot is live). Registers the activation observer and, on the queue,
    /// the AX observer for the frontmost pid. `onCaretMaybeMoved` is called on main.
    func beginTracking(onCaretMaybeMoved: @escaping (CaretMoveCause) -> Void) {
        self.onCaretMaybeMoved = onCaretMaybeMoved
        guard !isTracking else { return }
        isTracking = true
        // Cancels every pending Enhanced UI revert: the previous session's grace and a pre-warm's.
        lock.lock()
        trackingGeneration &+= 1
        lock.unlock()
        // A pre-warm a moment ago already re-asserted the wake for this activation.
        let now = clock()
        if lastPrewarmAt.map({ now - $0 > 5 }) ?? true {
            bumpActivationEpoch()
        }
        if let center = activationCenter {
            activationObserver = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleActivation()
            }
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.queueTracking = true
            self.trusted = nil          // re-read once per tracking span
        }
    }

    func endTracking() {
        guard isTracking else { return }
        isTracking = false
        onCaretMaybeMoved = nil
        if let activationObserver, let center = activationCenter {
            center.removeObserver(activationObserver)
        }
        activationObserver = nil
        queue.async { [weak self] in
            guard let self else { return }
            self.queueTracking = false
            self.removeObserver()
            self.observerRetry = nil
            self.dropCache()
            self.tokenLeaf = nil
            self.tokenPid = nil
        }
        // Enhanced UI revert after a grace period; a new tracking span cancels it.
        scheduleRevert(after: revertGrace)
    }

    /// Session start: wake the frontmost app so its warm-up overlaps mic startup. Wake write only.
    /// Does not cancel a previous session's pending revert: only a tracking span that actually
    /// begins does. If none begins within the startup window, the same grace revert runs.
    func prewarm() {
        lastPrewarmAt = clock()
        bumpActivationEpoch()
        let context = contextProvider()
        let epoch = currentActivationEpoch()
        let settings = self.settings
        guard let app = context.app, app.pid != ownPID else { return }
        queue.async { [weak self] in
            guard let self, self.isTrustedCached() else { return }
            _ = self.waker.prepare(app: app, activationEpoch: epoch, settings: settings,
                                   voiceOverEnabled: context.voiceOverEnabled, now: self.clock())
        }
        scheduleRevert(after: prewarmStartupWindow + revertGrace)
    }

    /// Single-flight request: at most one ladder running plus one pending; every waiter gets the
    /// newest result on main.
    func requestFix(_ completion: @escaping (CaretReport) -> Void) {
        let context = contextProvider()
        let request = PendingRequest(context: context, activationEpoch: currentActivationEpoch(), settings: settings)
        lock.lock()
        pending = request
        waiters.append(completion)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule {
            queue.async { [weak self] in self?.drain() }
        }
    }

    /// Last fix if it is younger than `maxAge`. Zero IPC.
    func cachedFix(maxAge: TimeInterval) -> CaretFix? {
        lock.lock()
        defer { lock.unlock() }
        guard let lastFix, clock() - lastFix.timestamp <= maxAge else { return nil }
        return lastFix
    }

    func updateSettings(_ newSettings: CaretWakeSettings) {
        let old = settings
        settings = newSettings
        guard old != newSettings else { return }
        let voiceOver = contextProvider().voiceOverEnabled
        queue.async { [weak self] in
            self?.waker.settingsChanged(from: old, to: newSettings, voiceOverEnabled: voiceOver)
        }
    }

    /// App termination (also the controlled relaunch): revert every Enhanced UI write now, because
    /// a pending grace revert dies with the process. Waits at most `timeout` for the queue (a ladder
    /// may be running; each write is bounded by the 0.25 s messaging timeout).
    func revertEnhancedUINow(timeout: TimeInterval = 1.5) {
        let voiceOver = contextProvider().voiceOverEnabled
        let done = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            self?.waker.revertEnhancedUI(voiceOverEnabled: voiceOver)
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Launch: revert Enhanced UI left on by a previous run that crashed or was killed, for every
    /// recorded `(pid, launchDate)` that still matches a running process.
    func revertLeftoverEnhancedUI() {
        let voiceOver = contextProvider().voiceOverEnabled
        queue.async { [weak self] in
            self?.waker.revertEnhancedUI(voiceOverEnabled: voiceOver)
        }
    }

    /// Tests: how many times the ladder ran.
    var ladderRunCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return ladderRuns
    }

    private func scheduleRevert(after delay: TimeInterval) {
        let generation = currentTrackingGeneration()
        scheduleOnMain(delay) { [weak self] in
            guard let self, !self.isTracking, self.currentTrackingGeneration() == generation else { return }
            let voiceOver = self.contextProvider().voiceOverEnabled
            self.queue.async {
                // A session may have begun after the main-thread check: never revert under it
                // (its wake would rewrite true and restart Chrome's debounce).
                guard !self.queueTracking, self.currentTrackingGeneration() == generation else { return }
                self.waker.revertEnhancedUI(voiceOverEnabled: voiceOver)
            }
        }
    }

    private func handleActivation() {
        guard isTracking else { return }
        bumpActivationEpoch()
        lock.lock()
        focusEpoch &+= 1
        lock.unlock()
        onCaretMaybeMoved?(.activation)
    }

    private func handleObserverNotification(_ name: String) {
        guard isTracking else { return }
        if name == (kAXFocusedUIElementChangedNotification as String) {
            lock.lock()
            focusEpoch &+= 1
            lock.unlock()
            onCaretMaybeMoved?(.focusChanged)
        } else {
            onCaretMaybeMoved?(.selectionChanged)
        }
    }

    private func bumpActivationEpoch() {
        lock.lock()
        activationEpoch &+= 1
        lock.unlock()
    }

    private func currentActivationEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return activationEpoch
    }

    private func currentTrackingGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return trackingGeneration
    }

    // MARK: Queue

    private func isTrustedCached() -> Bool {
        if let trusted { return trusted }
        let value = isTrusted()
        trusted = value
        return value
    }

    private func drain() {
        lock.lock()
        let request = pending
        let callbacks = waiters
        pending = nil
        waiters = []
        drainScheduled = false
        lock.unlock()
        guard let request else { return }

        let report = locate(request)

        lock.lock()
        if let fix = report.lookup.fix { lastFix = fix }
        lock.unlock()
        DispatchQueue.main.async {
            for callback in callbacks { callback(report) }
        }
    }

    private func locate(_ request: PendingRequest) -> CaretReport {
        guard let app = request.context.app else {
            return CaretReport(lookup: .none(.noFocus), pid: nil)
        }
        let pid = app.pid
        func report(_ lookup: CaretLookup) -> CaretReport { CaretReport(lookup: lookup, pid: pid) }

        if pid == ownPID { return report(.none(.ownApp)) }
        guard isTrustedCached() else { return report(.none(.notTrusted)) }
        let env = request.context.env
        if env.secure.isActive, env.secure.holderPID == nil || env.secure.holderPID == pid {
            return report(.none(.secureInput))
        }
        let now = clock()
        if let until = unresponsiveUntil[pid] {
            if now < until { return report(.none(.appUnresponsive)) }
            unresponsiveUntil[pid] = nil
        }

        let wake = waker.prepare(app: app, activationEpoch: request.activationEpoch, settings: request.settings,
                                 voiceOverEnabled: request.context.voiceOverEnabled, now: now)
        // After the wake write: a dormant Electron / Chromium tree can refuse the subscription.
        if queueTracking { ensureObserver(pid: pid, now: now) }

        lock.lock()
        let epoch = focusEpoch
        ladderRuns += 1
        lock.unlock()
        var leaf: Reader.Node?
        if let cachedLeaf, cachedPid == pid, cachedFocusEpoch == epoch, now - cachedAt <= Self.cacheLifetime {
            leaf = cachedLeaf
        }
        var outcome = CaretLadder.run(reader: reader, pid: pid, env: env, cachedLeaf: leaf, clock: clock)
        if wake.freshWrite, Self.needsWarmRetry(outcome) {
            sleeper(Self.warmRetryDelay)
            outcome = CaretLadder.run(reader: reader, pid: pid, env: env, cachedLeaf: nil, clock: clock)
        }

        var lookup = outcome.lookup
        switch lookup {
        case .none(.appUnresponsive):
            unresponsiveUntil[pid] = clock() + Self.unresponsiveBackoff
            dropCache()
            return report(lookup)
        case .none(.noFocus), .none(.noGeometry):
            if case .warming(let until) = wake.state, clock() < until {
                lookup = .none(.warmingUp)
            }
        default:
            break
        }

        // Cache only a freshly fetched element that gave a fix. The lifetime runs from that step-1
        // fetch and is not refreshed on reuse, so a stale element is re-checked within
        // `cacheLifetime` even when the app posts no focus notification.
        if lookup.fix != nil, let newLeaf = outcome.leaf,
           !Self.nonCacheableRoles.contains(outcome.leafRole ?? "") {
            if !outcome.fromCache {
                cachedLeaf = newLeaf
                cachedPid = pid
                cachedFocusEpoch = epoch
                cachedAt = now
            }
        } else {
            dropCache()
        }

        // Focus token: same element → same token (the placement machine's downgrade rule).
        if case .fix(var fix) = lookup {
            if let newLeaf = outcome.leaf, let old = tokenLeaf, tokenPid == pid, tokenFocusEpoch == epoch,
               reader.isSame(old, newLeaf) {
                // same element
            } else {
                focusToken &+= 1
                tokenLeaf = outcome.leaf
                tokenPid = pid
                tokenFocusEpoch = epoch
            }
            fix.focusToken = focusToken
            lookup = .fix(fix)
        }
        return report(lookup)
    }

    static func needsWarmRetry(_ outcome: CaretLadderOutcome<Reader.Node>) -> Bool {
        guard outcome.lookup.fix == nil else { return false }
        if outcome.lookup == .none(.noFocus) { return true }
        return outcome.focusedRole == "AXWindow" || outcome.focusedRole == "AXApplication"
    }

    private func dropCache() {
        cachedLeaf = nil
        cachedPid = nil
    }

    private func ensureObserver(pid: pid_t, now: TimeInterval) {
        guard let observerFactory, observerPid != pid else { return }
        if observer != nil { removeObserver() }   // the previous app's observer
        if let retry = observerRetry, retry.pid == pid, now < retry.at { return }
        if let created = observerFactory(pid, { [weak self] name in self?.handleObserverNotification(name) }) {
            observer = created
            observerPid = pid
            observerRetry = nil
        } else {
            // Busy (`.cannotComplete`) or not woken yet: retry shortly instead of never for this app.
            observerRetry = (pid, now + Self.observerRetryDelay)
        }
    }

    private func removeObserver() {
        guard let observer else {
            observerPid = nil
            return
        }
        observer.invalidate()
        self.observer = nil
        observerPid = nil
        // Release on main so a callback that is running right now cannot outlive its box.
        DispatchQueue.main.async { _ = observer }
    }
}

// MARK: - 实际 AX 实现

/// Live `AXReading` over `AXUIElement`. Every element it creates or returns gets a 0.25 s messaging
/// timeout (the timeout is per element and is not inherited). Never touches the global timeout.
struct LiveAXReader: AXReading {
    typealias Node = AXUIElement

    static let messagingTimeout: Float = 0.25

    private static func prepared(_ element: AXUIElement) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }

    /// `.cannotComplete` → unresponsive, `.invalidUIElement` → invalid; other errors → nil.
    private static func check(_ error: AXError) throws -> Bool {
        switch error {
        case .success: return true
        case .cannotComplete: throw AXReadError.unresponsive
        case .invalidUIElement: throw AXReadError.invalidElement
        default: return false
        }
    }

    private static func element(from ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return prepared(ref as! AXUIElement)
    }

    private static func axValue(_ ref: CFTypeRef?) -> AXValue? {
        guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let value = ref as! AXValue
        return AXValueGetType(value) == .axError ? nil : value
    }

    private static func rect(_ ref: CFTypeRef?) -> CGRect? {
        guard let value = axValue(ref), AXValueGetType(value) == .cgRect else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(value, .cgRect, &rect) ? rect : nil
    }

    private static func range(_ ref: CFTypeRef?) -> AXTextRange? {
        guard let value = axValue(ref), AXValueGetType(value) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value, .cfRange, &range) else { return nil }
        return AXTextRange(range.location, range.length)
    }

    private func copy(_ node: AXUIElement, _ attribute: CFString) throws -> CFTypeRef? {
        var ref: CFTypeRef?
        guard try Self.check(AXUIElementCopyAttributeValue(node, attribute, &ref)) else { return nil }
        return ref
    }

    private func copy(_ node: AXUIElement, _ attribute: CFString, parameter: CFTypeRef) throws -> CFTypeRef? {
        var ref: CFTypeRef?
        guard try Self.check(AXUIElementCopyParameterizedAttributeValue(node, attribute, parameter, &ref)) else { return nil }
        return ref
    }

    func focusedElement(pid: pid_t) throws -> AXUIElement? {
        let app = Self.prepared(AXUIElementCreateApplication(pid))
        do {
            return Self.element(from: try copy(app, kAXFocusedUIElementAttribute as CFString))
        } catch AXReadError.invalidElement {
            return nil   // the app itself is gone
        }
    }

    func summary(_ node: AXUIElement) throws -> AXNodeSummary {
        let attributes = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
            kAXSelectedTextRangeAttribute, kAXFocusedAttribute
        ] as CFArray
        var valuesRef: CFArray?
        guard try Self.check(AXUIElementCopyMultipleAttributeValues(node, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef)),
              let values = valuesRef as? [AnyObject], values.count == 6 else {
            return AXNodeSummary()
        }
        var summary = AXNodeSummary()
        summary.role = values[0] as? String
        summary.subrole = values[1] as? String
        if let posValue = Self.axValue(values[2]), let sizeValue = Self.axValue(values[3]),
           AXValueGetType(posValue) == .cgPoint, AXValueGetType(sizeValue) == .cgSize {
            var point = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(posValue, .cgPoint, &point), AXValueGetValue(sizeValue, .cgSize, &size) {
                summary.frame = CGRect(origin: point, size: size)
            }
        }
        summary.selectedRange = Self.range(values[4])
        summary.isFocused = (values[5] as? NSNumber)?.boolValue ?? false
        return summary
    }

    func children(_ node: AXUIElement, max: Int) throws -> [AXUIElement] {
        var valuesRef: CFArray?
        guard try Self.check(AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, max, &valuesRef)),
              let values = valuesRef as? [AnyObject] else { return [] }
        return values.compactMap { Self.element(from: $0) }
    }

    func bounds(_ node: AXUIElement, range: AXTextRange) throws -> CGRect? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &cfRange) else { return nil }
        return Self.rect(try copy(node, kAXBoundsForRangeParameterizedAttribute as CFString, parameter: parameter))
    }

    func string(_ node: AXUIElement, range: AXTextRange) throws -> String? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &cfRange) else { return nil }
        return try copy(node, kAXStringForRangeParameterizedAttribute as CFString, parameter: parameter) as? String
    }

    func selectedTextMarkerRange(_ node: AXUIElement) throws -> AnyObject? {
        try copy(node, AXPrivate.selectedTextMarkerRange)
    }

    func bounds(_ node: AXUIElement, markerRange: AnyObject) throws -> CGRect? {
        Self.rect(try copy(node, AXPrivate.boundsForTextMarkerRange, parameter: markerRange as CFTypeRef))
    }

    func insertionLine(_ node: AXUIElement) throws -> Int? {
        (try copy(node, kAXInsertionPointLineNumberAttribute as CFString) as? NSNumber)?.intValue
    }

    func rangeForLine(_ node: AXUIElement, _ line: Int) throws -> AXTextRange? {
        Self.range(try copy(node, kAXRangeForLineParameterizedAttribute as CFString, parameter: NSNumber(value: line)))
    }

    func isSame(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        CFEqual(a, b)
    }
}

/// Holds the notification handler for the C callback (`refcon`); released on main.
private final class CaretAXObserverBox {
    let handler: (String) -> Void
    init(handler: @escaping (String) -> Void) { self.handler = handler }
}

private let caretAXObserverCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let box = Unmanaged<CaretAXObserverBox>.fromOpaque(refcon).takeUnretainedValue()
    box.handler(notification as String)
}

/// AXObserver for focus / selection changes on one app. Created and invalidated on the locator queue
/// (add / remove are IPC); its run-loop source lives on the main run loop, so callbacks run on main.
final class LiveCaretAXObserver: CaretObserving {
    private let observer: AXObserver
    private let app: AXUIElement
    private let box: CaretAXObserverBox
    private static let notifications = [
        kAXFocusedUIElementChangedNotification as CFString,
        kAXSelectedTextChangedNotification as CFString
    ]

    init?(pid: pid_t, handler: @escaping (String) -> Void) {
        var created: AXObserver?
        guard AXObserverCreate(pid, caretAXObserverCallback, &created) == .success, let created else { return nil }
        observer = created
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, LiveAXReader.messagingTimeout)
        box = CaretAXObserverBox(handler: handler)
        let refcon = Unmanaged.passUnretained(box).toOpaque()
        var added = 0
        for name in Self.notifications where AXObserverAddNotification(observer, app, name, refcon) == .success {
            added += 1
        }
        guard added > 0 else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func invalidate() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        for name in Self.notifications {
            AXObserverRemoveNotification(observer, app, name)
        }
    }
}

// MARK: - 全局实例

typealias LiveCaretLocator = CaretLocatorEngine<LiveAXReader, LiveAXAttributeWriter>

enum CaretLocator {
    /// The app's locator. The dot (`RecordingIndicatorWindow`) is its only tracking client.
    static let shared: LiveCaretLocator = LiveCaretLocator(
        reader: LiveAXReader(),
        writer: LiveAXAttributeWriter(),
        contextProvider: { CaretLocator.liveContext() },
        isAlive: { key in
            guard let app = NSRunningApplication(processIdentifier: key.pid), !app.isTerminated else { return false }
            return app.launchDate == key.launchDate
        },
        observerFactory: { pid, handler in LiveCaretAXObserver(pid: pid, handler: handler) },
        activationCenter: NSWorkspace.shared.notificationCenter,
        // Tests never touch the user's real record of Enhanced UI writes.
        ownershipStore: RuntimeEnvironment.isRunningTests ? nil : UserDefaultsEnhancedUIOwnershipStore()
    )

    /// Main thread: frontmost app, screens, secure input, VoiceOver.
    static func liveContext() -> CaretRequestContext {
        let screens = NSScreen.screens
        let env = CaretEnvironment(
            primaryHeight: screens.first?.frame.height ?? 0,
            screenFrames: screens.map(\.frame),
            secure: FrontmostAppTracker.shared.secureInputState()
        )
        let app = NSWorkspace.shared.frontmostApplication.map {
            AppIdentity(pid: $0.processIdentifier, bundleId: $0.bundleIdentifier,
                        bundleURL: $0.bundleURL, launchDate: $0.launchDate)
        }
        return CaretRequestContext(app: app, env: env, voiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled)
    }
}
