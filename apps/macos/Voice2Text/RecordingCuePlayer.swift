import AppKit
import Foundation

enum RecordingCueEvent: Equatable {
    case startListening
    case stopListening
    case segmentInserted
}

protocol RecordingCuePlaying: AnyObject {
    var isAvailable: Bool { get }
    var unavailableReason: String? { get }
    func play(_ event: RecordingCueEvent)
}

struct AudioInputDeviceDescriptor: Equatable, Sendable {
    let id: UInt32
    let uid: String?
    let name: String
    let inputChannelCount: Int
    let isSystemDefault: Bool
    let nominalSampleRate: Double?

    init(
        id: UInt32,
        uid: String?,
        name: String,
        inputChannelCount: Int,
        isSystemDefault: Bool,
        nominalSampleRate: Double? = nil
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.inputChannelCount = inputChannelCount
        self.isSystemDefault = isSystemDefault
        self.nominalSampleRate = nominalSampleRate
    }

    var isUsableInput: Bool { inputChannelCount > 0 }
}

enum InputDeviceSelectionRole: Equatable, Sendable {
    case preferred
    case systemDefaultFallback
}

enum InputDeviceFallbackReason: Equatable, Sendable {
    case preferredUnavailable
    case preferredNotReady
}

struct ActiveInputDevice: Equatable, Sendable {
    let id: UInt32
    let uid: String?
    let name: String
    let selectionRole: InputDeviceSelectionRole
    let fallbackReason: InputDeviceFallbackReason?
}

struct PreferredInputDeviceResolution: Equatable, Sendable {
    let device: AudioInputDeviceDescriptor
    let selectionRole: InputDeviceSelectionRole
    let fallbackReason: InputDeviceFallbackReason?
    let shouldPersistUID: Bool
}

enum PreferredInputDeviceResolver {
    static let discoveryName = "External USB Mic"

    static func resolve(
        devices: [AudioInputDeviceDescriptor],
        persistedUID: String?,
        discoveryName: String = discoveryName
    ) -> PreferredInputDeviceResolution? {
        let usable = devices.filter(\.isUsableInput)
        let normalizedUID = persistedUID?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let normalizedUID, !normalizedUID.isEmpty,
           let saved = usable.first(where: { $0.uid == normalizedUID }) {
            return PreferredInputDeviceResolution(
                device: saved,
                selectionRole: .preferred,
                fallbackReason: nil,
                shouldPersistUID: false
            )
        }

        let normalizedName = normalize(discoveryName)
        let namedMatches = usable.filter { normalize($0.name) == normalizedName }
        if let discovered = namedMatches.first(where: \.isSystemDefault)
            ?? namedMatches.sorted(by: stableDeviceOrder).first {
            return PreferredInputDeviceResolution(
                device: discovered,
                selectionRole: .preferred,
                fallbackReason: nil,
                shouldPersistUID: discovered.uid != nil && discovered.uid != normalizedUID
            )
        }

        guard let systemDefault = usable.first(where: \.isSystemDefault) else { return nil }
        return PreferredInputDeviceResolution(
            device: systemDefault,
            selectionRole: .systemDefaultFallback,
            fallbackReason: .preferredUnavailable,
            shouldPersistUID: false
        )
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func stableDeviceOrder(
        _ lhs: AudioInputDeviceDescriptor,
        _ rhs: AudioInputDeviceDescriptor
    ) -> Bool {
        let leftUID = lhs.uid ?? ""
        let rightUID = rhs.uid ?? ""
        if leftUID != rightUID { return leftUID < rightUID }
        return lhs.id < rhs.id
    }
}

struct ContinuousAudioStartRequest: Equatable, Sendable {
    let generation: UInt64
    let timeout: TimeInterval
    let transcriptionMode: TranscriptionMode
    let preferredInputDeviceUID: String?
    /// 语音输入切段设置（startListening 快照）。默认能量法，未传入时行为不变。
    var segmentation: DictationSegmentationSettings = .energyDefault
}

enum ContinuousAudioStartFailure: Equatable, Sendable {
    case permissionDenied
    case noInputDevice
    case invalidInputFormat
    case deviceBindingFailed
    case inputStreamNotReady
    case engineStartFailed
}

enum ContinuousAudioStartResult: Equatable, Sendable {
    case started(ActiveInputDevice)
    case failed(ContinuousAudioStartFailure)
    case timedOut
    case cancelled
    case busy
    case workerPoisoned
}

enum ContinuousAudioCancellationResult: Equatable, Sendable {
    case retired
    case requiresStop
    case timedOut
}

enum AudioSegmentDiscardReason: Equatable, Sendable {
    case tooShort
    case lowEnergy
}

struct AudioSegmentDiscardInfo: Equatable, Sendable {
    let reason: AudioSegmentDiscardReason
    let bytes: Int
    let rms: Float
}

struct ContinuousAudioStopPayload: Equatable, Sendable {
    let remainingAudio: Data?
    let discard: AudioSegmentDiscardInfo?
}

enum ContinuousAudioStopResult: Equatable, Sendable {
    case stopped(ContinuousAudioStopPayload)
    case timedOut(ContinuousAudioStopPayload)
    case busy
    case workerPoisoned
}

enum AudioEngineRestartReason: Equatable, Sendable {
    case watchdog
    case configChange
}

enum AudioEngineRecoveryEvent: Equatable, Sendable {
    case recovering(reason: AudioEngineRestartReason)
    case recovered(
        reason: AudioEngineRestartReason,
        inputDevice: ActiveInputDevice,
        shouldPersistUID: Bool
    )
    case inputUnavailable(reason: AudioEngineRestartReason, failure: ContinuousAudioStartFailure)
    case failed(reason: AudioEngineRestartReason)
    case timedOut(reason: AudioEngineRestartReason)
}

protocol ContinuousAudioRecording: AnyObject {
    var onSegmentReady: ((Data) -> Void)? { get set }
    var activeInputDevice: ActiveInputDevice? { get }
    func startContinuousRecording(request: ContinuousAudioStartRequest) async -> ContinuousAudioStartResult
    func cancelPendingStart(generation: UInt64, timeout: TimeInterval) async -> ContinuousAudioCancellationResult
    func stopContinuousRecording(timeout: TimeInterval) async -> ContinuousAudioStopResult
    func waitUntilHALAvailable() async
}

protocol RecordingIndicatorControlling: AnyObject {
    func showRecording()
    func showRecovering()
    func showProcessing()
    func hide()
    func reposition()
    func flashSuccess()
    func flashWarning(color: NSColor)
    // R2 hybrid: continuous blue "provisional" phase (decoupled from per-diff events).
    func enterProvisionalPhase()
    func exitProvisionalPhase()
    /// No capsule this session → a lost caret parks the dot instead of hiding it.
    func setParksWhenCaretLost(_ parks: Bool)
}

extension RecordingIndicatorControlling {
    // Default no-op implementations so simple mocks/conformers need not implement the R4/R2 extras.
    func flashSuccess() {}
    func flashWarning(color: NSColor) {}
    func showRecovering() {}
    func enterProvisionalPhase() {}
    func exitProvisionalPhase() {}
    func setParksWhenCaretLost(_ parks: Bool) {}
}

final class SystemRecordingCuePlayer: RecordingCuePlaying {
    static let shared = SystemRecordingCuePlayer()

