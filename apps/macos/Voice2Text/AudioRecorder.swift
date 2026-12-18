import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

enum TranscriptionMode: String, Sendable {
    case standard   // 1.8s silence threshold (current behavior)
    case realtime   // Dual trigger: 3s speech interval OR 0.6s silence
    case hybrid     // R2: dual-layer — Layer A provisional re-transcribe + Layer B commit
}

/// Pure, value-type voice-activity detector used by `AudioRecorder` to decide, per incoming audio
/// chunk, whether the stream is currently "active" (voiced). Replaces the old single-frame hard
/// threshold that caused mid-utterance over-segmentation (see AudioRecorder notes).
///
/// Three properties, all unit-tested via `step(...)`:
///  1. **Smoothing** — an EMA over chunk RMS so a single sub-chunk dip (plosive closure, glottal
///     stop, breath) can't, on its own, flip the state to silent.
///  2. **Hysteresis** — separate onset (high) and silence (low) thresholds. Entering speech needs
///     the smoothed RMS to exceed `onset`; leaving speech needs it to fall below `silenceFloor`.
///     A dip into the band `[silenceFloor, onset)` while already voiced keeps the segment alive.
///  3. **Contiguous active state** — `isActive` only flips false on a *sustained* low-energy run,
///     not on scattered low chunks; callers reset their silence clock on every active step.
///
/// Deterministic given a chunk-RMS sequence → fully testable without audio hardware.
struct SpeechActivityDetector {
    /// Smoothed (EMA) RMS. -1 means "uninitialised" (first chunk seeds it directly, no easing).
    private(set) var smoothedRMS: Float = -1
    /// Whether the detector currently believes the stream is voiced.
    private(set) var isActive: Bool = false

    /// Feed one chunk's instantaneous RMS plus the smoothing/hysteresis parameters.
    /// - Returns: `true` if the stream is active (voiced) AFTER processing this chunk.
    ///
    /// Pure aside from mutating `self` (which is the detector's own carried state) — no globals,
    /// no clock reads. Same inputs → same outputs, so synthetic energy sequences pin the behaviour.
    @discardableResult
    mutating func step(
        chunkRMS: Float,
        onset: Float,
        silenceFloor: Float,
        smoothing: Float
    ) -> Bool {
        // Seed or ease the EMA.
        if smoothedRMS < 0 {
            smoothedRMS = chunkRMS
        } else {
            smoothedRMS += smoothing * (chunkRMS - smoothedRMS)
        }

        // Hysteresis: onset to enter, silenceFloor to leave. While voiced, a dip that stays at or
        // above silenceFloor does NOT end the segment (soft consonant / breath / decay).
        if isActive {
            if smoothedRMS < silenceFloor {
                isActive = false
            }
        } else {
            if smoothedRMS > onset {
                isActive = true
            }
        }
        return isActive
    }

    /// Reset to the start-of-segment state (call when a new utterance begins).
    mutating func reset() {
        smoothedRMS = -1
        isActive = false
    }

    /// Map an estimated environment noise floor to the dynamic silence floor the detector should
    /// use this frame. Pure function → table-driven unit testable.
    ///
    /// `floor = clamp(noiseFloor * marginMultiplier, absoluteMin, absoluteMax)`
    /// - `marginMultiplier ~1.8`: the smoothed RMS must stay above the room noise by 1.8× to still
    ///   count as "voiced". Real speech/noise energy ratio is typically >3×, so genuine speech is
    ///   unaffected, while a pause that decays to room tone now reliably drops below the floor and
    ///   lets the silence clock grow. 1.8 leaves headroom for the noise floor's own jitter without
    ///   being so high it swallows soft speech.
    /// - `absoluteMin 0.006`: quiet-room backstop — slightly below the legacy fixed 0.009 so a clean
    ///   pause is even easier to detect, but still above pure digital/DC noise (avoids treating
    ///   silence-as-zero artefacts as voice).
    /// - `absoluteMax 0.045`: noisy-room cap — about the lower edge of typical soft speech RMS, so an
    ///   extremely loud room can't push the floor up to where quiet speech would be judged silent.
    static func dynamicSilenceFloor(
        noiseFloor: Float,
        marginMultiplier: Float = 1.8,
        absoluteMin: Float = 0.006,
        absoluteMax: Float = 0.045
    ) -> Float {
        let raw = max(noiseFloor, 0) * marginMultiplier
        return min(max(raw, absoluteMin), absoluteMax)
    }
}

/// Sliding low-percentile environment-noise-floor estimator. Pure value type; deterministic given a
/// chunk-RMS sequence → fully unit-testable without audio hardware.
///
/// Style: EMA-min — snap DOWN fast toward any newly-seen lower energy (the true room floor reveals
/// itself in gaps), creep UP slowly otherwise (so speech energy, fed only when the caller deems the
/// frame non-voiced, can't pollute the estimate). Chosen over a sorted percentile for O(1) / no
/// allocation / robustness to isolated spikes.
struct NoiseFloorEstimator {
    /// Quiet-room starting assumption. We do NOT seed from the first observed chunk, because a session
    /// can begin with the user already speaking (loud first frame) — seeding from that would push the
    /// dynamic floor up and suppress onset detection. Starting low (and snapping down fast) is safe:
    /// the attack term reaches a genuinely lower room floor within ~2 frames, while a loud first frame
    /// only creeps the estimate up slowly (release), so speech can't inflate it.
    static let initialQuietFloor: Float = 0.006
    /// Current noise-floor estimate. Seeded at the quiet baseline (see `initialQuietFloor`).
    private(set) var floor: Float = NoiseFloorEstimator.initialQuietFloor
    /// Downward attack: snap quickly to a lower observed energy (~2 frames to reach a new floor),
    /// so entering a quieter room / environment is tracked within ~0.2s.
    private let attack: Float = 0.5
    /// Upward release: creep up only very slowly, so even if a voiced frame slips through the caller's
    /// non-voiced gate it barely lifts the floor (speech can't inflate the noise estimate).
    private let release: Float = 0.02

    /// Feed one chunk's instantaneous RMS. Caller should only call this on NON-voiced frames so the
    /// estimate reflects true inter-speech gap energy (see AudioRecorder tap call site).
    mutating func step(chunkRMS: Float) {
        if chunkRMS < floor {
            floor += attack * (chunkRMS - floor)    // fast snap-down to the real floor
        } else {
            floor += release * (chunkRMS - floor)   // slow creep-up (resists speech contamination)
        }
    }

    /// Reset to the quiet-room baseline (call at session start/stop only — NOT per segment, so the
    /// estimate persists across committed boundaries and keeps adapting over a long session).
    mutating func reset() {
        floor = NoiseFloorEstimator.initialQuietFloor
    }
}

struct AudioRateTaggedPCMChunk: Equatable, Sendable {
    let pcmData: Data
    let sampleRate: Double
    let streamID: UInt64
}

enum AudioRateTaggedPCMAssembler {
    static func assemble(
        _ chunks: [AudioRateTaggedPCMChunk],
        targetSampleRate: Double
    ) -> Data? {
        guard targetSampleRate > 0 else { return nil }
        var output = Data()
        var runData = Data()
        var runSampleRate: Double?
        var runStreamID: UInt64?

        func appendRun() -> Bool {
            guard let sampleRate = runSampleRate, !runData.isEmpty,
                  let converted = convert(
                    runData,
                    from: sampleRate,
                    to: targetSampleRate
                  ) else {
                return runData.isEmpty
            }
            output.append(converted)
            return true
        }

        for chunk in chunks where !chunk.pcmData.isEmpty {
            guard chunk.sampleRate > 0, chunk.pcmData.count.isMultiple(of: 2) else { return nil }
            if runSampleRate == chunk.sampleRate, runStreamID == chunk.streamID {
                runData.append(chunk.pcmData)
                continue
            }
            guard appendRun() else { return nil }
            runData = chunk.pcmData
            runSampleRate = chunk.sampleRate
            runStreamID = chunk.streamID
        }
        guard appendRun() else { return nil }
        return output
    }

    private static func convert(_ data: Data, from sourceRate: Double, to targetRate: Double) -> Data? {
        guard !data.isEmpty, sourceRate > 0, targetRate > 0 else { return nil }
        if abs(sourceRate - targetRate) <= 0.5 { return data }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sourceRate,
            channels: 1,
            interleaved: false
        ), let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return nil
        }

        let sourceFrameCount = AVAudioFrameCount(data.count / MemoryLayout<Int16>.stride)
        guard let sourceBuffer = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: sourceFrameCount
        ), let sourceSamples = sourceBuffer.int16ChannelData?[0] else {
            return nil
        }
        sourceBuffer.frameLength = sourceFrameCount
        data.copyBytes(
            to: UnsafeMutableRawBufferPointer(
                start: sourceSamples,
                count: data.count
            )
        )

        let expectedFrames = ceil(Double(sourceFrameCount) * targetRate / sourceRate)
        let primeFrames = Double(
            converter.primeInfo.leadingFrames + converter.primeInfo.trailingFrames
        )
        let targetCapacity = AVAudioFrameCount(max(1, expectedFrames + primeFrames + 32))
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue

        var suppliedInput = false
        var signalledEndOfStream = false
        var output = Data()
        for _ in 0..<4 {
            guard let targetBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: targetCapacity
            ) else {
                return nil
            }
            var conversionError: NSError?
            let status = converter.convert(to: targetBuffer, error: &conversionError) { _, inputStatus in
                if !suppliedInput {
                    suppliedInput = true
                    inputStatus.pointee = .haveData
                    return sourceBuffer
                }
                signalledEndOfStream = true
                inputStatus.pointee = .endOfStream
                return nil
            }
            if let conversionError {
                print("[AudioRecorder] PCM conversion failed: \(conversionError)")
                return nil
            }
            guard status != .error,
                  let targetSamples = targetBuffer.int16ChannelData?[0] else {
                return nil
            }
            output.append(Data(
                bytes: targetSamples,
                count: Int(targetBuffer.frameLength) * MemoryLayout<Int16>.stride
            ))
            if status == .endOfStream || (signalledEndOfStream && targetBuffer.frameLength == 0) {
                return output
            }
        }
        print("[AudioRecorder] PCM conversion did not reach end of stream")
        return nil
    }
}

@Observable
class AudioRecorder: @unchecked Sendable {
    static let shared = AudioRecorder()

    struct CapturedAudioChunk {
        let pcmData: Data
        let rms: Float
    }

    private var activeHALSession: AudioHALSession?
    private var _activeInputDevice: ActiveInputDevice?
    private var audioChunks: [AudioRateTaggedPCMChunk] = []
    private var audioAcceptingGeneration: UInt64?

    private let lock = NSLock()
    private let stateLock = NSLock()
    private let callbackLock = NSLock()
    private var operationArbiter = AudioHALOperationArbiter()
    private var nextOperationID: UInt64 = 0
    private var pendingStart: PendingStart?
    private var pendingRestart: PendingRestart?
    private var pendingStop: PendingStop?
    private var availabilityWaiters: [OneShotResult<Void>] = []
    private let halPreparer: AudioHALPreparing
    private let deadlineScheduler: AudioDeadlineScheduling
    private let targetSampleRate: Double = 16000
    private let targetChannels: AVAudioChannelCount = 1

    private struct PendingStart {
        let operation: AudioHALOperation
        let result: OneShotResult<ContinuousAudioStartResult>
        var deadline: AudioDeadlineCancellation?
    }

    private struct PendingRestart {
        let operation: AudioHALOperation
        let reason: EngineRestartReason
        var deadline: AudioDeadlineCancellation?
    }

    private struct PendingStop {
        let operation: AudioHALOperation
        let result: OneShotResult<ContinuousAudioStopResult>
        let chunks: [AudioRateTaggedPCMChunk]
        var deadline: AudioDeadlineCancellation?
    }

    // Silence detection
    private var _onSegmentReady: ((Data) -> Void)?
    var onSegmentReady: ((Data) -> Void)? {
        get { withCallbackLock { _onSegmentReady } }
        set { withCallbackLock { _onSegmentReady = newValue } }
    }

    // R2 hybrid dual-layer callbacks (concrete class only — NOT in the ContinuousAudioRecording
    // protocol, so the existing test mock stays unchanged). standard/realtime keep using onSegmentReady.
    /// Layer A: a partial interval elapsed — AppState should re-transcribe the CURRENT accumulated
    /// utterance. Fired on the main-thread `checkSilence` tick (not the tap thread).
    private var _onProvisionalTick: (() -> Void)?
    var onProvisionalTick: (() -> Void)? {
        get { withCallbackLock { _onProvisionalTick } }
        set { withCallbackLock { _onProvisionalTick = newValue } }
    }
    /// Layer B: the utterance reached commit (silence threshold or duration cap), carrying the final
    /// WAV. `flushSegment()` has already cleared buffered chunks. Fired on the `checkSilence` tick.
    private var _onUtteranceCommit: ((Data) -> Void)?
    var onUtteranceCommit: ((Data) -> Void)? {
        get { withCallbackLock { _onUtteranceCommit } }
        set { withCallbackLock { _onUtteranceCommit = newValue } }
    }

