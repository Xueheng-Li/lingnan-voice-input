#if os(watchOS)
import SwiftUI

/// All screens the watch app will host across rounds. R1 only ever shows `.standby`.
enum WatchScreen: Equatable {
    case standby            // R1 placeholder (current)
    case channelSelection   // R3 — two buttons: 语音备忘 / 会议录音 (9.8)
    case recording          // R3 — low-key "正在录音" confirm screen (9.7)
    case pendingStatus      // R3 — N items queued/transferring back to iPhone
    case interrupted(savedDuration: TimeInterval)   // R8 — calm/honest interruption recovery surface
}

/// Failure / interruption reasons for the recording machine. `.interrupted` carries `wasFinalized`
/// so R3/R8 can distinguish a saved partial (call cut us off but the audio is in the outbox) from a
/// nothing-to-save case. Errors are non-sticky — a fresh `beginRecording()` clears them.
enum WatchRecordingError: Equatable {
    case permissionDenied
    case sessionActivationFailed
    case recorderFailed
    case interrupted(wasFinalized: Bool)
}

/// The recording state machine the router mirrors for R3 UI. The *recorder*
/// (`WatchAudioRecorder`) owns the real audio state; the router owns this phase mirror and the
/// channel selection. `elapsed`/`isRecording` for binding come straight off the recorder.
enum WatchRecordingState: Equatable {
    case idle
    case requestingPermission
    case recording
    case stopping
    case finalizing
    case enqueued(captureId: UUID)
    case error(WatchRecordingError)

    /// A new `beginRecording()` is only serviced from a resting state — guards double-start and
    /// stop-then-immediately-start (the latter is dropped until the previous take reaches `.idle`).
    var isStartable: Bool {
        switch self {
        case .idle, .error: return true
        default:            return false
        }
    }
}

@Observable
final class WatchAppRouter {
    /// Current top screen. R1 stays on `.standby`.
    var screen: WatchScreen = .standby

    /// Set true when launch came from the Action Button OpenCaptureIntent (9.8).
    var launchedFromActionButton: Bool = false

    /// Channel for the NEXT recording. Snapshotted into the recorder at `beginRecording()`; changing
    /// it mid-record never affects the in-flight capture (race rule §5.2). Default per feasibility 0.3.
    var selectedChannel: WatchCaptureChannel = .voiceMemo

    /// Read-only phase mirror of the recorder. The router never lets anyone mutate it directly;
    /// it transitions only through `beginRecording()`/`stopRecording()`/the interruption hook.
    private(set) var recordingState: WatchRecordingState = .idle

    /// UI-only convenience (NOT part of the recording machine): set when a start attempt failed so
    /// `ChannelSelectionView` can render a calm inline error. Cleared on next start / on leaving home.
    private(set) var lastStartError: WatchRecordingError?

    // MARK: - Interruption recovery (R8)

    /// Saved duration (seconds) of the most-recent hard-interrupted take, for the recovery copy.
    /// 0 = sub-minimum take that produced NO outbox item (UI then shows "时长过短，未保存").
    private(set) var lastInterruptionSavedDuration: TimeInterval = 0

    /// Best-effort classified cause of the most-recent interruption, for honest copy. `.generic` default.
    private(set) var lastInterruptionCause: WatchInterruptionCause = .generic

    /// One-shot "the user has not yet seen / acknowledged this interruption" flag. Set true exactly
    /// once inside the `onInterruption` hook; cleared ONLY by the recovery-screen buttons (both go
    /// through `acknowledgeInterruptionAndReturnHome`, re-picking a channel rather than auto-arming). Drives
    /// `reconcileOnForeground` to surface the recovery screen when the interruption happened while
    /// backgrounded. NOT persisted to disk — the durable truth is the outbox item + pending count;
    /// after a kill+relaunch the user sees 待同步 N 条, which is sufficient (§9.7 honest-not-naggy).
    private(set) var hasUnacknowledgedInterruption: Bool = false

    #if os(watchOS)
    init() {
        // Bridge a hard interruption that sealed a take into the state machine.
        // CRITICAL (R2 loss-safety): an interrupted take must be ENQUEUED to the durable outbox
        // exactly like a user stop — otherwise the sealed WAV orphans in Recordings/ and is lost.
        // We snapshot identity in the recorder (before finalizeStop clears it) and re-run the same
        // enqueue logic here, THEN flip to .error(.interrupted). Full resume is deferred to R8.
        WatchAudioRecorder.shared.onInterruption = { [weak self] url, captureId, channel, recordedAt, duration, wasFinalized, cause in
            guard let self else { return }
            if wasFinalized, FileManager.default.fileExists(atPath: url.path) {
                let meta = WatchCaptureMetadata(captureId: captureId,
                                                channel: channel,
                                                recordedAt: recordedAt,
                                                durationSeconds: duration)
                WatchConnectivityManager.shared.enqueueCapture(fileURL: url, metadata: meta)
            } else {
                // Sub-minimum take → no item reaches the outbox; clean up the orphan Recordings/ file.
                try? FileManager.default.removeItem(at: url)
            }
            self.recordingState = .error(.interrupted(wasFinalized: wasFinalized))
            // R8: surface the calm/honest recovery state. The enqueue already happened above (once);
            // this is purely UI acknowledgment — it performs NO enqueue/transfer work. The recorder's
            // interruption observer delivers on `.main` (queue: .main), so we are already on the main
            // thread → assumeIsolated is safe and avoids an async hop that could flash a stale screen.
            MainActor.assumeIsolated {
                self.surfaceInterruptionRecovery(savedDuration: wasFinalized ? duration : 0, cause: cause)
            }
        }
    }

