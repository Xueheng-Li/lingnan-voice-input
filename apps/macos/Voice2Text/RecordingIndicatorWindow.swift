import Cocoa

/// A floating panel that shows a small pulsing dot next to the text caret to indicate active voice
/// recording. Color = state (red / orange / gray / blue / flash colors); position and size = how well
/// the caret is known.
///
/// Positioning is asynchronous: `CaretLocator` runs the AX ladder on its own queue, and
/// `CaretPlacementMachine` adds hysteresis. When the caret cannot be found the dot fades out (the
/// capsule carries state) or, when this session has no capsule, parks at the bottom of the screen.
/// It never follows the mouse.
final class RecordingIndicatorWindow {
    private enum DisplayMode {
        case recording
        case recovering
        case processing
    }

    /// What the panel shows right now (main thread; nil when hidden or fading out).
    enum VisibleDot: Equatable {
        /// Dot next to the caret: the dot's frame and the rect it marks (the caret or line rect; the
        /// dot itself for a field badge), both in screen coordinates. The HUD keeps clear of both.
        case caret(dot: NSRect, anchor: NSRect)
        /// Parked at the bottom of the screen: the backing disc's frame.
        case parked(NSRect)

        var frame: NSRect {
            switch self {
            case .caret(let f, _), .parked(let f): return f
            }
        }
    }

    private enum ShownMode: Equatable {
        case caret
        case parked
    }

    private var panel: NSPanel?
    private var dotLayer: CALayer?
    private var discView: NSVisualEffectView?
    private var pulseTimer: Timer?
    private var positionTimer: Timer?
    private var flashTimer: Timer?
    private var provisionalTimer: Timer?
    private var dotAlpha: CGFloat = 1.0
    private var dotFadingOut = true
    private var displayMode: DisplayMode?
    /// R2 hybrid: when true, the dot shows the continuous blue "provisional" phase (driven by
    /// `provisionalTimer`, decoupled from Layer A diff events so it never flashes per re-transcribe).
    private var isProvisionalPhase = false
    private var provisionalAlpha: CGFloat = 1.0
    private var provisionalFadingOut = true

    // Caret tracking.
    private var machine = CaretPlacementMachine()
    private var parksWhenCaretLost = false
    private var isTracking = false
    /// Bumped on every tracking stop; late locator results with an older generation are dropped.
    private var fixGeneration: UInt64 = 0
    /// The first locator result of a session decides whether the dot appears at all.
    private var hasFirstReport = false
    private var shownMode: ShownMode?
    private var targetCentre: CGPoint?
    /// The caret / line rect the dot marks (nil for a field badge or parked).
    private var targetAnchor: CGRect?
    private var targetDiameter: CGFloat = CaretDotLayout.caretDotDiameter
    /// Bumped on every show / hide transition so a stale fade completion does nothing.
    private var visibilitySerial: UInt64 = 0
    private var nudgeShort: DispatchWorkItem?
    private var nudgeLong: DispatchWorkItem?
    private var selectionThrottle: DispatchWorkItem?
    private var warmupItems: [DispatchWorkItem] = []
    /// A caret ↔ parked fade is running; same-mode moves wait for it.
    private var jumpInFlight = false
    /// The panel only exists to show a standalone flash (torn down when the flash ends).
    private var isStandaloneFlashPanel = false

    private let dotSize = CaretDotLayout.caretDotDiameter
    private let panelSize = CaretDotLayout.panelSize

    /// Follow-up locates after an app activation: Electron needs 60 ms–2 s, Chrome about 2 s.
    private static let activationSchedule: [TimeInterval] = [0.06, 0.15, 0.25, 0.7, 1.5, 2.5]

    static let shared = RecordingIndicatorWindow()
    /// Internal for tests (a private instance); the app uses `shared`.
    init() {}

    // MARK: - Public

    func showRecording() {
        DispatchQueue.main.async { [weak self] in
            self?.createAndShow(mode: .recording)
        }
    }

    func showProcessing() {
        DispatchQueue.main.async { [weak self] in
            self?.createAndShow(mode: .processing)
        }
    }

    func showRecovering() {
        DispatchQueue.main.async { [weak self] in
            self?.createAndShow(mode: .recovering)
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.tearDown()
        }
    }

