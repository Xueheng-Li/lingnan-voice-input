import AppKit
import Foundation
import Testing
@testable import Voice2Text

/// 审查修复（UI 侧）：兜底卡片的关闭 / 悬停 / 层级 / 无障碍，胶囊布局与电平条，提示条宽度，文案。
@Suite("Review fixes — card / capsule / HUD (UI side)")
@MainActor
struct ReviewFixUITests {
    private let wechat = InsertionTarget(pid: 101, bundleId: "com.tencent.xinWeChat", displayName: "微信")
    private let safari = InsertionTarget(pid: 102, bundleId: "com.apple.Safari", displayName: "Safari")

    private func item(_ text: String) -> InsertFallbackItem {
        InsertFallbackItem(text: text, reason: .targetChanged(from: wechat, to: safari))
    }

    // MARK: - C10 / UI G8: hover survives new content

    @Test("C10: new content while hovering resets the countdown but stays paused")
    func hoverSurvivesContentChange() {
        var p = FallbackCardPresentation(now: 0)
        p.contentChanged(now: 0)
        p.hoverChanged(true, now: 5)
        #expect(p.remaining(now: 5) == 15)
        p.contentChanged(now: 8)                    // a new segment arrives, pointer still on the card
        #expect(p.timer.isPaused)
        #expect(p.remaining(now: 60) == FallbackCardTimer.lifetime)   // full 20 s, not ticking
        #expect(!p.isExpired(now: 1_000))
        p.hoverChanged(false, now: 100)             // pointer leaves → countdown runs again
        #expect(p.remaining(now: 110) == FallbackCardTimer.lifetime - 10)
    }

    @Test("C10: content change without hover restarts a running countdown; close clears hover")
    func contentChangeWithoutHover() {
        var p = FallbackCardPresentation(now: 0)
        p.contentChanged(now: 0)
        p.contentChanged(now: 10)
        #expect(!p.timer.isPaused)
        #expect(p.remaining(now: 15) == FallbackCardTimer.lifetime - 5)
        p.hoverChanged(true, now: 16)
        p.closed()
        p.contentChanged(now: 30)                   // reopened after closing: no stale hover pause
        #expect(!p.timer.isPaused)
    }

    // MARK: - C9 / UI G9: copy-close bound to the content generation

    @Test("C9: the delayed close after 「复制」 only applies to the content that was copied")
    func copyCloseGeneration() {
        var p = FallbackCardPresentation(now: 0)
        p.contentChanged(now: 0)
        let copied = p.contentGeneration
        #expect(p.shouldCloseAfterCopy(copiedGeneration: copied))
        p.contentChanged(now: 1)                    // new withheld segment during the 1.6 s
        #expect(!p.shouldCloseAfterCopy(copiedGeneration: copied))
    }

    @Test("C9: controller — a segment presented after 「复制」 is not closed by the old timer")
    func controllerCopyThenNewSegment() async throws {
        let card = InsertFallbackCardController()
        card.copyCloseDelay = 0.05
        card.present(item("a"))
        card.noteCopied()
        #expect(card.debugHasPendingCopyClose)
        card.present(item("b"))                     // cancels the pending close
        #expect(!card.debugHasPendingCopyClose)
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(card.store.batch.map(\.text) == ["a", "b"])

        // Control: without new content the copy closes the card.
        card.noteCopied()
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(card.store.batch.isEmpty)
        #expect(card.store.recent.count == 2)       // still reachable from the menu

        // Reopen also cancels a pending close.
        card.reopen()
        card.noteCopied()
        card.reopen()
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(card.store.batch.count == 2)
    }

    @Test("C10: controller — hover state is kept across present")
    func controllerHoverAcrossPresent() {
        let card = InsertFallbackCardController()
        card.present(item("a"))
        card.noteHoverChanged(true)
        card.present(item("b"))
        #expect(card.presentation.isHovering)
        #expect(card.presentation.timer.isPaused)
        card.dismiss()
        #expect(!card.presentation.isHovering)
    }

    // MARK: - UI R1: panel level