    /// Silero hybrid only: the utterance reached commit but `flushSegment()` gated it out (too short /
    /// pure silence), so no `onUtteranceCommit` follows. AppState must still close the utterance — settle
    /// the provisional region and reset its Layer A snapshot baseline — or the next utterance diffs
    /// against a stale draft. Fired on the `checkSilence` tick (main thread). Energy sessions never fire it.
    private var _onUtteranceDiscarded: (() -> Void)?
    var onUtteranceDiscarded: (() -> Void)? {
        get { withCallbackLock { _onUtteranceDiscarded } }
        set { withCallbackLock { _onUtteranceDiscarded = newValue } }
    }

    /// Silero session fell back to energy segmentation (model load / inference failure, too slow, or a
    /// stuck VAD queue). Fired once per session on the `checkSilence` tick with a short reason.
    private var _onSegmentationFallback: ((String) -> Void)?
    var onSegmentationFallback: ((String) -> Void)? {
        get { withCallbackLock { _onSegmentationFallback } }
        set { withCallbackLock { _onSegmentationFallback = newValue } }
    }

    // R4: segment discard reporting (only on AudioRecorder concrete class — NOT in the
    // ContinuousAudioRecording protocol — so the existing test mock stays unchanged).
    typealias DiscardInfo = AudioSegmentDiscardInfo
    typealias DiscardReason = AudioSegmentDiscardReason
    /// Fired when a flushed segment is dropped by the byte/energy gate. May be invoked on the
    /// timer/main thread; AppState is responsible for hopping to main before touching UI state.
    private var _onSegmentDiscarded: ((DiscardInfo) -> Void)?
    var onSegmentDiscarded: ((DiscardInfo) -> Void)? {
        get { withCallbackLock { _onSegmentDiscarded } }
        set { withCallbackLock { _onSegmentDiscarded = newValue } }
    }
    private var _onEngineRecoveryEvent: ((AudioEngineRecoveryEvent) -> Void)?
    var onEngineRecoveryEvent: ((AudioEngineRecoveryEvent) -> Void)? {
        get { withCallbackLock { _onEngineRecoveryEvent } }
        set { withCallbackLock { _onEngineRecoveryEvent = newValue } }
    }

    // P1 capsule level meter (concrete class only — NOT in the ContinuousAudioRecording protocol).
    /// Latest chunk RMS, delivered on the MAIN thread at ≤ 20 Hz. Reuses the RMS the tap already computes
    /// for VAD — no extra HAL / AVAudioEngine call anywhere on this path.
    private var _onInputLevel: ((Float) -> Void)?
    var onInputLevel: ((Float) -> Void)? {
        get { withCallbackLock { _onInputLevel } }
        set {
            withCallbackLock { _onInputLevel = newValue }
            // G-7: the tap schedules no main-queue delivery at all while nobody listens (「仅光标圆点」).
            lock.lock()
            hasInputLevelSubscriber = newValue != nil
            lock.unlock()
        }
    }
    /// Guarded by `lock` (read by the tap in its locked section).
    private var hasInputLevelSubscriber = false
    /// Coalescing state for `onInputLevel` (guarded by `lock`): the tap only overwrites the latest value
    /// and schedules at most ONE pending main-queue delivery, so the main queue never piles up.
    private var latestInputLevelRMS: Float = 0
    private var inputLevelPublishPending = false
    private var lastInputLevelPublishAt: TimeInterval = 0
    private static let inputLevelPublishInterval: TimeInterval = 0.05

    private var lastSpeechTime: TimeInterval = 0
    private var hasSpeechInSegment = false
    private var silenceTimer: Timer?
    private let silenceThreshold: TimeInterval = 1.8
    private let energyThreshold: Float = 0.015

    // MARK: - Speech-activity detection (over-segmentation fix, round-2)
    //
    // Background: `lastSpeechTime` is the single timestamp that drives ALL three modes' silence
    // gating (`silenceDuration = now - lastSpeechTime`). The old logic stamped `lastSpeechTime`
    // whenever a SINGLE ~85ms native chunk's instantaneous RMS crossed a hard 0.015 threshold —
    // no smoothing, no hysteresis. During continuous speech the unvoiced consonants (s/f/h/x),
    // plosive closures, breaths and trailing decays make individual ~85ms chunks dip below 0.015;
    // a run of such dips silently advances `silenceDuration` toward 1.8s WITHOUT any true pause →
    // the recorder hard-cuts mid-utterance. (It is NOT literal "sum of scattered silence": it's a
    // time-since-last-speech-chunk measure, but because the per-chunk gate has zero hysteresis /
    // smoothing, a brief energy valley is treated identically to real silence.)
    //
    // Fix: feed each chunk's RMS into a smoothed, hysteretic activity detector. `lastSpeechTime`
    // is now stamped whenever the detector reports the stream is ACTIVE (voiced), so a transient
    // dip that stays above the *silence* floor (or hasn't lasted long enough) keeps the segment
    // alive and resets the silence clock — only a sustained drop below the silence floor lets
    // `silenceDuration` actually grow. This makes "contiguous silence", not "scattered low chunks",
    // the trigger.
    private var speechActivity = SpeechActivityDetector()
    /// R4 noise-floor adaptation. Estimates room tone in inter-speech gaps so the silence floor can
    /// track the real environment instead of a fixed constant. ROOT CAUSE of the R4 under-segmentation
    /// regression: the old fixed `speechSilenceFloor=0.009` is digital-silence/DC magnitude, BELOW
    /// real room noise (0.01–0.03 on-device), so during a pause the smoothed RMS never dropped below
    /// it → `isActive` never flipped false → `lastSpeechTime` was re-stamped every frame →
    /// `silenceDuration` stayed ≈0 → all three modes failed to close on silence. Now the floor is
    /// `clamp(estimatedNoiseFloor × 1.8, 0.006, 0.045)` (see `SpeechActivityDetector.dynamicSilenceFloor`).
    private var noiseFloorEstimator = NoiseFloorEstimator()
    /// Onset threshold (legacy / fallback). The live onset is now derived per-frame from the dynamic
    /// silence floor (`max(dynFloor * 1.6, 0.012)`) to keep the onset>floor hysteresis band in noisy
    /// rooms; this constant is retained only as a reference value.
    private static let speechOnsetThreshold: Float = 0.015
    /// Legacy fixed silence floor — kept only as a documented reference for the old behaviour. The
    /// detector now receives a DYNAMIC floor (noise-floor adaptive) per frame; do not reintroduce a
    /// fixed floor here (that was the under-segmentation regression).
    private static let speechSilenceFloor: Float = 0.009
    /// Absolute lower bound for the dynamic onset (quiet room): the onset must stay above the dynamic
    /// silence floor's hysteresis band but never drop so low a tiny click triggers a segment.
    private static let dynamicOnsetFloor: Float = 0.012
    /// Onset = `dynamicSilenceFloor × 1.6` (clamped ≥ `dynamicOnsetFloor`): keeps onset above the
    /// silence floor so the hysteresis band scales with the room (noisy room → higher onset, no false
    /// triggers on noise; quiet room → low onset, sensitive).
    private static let onsetOverFloorRatio: Float = 1.6
    /// EMA smoothing factor on per-chunk RMS. With ~85ms chunks, α=0.4 → ~0.18s effective time
    /// constant: enough to ride over a single sub-chunk glottal/plosive dip, short enough to react
    /// to a genuine pause within a fraction of the 1.8s window. Single-frame spikes can't flip state.
    private static let speechRMSSmoothing: Float = 0.4
    /// Minimum accumulated VOICED time inside a segment before it may be closed on silence. Guards
    /// against carving a micro-fragment out of a stray click/cough before real speech. Conservative
    /// 0.5s: comfortably shorter than any real utterance, long enough to reject sub-word blips.
    private static let minSpeechDurationToClose: TimeInterval = 0.5
    /// Relaxed energy floor for the FINAL (manual-stop) segment only. Auto-segments keep the 0.005
    /// gate to suppress ASR hallucination on near-silent flushes; the final segment is the user's
    /// explicit capture intent, so it only needs to clear pure-silence/DC (0.002) — a quiet trailing
    /// clause survives. Round-2 quiet-tail fix; pairs with round-1's lost-tail repair.
    private static let finalSegmentMinRMS: Float = 0.002
    /// Silero: queued-but-unanalysed audio above this (model load or first prediction stuck, disk busy)
    /// means the VAD cannot keep up → fall back to energy for the rest of the session.
    static let sileroMaxBacklog: TimeInterval = 2.0
    /// Silero idle trim keeps energy-voiced audio for the next segment, but never more than this.
    static let sileroMaxRetainedIdleAudio: TimeInterval = 12.0

    // Realtime transcription mode
    var transcriptionMode: TranscriptionMode = .standard
    private let realtimeSilenceThreshold: TimeInterval = 0.6
    private let maxSegmentInterval: TimeInterval = 3.0
    private var speechAccumulatedDuration: TimeInterval = 0
    private var lastBufferTime: TimeInterval = 0
    /// Accumulated VOICED time inside the CURRENT segment (guarded by `lock`). Used by the
    /// min-speech-duration close gate so a sub-0.5s blip can't be carved into its own segment.
    private var segmentVoicedDuration: TimeInterval = 0
    /// systemUptime of the previous tap callback (guarded by `lock`); used to attribute elapsed
    /// time to voiced/unvoiced for `segmentVoicedDuration`. 0 = no previous callback yet.
    private var lastActivityTapTime: TimeInterval = 0

    // R2 hybrid thresholds (Layer A re-transcribe cadence / Layer B commit triggers). Centrally tunable.
    private static let hybridPartialInterval: TimeInterval = 1.2   // Layer A re-transcribe interval
    private static let hybridCommitSilence: TimeInterval = 1.5     // Layer B silence-driven commit
    private static let hybridMaxUtterance: TimeInterval = 9.0      // Layer B duration cap (accumulated speech)
    private static let hybridMinSnapshotBytes = 9600               // ~0.3s @16k/mono/16bit; avoid micro-fragments
    /// Main-thread-only cadence anchor for Layer A ticks (checkSilence always runs on main → no lock).
    private var lastHybridPartialTickTime: TimeInterval = 0

    // One serial HAL slot for startup, stop, and self-heal. A timed-out operation stays in the
    // abandoned state until its worker returns, so retries cannot accumulate blocked HAL threads.
    private let engineQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.audioHAL", qos: .userInitiated)

    // Optional Silero VAD segmentation (DictationSegmentation.swift). Energy remains the default; with
    // Silero, the tap only enqueues the already-copied PCM chunk and all model work runs on `vadQueue`.
    // Silero replaces only the voiced/silence decision; checkSilence keeps each mode's timing triggers.
    private let sileroModelFactory: DictationSileroVAD.ModelFactory
    private let vadQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.dictationVAD", qos: .userInitiated)
    /// Session snapshot from the start request (guarded by `lock`).
    private var segmentationSettings: DictationSegmentationSettings = .energyDefault
    /// Live only while a Silero session is healthy (guarded by `lock`). Set to nil on session end or on
    /// the first failure, after which the session stays on energy segmentation.
    private var sileroVAD: DictationSileroVAD?

    // Session diagnostics
    private var sessionStartTime: TimeInterval = 0
    private var totalBufferCallbacks: Int = 0
    private var firstSpeechLogged: Bool = false

    // Engine health watchdog (R1) — all guarded by `lock`.
    private var lastBufferCallbackTime: TimeInterval = 0   // tap writes / tick reads
    private var lastEngineRestartTime: TimeInterval = 0    // backoff anchor
    private var engineRestartCount: Int = 0               // backoff + stats counter
    /// Consecutive restart failures (no successful start). Reset on success. Drives recovery-failed.
    private var consecutiveRestartFailures: Int = 0       // guarded by `lock`

    // Watchdog thresholds (R1, see implementation_plan「定稿阈值」).
    private static let stallThreshold: TimeInterval = 1.8
    private static let warmupGrace: TimeInterval = 1.0
    private static let restartBaseBackoff: TimeInterval = 1.5
    private static let restartMaxBackoff: TimeInterval = 8.0
    /// Consecutive successful-restart-without-recovery count threshold to surface degraded warning.
    private static let recoveryFailureWarnThreshold = 3

    init(
        halPreparer: AudioHALPreparing = SystemAudioHALPreparer(),
        deadlineScheduler: AudioDeadlineScheduling = DispatchAudioDeadlineScheduler(),
        sileroModelFactory: @escaping DictationSileroVAD.ModelFactory = { try SileroVADModel() }
    ) {
        self.halPreparer = halPreparer
        self.deadlineScheduler = deadlineScheduler
        self.sileroModelFactory = sileroModelFactory
    }

