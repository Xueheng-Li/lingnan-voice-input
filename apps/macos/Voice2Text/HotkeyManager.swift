import Cocoa
import Carbon.HIToolbox
import os.log

private let logger = Logger(subsystem: "com.example.lingnanvoice.macos", category: "HotkeyManager")

enum StartListeningMode: Equatable {
    case raw
    case aiPolished
    /// 跟随菜单「默认使用 AI 润色」（单手势 preset，如按住右 ⌥ 说话）。
    case followPreference
}

/// 取消本次听写的来源。`.chord` = 按住说话时在阈值内混入其他键（用户在打组合键），静默作废；
/// `.escape` = Esc 取消（第二段接入）。
enum CancelReason: Equatable {
    case escape
    case chord
}

enum HotkeyAction: Equatable {
    case toggleListening
    case stopListening
    case startListening(StartListeningMode)
    case cancelListening(CancelReason)
    case startLongOptionPress(UUID)
    case endLongOptionPress(UUID)
}

enum HotkeyPreset: String, CaseIterable {
    case leftOptionLongPress
    case optionLongPress
    /// Q1：按住右 ⌥ 说话，短按切换。与双击 / 三击 ⌥ 互斥（configuration 单值）。
    case rightOptionHold
    case optionDoubleTap
    case commandDoubleTap
    case controlDoubleTap
    case shiftDoubleTap
    case optionCommandTap

    static let defaultPreset: HotkeyPreset = .leftOptionLongPress

    var menuTitle: String {
        menuTitle(isLLMConfigured: true)
    }

    func menuTitle(isLLMConfigured: Bool) -> String {
        switch self {
        case .optionDoubleTap:
            return isLLMConfigured
                ? "双击 ⌥ 原文，三击 ⌥ AI 润色"
                : "双击 ⌥ 原文转写"
        case .leftOptionLongPress, .optionLongPress:
            return "\(hintTitle)（松开结束）"
        case .rightOptionHold:
            return "按住右 ⌥ 说话（短按切换）"
        case .commandDoubleTap:
            return "双击 ⌘"
        case .controlDoubleTap:
            return "双击 ⌃"
        case .shiftDoubleTap:
            return "双击 ⇧"
        case .optionCommandTap:
            return "按下 ⌥⌘"
        }
    }

    var hintTitle: String {
        switch self {
        case .optionDoubleTap:
            return "双击 / 三击 ⌥"
        case .leftOptionLongPress:
            return "长按左 ⌥ 说话"
        case .optionLongPress:
            return "长按 ⌥ 说话"
        case .rightOptionHold:
            return "右 ⌥"
        case .commandDoubleTap:
            return "双击 ⌘"
        case .controlDoubleTap:
            return "双击 ⌃"
        case .shiftDoubleTap:
            return "双击 ⇧"
        case .optionCommandTap:
            return "按下 ⌥⌘"
        }
    }

    var currentMenuTitle: String {
        currentMenuTitle(isLLMConfigured: true)
    }

    func currentMenuTitle(isLLMConfigured: Bool) -> String {
        if self == .optionDoubleTap {
            return isLLMConfigured ? "当前：双击 / 三击 ⌥" : "当前：双击 ⌥"
        }
        if isLongOptionPress { return "当前：\(hintTitle)" }
        if self == .rightOptionHold {
            return "当前：按住右 ⌥ 说话"
        }
        return "当前：\(menuTitle(isLLMConfigured: isLLMConfigured))"
    }

    var keyCodes: Set<Int64> {
        switch self {
        case .leftOptionLongPress:
            return [Int64(kVK_Option)]
        case .optionDoubleTap, .optionLongPress:
            return Self.optionKeyCodes
        case .rightOptionHold:
            return [Int64(kVK_RightOption)]
        case .commandDoubleTap:
            return Self.commandKeyCodes
        case .controlDoubleTap:
            return Self.controlKeyCodes
        case .shiftDoubleTap:
            return Self.shiftKeyCodes
        case .optionCommandTap:
            return Self.optionKeyCodes.union(Self.commandKeyCodes)
        }
    }

