import AppKit
import QuartzCore

// MARK: - 「录音指示」设置

/// 菜单「录音指示」：底部胶囊 + 光标圆点（默认）/ 仅底部胶囊 / 仅光标圆点。
/// UserDefaults `dictationIndicatorStyle`，缺失或非法 → `.both`。会话开始时快照、录音中锁定（D3）。
enum DictationIndicatorStyle: String, CaseIterable, Equatable {
    case both
    case capsuleOnly
    case dotOnly

    static let defaultsKey = "dictationIndicatorStyle"
    static let defaultStyle: DictationIndicatorStyle = .both

    static func load(_ defaults: UserDefaults = .standard) -> DictationIndicatorStyle {
        guard let raw = defaults.string(forKey: defaultsKey),
              let style = DictationIndicatorStyle(rawValue: raw) else {
            return defaultStyle
        }
        return style
    }

    var showsCapsule: Bool { self != .dotOnly }
    var showsCaretDot: Bool { self != .capsuleOnly }

    /// 子菜单 radio 项标题。
    var menuTitle: String {
        switch self {
        case .both: return "底部胶囊 + 光标圆点（默认）"
        case .capsuleOnly: return "仅底部胶囊"
        case .dotOnly: return "仅光标圆点"
        }
    }

    /// 父项标题（不含锁定说明）。
    var parentTitle: String {
        switch self {
        case .both: return "录音指示：胶囊 + 圆点"
        case .capsuleOnly: return "录音指示：仅胶囊"
        case .dotOnly: return "录音指示：仅圆点"
        }
    }

    static let menuHint = "胶囊在屏幕底部显示电平、时长和结果；圆点标出文字会落在哪里。"
    static let caretLostHint = "定位不到光标时圆点不显示；「仅光标圆点」下改停在屏幕底部。"
}

// MARK: - 胶囊上的模式小标

enum CapsuleModeLabel: Equatable {
    case raw
    case ai
    case realtime
    case hybrid

    var title: String {
        switch self {
        case .raw: return "原文"
        case .ai: return "AI"
        case .realtime: return "实时"
        case .hybrid: return "混合"
        }
    }

    /// 会话快照 → 模式小标。三击 ⌥ 在实时 / 混合模式下会把本次降为标准模式，此时按标准模式的润色结果显示。
    static func resolve(
        sessionTranscriptionMode: TranscriptionMode,
        resolvedPolishMode: SessionAIPolishMode,
        globalAIPolishActive: Bool
    ) -> CapsuleModeLabel {
        switch sessionTranscriptionMode {
        case .hybrid: return .hybrid
        case .realtime: return .realtime
        case .standard:
            switch resolvedPolishMode {
            case .forceEnabled: return .ai
            case .forceDisabled: return .raw
            case .followGlobalPreference: return globalAIPolishActive ? .ai : .raw
            }
        }
    }
}

// MARK: - 色调（视图层解析为具体颜色）

enum CapsuleTone: Equatable {
    case neutral
    case success
    case warn
    case empty
    case error
}

// MARK: - 录音中右侧插槽的临时事件

enum CapsuleSlotNotice: Equatable {
    /// 一段落字成功（含 hybrid 定稿）。
    case transcribed(Int)
    /// 该段被拒绝插入、已转兜底卡片（第二段 P3 接入）。
    case withheld

    var text: String {
        switch self {
        case .transcribed(let n): return "已转写 \(n) 字"
        case .withheld: return "这段未插入，见右下角"
        }
    }

    var symbolName: String {
        switch self {
        case .transcribed: return "checkmark.circle.fill"
        case .withheld: return "doc.on.clipboard"
        }
    }

    var tone: CapsuleTone {
        switch self {
        case .transcribed: return .success
        case .withheld: return .warn
        }
    }

    var dwell: TimeInterval {
        switch self {
        case .transcribed: return 1.5
        case .withheld: return 2.0
        }
    }
}

// MARK: - 会话终态

enum DictationFailureKind: Equatable {
    /// 有段转写失败且本次一字未插入。
    case transcriptionFailed
}

/// 会话终态（在 stop / cancel 收尾、`resetCurrentSessionState()` 之前算好）。
/// 种类与选择顺序按 design_interaction §1.4，文案按 design_ui §2.2（D14）。
enum DictationSessionOutcome: Equatable {
    case done(insertedChars: Int, copied: Bool, sent: Bool)
    /// `copied`：会话末全文（含未插入的段）已写入剪贴板（UI 审查 G1）。
    case partial(insertedChars: Int, withheldSegments: Int, copied: Bool)
    case empty
    case failed(DictationFailureKind)
    /// 取消（D4：不写会话剪贴板）。`keptChars` = 取消前已上屏、保留在目标里的字数。
    case cancelled(keptChars: Int)

