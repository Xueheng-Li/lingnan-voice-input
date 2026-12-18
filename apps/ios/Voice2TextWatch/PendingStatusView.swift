#if os(watchOS)
import SwiftUI

/// 待同步 chip shown on the home screen when there is a backlog. Tappable → opens `PendingStatusView`.
/// Binds to `WatchSyncStatus` so copy/icon stay consistent with the detail screen and stay honest
/// (e.g. it does NOT show the active "circlepath" spinner when nothing is actually transferring).
/// Hidden entirely when `.synced`.
struct PendingChip: View {
    let status: WatchSyncStatus
    let count: Int
    let action: () -> Void

    var body: some View {
        if status == .synced {
            EmptyView()                          // no chip when nothing is pending
        } else {
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: iconName)
                        .font(.caption2)
                        .accessibilityHidden(true)
                    Text(chipText)
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(WatchTheme.chipText)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(WatchTheme.chipBG, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(voiceOverLabel)
            .accessibilityHint("点两下查看同步状态")
        }
    }

    private var iconName: String {
        switch status {
        case .synced:           return "checkmark.circle.fill"
        case .syncing:          return "arrow.triangle.2.circlepath"
        case .waitingForPhone:  return "clock.arrow.circlepath"
        case .needsFirstLaunch: return "iphone"
        }
    }
    private var chipText: String {
        switch status {
        case .synced:           return ""
        case .syncing:          return "同步中 \(count) 条"
        case .waitingForPhone:  return "待同步 \(count) 条"
        case .needsFirstLaunch: return "待同步 \(count) 条"
        }
    }
    private var voiceOverLabel: String {
        switch status {
        case .synced:           return ""
        case .syncing:          return "同步中 \(count) 条"
        case .waitingForPhone:  return "待同步 \(count) 条，iPhone 未连接"
        case .needsFirstLaunch: return "待同步 \(count) 条，需在 iPhone 打开一次"
        }
    }
}

/// First-run hint: only when there's a real backlog that has never been delivered. Self-destructs
/// forever once `hasEverDelivered` flips true (after the first successful transfer). No dismiss
/// button — that would let the user dismiss before actually opening the phone, defeating the purpose.
struct FirstLaunchBanner: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "iphone")
                .font(.caption2)
                .accessibilityHidden(true)
            Text("请在 iPhone 打开 Voice2Text 一次")
                .font(.caption2)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.leading)
        }
        .foregroundStyle(WatchTheme.secondaryText)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(WatchTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("请在 iPhone 打开 Voice2Text 一次以接收录音")
    }
}

/// Pending-sync detail. Connection-aware, honest per-state copy. Observes `syncStatus` (anchored on
/// `transferState.pendingCount`); if the backlog drains to `.synced` while open, shows 「已全部同步」
/// rather than auto-popping (§9.7 no auto-return).
struct PendingStatusView: View {
    @Environment(WatchAppRouter.self) private var router
    private var count: Int { WatchConnectivityManager.shared.transferState.pendingCount }
    private var status: WatchSyncStatus { WatchConnectivityManager.shared.syncStatus }

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(iconTint)
                    .accessibilityHidden(true)

                Text(titleText)
                    .font(.headline)
                    .foregroundStyle(WatchTheme.primaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)

                if let sub = subtitleText {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(WatchTheme.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }

                Button("返回") {
                    router.returnToChannelSelection()
                }
                .font(.caption)
                .tint(WatchTheme.accent)
                .padding(.top, 4)
                .accessibilityLabel("返回")
                .accessibilityHint("回到频道选择页")
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .containerBackground(WatchTheme.background.gradient, for: .navigation)
        .navigationTitle("同步")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var iconName: String {
        switch status {
        case .synced:           return "checkmark.circle.fill"
        case .syncing:          return "arrow.triangle.2.circlepath"
        case .waitingForPhone:  return "clock.arrow.circlepath"
        case .needsFirstLaunch: return "iphone"
        }
    }
    private var iconTint: Color {
        status == .synced ? .green : WatchTheme.accent
    }
    private var titleText: String {
        switch status {
        case .synced:           return "已全部同步"
        case .syncing:          return "同步中 \(count) 条"
        case .waitingForPhone:  return "待同步 \(count) 条"
        case .needsFirstLaunch: return "待 iPhone 接收 \(count) 条"
        }
    }
    private var subtitleText: String? {
        switch status {
        case .synced:           return nil
        case .syncing:          return "正在发送到 iPhone…"
        case .waitingForPhone:  return "iPhone 未连接，已保存，连接后自动同步"
        case .needsFirstLaunch: return "请在 iPhone 打开 Voice2Text 一次以接收录音"
        }
    }
}

#Preview {
    PendingStatusView()
        .environment(WatchAppRouter())
}
#endif