    var requiredFlags: NSEvent.ModifierFlags {
        switch self {
        case .optionDoubleTap, .rightOptionHold, .leftOptionLongPress, .optionLongPress:
            return .option
        case .commandDoubleTap:
            return .command
        case .controlDoubleTap:
            return .control
        case .shiftDoubleTap:
            return .shift
        case .optionCommandTap:
            return [.option, .command]
        }
    }

    var isDoubleTap: Bool {
        self != .optionCommandTap && !isHoldToTalk && !isLongOptionPress
    }

    /// Q1：按住说话 preset，flagsChanged 走 `HoldToTalkRecognizer`，不进双击 / 组合键识别。
    var isHoldToTalk: Bool {
        self == .rightOptionHold
    }

    var isLongOptionPress: Bool {
        self == .leftOptionLongPress || self == .optionLongPress
    }

    var supportsSessionSpecificAIMode: Bool {
        self == .optionDoubleTap
    }

    /// `holdToTalkLocked`：仅按住说话 preset 使用，录音中区分「按住中」与「短按锁定中」。
    func menuHint(isRecording: Bool, isLLMConfigured: Bool, holdToTalkLocked: Bool = false) -> String {
        if supportsSessionSpecificAIMode {
            if isRecording {
                return "录音中：单击 ⌥ 结束"
            }
            return isLLMConfigured
                ? "热键：双击 ⌥ 原文转写，三击 ⌥ AI 润色"
                : "热键：双击 ⌥ 原文转写"
        }
        if self == .leftOptionLongPress {
            return isRecording ? "录音中：松开左 ⌥ 结束" : "热键：长按左 ⌥ 开始说话，松开结束"
        }
        if self == .optionLongPress {
            return isRecording ? "录音中：松开 ⌥ 结束" : "热键：长按左或右 ⌥ 开始说话，松开结束"
        }
        if isHoldToTalk {
            if isRecording {
                return holdToTalkLocked ? "录音中：再按一次右 ⌥ 结束" : "录音中：松开右 ⌥ 结束"
            }
            return "热键：按住右 ⌥ 说话，松开结束；短按右 ⌥ 持续录音"
        }
        return isRecording
            ? "热键：\(hintTitle) 结束听写"
            : "热键：\(hintTitle) 开始 / 结束听写"
    }

    fileprivate static let optionKeyCodes: Set<Int64> = [Int64(kVK_Option), Int64(kVK_RightOption)]
    fileprivate static let commandKeyCodes: Set<Int64> = [Int64(kVK_Command), Int64(kVK_RightCommand)]
    fileprivate static let controlKeyCodes: Set<Int64> = [Int64(kVK_Control), Int64(kVK_RightControl)]
    fileprivate static let shiftKeyCodes: Set<Int64> = [Int64(kVK_Shift), Int64(kVK_RightShift)]
}

final class HotkeyManager {
    static let shared = HotkeyManager()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var localMonitor: Any?
    private var localDeactivationObserver: NSObjectProtocol?

    private let doubleTapInterval: TimeInterval = 0.35
    private let updateSuppressionInterval: TimeInterval = 0.4
    private let supportedModifierFlags: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    private(set) var configuration: HotkeyPreset = .defaultPreset
    private var lastReleaseTimestamp: TimeInterval = 0
    private var trackedModifierIsDown = false
    private var hasTriggeredCurrentChord = false
    private var gestureContaminated = false
    private var suppressUntil: TimeInterval = 0
    private var tapCount = 0
    private var pendingMultiTapWorkItem: DispatchWorkItem?
    /// Q1 按住说话识别器（仅 `configuration.isHoldToTalk` 时喂事件）。
    private var holdToTalk = HoldToTalkRecognizer()

    /// A clean physical Option down owns one deadline and, after it fires, one recording.
    private struct LongOptionPress {
        let id = UUID()
        let keyCode: Int64
        let deviceMask: UInt64
        var started = false
    }
    private var longPress: LongOptionPress?
    private var longPressDeadline: DispatchWorkItem?
    private var longPressHeldMask: UInt64 = 0
    private var longPressOtherKeysDown: Set<Int64> = []

