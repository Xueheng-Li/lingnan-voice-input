//  IntentBridge.swift
//  Voice2TextWatch — R4 cold-launch-safe relay between AppIntents perform() and the SwiftUI
//  WatchAppRouter.
//
//  WHY A SINGLETON (not @Dependency / not the router directly):
//  On a cold launch the system may run `OpenCaptureIntent.perform()` BEFORE SwiftUI has built the
//  WindowGroup and instantiated `@State private var router`. Reaching for the router from inside
//  perform() would mean either a second router instance (navigation goes nowhere visible) or a
//  nil/crash. The bridge decouples "a request happened" (durable, owned by a singleton that always
//  exists) from "the router consumes it" (whenever the scene is ready). This mirrors Apple's
//  canonical `navigationModel` App-Intents pattern, with the bridge standing in for the app's shared
//  navigation model so the request survives the cold-launch race.

#if os(watchOS)
import Foundation
import Observation

/// Cold-launch-safe relay. ALWAYS exists (no SwiftUI dependency), so `perform()` can record a
/// request even during a cold launch before the scene/router are built. The App observes the
/// `pendingChannelSelection` flag and drains it the moment the router is ready (foreground) or when
/// the scene becomes active (cold launch).
///
/// Concurrency: `request(_:)` is @MainActor (perform() is @MainActor too, so no hop). The App reads
/// the flag only on the MainActor (onChange / onAppear / scenePhase are all main). No locking needed.
///
/// Idempotency: a single Bool flag (not a queue) collapses repeated Action-Button mashes into one
/// navigation — exactly what we want (never double-navigate).
@MainActor
@Observable
final class IntentBridge {
    static let shared = IntentBridge()
    private init() {}

    /// What an Action-Button / Siri intent asked the app to do. R4 has exactly one case; future
    /// power-user intents (see stub in WatchActionIntent.swift) add cases here without touching the
    /// drain wiring.
    enum Request: Equatable {
        case channelSelection                   // OpenCaptureIntent → presentChannelSelection()
        // R4+ (stub, do NOT implement): case startVoiceMemo / case startMeeting → selectChannelAndRecord(_:)
    }

    /// true = an Action-Button/Siri "open to channel selection" request is pending. Set by
    /// `request(_:)`; cleared by the App after it drives the router. A single idempotent Bool —
    /// N rapid presses collapse to one pending request.
    private(set) var pendingChannelSelection: Bool = false

    /// Called from `AppIntent.perform()`. Records the request (last-write-wins; idempotent for
    /// repeats). Never touches the router — that is the App's job once the scene is live.
    func request(_ req: Request) {
        switch req {
        case .channelSelection:
            pendingChannelSelection = true
        }
    }

    /// Drain hook the App calls whenever the router is known-ready (onAppear / scenePhase .active /
    /// onChange-of-pending). Read-then-clear: applies the pending request to the router, then clears
    /// the flag so a second call (e.g. onAppear THEN .active) is a no-op. No-op if nothing pending.
    ///
    /// The read-and-clear is atomic on the MainActor (we capture, clear, then act), so two observation
    /// points firing back-to-back can never both consume the same request.
    func drain(router: WatchAppRouter) {
        guard pendingChannelSelection else { return }
        pendingChannelSelection = false
        #if os(watchOS)
        // Single side effect: the router's recording-aware hook decides the landing screen
        // (not recording → .channelSelection; recording in flight → .recording). The bridge never
        // branches on isRecording itself — all that logic stays in presentChannelSelection().
        router.presentChannelSelection()
        // case .startVoiceMemo: router.selectChannelAndRecord(.voiceMemo)   // §4 stub
        // case .startMeeting:   router.selectChannelAndRecord(.meeting)     // §4 stub
        #endif
    }
}
#endif