    var isRecording: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationArbiter.isLogicalSessionActive()
    }

    var activeInputDevice: ActiveInputDevice? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeInputDevice
    }

    private func isActive(generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationArbiter.isSessionAcceptingAudio(generation: generation)
    }

    private func isLogicalSessionActive(generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationArbiter.isLogicalSessionActive(generation: generation)
    }

    private func currentActiveGeneration() -> UInt64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationArbiter.activeGeneration
    }

    private func withCallbackLock<T>(_ body: () -> T) -> T {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        return body()
    }

    private func nextOperation(kind: AudioHALOperation.Kind, generation: UInt64) -> AudioHALOperation {
        nextOperationID &+= 1
        return AudioHALOperation(id: nextOperationID, generation: generation, kind: kind)
    }

    /// Main thread: hand the most recent RMS to the subscriber and clear the pending flag.
    private func deliverInputLevel() {
        lock.lock()
        let rms = latestInputLevelRMS
        inputLevelPublishPending = false
        lock.unlock()
        onInputLevel?(rms)
    }

    private func resetInputLevelPublishing() {
        lock.lock()
        latestInputLevelRMS = 0
        inputLevelPublishPending = false
        lastInputLevelPublishAt = 0
        lock.unlock()
    }

    // MARK: - Common tap handler (F1: deduplicate three installTap callbacks)

    /// Factory method that returns a unified tap handler closure.
    /// All installTap call sites must use this to avoid logic divergence.
    private func makeInputTapHandler(
        generation: UInt64,
        streamID: UInt64
    ) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
        return { [weak self] buffer, _ in
            guard let self else { return }
            guard self.isActive(generation: generation) else { return }
            guard let chunk = Self.capturedMonoPCM(from: buffer) else {
                print("[AudioRecorder] Unsupported input buffer format: \(buffer.format)")
                return
            }

            let now = ProcessInfo.processInfo.systemUptime

            // F2: thread-safe increment inside existing lock region
            self.lock.lock()
            guard self.audioAcceptingGeneration == generation else {
                self.lock.unlock()
                return
            }
            self.totalBufferCallbacks += 1
            // R1: liveness anchor — engine is delivering buffers as of now.
            self.lastBufferCallbackTime = now
            // Keep callback-rate metadata until a flush/stop boundary. Resampling here would reset
            // converter phase on every callback and perform allocation-heavy SRC on the render path.
            self.audioChunks.append(AudioRateTaggedPCMChunk(
                pcmData: chunk.pcmData,
                sampleRate: buffer.format.sampleRate,
                streamID: streamID
            ))
            // Silero session only: hand the same copied chunk to the VAD queue (count + async, no
            // inference here). The streamID binds it to this physical session's resampler.
            self.sileroVAD?.enqueue(
                pcm: chunk.pcmData,
                sampleRate: buffer.format.sampleRate,
                streamID: streamID
            )

            // R4 noise-floor adaptation: update the room-noise estimate ONLY while the detector
            // currently considers the stream non-voiced, so the estimate reflects true inter-speech
            // gap energy and is never inflated by speech. (Frozen during voiced runs.) The estimator
            // persists across segments — it's reset only at session start/stop.
            if !self.speechActivity.isActive {
                self.noiseFloorEstimator.step(chunkRMS: chunk.rms)
            }
            let dynFloor = SpeechActivityDetector.dynamicSilenceFloor(
                noiseFloor: self.noiseFloorEstimator.floor
            )
            let dynOnset = max(dynFloor * Self.onsetOverFloorRatio, Self.dynamicOnsetFloor)

            // Smoothed + hysteretic voice-activity decision (over-segmentation fix). A single
            // low-energy chunk during continuous speech no longer reads as "silence"; only a
            // SUSTAINED drop below the (now noise-floor-adaptive) silence floor flips `isActive`
            // false. The detector itself is unchanged — we only swap the fixed onset/floor constants
            // for the dynamic values, preserving the existing smoothing + hysteresis behaviour.
            let isActive = self.speechActivity.step(
                chunkRMS: chunk.rms,
                onset: dynOnset,
                silenceFloor: dynFloor,
                smoothing: Self.speechRMSSmoothing
            )

            // Accumulate VOICED time inside this segment (for the min-speech-duration close gate).
            if self.lastActivityTapTime > 0 {
                let delta = now - self.lastActivityTapTime
                if isActive && delta > 0 && delta < 0.5 {
                    self.segmentVoicedDuration += delta
                }
            }
            self.lastActivityTapTime = now

            // Track speech duration for realtime + hybrid modes (both use accumulated-speech caps).
            // Driven by the smoothed `isActive` so the caps reflect real voiced time, not raw spikes.
            if self.transcriptionMode == .realtime || self.transcriptionMode == .hybrid {
                if isActive {
                    if self.lastBufferTime > 0 {
                        let delta = now - self.lastBufferTime
                        // Only accumulate if delta is reasonable (< 0.5s) to avoid jumps after pauses
                        if delta > 0 && delta < 0.5 {
                            self.speechAccumulatedDuration += delta
                        }
                    }
                    self.lastBufferTime = now
                } else {
                    // Reset lastBufferTime during silence so we don't count silence-to-speech transition time
                    self.lastBufferTime = 0
                }
            }
            // P1 level meter: store the latest RMS; schedule a main-thread delivery only when none is
            // pending and ≥ 50 ms have passed (≤ 20 Hz, coalesced, no HAL work).
            self.latestInputLevelRMS = chunk.rms
            var shouldPublishLevel = false
            if self.hasInputLevelSubscriber, !self.inputLevelPublishPending,
               now - self.lastInputLevelPublishAt >= Self.inputLevelPublishInterval {
                self.inputLevelPublishPending = true
                self.lastInputLevelPublishAt = now
                shouldPublishLevel = true
            }
            self.lock.unlock()
            if shouldPublishLevel {
                DispatchQueue.main.async { [weak self] in
                    self?.deliverInputLevel()
                }
            }

            // Stamp `lastSpeechTime` on every ACTIVE chunk: a transient dip that the detector still
            // considers voiced keeps the silence clock reset → no mid-utterance cut. `silenceDuration`
            // in checkSilence only grows once the detector reports a sustained low-energy run.
            if isActive {
                self.lastSpeechTime = now
                self.hasSpeechInSegment = true
                if !self.firstSpeechLogged {
                    self.firstSpeechLogged = true
                    let elapsed = now - self.sessionStartTime
                    print("[AudioRecorder] First speech detected at +\(String(format: "%.2f", elapsed))s after session start")
                }
            }
        }
    }

    private func invalidateSilenceTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.silenceTimer?.invalidate()
            self?.silenceTimer = nil
        }
    }

    private func resetContinuousRecordingState(clearBufferedAudio: Bool) {
        invalidateSilenceTimer()
        if clearBufferedAudio {
            lock.lock()
            audioChunks.removeAll(keepingCapacity: false)
            lock.unlock()
        }
        hasSpeechInSegment = false
        lastSpeechTime = 0
        lock.lock()
        audioAcceptingGeneration = nil
        speechAccumulatedDuration = 0
        lastBufferTime = 0
        speechActivity.reset()
        noiseFloorEstimator.reset()   // R4: session-level reset only (NOT per segment)
        segmentVoicedDuration = 0
        lastActivityTapTime = 0
        let retiredVAD = sileroVAD
        sileroVAD = nil
        lock.unlock()
        retiredVAD?.invalidate()
    }

    // MARK: - Continuous Recording (with auto silence detection)

    /// Submit one HAL startup operation. The result gate is independent of the HAL queue, so a blocked
    /// synchronous CoreAudio call cannot retain the caller past its deadline.
    func startContinuousRecording(request: ContinuousAudioStartRequest) async -> ContinuousAudioStartResult {
        let result = OneShotResult<ContinuousAudioStartResult>()
        stateLock.lock()
        let operation = nextOperation(kind: .start, generation: request.generation)
        let disposition = operationArbiter.beginStart(operation)
        if disposition == .accepted {
            pendingStart = PendingStart(operation: operation, result: result, deadline: nil)
        }
        stateLock.unlock()

        switch disposition {
        case .accepted:
            let deadline = deadlineScheduler.schedule(after: request.timeout) { [weak self] in
                self?.handleStartDeadline(operation: operation)
            }
            stateLock.lock()
            if pendingStart?.operation == operation {
                pendingStart?.deadline = deadline
                stateLock.unlock()
            } else {
                stateLock.unlock()
                deadline.cancel()
            }
            engineQueue.async { [weak self] in
                self?.performStart(request: request, operation: operation)
            }
        case .busy:
            result.resolve(.busy)
        case .workerPoisoned:
            result.resolve(.workerPoisoned)
        }
        return await result.value()
    }

    func cancelPendingStart(
        generation: UInt64,
        timeout: TimeInterval
    ) async -> ContinuousAudioCancellationResult {
        var startResult: OneShotResult<ContinuousAudioStartResult>?
        var startDeadline: AudioDeadlineCancellation?
        var shouldWaitForRetirement = false
        stateLock.lock()
        switch operationArbiter.state {
        case .running(let operation)
            where operation.kind == .start && operation.generation == generation:
            if operationArbiter.abandon(operation) {
                startResult = pendingStart?.result
                startDeadline = pendingStart?.deadline
                pendingStart = nil
                shouldWaitForRetirement = true
            }
        case .retiring(let operation, _)
            where operation.kind == .start && operation.generation == generation:
            shouldWaitForRetirement = true
        case .active(generation):
            stateLock.unlock()
            return .requiresStop
        default:
            break
        }
        stateLock.unlock()

        startDeadline?.cancel()
        startResult?.resolve(.cancelled)
        guard shouldWaitForRetirement else { return .retired }

        let result = OneShotResult<ContinuousAudioCancellationResult>()
        let deadline = deadlineScheduler.schedule(after: timeout) {
            result.resolve(.timedOut)
        }
        Task { [weak self] in
            guard let self else { return }
            await self.waitUntilHALAvailable()
            if result.resolve(.retired) {
                deadline.cancel()
            }
        }
        return await result.value()
    }

    private func handleStartDeadline(operation: AudioHALOperation) {
        var result: OneShotResult<ContinuousAudioStartResult>?
        stateLock.lock()
        if operationArbiter.abandon(operation) {
            result = pendingStart?.result
            pendingStart = nil
        }
        stateLock.unlock()
        result?.resolve(.timedOut)
    }

    private func performStart(request: ContinuousAudioStartRequest, operation: AudioHALOperation) {
        guard operationCanContinue(operation) else {
            retireAbandonedWorker(operation)
            return
        }
        resetSessionTrackingForStart(mode: request.transcriptionMode, segmentation: request.segmentation)

        do {
            let session = try halPreparer.prepare(
                request: request,
                isValid: { [weak self] in self?.operationCanContinue(operation) == true },
                tapHandler: makeInputTapHandler(
                    generation: request.generation,
                    streamID: operation.id
                )
            )

            var pending: PendingStart?
            var published = false
            var activationFailed = false
            stateLock.lock()
            if operationArbiter.canContinue(operation) {
                let activated = session.activateForPublication(onConfigurationChange: { [weak self, weak session] in
                   guard let session else { return }
                   self?.handleConfigurationChange(
                       physicalSessionID: session.physicalSessionID,
                       generation: operation.generation
                   )
                })
                if activated, operationArbiter.finishSuccess(operation) {
                    activeHALSession = session
                    _activeInputDevice = session.inputDevice
                    lock.lock()
                    audioAcceptingGeneration = operation.generation
                    lock.unlock()
                    pending = pendingStart
                    pendingStart = nil
                    published = true
                } else if !activated {
                    activationFailed = true
                }
            }
            stateLock.unlock()

            guard published else {
                session.deactivateConfigurationTracking()
                session.stopAndRemoveTap()
                resetContinuousRecordingState(clearBufferedAudio: true)
                if activationFailed {
                    finishStartFailure(error: .invalidInputFormat, operation: operation)
                } else {
                    retireAbandonedWorker(operation)
                }
                print("[AudioRecorder] Discarded late startup completion for generation \(request.generation)")
                return
            }

            pending?.deadline?.cancel()
            scheduleSilenceTimer(
                generation: request.generation,
                mode: request.transcriptionMode,
                segmentation: request.segmentation
            )
            print("[AudioRecorder] Continuous recording started (native rate: \(session.nativeSampleRate), input: \(session.inputDevice.name))")
            pending?.result.resolve(.started(session.inputDevice))
        } catch let error as AudioHALPreparationError {
            finishStartFailure(error: error, operation: operation)
        } catch {
            finishStartFailure(error: .engineStartFailed, operation: operation)
        }
    }

    private func finishStartFailure(error: AudioHALPreparationError, operation: AudioHALOperation) {
        resetContinuousRecordingState(clearBufferedAudio: true)
        var pending: PendingStart?
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        if operationArbiter.finishFailure(operation) {
            pending = pendingStart
            pendingStart = nil
            _activeInputDevice = nil
            waiters = takeAvailabilityWaitersIfReadyLocked()
        } else if operationArbiter.ownsWorker(operation) {
            _ = operationArbiter.retire(operation)
            waiters = takeAvailabilityWaitersIfReadyLocked()
        }
        stateLock.unlock()
        pending?.deadline?.cancel()
        if error != .cancelled {
            pending?.result.resolve(.failed(error.startFailure))
        }
        waiters.forEach { $0.resolve(()) }
    }

    private func operationCanContinue(_ operation: AudioHALOperation) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationArbiter.canContinue(operation)
    }

    private func retireAbandonedWorker(_ operation: AudioHALOperation) {
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        if operationArbiter.ownsWorker(operation) {
            _ = operationArbiter.retire(operation)
            waiters = takeAvailabilityWaitersIfReadyLocked()
        }
        stateLock.unlock()
        waiters.forEach { $0.resolve(()) }
    }

    private func resetSessionTrackingForStart(
        mode: TranscriptionMode,
        segmentation: DictationSegmentationSettings = .energyDefault
    ) {
        // One Silero worker per logical session; restarts inside the session keep it and switch
        // physical stream by streamID. The model loads on `vadQueue`, never on this HAL worker.
        let newVAD = segmentation.engine == .silero
            ? DictationSileroVAD(queue: vadQueue, modelFactory: sileroModelFactory)
            : nil
        lock.lock()
        audioChunks.removeAll(keepingCapacity: false)
        let retiredVAD = sileroVAD
        sileroVAD = newVAD
        segmentationSettings = segmentation
        lock.unlock()
        retiredVAD?.invalidate()
        newVAD?.start()
        if segmentation.engine == .silero {
            print("[AudioRecorder] Segmentation engine: Silero VAD (standard silence \(segmentation.vadSilenceSeconds)s)")
        }
        invalidateSilenceTimer()
        hasSpeechInSegment = false
        lastSpeechTime = ProcessInfo.processInfo.systemUptime

        // Reset session diagnostics
        sessionStartTime = ProcessInfo.processInfo.systemUptime
        totalBufferCallbacks = 0
        resetInputLevelPublishing()
        firstSpeechLogged = false
        lastHybridPartialTickTime = 0   // R2: new utterance counts partial cadence from zero

        transcriptionMode = mode

        // Reset realtime tracking + engine health watchdog state (R1)
        lock.lock()
        speechAccumulatedDuration = 0
        lastBufferTime = 0
        speechActivity.reset()
        noiseFloorEstimator.reset()   // R4: session-level reset only (NOT per segment)
        segmentVoicedDuration = 0
        lastActivityTapTime = 0
        lastBufferCallbackTime = sessionStartTime
        lastEngineRestartTime = 0
        engineRestartCount = 0
        consecutiveRestartFailures = 0
        lock.unlock()
    }

    private func scheduleSilenceTimer(
        generation: UInt64,
        mode: TranscriptionMode,
        segmentation: DictationSegmentationSettings = .energyDefault
    ) {
        // Energy standard keeps its 0.5s tick. Silero standard ticks at 0.2s so a 0.6–1.2s silence
        // tier is not stretched by up to half a second of polling.
        let checkInterval: TimeInterval = mode == .standard && segmentation.engine == .energy ? 0.5 : 0.2
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isLogicalSessionActive(generation: generation) else { return }
            self.silenceTimer?.invalidate()
            self.silenceTimer = Timer.scheduledTimer(withTimeInterval: checkInterval, repeats: true) { [weak self] _ in
                guard let self, self.isLogicalSessionActive(generation: generation) else { return }
                self.checkSilence()
            }
        }
    }

    /// Stop owns a frozen PCM snapshot immediately, but physical AVAudioEngine cleanup remains on the
    /// HAL queue. If that cleanup blocks, the result still returns at the deadline and the slot remains
    /// retiring until the worker exits.
    func stopContinuousRecording(timeout: TimeInterval) async -> ContinuousAudioStopResult {
        let result = OneShotResult<ContinuousAudioStopResult>()
        let disposition: AudioHALOperationArbiter.StopBeginDisposition
        let operation: AudioHALOperation?
        var restartDeadline: AudioDeadlineCancellation?

        stateLock.lock()
        if let generation = operationArbiter.activeGeneration {
            let candidate = nextOperation(kind: .stop, generation: generation)
            disposition = operationArbiter.beginStop(candidate)
            switch disposition {
            case .enqueue, .waitForCurrentWorker:
                lock.lock()
                audioAcceptingGeneration = nil
                let chunks = audioChunks
                audioChunks.removeAll(keepingCapacity: false)
                lock.unlock()
                pendingStop = PendingStop(
                    operation: candidate,
                    result: result,
                    chunks: chunks,
                    deadline: nil
                )
                operation = candidate
                _activeInputDevice = nil
                if disposition == .waitForCurrentWorker {
                    restartDeadline = pendingRestart?.deadline
                    pendingRestart = nil
                }
            case .busy, .workerPoisoned:
                operation = nil
            }
        } else {
            disposition = operationArbiter.isWorkerRetiring ? .workerPoisoned : .busy
            operation = nil
        }
        stateLock.unlock()

        restartDeadline?.cancel()
        guard let operation else {
            result.resolve(disposition == .workerPoisoned ? .workerPoisoned : .busy)
            return await result.value()
        }

        let deadline = deadlineScheduler.schedule(after: timeout) { [weak self] in
            self?.handleStopDeadline(operation: operation)
        }
        stateLock.lock()
        if pendingStop?.operation == operation {
            pendingStop?.deadline = deadline
            stateLock.unlock()
        } else {
            stateLock.unlock()
            deadline.cancel()
        }

        if disposition == .enqueue {
            engineQueue.async { [weak self] in
                self?.performStop(operation: operation)
            }
        }
        return await result.value()
    }

    private func handleStopDeadline(operation: AudioHALOperation) {
        var pending: PendingStop?
        stateLock.lock()
        if operationArbiter.abandon(operation) || operationArbiter.hasQueuedStop(operation) {
            pending = pendingStop
            pendingStop = nil
        }
        stateLock.unlock()
        guard let pending else { return }
        pending.result.resolve(.timedOut(makeStopPayload(from: pending)))
    }

    private func performStop(operation: AudioHALOperation) {
        let sessionDuration = ProcessInfo.processInfo.systemUptime - sessionStartTime
        lock.lock()
        let sessionCallbacks = totalBufferCallbacks
        lock.unlock()

        stateLock.lock()
        let session = operationArbiter.ownsWorker(operation) ? activeHALSession : nil
        if session != nil { activeHALSession = nil }
        stateLock.unlock()

        session?.deactivateConfigurationTracking()
        session?.stopAndRemoveTap()
        resetContinuousRecordingState(clearBufferedAudio: false)

        var pending: PendingStop?
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        if operationArbiter.finishSuccess(operation) {
            pending = pendingStop
            pendingStop = nil
        } else if operationArbiter.ownsWorker(operation) {
            _ = operationArbiter.retire(operation)
        }
        _activeInputDevice = nil
        waiters = takeAvailabilityWaitersIfReadyLocked()
        stateLock.unlock()

        hasSpeechInSegment = false
        print("[AudioRecorder] Session ended: \(sessionCallbacks) buffer callbacks in \(String(format: "%.1f", sessionDuration))s")
        print("[AudioRecorder] Continuous recording stopped")

        pending?.deadline?.cancel()
        if let pending {
            pending.result.resolve(.stopped(makeStopPayload(from: pending)))
        }
        waiters.forEach { $0.resolve(()) }
    }

    private func makeStopPayload(from pending: PendingStop) -> ContinuousAudioStopPayload {
        guard let rawPCM = AudioRateTaggedPCMAssembler.assemble(
            pending.chunks,
            targetSampleRate: targetSampleRate
        ) else {
            print("[AudioRecorder] Remaining audio conversion failed, discarding")
            return ContinuousAudioStopPayload(
                remainingAudio: nil,
                discard: DiscardInfo(reason: .tooShort, bytes: 0, rms: 0)
            )
        }

        guard rawPCM.count > 1000 else {
            print("[AudioRecorder] Remaining audio too short (\(rawPCM.count) bytes), discarding")
            return ContinuousAudioStopPayload(
                remainingAudio: nil,
                discard: DiscardInfo(reason: .tooShort, bytes: rawPCM.count, rms: 0)
            )
        }

        // Segment-level energy gate
        let samples = rawPCM.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let sumSq = samples.reduce(0.0 as Float) { acc, s in
            let f = Float(s) / Float(Int16.max); return acc + f * f
        }
        let segmentRMS = sqrt(sumSq / Float(max(samples.count, 1)))
        // Final-segment energy gate is RELAXED vs auto-segments (round-2 quiet-tail fix). The manual
        // stop is the user's explicit intent to capture; a quiet/short trailing clause ("……好的。")
        // can sit below the 0.005 auto-gate yet still carry real content. We keep only a near-floor
        // guard (`Self.finalSegmentMinRMS` = 0.002) to reject pure silence / DC offset, so a genuine
        // soft tail is no longer swallowed. (Mirrors the round-1 lost-tail fix on the emit side.)
        guard segmentRMS > Self.finalSegmentMinRMS else {
            print("[AudioRecorder] Remaining segment RMS too low (\(segmentRMS)), discarding")
            return ContinuousAudioStopPayload(
                remainingAudio: nil,
                discard: DiscardInfo(reason: .lowEnergy, bytes: rawPCM.count, rms: segmentRMS)
            )
        }

        let wavData = createWAVData(from: rawPCM)
        print("[AudioRecorder] Final segment: \(wavData.count) bytes (RMS=\(segmentRMS))")
        return ContinuousAudioStopPayload(remainingAudio: wavData, discard: nil)
    }

    func waitUntilHALAvailable() async {
        let waiter = OneShotResult<Void>()
        stateLock.lock()
        if operationArbiter.isHALAvailableForNewSession {
            stateLock.unlock()
            return
        }
        availabilityWaiters.append(waiter)
        stateLock.unlock()
        await waiter.value()
    }

    private func takeAvailabilityWaitersIfReadyLocked() -> [OneShotResult<Void>] {
        guard operationArbiter.isHALAvailableForNewSession else { return [] }
        let waiters = availabilityWaiters
        availabilityWaiters.removeAll()
        return waiters
    }

    // MARK: - Private helpers

    /// Watchdog decision: should the engine be restarted right now? Pure function (no side effects),
    /// driven entirely by a lock-snapshot + the monotonic clock so it can be unit-tested.
    ///
    /// Returns true when the engine has "gone quiet" (head-start 0-buffer OR mid-session stall),
    /// the warmup grace has elapsed, AND the exponential backoff window allows another attempt.
    static func shouldRestartEngine(
        now: TimeInterval,
        sessionStartTime: TimeInterval,
        lastBufferCallbackTime: TimeInterval,
        totalBufferCallbacks: Int,
        lastEngineRestartTime: TimeInterval,
        engineRestartCount: Int,
        stallThreshold: TimeInterval,
        warmupGrace: TimeInterval,
        baseBackoff: TimeInterval,
        maxBackoff: TimeInterval
    ) -> Bool {
        let sessionElapsed = now - sessionStartTime
        // Warmup grace: don't judge a just-started engine before the first buffer can arrive.
        guard sessionElapsed > warmupGrace else { return false }

        let isStalled: Bool
        if totalBufferCallbacks == 0 {
            // Head-start 0-buffer: session has been running but nothing ever came in.
            isStalled = sessionElapsed > stallThreshold
        } else {
            // Mid-session stall: buffers were flowing then stopped.
            isStalled = (now - lastBufferCallbackTime) > stallThreshold
        }
        guard isStalled else { return false }

        // Exponential backoff gate. First attempt (count==0, lastRestart==0) fires immediately.
        let backoff = engineRestartCount == 0
            ? 0
            : min(baseBackoff * pow(2.0, Double(engineRestartCount - 1)), maxBackoff)
        return (now - lastEngineRestartTime) >= backoff
    }

    /// Pure decision: should the current segment be closed on a silence pause? Driven by the
    /// elapsed contiguous silence, the configured threshold, and the accumulated VOICED time in the
    /// segment (the min-speech gate rejects sub-blip fragments). No side effects → unit-testable.
    ///
    /// - Parameters:
    ///   - silenceDuration: now − lastSpeechTime (lastSpeechTime is reset on every *active* chunk,
    ///     so this only grows during a sustained low-energy run, never during a transient dip).
    ///   - silenceThreshold: required contiguous silence (e.g. 1.8s standard).
    ///   - voicedDuration: accumulated voiced time inside this segment.
    ///   - minVoicedToClose: minimum voiced time before a close is permitted.
    static func shouldCloseSegmentOnSilence(
        silenceDuration: TimeInterval,
        silenceThreshold: TimeInterval,
        voicedDuration: TimeInterval,
        minVoicedToClose: TimeInterval
    ) -> Bool {
        guard silenceDuration >= silenceThreshold else { return false }
        return voicedDuration >= minVoicedToClose
    }

    private func checkSilence() {
        guard isRecording else { return }

        // Engine health watchdog (R1): reads a lock snapshot, applies the pure decision function,
        // and — if a restart is warranted — bumps the backoff counters (under lock) before kicking
        // off the unified restart path. Unlike the old one-shot `engineRestartAttempted`, this can
        // recover the engine repeatedly across a session.
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let callbacks = totalBufferCallbacks
        let lastCb = lastBufferCallbackTime
        let lastRestart = lastEngineRestartTime
        let restartCount = engineRestartCount
        let shouldRestart = Self.shouldRestartEngine(
            now: now,
            sessionStartTime: sessionStartTime,
            lastBufferCallbackTime: lastCb,
            totalBufferCallbacks: callbacks,
            lastEngineRestartTime: lastRestart,
            engineRestartCount: restartCount,
            stallThreshold: Self.stallThreshold,
            warmupGrace: Self.warmupGrace,
            baseBackoff: Self.restartBaseBackoff,
            maxBackoff: Self.restartMaxBackoff
        )
        lock.unlock()

        if shouldRestart {
            print("[AudioRecorder] WARNING: engine stalled (callbacks=\(callbacks)), restarting engine (attempt #\(restartCount + 1))")
            if let generation = currentActiveGeneration() {
                requestEngineRestart(reason: .watchdog, generation: generation)
            }
        }

        // A detached restart remains a logical recording session so it can be stopped or retried,
        // but it has no physical stream. Do not flush stale data or diagnose user silence until a
        // callback-confirmed replacement has been published.
        guard let generation = currentActiveGeneration(), isActive(generation: generation) else {
            return
        }

        // Silero session: the VAD snapshot replaces the energy voiced/silence decision. A failed VAD
        // (including a stuck / backlogged VAD queue) drops the session to energy segmentation for good.
        if let vad = currentSileroVAD() {
            vad.failIfBacklogged(limit: Self.sileroMaxBacklog)
            if let snapshot = vad.snapshot {
                checkSilenceWithSilero(vad: vad, snapshot: snapshot, now: now)
                return
            }
            fallBackToEnergySegmentation(from: vad)
        }

        guard hasSpeechInSegment else { return }
        // `now` already captured above for the watchdog snapshot; reuse it.
        let silenceDuration = now - lastSpeechTime

        lock.lock()
        let voicedDuration = segmentVoicedDuration
        lock.unlock()

        switch transcriptionMode {
        case .standard:
            if Self.shouldCloseSegmentOnSilence(
                silenceDuration: silenceDuration,
                silenceThreshold: silenceThreshold,
                voicedDuration: voicedDuration,
                minVoicedToClose: Self.minSpeechDurationToClose
            ) {
                if let segment = flushSegment() {
                    onSegmentReady?(segment)
                }
            }

        case .realtime:
            lock.lock()
            let accumulatedSpeech = speechAccumulatedDuration
            lock.unlock()

            let shouldFlushSilence = silenceDuration >= realtimeSilenceThreshold
            let shouldFlushDuration = accumulatedSpeech >= maxSegmentInterval

            if shouldFlushSilence || shouldFlushDuration {
                if shouldFlushDuration {
                    print("[AudioRecorder] Realtime: flushing after \(String(format: "%.1f", accumulatedSpeech))s of speech")
                } else {
                    print("[AudioRecorder] Realtime: flushing after \(String(format: "%.1f", silenceDuration))s silence")
                }
                if let segment = flushSegment() {
                    onSegmentReady?(segment)
                }
            }

        case .hybrid:
            // Layer B (commit) has priority: a silence threshold OR accumulated-speech cap ends the
            // utterance. flushSegment() clears buffered chunks; AppState commits the provisional region.
            lock.lock()
            let accumulatedSpeech = speechAccumulatedDuration
            lock.unlock()
            let shouldCommitSilence = silenceDuration >= Self.hybridCommitSilence
            let shouldCommitDuration = accumulatedSpeech >= Self.hybridMaxUtterance
            if shouldCommitSilence || shouldCommitDuration {
                if let segment = flushSegment() {
                    lastHybridPartialTickTime = 0   // next utterance counts partial cadence from zero
                    onUtteranceCommit?(segment)
                }
                // Even if the flushed segment was gated out (too short / low energy), do not also fire
                // a Layer A tick this cycle — the utterance boundary has passed.
                return
            }

            // Otherwise consider a Layer A provisional tick: every >= hybridPartialInterval seconds
            // while this utterance has speech. AppState's own in-flight / new-audio gating decides
            // whether the snapshot is actually re-transcribed.
            let sinceLastTick = now - lastHybridPartialTickTime
            if sinceLastTick >= Self.hybridPartialInterval {
                lastHybridPartialTickTime = now
                onProvisionalTick?()
            }
        }
    }

    private func currentSileroVAD() -> DictationSileroVAD? {
        lock.lock()
        defer { lock.unlock() }
        return sileroVAD
    }

    private func fallBackToEnergySegmentation(from vad: DictationSileroVAD) {
        lock.lock()
        let wasCurrent = sileroVAD === vad
        if wasCurrent { sileroVAD = nil }
        lock.unlock()
        vad.invalidate()
        guard wasCurrent else { return }
        let reason = vad.failureDescription ?? "unknown"
        print("[AudioRecorder] Silero VAD unavailable (\(reason)); using energy segmentation for the rest of this session")
        onSegmentationFallback?(reason)
    }

    /// Silero counterpart of the energy branch in `checkSilence`. Same callbacks, same `flushSegment()`
    /// gates (byte / RMS → onSegmentDiscarded); only the voiced/silence source and the standard
    /// silence tier differ. realtime (0.6s / 3s) and hybrid (1.5s / 9s, Layer A 1.2s) timings are kept.
    private func checkSilenceWithSilero(
        vad: DictationSileroVAD,
        snapshot: SileroActivitySnapshot,
        now: TimeInterval
    ) {
        lock.lock()
        let standardSilence = segmentationSettings.vadSilenceSeconds
        lock.unlock()

        switch SileroSegmentationPolicy.decide(
            mode: transcriptionMode,
            snapshot: snapshot,
            standardSilence: standardSilence
        ) {
        case .flush:
            if transcriptionMode == .realtime {
                print("[AudioRecorder] Realtime (Silero): flushing (voiced \(String(format: "%.1f", snapshot.voicedDuration))s, silence \(String(format: "%.2f", snapshot.trailingSilence))s)")
            }
            vad.resetSegment()
            // The VAD confirmed speech in this segment: only reject pure silence / DC (0.002), not quiet speech.
            if let segment = flushSegment(minRMS: Self.finalSegmentMinRMS) {
                onSegmentReady?(segment)
            }
            return
        case .commit:
            vad.resetSegment()
            lastHybridPartialTickTime = 0   // next utterance counts partial cadence from zero
            if let segment = flushSegment(minRMS: Self.finalSegmentMinRMS) {
                onUtteranceCommit?(segment)
            } else {
                // Gated out: still close the utterance so AppState settles its provisional region.
                onUtteranceDiscarded?()
            }
            return
        case .none:
            break
        }

        if transcriptionMode == .hybrid, snapshot.hasConfirmedSpeech {
            let sinceLastTick = now - lastHybridPartialTickTime
            if sinceLastTick >= Self.hybridPartialInterval {
                lastHybridPartialTickTime = now
                onProvisionalTick?()
            }
        }

        if SileroSegmentationPolicy.shouldTrimIdleAudio(snapshot) {
            trimIdleAudioForSilero(vad: vad)
        }
    }

    /// No confirmed speech yet and the recent audio is silent: keep only the last prefix (plus audio the
    /// VAD has not analysed yet) so leading silence and sub-0.25s bursts are not sent to ASR. A dropped
    /// burst is reported through the existing discard path (`.tooShort`).
    ///
    /// Energy guard (do not drop words): if the audio about to be dropped holds ≥ 0.4 s of chunks above the
    /// dynamic energy onset (quiet / far-field speech the VAD scored below 0.5), nothing is trimmed and the
    /// buffer goes out with the next segment — what energy segmentation would have sent — until the buffer
    /// reaches `sileroMaxRetainedIdleAudio`. An actual trim also clears the energy detector's per-segment
    /// counters, so a later fallback to energy does not inherit voiced time from audio that is gone.
    private func trimIdleAudioForSilero(vad: DictationSileroVAD) {
        let keep = SileroSegmentationPolicy.idlePrefixKeep + vad.unprocessedDuration
        lock.lock()
        let onset = max(
            SpeechActivityDetector.dynamicSilenceFloor(noiseFloor: noiseFloorEstimator.floor) * Self.onsetOverFloorRatio,
            Self.dynamicOnsetFloor
        )
        let dropCount = SileroSegmentationPolicy.leadingTrimCount(audioChunks, keepingTrailing: keep)
        if dropCount > 0, !SileroSegmentationPolicy.shouldTrimIdleChunks(
            audioChunks,
            dropCount: dropCount,
            energyOnset: onset,
            maxRetained: Self.sileroMaxRetainedIdleAudio
        ) {
            lock.unlock()
            return
        }
        let removedBytes = SileroSegmentationPolicy.trimLeadingChunks(&audioChunks, keepingTrailing: keep)
        if removedBytes > 0 {
            speechAccumulatedDuration = 0
            lastBufferTime = 0
            segmentVoicedDuration = 0
        }
        lock.unlock()
        guard removedBytes > 0 else { return }
        hasSpeechInSegment = false
        let bursts = vad.consumeUnconfirmedBursts()
        guard bursts > 0 else { return }
        print("[AudioRecorder] Silero: discarded \(bursts) short burst(s) below min speech (\(removedBytes) bytes)")
        onSegmentDiscarded?(DiscardInfo(reason: .tooShort, bytes: removedBytes, rms: 0))
    }

    typealias EngineRestartReason = AudioEngineRestartReason

    private func requestEngineRestart(reason: EngineRestartReason, generation: UInt64) {
        stateLock.lock()
        let operation = nextOperation(kind: .restart, generation: generation)
        let disposition = operationArbiter.beginRestart(operation)
        if disposition == .accepted {
            pendingRestart = PendingRestart(operation: operation, reason: reason, deadline: nil)
        }
        stateLock.unlock()
        guard disposition == .accepted else { return }

        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        engineRestartCount += 1
        lastEngineRestartTime = now
        lock.unlock()

        let deadline = deadlineScheduler.schedule(after: 5) { [weak self] in
            self?.handleRestartDeadline(operation: operation)
        }
        stateLock.lock()
        if pendingRestart?.operation == operation {
            pendingRestart?.deadline = deadline
            stateLock.unlock()
        } else {
            stateLock.unlock()
            deadline.cancel()
        }
        engineQueue.async { [weak self] in
            self?.performRestart(operation: operation, reason: reason)
        }
    }

    private func handleConfigurationChange(
        physicalSessionID: ObjectIdentifier,
        generation: UInt64
    ) {
        stateLock.lock()
        let belongsToPublishedSession = activeHALSession?.physicalSessionID == physicalSessionID
            && operationArbiter.isSessionAcceptingAudio(generation: generation)
        stateLock.unlock()
        guard belongsToPublishedSession else { return }

        print("[AudioRecorder] Audio configuration changed, restarting engine...")
        requestEngineRestart(reason: .configChange, generation: generation)
    }

    private func handleRestartDeadline(operation: AudioHALOperation) {
        var pending: PendingRestart?
        stateLock.lock()
        if operationArbiter.abandon(operation) {
            pending = pendingRestart
            pendingRestart = nil
        }
        stateLock.unlock()
        guard let pending else { return }
        publishRecoveryEvent(.timedOut(reason: pending.reason))
    }

    private func performRestart(operation: AudioHALOperation, reason: EngineRestartReason) {
        var shouldPrepareReplacement = false
        var shouldFinishRetiring = false
        var restartHasNoActiveSession = false
        var shouldPublishRecovering = false
        var oldSession: AudioHALSession?
        stateLock.lock()
        switch operationArbiter.state {
        case .running(let current) where current == operation:
            // The restart worker has begun while it still owns the operation. From this point it may
            // retire the old engine and prepare a replacement.
            oldSession = activeHALSession
            activeHALSession = nil
            _activeInputDevice = nil
            lock.lock()
            audioAcceptingGeneration = nil
            lock.unlock()
            shouldPrepareReplacement = true
            restartHasNoActiveSession = true
            shouldPublishRecovering = oldSession != nil
        case .retiring(let current, .finishStop(_)) where current == operation:
            // A stop queued behind this restart still owns the physical cleanup responsibility.
            oldSession = activeHALSession
            activeHALSession = nil
            _activeInputDevice = nil
            lock.lock()
            audioAcceptingGeneration = nil
            lock.unlock()
            shouldFinishRetiring = true
            restartHasNoActiveSession = true
        case .retiring(let current, .active(_)) where current == operation:
            // The restart deadline fired before this worker began. Leave the healthy old session and
            // its callback acceptance intact, then retire the timed-out operation back to active.
            shouldFinishRetiring = true
        case .retiring(let current, .recovering(_)) where current == operation:
            // A retry that started without a physical session timed out before worker entry. There
            // is nothing to detach; retire the operation back to its recovering origin.
            shouldFinishRetiring = true
        default:
            break
        }
        stateLock.unlock()

        guard shouldPrepareReplacement || shouldFinishRetiring else { return }

        if shouldPublishRecovering {
            // The app-level audio gate is already closed. Publish recovery before HAL teardown,
            // which is allowed to block until its independent restart deadline expires.
            publishRecoveryEvent(.recovering(reason: reason))
        }

        if let oldSession {
            // Close both the configuration and data-plane gates before touching HAL. Any callback
            // already queued by this physical session is rejected by identity after replacement.
            oldSession.deactivateConfigurationTracking()
            oldSession.stopAndRemoveTap()
        }

        guard shouldPrepareReplacement else {
            finishRetiringWorker(
                operation,
                restartHasNoActiveSession: restartHasNoActiveSession
            )
            return
        }

        guard operationCanContinue(operation) else {
            finishRetiringWorker(operation, restartHasNoActiveSession: true)
            return
        }

        lock.lock()
        totalBufferCallbacks = 0
        lock.unlock()

        lock.lock()
        let sessionSegmentation = segmentationSettings
        lock.unlock()
        let request = ContinuousAudioStartRequest(
            generation: operation.generation,
            timeout: 5,
            transcriptionMode: transcriptionMode,
            preferredInputDeviceUID: UserDefaults.standard.string(
                forKey: DefaultsKeys.preferredInputDeviceUID
            ),
            segmentation: sessionSegmentation
        )

        do {
            let session = try halPreparer.prepare(
                request: request,
                isValid: { [weak self] in self?.operationCanContinue(operation) == true },
                tapHandler: makeInputTapHandler(
                    generation: operation.generation,
                    streamID: operation.id
                )
            )
            let restartedDevice = session.inputDevice
            let shouldPersistUID = session.shouldPersistUID
            var pending: PendingRestart?
            var published = false
            var activationFailed = false

            // Compare session ownership and publish the candidate in one pure-memory critical section.
            stateLock.lock()
            if operationArbiter.canContinue(operation) {
                let activated = session.activateForPublication(onConfigurationChange: { [weak self, weak session] in
                   guard let session else { return }
                   self?.handleConfigurationChange(
                       physicalSessionID: session.physicalSessionID,
                       generation: operation.generation
                   )
                })
                if activated, operationArbiter.finishSuccess(operation) {
                    activeHALSession = session
                    _activeInputDevice = restartedDevice
                    lock.lock()
                    audioAcceptingGeneration = operation.generation
                    lock.unlock()
                    pending = pendingRestart
                    pendingRestart = nil
                    published = true
                } else if !activated {
                    activationFailed = true
                }
            }
            stateLock.unlock()

            guard published else {
                session.deactivateConfigurationTracking()
                session.stopAndRemoveTap()
                if activationFailed {
                    finishRestartFailure(
                        error: .invalidInputFormat,
                        operation: operation,
                        reason: reason,
                        restartHasNoActiveSession: true
                    )
                } else {
                    finishRetiringWorker(operation, restartHasNoActiveSession: true)
                }
                return
            }

            pending?.deadline?.cancel()
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            lastBufferCallbackTime = now
            lastEngineRestartTime = now
            consecutiveRestartFailures = 0
            lock.unlock()
            print("[AudioRecorder] Engine restarted successfully (reason=\(reason), native rate: \(session.nativeSampleRate))")
            publishRecoveryEvent(.recovered(
                reason: reason,
                inputDevice: restartedDevice,
                shouldPersistUID: shouldPersistUID
            ))
        } catch let error as AudioHALPreparationError {
            finishRestartFailure(
                error: error,
                operation: operation,
                reason: reason,
                restartHasNoActiveSession: true
            )
        } catch {
            finishRestartFailure(
                error: .engineStartFailed,
                operation: operation,
                reason: reason,
                restartHasNoActiveSession: true
            )
        }
    }

    private func finishRestartFailure(
        error: AudioHALPreparationError,
        operation: AudioHALOperation,
        reason: EngineRestartReason,
        restartHasNoActiveSession: Bool
    ) {
        var pending: PendingRestart?
        var deliveredFailure = false
        stateLock.lock()
        let didFinish: Bool
        if restartHasNoActiveSession {
            didFinish = operationArbiter.finishRestartWithoutActiveSession(
                operation,
                destination: .recovering
            )
        } else {
            didFinish = operationArbiter.finishFailure(operation)
        }
        if didFinish {
            pending = pendingRestart
            pendingRestart = nil
            deliveredFailure = true
        }
        stateLock.unlock()

        if deliveredFailure {
            pending?.deadline?.cancel()
            lock.lock()
            consecutiveRestartFailures += 1
            lock.unlock()
            let event: AudioEngineRecoveryEvent
            if error == .noInputDevice || error == .invalidInputFormat || error == .inputStreamNotReady {
                event = .inputUnavailable(reason: reason, failure: error.startFailure)
            } else {
                event = .failed(reason: reason)
            }
            print("[AudioRecorder] Engine restart failed: \(error)")
            publishRecoveryEvent(event)
            return
        }

        finishRetiringWorker(
            operation,
            restartHasNoActiveSession: restartHasNoActiveSession
        )
    }

    private func finishRetiringWorker(
        _ operation: AudioHALOperation,
        restartHasNoActiveSession: Bool = false
    ) {
        var stop: PendingStop?
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        let action = restartHasNoActiveSession
            ? operationArbiter.retireRestartWithoutActiveSession(
                operation,
                destination: .recovering
            )
            : operationArbiter.retire(operation)
        if let action, case .finishStop(let stopOperation) = action {
            if pendingStop?.operation == stopOperation {
                stop = pendingStop
                pendingStop = nil
            }
            _activeInputDevice = nil
        }
        waiters = takeAvailabilityWaitersIfReadyLocked()
        stateLock.unlock()

        if let stop {
            stop.deadline?.cancel()
            stop.result.resolve(.stopped(makeStopPayload(from: stop)))
        }
        waiters.forEach { $0.resolve(()) }
    }

    private func publishRecoveryEvent(_ event: AudioEngineRecoveryEvent) {
        let callback = onEngineRecoveryEvent
        DispatchQueue.main.async {
            callback?(event)
        }
    }

