import Foundation
import AppKit
import Carbon.HIToolbox
import Testing
@testable import Voice2Text

/// Q1「按住右 ⌥ 说话，短按切换」：纯状态机 + HotkeyManager 接线（design_interaction §5、§7 用例 1–13）。
@Suite("Hold-to-talk recognizer")
@MainActor
struct HoldToTalkRecognizerTests {
    private typealias R = HoldToTalkRecognizer

    private static let down = R.Input.rightOptionDown(otherModsHeld: false)

    // MARK: - 纯状态机

    @Test("Long hold: down starts immediately, release after 0.5 s stops")
    func longHoldStartsAndStops() {
        var r = R()
        #expect(r.handle(Self.down, now: 10, sessionActive: false) == .startListening(.followPreference))
        #expect(r.handle(.rightOptionUp, now: 10.5, sessionActive: true) == .stopListening)
        #expect(r.phase == .idle)
    }

    @Test("Short press locks; a second clean press-release stops")
    func shortPressLocksThenSecondPressStops() {
        var r = R()
        #expect(r.handle(Self.down, now: 10, sessionActive: false) == .startListening(.followPreference))
        #expect(r.handle(.rightOptionUp, now: 10.2, sessionActive: true) == nil)
        #expect(r.phase == .locked)
        #expect(r.isLocked)
        #expect(r.handle(Self.down, now: 12, sessionActive: true) == nil)
        #expect(r.handle(.rightOptionUp, now: 12.1, sessionActive: true) == .stopListening)
        #expect(r.phase == .idle)
        #expect(!r.isLocked)
    }

    @Test("Threshold boundary: 0.349 s locks, 0.350 s stops")
    func thresholdBoundary() {
        var a = R()
        _ = a.handle(Self.down, now: 0, sessionActive: false)
        #expect(a.handle(.rightOptionUp, now: 0.349, sessionActive: true) == nil)
        #expect(a.phase == .locked)

        var b = R()
        _ = b.handle(Self.down, now: 0, sessionActive: false)
        #expect(b.handle(.rightOptionUp, now: 0.35, sessionActive: true) == .stopListening)
    }

    @Test("Any key or other modifier within the threshold aborts the chord silently")
    func chordWithinThresholdCancels() {
        for contaminant in [R.Input.nonModifierKey, R.Input.otherModifierDown] {
            var r = R()
            _ = r.handle(Self.down, now: 0, sessionActive: false)
            #expect(r.handle(contaminant, now: 0.1, sessionActive: true) == .cancelListening(.chord))
            #expect(r.phase == .awaitingRelease(armsCooldown: true))
            #expect(r.handle(.rightOptionUp, now: 0.2, sessionActive: true) == nil)
            #expect(r.phase == .idle)
        }
    }

    @Test("A key after the threshold is typing while dictating: release still stops")
    func keyAfterThresholdDoesNotCancel() {
        var r = R()
        _ = r.handle(Self.down, now: 0, sessionActive: false)
        #expect(r.handle(.nonModifierKey, now: 0.6, sessionActive: true) == nil)
        #expect(r.handle(.rightOptionUp, now: 1.0, sessionActive: true) == .stopListening)
    }

    @Test("Down while ⌘ / ⌃ already held never starts")
    func downWithOtherModifiersHeldIsIgnored() {
        var r = R()
        #expect(r.handle(.rightOptionDown(otherModsHeld: true), now: 0, sessionActive: false) == nil)
        #expect(r.phase == .awaitingRelease(armsCooldown: false))
        #expect(r.handle(.rightOptionUp, now: 0.5, sessionActive: false) == nil)
    }

    @Test("Cooldown: a press within 0.4 s after stop is swallowed; after it, starts again")
    func cooldownAfterStop() {
        var r = R()
        _ = r.handle(Self.down, now: 0, sessionActive: false)
        #expect(r.handle(.rightOptionUp, now: 1.0, sessionActive: true) == .stopListening)
        #expect(r.handle(Self.down, now: 1.3, sessionActive: false) == nil)
        #expect(r.handle(.rightOptionUp, now: 1.35, sessionActive: false) == nil)
        #expect(r.handle(Self.down, now: 1.5, sessionActive: false) == .startListening(.followPreference))
    }