    var activeLongOptionPressID: UUID? {
        guard let press = longPress, press.started else { return nil }
        return press.id
    }

    func longOptionMask(for id: UUID?) -> UInt64 {
        guard let press = longPress, press.started, press.id == id else { return 0 }
        return press.deviceMask
    }

    var onAction: ((HotkeyAction) -> Void)?
    /// Q1: fired (main thread) when the short-press lock turns on / off, so the capsule's lock icon and
    /// the menu hint update without waiting for the next tick.
    var onHoldToTalkLockChanged: (() -> Void)?
    var isRecordingProvider: (() -> Bool)?

    // MARK: - Round 3: user-intervention signal (hybrid only)

    /// Main-thread callback fired when the tap sees a NON-self-injected user key / mouse-down while the
    /// hybrid provisional region is active. AppState installs it on hybrid startListening (and clears it
    /// on stop/cleanup/forceReset). nil → no intervention evaluation at all (zero cost for non-hybrid).
    var onUserIntervention: (() -> Void)?
    /// Gate: returns true only when a hybrid session has non-empty provisional text the user could
    /// pollute. AppState provides it; when it returns false, intervention is never reported.
    var isProvisionalActiveProvider: (() -> Bool)?

    var isMonitoring: Bool { eventTap != nil || localMonitor != nil }

    /// P2: the session-level Esc tap is armed. While true, Esc (keyCode 53) is invisible to this
    /// listen-only tap: it must not count as hybrid user intervention (that would promote the
    /// provisional text before the cancel could delete it), contaminate a gesture, or clear multi-tap
    /// counting. Explicit ignore, because the order of two head-insert taps is not reliable.
    var isEscapeInterceptActive = false

    /// Q1：短按锁定录音中（胶囊锁形图标、菜单提示行用）。非按住说话 preset 恒为 false。
    var isHoldToTalkLocked: Bool {
        configuration.isHoldToTalk && holdToTalk.isLocked
    }

    /// Q1 × Esc（第二段接入）：Esc 拦截器发出取消后告知识别器，随后的右 ⌥ 松开不再发 stop。
    func noteHoldToTalkEscapeCancelled() {
        dispatchPrecondition(condition: .onQueue(.main))
        if configuration.isLongOptionPress {
            clearLongOptionPress(endRecording: false)
            return
        }
        guard configuration.isHoldToTalk else { return }
        _ = holdToTalk.handle(
            .escapeCancelled,
            now: ProcessInfo.processInfo.systemUptime,
            sessionActive: isRecordingProvider?() == true
        )
    }

    /// tap is present AND enabled. The localMonitor-only fallback counts as "monitoring" but NOT as
    /// a healthy tap (it doesn't see events when another app is frontmost).
    var isTapHealthy: Bool {
        guard let eventTap else { return false }
        return CGEvent.tapIsEnabled(tap: eventTap)
    }

