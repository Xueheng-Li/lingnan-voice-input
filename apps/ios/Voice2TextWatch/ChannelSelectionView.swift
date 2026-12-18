#if os(watchOS)
import SwiftUI

/// Home / Action-Button landing (feasibility §9.8): two full-width channel buttons +
/// a 待同步 chip that appears only when there is a backlog. Tapping a channel hands off to the
/// router's atomic `selectChannelAndRecord` (set channel → start → navigate).
struct ChannelSelectionView: View {
    @Environment(WatchAppRouter.self) private var router
    @ScaledMetric(relativeTo: .title3) private var glyphSize: CGFloat = 22

    private var pending: Int { WatchConnectivityManager.shared.transferState.pendingCount }
    private var syncStatus: WatchSyncStatus { WatchConnectivityManager.shared.syncStatus }

    var body: some View {
        ScrollView {                                   // large-Dynamic-Type fallback; no scroll at default
            // Pending chip pinned to the top of the content; the button stack is
            // vertically centred in the remaining height so short content reads as
            // balanced (no top-heavy cluster + dead bottom gap) on both the large
            // Ultra (49mm) and smaller (42/46mm) screens. Spacers collapse first
            // under large Dynamic Type, letting the buttons grow and the ScrollView
            // take over — no clipping.
            VStack(spacing: 0) {

                if syncStatus != .synced {
                    PendingChip(status: syncStatus, count: pending) {
                        router.showPending()
                    }
                    .padding(.bottom, 6)

                    // First-run guidance: only when there's a real backlog that has never been
                    // delivered. Self-destructs forever after the first successful transfer.
                    if syncStatus == .needsFirstLaunch {
                        FirstLaunchBanner()
                            .padding(.bottom, 6)
                    }
                }

                // Equal-weight top/bottom flexible spacers split the leftover height
                // evenly, centring the button stack in the area below the chip. They
                // collapse to their 6pt floor first under large Dynamic Type so the
                // buttons can grow and the ScrollView scrolls — no clipping.
                Spacer(minLength: 6)
                    .frame(maxHeight: .infinity)

                VStack(spacing: 10) {
                    ChannelButton(
                        title: "语音备忘",
                        subtitle: nil,
                        systemImage: "waveform",
                        style: .primary,
                        glyphSize: glyphSize
                    ) {
                        router.selectChannelAndRecord(.voiceMemo)
                    }
                    .accessibilityLabel("语音备忘")
                    .accessibilityHint("点两下开始录制一段语音备忘")

                    ChannelButton(
                        title: "会议录音",
                        subtitle: nil,
                        systemImage: "person.wave.2.fill",
                        style: .secondary,
                        glyphSize: glyphSize
                    ) {
                        router.selectChannelAndRecord(.meeting)
                    }
                    .accessibilityLabel("会议录音")
                    .accessibilityHint("点两下开始录制一段会议")

                    if let err = router.lastStartError {
                        Text(startErrorText(err))
                            .font(.caption2)
                            .foregroundStyle(WatchTheme.recordRed)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 6)
                            .padding(.top, 2)
                            .accessibilityLabel(startErrorText(err))
                    }
                }

                Spacer(minLength: 6)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 0)
            .containerRelativeFrame(.vertical)        // fill the visible height so the Spacers can balance the stack
        }
        .containerBackground(WatchTheme.background.gradient, for: .navigation)
        .navigationTitle("Voice2Text")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func startErrorText(_ err: WatchRecordingError) -> String {
        switch err {
        case .permissionDenied:
            return "需要麦克风权限，请在 iPhone 的 Watch App 中开启"
        case .sessionActivationFailed, .recorderFailed:
            return "录音启动失败，请重试"
        case .interrupted:
            return "录音被打断，已保存上一段"
        }
    }
}

// MARK: - Channel button

private enum ChannelStyle { case primary, secondary }

private struct ChannelButton: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let style: ChannelStyle
    let glyphSize: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: glyphSize, weight: .semibold))
                    .foregroundStyle(glyphColor)
                    .frame(width: glyphSize + 6)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(WatchTheme.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(WatchTheme.cardCaption)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bgColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(WatchTheme.channelStroke, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var bgColor: Color {
        style == .primary ? WatchTheme.channelPrimaryBG : WatchTheme.channelSecondaryBG
    }
    private var glyphColor: Color {
        // Primary glyph is WHITE (not orange): the opaque warm-orange primary fill (R3 M1)
        // would mud out an orange glyph; white separates cleanly. Orange accent identity is
        // carried by the fill itself. Secondary keeps its calm blue glyph.
        style == .primary ? WatchTheme.primaryText : Color(red: 0.40, green: 0.78, blue: 0.90)
    }
}

#Preview {
    ChannelSelectionView()
        .environment(WatchAppRouter())
}
#endif
