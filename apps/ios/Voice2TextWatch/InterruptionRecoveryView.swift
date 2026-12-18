#if os(watchOS)
import SwiftUI

/// Calm, honest recovery surface shown after a hard interruption (call / alarm / Siri / generic).
///
/// The interrupted take is ALREADY sealed + enqueued (R2) before this screen appears, so this view
/// NEVER claims a resume — the audio session was torn down and cannot be reliably continued. It is a
/// benign "we saved it" message (accent, NOT recordRed), never auto-dismisses, and offers exactly two
/// actions: 新建录音 (→ re-choose channel + start fresh) / 完成 (→ home). The two buttons are the ONLY
/// way to clear `hasUnacknowledgedInterruption` (§9.7).
struct InterruptionRecoveryView: View {
    @Environment(WatchAppRouter.self) private var router

    /// Saved duration drives the copy. nil/0 = sub-minimum take that produced no outbox item.
    let savedDuration: TimeInterval

    private var cause: WatchInterruptionCause { router.lastInterruptionCause }
    private var wasSaved: Bool { savedDuration > 0 }

    var body: some View {
        ScrollView {                                     // large-Dynamic-Type safety
            VStack(spacing: 10) {

                Image(systemName: glyphName)
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(WatchTheme.accent)  // benign accent, NOT recordRed
                    .accessibilityHidden(true)

                Text("录音被打断")
                    .font(.headline)
                    .foregroundStyle(WatchTheme.primaryText)
                    .multilineTextAlignment(.center)

                Text(causeLine)
                    .font(.caption2)
                    .foregroundStyle(WatchTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)

                if wasSaved {
                    Text("已保存 \(timeString(savedDuration)) · 待同步")
                        .font(.caption)
                        .foregroundStyle(WatchTheme.primaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                } else {
                    // Sub-minimum take: nothing saved. Honest, no false "待同步".
                    Text("时长过短，未保存")
                        .font(.caption)
                        .foregroundStyle(WatchTheme.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }

                Spacer(minLength: 8)

                VStack(spacing: 8) {
                    Button {
                        // Re-pick the channel rather than auto-arming the mic right after an
                        // interruption (calmer; the user may want the other channel). Lands on
                        // channel selection where a deliberate tap starts the next take.
                        router.acknowledgeInterruptionAndReturnHome()
                    } label: {
                        Label("新建录音", systemImage: "mic.fill")
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WatchTheme.accent)
                    .accessibilityLabel("新建录音")
                    .accessibilityHint("回到频道选择，重新开始一段新录音")

                    Button {
                        router.acknowledgeInterruptionAndReturnHome()
                    } label: {
                        Label("完成", systemImage: "checkmark")
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(WatchTheme.secondaryText)
                    .accessibilityLabel("完成")
                    .accessibilityHint(wasSaved
                        ? "返回首页，这段已保存稍后同步到 iPhone"
                        : "返回首页")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
        .containerBackground(WatchTheme.background.gradient, for: .navigation)
        .navigationTitle("已中断")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)             // leave only via the two actions (§9.7)
        .onAppear {
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    // MARK: Copy

    private var glyphName: String {
        switch cause {
        case .incomingCall: return "phone.down.fill"
        case .alarm:        return "alarm"
        case .siri:         return "mic.slash.fill"
        case .generic:      return "exclamationmark.circle"
        }
    }

    /// Honest cause line. Generic when AVAudioSession couldn't classify the interruption.
    private var causeLine: String {
        switch cause {
        case .incomingCall: return "因来电中断"
        case .alarm:        return "因闹钟中断"
        case .siri:         return "因 Siri 中断"
        case .generic:      return "被系统打断"
        }
    }

    private var announcement: String {
        let head = "录音被打断，\(causeLine)。"
        if wasSaved { return head + "已保存 \(spokenTime(savedDuration))，待同步。" }
        return head + "时长过短，未保存。"
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = max(0, Int(t)); return String(format: "%02d:%02d", s / 60, s % 60)
    }
    private func spokenTime(_ t: TimeInterval) -> String {
        let s = max(0, Int(t)); let m = s / 60, sec = s % 60
        return m > 0 ? "\(m) 分 \(sec) 秒" : "\(sec) 秒"
    }
}

#Preview {
    NavigationStack {
        InterruptionRecoveryView(savedDuration: 134)
            .environment(WatchAppRouter())
    }
}
#endif