    /// 选择顺序：取消 → 部分段转卡片 → 有插入 → 有失败 → 空。
    static func select(
        cancelled: Bool,
        keptChars: Int,
        insertedChars: Int,
        copied: Bool,
        sent: Bool,
        withheldSegments: Int,
        terminalFailedSegments: Int
    ) -> DictationSessionOutcome {
        if cancelled { return .cancelled(keptChars: max(0, keptChars)) }
        if withheldSegments > 0 {
            return .partial(insertedChars: insertedChars, withheldSegments: withheldSegments, copied: copied)
        }
        if insertedChars > 0 { return .done(insertedChars: insertedChars, copied: copied, sent: sent) }
        if terminalFailedSegments > 0 { return .failed(.transcriptionFailed) }
        return .empty
    }

    var text: String {
        switch self {
        case .done(let n, let copied, let sent):
            let head = sent ? "已插入 \(n) 字并发送" : "已插入 \(n) 字"
            return copied ? head + " · 全文已复制" : head
        case .partial(let n, let k, let copied):
            let head = "已插入 \(n) 字 · \(k) 段见右下角"
            return copied ? head + " · 全文已复制" : head
        case .empty:
            return "没识别到内容"
        case .failed(.transcriptionFailed):
            return "转写失败，没有插入内容"
        case .cancelled(let kept):
            return kept > 0 ? "已取消 · 已输入的 \(kept) 字保留" : "已取消"
        }
    }

    var symbolName: String {
        switch self {
        case .done: return "checkmark.circle.fill"
        case .partial: return "doc.on.clipboard"
        case .empty: return "questionmark.circle"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "xmark.circle"
        }
    }

    var tone: CapsuleTone {
        switch self {
        case .done: return .success
        case .partial: return .warn
        case .empty: return .empty
        case .failed: return .error
        case .cancelled: return .neutral
        }
    }

    /// 停留时长，到期后胶囊收起。
    var dwell: TimeInterval {
        switch self {
        case .done: return 2.0
        case .partial: return 2.5
        case .empty: return 1.5
        case .failed: return 3.0
        case .cancelled: return 1.2
        }
    }
}

// MARK: - 状态推导（纯函数）

/// `AppState` 每次 `onStateChanged` / 计时 tick 时取的快照。全部是值，便于单测。
struct DictationCapsuleInputs: Equatable {
    var style: DictationIndicatorStyle = .both
    var meetingActive = false
    var isStarting = false
    /// 启动超过 0.25 s 仍未完成（复用 `startupFeedbackDeadline`）。
    var startupSlow = false
    var isCancellingStartup = false
    var isRecording = false
    var isRecoveringAudio = false
    var isStopInFlight = false
    var isProcessing = false
    var isPolishing = false
    /// 账本 inFlight + retrying > 0。
    var hasInFlightSegments = false
    var isHybrid = false
    var hybridProvisionalActive = false
    var isHoldToTalkLocked = false
    var modeLabel: CapsuleModeLabel = .raw
    var onFallbackEndpoint = false
    var recordingStartedAt: TimeInterval = 0
    var slot: CapsuleSlotNotice?
    var slotAt: TimeInterval = 0
    var outcome: DictationSessionOutcome?
    var outcomeAt: TimeInterval = 0
    var now: TimeInterval = 0
    /// 本会话已按取消处理（fence 已上），收尾仍在进行（`sessionCancelRequested`）。
    var cancelRequested = false
    /// 取消是静默的（Q1 组合键作废 `.chord`）：不出任何终态。
    var cancelSilent = false
}

struct CapsuleRecordingFace: Equatable {
    enum Activity: Equatable {
        case listening
        case recovering
        case provisional
        case transcribing
        case polishing
        case slot(CapsuleSlotNotice)
    }

    var activity: Activity
    var elapsedSeconds: Int
    var mode: CapsuleModeLabel
    var onFallback: Bool
    var locked: Bool

    /// 录音中仍有段在识别 / 润色：背景扫光，插槽不变。
    var shimmer: Bool { activity == .transcribing || activity == .polishing }
}

enum DictationCapsuleState: Equatable {
    case hidden
    case warming(slow: Bool)
    case recording(CapsuleRecordingFace)
    case finishing(polishing: Bool, onFallback: Bool)
    case terminal(DictationSessionOutcome)

