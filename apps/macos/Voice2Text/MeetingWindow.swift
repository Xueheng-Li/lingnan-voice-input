import AVFoundation
import ScreenCaptureKit
import SwiftUI

// MARK: - MeetingWindow

struct MeetingWindow: View {
    @State private var audioCapture = SystemAudioCapture()
    @State private var recorder = MeetingRecorder.shared
    @State private var flowState: FlowState = .idle
    @State private var currentMeeting: Meeting?
    @State private var errorMessage: String?

    @State private var availableApps: [SCRunningApplication] = []
    @State private var selectedApps: Set<String> = []
    @State private var captureAllAudio = true
    @State private var isLoadingApps = false

    // Permission state (UI consumes; SystemAudioCapture provides the truth).
    @State private var screenCapturePermission: PermissionStatus = .unknown
    @State private var microphonePermission: PermissionStatus = .unknown
    /// True once Screen Recording was observed denied this session; if it later turns
    /// authorized we surface a "please restart" guidance (SCK often needs a process restart).
    @State private var screenRecordingWasDeniedThisSession = false
    @State private var needsRestartForScreenRecording = false

    // System-audio warning banner.
    @State private var systemAudioWarningDismissed = false
    // Microphone-signal warning banner.
    @State private var micSignalWarningDismissed = false
    /// True when this session started mic-only because screen-recording permission was missing
    /// at start time and the mode was `.auto` (silent degrade). Drives a distinct orange banner
    /// ("缺屏幕录制权限") separate from the mid-recording SCStream-death degrade.
    @State private var startedMicOnlyByPermission = false

    // —— Crash-safe incremental autosave (Feature B) ——
    // Persistence is owned by MeetingRecorder (BLOCKER-1); these two @State only mirror the
    // recorder's autosave outcome to drive the on-screen indicator.
    /// Last successful autosave time (drives the "已自动保存 · 刚刚" indicator).
    @State private var lastAutoSavedAt: Date?
    /// Set when an autosave write fails — flips the indicator to an orange warning.
    @State private var autoSaveFailed = false

    // Persisted recording mode (raw String; @AppStorage only stores primitives).
    @AppStorage(DefaultsKeys.meetingRecordingMode) private var rawRecordingMode = RecordingMode.auto.rawValue
    private var recordingMode: RecordingMode {
        get { RecordingMode(rawValue: rawRecordingMode) ?? .auto }
        nonmutating set { rawRecordingMode = newValue.rawValue }
    }

    enum FlowState {
        case idle
        case preflight
        case recording
        case finalizing
        case summarizing
        case completed
        case error
    }

    enum PermissionStatus {
        case granted, denied, unknown

        var symbolName: String {
            switch self {
            case .granted: return "checkmark.circle.fill"
            case .denied: return "xmark.circle.fill"
            case .unknown: return "questionmark.circle"
            }
        }

        var tint: Color {
            switch self {
            case .granted: return .green
            case .denied: return .red
            case .unknown: return .secondary
            }
        }

        var label: String {
            switch self {
            case .granted: return "已授权"
            case .denied: return "未授权"
            case .unknown: return "未检测"
            }
        }
    }