#if DEBUG
    func debugRequestEngineRestart(
        reason: EngineRestartReason = .watchdog,
        generation: UInt64
    ) {
        requestEngineRestart(reason: reason, generation: generation)
    }

    var debugHALState: AudioHALOperationArbiter.State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationArbiter.state
    }

    func debugBlockHALQueue(entered: OneShotResult<Void>, release: DispatchSemaphore) {
        engineQueue.async {
            entered.resolve(())
            release.wait()
        }
    }

    /// Engine actually driving segmentation right now (silero only while its VAD is healthy).
    var debugSegmentationEngineInUse: DictationSegmentationEngine {
        currentSileroVAD() == nil ? .energy : .silero
    }

    var debugSegmentationSettings: DictationSegmentationSettings {
        lock.lock()
        defer { lock.unlock() }
        return segmentationSettings
    }

    /// Wait for queued Silero inference to finish (no-op for energy sessions).
    func debugWaitForVAD() {
        vadQueue.sync {}
    }

    /// Run one silence-check tick synchronously (the production timer calls the same method on main).
    func debugCheckSilence() {
        checkSilence()
    }

    var debugBufferedAudioBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return audioChunks.reduce(0) { $0 + $1.pcmData.count }
    }

    /// Energy detector's voiced time inside the current segment (cleared by flush and by a Silero idle trim).
    var debugEnergySegmentVoicedDuration: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return segmentVoicedDuration
    }

    func debugDrainHALQueue() async {
        await withCheckedContinuation { continuation in
            engineQueue.async {
                continuation.resume()
            }
        }
    }