    /// 自上而下第一条命中即生效（design_interaction §1.2）。
    static func derive(_ i: DictationCapsuleInputs) -> DictationCapsuleState {
        if i.meetingActive || !i.style.showsCapsule { return .hidden }
        // 取消后、收尾完成前（stop 在途或启动取消在途）：静默取消直接收起；否则一直停在「已取消」，
        // 不按停留时长到期、不回落到「识别中…」。收尾完成后 AppState 重写终态，停留期从那时起算。
        // 此时没有终态（理论上不会发生）按「已取消」显示。
        if i.cancelRequested && (i.isStopInFlight || i.isCancellingStartup) {
            if i.cancelSilent { return .hidden }
            if let outcome = i.outcome, case .cancelled = outcome { return .terminal(outcome) }
            return .terminal(.cancelled(keptChars: 0))
        }
        if let outcome = i.outcome, i.now - i.outcomeAt < outcome.dwell {
            return .terminal(outcome)
        }
        if i.isStarting { return .warming(slow: i.startupSlow) }
        if i.isCancellingStartup { return .hidden }
        if i.isRecording {
            let activity: CapsuleRecordingFace.Activity
            if i.isRecoveringAudio {
                activity = .recovering
            } else if let slot = i.slot, i.now - i.slotAt < slot.dwell {
                activity = .slot(slot)
            } else if i.isPolishing && !i.isHybrid {
                activity = .polishing
            } else if (i.isProcessing || i.hasInFlightSegments) && !i.isHybrid {
                // hybrid 的 Layer A 每 1.2 s 都在跑，录音中不扫光，用电平条变蓝表达。
                activity = .transcribing
            } else if i.isHybrid && i.hybridProvisionalActive {
                activity = .provisional
            } else {
                activity = .listening
            }
            let elapsed = i.recordingStartedAt > 0 ? max(0, Int(i.now - i.recordingStartedAt)) : 0
            return .recording(CapsuleRecordingFace(
                activity: activity,
                elapsedSeconds: elapsed,
                mode: i.modeLabel,
                onFallback: i.onFallbackEndpoint,
                locked: i.isHoldToTalkLocked
            ))
        }
        if i.isStopInFlight || i.isProcessing || i.isPolishing {
            return .finishing(polishing: i.isPolishing, onFallback: i.onFallbackEndpoint)
        }
        return .hidden
    }

    /// `m:ss`，超过 1 小时 `h:mm:ss`。
    static func elapsedText(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - 电平映射（纯函数）

enum CapsuleLevelMeter {
    /// dB 线性化：−55 dBFS 以下视为静音（0），−15 dBFS 满格（1）。
    static func normalized(rms: Float) -> CGFloat {
        let db = 20 * log10(max(Double(rms), 1e-5))
        return CGFloat(min(max((db + 55) / 40, 0), 1))
    }

    static let riseTau: TimeInterval = 0.045
    static let fallTau: TimeInterval = 0.140

    /// 一阶指数平滑：上升 τ = 45 ms，回落 τ = 140 ms（起得快、落得慢）。
    static func smoothed(previous: CGFloat, target: CGFloat, dt: TimeInterval) -> CGFloat {
        guard dt > 0 else { return previous }
        let tau = target > previous ? riseTau : fallTau
        let alpha = CGFloat(1 - exp(-dt / tau))
        return previous + (target - previous) * alpha
    }

    static let envelope: [CGFloat] = [0.40, 0.58, 0.76, 0.90, 1.00, 0.90, 0.76, 0.58, 0.40]
    static let minBarHeight: CGFloat = 3
    static let maxBarHeight: CGFloat = 19

    /// 第 i 根条的高度。`wobble` 为相邻条错相系数（减少动态效果时传 1）。
    static func barHeight(level: CGFloat, index: Int, wobble: CGFloat) -> CGFloat {
        let env = envelope[max(0, min(index, envelope.count - 1))]
        let s = pow(max(0, min(level, 1)), 0.7)
        return minBarHeight + (maxBarHeight - minBarHeight) * s * env * wobble
    }
}

// MARK: - 呈现协议

@MainActor
protocol DictationCapsulePresenting: AnyObject {
    func render(_ state: DictationCapsuleState)
    func setInputLevel(_ rms: Float)
    /// 开了胶囊时（且非会议录音），提示条锚在胶囊正上方（D1）。
    func setHUDAnchoredAboveCapsule(_ enabled: Bool)
    /// 胶囊可见期间的计时 tick（时长、插槽 / 终态到期）回调，由 AppState 重新推导状态。
    var refreshHandler: (() -> Void)? { get set }
}

// MARK: - 颜色 token

@MainActor
enum CapsuleStyle {
    static let height: CGFloat = 38
    static let cornerRadius: CGFloat = 19
    static let bottomInset: CGFloat = 44
    static let warmingWidth: CGFloat = 76
    static let minTextWidth: CGFloat = 116
    static let maxTextWidth: CGFloat = 420

    static var recDot: NSColor { .systemRed }
    static var bar: NSColor { NSColor.labelColor.withAlphaComponent(0.85) }
    static var barProvisional: NSColor { .systemBlue }
    static var barFrozen: NSColor { .tertiaryLabelColor }
    static var success: NSColor { .systemGreen }
    static var warn: NSColor { .systemOrange }
    /// `systemYellow` 在浅色毛玻璃上对比度约 1.6:1，浅色外观改用深黄（UI 审查 G16）。
    static let empty = NSColor(name: "Voice2TextCapsuleEmpty") { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor.systemYellow
            : NSColor(srgbRed: 0xB5 / 255.0, green: 0x89 / 255.0, blue: 0x00 / 255.0, alpha: 1)
    }
    /// `systemRed` 在浅色毛玻璃上 12 pt 对比度不足 4.5:1，另定动态色。
    static let errorText = NSColor(name: "Voice2TextCapsuleError") { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 1.0, green: 0x6B / 255.0, blue: 0x60 / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xC6 / 255.0, green: 0x28 / 255.0, blue: 0x28 / 255.0, alpha: 1)
    }

    static func sweep(isDark: Bool) -> NSColor {
        NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.30 : 0.20)
    }

