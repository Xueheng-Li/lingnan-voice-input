import Cocoa

/// A lightweight floating HUD bubble shown just below the recording dot to deliver L2 warnings
/// ("没听到声音 / 录音中断…"). Non-activating, ignores mouse events, auto-fades. With `.caret`
/// placement it anchors to where the dot actually is (`RecordingIndicatorWindow.visibleDot`); it runs
/// no AX query of its own and never follows the mouse.
///
/// The SF Symbol shown inside the HUD does NOT violate the "menu bar must stay single-state /
/// no mic.slash" constraint — that rule is about the persistent NSStatusBar icon, not transient HUDs.
final class CaretHUDWindow {
    static let shared = CaretHUDWindow()
    private init() {}

    /// Owner-class of the currently shown bubble. Lets a caller hide only the bubble it owns
    /// (e.g. hybrid provisional updates may clear a transient wrong-mic bubble but MUST NOT erase a
    /// persistent T4 "transcription stall" warning — that one stays until a real success收起 it).
    enum Kind: Equatable {
        /// Delayed microphone-start progress. It is hidden by its owning start operation only.
        case startup
        /// Wrong-mic / no-speech / Electron-downgrade等 transient, soft-resettable bubbles (default).
        case transient
        /// T4 "有声音却无转写" stall warning — sticky during the failure window; only success clears it.
        case stall
    }

    /// Where the bubble is anchored (D1). With the dictation capsule on, bubbles sit 8 pt above the
    /// capsule (caret positioning often fails in Electron / terminals); otherwise below the caret dot.
    /// Only the POSITION changes — `Kind` dedup, auto-hide and every caller's trigger rules are untouched.
    enum Placement: Equatable {
        case caret
        case aboveCapsule(NSRect)
    }

    /// Supplied by `DictationCapsuleController`; nil → `.caret` (unchanged behaviour).
    var placementProvider: (() -> Placement)?

    private var panel: NSPanel?
    private var hideTimer: Timer?
    /// The Kind of the bubble currently on screen (nil when nothing is shown).
    private var currentKind: Kind?
    private let cornerRadius: CGFloat = 10

    // MARK: - Public

