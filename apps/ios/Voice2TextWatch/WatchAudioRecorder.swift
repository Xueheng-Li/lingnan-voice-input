#if os(watchOS)
import Foundation
import AVFoundation
import Observation
import os.log

// MARK: - Phase

/// Recorder phase. `.idle` = no take; `.recording`/`.paused` = an active take exists (same file).
enum WatchRecorderPhase: Equatable { case idle, recording, paused }

// MARK: - Errors / permission

enum WatchAudioRecorderError: Error, LocalizedError {
    case microphoneDenied
    case sessionConfigFailed(Error)
    case recorderInitFailed(Error)
    case notRecording

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:    return "麦克风权限被拒绝，无法录音"
        case .sessionConfigFailed: return "音频会话配置失败"
        case .recorderInitFailed:  return "录音器初始化失败"
        case .notRecording:        return "当前没有进行中的录音"
        }
    }
}

enum WatchMicPermission { case granted, denied, undetermined }

/// Best-effort classification of a hard interruption cause, for honest recovery copy.
/// watchOS `AVAudioSession` only exposes a coarse `reason` (and not for every interruption),
/// so anything we can't positively classify falls back to `.generic` ("被系统打断").
enum WatchInterruptionCause: Equatable {
    case incomingCall   // 来电
    case alarm          // 闹钟
    case siri           // Siri
    case generic        // 被系统打断 (not classifiable)
}

/// AVAudioRecorder-backed engine for the watch.
///
/// Writes a canonical RIFF/WAVE PCM 16k/mono/16-bit container (audioFormat=1, byte-compatible with
/// `ASRService` — zero conversion, zero header surgery). Records into `Documents/Recordings/{captureId}.wav`;
/// the caller (router) hands the finished URL to `WatchConnectivityManager.enqueueCapture`, which owns
/// moving it into the durable `Outbox/` and all deletion. The recorder never deletes the file.
///
/// Single deactivation point: `AVAudioSession.setActive(false, …)` appears ONLY on the stop path
/// (`finalizeStop`). Backgrounding never deactivates → recording survives wrist-down.
@Observable
final class WatchAudioRecorder: NSObject {

    static let shared = WatchAudioRecorder()

    // MARK: Tunables

    /// Mirror of the iOS `guard rawPCM.count > 1000`: any take shorter than this is an accidental
    /// tap → discarded, never reaching the outbox or the pending count. Shared min-duration constant.
    static let minimumDuration: TimeInterval = 0.3