    static func color(for tone: CapsuleTone) -> NSColor {
        switch tone {
        case .neutral: return .secondaryLabelColor
        case .success: return success
        case .warn: return warn
        case .empty: return empty
        case .error: return errorText
        }
    }

    static func symbol(_ name: String, fallback: String = "text.insert", pointSize: CGFloat = 13) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
        return image?.withSymbolConfiguration(config)
    }
}

// MARK: - 面板

/// 非激活、不可成为 key / main 的面板：胶囊永不抢焦点。
final class DictationCapsulePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - 控制器

@MainActor
final class DictationCapsuleController: DictationCapsulePresenting {
    static let shared = DictationCapsuleController()

    var refreshHandler: (() -> Void)?
    /// 最近一次 render 的状态（测试与提示条定锚读取）。
    private(set) var lastRenderedState: DictationCapsuleState = .hidden

    private var panel: DictationCapsulePanel?
    private var capsuleView: DictationCapsuleView?
    private var tickTimer: Timer?
    private var hideGeneration: UInt64 = 0
    private var isShown = false
    private var currentScreenFrame: NSRect?
    private var hudAnchorEnabled = false
    private var reduceMotionObserver: NSObjectProtocol?

    private init() {
        CaretHUDWindow.shared.placementProvider = { [weak self] in
            MainActor.assumeIsolated { self?.hudPlacement ?? .caret }
        }
    }

    // MARK: DictationCapsulePresenting

    func render(_ state: DictationCapsuleState) {
        guard state != lastRenderedState else { return }
        lastRenderedState = state
        guard !RuntimeEnvironment.isRunningTests else { return }
        if state == .hidden {
            hidePanel()
        } else {
            showPanel(state)
        }
        updateTickTimer(visible: state != .hidden)
    }

    func setInputLevel(_ rms: Float) {
        guard !RuntimeEnvironment.isRunningTests, isShown else { return }
        capsuleView?.setInputLevel(rms)
    }

    func setHUDAnchoredAboveCapsule(_ enabled: Bool) {
        hudAnchorEnabled = enabled
    }

    // MARK: HUD 锚点

    /// 胶囊开着时提示条锚在胶囊正上方；胶囊暂未显示时锚在它会出现的位置之上（UI §5.2）。
    private var hudPlacement: CaretHUDWindow.Placement {
        guard hudAnchorEnabled else { return .caret }
        if isShown, let frame = panel?.frame {
            return .aboveCapsule(frame.insetBy(dx: Self.shadowPad, dy: Self.shadowPad))
        }
        return .aboveCapsule(Self.virtualCapsuleFrame())
    }

    /// Where a (narrow) capsule would sit on the mouse's screen. Also the HUD's anchor when there is
    /// no dot to anchor to.
    static func virtualCapsuleFrame() -> NSRect {
        let visible = mouseScreen()?.visibleFrame ?? .zero
        return NSRect(
            x: visible.midX - CapsuleStyle.warmingWidth / 2,
            y: visible.minY + CapsuleStyle.bottomInset,
            width: CapsuleStyle.warmingWidth,
            height: CapsuleStyle.height
        )
    }