    /// R8: stamp the recovery state from a sealed interruption and route to the recovery screen.
    /// `onInterruption` fires on `.main`/MainActor, so writing `screen` here is safe.
    @MainActor
    private func surfaceInterruptionRecovery(savedDuration: TimeInterval, cause: WatchInterruptionCause) {
        lastInterruptionSavedDuration = savedDuration
        lastInterruptionCause = cause
        hasUnacknowledgedInterruption = true
        screen = .interrupted(savedDuration: savedDuration)
    }
    #else
    init() {}
    #endif

    // MARK: - Recording machine (R2 core; R3 builds UI on top)

    #if os(watchOS)
    /// Start a recording for `selectedChannel`. Cheap, silent re-entrancy guard (the Action Button
    /// can be mashed): drops the call unless we're in a startable (`.idle`/`.error`) state.
    @MainActor
    func beginRecording() {
        guard recordingState.isStartable else { return }
        let channel = selectedChannel   // snapshot at start
        let known = WatchAudioRecorder.currentMicPermission()
        recordingState = (known == .undetermined) ? .requestingPermission : .recording
        do {
            let url = try WatchAudioRecorder.shared.start(channel: channel)
            recordingState = .recording
            // R2: arm the progressive chunk sealer (NO-OP unless watchProgressiveChunkingEnabled).
            // Passive byte-range reader of `url`; never touches the recorder/session.
            if let captureId = WatchAudioRecorder.shared.activeCaptureId {
                WatchProgressiveChunker.shared.armIfEnabled(
                    captureId: captureId, channel: channel, recordedAt: Date(), fileURL: url)
            }
        } catch {
            switch error {
            case WatchAudioRecorderError.microphoneDenied:
                recordingState = .error(.permissionDenied)
            case WatchAudioRecorderError.sessionConfigFailed:
                recordingState = .error(.sessionActivationFailed)
            default:
                recordingState = .error(.recorderFailed)
            }
        }
    }

    /// Normal user stop → stopping → finalizing → enqueued → idle. Too-short takes are discarded
    /// (no outbox item, no pending bump) and return to `.idle` rather than `.error`.
    @MainActor
    func stopRecording() {
        guard recordingState == .recording,
              let captureId = WatchAudioRecorder.shared.activeCaptureId else { return }
        let channel = WatchAudioRecorder.shared.activeChannel
        let started = Date().addingTimeInterval(-WatchAudioRecorder.shared.elapsed)
        recordingState = .stopping
        // R2: stop the progressive sealer BEFORE finalize (it only reads the file; no recorder touch).
        // Seal the remaining tail as the FINAL chunk so a chunked capture can finalize on the iPhone.
        WatchProgressiveChunker.shared.sealFinalTailIfArmed()
        WatchProgressiveChunker.shared.disarm()
        do {
            let (url, duration) = try WatchAudioRecorder.shared.stop()
            recordingState = .finalizing
            // Min-duration discard: accidental tap → no item ever reaches the outbox.
            guard duration >= WatchAudioRecorder.minimumDuration,
                  FileManager.default.fileExists(atPath: url.path) else {
                try? FileManager.default.removeItem(at: url)
                recordingState = .idle
                return
            }
            // The single FULL file stays the authority/fallback (seq == nil → single-file ingest path).
            // If chunks already minted the meeting on the iPhone, this full file is deduped by captureId;
            // if no chunk ever delivered (phone unreachable during recording), it mints normally.
            let meta = WatchCaptureMetadata(captureId: captureId,
                                            channel: channel,
                                            recordedAt: started,
                                            durationSeconds: duration)
            WatchConnectivityManager.shared.enqueueCapture(fileURL: url, metadata: meta)
            recordingState = .enqueued(captureId: captureId)
            recordingState = .idle   // recorder is reusable; pending count now reflects the item
        } catch {
            recordingState = .error(.recorderFailed)
        }
    }

    /// Pause the in-flight take. Recorder-driven; router stays in `.recording`, screen stays
    /// `.recording`. Pure delegate — no screen write, no enqueue (§9.7: paused screen stays put).
    /// Idempotent: no-ops if already paused.
    @MainActor
    func pauseRecording() {
        guard recordingState == .recording,
              WatchAudioRecorder.shared.isRecording,
              !WatchAudioRecorder.shared.isPaused else { return }
        WatchAudioRecorder.shared.pause()
    }

