import Foundation
import AppKit
import Carbon.HIToolbox
import Testing
@testable import Voice2Text

// MARK: - Esc 判定表（design_interaction §7 用例 14–19）

@Suite("EscCancelTapPolicy")
struct EscCancelTapPolicyTests {
    private let cancellable = EscCancelContext(isCancellable: true)
    private static let rightOptionHeld = EscCancelTapPolicy.optionMask | HoldToTalkRecognizer.deviceRightOption
    private static let leftOptionHeld = EscCancelTapPolicy.optionMask | 0x20

    @Test("14: bare Esc while recording → swallow + cancel; its keyUp is swallowed too")
    func bareEscCancels() {
        var policy = EscCancelTapPolicy()
        #expect(policy.decide(EscKeyEvent(isKeyDown: true), context: cancellable) == .swallowAndCancel)
        #expect(policy.swallowedDownPending)
        #expect(policy.decide(EscKeyEvent(isKeyDown: false), context: cancellable) == .swallow)
        #expect(!policy.swallowedDownPending)
        // A second keyUp has no swallowed keyDown → passes.
        #expect(policy.decide(EscKeyEvent(isKeyDown: false), context: cancellable) == .pass)
    }

    @Test("15: ⌘Esc / ⌥⌘Esc / ⇧Esc / ⌃Esc pass through")
    func modifiedEscPasses() {
        let flags: [UInt64] = [
            EscCancelTapPolicy.commandMask,
            EscCancelTapPolicy.commandMask | Self.rightOptionHeld,
            EscCancelTapPolicy.shiftMask,
            EscCancelTapPolicy.controlMask
        ]
        for f in flags {
            var policy = EscCancelTapPolicy()
            let context = EscCancelContext(isCancellable: true, holdOptionDeviceMask: HoldToTalkRecognizer.deviceRightOption)
            #expect(policy.decide(EscKeyEvent(isKeyDown: true, rawFlags: f), context: context) == .pass)
            #expect(!policy.swallowedDownPending)
        }
    }