    // MARK: 显示 / 收起

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func ensurePanel() -> (DictationCapsulePanel, DictationCapsuleView) {
        if let panel, let capsuleView { return (panel, capsuleView) }
        let frame = NSRect(x: 0, y: 0, width: CapsuleStyle.warmingWidth + Self.shadowPad * 2, height: CapsuleStyle.height + Self.shadowPad * 2)
        let p = DictationCapsulePanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.setAccessibilityElement(false)
        p.setAccessibilityHidden(true)
        let view = DictationCapsuleView(frame: NSRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        p.contentView = view
        panel = p
        capsuleView = view
        reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShown else { return }
                let state = self.lastRenderedState
                self.capsuleView?.apply(state, reduceMotion: self.reduceMotion)
            }
        }
        return (p, view)
    }

    /// 阴影留白：面板四周比胶囊各大 6 pt，胶囊底边仍在 `visibleFrame.minY + 44`。
    static let shadowPad: CGFloat = DictationCapsuleView.shadowPad

    /// `width` = 胶囊本体宽度（不含阴影留白）。
    private func targetFrame(width: CGFloat, screenFrame: NSRect) -> NSRect {
        NSRect(
            x: (screenFrame.midX - width / 2 - Self.shadowPad).rounded(),
            y: screenFrame.minY + CapsuleStyle.bottomInset - Self.shadowPad,
            width: width + Self.shadowPad * 2,
            height: CapsuleStyle.height + Self.shadowPad * 2
        )
    }

    private static func mouseScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    private func showPanel(_ state: DictationCapsuleState) {
        let (p, view) = ensurePanel()
        hideGeneration &+= 1
        let width = view.apply(state, reduceMotion: reduceMotion)
        let screenFrame = Self.mouseScreen()?.visibleFrame ?? p.frame
        currentScreenFrame = screenFrame
        let target = targetFrame(width: width, screenFrame: screenFrame)

        if !isShown {
            isShown = true
            let start = reduceMotion ? target : target.offsetBy(dx: 0, dy: -8)
            p.setFrame(start, display: true)
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = reduceMotion ? 0.12 : 0.18
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                p.animator().alphaValue = 1
                p.animator().setFrame(target, display: true)
            }
            return
        }

        p.orderFrontRegardless()
        if p.alphaValue < 1 { p.animator().alphaValue = 1 }
        guard abs(p.frame.width - target.width) > 0.5 || abs(p.frame.minX - target.minX) > 0.5 else { return }
        if reduceMotion {
            p.setFrame(target, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                p.animator().setFrame(target, display: true)
            }
        }
    }

    private func hidePanel() {
        guard isShown, let p = panel else { return }
        isShown = false
        capsuleView?.stopAnimations()
        hideGeneration &+= 1
        let generation = hideGeneration
        let end = reduceMotion ? p.frame : p.frame.offsetBy(dx: 0, dy: -4)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.12 : 0.18
            p.animator().alphaValue = 0
            p.animator().setFrame(end, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hideGeneration == generation, !self.isShown else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    // MARK: 计时（可见时 0.5 s：时长、插槽 / 终态到期、换屏复查）

    private func updateTickTimer(visible: Bool) {
        if !visible {
            tickTimer?.invalidate()
            tickTimer = nil
            return
        }
        guard tickTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func tick() {
        refreshHandler?()
        guard isShown, let p = panel, let screen = Self.mouseScreen() else { return }
        let frame = screen.visibleFrame
        guard frame != currentScreenFrame else { return }
        currentScreenFrame = frame
        let target = targetFrame(width: p.frame.width - Self.shadowPad * 2, screenFrame: frame)
        if reduceMotion {
            p.setFrame(target, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.1
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isShown, let p = self.panel else { return }
                p.setFrame(target, display: true)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    p.animator().alphaValue = 1
                }
            }
        })
    }
}

// MARK: - 胶囊视图

/// 胶囊根视图：画阴影的透明宿主 → 毛玻璃本体 → 扫光层 → 横向内容栈。对 VoiceOver 隐藏（UI §8.2）。
@MainActor
final class DictationCapsuleView: NSView {
    /// 阴影模糊 6 + 下移 2 需要 8 pt，留 9 pt 不被窗口边界裁掉（UI 审查 G4）。
    static let shadowPad: CGFloat = 9
    /// 预热超过 0.25 s 的文案（Esc tap 在启动中已装好；按住右 ⌥ 时「再按热键」说不通）。
    static let warmingSlowText = "准备麦克风…（Esc 可取消）"
    /// Snapshot renderer only: render as if 「增强对比度」 were on / off.
    static var increaseContrastOverride: Bool?

    private let body = NSVisualEffectView()
    private let sweepHost = NSView()
    private let sweepLayer = CAGradientLayer()
    private let stack = NSStackView()
    private let lockIcon = NSImageView()
    private let dot = NSView()
    private let meter = CapsuleLevelMeterView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let modeChip = CapsuleChipView()
    private let publicChip = CapsuleChipView()

    private var lastState: DictationCapsuleState = .hidden
    private var lastReduceMotion = false
    private var sweepOn = false
    private var breathingOn = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    private func build() {
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(false)

        body.material = .hudWindow
        body.blendingMode = .behindWindow
        body.state = .active
        body.wantsLayer = true
        body.layer?.cornerRadius = CapsuleStyle.cornerRadius
        body.layer?.masksToBounds = true
        body.layer?.borderWidth = 0.5
        body.frame = bounds.insetBy(dx: Self.shadowPad, dy: Self.shadowPad)
        body.autoresizingMask = [.width, .height]
        addSubview(body)

        // Shadow drawn on the host layer, shaped by the capsule path (no square shadow at the corners).
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -2)