    /// After a segment paste / auto-send / hybrid edit. Cmd+V lands asynchronously, so locate at
    /// +120 ms and +400 ms instead of now. Throttled: one +120 ms locate per window, the +400 ms
    /// trailing locate always fires.
    func reposition() {
        DispatchQueue.main.async { [weak self] in
            self?.scheduleNudges()
        }
    }

    /// When true (no capsule this session: 「仅光标圆点」 or a meeting hid it), a lost caret parks the
    /// dot at the bottom of the screen instead of hiding it.
    func setParksWhenCaretLost(_ parks: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.parksWhenCaretLost != parks else { return }
            self.parksWhenCaretLost = parks
            self.machine.allowsHiddenDot = !parks
            if self.isTracking, self.hasFirstReport, self.panel != nil {
                self.render(self.machine.placement)
            }
        }
    }

    /// Main thread. The dot or parked disc frame while visible; nil when hidden. The HUD anchors to it.
    var visibleDot: VisibleDot? {
        guard panel != nil, let shownMode, let targetCentre else { return nil }
        switch shownMode {
        case .caret:
            let d = targetDiameter
            let dot = NSRect(x: targetCentre.x - d / 2, y: targetCentre.y - d / 2, width: d, height: d)
            return .caret(dot: dot, anchor: targetAnchor ?? dot)
        case .parked:
            let d = CaretDotLayout.discDiameter
            return .parked(NSRect(x: targetCentre.x - d / 2, y: targetCentre.y - d / 2, width: d, height: d))
        }
    }

    /// R4: brief green "success" pulse (red→green, scale 1.0→1.35→1.0 over ~350ms) on the existing
    /// dot. If still recording afterward, the red pulse resumes; if hidden, it does the pulse then
    /// fades out. No-op when no panel is visible.
    func flashSuccess() {
        DispatchQueue.main.async { [weak self] in
            self?.flash(color: NSColor.systemGreen)
        }
    }

    /// R4: brief warning pulse (yellow for "weak/empty", orange-red for "failed") reusing the same
    /// scale animation. Color is supplied by the caller.
    func flashWarning(color: NSColor) {
        DispatchQueue.main.async { [weak self] in
            self?.flash(color: color)
        }
    }

    /// R2 hybrid: enter the continuous blue "provisional" phase. Called once on the first Layer A
    /// output of an utterance; subsequent Layer A diffs must NOT call this (the phase is decoupled
    /// from diff events so the dot doesn't flash per re-transcribe). No-op if already in the phase.
    func enterProvisionalPhase() {
        DispatchQueue.main.async { [weak self] in
            self?.applyProvisionalPhase(true)
        }
    }

    /// R2 hybrid: leave the provisional phase, returning to the red-breathing recording standby (or
    /// nothing if no panel is visible). Called on commit / commit-failure / stop / mode switch — the
    /// indicator must NEVER stay blue once the utterance is no longer provisioning.
    func exitProvisionalPhase() {
        DispatchQueue.main.async { [weak self] in
            self?.applyProvisionalPhase(false)
        }
    }

    // MARK: - Private

    private func createAndShow(mode: DisplayMode) {
        if isStandaloneFlashPanel {
            // A session starts while a standalone flash is still on screen: drop the flash so its
            // timer cannot tear the new session down, and do not start at the flash's spot.
            isStandaloneFlashPanel = false
            flashTimer?.invalidate()
            flashTimer = nil
            panel?.alphaValue = 0
            panel?.orderOut(nil)
            shownMode = nil
            targetCentre = nil
            targetAnchor = nil
        }
        if panel == nil {
            createPanel()
        }
        displayMode = mode
        apply(mode: mode)
        // The panel is ordered front only when the first locator result arrives (UI §3).
        startPositionTracking()
        requestPlacementUpdate()
    }

    private func createPanel() {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelSize, height: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.alphaValue = 0
        // Decorative mirror of state the capsule, menu and cue sounds already carry (UI §7).
        p.setAccessibilityElement(false)
        p.setAccessibilityHidden(true)

        let contentView = makeIndicatorView()
        p.contentView = contentView

        panel = p
    }

    private func tearDown() {
        pulseTimer?.invalidate()
        pulseTimer = nil
        flashTimer?.invalidate()
        flashTimer = nil
        provisionalTimer?.invalidate()
        provisionalTimer = nil
        stopPositionTracking()
        isStandaloneFlashPanel = false
        jumpInFlight = false
        if let p = panel {
            if shownMode != nil {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.2
                    p.animator().alphaValue = 0
                }, completionHandler: {
                    p.orderOut(nil)
                })
            } else {
                p.orderOut(nil)
            }
        }
        dotLayer = nil
        discView = nil
        panel = nil
        shownMode = nil
        targetCentre = nil
        targetAnchor = nil
        visibilitySerial &+= 1
        dotAlpha = 1.0
        dotFadingOut = true
        displayMode = nil
        isProvisionalPhase = false
        provisionalAlpha = 1.0
        provisionalFadingOut = true
    }

    private func makeIndicatorView() -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: panelSize, height: panelSize))
        container.wantsLayer = true

        // Backing disc for the parked dot (keeps it legible on any wallpaper; says "status, not caret").
        let discInset = (panelSize - CaretDotLayout.discDiameter) / 2
        let disc = NSVisualEffectView(frame: NSRect(
            x: discInset, y: discInset,
            width: CaretDotLayout.discDiameter, height: CaretDotLayout.discDiameter
        ))
        disc.material = .hudWindow
        disc.blendingMode = .behindWindow
        disc.state = .active
        disc.wantsLayer = true
        disc.layer?.cornerRadius = CaretDotLayout.discDiameter / 2
        disc.layer?.masksToBounds = true
        disc.isHidden = true
        container.addSubview(disc)
        discView = disc

        let dotHost = NSView(frame: container.bounds)
        dotHost.wantsLayer = true
        container.addSubview(dotHost)

        let inset = (panelSize - dotSize) / 2
        let dot = CALayer()
        dot.frame = CGRect(x: inset, y: inset, width: dotSize, height: dotSize)
        dot.backgroundColor = resolvedColor(.systemRed)
        dot.cornerRadius = dotSize / 2
        applyContrastRing(to: dot)
        dotHost.layer?.addSublayer(dot)
        dotLayer = dot
        targetDiameter = dotSize

        return container
    }

    /// Dynamic system colors resolve under the app's appearance so dark mode gets the dark variant.
    private func resolvedColor(_ color: NSColor) -> CGColor {
        var cg = color.cgColor
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            cg = color.cgColor
        }
        return cg
    }

    /// 1 pt white ring so the dot reads on dark editors and red text (1.5 pt, opaque with Increase Contrast).
    private func applyContrastRing(to dot: CALayer) {
        let increase = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        dot.borderWidth = increase ? 1.5 : 1
        dot.borderColor = NSColor.white.withAlphaComponent(increase ? 1.0 : 0.7).cgColor
    }

    // MARK: - Animation

    private func startPulse() {
        pulseTimer?.invalidate()
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, let dot = self.dotLayer else { return }

            if self.dotFadingOut {
                self.dotAlpha -= 0.03
                if self.dotAlpha <= 0.2 { self.dotFadingOut = false }
            } else {
                self.dotAlpha += 0.03
                if self.dotAlpha >= 1.0 { self.dotFadingOut = true }
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.opacity = Float(self.dotAlpha)
            CATransaction.commit()
        }
    }

    /// Run a one-shot color+scale flash on the dot, then restore the dot to its display-mode color.
    /// Mutually exclusive with prior flashes (latest wins). Safe to call with no visible panel.
    private func flash(color: NSColor) {
        // If the indicator was already torn down (e.g. a manually-stopped session's final segment
        // succeeds just after the dot was hidden), materialize a transient dot so the pulse is still
        // visible, then fade it out (R4 UI-G1). Only at a fresh fix for the same app, or parked when
        // the session had no capsule; otherwise skip — the capsule already shows the outcome. A flash
        // never starts a query or a wake-up. A second flash while a standalone one is still up stays
        // standalone, so its timer tears the transient panel down (otherwise the dot sticks).
        let isStandaloneFlash = (dotLayer == nil) || isStandaloneFlashPanel
        if isStandaloneFlash {
            guard presentStandaloneFlashDot() else { return }
        }
        guard let dot = dotLayer else { return }

        // Cancel any in-flight flash so the newest one wins (rapid consecutive segments).
        flashTimer?.invalidate()
        flashTimer = nil

        // Pause the breathing pulse during the flash so opacity doesn't fight the animation.
        pulseTimer?.invalidate()
        pulseTimer = nil
        // R2: also pause (and clear) the blue provisional phase — a commit/fail flash supersedes it.
        provisionalTimer?.invalidate()
        provisionalTimer = nil
        isProvisionalPhase = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.backgroundColor = resolvedColor(color)
        dot.opacity = 1.0
        CATransaction.commit()

        let scaleAnim = CAKeyframeAnimation(keyPath: "transform.scale")
        scaleAnim.values = [1.0, 1.35, 1.0]
        scaleAnim.keyTimes = [0.0, 0.5, 1.0]
        scaleAnim.duration = 0.35
        scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dot.add(scaleAnim, forKey: "successFlash")

        // After the flash, restore the dot to whatever mode is current (or leave it if torn down).
        flashTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.flashTimer = nil
            if self.isStandaloneFlashPanel {
                // Transient dot that only existed to show this pulse — fade it out now.
                self.tearDown()
                return
            }
            guard let dot = self.dotLayer, let mode = self.displayMode else { return }
            self.apply(mode: mode)
            _ = dot
        }
    }

    /// Standalone flash: place a transient dot at the last fix (< 1.5 s old, same frontmost pid) or,
    /// with no capsule, at the parked spot. Returns false when there is nowhere honest to show it.
    private func presentStandaloneFlashDot() -> Bool {
        // Already showing a transient flash dot: the next flash reuses it where it is.
        if isStandaloneFlashPanel, panel != nil, dotLayer != nil { return true }
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var placement: CaretDotPlacement?
        if let fix = CaretLocator.shared.cachedFix(maxAge: 1.5), fix.pid == frontPid {
            placement = .caret(fix)
        } else if parksWhenCaretLost {
            placement = .parked
        }
        guard let placement else { return false }
        if panel == nil { createPanel() }
        isStandaloneFlashPanel = true
        displayMode = nil   // one-shot flash: no breathing pulse to restore
        guard let panel, let geometry = geometry(for: placement) else {
            // Nowhere to show it: drop the panel so the next flash is standalone again.
            tearDown()
            return false
        }
        configure(parked: geometry.parked)
        setDotDiameter(geometry.diameter, animated: false)
        targetCentre = geometry.centre
        targetAnchor = geometry.anchor
        shownMode = geometry.parked ? .parked : .caret
        panel.setFrameOrigin(CaretDotLayout.panelOrigin(centre: geometry.centre))
        panel.alphaValue = 1
        panel.orderFront(nil)
        return true
    }

    // MARK: - Position Tracking

    private func startPositionTracking() {
        guard !isTracking else { return }
        isTracking = true
        hasFirstReport = false
        machine.reset()
        machine.allowsHiddenDot = !parksWhenCaretLost
        CaretLocator.shared.beginTracking { [weak self] cause in
            self?.handleCaretMaybeMoved(cause)
        }
        positionTimer?.invalidate()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.requestPlacementUpdate()
        }
    }

    private func stopPositionTracking() {
        positionTimer?.invalidate()
        positionTimer = nil
        fixGeneration &+= 1
        cancelScheduledLocates()
        machine.reset()
        hasFirstReport = false
        if isTracking {
            isTracking = false
            CaretLocator.shared.endTracking()
        }
    }

    private func cancelScheduledLocates() {
        nudgeShort?.cancel()
        nudgeShort = nil
        nudgeLong?.cancel()
        nudgeLong = nil
        selectionThrottle?.cancel()
        selectionThrottle = nil
        warmupItems.forEach { $0.cancel() }
        warmupItems = []
    }

    private func handleCaretMaybeMoved(_ cause: CaretMoveCause) {
        guard isTracking else { return }
        switch cause {
        case .focusChanged:
            requestPlacementUpdate()
        case .selectionChanged:
            // At most one locate per 120 ms; the trailing one always fires. Absorbs our own
            // hybrid keystroke storms.
            guard selectionThrottle == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                self?.selectionThrottle = nil
                self?.requestPlacementUpdate()
            }
            selectionThrottle = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
        case .activation:
            // Rule 4 (interaction §3): another app came forward, so the old caret no longer marks
            // where text goes. Lose it now instead of waiting for the new app's first ladder.
            if hasFirstReport, let current = machine.currentPid,
               let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != current {
                render(machine.apply(CaretReport(lookup: .none(.noFocus), pid: front),
                                     now: ProcessInfo.processInfo.systemUptime))
            }
            warmupItems.forEach { $0.cancel() }
            warmupItems = Self.activationSchedule.map { delay in
                let item = DispatchWorkItem { [weak self] in self?.requestPlacementUpdate() }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                return item
            }
            requestPlacementUpdate()
        }
    }

    private func scheduleNudges() {
        guard isTracking else { return }
        if nudgeShort == nil {
            let item = DispatchWorkItem { [weak self] in
                self?.nudgeShort = nil
                self?.requestPlacementUpdate()
            }
            nudgeShort = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
        }
        nudgeLong?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.nudgeLong = nil
            self?.requestPlacementUpdate()
        }
        nudgeLong = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    /// Ask the locator (single-flight, off main). The result is dropped if tracking stopped since.
    private func requestPlacementUpdate() {
        guard isTracking, panel != nil else { return }
        let generation = fixGeneration
        CaretLocator.shared.requestFix { [weak self] report in
            guard let self, self.fixGeneration == generation, self.isTracking, self.panel != nil else { return }
            // Taken for an app that is no longer frontmost (queued before a switch): drop it.
            if let reportPid = report.pid,
               let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, reportPid != front {
                return
            }
            self.hasFirstReport = true
            let placement = self.machine.apply(report, now: ProcessInfo.processInfo.systemUptime)
            self.render(placement)
        }
    }

    private struct DotGeometry {
        let centre: CGPoint
        let diameter: CGFloat
        let parked: Bool
        /// The caret / line rect the dot marks (HUD clearance); nil for a field badge or parked.
        var anchor: CGRect?
    }

    private func geometry(for placement: CaretDotPlacement) -> DotGeometry? {
        switch placement {
        case .hidden:
            return nil
        case .caret(let fix):
            let centre = CGPoint(x: fix.rect.midX, y: fix.rect.midY)
            let screen = NSScreen.screens.first { $0.frame.contains(centre) }
            return DotGeometry(
                centre: CaretDotLayout.centre(for: fix, screenFrame: screen?.frame, visibleFrame: screen?.visibleFrame),
                diameter: CaretDotLayout.diameter(for: fix.confidence),
                parked: false,
                anchor: fix.confidence == .field ? nil : fix.rect
            )
        case .parked:
            // Screen choice only follows the mouse (like the capsule); the position is fixed.
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
            guard let visible = screen?.visibleFrame else { return nil }
            let bottomOffset = MainActor.assumeIsolated { CapsuleStyle.bottomInset + CapsuleStyle.height / 2 }
            return DotGeometry(
                centre: CaretDotLayout.parkedCentre(visibleFrame: visible, bottomOffset: bottomOffset),
                diameter: dotSize,
                parked: true
            )
        }
    }

    private func render(_ placement: CaretDotPlacement) {
        guard let panel else { return }
        guard let geometry = geometry(for: placement) else {
            fadeOut()
            return
        }
        let mode: ShownMode = geometry.parked ? .parked : .caret
        targetCentre = geometry.centre
        targetAnchor = geometry.anchor
        let origin = CaretDotLayout.panelOrigin(centre: geometry.centre)

        switch shownMode {
        case nil:
            // Hidden (or fading out) → place first, then fade in. Never reappear at the old spot.
            jumpInFlight = false
            visibilitySerial &+= 1
            shownMode = mode
            configure(parked: geometry.parked)
            setDotDiameter(geometry.diameter, animated: false)
            // A fade-out may still be running (app switch): snap to 0 first, so the dot does not
            // jump to the new spot while part-visible. A zero-duration group cancels that animation.
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                panel.animator().alphaValue = 0
            }
            panel.setFrameOrigin(origin)
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                panel.animator().alphaValue = 1
            }
        case .some(let current) where current != mode:
            // Caret ↔ parked is a long jump: fade out, move and toggle the disc while invisible, fade in.
            visibilitySerial &+= 1
            let serial = visibilitySerial
            shownMode = mode
            targetDiameter = geometry.diameter
            jumpInFlight = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel] in
                guard let self, let panel, self.visibilitySerial == serial,
                      let shown = self.shownMode, let centre = self.targetCentre else { return }
                self.jumpInFlight = false
                self.configure(parked: shown == .parked)
                self.setDotDiameter(self.targetDiameter, animated: false)
                panel.setFrameOrigin(CaretDotLayout.panelOrigin(centre: centre))
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    panel.animator().alphaValue = 1
                }
            })
        default:
            // Same mode: instant move (a sliding dot looks broken), animated size change. During a
            // caret ↔ parked fade the completion places the dot at the latest target instead.
            if jumpInFlight {
                targetDiameter = geometry.diameter
                return
            }
            if panel.frame.origin != origin {
                panel.setFrameOrigin(origin)
            }
            setDotDiameter(geometry.diameter, animated: true)
        }
    }

    private func fadeOut() {
        guard let panel, shownMode != nil else { return }
        shownMode = nil
        jumpInFlight = false
        visibilitySerial &+= 1
        let serial = visibilitySerial
        // Panel alpha, not the dot's opacity: the pulse timers own the layer opacity.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            guard let self, let panel, self.visibilitySerial == serial, self.shownMode == nil else { return }
            panel.orderOut(nil)
        })
    }

    /// Parked: backing disc + capsule level (survives full-screen apps). At the caret: `.floating`.
    private func configure(parked: Bool) {
        guard let panel else { return }
        discView?.isHidden = !parked
        if parked {
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        } else {
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
    }

    /// 14 pt at the caret / line, 10 pt for a field badge. 0.12 s, instant under Reduce Motion.
    private func setDotDiameter(_ diameter: CGFloat, animated: Bool) {
        targetDiameter = diameter
        guard let dot = dotLayer, dot.bounds.width != diameter else { return }
        let inset = (panelSize - diameter) / 2
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        if animate {
            CATransaction.setAnimationDuration(0.12)
        } else {
            CATransaction.setDisableActions(true)
        }
        dot.frame = CGRect(x: inset, y: inset, width: diameter, height: diameter)
        dot.cornerRadius = diameter / 2
        CATransaction.commit()
    }

    private func apply(mode: DisplayMode) {
        guard let dot = dotLayer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyContrastRing(to: dot)
        switch mode {
        case .recording:
            dot.backgroundColor = resolvedColor(.systemRed)
            dot.opacity = 1.0
            dotAlpha = 1.0
            dotFadingOut = true
            startPulse()
        case .recovering:
            provisionalTimer?.invalidate()
            provisionalTimer = nil
            dot.backgroundColor = resolvedColor(.systemOrange)
            dot.opacity = 1.0
            dotAlpha = 1.0
            dotFadingOut = true
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                pulseTimer?.invalidate()
                pulseTimer = nil
            } else {
                startPulse()
            }
        case .processing:
            pulseTimer?.invalidate()
            pulseTimer = nil
            dot.backgroundColor = resolvedColor(.systemGray)
            dot.opacity = 0.9
            dotAlpha = 0.9
            dotFadingOut = false
        }
        CATransaction.commit()
    }

    /// R2 hybrid: switch the dot between the red-breathing recording state and the continuous blue
    /// provisional phase. The blue phase runs on its own `provisionalTimer` with a continuous phase
    /// (slightly faster + larger amplitude than the red breathing) — it is NEVER restarted by Layer A
    /// diffs, so the dot doesn't flash per re-transcribe. No-op if there's no visible dot.
    private func applyProvisionalPhase(_ enter: Bool) {
        guard enter != isProvisionalPhase else { return }
        isProvisionalPhase = enter
        guard let dot = dotLayer else { return }

        if enter {
            // Take over from the red breathing pulse; drive the blue phase continuously.
            pulseTimer?.invalidate()
            pulseTimer = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = resolvedColor(.systemBlue)
            provisionalAlpha = 1.0
            provisionalFadingOut = true
            dot.opacity = 1.0
            CATransaction.commit()
            startProvisionalPulse()
        } else {
            provisionalTimer?.invalidate()
            provisionalTimer = nil
            // Return to whatever display mode is current (recording → red breathing).
            if let mode = displayMode {
                apply(mode: mode)
            }
        }
    }

    private func startProvisionalPulse() {
        provisionalTimer?.invalidate()
        provisionalTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self, let dot = self.dotLayer, self.isProvisionalPhase else { return }
            if self.provisionalFadingOut {
                self.provisionalAlpha -= 0.045
                if self.provisionalAlpha <= 0.35 { self.provisionalFadingOut = false }
            } else {
                self.provisionalAlpha += 0.045
                if self.provisionalAlpha >= 1.0 { self.provisionalFadingOut = true }
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.opacity = Float(self.provisionalAlpha)
            CATransaction.commit()
        }
    }
}