    @Test("16: ⌥Esc cancels only while the hold-to-talk right ⌥ is held")
    func optionEscDependsOnHoldKey() {
        var policy = EscCancelTapPolicy()
        let hold = EscCancelContext(isCancellable: true, holdOptionDeviceMask: HoldToTalkRecognizer.deviceRightOption)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true, rawFlags: Self.rightOptionHeld), context: hold) == .swallowAndCancel)

        var left = EscCancelTapPolicy()
        #expect(left.decide(EscKeyEvent(isKeyDown: true, rawFlags: Self.leftOptionHeld), context: hold) == .pass)

        var otherPreset = EscCancelTapPolicy()
        let noHold = EscCancelContext(isCancellable: true, holdOptionDeviceMask: 0)
        #expect(otherPreset.decide(EscKeyEvent(isKeyDown: true, rawFlags: Self.rightOptionHeld), context: noHold) == .pass)
        let leftHold = EscCancelContext(isCancellable: true, holdOptionDeviceMask: HoldToTalkRecognizer.deviceLeftOption)
        #expect(left.decide(EscKeyEvent(isKeyDown: true, rawFlags: Self.leftOptionHeld), context: leftHold) == .swallowAndCancel)
    }

    @Test("17: magic-tagged Esc, meeting, own UI, not cancellable, other keys, unpaired keyUp → pass")
    func passCases() {
        var policy = EscCancelTapPolicy()
        #expect(policy.decide(EscKeyEvent(isKeyDown: true, userData: InjectionTag.magic), context: cancellable) == .pass)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true), context: EscCancelContext(isCancellable: true, meetingActive: true)) == .pass)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true), context: EscCancelContext(isCancellable: true, isOwnUIActive: true)) == .pass)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true), context: EscCancelContext(isCancellable: false)) == .pass)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true, keyCode: Int64(kVK_ANSI_A)), context: cancellable) == .pass)
        #expect(policy.decide(EscKeyEvent(isKeyDown: false), context: cancellable) == .pass)
        #expect(!policy.swallowedDownPending)
    }

    @Test("18: autorepeat keyDown after a swallowed Esc is swallowed without a second cancel")
    func autorepeatSwallowedOnce() {
        var policy = EscCancelTapPolicy()
        #expect(policy.decide(EscKeyEvent(isKeyDown: true), context: cancellable) == .swallowAndCancel)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true, isAutorepeat: true), context: cancellable) == .swallow)
        // Even once the session is no longer cancellable, the repeat + keyUp stay paired.
        let idle = EscCancelContext(isCancellable: false)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true, isAutorepeat: true), context: idle) == .swallow)
        #expect(policy.decide(EscKeyEvent(isKeyDown: false), context: idle) == .swallow)
    }

    @Test("19: while the Esc tap is armed the hotkey tap ignores Esc (no intervention, no gesture reset)")
    func hotkeyTapIgnoresEscWhileArmed() {
        let manager = HotkeyManager()
        manager.debugConfigureForTesting(preset: .optionDoubleTap, isRecordingProvider: { true })
        var interventions = 0
        manager.isProvisionalActiveProvider = { true }
        manager.onUserIntervention = { interventions += 1 }
        manager.isEscapeInterceptActive = true
        manager.debugSimulateNonModifierKey(keyCode: Int64(kVK_Escape))
        #expect(interventions == 0)
        manager.debugSimulateNonModifierKey(keyCode: Int64(kVK_ANSI_A))
        #expect(interventions == 1)
        manager.isEscapeInterceptActive = false
        manager.debugSimulateNonModifierKey(keyCode: Int64(kVK_Escape))
        #expect(interventions == 2)   // tap disarmed: Esc is an ordinary key again
    }

    @Test("Q1 × Esc: Esc during a hold cancels and the following right-⌥ release sends no stop")
    @MainActor
    func holdToTalkEscape() {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        var sessionActive = false
        manager.debugConfigureForTesting(preset: .rightOptionHold, isRecordingProvider: { sessionActive }) {
            actions.append($0)
            if case .startListening = $0 { sessionActive = true }
        }
        let down = UInt64(NSEvent.ModifierFlags.option.rawValue) | 0x40
        let t = ProcessInfo.processInfo.systemUptime
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: down, now: t)
        #expect(actions == [.startListening(.followPreference)])

        // The Esc event itself carries the right-⌥ device bit → the tap swallows and cancels.
        var policy = EscCancelTapPolicy()
        let context = EscCancelContext(isCancellable: true, holdOptionDeviceMask: HoldToTalkRecognizer.deviceRightOption)
        #expect(policy.decide(EscKeyEvent(isKeyDown: true, rawFlags: down), context: context) == .swallowAndCancel)
        manager.noteHoldToTalkEscapeCancelled()
        sessionActive = false

        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: 0x100, now: t + 0.8)
        #expect(actions == [.startListening(.followPreference)])   // no .stopListening
    }
}

// MARK: - 插入目标判定（用例 31）

@Suite("InsertionTargetGuard")
struct InsertionTargetGuardTests {
    private let a = InsertionTarget(pid: 100, bundleId: "com.tencent.xinWeChat", displayName: "微信")
    private let b = InsertionTarget(pid: 200, bundleId: "com.apple.Safari", displayName: "Safari")

