import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ScreenCaptureKit

// MARK: - Delegate Protocol

protocol SystemAudioCaptureDelegate: AnyObject {
    /// - Parameter pts: presentation timestamp in seconds, on a common monotonic timeline
    ///   (CMClock host time). `.nan` when no usable PTS is available (macOS 14 mic fallback).
    func systemAudioCapture(_ capture: SystemAudioCapture, didOutputSystemAudio buffer: AVAudioPCMBuffer, pts: TimeInterval)
    func systemAudioCapture(_ capture: SystemAudioCapture, didOutputMicrophoneAudio buffer: AVAudioPCMBuffer, pts: TimeInterval)
}

// MARK: - SystemAudioCapture

/// Which audio streams the SCStream should deliver. Controlled by the user's `RecordingMode`.
/// `micOnly` mode never reaches `SystemAudioCapture` at all (the recorder bypasses SCStream
/// and runs the standalone AVAudioEngine mic tap directly), so it has no representation here.
struct CaptureOptions {
    var enableSystemAudio: Bool  // SCStream capturesAudio + .audio output
    var enableMicrophone: Bool   // macOS 15 SCStream .microphone output

    static let systemAndMic = CaptureOptions(enableSystemAudio: true, enableMicrophone: true)
    static let systemOnly = CaptureOptions(enableSystemAudio: true, enableMicrophone: false)
}

@Observable
class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {

    private(set) var isCapturing = false
    /// Legacy field kept for backward compatibility; mirrors `screenRecordingAuthorized`.
    private(set) var hasPermission = false

    /// Whether Screen Recording (kTCCServiceScreenCapture) is currently authorized.
    /// Backed by the synchronous, side-effect-free `CGPreflightScreenCaptureAccess()`.
    private(set) var screenRecordingAuthorized = false
    /// Whether the microphone (kTCCServiceMicrophone) is authorized (independent of screen recording).
    private(set) var micAuthorized = false
    /// Whether the screen-recording system prompt was triggered during this app launch.
    /// Used to surface the "authorized — please restart" guidance (SCK often needs a process
    /// restart before it actually receives samples after a fresh grant).
    private(set) var didRequestScreenRecordingThisLaunch = false

    /// macOS 15+: SCStream handles mic natively. macOS 13-14: caller must capture mic separately.
    var needsSeparateMicCapture: Bool {
        if #available(macOS 15.0, *) { return false }
        return true
    }

    weak var delegate: SystemAudioCaptureDelegate?

    /// Called when the stream stops unexpectedly (error, system event, etc.)
    var onStreamError: ((Error) -> Void)?

    private var stream: SCStream?
    private let audioQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.systemAudioCapture", qos: .userInteractive)

    // MARK: - Permission

    /// Synchronously refresh both authorization flags (no side effects, no prompts).
    @discardableResult
    func refreshAuthorization() -> (screen: Bool, mic: Bool) {
        let screen = CGPreflightScreenCaptureAccess()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let mic = (micStatus == .authorized)
        screenRecordingAuthorized = screen
        micAuthorized = mic
        hasPermission = screen
        return (screen, mic)
    }

    /// Trigger the Screen Recording system prompt (only effective the first time the user
    /// has never decided). The return value is unreliable right after a fresh grant — the
    /// authoritative truth is `CGPreflightScreenCaptureAccess()` — so it is only used to
    /// raise the dialog. Returns whether access is *immediately* available.
    @discardableResult
    func requestScreenRecording() -> Bool {
        didRequestScreenRecordingThisLaunch = true
        let granted = CGRequestScreenCaptureAccess()
        screenRecordingAuthorized = CGPreflightScreenCaptureAccess()
        hasPermission = screenRecordingAuthorized
        return granted && screenRecordingAuthorized
    }

    /// Trigger the microphone system prompt (effective when status is `.notDetermined`).
    /// Microphone grants take effect in the current process immediately.
    @discardableResult
    func requestMicrophone() async -> Bool {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        micAuthorized = granted
        return granted
    }