    /// Watchdog entry point (R2). Idempotent. Main-thread only (it may add a run-loop source).
    /// - tap healthy → no-op.
    /// - tap present but disabled → try the cheap `tapEnable(true)`; rebuild only if still unhealthy.
    /// - tap missing → `start()` (which internally `stop()`s first, so it never leaks).
    /// Returns whether the tap is healthy afterward.
    @discardableResult
    func ensureRunning() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))

        if let eventTap, CGEvent.tapIsEnabled(tap: eventTap) {
            return true   // already healthy
        }

        // A foreground-only monitor can still deliver the release. Retrying tap installation
        // via start() would first tear it down and interrupt the user's physical hold.
        if eventTap == nil, localMonitor != nil, longPress != nil { return false }

        if let eventTap {
            resetLongOptionInput()
            // Present but disabled — try the cheap re-enable before a full rebuild.
            CGEvent.tapEnable(tap: eventTap, enable: true)
            if CGEvent.tapIsEnabled(tap: eventTap) {
                logger.notice("CGEventTap re-enabled by watchdog")
                return true
            }
        }

        logger.notice("CGEventTap unhealthy — rebuilding via start()")
        start()
        return isTapHealthy
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        stop()

        // Round 3: left/right mouseDown added so a click that re-homes the caret inside the provisional
        // region counts as user intervention (§3.3 / interaction §2.2). Mouse move + scroll are NOT
        // subscribed (caret only moves on click/keypress; hovering must never trigger an abort).
        let eventMask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    manager.resetLongOptionInput()
                    if let tap = manager.eventTap {
                        logger.warning("CGEventTap was disabled by system, re-enabling...")
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                manager.handleCGEvent(event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        )

        if let eventTap {
            runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            CGEvent.tapEnable(tap: eventTap, enable: true)
            logger.notice("CGEventTap started successfully")
        } else {
            logger.error("Failed to create CGEventTap — grant Accessibility permission")
        }

        installLocalMonitor()
    }

    private func installLocalMonitor() {
        if eventTap == nil {
            localDeactivationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.resetLongOptionInput() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            self?.handleLocalEvent(event)
            return event
        }
    }

    func updateConfiguration(_ configuration: HotkeyPreset) {
        dispatchPrecondition(condition: .onQueue(.main))
        self.configuration = configuration
        resetRecognitionState(withSuppression: true)
        logger.notice("Hotkey updated to \(self.configuration.rawValue, privacy: .public)")
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))

        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            if let runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
            self.eventTap = nil
            self.runLoopSource = nil
            logger.notice("CGEventTap stopped")
        }

        if let localDeactivationObserver {
            NotificationCenter.default.removeObserver(localDeactivationObserver)
            self.localDeactivationObserver = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }

        // Round 3: drop the intervention side-channel so a torn-down tap leaves no dangling closures
        // (AppState also nils these on its own stop/cleanup paths — belt and braces).
        onUserIntervention = nil
        isProvisionalActiveProvider = nil

        resetRecognitionState(withSuppression: false)
    }

    private func handleCGEvent(_ event: CGEvent) {
        // Round 3 self/other-event区分 (§1.2): drop any event WE injected before it can be mistaken for
        // hotkey activity or user intervention. The source userData magic is the AUTHORITY here — it is
        // deterministic, has zero time dependency, and biases toward "judge ours" (the safe direction).
        // No suppression-window副闸: if a future target app is ever found to scrub source userData on
        // redispatch, reintroduce a time-window fallback (see git history for `beginInjectionSuppression`).
        if Self.isSelfInjectedEvent(eventUserData: event.getIntegerValueField(.eventSourceUserData)) {
            return
        }

        let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        switch event.type {
        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if configuration.isLongOptionPress {
                processLongOptionFlags(keyCode: keyCode, rawFlags: event.flags.rawValue)
                return
            }
            if configuration.isHoldToTalk {
                processHoldToTalkFlags(keyCode: keyCode, rawFlags: event.flags.rawValue)
                return
            }
            handleCompetingModifierActivity(keyCode: keyCode)
            guard shouldHandleKeyCode(keyCode) else { return }
            process(flags: flags)
        case .keyDown, .keyUp:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            handleNonModifierKeyActivity(
                keyCode: keyCode,
                flags: flags,
                reportIntervention: true,
                isKeyDown: event.type == .keyDown
            )
        case .otherMouseDown:
            cancelPendingLongOptionPress()
        case .leftMouseDown, .rightMouseDown:
            cancelPendingLongOptionPress()
            // Round 3 (H1): a click re-homes the caret → the provisional region can no longer be safely
            // backspaced. Report intervention (gated by provisional-active). Mouse events never feed the
            // hotkey gesture recognizer, so double-tap启停 is untouched.
            reportUserInterventionIfProvisionalActive()
        default:
            return
        }
    }

    /// Round 3 pure decision (§1.5): is this event one WE injected? The userData magic is the sole,
    /// authoritative gate — deterministic, zero time dependency, biases toward "judge ours" (safe).
    nonisolated static func isSelfInjectedEvent(eventUserData: Int64) -> Bool {
        eventUserData == InjectionTag.magic
    }

    /// Report user intervention only when a hybrid session has live provisional text (else no-op /
    /// zero-cost). Called from the tap callback on the main run loop → handlers run main-thread.
    private func reportUserInterventionIfProvisionalActive() {
        guard isProvisionalActiveProvider?() == true else { return }
        onUserIntervention?()
    }

    private func handleLocalEvent(_ event: NSEvent) {
        guard eventTap == nil else { return }
        if configuration.isLongOptionPress, let cgEvent = event.cgEvent,
           Self.isSelfInjectedEvent(eventUserData: cgEvent.getIntegerValueField(.eventSourceUserData)) { return }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            cancelPendingLongOptionPress()
        case .flagsChanged:
            let keyCode = Int64(event.keyCode)
            if configuration.isLongOptionPress {
                processLongOptionFlags(keyCode: keyCode, rawFlags: UInt64(event.modifierFlags.rawValue))
                return
            }
            if configuration.isHoldToTalk {
                processHoldToTalkFlags(keyCode: keyCode, rawFlags: UInt64(event.modifierFlags.rawValue))
                return
            }
            handleCompetingModifierActivity(keyCode: keyCode)
            guard shouldHandleKeyCode(keyCode) else { return }
            process(flags: event.modifierFlags)
        case .keyDown, .keyUp:
            // Round 3 (G2): the local-monitor fallback (tap missing) has NO source userData to self-filter
            // by, so it cannot distinguish OUR injected backspaces/typing from a real user keypress. To
            // avoid误判 our own injection as user intervention → spurious self-abort, intervention is NEVER
            // reported on this path; it is detected exclusively on the CGEventTap path, which self-filters
            // reliably. Hotkey-gesture recognition (below) is unaffected.
            handleNonModifierKeyActivity(
                keyCode: Int64(event.keyCode),
                flags: event.modifierFlags,
                reportIntervention: false,
                isKeyDown: event.type == .keyDown
            )
        default:
            return
        }
    }

    private func shouldHandleKeyCode(_ keyCode: Int64) -> Bool {
        configuration.keyCodes.contains(keyCode)
    }

    private func process(flags: NSEvent.ModifierFlags) {
        // Q1 mutual exclusion: under hold-to-talk, ⌥ taps never reach the double/triple-tap recognizer.
        guard !configuration.isHoldToTalk, !configuration.isLongOptionPress else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= suppressUntil else { return }

        if configuration.isDoubleTap {
            let isPressed = flags.contains(configuration.requiredFlags)
            if isPressed, containsUnexpectedModifiers(in: flags) {
                gestureContaminated = true
            }
            processDoubleTap(pressed: isPressed, now: now)
        } else {
            processChord(flags: flags)
        }
    }

    private func handleNonModifierKeyActivity(
        keyCode: Int64,
        flags: NSEvent.ModifierFlags,
        reportIntervention: Bool,
        isKeyDown: Bool = true
    ) {
        guard !isModifierKeyCode(keyCode) else { return }
        if isEscapeInterceptActive && keyCode == Int64(kVK_Escape) { return }

        // Round 3 (H1): a non-modifier user keypress while hybrid provisional is live = intervention.
        // Only the CGEventTap path (reportIntervention=true) reports this — events reaching it already
        // passed the self-filter at `handleCGEvent`'s entry, so this is a confirmed USER key (the hotkey
        // suppression window below doesn't apply to intervention — a key pressed right after we fired an
        // action still pollutes the cursor). The local-monitor fallback (reportIntervention=false) cannot
        // self-filter and so never reports (G2). Reported as a side-channel, it does not alter the
        // existing hotkey-gesture contamination logic.
        if reportIntervention {
            reportUserInterventionIfProvisionalActive()
        }

        // Q1: the hold-to-talk recognizer has its own cooldown and must see keys even right after a
        // start (the 0.4 s suppression window would otherwise hide a chord typed during the hold).
        if configuration.isLongOptionPress {
            if isKeyDown {
                longPressOtherKeysDown.insert(keyCode)
                cancelPendingLongOptionPress()
            } else {
                longPressOtherKeysDown.remove(keyCode)
            }
            return
        }
        if configuration.isHoldToTalk {
            if isKeyDown {
                feedHoldToTalk(.nonModifierKey)
            }
            return
        }

        guard ProcessInfo.processInfo.systemUptime >= suppressUntil else { return }

        if configuration.isDoubleTap {
            if trackedModifierIsDown || flags.contains(configuration.requiredFlags) {
                gestureContaminated = true
                return
            }
            if pendingMultiTapWorkItem != nil || tapCount > 0 {
                resetPendingMultiTapState()
            }
        } else if hasTriggeredCurrentChord || flags.intersection(configuration.requiredFlags).isEmpty == false {
            gestureContaminated = true
        }
    }

    private func handleCompetingModifierActivity(keyCode: Int64) {
        guard configuration.supportsSessionSpecificAIMode else { return }
        guard pendingMultiTapWorkItem != nil || tapCount > 0 else { return }
        guard isModifierKeyCode(keyCode) else { return }
        guard !HotkeyPreset.optionKeyCodes.contains(keyCode) else { return }
        resetPendingMultiTapState()
        gestureContaminated = false
    }

    private func processDoubleTap(pressed: Bool, now: TimeInterval) {
        if pressed && !trackedModifierIsDown {
            trackedModifierIsDown = true
            gestureContaminated = false
            return
        }

        if !pressed && trackedModifierIsDown {
            trackedModifierIsDown = false
            defer { gestureContaminated = false }

            guard !gestureContaminated else {
                if configuration.supportsSessionSpecificAIMode {
                    resetPendingMultiTapState()
                } else {
                    lastReleaseTimestamp = 0
                }
                return
            }

            if configuration.supportsSessionSpecificAIMode {
                processOptionTapRelease(now: now)
                return
            }

            let elapsed = now - lastReleaseTimestamp
            if elapsed < doubleTapInterval && lastReleaseTimestamp > 0 {
                fireAction(.toggleListening)
            } else {
                lastReleaseTimestamp = now
            }
        }
    }

    private func processOptionTapRelease(now: TimeInterval) {
        if isRecordingProvider?() == true {
            fireAction(.stopListening)
            return
        }

        let elapsed = now - lastReleaseTimestamp
        if tapCount == 0 || lastReleaseTimestamp == 0 || elapsed >= doubleTapInterval {
            tapCount = 1
            lastReleaseTimestamp = now
            schedulePendingOptionEvaluation()
            return
        }

        tapCount += 1
        lastReleaseTimestamp = now

        if tapCount >= 3 {
            fireAction(.startListening(.aiPolished))
        } else {
            schedulePendingOptionEvaluation()
        }
    }

    private func schedulePendingOptionEvaluation() {
        pendingMultiTapWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.configuration.supportsSessionSpecificAIMode else {
                self.resetPendingMultiTapState()
                return
            }
            if self.tapCount == 2 {
                self.fireAction(.startListening(.raw))
            } else {
                self.resetPendingMultiTapState()
            }
        }
        pendingMultiTapWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapInterval, execute: workItem)
    }

    private func processChord(flags: NSEvent.ModifierFlags) {
        let requiredFlags = configuration.requiredFlags
        let relevantFlags = flags.intersection(requiredFlags)
        let chordSatisfied = relevantFlags == requiredFlags
        let unexpectedModifiersActive = containsUnexpectedModifiers(in: flags)

        if chordSatisfied {
            if unexpectedModifiersActive {
                gestureContaminated = true
            } else if !hasTriggeredCurrentChord {
                hasTriggeredCurrentChord = true
                gestureContaminated = false
            }
            return
        }

        guard hasTriggeredCurrentChord else {
            if relevantFlags.isEmpty {
                gestureContaminated = false
            }
            return
        }

        if relevantFlags.isEmpty {
            hasTriggeredCurrentChord = false
            if gestureContaminated {
                gestureContaminated = false
                return
            }
            fireAction(.toggleListening)
            return
        }

        if unexpectedModifiersActive {
            gestureContaminated = true
        }
    }

    /// Q1: flagsChanged under the hold-to-talk preset. Uses device-dependent bits so a held LEFT ⌥
    /// never reads as the right one (and vice versa). Shared by the tap and the local-monitor fallback.
    private func processHoldToTalkFlags(keyCode: Int64, rawFlags: UInt64) {
        guard let input = HoldToTalkRecognizer.input(forFlagsChangedKeyCode: keyCode, rawFlags: rawFlags) else {
            return
        }
        feedHoldToTalk(input)
    }

    /// Feed one input into the recognizer and fire its action WITHOUT the 0.4 s suppression that
    /// `fireAction` arms — that window would swallow the release of a short press (design §5.1).
    private func feedHoldToTalk(_ input: HoldToTalkRecognizer.Input, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard configuration.isHoldToTalk else { return }
        let wasLocked = holdToTalk.isLocked
        let action = holdToTalk.handle(input, now: now, sessionActive: isRecordingProvider?() == true)
        if holdToTalk.isLocked != wasLocked {
            onHoldToTalkLockChanged?()
        }
        guard let action else { return }
        logger.notice("Hold-to-talk action: \(String(describing: action), privacy: .public)")
        onAction?(action)
    }

    private func processLongOptionFlags(keyCode: Int64, rawFlags: UInt64, mouseButtonsDown: Int = NSEvent.pressedMouseButtons) {
        let left = HoldToTalkRecognizer.deviceLeftOption
        let right = HoldToTalkRecognizer.deviceRightOption
        let held = rawFlags & (left | right)
        let previous = longPressHeldMask
        longPressHeldMask = held
        let modifiers = NSEvent.ModifierFlags(rawValue: UInt(rawFlags))
        let chord = !modifiers.intersection([.command, .control, .shift, .function]).isEmpty

        if let press = longPress {
            if held & press.deviceMask == 0 {
                clearLongOptionPress(endRecording: true)
            } else if held != press.deviceMask || chord || !HotkeyPreset.optionKeyCodes.contains(keyCode) {
                cancelPendingLongOptionPress()
            }
            return
        }

        guard previous == 0, !chord, mouseButtonsDown == 0, longPressOtherKeysDown.isEmpty,
              isRecordingProvider?() != true,
              configuration.keyCodes.contains(keyCode) else { return }
        let side = keyCode == Int64(kVK_Option) ? left : right
        guard held == side else { return }
        let press = LongOptionPress(keyCode: keyCode, deviceMask: side)
        longPress = press
        let deadline = DispatchWorkItem { [weak self] in
            let stillHeld = CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(press.keyCode))
            self?.recognizeLongOptionPress(id: press.id, stillHeld: stillHeld)
        }
        longPressDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + HoldToTalkRecognizer.holdThreshold, execute: deadline)
    }

    private func recognizeLongOptionPress(id: UUID, stillHeld: Bool) {
        guard let press = longPress, press.id == id, !press.started else { return }
        longPressDeadline = nil
        guard stillHeld, isRecordingProvider?() != true else {
            longPress = nil
            return
        }
        longPress?.started = true
        onAction?(.startLongOptionPress(id))
    }

    private func cancelPendingLongOptionPress() {
        guard longPressDeadline != nil else { return }
        clearLongOptionPress(endRecording: false)
    }

    private func clearLongOptionPress(endRecording: Bool) {
        let startedID = activeLongOptionPressID
        longPressDeadline?.cancel()
        longPressDeadline = nil
        longPress = nil
        if endRecording, let startedID { onAction?(.endLongOptionPress(startedID)) }
    }

    private func resetLongOptionInput() {
        clearLongOptionPress(endRecording: true)
        longPressHeldMask = 0
        longPressOtherKeysDown.removeAll()
    }

    private func resetRecognitionState(withSuppression: Bool) {
        resetLongOptionInput()
        holdToTalk.reset()
        pendingMultiTapWorkItem?.cancel()
        pendingMultiTapWorkItem = nil
        lastReleaseTimestamp = 0
        trackedModifierIsDown = false
        hasTriggeredCurrentChord = false
        gestureContaminated = false
        tapCount = 0
        suppressUntil = withSuppression
            ? ProcessInfo.processInfo.systemUptime + updateSuppressionInterval
            : 0
    }

    private func resetPendingMultiTapState() {
        pendingMultiTapWorkItem?.cancel()
        pendingMultiTapWorkItem = nil
        tapCount = 0
        lastReleaseTimestamp = 0
    }

    private func fireAction(_ action: HotkeyAction) {
        resetRecognitionState(withSuppression: true)
        logger.notice("Hotkey action detected: \(String(describing: action), privacy: .public)")
        onAction?(action)
    }

    private func containsUnexpectedModifiers(in flags: NSEvent.ModifierFlags) -> Bool {
        let activeSupportedModifiers = flags.intersection(supportedModifierFlags)
        return !activeSupportedModifiers.subtracting(configuration.requiredFlags).isEmpty
    }

    private func isModifierKeyCode(_ keyCode: Int64) -> Bool {
        HotkeyPreset.optionKeyCodes.contains(keyCode) ||
            HotkeyPreset.commandKeyCodes.contains(keyCode) ||
            HotkeyPreset.controlKeyCodes.contains(keyCode) ||
            HotkeyPreset.shiftKeyCodes.contains(keyCode)
    }
}

