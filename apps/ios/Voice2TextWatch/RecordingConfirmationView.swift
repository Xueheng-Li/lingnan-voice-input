#if os(watchOS)
import SwiftUI

/// "正在录音 / 已暂停" confirm screen (feasibility §9.7): calm, never auto-dismisses.
/// Active mode = single Pause. Paused mode = {Resume (继续), Finish (录音结束/会议结束)}.
/// Reads live elapsed/isRecording/isPaused straight off the @Observable recorder singleton —
/// no view-local timer. The user leaves only via Finish or crowning out (the recorder keeps the
/// take open — paused or recording — in the background).
struct RecordingConfirmationView: View {
    @Environment(WatchAppRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var elapsed: TimeInterval { WatchAudioRecorder.shared.elapsed }      // frozen while paused (tech contract)
    private var isRecording: Bool { WatchAudioRecorder.shared.isRecording }      // stays true across pause
    private var isPaused: Bool { WatchAudioRecorder.shared.isPaused }            // R5 (tech contract)

    var body: some View {
        VStack(spacing: 8) {

            HStack(spacing: 6) {
                RecordPulseDot(active: isRecording && !isPaused,
                               paused: isPaused,
                               reduceMotion: reduceMotion)
                Text(isPaused ? "已暂停" : "正在录音")
                    .font(.headline)
                    .foregroundStyle(WatchTheme.primaryText)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(isPaused ? "已暂停" : "正在录音")

            Text(channelName)
                .font(.caption2)
                .foregroundStyle(WatchTheme.secondaryText)
                .accessibilityLabel("频道，\(channelName)")

            Text(timeString(elapsed))
                .font(.system(.title2, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(WatchTheme.primaryText)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityLabel(isPaused
                    ? "已暂停，已录制 \(spokenTime(elapsed))"
                    : "已录制 \(spokenTime(elapsed))")

            Spacer(minLength: 6)

            if isPaused {
                pausedControls
            } else {
                activeControls
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(WatchTheme.background.gradient, for: .navigation)
        .navigationBarBackButtonHidden(true)   // leave only via Finish / Digital Crown (§9.7)
        .onChange(of: isPaused) { _, nowPaused in
            // Terse VoiceOver state cue (header is the primary cue; this reinforces it).
            AccessibilityNotification.Announcement(nowPaused ? "已暂停" : "继续录音").post()
        }
    }

    // MARK: Controls

    /// Active mode: one calm full-width Pause (orange, NOT red — pause is benign).
    private var activeControls: some View {
        Button {
            router.pauseRecording()
        } label: {
            Label("暂停", systemImage: "pause.fill")
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(WatchTheme.accent)
        .accessibilityLabel("暂停录音")
        .accessibilityHint("录音将暂停，可继续或结束")
    }

    /// Paused mode: Resume (affirmative, top) over Finish (terminal, red, bottom). Stacked full-width.
    private var pausedControls: some View {
        VStack(spacing: 8) {
            Button {
                router.resumeRecording()
            } label: {
                Label("继续", systemImage: "play.fill")
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(WatchTheme.accent)
            .accessibilityLabel("继续录音")
            .accessibilityHint("从暂停处继续，同一段录音")

            Button {
                // Only the resting/recording guard in stopRecording() finalizes; idempotent on re-tap.
                guard isRecording else { return }
                router.stopAndReturnHome()
            } label: {
                Label(finishLabel, systemImage: "stop.fill")
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(WatchTheme.recordRed)
            .accessibilityLabel(finishLabel)
            .accessibilityHint("结束并保存，稍后同步到 iPhone")
        }
    }

    // MARK: Derived copy

    /// Prefer the recorder's in-flight channel (the actual take); fall back to the router selection.
    private var activeChannel: WatchCaptureChannel {
        isRecording ? WatchAudioRecorder.shared.activeChannel : router.selectedChannel
    }
    private var channelName: String {
        activeChannel == .voiceMemo ? "语音备忘" : "会议录音"
    }
    /// Channel-aware Finish label: 语音备忘 → 录音结束, 会议 → 会议结束.
    private var finishLabel: String {
        activeChannel == .voiceMemo ? "录音结束" : "会议结束"
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
    private func spokenTime(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        let m = s / 60, sec = s % 60
        return m > 0 ? "\(m) 分 \(sec) 秒" : "\(sec) 秒"
    }
}

// MARK: - Pulse dot (Reduce-Motion gated; paused = steady dimmed)

private struct RecordPulseDot: View {
    let active: Bool        // pulsing only when actively capturing
    let paused: Bool        // steady + dimmed
    let reduceMotion: Bool
    @State private var pulsing = false

    private var dotColor: Color {
        paused ? WatchTheme.secondaryText : WatchTheme.recordDot
    }

    var body: some View {
        Circle()
            .fill(dotColor)
            .frame(width: 10, height: 10)
            .opacity(reduceMotion ? 1.0 : (pulsing ? 0.55 : 1.0))
            .scaleEffect(reduceMotion ? 1.0 : (pulsing ? 0.92 : 1.0))
            .animation(
                reduceMotion || !active
                    ? nil
                    : .easeInOut(duration: 1.4).repeatForever(autoreverses: true),
                value: pulsing
            )
            .onAppear { pulsing = (active && !reduceMotion) }
            .onChange(of: active) { _, now in pulsing = (now && !reduceMotion) }
            .accessibilityHidden(true)
    }
}

#Preview {
    RecordingConfirmationView()
        .environment(WatchAppRouter())
}
#endif
