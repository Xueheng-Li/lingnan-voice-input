#if os(watchOS)
import SwiftUI

/// Thin enum-driven root: `router.screen` is the single navigation authority (NOT a NavigationStack
/// path). The recording confirm screen is a full replacement, so the user can only leave it via the
/// Stop button or the Digital Crown (no system back competing with §9.7's "no auto-return"), and R4's
/// Action Button can deterministically force `.channelSelection`. A NavigationStack wraps the switch
/// only to give each screen its title / containerBackground; navigation itself is driven by `screen`.
struct ContentView: View {
    @Environment(WatchAppRouter.self) private var router

    var body: some View {
        NavigationStack {
            Group {
                switch router.screen {
                case .standby, .channelSelection:
                    ChannelSelectionView()      // launch / Action-Button home (standby folds in)
                case .recording:
                    RecordingConfirmationView()
                case .pendingStatus:
                    PendingStatusView()
                case .interrupted(let savedDuration):       // R8
                    InterruptionRecoveryView(savedDuration: savedDuration)
                }
            }
            .animation(.smooth(duration: 0.2), value: router.screen)
        }
        .tint(WatchTheme.accent)
    }
}

#Preview {
    ContentView()
        .environment(WatchAppRouter())
}
#endif