    @Test("Locked: a press-release mixed with another key does not stop")
    func lockedContaminatedReleaseKeepsLock() {
        var r = R()
        _ = r.handle(Self.down, now: 0, sessionActive: false)
        _ = r.handle(.rightOptionUp, now: 0.1, sessionActive: true)
        #expect(r.handle(Self.down, now: 2, sessionActive: true) == nil)
        #expect(r.handle(.nonModifierKey, now: 2.05, sessionActive: true) == nil)
        #expect(r.handle(.rightOptionUp, now: 2.1, sessionActive: true) == nil)
        #expect(r.phase == .locked)
        // ⌘ already held at the press also contaminates
        #expect(r.handle(.rightOptionDown(otherModsHeld: true), now: 3, sessionActive: true) == nil)
        #expect(r.handle(.rightOptionUp, now: 3.1, sessionActive: true) == nil)
        #expect(r.phase == .locked)
    }

    @Test("Session ended elsewhere while locked: next press starts a new session")
    func lockedAfterExternalStopRestarts() {
        var r = R()
        _ = r.handle(Self.down, now: 0, sessionActive: false)
        _ = r.handle(.rightOptionUp, now: 0.1, sessionActive: true)
        #expect(r.handle(Self.down, now: 5, sessionActive: false) == .startListening(.followPreference))
        #expect(r.phase == .pressing(downAt: 5))
    }

    @Test("Idle press while a session is already active acts as the stop key")
    func idlePressWithActiveSessionStops() {
        var r = R()
        #expect(r.handle(Self.down, now: 0, sessionActive: true) == nil)
        #expect(r.phase == .lockedPressing(contaminated: false))
        #expect(r.handle(.rightOptionUp, now: 0.1, sessionActive: true) == .stopListening)
    }

    @Test("Esc cancel: release afterwards does nothing and starts the cooldown; reset clears everything")
    func escapeCancelAndReset() {
        var r = R()
        _ = r.handle(Self.down, now: 0, sessionActive: false)
        #expect(r.handle(.escapeCancelled, now: 0.5, sessionActive: true) == nil)
        #expect(r.handle(.rightOptionUp, now: 0.6, sessionActive: false) == nil)
        #expect(r.phase == .idle)
        #expect(r.cooldownUntil == 1.0)

        var locked = R()
        _ = locked.handle(Self.down, now: 0, sessionActive: false)
        _ = locked.handle(.rightOptionUp, now: 0.1, sessionActive: true)
        _ = locked.handle(.escapeCancelled, now: 1, sessionActive: true)
        #expect(locked.phase == .idle)
        #expect(locked.handle(Self.down, now: 1.2, sessionActive: false) == nil)   // cooldown

        locked.reset()
        #expect(locked.phase == .idle)
        #expect(locked.cooldownUntil == 0)
        #expect(locked.handle(Self.down, now: 1.3, sessionActive: false) == .startListening(.followPreference))
    }

    // MARK: - flagsChanged 映射

    @Test("flagsChanged mapping uses device-dependent bits (right vs left ⌥)")
    func flagsMapping() {
        let option = UInt64(NSEvent.ModifierFlags.option.rawValue)
        #expect(R.input(forFlagsChangedKeyCode: 61, rawFlags: option | 0x40) == .rightOptionDown(otherModsHeld: false))
        #expect(R.input(forFlagsChangedKeyCode: 61, rawFlags: option | 0x40 | 0x08) == .rightOptionDown(otherModsHeld: true))
        // Left ⌥ already held when the right one goes down → contaminated press.
        #expect(R.input(forFlagsChangedKeyCode: 61, rawFlags: option | 0x40 | 0x20) == .rightOptionDown(otherModsHeld: true))
        // Right ⌥ released while left ⌥ is still held: `.option` stays set, the device bit decides.
        #expect(R.input(forFlagsChangedKeyCode: 61, rawFlags: option | 0x20) == .rightOptionUp)
        #expect(R.input(forFlagsChangedKeyCode: 58, rawFlags: option | 0x20) == .otherModifierDown)
        #expect(R.input(forFlagsChangedKeyCode: 55, rawFlags: 0x08) == .otherModifierDown)
        #expect(R.input(forFlagsChangedKeyCode: 55, rawFlags: 0) == nil)   // ⌘ release ignored
        #expect(R.input(forFlagsChangedKeyCode: 57, rawFlags: 0x10000) == nil)   // Caps Lock ignored
    }