    /// Resume the paused take (appends to the SAME capture/file — no re-mint). Router/screen unchanged.
    /// Idempotent: no-ops if not paused.
    @MainActor
    func resumeRecording() {
        guard recordingState == .recording,
              WatchAudioRecorder.shared.isPaused else { return }
        WatchAudioRecorder.shared.resume()
    }
    #endif

    // MARK: - R3 navigation (UI calls these; all `screen` writes funnel through the router)

    #if os(watchOS)
    /// The ONE place that orders the R2 start contract (set channel → start → navigate). A mashed
    /// channel button can't even churn `selectedChannel`: a pre-guard drops the call unless we're in
    /// a startable state. Navigates to `.recording` ONLY when the start actually succeeded (or is
    /// awaiting the mic prompt, where the recorder IS already capturing); on failure we STAY on the
    /// channel screen and surface `lastStartError` (no blank recording screen with a frozen 00:00).
    @MainActor
    func selectChannelAndRecord(_ channel: WatchCaptureChannel) {
        guard recordingState.isStartable else { return }   // mirror of R2 §2.1, before mutating state
        lastStartError = nil
        selectedChannel = channel        // R2 contract: channel set BEFORE start (snapshotted in begin)
        beginRecording()                 // throws are caught inside → .recording or .error(...)
        switch recordingState {
        case .recording, .requestingPermission:
            screen = .recording          // navigate only on a successful / in-progress start
        case .error(let err):
            lastStartError = err         // stay on .channelSelection; show inline error
        default:
            break
        }
    }

    /// Stop button → finalize+enqueue (R2, synchronous) → return home. Stop is the ONLY place the
    /// recorder is stopped; never called from a lifecycle hook (no-auto-return invariant).
    @MainActor
    func stopAndReturnHome() {
        stopRecording()                  // R2: stopping → finalizing → enqueue/discard → .idle
        screen = .channelSelection       // synchronous in R2, so the swap is deterministic
    }

    /// Chip → pending detail.
    @MainActor
    func showPending() { screen = .pendingStatus }

    /// pendingStatus Back → home.
    @MainActor
    func returnToChannelSelection() {
        lastStartError = nil
        screen = .channelSelection
    }

    // MARK: - Interruption recovery acknowledgment (R8)

    /// Acknowledge the interruption and return home (channel selection). The saved partial is
    /// already in the outbox and counts toward 待同步 — ack is a UI acknowledgment, not a data op.
    @MainActor
    func acknowledgeInterruptionAndReturnHome() {
        clearInterruptionFlag()
        screen = .channelSelection
    }

    /// Single owner of clearing the unacknowledged-interruption flag. `recordingState` stays
    /// `.error(.interrupted)`: it is non-sticky and the next `beginRecording()` clears it via the
    /// machine's own start path, so we do NOT force it here.
    @MainActor
    private func clearInterruptionFlag() {
        hasUnacknowledgedInterruption = false
        lastInterruptionSavedDuration = 0
        lastInterruptionCause = .generic
    }

    #if DEBUG
    /// Test/preview seam: drive the recovery state machine without a real AVAudioSession interruption.
    /// Mirrors what `onInterruption` does for the UI surface (does NOT enqueue — enqueue is the
    /// recorder/outbox's job and is exercised separately).
    @MainActor
    func _simulateInterruption(savedDuration: TimeInterval, cause: WatchInterruptionCause = .generic) {
        recordingState = .error(.interrupted(wasFinalized: savedDuration > 0))
        surfaceInterruptionRecovery(savedDuration: savedDuration, cause: cause)
    }
    #endif

    /// R4 hook: the Action Button `OpenCaptureIntent` calls this to land on the channel-selection
    /// home. Idempotent. Does NOT start recording — the user picks a channel on arrival. Respects an
    /// in-flight take (shows the confirm screen instead of yanking home).
    @MainActor
    func presentChannelSelection() {
        launchedFromActionButton = true
        if WatchAudioRecorder.shared.isRecording {
            screen = .recording
        } else {
            screen = .channelSelection
        }
    }

    /// Foreground reconcile: navigation must mirror the recorder (the audio source of truth, which
    /// may have kept running while backgrounded). Recording in progress → confirm screen; a take that
    /// ended while we were away → drop the dead recording screen back home. Never yanks the user off
    /// `.channelSelection` / `.pendingStatus`. Also normalizes the R1 `.standby` default to home.
    @MainActor
    func reconcileOnForeground() {
        // R8: an interruption that happened while backgrounded leaves an owed, unacknowledged message.
        // Surfacing the honest recovery screen outranks the recorder mirror (after an interruption the
        // recorder is .idle → not recording, so the two branches never conflict). Cleared only by the
        // two acknowledge buttons (§9.7: "we have something to tell you", not a gratuitous yank).
        if hasUnacknowledgedInterruption {
            screen = .interrupted(savedDuration: lastInterruptionSavedDuration)
            return
        }
        if WatchAudioRecorder.shared.isRecording {
            screen = .recording
        } else if screen == .recording || screen == .standby {
            screen = .channelSelection
        }
    }
    #endif
}
#endif