        sweepHost.wantsLayer = true
        sweepHost.frame = body.bounds
        sweepHost.autoresizingMask = [.width, .height]
        sweepHost.layer?.masksToBounds = true
        sweepLayer.startPoint = CGPoint(x: 0, y: 0.5)
        sweepLayer.endPoint = CGPoint(x: 1, y: 0.5)
        sweepLayer.locations = [0, 0.5, 1]
        sweepLayer.isHidden = true
        sweepHost.layer?.addSublayer(sweepLayer)
        body.addSubview(sweepHost)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        // 内容栈水平居中、按内容收紧：胶囊宽度被下限撑宽时，多出的空间落在两侧，
        // 而不是把模式小标拉宽（UI 审查 R3）。
        stack.setHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: body.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor),
            stack.topAnchor.constraint(equalTo: body.topAnchor),
            stack.bottomAnchor.constraint(equalTo: body.bottomAnchor)
        ])

        lockIcon.image = CapsuleStyle.symbol("lock.fill", fallback: "lock", pointSize: 11)
        lockIcon.contentTintColor = .secondaryLabelColor

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10)
        ])

        for field in [label, timeLabel] {
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        label.font = .systemFont(ofSize: 14, weight: .medium)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        publicChip.configure(text: "公网", symbolName: "network", style: .publicEndpoint)

        for view in [lockIcon, dot, meter, iconView, label, timeLabel, modeChip, publicChip] as [NSView] {
            stack.addArrangedSubview(view)
        }
        stack.setCustomSpacing(9, after: dot)
        stack.setCustomSpacing(9, after: meter)
        stack.setCustomSpacing(9, after: timeLabel)
    }

    // MARK: 外观

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        _ = apply(lastState, reduceMotion: lastReduceMotion, force: true)
    }

    private var isDark: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// CALayer 上的 CGColor 不随外观自动更新：每次应用状态时在当前外观下重新解析。
    private func resolveLayerColors(dotColor: NSColor?) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let increaseContrast = Self.increaseContrastOverride
                ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            if increaseContrast {
                body.state = .inactive
                body.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                body.layer?.borderWidth = 1
                body.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.35).cgColor
            } else {
                body.state = .active
                body.layer?.backgroundColor = nil
                body.layer?.borderWidth = 0.5
                body.layer?.borderColor = NSColor.separatorColor.cgColor
            }
            dot.layer?.backgroundColor = dotColor?.cgColor
            let sweep = CapsuleStyle.sweep(isDark: isDark).cgColor
            sweepLayer.colors = [NSColor.clear.cgColor, sweep, NSColor.clear.cgColor]
            modeChip.resolveColors()
            publicChip.resolveColors()
            meter.resolveColors()
        }
    }

    // MARK: 状态应用

    /// 应用状态，返回胶囊本体目标宽度（不含阴影留白）。
    @discardableResult
    func apply(_ state: DictationCapsuleState, reduceMotion: Bool, force: Bool = false) -> CGFloat {
        lastState = state
        lastReduceMotion = reduceMotion

        var dotColor: NSColor?
        var hollowDot = false
        var breathing = false
        var sweep = false
        var widthRange: ClosedRange<CGFloat> = CapsuleStyle.minTextWidth...CapsuleStyle.maxTextWidth

        func showOnly(_ visible: [NSView]) {
            for view in stack.arrangedSubviews {
                view.isHidden = !visible.contains(where: { $0 === view })
            }
        }

        label.textColor = .labelColor
        switch state {
        case .hidden:
            showOnly([])

        case .warming(let slow):
            if slow {
                iconView.image = CapsuleStyle.symbol("mic")
                iconView.contentTintColor = .secondaryLabelColor
                label.stringValue = Self.warmingSlowText
                showOnly([iconView, label])
            } else {
                hollowDot = true
                meter.mode = .compactFlat
                showOnly([dot, meter])
                widthRange = CapsuleStyle.warmingWidth...CapsuleStyle.warmingWidth
            }

        case .recording(let face):
            breathing = true   // 红点 / 恢复中的橙点都呼吸
            dotColor = face.activity == .recovering ? CapsuleStyle.warn : CapsuleStyle.recDot
            switch face.activity {
            case .recovering: meter.mode = .frozen
            case .provisional: meter.mode = .live(provisional: true)
            default: meter.mode = .live(provisional: false)
            }
            sweep = face.shimmer
            var visible: [NSView] = [dot, meter]
            if face.locked { visible.insert(lockIcon, at: 0) }
            switch face.activity {
            case .slot(let notice):
                iconView.image = CapsuleStyle.symbol(notice.symbolName)
                iconView.contentTintColor = CapsuleStyle.color(for: notice.tone)
                label.stringValue = notice.text
                visible += [iconView, label]
            case .recovering:
                label.stringValue = "录音中断，正在恢复"
                label.textColor = .secondaryLabelColor
                visible.append(label)
            default:
                timeLabel.stringValue = DictationCapsuleState.elapsedText(face.elapsedSeconds)
                modeChip.configure(text: face.mode.title, symbolName: nil, style: .mode)
                visible += [timeLabel, modeChip]
                if face.onFallback { visible.append(publicChip) }
            }
            showOnly(visible)
            widthRange = 190...310

        case .finishing(let polishing, let onFallback):
            iconView.image = CapsuleStyle.symbol(polishing ? "sparkles" : "text.bubble")
            iconView.contentTintColor = polishing ? .controlAccentColor : .secondaryLabelColor
            label.stringValue = polishing ? "润色中…" : "识别中…"
            sweep = true
            var visible: [NSView] = [iconView, label]
            if onFallback && !polishing { visible.append(publicChip) }
            showOnly(visible)

        case .terminal(let outcome):
            iconView.image = CapsuleStyle.symbol(outcome.symbolName)
            iconView.contentTintColor = CapsuleStyle.color(for: outcome.tone)
            label.stringValue = outcome.text
            if outcome.tone == .error { label.textColor = CapsuleStyle.errorText }
            showOnly([iconView, label])
        }

        dot.layer?.borderWidth = hollowDot ? 1.5 : 0
        resolveLayerColors(dotColor: hollowDot ? nil : dotColor)
        if hollowDot {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                dot.layer?.borderColor = CapsuleStyle.recDot.cgColor
            }
        }
        setBreathing(breathing && !reduceMotion)
        meter.reduceMotion = reduceMotion
        // display link 只在录音（非恢复中）时跑；文字态、终态、预热时电平条隐藏或是平条（UI 审查 G3）。
        meter.setRunning(Self.meterShouldRun(state) && !reduceMotion)

        stack.layoutSubtreeIfNeeded()
        let fitting = stack.fittingSize.width
        let width = min(max(fitting, widthRange.lowerBound), widthRange.upperBound).rounded(.up)
        setSweep(sweep, width: width, reduceMotion: reduceMotion, force: force)
        return width
    }

    func setInputLevel(_ rms: Float) {
        meter.setTarget(CapsuleLevelMeter.normalized(rms: rms))
    }

    /// 纯函数：电平条 display link 是否该跑。
    nonisolated static func meterShouldRun(_ state: DictationCapsuleState) -> Bool {
        if case .recording(let face) = state, face.activity != .recovering { return true }
        return false
    }

    /// 阴影按胶囊本体的圆角路径画，不必每帧从图层内容 alpha 离屏推算（UI 审查 G4）。
    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: Self.shadowPad, dy: Self.shadowPad)
        layer?.shadowPath = CGPath(
            roundedRect: rect,
            cornerWidth: CapsuleStyle.cornerRadius,
            cornerHeight: CapsuleStyle.cornerRadius,
            transform: nil
        )
    }

    #if DEBUG
    /// 测试：模式小标的实际宽度与其内容宽度（检查没被拉宽）。
    var debugModeChipWidths: (actual: CGFloat, fitting: CGFloat) {
        layoutSubtreeIfNeeded()
        return (modeChip.frame.width, modeChip.fittingSize.width)
    }
    #endif

    func stopAnimations() {
        setBreathing(false)
        meter.setRunning(false)
        setSweep(false, width: 0, reduceMotion: true, force: true)
    }

    private func setBreathing(_ on: Bool) {
        guard on != breathingOn else { return }
        breathingOn = on
        guard let layer = dot.layer else { return }
        if on {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.45
            anim.duration = 0.6
            anim.autoreverses = true
            anim.repeatCount = .infinity
            layer.add(anim, forKey: "breathing")
        } else {
            layer.removeAnimation(forKey: "breathing")
            layer.opacity = 1
        }
    }

    /// 扫光：进入 / 离开处理态时开关，不每段重启（UI §4.2）；宽度变化时重建动画。
    private func setSweep(_ on: Bool, width: CGFloat, reduceMotion: Bool, force: Bool) {
        let bodyWidth = width
        let band = max(24, bodyWidth * 0.45)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard on else {
            sweepOn = false
            sweepLayer.removeAllAnimations()
            sweepLayer.isHidden = true
            return
        }
        let wasOn = sweepOn
        sweepOn = true
        sweepLayer.isHidden = false
        if reduceMotion {
            // 静态浅色底：整片铺 sweep 色，α 减半。
            sweepLayer.removeAllAnimations()
            sweepLayer.frame = CGRect(x: 0, y: 0, width: bodyWidth, height: CapsuleStyle.height)
            let color = CapsuleStyle.sweep(isDark: isDark).withAlphaComponent(isDark ? 0.15 : 0.10).cgColor
            sweepLayer.colors = [color, color, color]
            return
        }
        let currentWidth = sweepLayer.bounds.width
        if wasOn && !force && abs(currentWidth - band) < 0.5 && sweepLayer.animation(forKey: "sweep") != nil {
            return
        }
        sweepLayer.frame = CGRect(x: -band, y: 0, width: band, height: CapsuleStyle.height)
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = -band / 2
        anim.toValue = bodyWidth + band / 2
        anim.duration = 1.8
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.repeatCount = .infinity
        sweepLayer.add(anim, forKey: "sweep")
    }
}

