import Foundation

/// Q1「按住右 ⌥ 说话，短按切换」的纯状态机（值类型、无 I/O、时间由调用方注入，可单测）。
///
/// - 右 ⌥ 按下立即开录（不等阈值）；按住 ≥ `holdThreshold` 后松开 = 停止；
/// - 短按（< 阈值）松开 = 锁定继续录，再干净地按放一次右 ⌥ 停止；
/// - 阈值内混入其他键 / 修饰键 = 用户在打组合键 → `.cancelListening(.chord)`（静默作废）；
/// - 停止后起 `cooldown` 冷却，冷却内的按下被吞到松开为止。
///
/// 动作表见 design_interaction.md §5.3（行号注释对应表中 # 列）。
struct HoldToTalkRecognizer: Equatable {
    static let holdThreshold: TimeInterval = 0.35
    static let cooldown: TimeInterval = 0.4

    enum Input: Equatable {
        /// 右 ⌥ 按下。`otherModsHeld`：按下瞬间已按住 ⌘ / ⌃ / ⇧ / 左 ⌥。
        case rightOptionDown(otherModsHeld: Bool)
        case rightOptionUp
        /// ⌘ / ⌃ / ⇧ / 左 ⌥ 的按下边沿。
        case otherModifierDown
        /// 非修饰键 keyDown（自家注入事件已在入口按 magic 过滤）。
        case nonModifierKey
        /// Esc 拦截器已发出取消（第二段接入）。
        case escapeCancelled
    }

    enum Phase: Equatable {
        case idle
        case pressing(downAt: TimeInterval)
        case locked
        case lockedPressing(contaminated: Bool)
        /// Swallow everything until the right ⌥ is released. `armsCooldown`: the release starts a new
        /// cooldown (chord abort / Esc); a press swallowed BY the cooldown or by held modifiers does not
        /// extend it.
        case awaitingRelease(armsCooldown: Bool)
    }

    private(set) var phase: Phase = .idle
    private(set) var cooldownUntil: TimeInterval = 0

    /// 锁定录音中（短按后、或锁定后正按着右 ⌥）。胶囊据此显示锁形图标。
    var isLocked: Bool {
        switch phase {
        case .locked, .lockedPressing: return true
        default: return false
        }
    }

    mutating func reset() {
        phase = .idle
        cooldownUntil = 0
    }

    /// 处理一个输入事件。`sessionActive`：当前是否有听写会话（含启动中 / 收尾中）。
    mutating func handle(_ input: Input, now: TimeInterval, sessionActive: Bool) -> HotkeyAction? {
        switch phase {
        case .idle:
            return handleIdle(input, now: now, sessionActive: sessionActive)

        case .pressing(let downAt):
            let held = now - downAt
            switch input {
            case .rightOptionUp:
                if held >= Self.holdThreshold {            // #5
                    finish(now: now)
                    return .stopListening
                }
                phase = .locked                             // #6
                return nil
            case .nonModifierKey, .otherModifierDown:
                if held < Self.holdThreshold {             // #7
                    phase = .awaitingRelease(armsCooldown: true)
                    return .cancelListening(.chord)
                }
                return nil                                  // #8
            case .escapeCancelled:                          // #9
                phase = .awaitingRelease(armsCooldown: true)
                return nil
            case .rightOptionDown:
                return nil
            }

        case .locked:
            switch input {
            case .rightOptionDown(let otherModsHeld):
                if !sessionActive {                         // #10
                    phase = .idle
                    return handleIdle(input, now: now, sessionActive: false)
                }
                phase = .lockedPressing(contaminated: otherModsHeld)   // #11 / #12
                return nil
            case .escapeCancelled:                          // #13
                finish(now: now)
                return nil
            case .rightOptionUp, .nonModifierKey, .otherModifierDown:
                return nil
            }

        case .lockedPressing(let contaminated):
            switch input {
            case .nonModifierKey, .otherModifierDown:      // #14
                phase = .lockedPressing(contaminated: true)
                return nil
            case .rightOptionUp:
                if contaminated {                           // #16
                    phase = .locked
                    return nil
                }
                finish(now: now)                            // #15
                return .stopListening
            case .escapeCancelled:                          // #9
                phase = .awaitingRelease(armsCooldown: true)
                return nil
            case .rightOptionDown:
                return nil
            }

        case .awaitingRelease(let armsCooldown):
            if input == .rightOptionUp {                    // #17
                if armsCooldown {
                    finish(now: now)
                } else {
                    phase = .idle
                }
            }
            return nil
        }
    }

    private mutating func handleIdle(_ input: Input, now: TimeInterval, sessionActive: Bool) -> HotkeyAction? {
        guard case .rightOptionDown(let otherModsHeld) = input else { return nil }
        if now < cooldownUntil || otherModsHeld {          // #1 / #2
            phase = .awaitingRelease(armsCooldown: false)
            return nil
        }
        if sessionActive {                                  // #3
            phase = .lockedPressing(contaminated: false)
            return nil
        }
        phase = .pressing(downAt: now)                      // #4
        return .startListening(.followPreference)
    }

    private mutating func finish(now: TimeInterval) {
        phase = .idle
        cooldownUntil = now + Self.cooldown
    }

    // MARK: - flagsChanged → Input（纯函数，tap 与 local monitor 共用）

    /// NX_DEVICE*KEYMASK：设备相关的左右修饰键位（CGEventFlags / NSEvent.modifierFlags 原始值低位）。
    static let deviceLeftControl: UInt64 = 0x0000_0001
    static let deviceLeftShift: UInt64 = 0x0000_0002
    static let deviceRightShift: UInt64 = 0x0000_0004
    static let deviceLeftCommand: UInt64 = 0x0000_0008
    static let deviceRightCommand: UInt64 = 0x0000_0010
    static let deviceLeftOption: UInt64 = 0x0000_0020
    static let deviceRightOption: UInt64 = 0x0000_0040
    static let deviceRightControl: UInt64 = 0x0000_2000

    static let otherModifierDeviceMask: UInt64 = deviceLeftControl | deviceLeftShift | deviceRightShift
        | deviceLeftCommand | deviceRightCommand | deviceLeftOption | deviceRightControl

    /// 修饰键 keyCode → 对应设备位（右 ⌥ 除外的其余修饰键）。
    private static let otherModifierBitByKeyCode: [Int64: UInt64] = [
        59: deviceLeftControl,    // kVK_Control
        62: deviceRightControl,   // kVK_RightControl
        56: deviceLeftShift,      // kVK_Shift
        60: deviceRightShift,     // kVK_RightShift
        55: deviceLeftCommand,    // kVK_Command
        54: deviceRightCommand,   // kVK_RightCommand
        58: deviceLeftOption      // kVK_Option
    ]

    static let rightOptionKeyCode: Int64 = 61   // kVK_RightOption

    /// 把一次 flagsChanged 转成识别器输入。其他修饰键只报「按下」边沿；松开、Caps Lock、Fn 等返回 nil。
    static func input(forFlagsChangedKeyCode keyCode: Int64, rawFlags: UInt64) -> Input? {
        if keyCode == rightOptionKeyCode {
            if rawFlags & deviceRightOption != 0 {
                return .rightOptionDown(otherModsHeld: rawFlags & otherModifierDeviceMask != 0)
            }
            return .rightOptionUp
        }
        if let bit = otherModifierBitByKeyCode[keyCode], rawFlags & bit != 0 {
            return .otherModifierDown
        }
        return nil
    }
}
