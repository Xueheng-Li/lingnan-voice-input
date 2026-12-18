import AppKit

// MARK: - P3 兜底卡片（design_ui §6，design_interaction §3.5，D5）

/// One withheld segment: its full text and why it was not pasted.
struct InsertFallbackItem: Equatable, Identifiable {
    let id: UUID
    let text: String
    let reason: InsertionWithholdReason
    let createdAt: Date
    /// Polish streaming: the first `typedPrefixChars` characters were already typed into the original
    /// app before the target changed (the card still carries the complete text).
    let typedPrefixChars: Int

    init(id: UUID = UUID(), text: String, reason: InsertionWithholdReason,
         createdAt: Date = Date(), typedPrefixChars: Int = 0) {
        self.id = id
        self.text = text
        self.reason = reason
        self.createdAt = createdAt
        self.typedPrefixChars = typedPrefixChars
    }

    /// App names in the card are truncated to 12 characters (UI §6.4).
    static func truncatedName(_ name: String) -> String {
        name.count > 12 ? String(name.prefix(12)) + "…" : name
    }

    var title: String {
        switch reason {
        case .targetChanged(_, let to):
            return "这段没有粘贴到「\(Self.truncatedName(to.shortName))」"
        case .secureInput:
            return "安全输入已开启，没有粘贴"
        }
    }

    var subtitle: String {
        switch reason {
        case .targetChanged(let from, _):
            let fromName = Self.truncatedName(from.shortName)
            if typedPrefixChars > 0 {
                return "前 \(typedPrefixChars) 字已输入到「\(fromName)」；为免粘错位置，其余没有自动粘贴"
            }
            return "说这段时在「\(fromName)」，为免粘错位置，没有自动粘贴"
        case .secureInput:
            // 1Password 等 App 持有安全输入时，当前输入框不一定是密码框（UI 审查 G7）。
            return "密码框或终端「安全键盘输入」会开启它；可复制后粘贴"
        }
    }
}

/// Pure card model: the batch currently shown + the ≤ 20 most recent items (menu 「最近未插入的文字」).
struct InsertFallbackStore: Equatable {
    static let maxRecent = 20

    private(set) var recent: [InsertFallbackItem] = []
    /// Items of the card currently on screen (appended while visible, cleared when it closes).
    private(set) var batch: [InsertFallbackItem] = []

    mutating func append(_ item: InsertFallbackItem) {
        recent.append(item)
        if recent.count > Self.maxRecent { recent.removeFirst(recent.count - Self.maxRecent) }
        batch.append(item)
    }

    /// Reopen from the menu: the card shows every recent item again.
    mutating func reopenAll() { batch = recent }

    mutating func closeBatch() { batch = [] }

    /// Header for a batch (UI §6.4): single item → its own title/subtitle; K ≥ 2 → 「K 段没有插入」 + the
    /// latest item's reason.
    static func header(for batch: [InsertFallbackItem]) -> (title: String, subtitle: String) {
        guard let last = batch.last else { return ("", "") }
        if batch.count == 1 { return (last.title, last.subtitle) }
        // 多段时次文只描述最近一段，标明出处，免得和标题「K 段」对不上（UI 审查 G6）。
        return ("\(batch.count) 段没有插入", "最近一段：" + last.subtitle)
    }

    /// 「全部复制」: items back to back in insertion order, no separator (same as `sessionInsertedText`).
    static func combinedText(_ batch: [InsertFallbackItem]) -> String {
        batch.map(\.text).joined()
    }
}

/// Pure 20 s countdown with hover pause.
struct FallbackCardTimer: Equatable {
    static let lifetime: TimeInterval = 20

    private(set) var remaining: TimeInterval = FallbackCardTimer.lifetime
    private(set) var runningSince: TimeInterval?

    init(now: TimeInterval) { runningSince = now }

    mutating func restart(now: TimeInterval) {
        remaining = Self.lifetime
        runningSince = now
    }

    mutating func pause(now: TimeInterval) {
        guard let since = runningSince else { return }
        remaining = max(0, remaining - (now - since))
        runningSince = nil
    }

    mutating func resume(now: TimeInterval) {
        guard runningSince == nil else { return }
        runningSince = now
    }

    func remaining(now: TimeInterval) -> TimeInterval {
        guard let since = runningSince else { return remaining }
        return max(0, remaining - (now - since))
    }

    func isExpired(now: TimeInterval) -> Bool { remaining(now: now) <= 0 }