// MARK: - 小标

@MainActor
final class CapsuleChipView: NSView {
    enum Style { case mode, publicEndpoint }

    private let icon = NSImageView()
    private let text = NSTextField(labelWithString: "")
    private let row = NSStackView()
    private var style: Style = .mode

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        text.font = .systemFont(ofSize: 11, weight: .semibold)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        text.setContentHuggingPriority(.required, for: .horizontal)
        row.setHuggingPriority(.required, for: .horizontal)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(icon)
        row.addArrangedSubview(text)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(text value: String, symbolName: String?, style: Style) {
        self.style = style
        text.stringValue = value
        if let symbolName {
            icon.image = CapsuleStyle.symbol(symbolName, fallback: "globe", pointSize: 10)
            icon.isHidden = false
        } else {
            icon.isHidden = true
        }
        resolveColors()
    }

    func resolveColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .mode:
                layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
                text.textColor = .secondaryLabelColor
            case .publicEndpoint:
                layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.16).cgColor
                text.textColor = .systemBlue
                icon.contentTintColor = .systemBlue
            }
        }
    }
}

// MARK: - 电平条

/// 9 根竖条（44×16 pt）。数据只来自 `AudioRecorder` 已算好的块 RMS（主线程合并投递 ≤ 20 Hz），
/// 不做任何 HAL 调用。可见时用 display link 30 fps 平滑；减少动态效果时直接按值设高度。
@MainActor
final class CapsuleLevelMeterView: NSView {
    enum Mode: Equatable {
        case live(provisional: Bool)
        case frozen
        /// 预热态：3 根平条。
        case compactFlat
    }