    private let startCue: NSSound?
    private let stopCue: NSSound?
    private let segmentCue: NSSound?
    let unavailableReason: String?
    // Availability gates start/stop only — the optional per-segment cue degrades silently and must
    // NOT pull `isAvailable` to false (existing cue tests assert on start/stop only).
    var isAvailable: Bool { startCue != nil && stopCue != nil }

    init(bundle: Bundle = .main) {
        let startResult = Self.loadSound(named: "recording-start", bundle: bundle)
        let stopResult = Self.loadSound(named: "recording-stop", bundle: bundle)
        startCue = startResult.sound
        stopCue = stopResult.sound
        // Optional: missing recording-segment.caf is fine — no failureReason recorded.
        segmentCue = Self.loadSound(named: "recording-segment", bundle: bundle).sound

        let failures = [startResult.failureReason, stopResult.failureReason].compactMap { $0 }
        unavailableReason = failures.isEmpty ? nil : "提示音不可用：\(failures.joined(separator: "；"))"
    }

    func play(_ event: RecordingCueEvent) {
        let sound: NSSound?
        switch event {
        case .startListening:
            sound = startCue
        case .stopListening:
            sound = stopCue
        case .segmentInserted:
            sound = segmentCue
        }

        guard let sound else { return }
        sound.stop()  // Reset to beginning if already playing
        sound.play()
    }

    private static func loadSound(named name: String, bundle: Bundle) -> (sound: NSSound?, failureReason: String?) {
        guard let url = bundle.url(forResource: name, withExtension: "caf") else {
            print("[RecordingCuePlayer] Missing bundled sound: \(name).caf")
            return (nil, "App 包内缺少 \(name).caf")
        }

        guard let sound = NSSound(contentsOf: url, byReference: true) else {
            print("[RecordingCuePlayer] Failed to load \(name).caf")
            return (nil, "无法加载 \(name).caf")
        }
        return (sound, nil)
    }
}

extension AudioRecorder: ContinuousAudioRecording {}
extension RecordingIndicatorWindow: RecordingIndicatorControlling {}
