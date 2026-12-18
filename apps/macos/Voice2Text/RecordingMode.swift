import Foundation

/// 用户可选的会议录音模式。决定启用哪些音频流以及是否需要屏幕录制权限。
///
/// 纯逻辑类型（无 AVFoundation / ScreenCaptureKit 依赖），所以 `needsSystemAudio` /
/// `needsMicrophone` / `allowsSilentDegradeToMic` 可以在 target 内 headless 单测。
enum RecordingMode: String, CaseIterable, Sendable, Identifiable {
    case auto          // 自动：有屏幕录制权限则双路，否则降级仅麦克风（= 现有行为）
    case systemPlusMic // 系统音 + 麦克风（强制双路；缺权限则引导，不静默降级）
    case micOnly       // 仅麦克风（完全不申请/不需要屏幕录制权限）
    case systemOnly    // 仅系统音（只录对方；不混麦克风）

    var id: String { rawValue }

    /// Short label for the segmented picker. Kept ≤3 Chinese chars so all four segments fit
    /// without truncation at the window's 480pt minWidth. Full semantics live in `subtitle`.
    var title: String {
        switch self {
        case .auto:          return "自动"
        case .systemPlusMic: return "系统+麦"
        case .micOnly:       return "仅麦"
        case .systemOnly:    return "仅系统"
        }
    }

    var subtitle: String {
        switch self {
        case .auto:          return "有屏幕录制权限时录双路，否则自动改为仅麦克风。"
        case .systemPlusMic: return "同时录对方声音与你的声音（需屏幕录制权限）。"
        case .micOnly:       return "只录你的麦克风，无需屏幕录制权限。"
        case .systemOnly:    return "只录系统/对方声音，不录你的麦克风。"
        }
    }

    /// 该模式是否需要系统音流（SCStream capturesAudio）→ 需要屏幕录制权限。
    var needsSystemAudio: Bool {
        switch self {
        case .auto, .systemPlusMic, .systemOnly: return true
        case .micOnly: return false
        }
    }

    /// 该模式是否需要麦克风流。
    var needsMicrophone: Bool {
        switch self {
        case .auto, .systemPlusMic, .micOnly: return true
        case .systemOnly: return false
        }
    }

    /// 缺屏幕录制权限时，是否允许静默降级为仅麦克风继续（只有 .auto 允许）。
    var allowsSilentDegradeToMic: Bool { self == .auto }
}
