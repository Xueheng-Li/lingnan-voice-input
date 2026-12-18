#if os(watchOS)
import SwiftUI

/// Design tokens for the watch app. watchOS is always dark — true-black background
/// so OLED blends with the bezel. Do not gate on `colorScheme`.
enum WatchTheme {
    static let background    = Color.black                       // true black, OLED bezel-blend
    static let accent        = Color.orange                      // matches system mic indicator (9.7)
    static let primaryText   = Color.white
    static let secondaryText = Color.white.opacity(0.6)          // standby/caption lines
    static let cardCaption    = Color.white.opacity(0.7)         // channel-card subcaptions (daylight floor, R3 N1)
    static let recordingTint = Color.orange                      // R3 recording state

    // MARK: - R3 flow tokens (channel selection / recording confirm / pending)

    /// Destructive "停止" button red — one notch softer than pure red, not harsh on OLED.
    static let recordRed         = Color(red: 0.92, green: 0.26, blue: 0.21)

    /// Primary channel (语音备忘) button fill — OPAQUE warm orange-tinted surface.
    /// MUST stay opaque: a translucent fill composited over a not-yet-resolved
    /// `.containerBackground` gradient renders dark/illegible on first paint (R3 M1).
    /// This RGB approximates the intended bright `orange@0.22`-over-black look, but
    /// deterministically — independent of compositing/animation timing.
    static let channelPrimaryBG   = Color(red: 0.34, green: 0.20, blue: 0.05)
    /// Secondary channel (会议录音) button fill — OPAQUE neutral glass grey
    /// (approximates white@0.10 over black), weaker than primary but timing-independent.
    static let channelSecondaryBG = Color(red: 0.16, green: 0.16, blue: 0.17)
    /// Shared 1pt hairline stroke for both channel buttons (edge readability on black).
    static let channelStroke      = Color.white.opacity(0.14)

    /// 待同步 chip fill (OPAQUE orange-tinted surface) + text (= accent).
    /// Opaque so the chip reads as a real surface on first paint (R3 N2).
    static let chipBG            = Color(red: 0.30, green: 0.17, blue: 0.04)
    static let chipText          = Color.orange

    /// Recording pulse dot (= accent, echoes the system orange mic indicator).
    static let recordDot         = Color.orange

    /// Muted secondary surface (pendingStatus detail rows).
    static let surfaceMuted      = Color.white.opacity(0.06)
}
#endif