#if DEBUG
extension HotkeyManager {
    func debugConfigureForTesting(
        preset: HotkeyPreset,
        isRecordingProvider: (() -> Bool)? = nil,
        onAction: ((HotkeyAction) -> Void)? = nil
    ) {
        configuration = preset
        self.isRecordingProvider = isRecordingProvider
        self.onAction = onAction
        resetRecognitionState(withSuppression: false)
    }

    /// Q1: feed a flagsChanged event (device-dependent raw flags) with an injected timestamp.
    func debugSimulateHoldToTalkFlags(keyCode: Int64, rawFlags: UInt64, now: TimeInterval, mouseButtonsDown: Int = 0) {
        if configuration.isLongOptionPress {
            processLongOptionFlags(keyCode: keyCode, rawFlags: rawFlags, mouseButtonsDown: mouseButtonsDown)
            return
        }
        guard configuration.isHoldToTalk else {
            // Mirror handleCGEvent: other presets route flagsChanged through the double-tap path.
            handleCompetingModifierActivity(keyCode: keyCode)
            guard shouldHandleKeyCode(keyCode) else { return }
            process(flags: NSEvent.ModifierFlags(rawValue: UInt(rawFlags)))
            return
        }
        guard let input = HoldToTalkRecognizer.input(forFlagsChangedKeyCode: keyCode, rawFlags: rawFlags) else {
            return
        }
        feedHoldToTalk(input, now: now)
    }

    func debugSimulatePrimaryModifierTap() {
        process(flags: configuration.requiredFlags)
        process(flags: [])
    }

    func debugSimulateCompetingModifier(keyCode: Int64) {
        handleCompetingModifierActivity(keyCode: keyCode)
    }

    func debugSimulateNonModifierKey(keyCode: Int64 = Int64(kVK_ANSI_A)) {
        handleNonModifierKeyActivity(keyCode: keyCode, flags: [], reportIntervention: true)
    }

    func debugStartLocalMonitoring() {
        installLocalMonitor()
    }

    var debugPendingLongOptionID: UUID? { longPress?.id }

    func debugFireLongOptionDeadline(_ id: UUID, stillHeld: Bool = true) {
        recognizeLongOptionPress(id: id, stillHeld: stillHeld)
    }

    func debugFirePendingMultiTapWindow() {
        guard let pendingMultiTapWorkItem else { return }
        self.pendingMultiTapWorkItem = nil
        pendingMultiTapWorkItem.perform()
    }
}
#endif