#endif

    static func capturedMonoPCM(from buffer: AVAudioPCMBuffer) -> CapturedAudioChunk? {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return nil }

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            return capturedMonoPCM(
                frameCount: frameCount,
                channelCount: channelCount,
                interleavedBuffer: interleavedBuffer(from: buffer, as: Float.self),
                channelData: buffer.floatChannelData,
                scale: 1
            ) { $0 }
        case .pcmFormatInt16:
            return capturedMonoPCM(
                frameCount: frameCount,
                channelCount: channelCount,
                interleavedBuffer: interleavedBuffer(from: buffer, as: Int16.self),
                channelData: buffer.int16ChannelData,
                scale: Float(Int16.max)
            ) { Float($0) }
        case .pcmFormatInt32:
            return capturedMonoPCM(
                frameCount: frameCount,
                channelCount: channelCount,
                interleavedBuffer: interleavedBuffer(from: buffer, as: Int32.self),
                channelData: buffer.int32ChannelData,
                scale: Float(Int32.max)
            ) { Float($0) }
        default:
            return nil
        }
    }

    private static func capturedMonoPCM<Sample>(
        frameCount: Int,
        channelCount: Int,
        interleavedBuffer: UnsafeBufferPointer<Sample>?,
        channelData: UnsafePointer<UnsafeMutablePointer<Sample>>?,
        scale: Float,
        toFloat: (Sample) -> Float
    ) -> CapturedAudioChunk? {
        buildChunk(frameCount: frameCount, channelCount: channelCount) { frame, channel in
            if let interleavedBuffer {
                let sampleIndex = frame * channelCount + channel
                guard sampleIndex < interleavedBuffer.count else { return nil }
                return toFloat(interleavedBuffer[sampleIndex]) / scale
            }

            guard let channelData else { return nil }
            return toFloat(channelData[channel][frame]) / scale
        }
    }

    private static func buildChunk(
        frameCount: Int,
        channelCount: Int,
        sampleAt: (_ frame: Int, _ channel: Int) -> Float?
    ) -> CapturedAudioChunk? {
        var sumSquares: Float = 0
        var monoSamples = [Int16](repeating: 0, count: frameCount)

        for frame in 0..<frameCount {
            var sample: Float = 0
            for channel in 0..<channelCount {
                guard let channelSample = sampleAt(frame, channel) else { return nil }
                sample += channelSample
            }
            sample /= Float(channelCount)
            sumSquares += sample * sample
            let clamped = max(-1.0, min(1.0, sample))
            monoSamples[frame] = Int16(clamped * Float(Int16.max))
        }

        let rms = sqrt(sumSquares / Float(frameCount))
        let pcmData = monoSamples.withUnsafeBytes { Data($0) }
        return CapturedAudioChunk(pcmData: pcmData, rms: rms)
    }

    private static func interleavedBuffer<Sample>(
        from buffer: AVAudioPCMBuffer,
        as type: Sample.Type
    ) -> UnsafeBufferPointer<Sample>? {
        guard buffer.format.isInterleaved else { return nil }
        let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard let firstBuffer = audioBuffers.first, let data = firstBuffer.mData else { return nil }
        let count = Int(firstBuffer.mDataByteSize) / MemoryLayout<Sample>.stride
        return UnsafeBufferPointer(start: data.assumingMemoryBound(to: Sample.self), count: count)
    }

    /// R2 hybrid Layer A: snapshot the current accumulated utterance as WAV without clearing it.
    /// The lock only copies the rate-tagged chunk array; assembly and conversion run after unlock.
    /// Returns nil when accumulated audio is below the minimum (avoid re-transcribing fragments).
    func snapshotCurrentUtterancePCM() -> Data? {
        lock.lock()
        let chunks = audioChunks
        lock.unlock()
        guard let pcm = AudioRateTaggedPCMAssembler.assemble(
            chunks,
            targetSampleRate: targetSampleRate
        ), pcm.count > Self.hybridMinSnapshotBytes else {
            return nil
        }
        return createWAVData(from: pcm)
    }

    /// Flush current audio segment without stopping the engine.
    /// - Parameter minRMS: segment-level energy gate. Energy segmentation keeps the 0.005 default (anti-
    ///   hallucination on near-silent flushes). Silero passes `finalSegmentMinRMS` (0.002) for segments it
    ///   confirmed as speech: the VAD verdict replaces the energy judgement, so quiet / far-field speech the
    ///   model heard is not dropped; 0.002 still rejects pure silence / DC offset.
    private func flushSegment(minRMS: Float = 0.005) -> Data? {
        lock.lock()
        let chunks = audioChunks
        audioChunks.removeAll(keepingCapacity: true)
        // Reset realtime tracking state for next segment
        speechAccumulatedDuration = 0
        lastBufferTime = 0
        // Reset the new-segment voice-activity state: the next utterance must re-detect onset
        // from scratch (no carried hysteresis / voiced accumulation across a committed boundary).
        speechActivity.reset()
        segmentVoicedDuration = 0
        lastActivityTapTime = 0
        lock.unlock()
        hasSpeechInSegment = false

        guard let rawPCM = AudioRateTaggedPCMAssembler.assemble(
            chunks,
            targetSampleRate: targetSampleRate
        ) else {
            print("[AudioRecorder] Segment conversion failed, discarding")
            onSegmentDiscarded?(DiscardInfo(reason: .tooShort, bytes: 0, rms: 0))
            return nil
        }

        // Realtime + hybrid require ~0.3s of 16kHz mono 16-bit audio (9600 bytes) to avoid micro-fragment hallucinations
        let minSegmentBytes = (transcriptionMode == .realtime || transcriptionMode == .hybrid) ? 9600 : 1000
        guard rawPCM.count > minSegmentBytes else {
            print("[AudioRecorder] Segment discarded: too short (\(rawPCM.count) bytes, min=\(minSegmentBytes))")
            onSegmentDiscarded?(DiscardInfo(reason: .tooShort, bytes: rawPCM.count, rms: 0))
            return nil
        }

        // Segment-level energy gate: discard near-silent audio to prevent ASR hallucination
        let samples = rawPCM.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let sumSq = samples.reduce(0.0 as Float) { acc, s in
            let f = Float(s) / Float(Int16.max); return acc + f * f
        }
        let segmentRMS = sqrt(sumSq / Float(max(samples.count, 1)))
        guard segmentRMS > minRMS else {
            print("[AudioRecorder] Segment RMS too low (\(segmentRMS)), discarding")
            onSegmentDiscarded?(DiscardInfo(reason: .lowEnergy, bytes: rawPCM.count, rms: segmentRMS))
            return nil
        }

        let wavData = createWAVData(from: rawPCM)
        NSLog("[AudioRecorder] Flushed segment: %d bytes (RMS=%.4f)", wavData.count, segmentRMS)
        return wavData
    }

    private func createWAVData(from pcmData: Data, sampleRate: Int = 16000, channels: Int = 1, bitsPerSample: Int = 16) -> Data {
        let byteRate = sampleRate * channels * (bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = pcmData.count
        let fileSize = 36 + dataSize

        var header = Data(capacity: 44)

        header.append(contentsOf: [UInt8]("RIFF".utf8))
        header.append(contentsOf: withUnsafeBytes(of: UInt32(fileSize).littleEndian) { Array($0) })
        header.append(contentsOf: [UInt8]("WAVE".utf8))

        header.append(contentsOf: [UInt8]("fmt ".utf8))
        header.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(channels).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt32(byteRate).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(blockAlign).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(bitsPerSample).littleEndian) { Array($0) })

        header.append(contentsOf: [UInt8]("data".utf8))
        header.append(contentsOf: withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Array($0) })

        var wavData = header
        wavData.append(pcmData)
        return wavData
    }

}

