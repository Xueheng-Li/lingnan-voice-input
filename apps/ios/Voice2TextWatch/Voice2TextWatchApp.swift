#if os(watchOS)
import SwiftUI

@main
struct Voice2TextWatchApp: App {

    /// Shared navigation router (R1: stays on `.standby`; R3 drives screens).
    @State private var router = WatchAppRouter()

    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Activate WatchConnectivity at watch app launch (mirror of the iPhone side).
        WatchConnectivityManager.shared.activate()
        // Flush any backlog persisted across launches. Activation is async; the guard inside
        // flushOutbox defers until activated (the real first flush runs in activationDidComplete).
        // Gated on os(watchOS): the watch app target is also compiled for iOS when embedded in the
        // host app, where the watch-only transfer glue does not exist.
        #if os(watchOS)
        // R8: adopt/clean any crash-mid-record orphan in Recordings/ (no sidecar, never enqueued)
        // BEFORE the flush, so a recovered orphan is part of the very first flush. Runs once at launch
        // when the recorder is .idle, so it can never race an active take.
        WatchOutbox.shared.salvageOrphanRecordings()
        WatchConnectivityManager.shared.flushOutbox()
        #endif

        #if DEBUG
        // Screenshot/verification seam (R8): force a screen via launch env so reviewers can capture
        // states that are otherwise hardware-triggered. No effect unless the env var is set.
        let env = ProcessInfo.processInfo.environment
        if let forced = env["R8_FORCE_SCREEN"] {
            let r = router
            MainActor.assumeIsolated {
                switch forced {
                case "interrupted":
                    let dur = Double(env["R8_FORCE_DURATION"] ?? "134") ?? 134
                    r._simulateInterruption(savedDuration: dur, cause: .incomingCall)
                case "pending_waiting":
                    WatchConnectivityManager.shared.transferState.pendingCount = 3
                    r.screen = .pendingStatus
                default:
                    break
                }
            }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(router)
                #if os(watchOS)
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    reconcile()
                }
                .onAppear { reconcile() }   // first foreground / launch lands on the real home
                // R4: drain any Action-Button / Siri request the moment it arrives while we're live
                // (covers the case where perform() sets the flag AFTER onAppear/scenePhase already
                // ran). Idempotent with reconcile() via the bridge's read-then-clear.
                .onChange(of: IntentBridge.shared.pendingChannelSelection) { _, isPending in
                    guard isPending else { return }
                    IntentBridge.shared.drain(router: router)
                }
                #endif
        }
    }

    #if os(watchOS)
    /// Navigation must mirror the recorder (the audio source of truth, which may have kept running
    /// while backgrounded). Re-derive `screen` from `recorder.isRecording` on every foreground, and
    /// drain any deferred transfers so the pending count is fresh.
    @MainActor
    private func reconcile() {
        // R4: drain a queued Action-Button request FIRST so it sets the intended screen, THEN let
        // reconcileOnForeground normalize against the recorder. Order matters: both agree on the
        // recording case (→ .recording), so draining first is convergent and never fights reconcile.
        // Doing this in the SAME @MainActor pass as reconcile, AFTER router-ready and BEFORE the first
        // frame, means SwiftUI's first diff already sees the correct screen — no .standby flash.
        IntentBridge.shared.drain(router: router)
        router.reconcileOnForeground()
        WatchConnectivityManager.shared.flushOutbox()
    }
    #endif
}
#endif