    var mode: Mode = .live(provisional: false) {
        didSet {
            guard mode != oldValue else { return }
            invalidateIntrinsicContentSize()
            relayoutBars()
        }
    }
    var reduceMotion = false

    private var bars: [CALayer] = []
    private var target: CGFloat = 0
    private var level: CGFloat = 0
    private var lastTick: CFTimeInterval = 0
    private var link: CADisplayLink?
    private let barWidth: CGFloat = 3
    private let barGap: CGFloat = 3

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for _ in 0..<CapsuleLevelMeter.envelope.count {
            let bar = CALayer()
            bar.cornerRadius = barWidth / 2
            layer?.addSublayer(bar)
            bars.append(bar)
        }
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let count = CGFloat(visibleBarCount)
        return NSSize(width: count * barWidth + (count - 1) * barGap, height: 19)
    }

    private var visibleBarCount: Int { mode == .compactFlat ? 3 : bars.count }

    override func layout() {
        super.layout()
        relayoutBars()
    }

    func resolveColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            switch mode {
            case .live(let provisional): color = provisional ? CapsuleStyle.barProvisional : CapsuleStyle.bar
            case .frozen, .compactFlat: color = CapsuleStyle.barFrozen
            }
            for bar in bars { bar.backgroundColor = color.cgColor }
        }
    }

    func setTarget(_ value: CGFloat) {
        target = value
        if reduceMotion || link == nil {
            level = value
            relayoutBars()
        }
    }

    func setRunning(_ running: Bool) {
        let shouldRun = running && !reduceMotion
        if shouldRun, link == nil {
            let l = displayLink(target: self, selector: #selector(step(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
            l.add(to: .main, forMode: .common)
            link = l
            lastTick = 0
        } else if !shouldRun, let l = link {
            l.invalidate()
            link = nil
        }
        if !running {
            target = 0
            level = 0
            relayoutBars()
        }
    }

    @objc private func step(_ sender: CADisplayLink) {
        let now = sender.timestamp
        let dt = lastTick > 0 ? now - lastTick : 1.0 / 30
        lastTick = now
        level = CapsuleLevelMeter.smoothed(previous: level, target: target, dt: dt)
        relayoutBars(time: now)
    }

    private func relayoutBars(time: CFTimeInterval = 0) {
        let height = bounds.height > 0 ? bounds.height : 19
        let count = visibleBarCount
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            guard i < count else {
                bar.isHidden = true
                continue
            }
            bar.isHidden = false
            let h: CGFloat
            switch mode {
            case .frozen, .compactFlat:
                h = CapsuleLevelMeter.minBarHeight
            case .live:
                let wobble: CGFloat = (reduceMotion || link == nil)
                    ? 1
                    : 0.86 + 0.14 * CGFloat(sin(2 * .pi * 1.6 * time + 0.9 * Double(i)))
                h = CapsuleLevelMeter.barHeight(level: level, index: i, wobble: wobble)
            }
            bar.frame = CGRect(
                x: CGFloat(i) * (barWidth + barGap),
                y: (height - h) / 2,
                width: barWidth,
                height: h
            )
        }
        CATransaction.commit()
    }
}

// MARK: - 光标圆点开关代理

/// 「仅底部胶囊」时把光标圆点的所有调用变为空操作；`AppState` 会在需要时（例如会议中途开始）
/// 直接对 `base` 补发当前状态。所有调用都在主线程。
final class CaretDotIndicatorFilter: RecordingIndicatorControlling {
    let base: RecordingIndicatorControlling
    var isEnabled = true

    init(base: RecordingIndicatorControlling) {
        self.base = base
    }

    func showRecording() { if isEnabled { base.showRecording() } }
    func showRecovering() { if isEnabled { base.showRecovering() } }
    func showProcessing() { if isEnabled { base.showProcessing() } }
    func hide() { if isEnabled { base.hide() } }
    func reposition() { if isEnabled { base.reposition() } }
    func flashSuccess() { if isEnabled { base.flashSuccess() } }
    func flashWarning(color: NSColor) { if isEnabled { base.flashWarning(color: color) } }
    func enterProvisionalPhase() { if isEnabled { base.enterProvisionalPhase() } }
    func exitProvisionalPhase() { if isEnabled { base.exitProvisionalPhase() } }
    /// Forwarded even while the gate is off, so a meeting turning the dot on finds the right mode.
    func setParksWhenCaretLost(_ parks: Bool) { base.setParksWhenCaretLost(parks) }
}