    @Test("Same pid → allow; different pid → reject(targetChanged)")
    func pidComparison() {
        #expect(InsertionTargetGuard.decide(bound: a, current: a, secureInput: .off) == .allow)
        #expect(InsertionTargetGuard.decide(bound: a, current: b, secureInput: .off)
                == .reject(.targetChanged(from: a, to: b)))
    }

    @Test("bound or current unreadable → allow")
    func nilAllows() {
        #expect(InsertionTargetGuard.decide(bound: nil, current: b, secureInput: .off) == .allow)
        #expect(InsertionTargetGuard.decide(bound: a, current: nil, secureInput: .off) == .allow)
    }

    @Test("Secure Input held by the target (or holder unknown) → reject; held by another app → normal rules")
    func secureInput() {
        #expect(InsertionTargetGuard.decide(bound: a, current: a, secureInput: SecureInputState(isActive: true, holderPID: nil))
                == .reject(.secureInput))
        #expect(InsertionTargetGuard.decide(bound: a, current: a, secureInput: SecureInputState(isActive: true, holderPID: 100))
                == .reject(.secureInput))
        #expect(InsertionTargetGuard.decide(bound: a, current: a, secureInput: SecureInputState(isActive: true, holderPID: 999))
                == .allow)
        #expect(InsertionTargetGuard.decide(bound: nil, current: nil, secureInput: SecureInputState(isActive: true, holderPID: nil))
                == .reject(.secureInput))
    }

    @Test("Auto-send target match (C5): unreadable front allows; inserted-but-unknown target blocks; different pids block")
    func autoSendMatch() {
        #expect(!AppState.autoSendTargetMatches(lastInsertedPID: nil, currentPID: 5))
        #expect(AppState.autoSendTargetMatches(lastInsertedPID: nil, currentPID: nil))
        #expect(AppState.autoSendTargetMatches(lastInsertedPID: 5, currentPID: nil))
        #expect(AppState.autoSendTargetMatches(lastInsertedPID: 5, currentPID: 5))
        #expect(!AppState.autoSendTargetMatches(lastInsertedPID: 5, currentPID: 6))
    }

    @Test("Card wording: target changed / Secure Input / typed prefix / K ≥ 2 header / truncation")
    func cardWording() {
        let item = InsertFallbackItem(text: "x", reason: .targetChanged(from: a, to: b))
        #expect(item.title == "这段没有粘贴到「Safari」")
        #expect(item.subtitle == "说这段时在「微信」，为免粘错位置，没有自动粘贴")
        let secure = InsertFallbackItem(text: "y", reason: .secureInput)
        #expect(secure.title == "安全输入已开启，没有粘贴")
        let typed = InsertFallbackItem(text: "z", reason: .targetChanged(from: a, to: b), typedPrefixChars: 3)
        #expect(typed.subtitle.hasPrefix("前 3 字已输入到「微信」"))
        let header = InsertFallbackStore.header(for: [item, secure])
        #expect(header.title == "2 段没有插入")
        #expect(header.subtitle == "最近一段：" + secure.subtitle)
        #expect(InsertFallbackItem.truncatedName("一二三四五六七八九十一二三") == "一二三四五六七八九十一二…")
        #expect(InsertFallbackStore.combinedText([item, secure]) == "xy")
    }
}

// MARK: - 兜底卡片计时与存储（用例 40 的纯函数部分）

@Suite("Fallback card timer / store")
struct FallbackCardModelTests {
    @Test("20 s expiry; hover pauses; a new item restarts the countdown")
    func timer() {
        var timer = FallbackCardTimer(now: 100)
        #expect(!timer.isExpired(now: 119.9))
        #expect(timer.isExpired(now: 120))
        timer.restart(now: 110)
        timer.pause(now: 115)            // 15 s left, frozen
        #expect(timer.remaining(now: 200) == 15)
        #expect(!timer.isExpired(now: 500))
        timer.resume(now: 500)
        #expect(!timer.isExpired(now: 514.9))
        #expect(timer.isExpired(now: 515))
        timer.restart(now: 515)
        #expect(timer.remaining(now: 515) == FallbackCardTimer.lifetime)
    }