    /// Show the bubble with a symbol, a main line, and an optional subtext line. Auto-hides after
    /// `autoHideAfter` seconds. Calling again replaces the content + resets the timer.
    /// `tintColor` colors the SF Symbol — defaults to `.systemOrange` (warning HUDs, unchanged). Round 3
    /// passes a neutral color (`.secondaryLabelColor`) for the informational Electron-downgrade notice.
    /// `kind` tags the bubble's owner-class so a later `hide(unless:)` can spare it (default `.transient`).
    func show(
        symbolName: String,
        text: String,
        subtext: String?,
        autoHideAfter: TimeInterval = 6,
        tintColor: NSColor? = nil,
        kind: Kind = .transient
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.currentKind = kind
            self?.present(
                symbolName: symbolName,
                text: text,
                subtext: subtext,
                autoHideAfter: autoHideAfter,
                tintColor: tintColor ?? .systemOrange
            )
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.currentKind = nil
            self?.tearDown()
        }
    }

    /// Hide only when the currently visible bubble belongs to `kind`.
    func hide(kind: Kind) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentKind == kind else { return }
            self.currentKind = nil
            self.tearDown()
        }
    }

    /// Hide the current bubble UNLESS it is of `kind`. Used by hybrid provisional updates to clear a
    /// transient wrong-mic bubble without erasing a still-relevant T4 stall warning.
    func hide(unless kind: Kind) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.currentKind == kind { return }
            self.currentKind = nil
            self.tearDown()
        }
    }

    // MARK: - Private

    private func present(symbolName: String, text: String, subtext: String?, autoHideAfter: TimeInterval, tintColor: NSColor) {
        let content = makeContentView(symbolName: symbolName, text: text, subtext: subtext, tintColor: tintColor)
        let size = content.fittingSize
        // Clamp first, then position and size with the same width (UI 审查 G17 / 程序 G-6).
        let width = Self.bubbleWidth(fitting: size.width)
        let height = max(size.height, 44)

        let anchor = resolveAnchor(placementProvider?() ?? .caret)
        let origin = bubbleOrigin(width: width, height: height, anchor: anchor)
        let frame = NSRect(x: origin.x, y: origin.y, width: width, height: height)

        let p = panel ?? makePanel(frame: frame)
        applyLevel(to: p, anchor: anchor)
        p.setFrame(frame, display: false)
        p.contentView = content
        panel = p
        p.alphaValue = 0
        p.orderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 1.0
        }

        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: autoHideAfter, repeats: false) { [weak self] _ in
            self?.tearDown()
        }
    }

    static let minBubbleWidth: CGFloat = 160
    static let maxBubbleWidth: CGFloat = 420

    /// Pure: the bubble's width for a content fitting width (160…420 pt).
    static func bubbleWidth(fitting: CGFloat) -> CGFloat {
        min(max(fitting, minBubbleWidth), maxBubbleWidth).rounded(.up)
    }

    private func makePanel(frame: NSRect) -> NSPanel {
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        return p
    }

    private func makeContentView(symbolName: String, text: String, subtext: String?, tintColor: NSColor) -> NSView {
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        // B1 (R5): generic fallback — if the requested SF symbol is missing on this OS build
        // (e.g. `wand.and.rays.inverse` on older systems), fall back to `text.insert` so the HUD
        // still shows an icon instead of an empty gap. Applies to every HUD, not just the degrade one.
        let symbolImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: text)
            ?? NSImage(systemSymbolName: "text.insert", accessibilityDescription: text)
        icon.image = symbolImage?.withSymbolConfiguration(symbolConfig)
        icon.contentTintColor = tintColor

        let titleLabel = NSTextField(labelWithString: text)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.addArrangedSubview(titleLabel)

        if let subtext, !subtext.isEmpty {
            // Wraps to at most 2 lines within the 420 pt bubble (design_ui §5.2); a subtext that fits on
            // one line keeps the single-line label so the bubble stays as narrow as its content.
            let maxTextWidth = Self.maxBubbleWidth - 54   // 420 − insets (12 + 14) − icon (~20) − spacing 8
            var subLabel = NSTextField(labelWithString: subtext)
            subLabel.font = .systemFont(ofSize: 11)
            if subLabel.fittingSize.width > maxTextWidth {
                subLabel = NSTextField(wrappingLabelWithString: subtext)
                subLabel.font = .systemFont(ofSize: 11)
                subLabel.maximumNumberOfLines = 2
                subLabel.lineBreakMode = .byTruncatingTail
                subLabel.cell?.truncatesLastVisibleLine = true
                subLabel.preferredMaxLayoutWidth = maxTextWidth
                subLabel.translatesAutoresizingMaskIntoConstraints = false
                subLabel.widthAnchor.constraint(equalToConstant: maxTextWidth).isActive = true
            }
            subLabel.textColor = .secondaryLabelColor
            stack.addArrangedSubview(subLabel)
        }

        let row = NSStackView(views: [icon, stack])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 14)

        effect.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            row.topAnchor.constraint(equalTo: effect.topAnchor),
            row.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])
        effect.frame = NSRect(origin: .zero, size: row.fittingSize)
        return effect
    }

    private func tearDown() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.panel?.orderOut(nil)
            self?.panel = nil
        })
    }

    // MARK: - Positioning

    /// Where the bubble attaches, after looking at the dot (UI §5).
    enum Anchor: Equatable {
        /// Below the dot that sits next to the caret: the dot frame and the caret / line rect it marks
        /// (screen coordinates); the bubble clears both.
        case belowDot(dot: NSRect, anchor: NSRect)
        /// Centred above a rect: the capsule, the parked dot's disc, or the spot the capsule would use.
        case above(NSRect)
    }

    /// `.aboveCapsule` is unchanged. `.caret`: the visible dot; a parked dot → above its disc; no dot
    /// → above the spot where the capsule would sit. Never the mouse position.
    private func resolveAnchor(_ placement: Placement) -> Anchor {
        if case .aboveCapsule(let capsule) = placement {
            return .above(capsule)
        }
        switch RecordingIndicatorWindow.shared.visibleDot {
        case .caret(let dot, let anchor):
            return .belowDot(dot: dot, anchor: anchor)
        case .parked(let disc):
            return .above(disc)
        case nil:
            return .above(MainActor.assumeIsolated { DictationCapsuleController.virtualCapsuleFrame() })
        }
    }

    /// Next to the caret the bubble keeps the original `.floating` level; anchored above a bottom
    /// rect it must survive full-screen apps → `.statusBar` + `.stationary`.
    private func applyLevel(to panel: NSPanel, anchor: Anchor) {
        switch anchor {
        case .belowDot:
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        case .above:
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        }
    }

    /// Pure: bubble origin centred 8 pt above the capsule, clamped into the screen's visible frame.
    static func originAboveCapsule(capsule: NSRect, width: CGFloat, height: CGFloat, visibleFrame: NSRect?) -> NSPoint {
        var x = capsule.midX - width / 2
        let y = capsule.maxY + 8
        if let visibleFrame, visibleFrame.width > 0 {
            x = min(max(x, visibleFrame.minX + 8), visibleFrame.maxX - width - 8)
        }
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    /// Pure: bubble top 10 pt below the dot and the caret line it marks (`anchor`; a tall caret in
    /// large text reaches below the 14 pt dot), left edge 4 pt left of the dot, x clamped into the
    /// visible frame ± 8 pt; flipped above both when it would leave the bottom of the screen.
    static func originBelowDot(dot: NSRect, anchor: NSRect? = nil, width: CGFloat, height: CGFloat,
                               visibleFrame: NSRect?) -> NSPoint {
        let anchor = anchor ?? dot
        var x = dot.minX - 4
        var y = min(dot.minY, anchor.minY) - 10 - height
        if let visibleFrame, visibleFrame.width > 0 {
            x = min(max(x, visibleFrame.minX + 8), visibleFrame.maxX - width - 8)
            if y < visibleFrame.minY {
                y = max(dot.maxY, anchor.maxY) + 10
            }
        }
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    private func bubbleOrigin(width: CGFloat, height: CGFloat, anchor: Anchor) -> NSPoint {
        switch anchor {
        case .above(let rect):
            let screen = NSScreen.screens.first { $0.frame.intersects(rect) } ?? NSScreen.main
            return Self.originAboveCapsule(capsule: rect, width: width, height: height, visibleFrame: screen?.visibleFrame)
        case .belowDot(let dot, let anchor):
            let centre = NSPoint(x: dot.midX, y: dot.midY)
            let screen = NSScreen.screens.first { $0.frame.contains(centre) } ?? NSScreen.main
            return Self.originBelowDot(dot: dot, anchor: anchor, width: width, height: height,
                                       visibleFrame: screen?.visibleFrame)
        }
    }
}