struct AudioHALStreamFormatSnapshot: Equatable {
    let sampleRate: Double
    let channelCount: UInt32
    let commonFormat: AVAudioCommonFormat
    let formatID: AudioFormatID
    let formatFlags: AudioFormatFlags
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32
    let bitsPerChannel: UInt32
    let isInterleaved: Bool

    init(_ format: AVAudioFormat) {
        let asbd = format.streamDescription.pointee
        sampleRate = format.sampleRate
        channelCount = format.channelCount
        commonFormat = format.commonFormat
        formatID = asbd.mFormatID
        formatFlags = asbd.mFormatFlags
        bytesPerPacket = asbd.mBytesPerPacket
        framesPerPacket = asbd.mFramesPerPacket
        bytesPerFrame = asbd.mBytesPerFrame
        bitsPerChannel = asbd.mBitsPerChannel
        isInterleaved = format.isInterleaved
    }

    var isUsable: Bool { sampleRate > 0 && channelCount > 0 }

    var isSupportedPCM: Bool {
        switch commonFormat {
        case .pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32:
            return true
        default:
            return false
        }
    }
}

enum AudioHALReadinessWaitOutcome: Equatable {
    case ready
    case timedOut
    case cancelled
}

protocol AudioHALReadinessWaiting: AnyObject {
    func waitUntil(
        timeout: TimeInterval,
        isValid: () -> Bool,
        predicate: () -> Bool
    ) -> AudioHALReadinessWaitOutcome
}