    @Test("Items accumulate; closing keeps them for the menu; at most 20 recent")
    func store() {
        var store = InsertFallbackStore()
        let one = InsertFallbackItem(text: "一", reason: .secureInput)
        let two = InsertFallbackItem(text: "二", reason: .secureInput)
        store.append(one)
        store.append(two)
        #expect(store.batch == [one, two])
        store.closeBatch()
        #expect(store.batch.isEmpty)
        #expect(store.recent == [one, two])
        store.reopenAll()
        #expect(store.batch == [one, two])
        for i in 0..<30 { store.append(InsertFallbackItem(text: "\(i)", reason: .secureInput)) }
        #expect(store.recent.count == InsertFallbackStore.maxRecent)
        #expect(store.recent.last?.text == "29")
    }
}

// MARK: - 账本增量

@Suite("TranscriptionLedger withheld / discardOutstanding")
@MainActor
struct LedgerWithheldTests {
    @Test("sent → withheld refreshes recentSuccessAt, is not a success, counts as transcribed")
    func withheld() {
        let ledger = TranscriptionLedger()
        let id = ledger.openSegment(route: .standard, now: 1)
        ledger.markSent(id, now: 1)
        ledger.markWithheld(id, chars: 7, now: 5)
        let snap = ledger.snapshot
        #expect(snap.withheld == 1)
        #expect(snap.success == 0)
        #expect(snap.inFlight == 0)
        #expect(snap.recentSuccessAt == 5)
        #expect(ledger.transcribedSegmentCount == 1)
        // withheld is terminal.
        ledger.markSuccess(id, chars: 7)
        #expect(ledger.snapshot.success == 0)
        #expect(LedgerSegmentState.canTransition(from: .sent, to: .withheld(chars: 1)))
        #expect(!LedgerSegmentState.canTransition(from: .withheld(chars: 1), to: .success(chars: 1)))
    }

    @Test("discardOutstanding: captured / sent / retryable failures → discarded; terminal states untouched")
    func discardOutstanding() {
        let ledger = TranscriptionLedger()
        let captured = ledger.openSegment(route: .standard)
        let sent = ledger.openSegment(route: .standard); ledger.markSent(sent)
        let retrying = ledger.openSegment(route: .standard); ledger.markSent(retrying)
        ledger.markFailed(retrying, reason: "net", retryable: true)
        let terminal = ledger.openSegment(route: .standard); ledger.markSent(terminal)
        ledger.markFailed(terminal, reason: "auth", retryable: false)
        let ok = ledger.openSegment(route: .standard); ledger.markSent(ok); ledger.markSuccess(ok, chars: 3)
        let empty = ledger.openSegment(route: .standard); ledger.markSent(empty); ledger.markEmpty(empty)
        _ = captured
        #expect(ledger.discardOutstanding() == 3)
        let snap = ledger.snapshot
        #expect(snap.discarded == 3)
        #expect(snap.inFlight == 0 && snap.retrying == 0)
        #expect(snap.failed == 1 && snap.success == 1 && snap.empty == 1)
        #expect(ledger.discardOutstanding() == 0)
    }
}

// MARK: - 暂定区撤回（K=64）

@Suite("ProvisionalTextController.retractProvisional")
@MainActor
struct ProvisionalRetractTests {
    final class Sink: ProvisionalKeystrokeSink, @unchecked Sendable {
        private let lock = NSLock()
        private var storedBackspaces = 0
        private var storedTyped = ""
        func backspace(_ count: Int) { lock.withLock { storedBackspaces += count } }
        func type(_ text: String) { lock.withLock { storedTyped += text } }
        var backspaces: Int { lock.withLock { storedBackspaces } }
        var typed: String { lock.withLock { storedTyped } }
    }

    @Test("Short provisional is backspaced away; > 64 chars or canCorrect == false is left alone")
    func retract() {
        let queue = DispatchQueue(label: "test.retract")
        let sink = Sink()
        let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
        controller.updateProvisional(to: "你好👋🏽")
        #expect(controller.retractProvisional())
        queue.sync {}
        #expect(sink.backspaces == 3)        // graphemes
        #expect(controller.provisional.isEmpty)

        let long = String(repeating: "长", count: 70)
        controller.updateProvisional(to: long)
        #expect(!controller.retractProvisional())
        #expect(controller.provisional == long)

        let short = ProvisionalTextController(insertionQueue: queue, sink: sink)
        short.updateProvisional(to: "嗯")
        short.canCorrect = false
        #expect(!short.retractProvisional())
        #expect(ProvisionalTextController.canRetract(provisional: String(repeating: "a", count: 64), canCorrect: true))
        #expect(!ProvisionalTextController.canRetract(provisional: String(repeating: "a", count: 65), canCorrect: true))
    }
}