    @Test("UI R1: the card panel ends up at .statusBar (isFloatingPanel no longer resets it)")
    func cardPanelLevel() {
        let panel = InsertFallbackCardController.makePanel()
        #expect(panel.level == .statusBar)
        #expect(!panel.canBecomeKey)
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    // MARK: - UI R2: VoiceOver

    @Test("UI R2: card exposes a group label, the text as value, and distinct button labels")
    func cardAccessibility() {
        let view = InsertFallbackCardView(frame: NSRect(x: 0, y: 0, width: InsertFallbackCardView.width, height: 200))
        view.configure(items: [item("下周三下午三点在岭南堂开课题组会"), item("带上实验数据")])
        #expect(view.isAccessibilityElement())
        #expect(view.accessibilityRole() == .group)
        #expect(view.accessibilityLabel() == "没有插入的听写文字")
        #expect((view.accessibilityValue() as? String) == "下周三下午三点在岭南堂开课题组会\n带上实验数据")
        let labels = view.debugButtonAccessibilityLabels
        #expect(labels.main == "全部复制 2 段")
        #expect(labels.close == "关闭卡片")
        #expect(labels.rows == ["复制第 1 段：下周三下午三点在岭南…", "复制第 2 段：带上实验数据"])

        view.configure(items: [item("一段")])
        #expect(view.debugButtonAccessibilityLabels.main == "复制这段文字")
        #expect(view.debugButtonAccessibilityLabels.rows.isEmpty)
    }

    // MARK: - UI G6 / G7: copy

    @Test("UI G6/G7: card wording — no 「暂停」, multi-item subtitle names the latest segment, Secure Input title")
    func cardWording() {
        let one = item("x")
        #expect(one.subtitle == "说这段时在「微信」，为免粘错位置，没有自动粘贴")
        let secure = InsertFallbackItem(text: "y", reason: .secureInput)
        #expect(secure.title == "安全输入已开启，没有粘贴")
        #expect(secure.subtitle == "密码框或终端「安全键盘输入」会开启它；可复制后粘贴")
        let header = InsertFallbackStore.header(for: [one, secure])
        #expect(header.title == "2 段没有插入")
        #expect(header.subtitle == "最近一段：" + secure.subtitle)
        #expect(InsertFallbackStore.header(for: [one]).subtitle == one.subtitle)
    }

    // MARK: - UI R3: capsule chip not stretched

    @Test("UI R3: the mode chip keeps its content width when the capsule is wider than its content")
    func modeChipNotStretched() {
        let pad = DictationCapsuleView.shadowPad
        let view = DictationCapsuleView(frame: NSRect(x: 0, y: 0, width: 400, height: CapsuleStyle.height + pad * 2))
        let face = CapsuleRecordingFace(activity: .listening, elapsedSeconds: 5, mode: .ai, onFallback: false, locked: false)
        let width = view.apply(.recording(face), reduceMotion: true)
        #expect(width >= 160)   // content < 160 → padded to the minimum
        view.setFrameSize(NSSize(width: width + pad * 2, height: CapsuleStyle.height + pad * 2))
        let chip = view.debugModeChipWidths
        #expect(chip.fitting > 0)
        #expect(abs(chip.actual - chip.fitting) < 1)
    }

    @Test("UI R3: warming compact state stays 64 pt")
    func warmingCompactWidth() {
        let pad = DictationCapsuleView.shadowPad
        let view = DictationCapsuleView(frame: NSRect(x: 0, y: 0, width: 400, height: CapsuleStyle.height + pad * 2))
        #expect(view.apply(.warming(slow: false), reduceMotion: true) == CapsuleStyle.warmingWidth)
    }

    // MARK: - UI G3 / G4 / G13 / G16

    @Test("UI G3: the level meter's display link only runs while recording (not recovering)")
    func meterRunsOnlyWhileRecording() {
        let face = CapsuleRecordingFace(activity: .listening, elapsedSeconds: 1, mode: .raw, onFallback: false, locked: false)
        var recovering = face
        recovering.activity = .recovering
        var slot = face
        slot.activity = .slot(.transcribed(3))
        #expect(DictationCapsuleView.meterShouldRun(.recording(face)))
        #expect(DictationCapsuleView.meterShouldRun(.recording(slot)))
        #expect(!DictationCapsuleView.meterShouldRun(.recording(recovering)))
        #expect(!DictationCapsuleView.meterShouldRun(.warming(slow: false)))
        #expect(!DictationCapsuleView.meterShouldRun(.finishing(polishing: false, onFallback: false)))
        #expect(!DictationCapsuleView.meterShouldRun(.terminal(.empty)))
        #expect(!DictationCapsuleView.meterShouldRun(.hidden))
    }

    @Test("UI G4 / G13 / G16: shadow padding, warming text, empty-icon colour per appearance")
    func capsuleTokens() {
        #expect(DictationCapsuleView.shadowPad == 9)
        #expect(DictationCapsuleView.warmingSlowText == "准备麦克风…（Esc 可取消）")
        var light = NSColor.clear
        var dark = NSColor.clear
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            light = CapsuleStyle.empty.usingColorSpace(.sRGB)!
        }
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            dark = CapsuleStyle.empty.usingColorSpace(.sRGB)!
        }
        #expect(abs(light.redComponent - 0xB5 / 255.0) < 0.01)
        #expect(abs(light.blueComponent) < 0.01)
        #expect(light != dark)
    }

    // MARK: - UI G17 / 程序 G-6

    @Test("UI G17: HUD bubble width is clamped to 160…420 before it is positioned")
    func hudBubbleWidth() {
        #expect(CaretHUDWindow.bubbleWidth(fitting: 90) == 160)
        #expect(CaretHUDWindow.bubbleWidth(fitting: 300) == 300)
        #expect(CaretHUDWindow.bubbleWidth(fitting: 640) == 420)
        // Positioned with the clamped width → centred on the capsule.
        let capsule = NSRect(x: 500, y: 20, width: 200, height: 32)
        let origin = CaretHUDWindow.originAboveCapsule(capsule: capsule, width: 420, height: 50,
                                                       visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(origin.x + 210 == capsule.midX)
    }

    // MARK: - UI G14

    @Test("UI G14: user-visible ASR / cue errors are in Chinese")
    func chineseErrors() {
        #expect(ASRService.ASRError.invalidResponse.errorDescription == "ASR 服务返回无效响应")
        #expect(ASRService.ASRError.httpError(statusCode: 502).errorDescription == "ASR 服务返回 HTTP 502")
        #expect(ASRService.ASRError.missingTextField.errorDescription == "ASR 响应缺少 text 字段")
        let net = ASRService.ASRError.networkError(URLError(.timedOut)).errorDescription ?? ""
        #expect(net.hasPrefix("网络错误："))
    }
}