final class PollingAudioHALReadinessWaiter: AudioHALReadinessWaiting {
    private let pollInterval: TimeInterval

    init(pollInterval: TimeInterval = 0.01) {
        self.pollInterval = pollInterval
    }

    func waitUntil(
        timeout: TimeInterval,
        isValid: () -> Bool,
        predicate: () -> Bool
    ) -> AudioHALReadinessWaitOutcome {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while isValid() {
            if predicate() { return .ready }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return .timedOut }
            Thread.sleep(forTimeInterval: min(pollInterval, remaining))
        }
        return .cancelled
    }
}

protocol AudioHALInputBackend: AnyObject {
    var configurationRevision: UInt64 { get }
    var isConfigurationObservationInstalled: Bool { get }
    func bindInputDevice(_ deviceID: UInt32) throws
    func currentBoundInputDeviceID() throws -> UInt32
    func outputFormatSnapshot() -> AudioHALStreamFormatSnapshot
    func installNegotiatedTap(_ handler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void)
    func start() throws
    func activateConfigurationTracking(
        expectedRevision: UInt64,
        onConfigurationChange: @escaping () -> Void
    ) -> Bool
    func deactivateConfigurationTracking()
    func noteCallbackFormatDrift()
    func stopAndRemoveTap()
}

final class AudioHALConfigurationRevisionGate {
    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(
        label: "com.example.lingnanvoice.macos.audioConfigurationEvents",
        qos: .userInitiated
    )
    private var storedRevision: UInt64 = 0
    private var active = false
    private var onConfigurationChange: (() -> Void)?

    var revision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return storedRevision
    }

    func noteChange() {
        let callback: (() -> Void)?
        lock.lock()
        storedRevision &+= 1
        callback = active ? onConfigurationChange : nil
        lock.unlock()
        if let callback {
            callbackQueue.async(execute: callback)
        }
    }

    func activate(expectedRevision: UInt64, onConfigurationChange: @escaping () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard storedRevision == expectedRevision else { return false }
        self.onConfigurationChange = onConfigurationChange
        active = true
        return true
    }

    func deactivate() {
        lock.lock()
        active = false
        onConfigurationChange = nil
        lock.unlock()
    }
}

private final class AudioAtomicFlag {
    private var storage: Int32 = 0

    var value: Bool { OSAtomicAdd32Barrier(0, &storage) != 0 }

    func set() {
        _ = OSAtomicCompareAndSwap32Barrier(0, 1, &storage)
    }

    func setIfClear() -> Bool {
        OSAtomicCompareAndSwap32Barrier(0, 1, &storage)
    }

    func clear() {
        _ = OSAtomicCompareAndSwap32Barrier(1, 0, &storage)
    }

}

private final class AudioHALDataPlaneGate {
    private let accepting = AudioAtomicFlag()
    private let invalidated = AudioAtomicFlag()

    var isAccepting: Bool { accepting.value }

    func activate() -> Bool {
        guard !invalidated.value else { return false }
        accepting.set()
        guard !invalidated.value else {
            accepting.clear()
            return false
        }
        return true
    }

    func deactivate() {
        accepting.clear()
    }

    func invalidateForFormatDrift() -> Bool {
        accepting.clear()
        return invalidated.setIfClear()
    }
}

final class SystemAudioHALInputBackend: AudioHALInputBackend {
    private let engine: AVAudioEngine
    private let inputNode: AVAudioInputNode
    private let configurationGate = AudioHALConfigurationRevisionGate()
    private var configurationObserver: NSObjectProtocol?
    private var tapInstalled = false

    var configurationRevision: UInt64 { configurationGate.revision }
    var isConfigurationObservationInstalled: Bool { configurationObserver != nil }

    init() {
        let engine = AVAudioEngine()
        self.engine = engine
        inputNode = engine.inputNode

        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak configurationGate] _ in
            configurationGate?.noteChange()
        }

    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    func bindInputDevice(_ deviceID: UInt32) throws {
        guard let audioUnit = inputNode.audioUnit else {
            throw AudioHALPreparationError.deviceBindingFailed
        }
        var requestedDeviceID = AudioDeviceID(deviceID)
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &requestedDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            print("[AudioRecorder] Failed to bind input device \(deviceID): OSStatus \(status)")
            throw AudioHALPreparationError.deviceBindingFailed
        }
    }

    func currentBoundInputDeviceID() throws -> UInt32 {
        guard let audioUnit = inputNode.audioUnit else {
            throw AudioHALPreparationError.deviceBindingFailed
        }
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            &size
        )
        guard status == noErr else {
            throw AudioHALPreparationError.deviceBindingFailed
        }
        return UInt32(deviceID)
    }

    func outputFormatSnapshot() -> AudioHALStreamFormatSnapshot {
        AudioHALStreamFormatSnapshot(inputNode.outputFormat(forBus: 0))
    }

    func installNegotiatedTap(_ handler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil, block: handler)
        tapInstalled = true
    }

    func start() throws {
        try engine.start()
    }

    func activateConfigurationTracking(
        expectedRevision: UInt64,
        onConfigurationChange: @escaping () -> Void
    ) -> Bool {
        configurationGate.activate(
            expectedRevision: expectedRevision,
            onConfigurationChange: onConfigurationChange
        )
    }

    func deactivateConfigurationTracking() {
        configurationGate.deactivate()
    }

    func noteCallbackFormatDrift() {
        configurationGate.noteChange()
    }

    func stopAndRemoveTap() {
        configurationGate.deactivate()
        engine.stop()
        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }
}

private final class AudioTapReadinessGate {
    enum Observation: Equatable {
        case rejected
        case becameReady
        case alreadyReady
    }

    private let lock = NSLock()
    private let ready = AudioAtomicFlag()
    private let expectedFormat: AudioHALStreamFormatSnapshot
    private var snapshot: AudioHALStreamFormatSnapshot?

    init(expectedFormat: AudioHALStreamFormatSnapshot) {
        self.expectedFormat = expectedFormat
    }

    func observe(_ buffer: AVAudioPCMBuffer) -> Observation {
        if ready.value {
            return AudioHALStreamFormatSnapshot(buffer.format) == expectedFormat
                ? .alreadyReady
                : .rejected
        }
        let candidate = AudioHALStreamFormatSnapshot(buffer.format)
        guard buffer.frameLength > 0, candidate.isUsable, candidate.isSupportedPCM else {
            return .rejected
        }
        guard candidate == expectedFormat else { return .rejected }

        lock.lock()
        defer { lock.unlock() }
        if ready.value { return .alreadyReady }
        snapshot = candidate
        ready.set()
        return .becameReady
    }

    var readinessSnapshot: AudioHALStreamFormatSnapshot? {
        guard ready.value else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    var hasReadiness: Bool {
        ready.value
    }
}

private final class SystemAudioHALSession: AudioHALSession {
    let backend: AudioHALInputBackend
    let dataPlaneGate: AudioHALDataPlaneGate
    let nativeSampleRate: Double
    let inputDevice: ActiveInputDevice
    let shouldPersistUID: Bool
    let acceptedConfigurationRevision: UInt64

    init(
        backend: AudioHALInputBackend,
        dataPlaneGate: AudioHALDataPlaneGate,
        nativeSampleRate: Double,
        inputDevice: ActiveInputDevice,
        shouldPersistUID: Bool,
        acceptedConfigurationRevision: UInt64
    ) {
        self.backend = backend
        self.dataPlaneGate = dataPlaneGate
        self.nativeSampleRate = nativeSampleRate
        self.inputDevice = inputDevice
        self.shouldPersistUID = shouldPersistUID
        self.acceptedConfigurationRevision = acceptedConfigurationRevision
    }

    func activateForPublication(onConfigurationChange: @escaping () -> Void) -> Bool {
        guard backend.activateConfigurationTracking(
            expectedRevision: acceptedConfigurationRevision,
            onConfigurationChange: onConfigurationChange
        ) else {
            return false
        }
        guard dataPlaneGate.activate() else {
            backend.deactivateConfigurationTracking()
            return false
        }
        guard backend.configurationRevision == acceptedConfigurationRevision else {
            dataPlaneGate.deactivate()
            backend.deactivateConfigurationTracking()
            return false
        }
        return true
    }

    func deactivateConfigurationTracking() {
        dataPlaneGate.deactivate()
        backend.deactivateConfigurationTracking()
    }

    func stopAndRemoveTap() {
        backend.stopAndRemoveTap()
    }
}

protocol AudioInputDeviceProviding {
    func inputDevices() throws -> [AudioInputDeviceDescriptor]
    func currentDefaultInputDeviceID() throws -> UInt32?
    func inputDevice(id: UInt32) throws -> AudioInputDeviceDescriptor?
}

extension AudioInputDeviceProviding {
    func currentDefaultInputDeviceID() throws -> UInt32? {
        try inputDevices().first(where: { $0.isSystemDefault && $0.isUsableInput })?.id
    }

    func inputDevice(id: UInt32) throws -> AudioInputDeviceDescriptor? {
        try inputDevices().first(where: { $0.id == id })
    }
}

protocol AudioHALCandidatePreparing: AnyObject {
    func prepareCandidate(
        device: AudioInputDeviceDescriptor,
        role: InputDeviceSelectionRole,
        fallbackReason: InputDeviceFallbackReason?,
        shouldPersistUID: Bool,
        devices: [AudioInputDeviceDescriptor],
        isValid: () -> Bool,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws -> AudioHALSession
}

final class SystemAudioHALPreparer: AudioHALPreparing, AudioHALCandidatePreparing {
    private let deviceProvider: AudioInputDeviceProviding
    private let candidatePreparer: AudioHALCandidatePreparing?
    private let backendFactory: () -> AudioHALInputBackend
    private let readinessWaiter: AudioHALReadinessWaiting
    private let formatStabilizationTimeout: TimeInterval
    private let callbackReadinessTimeout: TimeInterval

    init(
        deviceProvider: AudioInputDeviceProviding = CoreAudioInputDeviceProvider(),
        candidatePreparer: AudioHALCandidatePreparing? = nil,
        backendFactory: @escaping () -> AudioHALInputBackend = { SystemAudioHALInputBackend() },
        readinessWaiter: AudioHALReadinessWaiting = PollingAudioHALReadinessWaiter(),
        formatStabilizationTimeout: TimeInterval = 0.75,
        callbackReadinessTimeout: TimeInterval = 1.25
    ) {
        self.deviceProvider = deviceProvider
        self.candidatePreparer = candidatePreparer
        self.backendFactory = backendFactory
        self.readinessWaiter = readinessWaiter
        self.formatStabilizationTimeout = formatStabilizationTimeout
        self.callbackReadinessTimeout = callbackReadinessTimeout
    }