// MARK: - 剪贴板条件还原（用例 41–42）

final class FakePasteboard: PasteboardAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: String?
    private var count = 0
    private var storedWrites: [String] = []

    init(initial: String?) { contents = initial }

    var changeCount: Int { lock.withLock { count } }
    func readString() -> String? { lock.withLock { contents } }
    @discardableResult
    func writeString(_ string: String) -> Int {
        lock.withLock {
            contents = string
            count += 1
            storedWrites.append(string)
            return count
        }
    }
    var writes: [String] { lock.withLock { storedWrites } }
    var current: String? { lock.withLock { contents } }
}

@Suite("Clipboard conditional restore")
struct ClipboardRestoreTests {
    @Test("shouldRestore: only with a previous value and an unchanged change count")
    func policy() {
        #expect(ClipboardRestorePolicy.shouldRestore(previous: "old", ourChangeCount: 4, currentChangeCount: 4))
        #expect(!ClipboardRestorePolicy.shouldRestore(previous: "old", ourChangeCount: 4, currentChangeCount: 5))
        #expect(!ClipboardRestorePolicy.shouldRestore(previous: nil, ourChangeCount: 4, currentChangeCount: 4))
        #expect(ClipboardRestorePolicy.shouldRestore(ours: 2, current: 2))
        #expect(!ClipboardRestorePolicy.shouldRestore(ours: 2, current: 3))
    }

    @Test("Nobody touched the clipboard → the user's value is restored after ⌘V")
    func restoresWhenUntouched() {
        let pb = FakePasteboard(initial: "用户原内容")
        var pasted: [String?] = []
        TextInserter.insertText("转写", pasteboard: pb, postPaste: { pasted.append(pb.readString()) },
                                sleep: { _ in }, pressReturn: {})
        #expect(pasted == ["转写"])
        #expect(pb.current == "用户原内容")
        #expect(pb.writes == ["转写", "用户原内容"])
    }

    @Test("An external copy inside the 300 ms window wins: no restore")
    func externalWriteSkipsRestore() {
        let pb = FakePasteboard(initial: "用户原内容")
        TextInserter.insertText("转写", pasteboard: pb, postPaste: { pb.writeString("卡片复制") },
                                sleep: { _ in }, pressReturn: {})
        #expect(pb.current == "卡片复制")
        #expect(pb.writes == ["转写", "卡片复制"])
    }

    @Test("Empty previous clipboard → nothing restored; Return does not change the decision")
    func nilPreviousAndReturn() {
        let pb = FakePasteboard(initial: nil)
        var returns = 0
        TextInserter.insertText("转写", shouldPressReturnAfterInsert: true, pasteboard: pb, postPaste: {},
                                sleep: { _ in }, pressReturn: { returns += 1 })
        #expect(pb.writes == ["转写"])
        #expect(returns == 1)
    }

    @Test("42: two inserts in a row — the second reads the user's original clipboard")
    func consecutiveInserts() {
        let pb = FakePasteboard(initial: "原剪贴板")
        var readsBeforeWrite: [String?] = []
        for text in ["第一段", "第二段"] {
            readsBeforeWrite.append(pb.readString())
            TextInserter.insertText(text, pasteboard: pb, postPaste: {}, sleep: { _ in }, pressReturn: {})
        }
        #expect(readsBeforeWrite == ["原剪贴板", "原剪贴板"])
        #expect(pb.current == "原剪贴板")
    }
}
