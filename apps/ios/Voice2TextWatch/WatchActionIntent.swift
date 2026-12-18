//  WatchActionIntent.swift
//  Voice2TextWatch — R4 Action Button / Siri entry point (feasibility §9.8).

#if os(watchOS)
import AppIntents

/// Action Button / Siri entry point. `openAppWhenRun = true` means the system LAUNCHES (or
/// foregrounds) the watch app before `perform()` runs; `perform()` then asks the `IntentBridge` to
/// drive `router.presentChannelSelection()`. The intent itself NEVER starts a recording and NEVER
/// branches on `isRecording` — it lands on the channel-selection home; the user picks a channel on
/// arrival (§9.8). When a take is already in flight, `presentChannelSelection()` shows the recording
/// confirm screen instead (§9.7 override) — that decision lives entirely in the router.
///
/// Cold-launch safe: `perform()` may run before the SwiftUI scene/router exist. It only sets a flag
/// on the bridge (MainActor); the App drains that flag once the router is ready (see IntentBridge).
struct OpenCaptureIntent: AppIntent {

    static var title: LocalizedStringResource = "开始录音"

    static var description = IntentDescription(
        "打开 Voice2Text 并进入频道选择，选择「语音备忘」或「会议录音」后开始录音。"
    )

    /// REQUIRED: foreground the app before perform(). On watchOS 10 (our deployment floor) this is the
    /// correct, non-deprecated API.
    // FIXME(watchOS11): watchOS 11+/iOS 18 soft-deprecate openAppWhenRun in favor of `supportedModes`.
    // Do NOT migrate while the deployment floor is watchOS 10 — it would raise the floor.
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        // Single side effect: queue the navigation request. NO branching, NO recording, NO direct
        // router.screen write. Idempotent; the App drains it when the router is ready (immediately if
        // foreground, on scene-active if this was a cold launch).
        IntentBridge.shared.request(.channelSelection)
        return .result()
    }
}

/// Registers OpenCaptureIntent so it auto-appears in Settings → 操作按钮 (Action Button, Ultra) and
/// in the Shortcuts app / Siri — no manual user setup. Phrases MUST contain `\(.applicationName)`
/// (App Intents requirement) so Siri disambiguates against other apps. Chinese primary + an English
/// fallback.
struct Voice2TextWatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenCaptureIntent(),
            phrases: [
                "在\(.applicationName)开始录音",
                "用\(.applicationName)录音",
                "打开\(.applicationName)录音",
                "Start recording in \(.applicationName)"   // fallback
            ],
            shortTitle: "开始录音",
            systemImageName: "mic.fill"
        )
    }
}

// MARK: - Future extension point (STUB ONLY — do NOT implement in R4)
//
// Power-user intents (§9.8 后版: 直接开始语音备忘 / 直接开始会议) hook in WITHOUT touching the
// drain wiring:
//   1. Add cases to `IntentBridge.Request`: `.startVoiceMemo`, `.startMeeting`.
//   2. Add the matching `drain(router:)` switch arms (already sketched as comments there):
//          case .startVoiceMemo: router.selectChannelAndRecord(.voiceMemo)
//          case .startMeeting:   router.selectChannelAndRecord(.meeting)
//      `router.selectChannelAndRecord(_:)` already exists (R3) and is re-entrancy/recording-safe.
//   3. Add `StartVoiceMemoIntent` / `StartMeetingIntent` structs (clones of OpenCaptureIntent
//      calling `IntentBridge.shared.request(.startVoiceMemo)` etc.).
//   4. Register the extra AppShortcuts in `Voice2TextWatchShortcuts.appShortcuts`.
// R4 ships ONLY OpenCaptureIntent.
#endif