    func prepare(
        request: ContinuousAudioStartRequest,
        isValid: () -> Bool,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws -> AudioHALSession {
        try requireValid(isValid)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            throw AudioHALPreparationError.permissionDenied
        default:
            break
        }

        let devices: [AudioInputDeviceDescriptor]
        do {
            devices = try deviceProvider.inputDevices()
        } catch {
            print("[AudioRecorder] Failed to enumerate input devices: \(error)")
            throw AudioHALPreparationError.engineStartFailed
        }
        try requireValid(isValid)

        guard let resolution = PreferredInputDeviceResolver.resolve(
            devices: devices,
            persistedUID: request.preferredInputDeviceUID
        ) else {
            throw AudioHALPreparationError.noInputDevice
        }

        do {
            return try (candidatePreparer ?? self).prepareCandidate(
                device: resolution.device,
                role: resolution.selectionRole,
                fallbackReason: resolution.fallbackReason,
                shouldPersistUID: resolution.shouldPersistUID,
                devices: devices,
                isValid: isValid,
                tapHandler: tapHandler
            )
        } catch let error as AudioHALPreparationError {
            if error == .cancelled { throw error }
            try requireValid(isValid)
            let refreshedDevices: [AudioInputDeviceDescriptor]
            do {
                refreshedDevices = try deviceProvider.inputDevices()
            } catch {
                throw AudioHALPreparationError.engineStartFailed
            }
            try requireValid(isValid)
            guard let systemDefault = refreshedDevices.first(where: {
                $0.isSystemDefault && $0.isUsableInput
            }) else {
                throw AudioHALPreparationError.noInputDevice
            }
            guard let refreshedResolution = PreferredInputDeviceResolver.resolve(
                devices: refreshedDevices,
                persistedUID: request.preferredInputDeviceUID
            ) else {
                throw AudioHALPreparationError.noInputDevice
            }
            let refreshedFallbackReason: InputDeviceFallbackReason = resolution.selectionRole == .preferred
                ? .preferredNotReady
                : (resolution.fallbackReason ?? .preferredUnavailable)
            let retryResolution: PreferredInputDeviceResolution
            if refreshedResolution.selectionRole == .preferred,
               refreshedResolution.device.isSystemDefault {
                retryResolution = refreshedResolution
                print("[AudioRecorder] Refreshing input devices and retrying preferred system default")
            } else {
                retryResolution = PreferredInputDeviceResolution(
                    device: systemDefault,
                    selectionRole: .systemDefaultFallback,
                    fallbackReason: refreshedFallbackReason,
                    shouldPersistUID: false
                )
                print("[AudioRecorder] Refreshing input devices and trying current system default")
            }
            return try (candidatePreparer ?? self).prepareCandidate(
                device: retryResolution.device,
                role: retryResolution.selectionRole,
                fallbackReason: retryResolution.fallbackReason,
                shouldPersistUID: retryResolution.shouldPersistUID,
                devices: refreshedDevices,
                isValid: isValid,
                tapHandler: tapHandler
            )
        }
    }

    private struct StableConfiguration {
        let device: AudioInputDeviceDescriptor
        let format: AudioHALStreamFormatSnapshot
        let revision: UInt64
    }

    private func waitForStableConfiguration(
        deviceID: UInt32,
        useSystemDefaultRoute: Bool,
        requireRevisionAfter baselineRevision: UInt64?,
        backend: AudioHALInputBackend,
        isValid: () -> Bool
    ) throws -> StableConfiguration {
        var priorFormat: AudioHALStreamFormatSnapshot?
        var priorRevision: UInt64?
        var stableObservationCount = 0
        var accepted: StableConfiguration?

        let outcome = readinessWaiter.waitUntil(
            timeout: formatStabilizationTimeout,
            isValid: isValid
        ) {
            let revision = backend.configurationRevision
            if let baselineRevision, revision <= baselineRevision {
                stableObservationCount = 0
                return false
            }
            guard let liveDevice = try? self.deviceProvider.inputDevice(id: deviceID),
                  liveDevice.isUsableInput,
                  let nominalRate = liveDevice.nominalSampleRate,
                  nominalRate > 0 else {
                stableObservationCount = 0
                return false
            }
            if useSystemDefaultRoute {
                guard (try? self.deviceProvider.currentDefaultInputDeviceID()) == deviceID else {
                    stableObservationCount = 0
                    return false
                }
            } else {
                guard (try? backend.currentBoundInputDeviceID()) == deviceID else {
                    stableObservationCount = 0
                    return false
                }
            }

            let format = backend.outputFormatSnapshot()
            guard format.isUsable, format.isSupportedPCM else {
                stableObservationCount = 0
                return false
            }
            if !useSystemDefaultRoute,
               abs(format.sampleRate - nominalRate) > 0.5 {
                stableObservationCount = 0
                return false
            }

            if priorRevision == revision, priorFormat == format {
                stableObservationCount += 1
            } else {
                priorRevision = revision
                priorFormat = format
                stableObservationCount = 1
            }
            guard stableObservationCount >= 2 else { return false }
            accepted = StableConfiguration(device: liveDevice, format: format, revision: revision)
            return true
        }

        switch outcome {
        case .ready:
            guard let accepted else { throw AudioHALPreparationError.invalidInputFormat }
            return accepted
        case .timedOut:
            throw AudioHALPreparationError.invalidInputFormat
        case .cancelled:
            throw AudioHALPreparationError.cancelled
        }
    }

    func prepareCandidate(
        device: AudioInputDeviceDescriptor,
        role: InputDeviceSelectionRole,
        fallbackReason: InputDeviceFallbackReason?,
        shouldPersistUID: Bool,
        devices: [AudioInputDeviceDescriptor],
        isValid: () -> Bool,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws -> AudioHALSession {
        try requireValid(isValid)
        let backend = backendFactory()
        var transferred = false
        defer {
            if !transferred {
                backend.stopAndRemoveTap()
            }
        }

        guard backend.isConfigurationObservationInstalled else {
            throw AudioHALPreparationError.engineStartFailed
        }

        try requireValid(isValid)
        let preBindFormat = backend.outputFormatSnapshot()
        let preMutationRevision = backend.configurationRevision
        let useSystemDefaultRoute = device.isSystemDefault
        let stableConfiguration: StableConfiguration

        if useSystemDefaultRoute {
            stableConfiguration = try waitForStableConfiguration(
                deviceID: device.id,
                useSystemDefaultRoute: true,
                requireRevisionAfter: nil,
                backend: backend,
                isValid: isValid
            )
            print("[AudioRecorder] HAL route=system-default target=\(device.id) revision=\(stableConfiguration.revision) format=\(stableConfiguration.format.sampleRate)Hz")
        } else {
            try backend.bindInputDevice(device.id)
            try requireValid(isValid)
            guard try backend.currentBoundInputDeviceID() == device.id else {
                print("[AudioRecorder] Input device readback did not match requested route")
                throw AudioHALPreparationError.deviceBindingFailed
            }
            stableConfiguration = try waitForStableConfiguration(
                deviceID: device.id,
                useSystemDefaultRoute: false,
                requireRevisionAfter: preMutationRevision,
                backend: backend,
                isValid: isValid
            )
            print("[AudioRecorder] HAL route=direct target=\(device.id) revision=\(stableConfiguration.revision) preFormat=\(preBindFormat.sampleRate)Hz postFormat=\(stableConfiguration.format.sampleRate)Hz")
        }

        let readinessGate = AudioTapReadinessGate(expectedFormat: stableConfiguration.format)
        let dataPlaneGate = AudioHALDataPlaneGate()
        backend.installNegotiatedTap { [weak backend] buffer, time in
            let observation = readinessGate.observe(buffer)
            if observation == .alreadyReady, dataPlaneGate.isAccepting {
                tapHandler(buffer, time)
            } else if observation == .rejected,
                      readinessGate.hasReadiness,
                      dataPlaneGate.invalidateForFormatDrift() {
                backend?.noteCallbackFormatDrift()
            }
        }
        try requireValid(isValid)

        do {
            try backend.start()
        } catch {
            print("[AudioRecorder] Failed to start input \(device.name): \(error)")
            throw AudioHALPreparationError.engineStartFailed
        }

        let callbackReady = readinessWaiter.waitUntil(
            timeout: callbackReadinessTimeout,
            isValid: isValid
        ) {
            readinessGate.readinessSnapshot != nil
        }
        switch callbackReady {
        case .ready:
            break
        case .timedOut:
            print("[AudioRecorder] Input started but returned no valid audio buffers: \(device.name)")
            throw AudioHALPreparationError.inputStreamNotReady
        case .cancelled:
            throw AudioHALPreparationError.cancelled
        }
        try requireValid(isValid)

        guard let callbackFormat = readinessGate.readinessSnapshot else {
            throw AudioHALPreparationError.inputStreamNotReady
        }

        guard backend.configurationRevision == stableConfiguration.revision,
              backend.outputFormatSnapshot() == callbackFormat else {
            print("[AudioRecorder] Input configuration changed after readiness")
            throw AudioHALPreparationError.invalidInputFormat
        }

        if useSystemDefaultRoute {
            guard try deviceProvider.currentDefaultInputDeviceID() == stableConfiguration.device.id else {
                print("[AudioRecorder] System default input changed during startup")
                throw AudioHALPreparationError.deviceBindingFailed
            }
        } else if try backend.currentBoundInputDeviceID() != stableConfiguration.device.id {
            print("[AudioRecorder] Direct input route changed before publication")
            throw AudioHALPreparationError.deviceBindingFailed
        }

        guard callbackFormat.isUsable, callbackFormat.isSupportedPCM else {
            print("[AudioRecorder] No valid callback format for \(device.name): \(callbackFormat)")
            throw AudioHALPreparationError.invalidInputFormat
        }
        let actualDescriptor = stableConfiguration.device
        transferred = true
        print("[AudioRecorder] Input buffer ready device=\(actualDescriptor.id) format=\(callbackFormat.sampleRate)Hz channels=\(callbackFormat.channelCount)")
        return SystemAudioHALSession(
            backend: backend,
            dataPlaneGate: dataPlaneGate,
            nativeSampleRate: callbackFormat.sampleRate,
            inputDevice: ActiveInputDevice(
                id: actualDescriptor.id,
                uid: actualDescriptor.uid,
                name: actualDescriptor.name,
                selectionRole: role,
                fallbackReason: fallbackReason
            ),
            shouldPersistUID: shouldPersistUID,
            acceptedConfigurationRevision: stableConfiguration.revision
        )
    }

    private func requireValid(_ isValid: () -> Bool) throws {
        guard isValid() else { throw AudioHALPreparationError.cancelled }
    }
}

struct CoreAudioInputDeviceProvider: AudioInputDeviceProviding {
    private enum ProviderError: Error {
        case property(OSStatus)
    }

    func inputDevices() throws -> [AudioInputDeviceDescriptor] {
        let defaultID = try defaultInputDeviceID()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard status == noErr else { throw ProviderError.property(status) }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return [] }
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        status = deviceIDs.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                bytes.baseAddress!
            )
        }
        guard status == noErr else { throw ProviderError.property(status) }

        return deviceIDs.compactMap { descriptor(for: $0, defaultID: defaultID) }
    }

    func currentDefaultInputDeviceID() throws -> UInt32? {
        try defaultInputDeviceID().map { UInt32($0) }
    }

    func inputDevice(id: UInt32) throws -> AudioInputDeviceDescriptor? {
        let deviceID = AudioDeviceID(id)
        return descriptor(for: deviceID, defaultID: try defaultInputDeviceID())
    }

    private func descriptor(
        for deviceID: AudioDeviceID,
        defaultID: AudioDeviceID?
    ) -> AudioInputDeviceDescriptor? {
        guard isAlive(deviceID), let channelCount = inputChannelCount(deviceID), channelCount > 0 else {
            return nil
        }
        return AudioInputDeviceDescriptor(
            id: UInt32(deviceID),
            uid: stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
            name: stringProperty(deviceID, selector: kAudioDevicePropertyDeviceNameCFString)
                ?? "输入设备 \(deviceID)",
            inputChannelCount: channelCount,
            isSystemDefault: deviceID == defaultID,
            nominalSampleRate: nominalSampleRate(deviceID)
        )
    }

    private func defaultInputDeviceID() throws -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr else { throw ProviderError.property(status) }
        return deviceID == kAudioObjectUnknown ? nil : deviceID
    }

    private func isAlive(_ deviceID: AudioDeviceID) -> Bool {
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
        return status == noErr && alive != 0
    }

    private func inputChannelCount(_ deviceID: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr, dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return nil }

        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, storage)
        guard status == noErr else { return nil }
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) {
            $0 + Int($1.mNumberChannels)
        }
    }

    private func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? Double(rate) : nil
    }

    private func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        let string = value as String
        return string.isEmpty ? nil : string
    }
}