    var body: some View {
        // Thin composer: the heavy multi-branch VStack + the long animation / announcement
        // modifier chains live in dedicated members so SourceKit type-checks each in isolation
        // (avoids the giant generic-expression type-check blow-up — MAJOR-3).
        let scroll = ScrollView { mainContent }
            .frame(minWidth: 480, idealWidth: 520, minHeight: 600, idealHeight: 720)
            .task {
                await refreshPermissions()
                await loadRunningApps()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await refreshPermissions() }
            }
            // B (R1-revision BLOCKER-1): incremental autosave is now DRIVEN BY THE RECORDER
            // (segment-finalization + the duration-timer heartbeat), so persistence keeps firing
            // even after this window closes ("后台继续"). This onChange is only a redundant UI
            // refresh; it does NOT own persistence.
            .onChange(of: recorder.liveSegments.count) {
                if flowState == .recording { recorder.scheduleAutoSave() }
            }
            .onAppear {
                // Subscribe to the recorder's autosave outcome to drive the on-screen indicator.
                recorder.onAutoSaveResult = { ok in
                    if ok {
                        lastAutoSavedAt = Date()
                        autoSaveFailed = false
                    } else {
                        autoSaveFailed = true
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                syncFlushForTermination()
            }
            // B: close-guard "停止并保存" → run the normal stop flow (keeps window open for progress).
            .onReceive(NotificationCenter.default.publisher(for: .meetingStopRequested)) { _ in
                if flowState == .recording { stopRecording() }
            }
            // MAJOR-1: refresh the in-window UI from disk when the (recorder-hosted) first-summary
            // task finishes, instead of letting the detached task mutate this view's captured @State.
            .onReceive(NotificationCenter.default.publisher(for: .meetingDidUpdate)) { note in
                guard let id = note.object as? UUID, currentMeeting?.id == id else { return }
                applyFirstSummaryUpdate(id: id)
            }
        return withAccessibilityAnnouncements(withDiagnosticAnimations(scroll))
    }

    /// Recording-time diagnostic banners. Mutually exclusive degrade banners take priority over
    /// the (independently dismissible) system / mic signal-missing warnings.
    @ViewBuilder
    private var recordingBanners: some View {
        if startedMicOnlyByPermission {
            permissionDegradedBanner          // started mic-only: missing screen-recording at start
            // ISSUE-8: even after degrade, if the mic ALSO goes silent the user must be told —
            // the degrade banner only says "recording on mic", not that the mic itself died.
            if shouldShowMicSignalWarning { micSignalMissingBanner }
        } else if recorder.degradedToMicOnly {
            streamDegradedBanner               // SCStream died mid-recording
            if shouldShowMicSignalWarning { micSignalMissingBanner }
        } else {
            if shouldShowSystemAudioWarning { systemAudioWarningBanner }
            if shouldShowMicSignalWarning { micSignalMissingBanner }
        }
    }

    /// The full window body content. Extracted out of `body` so its ~12-branch VStack gets its
    /// own `some View` type-inference boundary (MAJOR-3).
    private var mainContent: some View {
        VStack(spacing: 20) {
            if shouldShowPermissionCard {
                permissionCard
            }
            appPickerSection
            Divider()
            timerSection
            if flowState == .recording {
                dualLevelCard
                    .opacity(recorder.isPaused ? 0.3 : 1.0)
                recordingBanners
            }
            recordingControls
            if shouldShowTranscriptSection {
                transcriptSection
            }
            statusSection
            if let error = errorMessage {
                errorView(error)
            }
            if flowState == .completed, let meeting = currentMeeting {
                completedSection(meeting)
            }
        }
        .padding(24)
    }

    /// Wraps the six diagnostic `.animation` modifiers so they live outside the `body`
    /// generic expression (MAJOR-3).
    private func withDiagnosticAnimations<V: View>(_ content: V) -> some View {
        content
            .animation(.easeInOut(duration: 0.2), value: shouldShowSystemAudioWarning)
            .animation(.easeInOut(duration: 0.2), value: shouldShowMicSignalWarning)
            .animation(.easeInOut(duration: 0.2), value: shouldShowPermissionCard)
            .animation(.easeInOut(duration: 0.2), value: recorder.degradedToMicOnly)
            .animation(.easeInOut(duration: 0.2), value: startedMicOnlyByPermission)
            .animation(.easeInOut(duration: 0.2), value: flowState)
    }

    /// Wraps the four VoiceOver announcement `.onChange` modifiers (MAJOR-3 + MAJOR-2 a11y).
    private func withAccessibilityAnnouncements<V: View>(_ content: V) -> some View {
        content
            .onChange(of: shouldShowSystemAudioWarning) { _, showing in
                if showing {
                    AccessibilityNotification.Announcement("仅录到麦克风，未检测到系统声音").post()
                }
            }
            .onChange(of: shouldShowMicSignalWarning) { _, showing in
                if showing {
                    AccessibilityNotification.Announcement("未检测到麦克风声音").post()
                }
            }
            .onChange(of: recorder.degradedToMicOnly) { _, degraded in
                if degraded {
                    AccessibilityNotification.Announcement("系统声音采集已中断，正在仅用麦克风继续录音").post()
                }
            }
            .onChange(of: startedMicOnlyByPermission) { _, on in
                if on {
                    AccessibilityNotification.Announcement("缺少屏幕录制权限，正在仅用麦克风录音").post()
                }
            }
    }

    // MARK: - Permission card visibility

    private var bothPermissionsGranted: Bool {
        screenCapturePermission == .granted && microphonePermission == .granted
    }

    /// Mode-aware readiness badge text (e.g. micOnly shows only the mic requirement).
    private var readinessBadgeText: String {
        switch recordingMode {
        case .auto, .systemPlusMic: return "系统音 + 麦克风权限就绪"
        case .micOnly:              return "麦克风权限就绪"
        case .systemOnly:           return "屏幕录制权限就绪"
        }
    }

    /// Permissions actually required by the CURRENT mode. micOnly does not need screen
    /// recording; systemOnly does not need the microphone.
    private var requiredPermissionsGranted: Bool {
        let micOK = !recordingMode.needsMicrophone || microphonePermission == .granted
        let screenOK = !recordingMode.needsSystemAudio || screenCapturePermission == .granted
        return micOK && screenOK
    }

    private var shouldShowPermissionCard: Bool {
        // Show the full guidance card only when idle/error and something the CURRENT mode
        // needs is missing (or a restart is needed). Recording uses the warning banner instead.
        guard flowState == .idle || flowState == .error || flowState == .completed else { return false }
        return !requiredPermissionsGranted || needsRestartForScreenRecording
    }

    private var shouldShowSystemAudioWarning: Bool {
        flowState == .recording
            && recordingMode.needsSystemAudio
            && recorder.systemSignalMissing
            && !systemAudioWarningDismissed
    }

    private var shouldShowMicSignalWarning: Bool {
        // The mic-missing warning surfaces whenever the mic stream is genuinely silent for the
        // grace period — INCLUDING after a degrade to mic-only (ISSUE-8). `micSignalMissing`
        // only becomes true when the mic truly produces no buffers, so when the mic is working
        // (the normal degrade case) this stays false and no redundant warning shows. Note
        // micOnly / degraded modes still need the mic, so `needsMicrophone` already gates this.
        flowState == .recording
            && recorder.micSignalMissing
            && !micSignalWarningDismissed
            && (recordingMode.needsMicrophone || recorder.degradedToMicOnly || startedMicOnlyByPermission)
    }

    private var shouldShowTranscriptSection: Bool {
        flowState != .idle || !recorder.liveSegmentRows.isEmpty
    }

    // MARK: - Permission Card

    @ViewBuilder
    private var permissionCard: some View {
        if needsRestartForScreenRecording {
            restartGuidanceCard
        } else {
            screenRecordingGuidanceCard
        }
    }

    private var screenRecordingGuidanceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("需要「屏幕录制」权限才能录到对方的声音", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)

            Text("腾讯会议、系统播放的声音（也就是对方说话的声音）由 macOS 在系统层混音输出。只有授予「屏幕录制」权限，本 app 才能抓到这一路；否则将只能录到你自己的麦克风。")
                .font(.callout)
                .foregroundStyle(.primary)

            HStack(spacing: 10) {
                permissionPill(title: "系统音(屏幕录制)", status: screenCapturePermission)
                permissionPill(title: "麦克风", status: microphonePermission)
            }

            HStack(spacing: 10) {
                Button("打开系统设置") {
                    SystemAudioCapture.openScreenRecordingSettings()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .accessibilityHint("在系统设置的隐私与安全性中开启屏幕录制权限")

                Button("重新检测") {
                    Task { await refreshPermissions() }
                }
                .buttonStyle(.bordered)
            }

            if microphonePermission == .denied {
                VStack(alignment: .leading, spacing: 4) {
                    Text("麦克风未授权将连你自己的声音也录不到。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("打开麦克风设置") {
                        SystemAudioCapture.openMicrophoneSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .accessibilityHidden(true)
                Text("授权后可能需要退出并重新打开本 app 才会生效。")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.30), lineWidth: 1))
        .cornerRadius(8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("屏幕录制权限引导")
    }

    private var restartGuidanceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("权限已授予，需要重启 App 才能录到系统声音", systemImage: "arrow.clockwise.circle.fill")
                .font(.headline)
                .foregroundStyle(.orange)

            Text("「屏幕录制」权限刚刚授予，但需要重新启动本 app，系统才会真正把系统声音交给录音流。")
                .font(.callout)
                .foregroundStyle(.primary)

            HStack(spacing: 10) {
                Button("立即重启") {
                    restartApp()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)

                Button("稍后") {
                    needsRestartForScreenRecording = false
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.30), lineWidth: 1))
        .cornerRadius(8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("权限已授予，需要重启 App")
    }

    private func permissionPill(title: String, status: PermissionStatus) -> some View {
        HStack(spacing: 6) {
            Image(systemName: status.symbolName)
                .foregroundStyle(status.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.caption.weight(.medium))
                Text(status.label)
                    .font(.caption2)
                    .foregroundStyle(status.tint)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(status.tint.opacity(0.35), lineWidth: 1))
        .cornerRadius(8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)权限，\(status.label)")
    }

    // MARK: - App Picker Section

    private var appPickerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("录音来源")
                    .font(.headline)
                Spacer()
                if requiredPermissionsGranted && !needsRestartForScreenRecording {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text(readinessBadgeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(readinessBadgeText)
                }
            }

            // Recording mode selector (segmented). Locked while a session is in progress.
            VStack(alignment: .leading, spacing: 4) {
                Picker("录音模式", selection: Binding(
                    get: { recordingMode },
                    set: { recordingMode = $0 }
                )) {
                    ForEach(RecordingMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("录音模式")

                Text(recordingMode.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // System-audio source selection only makes sense when the mode records system audio.
            if recordingMode.needsSystemAudio {
                Toggle("录制全部系统音频", isOn: $captureAllAudio)
                    .toggleStyle(.checkbox)
            } else {
                Text("仅麦克风模式无需选择系统音来源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if recordingMode.needsSystemAudio, !captureAllAudio {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("选择应用：")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("刷新") {
                            Task { await loadRunningApps() }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(isLoadingApps)
                    }

                    if isLoadingApps {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 8)
                    } else if availableApps.isEmpty {
                        Text("没有可选应用。请先在系统设置中授予屏幕录制权限。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        appListView
                    }
                }
                .padding(.leading, 20)
            }
        }
        .disabled(flowState == .recording || flowState == .finalizing || flowState == .summarizing || flowState == .preflight)
    }

    private var appListView: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(availableApps, id: \.bundleIdentifier) { app in
                    let bundleID = app.bundleIdentifier
                    let isSelected = selectedApps.contains(bundleID)
                    HStack(spacing: 8) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? .blue : .secondary)
                            .font(.body)
                        if let icon = iconForApp(bundleID: bundleID) {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 20, height: 20)
                        }
                        Text(app.applicationName)
                            .lineLimit(1)
                        Spacer()
                        Text(bundleID)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if isSelected {
                            selectedApps.remove(bundleID)
                        } else {
                            selectedApps.insert(bundleID)
                        }
                    }
                    .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
                    .cornerRadius(4)
                }
            }
        }
        .frame(maxHeight: 160)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.2)))
    }

    // MARK: - Timer Section

    private var timerSection: some View {
        VStack(spacing: 6) {
            Text(formatDuration(recorder.currentDuration))
                .font(.system(size: 48, weight: .light, design: .monospaced))
                .foregroundStyle(flowState == .recording ? .red : .primary)

            Text(timerSubtitle)
                .font(.subheadline)
                .foregroundStyle(timerSubtitleColor)

            if flowState == .recording {
                autoSaveIndicator
            }
        }
    }

    /// Low-key autosave indicator (NOT a flickering spinner). Steady "✓ 已自动保存 · 刚刚" in light
    /// secondary; turns orange + warning glyph on write failure. Pure status mirror → a11y-hidden,
    /// the label carries the full semantics for VoiceOver.
    @ViewBuilder
    private var autoSaveIndicator: some View {
        if autoSaveFailed {
            Label("自动保存暂时失败，录音仍在继续", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("自动保存失败，请检查磁盘空间。录音仍在继续。")
        } else if let savedAt = lastAutoSavedAt {
            Label("已自动保存 · \(relativeSavedText(savedAt))", systemImage: "checkmark.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("录音内容已自动保存到本地")
        }
    }

    private func relativeSavedText(_ date: Date) -> String {
        let elapsed = Date().timeIntervalSince(date)
        if elapsed < 5 { return "刚刚" }
        if elapsed < 60 { return "\(Int(elapsed)) 秒前" }
        return "\(Int(elapsed / 60)) 分钟前"
    }

    private var timerSubtitle: String {
        if recorder.isPaused {
            return "已暂停，当前语音已收进会议记录。"
        }
        switch flowState {
        case .recording:
            return recorder.liveSegmentRows.isEmpty
                ? "正在等待第一段会议记录…"
                : "录音中的分段会按顺序直接保存为最终正文。"
        case .finalizing:
            return "录音已停止，正在收齐最后几段内容。"
        case .summarizing:
            return "正文已锁定，正在生成会议摘要。"
        case .completed where currentMeeting?.status == .failed:
            return "已保存当前记录，但仍有少量分段识别失败。"
        case .completed:
            return "会议记录已按录音时的分段结果保存。"
        case .error:
            return "本次会议记录未能完成。"
        case .preflight:
            return "正在检查屏幕录制与麦克风权限…"
        case .idle:
            return "开始录音后，这里会实时生成会议记录。"
        }
    }

    private var timerSubtitleColor: Color {
        if recorder.isPaused {
            return .orange
        }
        switch flowState {
        case .recording:
            return .secondary
        case .finalizing:
            return .blue
        case .summarizing:
            return .purple
        case .completed:
            return currentMeeting?.status == .failed ? .orange : .green
        case .error:
            return .red
        case .preflight, .idle:
            return .secondary
        }
    }

    // MARK: - Dual Level Meters

    // "有信号/无信号" text label reads the recorder's DEBOUNCED single source of truth
    // (recent-window hysteresis), NOT instantaneous RMS — so the label does not flicker
    // between speech pauses and never contradicts the warning banner (M2). The animated
    // level bar still uses instantaneous RMS for responsive visual movement.
    private var systemHasSignal: Bool { recorder.systemHasSignal }
    private var micHasSignal: Bool { recorder.micHasSignal }

    private var dualLevelCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            levelRow(
                title: "系统音(对方)",
                icon: "speaker.wave.2.fill",
                rms: recorder.systemRMS,
                color: .blue,
                hasSignal: systemHasSignal,
                a11yLabel: "系统音电平，对方声音"
            )
            levelRow(
                title: "麦克风(我)",
                icon: "mic.fill",
                rms: recorder.micRMS,
                color: .green,
                hasSignal: micHasSignal,
                a11yLabel: "麦克风电平，我的声音"
            )
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
        .cornerRadius(8)
    }

    private func levelRow(
        title: String,
        icon: String,
        rms: Float,
        color: Color,
        hasSignal: Bool,
        a11yLabel: String
    ) -> some View {
        HStack(spacing: 10) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(color)
                .frame(width: 96, alignment: .leading)
                .accessibilityHidden(true)

            LevelMeter(rms: rms, activeColor: color)
                .accessibilityElement()
                .accessibilityLabel(a11yLabel)
                .accessibilityValue(hasSignal ? "有信号" : "无信号")

            Text(hasSignal ? "有信号" : "无信号")
                .font(.caption2)
                .foregroundStyle(hasSignal ? Color.secondary : Color.orange)
                .frame(width: 44, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }

    private struct LevelMeter: View {
        let rms: Float
        let activeColor: Color
        let barCount = 20

        var body: some View {
            let threshold = Int(min(rms * 240, Float(barCount)))
            HStack(spacing: 2) {
                ForEach(0..<barCount, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(i < threshold ? color(for: i, threshold: threshold) : Color.gray.opacity(0.2))
                        .frame(width: 6, height: 22)
                }
            }
            .frame(height: 22)
            .animation(.easeInOut(duration: 0.1), value: rms)
            .accessibilityElement(children: .ignore)
        }

        private func color(for i: Int, threshold: Int) -> Color {
            i >= barCount - 3 ? .orange : activeColor
        }
    }

    // MARK: - System Audio Warning Banner

    private var systemAudioWarningBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "speaker.slash.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("仅录到麦克风，未检测到系统声音")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("请检查「屏幕录制」权限，或确认对方/系统正在播放声音。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("打开屏幕录制设置") {
                        SystemAudioCapture.openScreenRecordingSettings()
                    }
                    .buttonStyle(.link)
                    Button("忽略") {
                        systemAudioWarningDismissed = true
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.30), lineWidth: 1))
        .cornerRadius(8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Microphone Signal Missing Banner

    /// Orange banner shown during recording when the microphone delivers no signal (muted,
    /// device unplugged, or grabbed by another app). Mirrors `systemAudioWarningBanner`.
    /// Suppressed in systemOnly mode and while a degrade banner already covers mic context.
    private var micSignalMissingBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "mic.slash.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("未检测到麦克风声音")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("可能是麦克风被静音、设备被拔出或被其他 App 占用。请检查输入设备与麦克风权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("打开麦克风设置") {
                        SystemAudioCapture.openMicrophoneSettings()
                    }
                    .buttonStyle(.link)
                    Button("忽略") {
                        micSignalWarningDismissed = true
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.30), lineWidth: 1))
        .cornerRadius(8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Permission-degraded (started mic-only) Banner

    /// Persistent orange banner shown when an `.auto`-mode session started mic-only because
    /// screen-recording permission was missing AT START (distinct from mid-recording SCStream
    /// death). Recording IS happening — just mic-only.
    private var permissionDegradedBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            // Distinct icon from streamDegradedBanner (MINOR-4): lock.slash emphasizes the
            // missing screen-recording permission vs. the "interrupted" warning triangle.
            Image(systemName: "lock.slash")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("缺少屏幕录制权限，正在仅用麦克风录音")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("未授予「屏幕录制」权限，无法录到对方/系统声音，目前只录到你的麦克风。如需录到对方声音，请停止后开启「屏幕录制」权限并重启本 app。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("打开屏幕录制设置") {
                    SystemAudioCapture.openScreenRecordingSettings()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.30), lineWidth: 1))
        .cornerRadius(8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Degraded (mic-only) Banner

    /// Persistent orange banner shown when the SCStream died but recording continues on the
    /// microphone alone (B3). Distinct from the fatal red error: recording is NOT lost. There
    /// is intentionally no "忽略" — this is an ongoing degraded state, not a transient warning.
    private var streamDegradedBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("系统声音采集已中断，正在仅用麦克风继续录音")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("屏幕录制流已停止（可能是权限被撤销或系统事件）。录音仍在继续，只会录到你的麦克风。如需重新录到对方声音，请停止后检查「屏幕录制」权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("打开屏幕录制设置") {
                    SystemAudioCapture.openScreenRecordingSettings()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.30), lineWidth: 1))
        .cornerRadius(8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Recording Controls

    private var recordingControls: some View {
        HStack(spacing: 32) {
            if flowState == .recording {
                Button(action: togglePause) {
                    ZStack {
                        Circle()
                            .fill(recorder.isPaused ? Color.green : Color.orange)
                            .frame(width: 48, height: 48)
                            .shadow(color: (recorder.isPaused ? Color.green : .orange).opacity(0.3), radius: 4)
                        Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .help(recorder.isPaused ? "继续录音" : "暂停录音")
            }

            Button(action: handleMainAction) {
                ZStack {
                    Circle()
                        .fill(mainButtonColor)
                        .frame(width: 80, height: 80)
                        .shadow(color: mainButtonColor.opacity(0.35), radius: 6)
                    mainButtonIcon
                        .font(.system(size: 30))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(.plain)
            .disabled(flowState == .finalizing || flowState == .summarizing || flowState == .preflight)
            .help(mainButtonTooltip)
        }
        .padding(.vertical, 8)
    }

    private var mainButtonColor: Color {
        switch flowState {
        case .idle, .completed, .error:
            return .blue
        case .recording:
            return .red
        case .preflight, .finalizing, .summarizing:
            return .gray
        }
    }

    @ViewBuilder
    private var mainButtonIcon: some View {
        switch flowState {
        case .idle, .completed, .error:
            Image(systemName: "record.circle")
        case .recording:
            Image(systemName: "stop.fill")
        case .preflight, .finalizing, .summarizing:
            ProgressView()
                .controlSize(.regular)
                .tint(.white)
        }
    }

    private var mainButtonTooltip: String {
        switch flowState {
        case .idle, .completed, .error:
            return "开始录音"
        case .recording:
            return "停止录音"
        case .preflight:
            return "正在检查权限…"
        case .finalizing:
            return "正在收尾会议记录…"
        case .summarizing:
            return "正在生成摘要…"
        }
    }

    // MARK: - Transcript Section

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("实时会议记录", systemImage: "text.alignleft")
                        .font(.subheadline.bold())
                        .foregroundStyle(.blue)
                    Text(transcriptSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(transcriptMetrics)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if recorder.failedSegmentCount > 0 {
                        Label("有分段识别失败，请留意标记行", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    if recorder.liveSegmentRows.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("等待第一段内容")
                                .font(.body.weight(.medium))
                            Text("录音会实时切成分段并固定排在这里。停止录音时只会补齐最后尾段，不会再重排正文。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(recorder.liveSegmentRows) { row in
                                transcriptRow(row)
                                    .id(row.id)
                            }
                        }
                    }
                }
                .frame(maxHeight: flowState == .completed ? 240 : 180)
                .onChange(of: recorder.liveSegmentRows.count) {
                    if let lastID = recorder.liveSegmentRows.last?.id {
                        withAnimation {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial)
        .cornerRadius(8)
    }

    private var transcriptSubtitle: String {
        switch flowState {
        case .recording:
            if recorder.pendingSegmentCount > 0 {
                return "新的分段正在识别中，顺序已经锁定。"
            }
            return "录音中的分段就是最终保存的会议正文。"
        case .finalizing:
            return "正在补齐排队中的分段和最后尾段，不会再跑整段重转写。"
        case .summarizing:
            return "正文已经完成，目前只剩会议摘要。"
        case .completed where currentMeeting?.status == .failed:
            return "已保存当前正文，但有部分分段在补偿重试后仍失败。"
        case .completed:
            return "已按录音中的分段结果原样保存。"
        case .error:
            return "会议记录在中途停止。"
        case .preflight, .idle:
            return "开始会议后，这里会按顺序显示每一段内容。"
        }
    }

    private var transcriptMetrics: String {
        let rows = recorder.liveSegmentRows
        let completedCount = rows.filter { $0.status == .completed }.count
        let processingCount = rows.filter { $0.status == .processing }.count
        let pendingCount = rows.filter { $0.status == .pending }.count
        let failedCount = rows.filter { $0.status == .failed }.count

        var parts: [String] = ["已记录 \(rows.count) 段", "完成 \(completedCount)"]
        if processingCount > 0 {
            parts.append("识别中 \(processingCount)")
        }
        if pendingCount > 0 {
            parts.append("待处理 \(pendingCount)")
        }
        if failedCount > 0 {
            parts.append("失败 \(failedCount)")
        }
        return parts.joined(separator: " | ")
    }

    private func segmentTimeRange(_ segment: TranscriptSegment) -> String {
        "\(compactTime(segment.startTime)) - \(compactTime(segment.endTime))"
    }

    private func segmentTimeRange(_ row: MeetingRecorder.LiveSegmentRow) -> String {
        "\(compactTime(row.startTime)) - \(compactTime(row.endTime))"
    }

    private func transcriptRow(_ row: MeetingRecorder.LiveSegmentRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Label(segmentStateTitle(for: row.status), systemImage: segmentStateIcon(for: row.status))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(segmentStateColor(for: row.status))
                Spacer()
                Text("第 \(row.index + 1) 段")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(segmentTimeRange(row))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Group {
                if row.status == .completed {
                    Text(segmentBodyText(for: row))
                        .textSelection(.enabled)
                } else {
                    Text(segmentBodyText(for: row))
                }
            }
            .font(.body)
            .foregroundStyle(row.status == .failed ? .orange : .primary)

            if let failureReason = row.failureReason, row.status == .failed {
                Text(failureReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(segmentBackground(for: row.status))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(segmentBorderColor(for: row.status), lineWidth: 1)
        )
        .cornerRadius(8)
    }

    private func segmentStateTitle(for status: MeetingRecorder.LiveSegmentRow.Status) -> String {
        switch status {
        case .pending:
            return "等待识别"
        case .processing:
            return "正在识别"
        case .completed:
            return "已完成"
        case .failed:
            return "识别失败"
        }
    }

    private func segmentStateIcon(for status: MeetingRecorder.LiveSegmentRow.Status) -> String {
        switch status {
        case .pending:
            return "clock"
        case .processing:
            return "waveform.badge.magnifyingglass"
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    private func segmentStateColor(for status: MeetingRecorder.LiveSegmentRow.Status) -> Color {
        switch status {
        case .pending:
            return .secondary
        case .processing:
            return .blue
        case .completed:
            return .green
        case .failed:
            return .orange
        }
    }

    private func segmentBodyText(for row: MeetingRecorder.LiveSegmentRow) -> String {
        switch row.status {
        case .pending:
            return "这段语音已排队，稍后会按当前位置补上内容。"
        case .processing:
            return "这段语音正在识别中，完成后会直接替换为正文。"
        case .completed:
            return row.text ?? ""
        case .failed:
            return row.text ?? "这段语音暂时未能转成文字。"
        }
    }

    private func segmentBackground(for status: MeetingRecorder.LiveSegmentRow.Status) -> some ShapeStyle {
        switch status {
        case .pending:
            return Color.gray.opacity(0.08)
        case .processing:
            return Color.blue.opacity(0.08)
        case .completed:
            return Color(nsColor: .controlBackgroundColor)
        case .failed:
            return Color.orange.opacity(0.10)
        }
    }

    private func segmentBorderColor(for status: MeetingRecorder.LiveSegmentRow.Status) -> Color {
        switch status {
        case .pending:
            return Color.gray.opacity(0.18)
        case .processing:
            return Color.blue.opacity(0.24)
        case .completed:
            return Color.gray.opacity(0.15)
        case .failed:
            return Color.orange.opacity(0.35)
        }
    }

    private func compactTime(_ seconds: TimeInterval) -> String {
        let totalSeconds = Int(seconds)
        let minutes = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, secs)
    }

    // MARK: - Status Section

    private var statusSection: some View {
        VStack(spacing: 10) {
            Text(statusText)
                .font(.headline)
                .foregroundStyle(statusColor)

            if flowState == .finalizing || flowState == .summarizing {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 4)
            }

            if flowState == .summarizing && recorder.isGeneratingFirstSummary {
                Button {
                    recorder.skipFirstSummary()
                } label: {
                    Label("跳过摘要", systemImage: "xmark.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("跳过 AI 摘要生成，直接完成会议记录")
                .accessibilityLabel("跳过摘要")
                .accessibilityHint("放弃 AI 摘要生成，会议记录仍会保存")
            }
        }
    }

    private var statusText: String {
        switch flowState {
        case .idle:
            return "点击开始录音"
        case .preflight:
            return "正在检查权限…"
        case .recording:
            if recorder.isPaused {
                return "录音已暂停"
            }
            return recorder.pendingSegmentCount > 0 ? "录音中，正在补全分段" : "录音中"
        case .finalizing:
            if recorder.failedSegmentCount > 0 {
                return "正在补救失败分段…"
            }
            if recorder.pendingSegmentCount > 0 {
                return "正在收尾会议记录…"
            }
            return "正在补齐最后尾段…"
        case .summarizing:
            return currentMeeting?.status == .failed ? "正文已保存，正在补充摘要…" : "正在生成会议摘要…"
        case .completed:
            return currentMeeting?.status == .failed ? "会议记录已保存，但有缺失分段" : "会议记录已完成"
        case .error:
            return "发生错误"
        }
    }

    private var statusColor: Color {
        switch flowState {
        case .idle, .preflight:
            return .secondary
        case .recording:
            return .red
        case .finalizing:
            return .blue
        case .summarizing:
            return .purple
        case .completed:
            return currentMeeting?.status == .failed ? .orange : .green
        case .error:
            return .red
        }
    }

    // MARK: - Error View

    private func errorView(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
        }
        .padding(10)
        .background(Color.red.opacity(0.08))
        .cornerRadius(8)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Completed Section

    private func completedSection(_ meeting: Meeting) -> some View {
        VStack(spacing: 16) {
            HStack(spacing: 32) {
                statItem(title: "时长", value: meeting.durationFormatted)
                statItem(title: "字数", value: "\(meeting.wordCount)")
                statItem(title: "分段", value: "\(meeting.segments.count)")
            }

            if let summary = meeting.summary {
                VStack(alignment: .leading, spacing: 8) {
                    Text("会议摘要")
                        .font(.headline)
                    Text(summary.overview)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.ultraThinMaterial)
                .cornerRadius(8)
            }

            HStack(spacing: 12) {
                Button {
                    copyTranscriptToClipboard(meeting)
                } label: {
                    Label("复制全文", systemImage: "doc.on.doc")
                }

                Button {
                    exportMeeting(meeting)
                } label: {
                    Label("导出…", systemImage: "square.and.arrow.up")
                }

                Spacer()

                Button {
                    resetToIdle()
                } label: {
                    Label("开始新录音", systemImage: "plus.circle")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.top, 8)
    }

    private func statItem(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title2.bold())
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func handleMainAction() {
        switch flowState {
        case .idle, .completed, .error:
            startRecording()
        case .recording:
            stopRecording()
        case .preflight, .finalizing, .summarizing:
            break
        }
    }

    private func togglePause() {
        if recorder.isPaused {
            recorder.resumeRecording()
        } else {
            recorder.pauseRecording()
        }
    }

    // MARK: - Permissions

    @MainActor
    private func refreshPermissions() async {
        let (screen, mic) = audioCapture.refreshAuthorization()
        let previousScreenDenied = screenRecordingWasDeniedThisSession

        screenCapturePermission = screen ? .granted : .denied
        microphonePermission = mic ? .granted : .denied

        if !screen {
            screenRecordingWasDeniedThisSession = true
        } else if previousScreenDenied {
            // Was denied earlier this session, now authorized → likely just granted; SCK
            // usually needs a process restart to actually receive samples.
            needsRestartForScreenRecording = true
        }
    }

    private func restartApp() {
        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApp.terminate(nil)
            }
        }
    }

    private func startRecording() {
        errorMessage = nil
        systemAudioWarningDismissed = false
        micSignalWarningDismissed = false
        startedMicOnlyByPermission = false
        flowState = .preflight

        let mode = recordingMode

        Task { @MainActor in
            // Refresh permissions first.
            await refreshPermissions()

            // If screen recording was just granted this session, ask user to restart first —
            // only relevant if this mode actually needs system audio.
            if mode.needsSystemAudio, needsRestartForScreenRecording {
                flowState = .idle
                return
            }

            let (screen, _) = audioCapture.refreshAuthorization()

            // 1. Microphone — only required by modes that record the mic.
            var micGranted = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
            if mode.needsMicrophone {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    micGranted = await audioCapture.requestMicrophone()
                    microphonePermission = micGranted ? .granted : .denied
                }
                guard micGranted else {
                    microphonePermission = .denied
                    flowState = .idle  // permission card guides mic settings
                    return
                }
            }

            // 2. Screen recording — only required by modes that record system audio.
            if mode.needsSystemAudio, !screen {
                // .auto silently degrades to mic-only when the mic is available, instead of
                // blocking — recording starts on the microphone alone behind an orange banner.
                if mode.allowsSilentDegradeToMic, micGranted {
                    startedMicOnlyByPermission = true
                    await doStartRecording(mode: .micOnly)
                    return
                }
                // systemPlusMic / systemOnly: user explicitly wants system audio → guide.
                audioCapture.requestScreenRecording()
                await refreshPermissions()
                screenRecordingWasDeniedThisSession = true
                flowState = .idle  // permission card carries the guidance (non-error)
                return
            }

            await doStartRecording(mode: mode)
        }
    }

    @MainActor
    private func doStartRecording(mode: RecordingMode) async {
        var meeting = Meeting(title: "会议 \(formattedNow())")
        let directory = meetingDirectory(for: meeting)

        // Establish the recoverable identity before any audio/HAL suspension. A process exit from
        // this point onward leaves a manifest that launch reconciliation can recover.
        meeting.status = .recording
        meeting.lastFlushedAt = Date()
        currentMeeting = meeting
        do {
            try MeetingStorage.shared.saveMeeting(meeting)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            currentMeeting = nil
            errorMessage = "无法建立会议恢复记录：\(error.localizedDescription)"
            flowState = .error
            return
        }

        let startResult = await recorder.startRecording(
            meetingID: meeting.id,
            to: directory,
            audioCapture: audioCapture,
            mode: mode
        )
        guard case .started(let fileURL) = startResult else {
            // `alreadyRecording` is rejected before the recorder owns this new directory; the other
            // failure cases already remove it internally. Repeating removal is harmless and closes
            // both ownership paths without leaving an orphan stub.
            try? FileManager.default.removeItem(at: directory)
            currentMeeting = nil
            errorMessage = meetingStartFailureMessage(startResult)
            flowState = .error
            return
        }

        meeting.audioFileName = fileURL.lastPathComponent
        do {
            try MeetingStorage.shared.saveMeeting(meeting)
        } catch {
            _ = await recorder.stopRecording()
            try? FileManager.default.removeItem(at: directory)
            recorder.completeMeetingPersistence(meetingID: meeting.id)
            currentMeeting = nil
            errorMessage = "无法更新会议恢复记录：\(error.localizedDescription)"
            flowState = .error
            return
        }

        // micOnly bypasses SCStream entirely (no screen-recording permission, no system
        // audio): the recorder already drives the standalone AVAudioEngine mic tap. There
        // is no SCStream to fail, so onStreamError stays unset.
        if mode.needsSystemAudio {
            // Surface unrecoverable capture-stream errors to the UI (preserve content).
            audioCapture.onStreamError = { [self] error in
                Task { @MainActor in
                    await handleStreamFailure(error)
                }
            }

            do {
                try await startAudioCapture(mode: mode)
            } catch {
                audioCapture.onStreamError = nil
                _ = await recorder.stopRecording()
                await audioCapture.stopCapture()
                try? FileManager.default.removeItem(at: directory)
                recorder.completeMeetingPersistence(meetingID: meeting.id)
                currentMeeting = nil
                errorMessage = "启动录音失败：\(error.localizedDescription)"
                flowState = .error
                return
            }
        }

        recorder.startLiveTranscription()
        currentMeeting = meeting
        recorder.completeRecordingStart(meetingID: meeting.id)
        lastAutoSavedAt = Date()
        autoSaveFailed = false
        flowState = .recording
    }

    private func meetingStartFailureMessage(_ result: MeetingRecordingStartResult) -> String {
        switch result {
        case .started:
            return ""
        case .alreadyRecording:
            return "已有会议录音正在进行。"
        case .fileFailure(let reason):
            return "无法创建录音文件：\(reason)"
        case .microphoneFailed(.invalidInputFormat), .microphoneFailed(.unavailable):
            return "启动录音失败：未检测到可用麦克风。"
        case .microphoneFailed(.cancelled):
            return "麦克风启动已取消，录音未开始。"
        case .microphoneFailed(.engineStartFailed):
            return "启动录音失败：麦克风无法启动。"
        case .microphoneTimedOut:
            return "麦克风启动超时，录音未开始；音频系统仍在清理。"
        case .microphoneBusy:
            return "麦克风正被另一项录音操作占用。"
        case .microphoneWorkerPoisoned:
            return "上次麦克风操作仍在清理，请稍后重试。"
        }
    }

    /// SCStream stopped with an error during recording. Per the orange/red two-level
    /// semantics (B3): if the microphone is still usable, DEGRADE to mic-only and KEEP
    /// recording behind a persistent orange banner — never lose the rest of the meeting.
    /// Only when recording truly cannot continue do we perform a fatal stop (red error)
    /// while preserving everything already captured.
    @MainActor
    private func handleStreamFailure(_ error: Error) async {
        guard flowState == .recording, recorder.isRecording, var meeting = currentMeeting else { return }
        // Allow re-arming so a later mic failure (degraded mode) can still surface.
        audioCapture.onStreamError = nil

        // The system-audio (SCStream) path is gone; tear it down but keep the recorder running.
        Task { await audioCapture.stopCapture() }

        // Degradable case: mic still available → continue mic-only with a persistent orange bar.
        if await recorder.degradeToMicOnly() {
            // Recording continues; no finalize, no content loss. Banner is driven by
            // recorder.degradedToMicOnly. Clear any stale red error.
            errorMessage = nil
            return
        }

        // Non-degradable: cannot continue → fatal stop, preserve recorded content (red error).
        // MAJOR-2: converge status the SAME way stopRecording does — cancel the autosave debounce
        // (so a stale .recording snapshot can't clobber the terminal state) and immediately write
        // status=.finalizing, so a crash during summary generation is NOT reconciled back to
        // .recording on next launch.
        recorder.cancelAutoSave()

        let stopResult = await recorder.stopRecording()
        guard let result = stopResult.payload else {
            let persistence = MeetingStorage.shared.updateMeetingResult(id: meeting.id) {
                $0.status = .interrupted
            }
            if case .written = persistence {
                recorder.completeMeetingPersistence(meetingID: meeting.id)
                errorMessage = "录音意外中断（\(error.localizedDescription)）。"
            } else {
                errorMessage = "录音意外中断，且中断状态写盘失败。"
            }
            flowState = .error
            return
        }

        meeting.duration = result.duration
        meeting.status = .finalizing
        currentMeeting = meeting
        let persistence = MeetingStorage.shared.updateMeetingResult(id: meeting.id) {
            $0.status = .finalizing
            $0.duration = result.duration
        }
        guard case .written = persistence else {
            errorMessage = "录音已停止，但最终状态写盘失败；请释放磁盘空间后重试退出。"
            flowState = .error
            return
        }
        errorMessage = "录音意外中断（\(error.localizedDescription)），已保存中断前的内容。"
        flowState = .finalizing

        Task { await processRecording(meeting: meeting) }
    }

    private func stopRecording() {
        guard flowState == .recording, currentMeeting != nil else { return }
        flowState = .finalizing
        Task { @MainActor in
            await stopRecordingAndFinalize()
        }
    }

    @MainActor
    private func stopRecordingAndFinalize() async {
        guard var meeting = currentMeeting else { return }

        // Cancel any pending recorder-driven autosave so a stale .recording snapshot can never
        // overwrite the converging status below.
        recorder.cancelAutoSave()

        audioCapture.onStreamError = nil
        Task {
            await audioCapture.stopCapture()
        }

        let stopResult = await recorder.stopRecording()
        guard let result = stopResult.payload else {
            let persistence = MeetingStorage.shared.updateMeetingResult(id: meeting.id) {
                $0.status = .interrupted
            }
            if case .written = persistence {
                recorder.completeMeetingPersistence(meetingID: meeting.id)
                errorMessage = "停止录音失败。"
            } else {
                errorMessage = "停止录音失败，且中断状态写盘失败。"
            }
            flowState = .error
            return
        }

        meeting.duration = result.duration
        meeting.status = .finalizing
        currentMeeting = meeting
        // Converge status off .recording immediately so "stopped but crashed during summary"
        // is not recovered back to .recording on next launch.
        let persistence = MeetingStorage.shared.updateMeetingResult(id: meeting.id) {
            $0.status = .finalizing
            $0.duration = result.duration
        }
        guard case .written = persistence else {
            errorMessage = "录音已停止，但最终状态写盘失败；请释放磁盘空间后重试退出。"
            flowState = .error
            return
        }
        flowState = .finalizing

        Task {
            await processRecording(meeting: meeting)
        }
    }

    @MainActor
    private func processRecording(meeting: Meeting) async {
        var meeting = meeting

        // Ensure no debounced flush is still pending — the terminal saveMeeting below writes the
        // full final state and must not be clobbered by a stale .recording snapshot.
        recorder.cancelAutoSave()

        let finalization = await recorder.finalizeTranscription()
        meeting.segments = finalization.segments

        // Persist the failed-segment count (UI MAJOR-1): this signal must survive status convergence
        // so a partial-failure meeting (some audio never transcribed) keeps a visible "有失败分段"
        // indicator even after a good summary lands. 0 → nil so clean recordings stay unflagged.
        meeting.failedSegmentCount = finalization.failedSegmentCount > 0 ? finalization.failedSegmentCount : nil

        if meeting.segments.isEmpty && finalization.failedSegmentCount > 0 {
            meeting.status = .failed
            currentMeeting = meeting
            errorMessage = "所有已排队分段都未能识别成功。"
            flowState = .error
            do {
                try MeetingStorage.shared.saveMeeting(meeting)
                recorder.completeMeetingPersistence(meetingID: meeting.id)
            } catch {
                errorMessage = "最终转写已完成，但写盘失败：\(error.localizedDescription)"
            }
            return
        }

        if finalization.failedSegmentCount > 0 {
            errorMessage = "已保存会议记录，但仍有 \(finalization.failedSegmentCount) 段识别失败。"
            meeting.status = .failed
        } else {
            errorMessage = nil
            meeting.status = .summarizing
        }

        currentMeeting = meeting
        flowState = .summarizing

        // Derive a fallback title from the first segment now (used if no AI title is produced).
        if meeting.title.hasPrefix("会议 "), let first = meeting.segments.first {
            let preview = String(first.text.prefix(20))
            if !preview.isEmpty {
                meeting.title = preview + (first.text.count > 20 ? "..." : "")
            }
        }

        let canSummarize = LLMService.shared.isConfigured && !meeting.fullTranscript.isEmpty

        // Persist the (no-summary-yet) terminal state immediately so closing the window never loses
        // the transcript; the first-summary task below atomically merges the summary in when done.
        if meeting.status != .failed {
            meeting.status = canSummarize ? .summarizing : .completed
        }
        if !canSummarize {
            // No summary path: finalize as completed right away.
            if meeting.status != .failed { meeting.status = .completed }
            currentMeeting = meeting
            flowState = .completed
            do {
                try MeetingStorage.shared.saveMeeting(meeting)
                recorder.completeMeetingPersistence(meetingID: meeting.id)
            } catch {
                errorMessage = "会议转写已完成，但写盘失败：\(error.localizedDescription)"
                flowState = .error
            }
            return
        }

        // —— First-summary generation (hosted on the recorder so closing the window keeps it
        //    running and persisting; the "跳过摘要" button calls recorder.skipFirstSummary()). ——
        currentMeeting = meeting
        do {
            try MeetingStorage.shared.saveMeeting(meeting)
            recorder.completeMeetingPersistence(meetingID: meeting.id)
        } catch {
            errorMessage = "会议转写已完成，但写盘失败：\(error.localizedDescription)"
            flowState = .error
            return
        }

        let meetingID = meeting.id
        // Precedence: speaker (person) attribution is more specific than source (channel); prefer it
        // when ≥2 speakers exist, else source-tagged, else plain. (At first-summary time diarization
        // usually hasn't run yet, so this is normally .source/.none — but kept consistent + safe.)
        let attribution: LLMService.SummaryAttribution
        let transcript: String
        if meeting.speakerCount > 1 {
            attribution = .speaker
            transcript = meeting.speakerTaggedTranscript
        } else if meeting.hasSourceLabels {
            attribution = .source
            transcript = meeting.sourceTaggedTranscript
        } else {
            attribution = .none
            transcript = meeting.fullTranscript
        }
        let titleTranscript = meeting.fullTranscript
        let isDefaultTitle = meeting.title.hasPrefix("会议 ")
        let provider = LLMService.shared.configuredProvider
        let preserveFailed = (meeting.status == .failed)

        recorder.firstSummaryTask?.cancel()
        recorder.isGeneratingFirstSummary = true
        recorder.firstSummaryError = nil
        recorder.firstSummaryTask = Task { @MainActor in
            var generatedSummary: MeetingSummary?
            var generatedTitle: String?
            var genError: String?
            do {
                async let titleTask = try? LLMService.shared.generateMeetingTitleAndTags(transcript: titleTranscript)
                let summary: MeetingSummary
                if provider == .ollamaNative {
                    summary = try await LLMService.shared.summarizeMeeting(
                        transcript: transcript, attribution: attribution)
                } else {
                    summary = try await LLMService.shared.summarizeMeetingStreaming(
                        transcript: transcript, attribution: attribution) { _ in }
                }
                generatedSummary = summary
                if let t = await titleTask?.title, !t.isEmpty { generatedTitle = t }
            } catch is CancellationError {
                // "跳过摘要" or task cancelled: leave summary nil, finalize as completed below.
            } catch {
                genError = "会议摘要生成失败：\(error.localizedDescription)"
            }

            // Atomic write-back: merge summary (+ AI title only if still the default) into whatever
            // is on disk; converge status to completed unless this was a failed/interrupted session.
            // A failed session was already persisted as `.failed` by processRecording (and
            // updateMeeting only converges .summarizing→.completed), so the on-disk status is the
            // source of truth for the post-completion UI refresh below — no `preserveFailed` needed.
            _ = preserveFailed
            MeetingStorage.shared.updateMeeting(id: meetingID) { m in
                if let s = generatedSummary { m.summary = s }
                if let t = generatedTitle, isDefaultTitle,
                   (m.title.isEmpty || m.title.hasPrefix("会议 ")) {
                    m.title = t
                }
                // MAJOR-3: converge to `.completed` when a summary actually landed AND content
                // exists. A recovered `.interrupted` meeting or a pure summary-failure should not
                // keep a red/orange badge once it summarizes fine. With no summary (skip / error)
                // the status is left as-is (a fully-failed session stays `.failed`).
                //
                // UI MAJOR-1 (R4 review): `.failed` covers TWO cases — pure summary failure (no
                // residual data loss) AND partial transcription failure where `failedSegmentCount
                // > 0` means some audio was permanently lost. Converging the latter to `.completed`
                // would flip the red "有失败分段" badge to green and HIDE real data loss. So
                // `.failed`→`.completed` is gated on `!m.hasFailedSegments`; a meeting that lost
                // segments stays `.failed` (its banner/indicator persists) even with a good summary.
                if generatedSummary != nil, !m.segments.isEmpty {
                    switch m.status {
                    case .summarizing, .interrupted:
                        m.status = .completed
                    case .failed:
                        if !m.hasFailedSegments { m.status = .completed }
                    default:
                        break
                    }
                } else if m.status == .summarizing {
                    m.status = .completed
                }
            }

            recorder.isGeneratingFirstSummary = false
            recorder.firstSummaryError = genError
            recorder.firstSummaryTask = nil

            // MAJOR-1: do NOT mutate this view's captured @State from the detached task (the
            // MeetingWindow struct value captured here can be stale post-close). Persist + post;
            // the still-open window refreshes its UI by observing `.meetingDidUpdate` (see body's
            // onReceive → applyFirstSummaryUpdate), reading the freshly-written disk state and the
            // recorder's `firstSummaryError`.
            NotificationCenter.default.post(name: .meetingDidUpdate, object: meetingID)
        }
    }

    /// Refresh the still-open recording window from the freshly-written disk state after the
    /// recorder-hosted first-summary task completes. Replaces the old captured-@State mutation
    /// (MAJOR-1): reads the source-of-truth meeting from disk + the recorder's error, then drives
    /// `currentMeeting` / `errorMessage` / `flowState` on this live view instance.
    @MainActor
    private func applyFirstSummaryUpdate(id: UUID) {
        guard currentMeeting?.id == id else { return }
        // Only react once the first-summary task has actually settled; ignore unrelated posts
        // (e.g. a detail-window regenerate) that arrive while we're still generating.
        guard !recorder.isGeneratingFirstSummary else { return }
        if let fresh = MeetingStorage.shared.loadMeeting(id: id) {
            currentMeeting = fresh
        }
        errorMessage = recorder.firstSummaryError
        if flowState == .summarizing { flowState = .completed }
    }

    // MARK: - Audio Capture

    private func startAudioCapture(mode: RecordingMode) async throws {
        // systemOnly records system audio only (no SCStream mic output); otherwise system + mic.
        let options: CaptureOptions = mode.needsMicrophone ? .systemAndMic : .systemOnly
        if captureAllAudio {
            try await audioCapture.startCaptureAllAudio(options: options)
        } else {
            let apps = availableApps.filter { app in
                guard let bundleID = app.bundleIdentifier as String? else { return false }
                return selectedApps.contains(bundleID)
            }
            if apps.isEmpty {
                try await audioCapture.startCaptureAllAudio(options: options)
            } else {
                try await audioCapture.startCapture(apps: apps, options: options)
            }
        }
    }

    private func loadRunningApps() async {
        isLoadingApps = true
        defer { isLoadingApps = false }
        do {
            availableApps = try await audioCapture.getRunningApps()
                .sorted { $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending }
        } catch {
            print("[MeetingWindow] Failed to load running apps: \(error)")
            availableApps = []
        }
    }

    // MARK: - Post-Recording Actions

    private func copyTranscriptToClipboard(_ meeting: Meeting) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(meeting.fullTranscript, forType: .string)
    }

    private func exportMeeting(_ meeting: Meeting) {
        // Consolidated onto the shared exporter (txt, full minutes + source-tagged transcript) —
        // replaces the old inline single-format NSSavePanel logic.
        MeetingExportCoordinator.presentSavePanel(
            meeting: meeting,
            format: .plainText,
            includeSummary: true,
            includeTranscript: true,
            anchorWindow: NSApp.keyWindow
        ) { result in
            if case .failure(let err) = result {
                MeetingExportCoordinator.presentError(err, anchorWindow: NSApp.keyWindow)
            }
        }
    }

    private func resetToIdle() {
        flowState = .idle
        currentMeeting = nil
        errorMessage = nil
        systemAudioWarningDismissed = false
        micSignalWarningDismissed = false
        startedMicOnlyByPermission = false
        recorder.cancelAutoSave()
        lastAutoSavedAt = nil
        autoSaveFailed = false
        Task { await refreshPermissions() }
    }

    // MARK: - Crash-safe incremental autosave (Feature B)
    //
    // R1-revision BLOCKER-1: incremental persistence now lives in MeetingRecorder
    // (scheduleAutoSave / cancelAutoSave / flushAutoSaveSynchronously), driven by the segment-
    // finalization path + the duration-timer heartbeat, so it keeps firing regardless of whether
    // this window is open. The view only subscribes to recorder.onAutoSaveResult for the indicator.

    /// Synchronous flush on app termination (redundant safety net; AppDelegate.applicationShould-
    /// Terminate is the primary path). Delegates to the recorder so it works even with no window.
    private func syncFlushForTermination() {
        guard recorder.hasActiveMeetingLifecycle else { return }
        recorder.flushAutoSaveSynchronously()
    }

    // MARK: - Helpers

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let totalSeconds = Int(seconds)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    private func formattedNow() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date())
    }

    private func meetingDirectory(for meeting: Meeting) -> URL {
        MeetingStorage.shared.meetingDirectory(for: meeting)
    }

    private func iconForApp(bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