    var isPaused: Bool { runningSince == nil }
}

/// Pure presentation state of the card controller: countdown, hover, and a content generation that
/// every present / reopen bumps (C9, C10 / UI G8, G9).
struct FallbackCardPresentation: Equatable {
    private(set) var timer: FallbackCardTimer
    private(set) var isHovering = false
    /// Bumped whenever the shown content changes; a delayed close scheduled by 「复制」 only runs when
    /// the content it copied is still the content on screen.
    private(set) var contentGeneration: UInt64 = 0

    init(now: TimeInterval) { timer = FallbackCardTimer(now: now) }

    /// New / re-opened content: full 20 s again, but stay paused while the pointer is on the card
    /// (no `mouseEntered` will arrive to pause it a second time).
    mutating func contentChanged(now: TimeInterval) {
        contentGeneration &+= 1
        timer.restart(now: now)
        if isHovering { timer.pause(now: now) }
    }

    mutating func hoverChanged(_ hovering: Bool, now: TimeInterval) {
        isHovering = hovering
        if hovering { timer.pause(now: now) } else { timer.resume(now: now) }
    }

    /// The card closed: the pointer is no longer over it.
    mutating func closed() { isHovering = false }

    func shouldCloseAfterCopy(copiedGeneration: UInt64) -> Bool {
        copiedGeneration == contentGeneration
    }

    func isExpired(now: TimeInterval) -> Bool { timer.isExpired(now: now) }
    func remaining(now: TimeInterval) -> TimeInterval { timer.remaining(now: now) }
}

@MainActor
protocol InsertFallbackCardPresenting: AnyObject {
    /// Append one withheld segment to the card (show it if hidden) and restart the 20 s timer.
    func present(_ item: InsertFallbackItem)
    /// Menu 「最近未插入的文字（N）」.
    func reopen()
    var recentCount: Int { get }
    func dismiss()
}

// MARK: - 控制器

@MainActor
final class InsertFallbackCardController: InsertFallbackCardPresenting {
    static let shared = InsertFallbackCardController()

    private(set) var store = InsertFallbackStore()
    private var panel: InsertFallbackCardPanel?
    private var cardView: InsertFallbackCardView?
    private(set) var presentation = FallbackCardPresentation(now: 0)
    private var tickTimer: Timer?
    private var isShown = false
    private var pendingCopyClose: DispatchWorkItem?
    private var contrastObserver: NSObjectProtocol?
    /// Delay between a successful 「复制」 and the card closing (tests shorten it).
    var copyCloseDelay: TimeInterval = 1.6
    /// Notified when the recent-item count changes (menu title refresh).
    var onRecentChanged: (() -> Void)?

    /// Internal (not private) so tests can use a fresh instance; production uses `shared`.
    init() {}

    var recentCount: Int { store.recent.count }

    func present(_ item: InsertFallbackItem) {
        store.append(item)
        onRecentChanged?()
        show()
    }

    func reopen() {
        guard !store.recent.isEmpty else { return }
        store.reopenAll()
        show()
    }