    /// Open the Screen Recording pane in System Settings.
    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Open the Microphone pane in System Settings.
    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Check screen recording permission. Uses the synchronous preflight as the primary
    /// signal, falling back to content enumeration as a secondary confirmation.
    func checkPermission() async {
        refreshAuthorization()
        if screenRecordingAuthorized {
            hasPermission = true
            return
        }
        // Secondary confirmation: enumeration may still succeed in edge cases.
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            hasPermission = true
            screenRecordingAuthorized = true
        } catch {
            hasPermission = false
            print("[SystemAudioCapture] Permission not granted: \(error.localizedDescription)")
        }
    }

    // MARK: - App Enumeration

    /// Get user-facing running applications suitable for audio capture.
    func getRunningApps() async throws -> [SCRunningApplication] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.applications.filter { app in
            // Filter out system processes: must have a bundle identifier and app name
            guard let bundleID = app.bundleIdentifier as String?,
                  bundleID.isEmpty == false,
                  app.applicationName.isEmpty == false else { return false }
            // Exclude our own app
            if bundleID == Bundle.main.bundleIdentifier { return false }
            // Exclude common system daemons
            let systemPrefixes = ["com.apple.dock", "com.apple.WindowManager",
                                  "com.apple.controlcenter", "com.apple.notificationcenterui"]
            return systemPrefixes.allSatisfy { bundleID.hasPrefix($0) == false }
        }
    }

    // MARK: - Capture Control

    /// Start capturing system audio from selected applications.
    func startCapture(apps: [SCRunningApplication], options: CaptureOptions = .systemAndMic) async throws {
        guard isCapturing == false else {
            print("[SystemAudioCapture] Already capturing")
            return
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw SystemAudioCaptureError.noDisplayFound
        }

        // App-specific filter: include only selected apps, exclude nothing extra
        let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        try await beginCapture(filter: filter, options: options)
    }

    /// Start capturing all system audio (display-based filter).
    func startCaptureAllAudio(options: CaptureOptions = .systemAndMic) async throws {
        guard isCapturing == false else {
            print("[SystemAudioCapture] Already capturing")
            return
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw SystemAudioCaptureError.noDisplayFound
        }

        // Capture entire display audio, excluding our own app
        let selfApp = content.applications.first { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let excludedApps = selfApp.map { [$0] } ?? []
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        try await beginCapture(filter: filter, options: options)
    }

    /// Stop the capture stream.
    func stopCapture() async {
        guard let stream else { return }
        do {
            try await stream.stopCapture()
            print("[SystemAudioCapture] Capture stopped")
        } catch {
            print("[SystemAudioCapture] Error stopping capture: \(error.localizedDescription)")
        }
        self.stream = nil
        isCapturing = false
    }

    // MARK: - Private: Stream Setup

    private func beginCapture(filter: SCContentFilter, options: CaptureOptions) async throws {
        let config = SCStreamConfiguration()

        // Audio config
        config.capturesAudio = options.enableSystemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2

        // macOS 15+: native microphone capture. NOTE: `microphoneCaptureDeviceID` is bound
        // ONCE here to the current default input device. SCStream provides NO reliable API to
        // hot-switch the mic device after startCapture — plugging/unplugging headphones mid-
        // recording will NOT make the SCStream mic follow the new system default. The mic
        // simply goes silent (surfaced via `micSignalMissing`). The AVAudioEngine separate-mic
        // path (macOS 14 / micOnly / auto-degrade) DOES follow the default via
        // AVAudioEngineConfigurationChange; only the SCStream mic path has this hard limit.
        if #available(macOS 15.0, *) {
            config.captureMicrophone = options.enableMicrophone
            if options.enableMicrophone, let micDevice = AVCaptureDevice.default(for: .audio) {
                config.microphoneCaptureDeviceID = micDevice.uniqueID
            }
        }

        // Minimal video config (SCK requires a display filter)
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1) // 1 fps

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        // Only subscribe to the system-audio output when system audio is requested; otherwise
        // SCStream would still deliver system buffers we'd have to discard.
        if options.enableSystemAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }

        if #available(macOS 15.0, *), options.enableMicrophone {
            try newStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
        }

        try await newStream.startCapture()
        self.stream = newStream
        isCapturing = true
        hasPermission = true
        screenRecordingAuthorized = true
        print("[SystemAudioCapture] Capture started")
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }

        // Both .audio and .microphone PTS come from the same CMClock host time, so their
        // difference is the real inter-stream offset used for alignment.
        let ptsCM = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pts = (ptsCM.isValid && ptsCM.isNumeric) ? ptsCM.seconds : Double.nan

        switch type {
        case .audio:
            if let pcmBuffer = convertToAudioBuffer(sampleBuffer) {
                delegate?.systemAudioCapture(self, didOutputSystemAudio: pcmBuffer, pts: pts)
            }
        case .microphone:
            if let pcmBuffer = convertToAudioBuffer(sampleBuffer) {
                delegate?.systemAudioCapture(self, didOutputMicrophoneAudio: pcmBuffer, pts: pts)
            }
        default:
            break // Ignore .screen samples
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        print("[SystemAudioCapture] Stream stopped with error: \(error.localizedDescription)")
        Task { @MainActor in
            self.isCapturing = false
            self.stream = nil
            self.onStreamError?(error)
        }
    }

    // MARK: - Audio Conversion

    /// Convert CMSampleBuffer from SCStream to AVAudioPCMBuffer.
    private func convertToAudioBuffer(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = sampleBuffer.formatDescription,
              let asbd = formatDescription.audioStreamBasicDescription else {
            return nil
        }

        var mutableASBD = asbd
        guard let avFormat = AVAudioFormat(streamDescription: &mutableASBD) else { return nil }

        guard let blockBuffer = sampleBuffer.dataBuffer else { return nil }

        let frameCount = AVAudioFrameCount(sampleBuffer.numSamples)
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: frameCount) else {
            return nil
        }
        pcmBuffer.frameLength = frameCount

        var dataLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                                  totalLengthOut: &dataLength, dataPointerOut: &dataPointer)
        guard status == kCMBlockBufferNoErr, let srcPtr = dataPointer else { return nil }

        let byteCount = min(dataLength, Int(frameCount) * Int(avFormat.streamDescription.pointee.mBytesPerFrame))
        memcpy(pcmBuffer.audioBufferList.pointee.mBuffers.mData, srcPtr, byteCount)

        return pcmBuffer
    }
}

// MARK: - Errors

enum SystemAudioCaptureError: LocalizedError {
    case noDisplayFound
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .noDisplayFound: return "No display found for audio capture"
        case .permissionDenied: return "Screen recording permission not granted"
        }
    }
}