    // MARK: - HotkeyManager 接线（独立实例，不碰 shared）

    private static let rightOptionDownFlags = UInt64(NSEvent.ModifierFlags.option.rawValue) | 0x40
    private static let allUpFlags: UInt64 = 0x100

    @Test("HotkeyManager: hold preset fires start on press and is not blocked by the 0.4 s suppression")
    func managerHoldPresetNoSuppression() {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        var sessionActive = false
        manager.debugConfigureForTesting(preset: .rightOptionHold, isRecordingProvider: { sessionActive }) {
            actions.append($0)
            if case .startListening = $0 { sessionActive = true }
            if $0 == .stopListening { sessionActive = false }
        }
        let t = ProcessInfo.processInfo.systemUptime
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.rightOptionDownFlags, now: t)
        #expect(actions == [.startListening(.followPreference)])
        // Release 0.1 s later is processed (locks) — `fireAction` would have suppressed it for 0.4 s.
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.allUpFlags, now: t + 0.1)
        #expect(manager.isHoldToTalkLocked)
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.rightOptionDownFlags, now: t + 1)
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.allUpFlags, now: t + 1.1)
        #expect(actions == [.startListening(.followPreference), .stopListening])
    }

    @Test("HotkeyManager: a key typed within the hold threshold aborts as a chord")
    func managerChordAbort() {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .rightOptionHold, isRecordingProvider: { false }) { actions.append($0) }
        // Real systemUptime here: the non-modifier path reads the clock itself.
        manager.debugSimulateHoldToTalkFlags(
            keyCode: 61, rawFlags: Self.rightOptionDownFlags, now: ProcessInfo.processInfo.systemUptime
        )
        manager.debugSimulateNonModifierKey()
        #expect(actions == [.startListening(.followPreference), .cancelListening(.chord)])
    }

    @Test("Mutual exclusion: ⌥ double / triple taps do nothing under the hold preset")
    func doubleTapIgnoredUnderHoldPreset() {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .rightOptionHold, isRecordingProvider: { false }) { actions.append($0) }
        manager.debugSimulatePrimaryModifierTap()
        manager.debugSimulatePrimaryModifierTap()
        manager.debugSimulatePrimaryModifierTap()
        manager.debugFirePendingMultiTapWindow()
        // Left ⌥ press / release under the hold preset only feeds "other modifier", never a start.
        let t = ProcessInfo.processInfo.systemUptime
        manager.debugSimulateHoldToTalkFlags(keyCode: 58, rawFlags: UInt64(NSEvent.ModifierFlags.option.rawValue) | 0x20, now: t)
        manager.debugSimulateHoldToTalkFlags(keyCode: 58, rawFlags: Self.allUpFlags, now: t + 0.05)
        #expect(actions.isEmpty)
    }

    @Test("Mutual exclusion: double-tap never emits hold-to-talk actions")
    func holdIgnoredUnderDoubleTapPreset() {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .optionDoubleTap, isRecordingProvider: { false }) { actions.append($0) }
        let t = ProcessInfo.processInfo.systemUptime
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.rightOptionDownFlags, now: t)
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.allUpFlags, now: t + 0.6)
        manager.debugFirePendingMultiTapWindow()
        #expect(actions.isEmpty)
        #expect(!manager.isHoldToTalkLocked)
    }

    @Test("Switching preset resets the recognizer")
    func presetChangeResets() {
        let manager = HotkeyManager()
        manager.debugConfigureForTesting(preset: .rightOptionHold, isRecordingProvider: { false }, onAction: nil)
        let t = ProcessInfo.processInfo.systemUptime
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.rightOptionDownFlags, now: t)
        manager.debugSimulateHoldToTalkFlags(keyCode: 61, rawFlags: Self.allUpFlags, now: t + 0.1)
        #expect(manager.isHoldToTalkLocked)
        manager.debugConfigureForTesting(preset: .rightOptionHold, isRecordingProvider: { false }, onAction: nil)
        #expect(!manager.isHoldToTalkLocked)
    }

    @Test("The default preset is left Option, and legacy presets keep their behavior")
    func presetCopy() {
        #expect(HotkeyPreset.defaultPreset == .leftOptionLongPress)
        #expect(HotkeyPreset.allCases.first == .defaultPreset)
        #expect(HotkeyPreset.rightOptionHold.menuTitle == "按住右 ⌥ 说话（短按切换）")
        #expect(HotkeyPreset.rightOptionHold.currentMenuTitle == "当前：按住右 ⌥ 说话")
        #expect(HotkeyPreset.rightOptionHold.menuHint(isRecording: false, isLLMConfigured: true)
            == "热键：按住右 ⌥ 说话，松开结束；短按右 ⌥ 持续录音")
        #expect(HotkeyPreset.rightOptionHold.menuHint(isRecording: true, isLLMConfigured: true, holdToTalkLocked: false)
            == "录音中：松开右 ⌥ 结束")
        #expect(HotkeyPreset.rightOptionHold.menuHint(isRecording: true, isLLMConfigured: true, holdToTalkLocked: true)
            == "录音中：再按一次右 ⌥ 结束")
        #expect(HotkeyPreset.optionDoubleTap.menuHint(isRecording: true, isLLMConfigured: true) == "录音中：单击 ⌥ 结束")
        #expect(HotkeyPreset(rawValue: "rightOptionHold") == .rightOptionHold)
        #expect(!HotkeyPreset.rightOptionHold.isDoubleTap)
        #expect(!HotkeyPreset.rightOptionHold.supportsSessionSpecificAIMode)
    }
}