    func dismiss() {
        store.closeBatch()
        pendingCopyClose?.cancel()
        pendingCopyClose = nil
        presentation.closed()
        tickTimer?.invalidate()
        tickTimer = nil
        guard isShown, let panel else { return }
        isShown = false
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.12 : 0.18
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShown else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    /// 「复制」 succeeded: close after `copyCloseDelay`, unless new content arrived meanwhile (C9).
    func noteCopied() {
        pendingCopyClose?.cancel()
        let generation = presentation.contentGeneration
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingCopyClose = nil
                guard self.presentation.shouldCloseAfterCopy(copiedGeneration: generation) else { return }
                self.dismiss()
            }
        }
        pendingCopyClose = work
        DispatchQueue.main.asyncAfter(deadline: .now() + copyCloseDelay, execute: work)
    }

    func noteHoverChanged(_ hovering: Bool) {
        presentation.hoverChanged(hovering, now: ProcessInfo.processInfo.systemUptime)
    }

    #if DEBUG
    var debugHasPendingCopyClose: Bool { pendingCopyClose != nil }
    #endif

    private func show() {
        let now = ProcessInfo.processInfo.systemUptime
        // New content: a close scheduled by an earlier 「复制」 must not take it down (C9).
        pendingCopyClose?.cancel()
        pendingCopyClose = nil
        presentation.contentChanged(now: now)
        guard !RuntimeEnvironment.isRunningTests else { return }
        let (p, view) = ensurePanel()
        view.configure(items: store.batch)
        view.setCountdown(fraction: CGFloat(presentation.remaining(now: now) / FallbackCardTimer.lifetime))
        let size = view.fittingSize
        // Once shown the card stays on its screen (UI §6.2); only a fresh card follows the mouse.
        let screen = (isShown ? p.screen?.visibleFrame : nil)
            ?? Self.mouseScreen()?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let frame = NSRect(
            x: screen.maxX - size.width - 16,
            y: screen.minY + 16,
            width: size.width,
            height: size.height
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !isShown {
            isShown = true
            p.setFrame(reduceMotion ? frame : frame.offsetBy(dx: 0, dy: -8), display: true)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = reduceMotion ? 0.12 : 0.22
                p.animator().alphaValue = 1
                p.animator().setFrame(frame, display: true)
            }
        } else {
            p.setFrame(frame, display: true)
            p.alphaValue = 1
            p.orderFrontRegardless()
        }
        startTicking()
    }

    private func startTicking() {
        guard tickTimer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if presentation.isExpired(now: now) {
            dismiss()
            return
        }
        cardView?.setCountdown(fraction: CGFloat(presentation.remaining(now: now) / FallbackCardTimer.lifetime))
    }

    /// Panel configuration. `isFloatingPanel` is NOT set: its setter resets the level to `.floating`,
    /// below the capsule and the HUD, so full-screen apps could cover the card (UI 审查 R1).
    static func makePanel() -> InsertFallbackCardPanel {
        let p = InsertFallbackCardPanel(
            contentRect: NSRect(x: 0, y: 0, width: InsertFallbackCardView.width, height: 160),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.ignoresMouseEvents = false
        p.isReleasedWhenClosed = false
        p.level = .statusBar   // last: nothing after this may reset it
        return p
    }

    private func ensurePanel() -> (InsertFallbackCardPanel, InsertFallbackCardView) {
        if let panel, let cardView { return (panel, cardView) }
        let p = Self.makePanel()
        let view = InsertFallbackCardView(frame: NSRect(x: 0, y: 0, width: InsertFallbackCardView.width, height: 160))
        view.onClose = { [weak self] in self?.dismiss() }
        view.onCopied = { [weak self] in self?.noteCopied() }
        view.onHoverChanged = { [weak self] hovering in self?.noteHoverChanged(hovering) }
        p.contentView = view
        panel = p
        cardView = view
        // 「增强对比度」 toggled while the card exists → re-resolve (UI 审查 G11).
        contrastObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cardView?.refreshColors() }
        }
        return (p, view)
    }

    private static func mouseScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}

/// Non-activating panel: clicking 「复制」 never steals focus from the user's input field.
final class InsertFallbackCardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Buttons on a non-key panel must accept the first click (otherwise it is eaten).
final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 卡片视图

@MainActor
final class InsertFallbackCardView: NSView {
    static let width: CGFloat = 340
    private static let inset: CGFloat = 14
    private static let maxBodyHeight: CGFloat = 8 * 18 + 16

    var onClose: (() -> Void)?
    var onCopied: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private let body = NSVisualEffectView()
    private let column = NSStackView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let scrollView = NSScrollView()
    private let itemsStack = NSStackView()
    private let copyButton = FirstMouseButton(title: "复制", target: nil, action: nil)
    private let closeButton = FirstMouseButton(title: "关闭", target: nil, action: nil)
    private let countdown = NSView()
    private var countdownWidth: NSLayoutConstraint?
    private var scrollHeight: NSLayoutConstraint?
    private var items: [InsertFallbackItem] = []
    private var rowCopyTargets: [ObjectIdentifier: String] = [:]
    private var rowCopyButtons: [FirstMouseButton] = []
    private var copyButtonResetGeneration: UInt64 = 0
    private var trackingArea: NSTrackingArea?
    /// Snapshot renderer only: render as if 「增强对比度」 were on / off.
    static var increaseContrastOverride: Bool?
    static let feedbackDuration: TimeInterval = 1.6

