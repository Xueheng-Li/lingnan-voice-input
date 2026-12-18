import SwiftUI
import UIKit

// MARK: - Status Enum

enum KeyboardStatus: Equatable {
    case idle
    case activating   // Opening main app / waiting for background session
    case recording
    case processing
    case polishing    // LLM streaming AI polish in progress
    case done(String)

    var displayText: String {
        switch self {
        case .idle:             return "按住说话"
        case .activating:       return "正在启动..."
        case .recording:        return "松手停止..."
        case .processing:       return "转写中..."
        case .polishing:        return "AI 润色中..."
        case .done(let text):   return text
        }
    }
}

// MARK: - KeyboardView

struct KeyboardView: View {
    private let deleteHoldDelay: TimeInterval = 0.5
    private let deleteRepeatStartInterval: TimeInterval = 0.12
    private let deleteRepeatMinimumInterval: TimeInterval = 0.035
    private let deleteRepeatAccelerationStep: TimeInterval = 0.01

    let proxy: UITextDocumentProxy
    let advanceToNextInputMode: () -> Void
    let dismissKeyboard: () -> Void

    @State private var status: KeyboardStatus = .idle
    @State private var pollingTimer: Timer?
    @State private var pulseScale: CGFloat = 1.0
    @State private var deleteTimer: Timer?
    @State private var deleteCount: Int = 0
    @State private var didDeleteOnPress: Bool = false
    @State private var isDeletePressed: Bool = false
    @State private var aiRefineEnabled: Bool = SharedDefaults.shared.aiRefineEnabled
    @State private var isPressed: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // MARK: Top Bar
            topBar
                .padding(.horizontal, 8)
                .padding(.top, 6)
                .padding(.bottom, 4)

            // MARK: Status Text
            statusTextView
                .accessibilityIdentifier("KeyboardStatusText")
                .padding(.horizontal, 16)
                .padding(.bottom, 6)

            // MARK: Mic Button
            micButton
                .accessibilityIdentifier("KeyboardMicButton")
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            // MARK: Bottom Row
            bottomRow
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
        .onAppear {
            refreshSharedSettings()
            DarwinNotificationCenter.observe(DarwinNotificationCenter.sharedSettingsChanged) {
                DispatchQueue.main.async {
                    refreshSharedSettings()
                }
            }
        }
        .onDisappear {
            stopPolling()
            resetDeleteState()
            DarwinNotificationCenter.removeObserver(DarwinNotificationCenter.sharedSettingsChanged)
        }
        // Streaming AI polish: insert each token batch as it arrives
        .onReceive(NotificationCenter.default.publisher(for: .keyboardStreamingToken)) { _ in
            let token = SharedDefaults.shared.streamingToken
            guard !token.isEmpty else { return }
            proxy.insertText(token)
            status = .polishing
        }
        // Streaming complete: clear token, return to idle
        .onReceive(NotificationCenter.default.publisher(for: .keyboardStreamingComplete)) { _ in
            SharedDefaults.shared.streamingToken = ""
            status = .idle
            stopPolling()
        }
        // Keyboard reappeared after being hidden — reset stale processing state
        .onReceive(NotificationCenter.default.publisher(for: .keyboardResetIfStale)) { _ in
            refreshSharedSettings()
            switch status {
            case .processing, .polishing:
                // No transcription pending → safe to reset
                if !SharedDefaults.shared.transcriptionReady {
                    status = .idle
                    stopPolling()
                }
            default:
                break
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            Text("Voice2Text")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.secondary)

            Spacer()

            // @ button
            smallButton(label: "@") {
                proxy.insertText("@")
            }

            // Space bar
            Button {
                proxy.insertText(" ")
            } label: {
                Text("空格")
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Color(.systemBackground))
                    .cornerRadius(6)
            }