    /// LinearPCM 16k/mono/16-bit, little-endian → AVAudioRecorder with a `.wav` URL emits a canonical
    /// RIFF/WAVE PCM file (RIFF/WAVE/`fmt `(audioFormat=1, 1ch, 16000Hz, 16-bit)/`data`). No salvage /
    /// header rewrite required; ASR multipart upload streams the bytes as-is.
    static let recorderSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),   // kAudioFormatLinearPCM is a UInt32 FourCharCode
        AVSampleRateKey: 16_000.0,                    // Double; matches ASRService 16k expectation
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,             // little-endian → standard WAV PCM
        AVLinearPCMIsNonInterleaved: false            // single channel; harmless, keep explicit
    ]

    // MARK: Observable state (router/UI read these)

    /// Phase mirror — the audio truth. Drives the View (Pause vs {Finish,Resume}).
    private(set) var phase: WatchRecorderPhase = .idle

    /// True iff a take exists (recording OR paused). Compatibility shim for all R2/R3 call sites
    /// (`router.stopRecording` guard, `reconcileOnForeground`, `presentChannelSelection`,
    /// `RecordingConfirmationView.isRecording`, interruption guard). A backgrounded paused take still
    /// counts as "has a take" → foreground reconcile keeps us on the confirm screen. DO NOT remove.
    var isRecording: Bool { phase != .idle }

    /// True iff the take is paused. The View binds this to choose Pause vs {Finish,Resume}.
    var isPaused: Bool { phase == .paused }

    private(set) var elapsed: TimeInterval = 0
    /// Set when a hard interruption (call/alarm/Siri) sealed the current take.
    private(set) var wasInterrupted: Bool = false
    /// captureId of the active recording (router builds matching metadata without string-parsing).
    private(set) var activeCaptureId: UUID?

    // MARK: Internal

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchAudioRecorder")
    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    private var currentCaptureId: UUID?
    private var tickTimer: Timer?
    private var interruptionObserver: NSObjectProtocol?

    /// Active-duration accounting (excludes paused gaps).
    /// `accumulatedActive` = active seconds banked from all COMPLETED segments (sealed at each pause).
    /// `segmentStart` = wall-clock start of the CURRENT recording segment, or nil while paused/idle.
    /// Current active elapsed = accumulatedActive + (segmentStart.map { now - $0 } ?? 0).
    private var accumulatedActive: TimeInterval = 0
    private var segmentStart: Date?

    /// Active recorded seconds so far, excluding paused gaps. Banked segments + the live one.
    private func activeElapsed() -> TimeInterval {
        accumulatedActive + (segmentStart.map { Date().timeIntervalSince($0) } ?? 0)
    }

    /// Channel snapshotted at start-of-record (race rule §5.2): travels unchanged into the metadata.
    private(set) var activeChannel: WatchCaptureChannel = .voiceMemo

    /// Invoked when a hard interruption seals a take (so the router can ENQUEUE it to the durable
    /// outbox — exactly like a user stop — and transition to `error(.interrupted)`). Set by the router.
    /// All identity fields the router needs to build `WatchCaptureMetadata` are passed through here
    /// BECAUSE `finalizeStop` clears `activeCaptureId`/`activeChannel`/`startDate` before this fires.
    /// `wasFinalized` == duration met the minimum, so a real outbox item should be produced; when
    /// false the recorder already left an undersized `Recordings/` file the router must delete.
    var onInterruption: ((_ url: URL,
                          _ captureId: UUID,
                          _ channel: WatchCaptureChannel,
                          _ recordedAt: Date,
                          _ duration: TimeInterval,
                          _ wasFinalized: Bool,
                          _ cause: WatchInterruptionCause) -> Void)?

    private override init() { super.init() }

    // MARK: - Permission probe

    static func currentMicPermission() -> WatchMicPermission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:      return .granted
        case .denied:       return .denied
        case .undetermined: return .undetermined
        @unknown default:   return .undetermined
        }
    }

    // MARK: - API

    /// Start recording for the given channel. Returns the file URL being written.
    /// Throws (esp. `.microphoneDenied`) BEFORE creating any file. The act of recording while
    /// `.undetermined` surfaces the system mic prompt (watchOS has no pre-prompt API).
    @MainActor
    @discardableResult
    func start(channel: WatchCaptureChannel) throws -> URL {
        // Permission: deny up front — never create an empty WAV.
        if Self.currentMicPermission() == .denied {
            throw WatchAudioRecorderError.microphoneDenied
        }

        do {
            try configureSession()
        } catch {
            throw WatchAudioRecorderError.sessionConfigFailed(error)
        }

        let captureId = UUID()
        let url: URL
        do {
            url = try Self.recordingsDirectory().appendingPathComponent("\(captureId.uuidString).wav")
        } catch {
            throw WatchAudioRecorderError.recorderInitFailed(error)
        }

        let rec: AVAudioRecorder
        do {
            rec = try AVAudioRecorder(url: url, settings: Self.recorderSettings)
        } catch {
            throw WatchAudioRecorderError.recorderInitFailed(error)
        }
        rec.delegate = self
        guard rec.record() else {
            throw WatchAudioRecorderError.recorderInitFailed(
                NSError(domain: "WatchAudioRecorder", code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "AVAudioRecorder.record() returned false"]))
        }

        recorder = rec
        currentURL = url
        currentCaptureId = captureId
        activeCaptureId = captureId
        activeChannel = channel
        accumulatedActive = 0
        segmentStart = Date()
        elapsed = 0
        wasInterrupted = false
        phase = .recording

        registerInterruptionObserver()
        startTicker()
        log.notice("start id=\(captureId.uuidString, privacy: .public) channel=\(channel.rawValue, privacy: .public)")
        return url
    }

    /// Pause the in-flight take. Freezes the file (AVAudioRecorder.pause keeps it open + armed) and
    /// banks the current segment's active seconds. No new file, no new captureId. Only acts from
    /// `.recording`. Session stays ACTIVE (no setActive(false)) so the take survives.
    @MainActor
    func pause() {
        guard phase == .recording, let rec = recorder else { return }
        // Bank the live segment BEFORE we lose its clock.
        if let s = segmentStart { accumulatedActive += Date().timeIntervalSince(s) }
        segmentStart = nil
        rec.pause()
        phase = .paused
        elapsed = accumulatedActive            // freeze the displayed value
        stopTicker()                            // no need to tick while frozen
        log.notice("pause id=\(self.activeCaptureId?.uuidString ?? "?", privacy: .public) active=\(self.accumulatedActive, format: .fixed(precision: 2))")
    }

    /// Resume the paused take by re-arming the SAME recorder → AVAudioRecorder appends to the SAME
    /// file. Restarts the segment clock. Only acts from `.paused`.
    @MainActor
    func resume() {
        guard phase == .paused, let rec = recorder else { return }
        guard rec.record() else {
            // Extremely rare: re-arm failed. Treat as a hard seal so audio isn't silently lost —
            // mirror the interruption path so the banked file still reaches the outbox.
            log.error("resume: AVAudioRecorder.record() returned false — sealing take")
            if let url = currentURL {
                let captureId = currentCaptureId ?? activeCaptureId ?? UUID()
                let channel = activeChannel
                let recordedAt = Date().addingTimeInterval(-accumulatedActive)
                let duration = finalizeStop(recorder: rec, url: url)
                wasInterrupted = true
                // Re-arm failure is an engine fault, not a call/alarm/Siri → generic cause.
                onInterruption?(url, captureId, channel, recordedAt, duration,
                                duration >= Self.minimumDuration, .generic)
            }
            return
        }
        segmentStart = Date()
        phase = .recording
        startTicker()
        log.notice("resume id=\(self.activeCaptureId?.uuidString ?? "?", privacy: .public)")
    }

    /// Stop and finalize. Returns the finished file URL + measured duration.
    /// After this returns, the caller MUST hand the URL to the outbox; the recorder no longer
    /// references the file. Throws `.notRecording` if not active.
    @MainActor
    @discardableResult
    func stop() throws -> (url: URL, duration: TimeInterval) {
        guard isRecording, let rec = recorder, let url = currentURL else {
            throw WatchAudioRecorderError.notRecording
        }
        let duration = finalizeStop(recorder: rec, url: url)
        return (url, duration)
    }

    // MARK: - Internal stop/finalize

    /// The SINGLE place that stops the recorder and deactivates the session. Returns the measured
    /// duration. Tears down timers/observers and clears active state so the recorder is reusable.
    @MainActor
    @discardableResult
    private func finalizeStop(recorder rec: AVAudioRecorder, url: URL) -> TimeInterval {
        // Authoritative active duration = banked segments + the live one (if still recording).
        // `rec.currentTime` ALSO excludes paused time; we prefer our accumulator (correct even
        // when stopping while paused, where currentTime is frozen).
        let active = activeElapsed()
        rec.stop()
        let duration = active > 0 ? active : 0

        stopTicker()
        removeInterruptionObserver()
        // SINGLE deactivation point.
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])

        phase = .idle
        elapsed = duration
        recorder = nil
        currentURL = nil
        currentCaptureId = nil
        activeCaptureId = nil
        accumulatedActive = 0
        segmentStart = nil
        log.notice("stop url=\(url.lastPathComponent, privacy: .public) duration=\(duration, format: .fixed(precision: 2))")
        return duration
    }

    // MARK: - Session

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord,
                                mode: .spokenAudio,
                                options: [.mixWithOthers])
        // Active BEFORE the app can background, so recording survives wrist-down.
        try session.setActive(true, options: [])
    }

    // MARK: - Interruption (R2: loss-safe, no resume)

    private func registerInterruptionObserver() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            self?.handleInterruption(note)
        }
    }

    private func removeInterruptionObserver() {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
    }

    @MainActor
    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }

        switch type {
        case .began:
            // Hard interruption while recording → seal the take via the SAME finalize path as stop.
            guard isRecording, let rec = recorder, let url = currentURL else { return }
            // Snapshot identity BEFORE finalizeStop nils captureId/channel/startDate — the router
            // needs these to build metadata and enqueue (loss-safe, like a user stop).
            let captureId = currentCaptureId ?? activeCaptureId ?? UUID()
            let channel = activeChannel
            let recordedAt = Date().addingTimeInterval(-activeElapsed())
            let cause = Self.classifyInterruption(note)
            log.notice("interruption .began cause=\(String(describing: cause), privacy: .public) — finalizing current take (no resume)")
            let duration = finalizeStop(recorder: rec, url: url)
            wasInterrupted = true
            let finalized = duration >= Self.minimumDuration
            onInterruption?(url, captureId, channel, recordedAt, duration, finalized, cause)

        case .ended:
            // R2: log only; resume is R8. Read shouldResume for R8 to build on.
            let shouldResume = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
            log.notice("interruption .ended shouldResume=\(shouldResume) (no auto-restart in R2)")

        @unknown default:
            break
        }
    }

    /// Best-effort cause classification from an `.began` interruption notification. watchOS exposes
    /// only a coarse, version-dependent `reason`; when it can't tell us, we return `.generic` so the
    /// recovery copy stays honest ("被系统打断") rather than inventing a cause.
    private static func classifyInterruption(_ note: Notification) -> WatchInterruptionCause {
        // `AVAudioSessionInterruptionReasonKey` is the only structured hint AVAudioSession gives.
        // It does NOT distinguish call/alarm/Siri on watchOS; treat its presence as "system took
        // the route/session", which we still surface as generic (no false specificity).
        if let rawReason = note.userInfo?["AVAudioSessionInterruptionReasonKey"] as? UInt,
           let reason = AVAudioSession.InterruptionReason(rawValue: rawReason) {
            switch reason {
            case .appWasSuspended: return .generic
            default:               return .generic
            }
        }
        return .generic
    }

    // MARK: - Ticker

    @MainActor
    private func startTicker() {
        stopTicker()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.phase == .recording else { return }
            self.elapsed = self.activeElapsed()
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTicker() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    // MARK: - File location

    private static func recordingsDirectory() throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    deinit {
        tickTimer?.invalidate()
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}

// MARK: - AVAudioRecorderDelegate

extension WatchAudioRecorder: AVAudioRecorderDelegate {
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        log.error("encode error: \(error?.localizedDescription ?? "unknown", privacy: .public)")
        wasInterrupted = true
    }

    // We drive stop explicitly; this is informational.
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        log.notice("didFinishRecording successfully=\(flag)")
    }
}
#endif