    // VoiceOver (UI 审查 R2): the card is a group with a readable label; the withheld text is its value.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "没有插入的听写文字" }
    override func accessibilityValue() -> Any? {
        items.map(\.text).joined(separator: "\n")
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build() {
        wantsLayer = true
        body.material = .hudWindow
        body.blendingMode = .behindWindow
        body.state = .active
        body.wantsLayer = true
        body.layer?.cornerRadius = 14
        body.layer?.masksToBounds = true
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: 10, right: Self.inset)
        column.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(column)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            body.leadingAnchor.constraint(equalTo: leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.topAnchor.constraint(equalTo: topAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            column.topAnchor.constraint(equalTo: body.topAnchor),
            column.bottomAnchor.constraint(equalTo: body.bottomAnchor)
        ])

        // Header: icon + title / subtitle.
        iconView.image = CapsuleStyle.symbol("doc.on.clipboard", fallback: "doc.on.doc", pointSize: 14)
        iconView.contentTintColor = CapsuleStyle.warn
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.preferredMaxLayoutWidth = Self.width - Self.inset * 2 - 22
        let texts = NSStackView(views: [titleLabel, subtitleLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        let header = NSStackView(views: [iconView, texts])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 8
        column.addArrangedSubview(header)

        // Body: the withheld text, scrolls past 8 lines.
        itemsStack.orientation = .vertical
        itemsStack.alignment = .leading
        itemsStack.spacing = 8
        itemsStack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        itemsStack.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(itemsStack)
        NSLayoutConstraint.activate([
            itemsStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            itemsStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            itemsStack.topAnchor.constraint(equalTo: document.topAnchor),
            itemsStack.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 8
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(scrollView)
        let height = scrollView.heightAnchor.constraint(equalToConstant: 40)
        scrollHeight = height
        NSLayoutConstraint.activate([
            height,
            scrollView.widthAnchor.constraint(equalToConstant: Self.width - Self.inset * 2),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])
        column.setCustomSpacing(10, after: scrollView)

        // Buttons.
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .regular
        copyButton.bezelColor = .controlAccentColor
        copyButton.keyEquivalent = ""
        copyButton.target = self
        copyButton.action = #selector(copyAll)
        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let buttons = NSStackView(views: [copyButton, closeButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.distribution = .fill
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalToConstant: Self.width - Self.inset * 2).isActive = true
        copyButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        column.addArrangedSubview(buttons)

        // 2 pt countdown line.
        countdown.wantsLayer = true
        countdown.translatesAutoresizingMaskIntoConstraints = false
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.addSubview(countdown)
        let widthConstraint = countdown.widthAnchor.constraint(equalToConstant: Self.width - Self.inset * 2)
        countdownWidth = widthConstraint
        NSLayoutConstraint.activate([
            line.heightAnchor.constraint(equalToConstant: 2),
            line.widthAnchor.constraint(equalToConstant: Self.width - Self.inset * 2),
            countdown.leadingAnchor.constraint(equalTo: line.leadingAnchor),
            countdown.topAnchor.constraint(equalTo: line.topAnchor),
            countdown.bottomAnchor.constraint(equalTo: line.bottomAnchor),
            widthConstraint
        ])
        column.addArrangedSubview(line)
        resolveColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        resolveColors()
    }

    /// Re-resolve after the system accessibility display options changed.
    func refreshColors() { resolveColors() }

    private func resolveColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let increaseContrast = Self.increaseContrastOverride
                ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            if increaseContrast {
                body.state = .inactive
                body.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                body.layer?.borderWidth = 1
                body.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.35).cgColor
            } else {
                // Full restore when the option is turned off again (UI 审查 G11).
                body.state = .active
                body.layer?.backgroundColor = nil
                body.layer?.borderWidth = 0.5
                body.layer?.borderColor = NSColor.separatorColor.cgColor
            }
            // Visible light box behind the text, so the 8 pt inset reads as a box (UI 审查 G5).
            // Drawn by the scroll view itself (a layer backgroundColor under NSScrollView is covered by
            // its clip view); the dynamic colour follows light / dark.
            scrollView.drawsBackground = true
            scrollView.backgroundColor = .quaternaryLabelColor
            scrollView.layer?.masksToBounds = true
            countdown.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.5).cgColor
        }
    }

    /// Snapshot rendering: an opaque material substitute (offscreen caching draws behind-window
    /// vibrancy as transparent).
    func prepareForSnapshot(fill: NSColor) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            body.state = .inactive
            body.layer?.backgroundColor = fill.cgColor
        }
    }

    func configure(items: [InsertFallbackItem]) {
        self.items = items
        let header = InsertFallbackStore.header(for: items)
        titleLabel.stringValue = header.title
        subtitleLabel.stringValue = header.subtitle
        copyButtonResetGeneration &+= 1   // a pending 「已复制」 revert belongs to the old content
        resetCopyButton()
        copyButton.setAccessibilityLabel(items.count >= 2 ? "全部复制 \(items.count) 段" : "复制这段文字")
        closeButton.setAccessibilityLabel("关闭卡片")

        for view in itemsStack.arrangedSubviews {
            itemsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowCopyTargets.removeAll()
        rowCopyButtons.removeAll()
        let textWidth = Self.width - Self.inset * 2 - 16 - (items.count >= 2 ? 52 : 0)
        for (index, item) in items.enumerated() {
            let label = NSTextField(wrappingLabelWithString: item.text)
            label.font = .systemFont(ofSize: 13)
            label.textColor = .labelColor
            label.isSelectable = false
            label.preferredMaxLayoutWidth = textWidth
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
            if items.count >= 2 {
                let rowCopy = FirstMouseButton(title: "复制", target: self, action: #selector(copyRow(_:)))
                rowCopy.bezelStyle = .rounded
                rowCopy.controlSize = .small
                rowCopy.font = .systemFont(ofSize: 11)
                rowCopyTargets[ObjectIdentifier(rowCopy)] = item.text
                rowCopy.setAccessibilityLabel(Self.rowCopyAccessibilityLabel(index: index + 1, text: item.text))
                rowCopyButtons.append(rowCopy)
                let row = NSStackView(views: [label, rowCopy])
                row.orientation = .horizontal
                row.alignment = .top
                row.spacing = 6
                itemsStack.addArrangedSubview(row)
            } else {
                itemsStack.addArrangedSubview(label)
            }
        }
        itemsStack.layoutSubtreeIfNeeded()
        let contentHeight = itemsStack.fittingSize.height
        scrollHeight?.constant = min(max(contentHeight, 34), Self.maxBodyHeight)
        layoutSubtreeIfNeeded()
        if let document = scrollView.documentView {
            document.scroll(.zero)
        }
    }

    func setCountdown(fraction: CGFloat) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        countdown.isHidden = reduceMotion
        countdownWidth?.constant = (Self.width - Self.inset * 2) * max(0, min(1, fraction))
    }

    /// 「复制第 i 段：前 10 字」, so VoiceOver users can tell the row buttons apart.
    static func rowCopyAccessibilityLabel(index: Int, text: String) -> String {
        let head = text.count > 10 ? String(text.prefix(10)) + "…" : text
        return "复制第 \(index) 段：\(head)"
    }

    private func resetCopyButton() {
        copyButton.title = items.count >= 2 ? "全部复制" : "复制"
        copyButton.image = nil
    }

    @objc private func copyAll() {
        let text = InsertFallbackStore.combinedText(items)
        if Self.writeToPasteboard(text) {
            copyButton.title = "已复制"
            copyButton.image = CapsuleStyle.symbol("checkmark", pointSize: 11)
            copyButton.imagePosition = .imageLeading
            onCopied?()
        } else {
            copyButton.title = "复制失败，请重试"
        }
        // Revert after the feedback period (if the card is still up with the same content).
        let generation = copyButtonResetGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.feedbackDuration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.copyButtonResetGeneration == generation else { return }
                self.resetCopyButton()
            }
        }
    }

    @objc private func copyRow(_ sender: NSButton) {
        guard let text = rowCopyTargets[ObjectIdentifier(sender)] else { return }
        sender.title = Self.writeToPasteboard(text) ? "已复制" : "失败"
        // The row button reverts like the main button (UI 审查 G9).
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.feedbackDuration) { [weak sender] in
            MainActor.assumeIsolated { sender?.title = "复制" }
        }
    }

    #if DEBUG
    /// Tests: accessibility labels of the main / close / per-row buttons.
    var debugButtonAccessibilityLabels: (main: String?, close: String?, rows: [String?]) {
        (copyButton.accessibilityLabel(), closeButton.accessibilityLabel(),
         rowCopyButtons.map { $0.accessibilityLabel() })
    }
    #endif

    @objc private func closeTapped() { onClose?() }

    /// A user-initiated copy: written as-is, never restored. If it lands inside a segment's 300 ms
    /// restore window, that restore sees the changed `changeCount` and skips (the user's copy wins).
    static func writeToPasteboard(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    // Hover pauses the countdown.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }
}

/// Top-anchored document view for the card's scroll view.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