            // Delete button — tap to delete one char, hold to repeat with acceleration
            Text("\u{232B}")
                .font(.system(size: 16))
                .foregroundColor(.primary)
                .frame(width: 40, height: 34)
                .background(isDeletePressed ? Color(.systemGray5) : Color(.systemBackground))
                .cornerRadius(6)
                .scaleEffect(isDeletePressed ? 0.97 : 1.0)
                .accessibilityIdentifier("KeyboardDeleteButton")
                .accessibilityLabel("删除")
                .accessibilityHint("轻点删除一个字符，长按连续删除")
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard deleteTimer == nil else { return }
                            isDeletePressed = true
                            didDeleteOnPress = false
                            deleteCount = 0
                            // Start continuous deletion sooner so backspace feels more responsive.
                            deleteTimer = Timer.scheduledTimer(withTimeInterval: deleteHoldDelay, repeats: false) { _ in
                                didDeleteOnPress = true
                                startContinuousDelete()
                            }
                        }
                        .onEnded { _ in
                            // If continuous delete never started, it was a short tap — delete one char
                            if !didDeleteOnPress {
                                haptic(.light)
                                proxy.deleteBackward()
                            }
                            resetDeleteState()
                        }
                )
        }
    }

    private func smallButton(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 16))
                .foregroundColor(.primary)
                .frame(width: 40, height: 34)
                .background(Color(.systemBackground))
                .cornerRadius(6)
        }
    }

    // MARK: - Status Text

    private var statusTextView: some View {
        Text(status.displayText)
            .font(.system(size: 14))
            .foregroundColor(statusTextColor)
            .lineLimit(3)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 36)
    }

    private var statusTextColor: Color {
        switch status {
        case .idle:         return .secondary
        case .activating:   return .orange
        case .recording:    return .red
        case .processing:   return .blue
        case .polishing:    return .purple
        case .done:         return .primary
        }
    }

    // MARK: - Mic Button

    private var micButton: some View {
        HStack {
            Spacer()
            Image(systemName: micIconName)
                .font(.system(size: 28, weight: .medium))
                .foregroundColor(.white)
            Spacer()
        }
        .frame(height: 64)
        .background(micButtonColor)
        .cornerRadius(14)
        .scaleEffect(isRecordingState ? pulseScale : 1.0)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isPressed else { return }
                    isPressed = true
                    switch status {
                    case .idle, .done:
                        haptic(.medium)
                        startRecording()
                    default:
                        break
                    }
                }
                .onEnded { _ in
                    isPressed = false
                    guard case .recording = status else { return }
                    haptic(.heavy)
                    stopRecording()
                }
        )
        .onChange(of: isRecordingState) { _, recording in
            if recording {
                startPulse()
            } else {
                stopPulse()
            }
        }
    }

    private var micIconName: String {
        switch status {
        case .recording:    return "mic.fill"
        case .processing:   return "ellipsis"
        case .polishing:    return "wand.and.stars"
        default:            return "mic"
        }
    }

    private var micButtonColor: Color {
        switch status {
        case .recording:    return .red
        case .processing:   return .orange
        case .activating:   return .orange
        case .polishing:    return .purple
        default:            return Color(.darkGray)
        }
    }

    private var isRecordingState: Bool {
        if case .recording = status { return true }
        return false
    }

    // MARK: - Bottom Row

    private var bottomRow: some View {
        HStack(spacing: 8) {
            // Globe button
            Button {
                advanceToNextInputMode()
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: 18))
                    .foregroundColor(.primary)
                    .frame(width: 44, height: 38)
                    .background(Color(.systemBackground))
                    .cornerRadius(6)
            }

            Spacer()

            // AI Refine toggle
            Button {
                haptic(.light)
                let newValue = !SharedDefaults.shared.aiRefineEnabled
                SharedDefaults.shared.aiRefineEnabled = newValue
                aiRefineEnabled = newValue
                DarwinNotificationCenter.post(DarwinNotificationCenter.sharedSettingsChanged)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 11))
                    Text("AI")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundColor(aiRefineEnabled ? .white : .secondary)
                .padding(.horizontal, 10)
                .frame(height: 38)
                .background(aiRefineEnabled ? Color.purple : Color(.systemBackground))
                .cornerRadius(6)
            }
            .accessibilityIdentifier("AIRefineToggle")

            // Send button
            Button {
                handleSend()
            } label: {
                Text("发送")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 72, height: 38)
                    .background(sendButtonEnabled ? Color.blue : Color.gray)
                    .cornerRadius(6)
            }
            .accessibilityIdentifier("KeyboardSendButton")
            .disabled(!sendButtonEnabled)
        }
    }

    private var sendButtonEnabled: Bool {
        // Disabled during AI polish streaming — premature send would deliver incomplete text
        if case .polishing = status { return false }
        return true
    }

    // MARK: - Actions

    private func startRecording() {
        let shared = SharedDefaults.shared
        shared.clear()

        if shared.backgroundAudioActive {
            // Main app is alive in background, signal it to record
            shared.isRecordingRequested = true
            DarwinNotificationCenter.post(DarwinNotificationCenter.recordingRequested)
            status = .recording
            startPolling()
        } else {
            // Main app not running — iOS blocks keyboard extensions from opening URLs,
            // so we show a prompt instead.
            status = .done("请先打开 Voice2Text App，开启「键盘语音服务」")
        }
    }

    private func stopRecording() {
        let shared = SharedDefaults.shared
        shared.isRecordingRequested = false
        // Notify main app to stop recording via Darwin notification
        DarwinNotificationCenter.post(DarwinNotificationCenter.recordingRequested)
        status = .processing
    }

    private func handleSend() {
        haptic(.medium)
        // Simulate pressing Return/Enter key to send the message
        proxy.insertText("\n")
    }

    // MARK: - Polling

    private func startPolling() {
        stopPolling()
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            pollSharedState()
        }
    }

    private func stopPolling() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    private func pollSharedState() {
        let shared = SharedDefaults.shared

        // Check if transcription is ready — auto-insert into input field
        if shared.transcriptionReady, !shared.lastTranscription.isEmpty {
            let text = shared.lastTranscription
            proxy.insertText(text)
            shared.clear()
            status = .idle
            stopPolling()
            return
        }

        // Check if recording became active (for activating state)
        if case .activating = status {
            if shared.isRecordingActive {
                status = .recording
            }
        }

        // Check if recording stopped (main app finished)
        if case .recording = status {
            if !shared.isRecordingActive && !shared.isRecordingRequested {
                status = .processing
            }
        }
    }

    private func refreshSharedSettings() {
        aiRefineEnabled = SharedDefaults.shared.aiRefineEnabled
    }

    // MARK: - Continuous Delete with Acceleration

    private func startContinuousDelete() {
        deleteTimer?.invalidate()
        // First repeat char gets a clear haptic; subsequent repeats are silent to save battery
        if deleteCount == 0 {
            haptic(.medium)
        }
        proxy.deleteBackward()
        deleteCount += 1
        let interval = max(
            deleteRepeatMinimumInterval,
            deleteRepeatStartInterval - Double(deleteCount) * deleteRepeatAccelerationStep
        )
        deleteTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
            startContinuousDelete()
        }
    }

    private func resetDeleteState() {
        deleteTimer?.invalidate()
        deleteTimer = nil
        deleteCount = 0
        didDeleteOnPress = false
        isDeletePressed = false
    }

    // MARK: - Pulse Animation

    private func startPulse() {
        withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
            pulseScale = 1.04
        }
    }

    private func stopPulse() {
        withAnimation(.easeOut(duration: 0.2)) {
            pulseScale = 1.0
        }
    }

    // MARK: - Haptic Feedback

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }
}