@Suite("Long Option shortcut")
@MainActor
struct LongOptionShortcutTests {
    private let option = UInt64(NSEvent.ModifierFlags.option.rawValue)

    private func flags(_ manager: HotkeyManager, _ key: Int64, _ raw: UInt64) {
        manager.debugSimulateHoldToTalkFlags(keyCode: key, rawFlags: raw, now: 0)
    }

    @Test("Either Option starts once at the deadline and stops on its own release", arguments: [false, true])
    func cleanHold(left: Bool) throws {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .optionLongPress) { actions.append($0) }
        let key: Int64 = left ? 58 : 61
        let mask: UInt64 = left ? 0x20 : 0x40
        let other: Int64 = left ? 61 : 58
        flags(manager, key, option | mask)
        let id = try #require(manager.debugPendingLongOptionID)
        flags(manager, key, option | mask)
        #expect(actions.isEmpty)
        manager.debugFireLongOptionDeadline(id)
        manager.debugFireLongOptionDeadline(id)
        #expect(actions == [.startLongOptionPress(id)])
        #expect(manager.longOptionMask(for: id) == mask)
        flags(manager, other, option | 0x60)
        flags(manager, key, option | (0x60 ^ mask))
        flags(manager, other, 0)
        #expect(actions == [.startLongOptionPress(id), .endLongOptionPress(id)])
        #expect(!manager.isHoldToTalkLocked)
    }

    @Test("Left-only shortcut ignores right Option, short taps and overlapping presses")
    func leftOnly() throws {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .leftOptionLongPress) { actions.append($0) }
        let left = option | 0x20
        let right = option | 0x40
        let both = option | 0x60

        flags(manager, 61, right)
        #expect(manager.debugPendingLongOptionID == nil)
        flags(manager, 58, both)
        flags(manager, 61, left)
        #expect(manager.debugPendingLongOptionID == nil)
        flags(manager, 58, 0)
        flags(manager, 58, left)
        let short = try #require(manager.debugPendingLongOptionID)
        flags(manager, 58, 0)
        manager.debugFireLongOptionDeadline(short)
        flags(manager, 58, left)
        let overlap = try #require(manager.debugPendingLongOptionID)
        flags(manager, 61, both)
        flags(manager, 61, left)
        manager.debugFireLongOptionDeadline(overlap)
        flags(manager, 58, 0)
        #expect(actions.isEmpty)

        flags(manager, 58, left)
        let owned = try #require(manager.debugPendingLongOptionID)
        manager.debugFireLongOptionDeadline(owned)
        flags(manager, 61, both)
        flags(manager, 61, left)
        #expect(actions == [.startLongOptionPress(owned)])
        flags(manager, 58, 0)
        #expect(actions == [.startLongOptionPress(owned), .endLongOptionPress(owned)])
    }

    @Test("Short taps, shortcuts, busy sessions, and stale deadlines cannot start recording")
    func suppressedHolds() throws {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        var busy = false
        manager.debugConfigureForTesting(preset: .optionLongPress, isRecordingProvider: { busy }) { actions.append($0) }
        let left = option | 0x20
        flags(manager, 58, left)
        let short = try #require(manager.debugPendingLongOptionID)
        flags(manager, 58, 0)
        flags(manager, 58, left)
        let contaminated = try #require(manager.debugPendingLongOptionID)
        manager.debugFireLongOptionDeadline(short)
        flags(manager, 61, option | 0x60)
        manager.debugFireLongOptionDeadline(contaminated)
        flags(manager, 61, left)
        flags(manager, 58, 0)
        flags(manager, 58, left | UInt64(NSEvent.ModifierFlags.command.rawValue))
        #expect(manager.debugPendingLongOptionID == nil)
        flags(manager, 58, 0)
        flags(manager, 58, left)
        let occupied = try #require(manager.debugPendingLongOptionID)
        busy = true
        manager.debugFireLongOptionDeadline(occupied)
        flags(manager, 58, 0)
        flags(manager, 58, left)
        #expect(manager.debugPendingLongOptionID == nil)
        flags(manager, 58, 0)
        busy = false
        flags(manager, 58, left)
        let chord = try #require(manager.debugPendingLongOptionID)
        manager.debugSimulateNonModifierKey()
        manager.debugFireLongOptionDeadline(chord)
        #expect(actions.isEmpty)
    }

    @Test("Listener teardown ends an owned hold, Esc and reconfiguration discard stale edges")
    func invalidation() throws {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .optionLongPress) { actions.append($0) }
        flags(manager, 61, option | 0x40)
        let cancelled = try #require(manager.debugPendingLongOptionID)
        manager.debugFireLongOptionDeadline(cancelled)
        manager.noteHoldToTalkEscapeCancelled()
        flags(manager, 61, 0)
        #expect(actions == [.startLongOptionPress(cancelled)])
        flags(manager, 61, option | 0x40)
        let owned = try #require(manager.debugPendingLongOptionID)
        manager.debugFireLongOptionDeadline(owned)
        manager.stop()
        #expect(actions.suffix(2) == [.startLongOptionPress(owned), .endLongOptionPress(owned)])
        flags(manager, 61, option | 0x40)
        let pending = try #require(manager.debugPendingLongOptionID)
        manager.updateConfiguration(.optionDoubleTap)
        manager.debugFireLongOptionDeadline(pending)
        #expect(actions.count == 3)
    }

    @Test("Pressing Option during a mouse drag cannot arm the shortcut")
    func optionDragIsIgnored() throws {
        let manager = HotkeyManager()
        manager.debugConfigureForTesting(preset: .optionLongPress)
        let left = option | 0x20
        manager.debugSimulateHoldToTalkFlags(keyCode: 58, rawFlags: left, now: 0, mouseButtonsDown: 1)
        #expect(manager.debugPendingLongOptionID == nil)
        flags(manager, 58, 0)
        flags(manager, 58, left)
        #expect(manager.debugPendingLongOptionID != nil)
        flags(manager, 58, 0)
    }

    @Test("A watchdog tick preserves a foreground fallback hold before and after the threshold")
    func watchdogPreservesLocalHold() throws {
        let manager = HotkeyManager()
        var actions: [HotkeyAction] = []
        manager.debugConfigureForTesting(preset: .optionLongPress) { actions.append($0) }
        manager.debugStartLocalMonitoring()
        defer { manager.stop() }
        flags(manager, 58, option | 0x20)
        let id = try #require(manager.debugPendingLongOptionID)
        #expect(!manager.ensureRunning())
        manager.debugFireLongOptionDeadline(id)
        #expect(!manager.ensureRunning())
        #expect(actions == [.startLongOptionPress(id)])
        flags(manager, 58, 0)
        #expect(actions == [.startLongOptionPress(id), .endLongOptionPress(id)])
    }

    @Test("Menu hints describe the long press in both LLM configurations", arguments: [true, false])
    func menuHints(configured: Bool) {
        let preset = HotkeyPreset.optionLongPress
        #expect(preset.currentMenuTitle(isLLMConfigured: configured) == "当前：长按 ⌥ 说话")
        #expect(preset.menuHint(isRecording: false, isLLMConfigured: configured) == "热键：长按左或右 ⌥ 开始说话，松开结束")
        #expect(preset.menuHint(isRecording: true, isLLMConfigured: configured) == "录音中：松开 ⌥ 结束")
    }
}
