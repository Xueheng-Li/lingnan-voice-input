import AVFoundation
import Foundation
import os

// MARK: - Standalone meeting microphone HAL lifecycle

enum MeetingMicrophoneHALFailure: Error, Equatable, Sendable {
    case cancelled
    case unavailable
    case invalidInputFormat
    case engineStartFailed
}

enum MeetingMicrophoneHALStartResult: Equatable, Sendable {
    case started
    case failed(MeetingMicrophoneHALFailure)
    case timedOut
    case busy
    case workerPoisoned
}

enum MeetingMicrophoneHALRestartResult: Equatable, Sendable {
    case restarted
    case failed(MeetingMicrophoneHALFailure)
    case timedOutPreservingActiveSession
    case timedOutMicrophoneUnavailable
    case busy
    case workerPoisoned
}

enum MeetingMicrophoneHALStopResult: Equatable, Sendable {
    case stopped
    case timedOut
    case busy
    case workerPoisoned
}

protocol MeetingMicrophoneHALSession: AnyObject {
    var configurationChangeObject: AnyObject? { get }
    func stopAndRemoveTap()
}

protocol MeetingMicrophoneHALPreparing: AnyObject {
    func prepare(
        isValid: () -> Bool,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws -> MeetingMicrophoneHALSession
}

private final class SystemMeetingMicrophoneHALSession: MeetingMicrophoneHALSession {
    private let engine: AVAudioEngine
    private let inputNode: AVAudioInputNode

    var configurationChangeObject: AnyObject? { engine }

    init(engine: AVAudioEngine, inputNode: AVAudioInputNode) {
        self.engine = engine
        self.inputNode = inputNode
    }

    func stopAndRemoveTap() {
        inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

final class SystemMeetingMicrophoneHALPreparer: MeetingMicrophoneHALPreparing {
    func prepare(
        isValid: () -> Bool,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws -> MeetingMicrophoneHALSession {
        guard isValid() else { throw MeetingMicrophoneHALFailure.cancelled }
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        var tapInstalled = false
        var transferred = false
        defer {
            if !transferred {
                if tapInstalled { inputNode.removeTap(onBus: 0) }
                engine.stop()
            }
        }

        guard isValid() else { throw MeetingMicrophoneHALFailure.cancelled }
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw MeetingMicrophoneHALFailure.invalidInputFormat
        }
        guard isValid() else { throw MeetingMicrophoneHALFailure.cancelled }
        inputNode.installTap(
            onBus: 0,
            bufferSize: 4096,
            format: inputFormat,
            block: tapHandler
        )
        tapInstalled = true
        guard isValid() else { throw MeetingMicrophoneHALFailure.cancelled }
        do {
            try engine.start()
        } catch {
            throw MeetingMicrophoneHALFailure.engineStartFailed
        }
        guard isValid() else { throw MeetingMicrophoneHALFailure.cancelled }
        transferred = true
        return SystemMeetingMicrophoneHALSession(engine: engine, inputNode: inputNode)
    }
}

/// Owns the standalone meeting microphone's complete AVAudioEngine lifecycle. Every HAL touch,
/// observer removal, and final session release is confined to `workerQueue`; callers receive only
/// value results and may therefore update UI without retaining an AVAudioEngine on MainActor.
final class MeetingMicrophoneHALController: @unchecked Sendable {
    private struct PendingStart {
        let operation: AudioHALOperation
        let result: OneShotResult<MeetingMicrophoneHALStartResult>
        var deadline: AudioDeadlineCancellation?
    }

    private struct PendingRestart {
        let operation: AudioHALOperation
        let result: OneShotResult<MeetingMicrophoneHALRestartResult>
        var deadline: AudioDeadlineCancellation?
    }

    private struct PendingStop {
        let operation: AudioHALOperation
        let result: OneShotResult<MeetingMicrophoneHALStopResult>
        var deadline: AudioDeadlineCancellation?
    }

    private let stateLock = NSLock()
    private let observerLock = NSLock()
    private let workerQueue = DispatchQueue(
        label: "com.example.lingnanvoice.macos.meetingMicrophoneHAL",
        qos: .userInitiated
    )
    private let preparer: MeetingMicrophoneHALPreparing
    private let deadlineScheduler: AudioDeadlineScheduling
    private let automaticRestartResultHandler: (@Sendable (UInt64, MeetingMicrophoneHALRestartResult) -> Void)?
    private var arbiter = AudioHALOperationArbiter()
    private var nextOperationID: UInt64 = 0
    private var activeSession: MeetingMicrophoneHALSession?
    private var activeTapHandler: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private var activeBeforeRestart: (() -> Void)?
    private var configChangeObserver: NSObjectProtocol?
    private var pendingStart: PendingStart?
    private var pendingRestart: PendingRestart?
    private var pendingStop: PendingStop?
    private var restartWithDetachedSession: AudioHALOperation?
    private var availabilityWaiters: [OneShotResult<Void>] = []

    init(
        preparer: MeetingMicrophoneHALPreparing = SystemMeetingMicrophoneHALPreparer(),
        deadlineScheduler: AudioDeadlineScheduling = DispatchAudioDeadlineScheduler(),
        automaticRestartResultHandler: (@Sendable (UInt64, MeetingMicrophoneHALRestartResult) -> Void)? = nil
    ) {
        self.preparer = preparer
        self.deadlineScheduler = deadlineScheduler
        self.automaticRestartResultHandler = automaticRestartResultHandler
    }

    func start(
        generation: UInt64,
        timeout: TimeInterval,
        beforeRestart: @escaping () -> Void = {},
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) async -> MeetingMicrophoneHALStartResult {
        let result = OneShotResult<MeetingMicrophoneHALStartResult>()
        let (operation, disposition) = stateLock.withLock {
            let operation = nextOperationLocked(kind: .start, generation: generation)
            let disposition = arbiter.beginStart(operation)
            if disposition == .accepted {
                pendingStart = PendingStart(operation: operation, result: result, deadline: nil)
            }
            return (operation, disposition)
        }

        switch disposition {
        case .accepted:
            let deadline = deadlineScheduler.schedule(after: timeout) { [weak self] in
                self?.handleStartDeadline(operation)
            }
            let attached = stateLock.withLock {
                guard pendingStart?.operation == operation else { return false }
                pendingStart?.deadline = deadline
                return true
            }
            if !attached {
                deadline.cancel()
            }
            workerQueue.async { [weak self] in
                self?.performStart(
                    operation: operation,
                    beforeRestart: beforeRestart,
                    tapHandler: tapHandler
                )
            }
        case .busy:
            result.resolve(.busy)
        case .workerPoisoned:
            result.resolve(.workerPoisoned)
        }
        return await result.value()
    }

    func stop(generation: UInt64, timeout: TimeInterval) async -> MeetingMicrophoneHALStopResult {
        let result = OneShotResult<MeetingMicrophoneHALStopResult>()
        let stopSetup: (
            AudioHALOperation?,
            AudioHALOperationArbiter.StopBeginDisposition,
            AudioDeadlineCancellation?,
            OneShotResult<MeetingMicrophoneHALRestartResult>?
        ) = stateLock.withLock {
            let candidate = nextOperationLocked(kind: .stop, generation: generation)
            let disposition = arbiter.beginStop(candidate)
            switch disposition {
            case .enqueue, .waitForCurrentWorker:
                pendingStop = PendingStop(operation: candidate, result: result, deadline: nil)
                if disposition == .waitForCurrentWorker {
                    let deadline = pendingRestart?.deadline
                    let restartResult = pendingRestart?.result
                    pendingRestart = nil
                    return (candidate, disposition, deadline, restartResult)
                }
                return (candidate, disposition, nil, nil)
            case .busy, .workerPoisoned:
                return (nil, disposition, nil, nil)
            }
        }
        let (operation, disposition, restartDeadline, interruptedRestartResult) = stopSetup
        restartDeadline?.cancel()
        interruptedRestartResult?.resolve(.busy)

        guard let operation else {
            result.resolve(disposition == .workerPoisoned ? .workerPoisoned : .busy)
            return await result.value()
        }
        let deadline = deadlineScheduler.schedule(after: timeout) { [weak self] in
            self?.handleStopDeadline(operation)
        }
        let attached = stateLock.withLock {
            guard pendingStop?.operation == operation else { return false }
            pendingStop?.deadline = deadline
            return true
        }
        if !attached {
            deadline.cancel()
        }
        if disposition == .enqueue {
            workerQueue.async { [weak self] in self?.performStop(operation) }
        }
        return await result.value()
    }

    func waitUntilAvailable() async {
        let waiter = OneShotResult<Void>()
        let shouldWait = stateLock.withLock {
            guard !arbiter.isHALAvailableForNewSession else { return false }
            availabilityWaiters.append(waiter)
            return true
        }
        if shouldWait {
            await waiter.value()
        }
    }

    private func nextOperationLocked(
        kind: AudioHALOperation.Kind,
        generation: UInt64
    ) -> AudioHALOperation {
        nextOperationID &+= 1
        return AudioHALOperation(id: nextOperationID, generation: generation, kind: kind)
    }

    private func operationCanContinue(_ operation: AudioHALOperation) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return arbiter.canContinue(operation)
    }

    private func handleStartDeadline(_ operation: AudioHALOperation) {
        var pending: PendingStart?
        stateLock.lock()
        if arbiter.abandon(operation) {
            pending = pendingStart
            pendingStart = nil
        }
        stateLock.unlock()
        pending?.result.resolve(.timedOut)
    }

    private func performStart(
        operation: AudioHALOperation,
        beforeRestart: @escaping () -> Void,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        guard operationCanContinue(operation) else {
            retireWorker(operation)
            return
        }
        do {
            let session = try preparer.prepare(
                isValid: { [weak self] in self?.operationCanContinue(operation) == true },
                tapHandler: tapHandler
            )
            var pending: PendingStart?
            var published = false
            stateLock.lock()
            if arbiter.canContinue(operation), arbiter.finishSuccess(operation) {
                activeSession = session
                activeTapHandler = tapHandler
                activeBeforeRestart = beforeRestart
                pending = pendingStart
                pendingStart = nil
                published = true
            }
            stateLock.unlock()
            guard published else {
                session.stopAndRemoveTap()
                retireWorker(operation)
                return
            }
            installConfigurationObserver(
                for: session.configurationChangeObject,
                generation: operation.generation
            )
            pending?.deadline?.cancel()
            pending?.result.resolve(.started)
        } catch let error as MeetingMicrophoneHALFailure {
            finishStartFailure(error, operation: operation)
        } catch {
            finishStartFailure(.engineStartFailed, operation: operation)
        }
    }

    private func finishStartFailure(
        _ error: MeetingMicrophoneHALFailure,
        operation: AudioHALOperation
    ) {
        var pending: PendingStart?
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        if arbiter.finishFailure(operation) {
            pending = pendingStart
            pendingStart = nil
        } else if arbiter.ownsWorker(operation) {
            _ = arbiter.retire(operation)
        }
        waiters = takeAvailabilityWaitersIfReadyLocked()
        stateLock.unlock()
        pending?.deadline?.cancel()
        pending?.result.resolve(.failed(error))
        waiters.forEach { $0.resolve(()) }
    }

    private func installConfigurationObserver(for object: AnyObject?, generation: UInt64) {
        clearConfigurationObserver()
        guard let object else { return }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: object,
            queue: nil
        ) { [weak self] _ in
            Task { [weak self] in
                guard let self else { return }
                let result = await self.restart(generation: generation, timeout: 5)
                self.automaticRestartResultHandler?(generation, result)
            }
        }
        observerLock.lock()
        configChangeObserver = observer
        observerLock.unlock()
    }

    private func clearConfigurationObserver() {
        observerLock.lock()
        let observer = configChangeObserver
        configChangeObserver = nil
        observerLock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func restart(
        generation: UInt64,
        timeout: TimeInterval
    ) async -> MeetingMicrophoneHALRestartResult {
        let result = OneShotResult<MeetingMicrophoneHALRestartResult>()
        let (operation, disposition) = stateLock.withLock {
            let operation = nextOperationLocked(kind: .restart, generation: generation)
            let disposition = arbiter.beginRestart(operation)
            if disposition == .accepted {
                pendingRestart = PendingRestart(operation: operation, result: result, deadline: nil)
            }
            return (operation, disposition)
        }

        guard disposition == .accepted else {
            result.resolve(disposition == .workerPoisoned ? .workerPoisoned : .busy)
            return await result.value()
        }
        let deadline = deadlineScheduler.schedule(after: timeout) { [weak self] in
            self?.handleRestartDeadline(operation)
        }
        let attached = stateLock.withLock {
            guard pendingRestart?.operation == operation else { return false }
            pendingRestart?.deadline = deadline
            return true
        }
        if !attached {
            deadline.cancel()
        }
        workerQueue.async { [weak self] in self?.performRestart(operation) }
        return await result.value()
    }

    private func handleRestartDeadline(_ operation: AudioHALOperation) {
        var pending: PendingRestart?
        var activeSessionWasPreserved = true
        stateLock.lock()
        if arbiter.abandon(operation) {
            pending = pendingRestart
            pendingRestart = nil
            activeSessionWasPreserved = restartWithDetachedSession != operation
        }
        stateLock.unlock()
        pending?.result.resolve(
            activeSessionWasPreserved
                ? .timedOutPreservingActiveSession
                : .timedOutMicrophoneUnavailable
        )
    }

    private func performRestart(_ operation: AudioHALOperation) {
        var oldSession: MeetingMicrophoneHALSession?
        var tapHandler: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
        var beforeRestart: (() -> Void)?
        var shouldPrepare = false
        var shouldRetire = false
        var activeSessionWasDetached = false
        stateLock.lock()
        switch arbiter.state {
        case .running(let current) where current == operation:
            oldSession = activeSession
            activeSession = nil
            restartWithDetachedSession = operation
            tapHandler = activeTapHandler
            beforeRestart = activeBeforeRestart
            shouldPrepare = true
            activeSessionWasDetached = true
        case .retiring(let current, .finishStop(_)) where current == operation:
            oldSession = activeSession
            activeSession = nil
            restartWithDetachedSession = operation
            activeTapHandler = nil
            activeBeforeRestart = nil
            shouldRetire = true
            activeSessionWasDetached = true
        case .retiring(let current, .active(_)) where current == operation:
            // Deadline fired before this worker began. Preserve the healthy active engine.
            shouldRetire = true
        default:
            break
        }
        stateLock.unlock()
        guard shouldPrepare || shouldRetire else { return }

        if activeSessionWasDetached {
            clearConfigurationObserver()
            oldSession?.stopAndRemoveTap()
        }
        guard shouldPrepare, let tapHandler else {
            retireWorker(operation, activeSessionWasDetached: activeSessionWasDetached)
            return
        }
        guard operationCanContinue(operation) else {
            retireWorker(operation, activeSessionWasDetached: activeSessionWasDetached)
            return
        }
        beforeRestart?()
        guard operationCanContinue(operation) else {
            retireWorker(operation, activeSessionWasDetached: activeSessionWasDetached)
            return
        }

        do {
            let session = try preparer.prepare(
                isValid: { [weak self] in self?.operationCanContinue(operation) == true },
                tapHandler: tapHandler
            )
            var pending: PendingRestart?
            var published = false
            stateLock.lock()
            if arbiter.canContinue(operation), arbiter.finishSuccess(operation) {
                activeSession = session
                restartWithDetachedSession = nil
                pending = pendingRestart
                pendingRestart = nil
                published = true
            }
            stateLock.unlock()
            guard published else {
                session.stopAndRemoveTap()
                retireWorker(operation, activeSessionWasDetached: activeSessionWasDetached)
                return
            }
            installConfigurationObserver(
                for: session.configurationChangeObject,
                generation: operation.generation
            )
            pending?.deadline?.cancel()
            pending?.result.resolve(.restarted)
        } catch let error as MeetingMicrophoneHALFailure {
            finishRestartFailure(
                error,
                operation: operation,
                activeSessionWasDetached: activeSessionWasDetached
            )
        } catch {
            finishRestartFailure(
                .engineStartFailed,
                operation: operation,
                activeSessionWasDetached: activeSessionWasDetached
            )
        }
    }

    private func finishRestartFailure(
        _ error: MeetingMicrophoneHALFailure,
        operation: AudioHALOperation,
        activeSessionWasDetached: Bool
    ) {
        var pending: PendingRestart?
        stateLock.lock()
        let finished = activeSessionWasDetached
            ? arbiter.finishRestartWithoutActiveSession(operation)
            : arbiter.finishFailure(operation)
        if finished {
            if activeSessionWasDetached {
                activeTapHandler = nil
                activeBeforeRestart = nil
            }
            restartWithDetachedSession = nil
            pending = pendingRestart
            pendingRestart = nil
        }
        stateLock.unlock()
        if let pending {
            pending.deadline?.cancel()
            pending.result.resolve(.failed(error))
        } else {
            retireWorker(operation, activeSessionWasDetached: activeSessionWasDetached)
        }
    }

    private func handleStopDeadline(_ operation: AudioHALOperation) {
        var pending: PendingStop?
        stateLock.lock()
        if arbiter.abandon(operation) || arbiter.hasQueuedStop(operation) {
            pending = pendingStop
            pendingStop = nil
        }
        stateLock.unlock()
        pending?.result.resolve(.timedOut)
    }

    private func performStop(_ operation: AudioHALOperation) {
        stateLock.lock()
        let session = arbiter.ownsWorker(operation) ? activeSession : nil
        if session != nil {
            activeSession = nil
            activeTapHandler = nil
            activeBeforeRestart = nil
        }
        stateLock.unlock()
        clearConfigurationObserver()
        session?.stopAndRemoveTap()

        var pending: PendingStop?
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        if arbiter.finishSuccess(operation) {
            pending = pendingStop
            pendingStop = nil
        } else if arbiter.ownsWorker(operation) {
            _ = arbiter.retire(operation)
        }
        waiters = takeAvailabilityWaitersIfReadyLocked()
        stateLock.unlock()
        pending?.deadline?.cancel()
        pending?.result.resolve(.stopped)
        waiters.forEach { $0.resolve(()) }
    }

    private func retireWorker(
        _ operation: AudioHALOperation,
        activeSessionWasDetached: Bool = false
    ) {
        var queuedStop: PendingStop?
        var waiters: [OneShotResult<Void>] = []
        stateLock.lock()
        let action = activeSessionWasDetached
            ? arbiter.retireRestartWithoutActiveSession(operation)
            : arbiter.retire(operation)
        if activeSessionWasDetached {
            activeTapHandler = nil
            activeBeforeRestart = nil
            restartWithDetachedSession = nil
        }
        if let action, case .finishStop(let stopOperation) = action,
           pendingStop?.operation == stopOperation {
            queuedStop = pendingStop
            pendingStop = nil
            activeTapHandler = nil
            activeBeforeRestart = nil
        }
        waiters = takeAvailabilityWaitersIfReadyLocked()
        stateLock.unlock()
        queuedStop?.deadline?.cancel()
        queuedStop?.result.resolve(.stopped)
        waiters.forEach { $0.resolve(()) }
    }

    private func takeAvailabilityWaitersIfReadyLocked() -> [OneShotResult<Void>] {
        guard arbiter.isHALAvailableForNewSession else { return [] }
        let waiters = availabilityWaiters
        availabilityWaiters.removeAll()
        return waiters
    }

    #if DEBUG
    var debugState: AudioHALOperationArbiter.State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return arbiter.state
    }

    func debugRequestRestart(generation: UInt64, timeout: TimeInterval = 5) {
        Task { _ = await restart(generation: generation, timeout: timeout) }
    }

    func debugBlockWorker(entered: OneShotResult<Void>, release: DispatchSemaphore) {
        workerQueue.async {
            entered.resolve(())
            release.wait()
        }
    }

    func debugDrainWorker() async {
        await withCheckedContinuation { continuation in
            workerQueue.async { continuation.resume() }
        }
    }
    #endif
}

struct MeetingRecordingStopPayload: Equatable, Sendable {
    let url: URL
    let duration: TimeInterval
    let microphoneCleanupPending: Bool
}

enum MeetingRecordingStopResult: Equatable, Sendable {
    case stopped(MeetingRecordingStopPayload)
    case timedOut(MeetingRecordingStopPayload)
    case notRecording

    var payload: MeetingRecordingStopPayload? {
        switch self {
        case .stopped(let payload), .timedOut(let payload): return payload
        case .notRecording: return nil
        }
    }
}

enum MeetingRecordingStartResult: Equatable, Sendable {
    case started(URL)
    case alreadyRecording
    case fileFailure(String)
    case microphoneFailed(MeetingMicrophoneHALFailure)
    case microphoneTimedOut
    case microphoneBusy
    case microphoneWorkerPoisoned
}

enum MeetingRecordingLifecycle: Equatable, Sendable {
    case idle
    case starting(UUID)
    case recording(UUID)
    case stopping(UUID)

    var meetingID: UUID? {
        switch self {
        case .idle: return nil
        case .starting(let id), .recording(let id), .stopping(let id): return id
        }
    }

    var preventsTermination: Bool { meetingID != nil }
}

enum MeetingRecordingStartSettlement: Equatable, Sendable {
    case ready
    case failed
}

// MARK: - MeetingRecorder

@Observable
class MeetingRecorder: SystemAudioCaptureDelegate {
    static let shared = MeetingRecorder()

    struct LiveSegmentRow: Identifiable, Sendable {
        enum Status: Sendable {
            case pending
            case processing
            case completed
            case failed
        }

        var id: Int { index }

        let index: Int
        let startTime: TimeInterval
        let endTime: TimeInterval
        let status: Status
        let text: String?
        let failureReason: String?
    }

    private var audioCapture: SystemAudioCapture?
    private var audioFile: AVAudioFile?
    private var recordingFileURL: URL?
    private var useWAVFallback = false
    private var durationTimer: Timer?
    private let fileWriteQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.fileWrite")
    private let logger = Logger(subsystem: "com.example.lingnanvoice.macos", category: "MeetingRecorder")

    // Public state (main thread only)
    private(set) var lifecycle: MeetingRecordingLifecycle = .idle
    var isRecording: Bool {
        if case .recording = lifecycle { return true }
        return false
    }
    var hasActiveMeetingLifecycle: Bool { lifecycle.preventsTermination }
    var isPaused = false
    /// True after the SCStream died mid-recording but recording continued on the microphone
    /// alone (degraded mode). Drives the persistent orange "mic-only" banner. Main thread only.
    var degradedToMicOnly = false
    var currentDuration: TimeInterval = 0
    var currentRMS: Float = 0
    /// System-audio (other party) level, computed pre-mix. Main thread only.
    var systemRMS: Float = 0
    /// Microphone (me) level, computed pre-mix. Main thread only.
    var micRMS: Float = 0
    /// True when no system-audio buffers have arrived within the first few seconds of
    /// active (non-paused) recording (likely screen-recording permission not actually in
    /// effect). Does NOT stop recording — only surfaced to UI. Main thread only.
    /// Auto-clears if the system stream later starts delivering buffers.
    var systemSignalMissing = false
    /// True when no microphone buffers have arrived within the first few seconds of active
    /// recording (likely mic route changed / device unplugged). Surfaced to UI only.
    /// Auto-clears if the mic stream later starts delivering buffers. Main thread only.
    var micSignalMissing = false
    /// Debounced "system audio currently has signal" flag (single source of truth for the
    /// UI text label). Driven by recent system RMS over a short hysteresis window — NOT the
    /// instantaneous per-block RMS, so the label does not flicker between speech pauses.
    /// Main thread only.
    var systemHasSignal = false
    /// Debounced "microphone currently has signal" flag. Main thread only.
    var micHasSignal = false

    // Realtime transcript state (main thread only)
    var liveSegments: [TranscriptSegment] = []
    var liveSegmentRows: [LiveSegmentRow] = []
    private(set) var isLiveTranscribing = false
    private(set) var isFinalizingTranscript = false
    private(set) var pendingSegmentCount = 0
    private(set) var failedSegmentCount = 0
    var liveTranscription: String {
        liveSegments
            .sorted { $0.index < $1.index }
            .map(\.text)
            .joined(separator: " ")
    }

    private let targetSampleRate: Double = 16000
    private let targetChannels: AVAudioChannelCount = 1
    private let silenceThreshold: Float = 0.01
    private let minSilenceDuration: TimeInterval = 0.3
    private let minSegmentDuration: TimeInterval = 5
    private let maxSegmentDuration: TimeInterval = 45
    private let minShortSegmentDuration: TimeInterval = 0.5

    // —— dominant-source attribution thresholds (Feature A) ——
    /// Per-block RMS above which a source counts as "speaking" (slightly above silenceThreshold
    /// to dodge noise floor).
    static let sourceActiveRMS: Float = 0.012
    /// Dominance: the strong source's energy must be ≥ weak source's energy × this ratio.
    static let sourceDominanceRatio: Double = 2.0
    /// Both active: weak source's active-block ratio ≥ this → .mixed.
    static let sourceMixedActiveRatio: Double = 0.25
    /// Whole segment near-silent: active-block ratio (either source) < this → .unknown.
    static let sourceMinActiveBlockRatio: Double = 0.10

    /// Recorder-owned identity for starting, recording, and stopping. It remains present until the
    /// caller has persisted `.finalizing` (or deleted a failed start), so quit cannot bypass a gap.
    var activeMeetingID: UUID? { lifecycle.meetingID }
    @ObservationIgnored private var startSettlement: OneShotResult<MeetingRecordingStartSettlement>?
    @ObservationIgnored private var stopCompletion: OneShotResult<MeetingRecordingStopResult>?
    @ObservationIgnored private var completedStopResult: MeetingRecordingStopResult?
    #if DEBUG
    @ObservationIgnored private var autoCompleteLifecycleAfterTestStop = false
    @ObservationIgnored private var stopCompletionGateForTesting: OneShotResult<Void>?
    @ObservationIgnored private var reusedStopWaiterObservedForTesting: OneShotResult<Void>?
    #endif

    /// First-summary task for the just-finished recording. Hosted here (NOT in MeetingWindow's
    /// @State) so closing the recording window does NOT cancel summary generation — it keeps
    /// running and persists ("后台继续"). The explicit "跳过摘要" button calls
    /// `skipFirstSummary()`. Main thread only.
    @ObservationIgnored var firstSummaryTask: Task<Void, Never>?

    /// True while the first-summary task is in flight. Drives the recording window's "正在生成
    /// 会议摘要…" + "跳过摘要" affordance. Main thread only.
    var isGeneratingFirstSummary = false

    /// Last first-summary generation error (nil = success / cancelled). The recording window reads
    /// this when reacting to `.meetingDidUpdate` instead of having the detached task mutate the
    /// window's captured @State (MAJOR-1). Main thread only.
    var firstSummaryError: String?

    /// Explicitly abandon the in-flight first summary (used by the "跳过摘要" button). Cancels the
    /// task; the recording is still saved as `.completed` (no summary) by the task's cancellation
    /// handling. Main thread only.
    @MainActor
    func skipFirstSummary() {
        firstSummaryTask?.cancel()
    }

    // —— Recorder-owned crash-safe autosave (Feature B / R1-revision BLOCKER-1) ——
    // Persistence is driven from the recorder (segment-finalization + the duration timer), NOT a
    // SwiftUI onChange, so incremental flush keeps firing even after the meeting window closes
    // ("后台继续"). Main thread only.
    /// Debounce work item for segment-driven incremental flushes (250ms). Cancelled on each new
    /// finalized segment and on stop so the final-state save is never overwritten by a stale snapshot.
    private var autosaveWorkItem: DispatchWorkItem?
    /// Heartbeat counter on the 0.1s duration timer; drives a ~10s coarse flush so duration keeps
    /// persisting even when no new segments arrive.
    private var autosaveHeartbeatTicks: Int = 0
    /// Off-main serial queue for the debounce timer so it survives view teardown.
    private let autosaveQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.meetingAutosave", qos: .utility)
    /// Reports each autosave attempt's outcome (true = written, false = write/load failed) on the
    /// main thread. The meeting window subscribes to drive the "已自动保存 / 失败" indicator.
    var onAutoSaveResult: ((Bool) -> Void)?

    /// Fires whenever `isRecording` flips, so the menu bar can reflect "会议录音进行中" + offer Stop
    /// even when no window is open (BLOCKER-2 / MAJOR-1). Main thread only.
    var onRecordingStateChanged: (() -> Void)?

    // Time-aligned dual-stream mixer. Created in startRecording, drained + cleared on stop.
    // All access happens inside fileWriteQueue, so the mixer needs no internal lock.
    private var mixer: DualStreamMixer?

    // System-signal tracking (fileWriteQueue / stateLock guarded where noted).
    private var systemBufferEverArrived = false       // protected by fileWriteQueue
    private var micBufferEverArrived = false          // protected by fileWriteQueue
    private var systemSignalCheckDone = false         // main thread (duration timer)
    private var micSignalCheckDone = false            // main thread (duration timer)
    /// Active (non-paused) recording seconds, advanced by the duration timer. Used as the
    /// time base for the 5s signal-arrival grace so paused time is NOT counted (B2).
    private var activeElapsed: TimeInterval = 0       // main thread (duration timer)
    private let signalGracePeriod: TimeInterval = 5

    // Debounced signal-presence tracking (fileWriteQueue: timestamps; main: published Bools).
    private let signalRMSThreshold: Float = 0.01
    private let signalHoldWindow: TimeInterval = 1.0  // keep "has signal" this long after last hit
    private var lastSystemSignalTime: TimeInterval = 0  // fileWriteQueue (systemUptime)
    private var lastMicSignalTime: TimeInterval = 0     // fileWriteQueue (systemUptime)

    // RMS publish throttle (~30ms) to avoid @Observable storms on the main thread.
    private var lastRMSPublish: TimeInterval = 0      // fileWriteQueue
    private let rmsPublishInterval: TimeInterval = 0.03

    // Thread-safe internal state (accessed from audio callback + main thread)
    private struct InternalState {
        var isActive = false
        var isPausedAtomic = false
        var acceptingAudioCallbacks = false
        var silenceMarkers: [(time: TimeInterval, duration: TimeInterval)] = []
        var currentSilenceStart: TimeInterval?
        var framesWritten: Int64 = 0
        var currentSegmentSamples: [Float] = []
        var currentSegmentStartOffset: Int64 = 0
        var nextSegmentIndex = 0
        /// Effective capture mode for the current session. Lives under stateLock because it is
        /// READ on audio-callback threads (the `feed` mode gate) and can be MUTATED mid-session
        /// on the main thread by `degradeToMicOnly` while callbacks are live.
        var effectiveMode: RecordingMode = .auto

        // —— per-segment source energy accumulation (dominant-source attribution, stateLock) ——
        var segSysEnergy: Double = 0      // Σ(systemRMS²) over current segment
        var segMicEnergy: Double = 0      // Σ(micRMS²)
        var segSysActiveBlocks: Int = 0   // blocks where systemRMS ≥ sourceActiveRMS
        var segMicActiveBlocks: Int = 0   // blocks where micRMS ≥ sourceActiveRMS
        var segBlockCount: Int = 0        // blocks accumulated for this segment (normalizer / silence test)

        #if DEBUG
        /// Test-only probe (R4 source-accuracy integration): every emitted segment's decided source,
        /// recorded inside the same stateLock critical section as the decision — lets a headless
        /// integration test assert "real RMS → real accumulation → real decision" WITHOUT depending
        /// on ASR returning text for sine tones (which it never does). Zero production cost.
        var decidedSourcesProbe: [TranscriptSource] = []
        #endif
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: InternalState())

    // Resampling converter: 48kHz stereo/mono → 16kHz mono float32
    private var systemAudioConverter: AVAudioConverter?
    private var micAudioConverter: AVAudioConverter?

    @ObservationIgnored private lazy var microphoneHAL: MeetingMicrophoneHALController = MeetingMicrophoneHALController(
        automaticRestartResultHandler: { [weak self] generation, result in
            Task { @MainActor [weak self] in
                self?.handleAutomaticMicrophoneRestartResult(result, generation: generation)
            }
        }
    )
    private var microphoneHALGeneration: UInt64 = 0
    private var usesStandaloneMicrophone = false

    /// Recording mode for the current session. Decides which streams are fed into the mixer and
    /// which signal-missing banners are evaluated. Captured at start and possibly mutated
    /// mid-session by `degradeToMicOnly`. Backed by `InternalState.effectiveMode` under
    /// `stateLock` because it is read from audio-callback threads.
    private var currentMode: RecordingMode {
        stateLock.withLock { $0.effectiveMode }
    }

    private var realtimeCoordinator: RealtimeSegmentCoordinator?

    // Output format for mixing (16kHz mono float32)
    private var outputFormat: AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: false
        )!
    }

    private init() {}

    // MARK: - Recording Control

    /// Start recording meeting audio. The standalone microphone HAL result is awaited as a value;
    /// AVAudioEngine is never created, queried, started, or retained on the caller's executor.
    @MainActor
    func startRecording(
        meetingID: UUID,
        to directory: URL,
        audioCapture: SystemAudioCapture,
        mode: RecordingMode = .auto,
        microphoneTimeout: TimeInterval = 5
    ) async -> MeetingRecordingStartResult {
        guard lifecycle == .idle else { return .alreadyRecording }

        lifecycle = .starting(meetingID)
        startSettlement = OneShotResult<MeetingRecordingStartSettlement>()
        stopCompletion = nil
        completedStopResult = nil
        onRecordingStateChanged?()

        resetSessionState(mode: mode)

        self.audioCapture = audioCapture
        audioCapture.delegate = self

        let fileURL: URL
        do {
            fileURL = try createAudioFile(in: directory, outputFormat: outputFormat)
        } catch {
            return failRecordingStart(
                meetingID: meetingID,
                directory: directory,
                result: .fileFailure(error.localizedDescription)
            )
        }
        recordingFileURL = fileURL
        microphoneHALGeneration &+= 1

        // micOnly bypasses SCStream entirely: drive the mic from the standalone AVAudioEngine
        // tap directly (no screen-recording permission). On macOS 14 (auto / systemPlusMic),
        // SCStream cannot capture mic, so we also need the separate engine. macOS 15 SCStream
        // delivers mic natively, so the separate engine is only for the explicit micOnly path.
        if mode == .micOnly || (mode.needsMicrophone && audioCapture.needsSeparateMicCapture) {
            let generation = microphoneHALGeneration
            let micResult = await microphoneHAL.start(
                generation: generation,
                timeout: microphoneTimeout,
                beforeRestart: makeStandaloneMicrophoneRestartPreparation(),
                tapHandler: makeStandaloneMicrophoneTapHandler()
            )
            switch micResult {
            case .started:
                usesStandaloneMicrophone = true
            case .failed(let failure):
                return failRecordingStart(
                    meetingID: meetingID,
                    directory: directory,
                    result: .microphoneFailed(failure)
                )
            case .timedOut:
                return failRecordingStart(
                    meetingID: meetingID,
                    directory: directory,
                    result: .microphoneTimedOut
                )
            case .busy:
                return failRecordingStart(
                    meetingID: meetingID,
                    directory: directory,
                    result: .microphoneBusy
                )
            case .workerPoisoned:
                return failRecordingStart(
                    meetingID: meetingID,
                    directory: directory,
                    result: .microphoneWorkerPoisoned
                )
            }
        }

        beginActiveSession()
        startDurationTimer()
        logger.info("Meeting recording started → \(fileURL.lastPathComponent) [mode=\(mode.rawValue)]")
        return .started(fileURL)
    }

    @MainActor
    func completeRecordingStart(meetingID: UUID) {
        guard lifecycle == .starting(meetingID) else { return }
        lifecycle = .recording(meetingID)
        let settlement = startSettlement
        startSettlement = nil
        settlement?.resolve(.ready)
        onRecordingStateChanged?()
    }

    @MainActor
    func waitForRecordingStartSettlement() async -> MeetingRecordingStartSettlement {
        switch lifecycle {
        case .recording:
            return .ready
        case .starting:
            guard let startSettlement else { return .failed }
            return await startSettlement.value()
        case .idle, .stopping:
            return .failed
        }
    }

    @MainActor
    func completeMeetingPersistence(meetingID: UUID) {
        guard lifecycle.meetingID == meetingID else { return }
        lifecycle = .idle
        let settlement = startSettlement
        startSettlement = nil
        stopCompletion = nil
        completedStopResult = nil
        #if DEBUG
        stopCompletionGateForTesting = nil
        reusedStopWaiterObservedForTesting = nil
        #endif
        settlement?.resolve(.failed)
        onRecordingStateChanged?()
    }

    private func makeStandaloneMicrophoneTapHandler() -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { [weak self] buffer, _ in
            self?.feed(
                buffer,
                source: .mic,
                pts: .nan,
                converterKeyPath: \.micAudioConverter,
                label: "separateMic"
            )
        }
    }

    private func makeStandaloneMicrophoneRestartPreparation() -> () -> Void {
        { [weak self] in
            guard let self else { return }
            self.fileWriteQueue.sync {
                self.micAudioConverter = nil
            }
        }
    }

    @MainActor
    private func handleAutomaticMicrophoneRestartResult(
        _ result: MeetingMicrophoneHALRestartResult,
        generation: UInt64
    ) {
        guard microphoneHALGeneration == generation,
              usesStandaloneMicrophone,
              lifecycle.preventsTermination else { return }
        switch result {
        case .failed, .timedOutMicrophoneUnavailable:
            micHasSignal = false
            micSignalMissing = true
            onRecordingStateChanged?()
        case .restarted, .timedOutPreservingActiveSession, .busy, .workerPoisoned:
            break
        }
    }

    private func abandonRecordingStart() {
        stateLock.withLock {
            $0.isActive = false
            $0.isPausedAtomic = false
            $0.acceptingAudioCallbacks = false
        }
        fileWriteQueue.sync {
            mixer = nil
            micAudioConverter = nil
            systemAudioConverter = nil
        }
        audioFile = nil
        recordingFileURL = nil
        realtimeCoordinator = nil
        audioCapture?.delegate = nil
        audioCapture = nil
        usesStandaloneMicrophone = false
    }

    @MainActor
    private func failRecordingStart(
        meetingID: UUID,
        directory: URL,
        result: MeetingRecordingStartResult
    ) -> MeetingRecordingStartResult {
        abandonRecordingStart()
        try? FileManager.default.removeItem(at: directory)
        completeMeetingPersistence(meetingID: meetingID)
        return result
    }

    /// Reset all per-session published + internal state to the clean start values. Shared by
    /// the production `startRecording` and the test-only `startRecordingForTesting` seam so the
    /// pipeline under test goes through the exact same initialization as production.
    private func resetSessionState(mode: RecordingMode) {
        currentDuration = 0
        isPaused = false
        degradedToMicOnly = false
        currentRMS = 0
        systemRMS = 0
        micRMS = 0
        systemSignalMissing = false
        micSignalMissing = false
        systemHasSignal = false
        micHasSignal = false
        liveSegments = []
        liveSegmentRows = []
        pendingSegmentCount = 0
        failedSegmentCount = 0
        isLiveTranscribing = true
        isFinalizingTranscript = false
        stateLock.withLock {
            $0 = InternalState()
            $0.effectiveMode = mode
        }

        systemAudioConverter = nil
        micAudioConverter = nil
        mixer = DualStreamMixer()
        systemBufferEverArrived = false
        micBufferEverArrived = false
        systemSignalCheckDone = false
        micSignalCheckDone = false
        activeElapsed = 0
        lastSystemSignalTime = 0
        lastMicSignalTime = 0
        lastRMSPublish = 0
        autosaveHeartbeatTicks = 0
        autosaveWorkItem?.cancel()
        autosaveWorkItem = nil
        realtimeCoordinator = RealtimeSegmentCoordinator { [weak self] snapshot in
            Task { @MainActor in
                self?.applyRealtimeSnapshot(snapshot)
            }
        }
    }

    /// Flip the recorder into the active state (after the audio file exists). Shared by
    /// production + the test seam.
    private func beginActiveSession() {
        stateLock.withLock {
            $0.isActive = true
            $0.acceptingAudioCallbacks = true
        }
        onRecordingStateChanged?()
    }

    private func startDurationTimer() {
        DispatchQueue.main.async {
            self.durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                // Advance the displayed duration AND the signal-grace base only while active;
                // paused time must not count toward the 5s "no signal arrived" grace (B2).
                if !self.isPaused {
                    self.currentDuration += 0.1
                    self.activeElapsed += 0.1
                }
                // Signal evaluation runs regardless of pause state (it only fires once the
                // grace of active time has elapsed) — decoupled from the pause guard (B2).
                self.evaluateSignalArrival()
                self.refreshDebouncedSignals()
                // Recorder-owned ~10s heartbeat flush (BLOCKER-1): keeps duration persisting even
                // with no new segments, independent of any open window. Runs on the main thread
                // (this timer is scheduled on the main RunLoop), so the @MainActor call is safe.
                self.autosaveHeartbeatTicks += 1
                if self.autosaveHeartbeatTicks >= 100 {  // 100 × 0.1s ≈ 10s
                    self.autosaveHeartbeatTicks = 0
                    MainActor.assumeIsolated { self.scheduleAutoSave() }
                }
            }
        }
    }

    #if DEBUG
    /// Test-only seam: set up the EXACT production recording pipeline (file + state + mixer +
    /// converters + duration timer) WITHOUT a `SystemAudioCapture` / `SCStream` and without the
    /// standalone AVAudioEngine mic tap. Lets an integration test drive the real
    /// `didOutputSystemAudio`/`didOutputMicrophoneAudio` → resample → mixer → file-write → drain
    /// path headlessly (no screen-recording / microphone permission). Production code paths are
    /// untouched: this reuses `resetSessionState` / `beginActiveSession` / `startDurationTimer`
    /// — the same helpers `startRecording` uses — and only OMITS the SCStream + separate-engine
    /// setup that requires hardware/permissions.
    @MainActor
    func startRecordingForTesting(
        to directory: URL,
        mode: RecordingMode = .systemPlusMic,
        meetingID: UUID = UUID(),
        completeStartImmediately: Bool = true,
        autoCompleteLifecycleAfterStop: Bool = true
    ) throws -> URL {
        guard lifecycle == .idle else { throw MeetingRecorderError.alreadyRecording }

        lifecycle = .starting(meetingID)
        startSettlement = OneShotResult<MeetingRecordingStartSettlement>()
        stopCompletion = nil
        completedStopResult = nil
        self.autoCompleteLifecycleAfterTestStop = autoCompleteLifecycleAfterStop
        onRecordingStateChanged?()

        resetSessionState(mode: mode)

        // No SystemAudioCapture / SCStream / separate mic engine: the test drives the delegate
        // entry points directly. audioCapture stays nil (it is only used to wire delegate/stop).
        let fileURL: URL
        do {
            fileURL = try createAudioFile(in: directory, outputFormat: outputFormat)
        } catch {
            abandonRecordingStart()
            completeMeetingPersistence(meetingID: meetingID)
            throw error
        }
        recordingFileURL = fileURL

        beginActiveSession()
        startDurationTimer()
        if completeStartImmediately {
            completeRecordingStart(meetingID: meetingID)
        }

        logger.info("Meeting recording started [TEST seam] → \(fileURL.lastPathComponent) [mode=\(mode.rawValue)]")
        return fileURL
    }

    /// Test-only: snapshot of every segment source decided so far this session (in emission order),
    /// read under stateLock. Used by the source-accuracy integration test to verify the real
    /// RMS-accumulation → `decideSegmentSource` chain without ASR.
    var lastDecidedSources: [TranscriptSource] {
        stateLock.withLock { $0.decidedSourcesProbe }
    }

    /// Exercise the production degrade state transition without opening a real microphone.
    @MainActor
    func transitionToMicOnlyForTesting() {
        _ = transitionEffectiveModeToMicOnly()
        degradedToMicOnly = true
    }
    #endif

    @MainActor
    func stopRecording(microphoneTimeout: TimeInterval = 5) async -> MeetingRecordingStopResult {
        if case .stopping = lifecycle {
            if let completedStopResult { return completedStopResult }
            guard let stopCompletion else { return .notRecording }
            #if DEBUG
            reusedStopWaiterObservedForTesting?.resolve(())
            #endif
            return await stopCompletion.value()
        }
        guard let meetingID = lifecycle.meetingID,
              lifecycle == .starting(meetingID) || lifecycle == .recording(meetingID),
              let url = recordingFileURL else { return .notRecording }
        let completion = OneShotResult<MeetingRecordingStopResult>()
        stopCompletion = completion
        lifecycle = .stopping(meetingID)
        let pendingStartSettlement = startSettlement
        startSettlement = nil
        pendingStartSettlement?.resolve(.failed)
        let duration = currentDuration
        let shouldStopStandaloneMicrophone = usesStandaloneMicrophone
        let microphoneGeneration = microphoneHALGeneration
        isPaused = false
        isFinalizingTranscript = true
        usesStandaloneMicrophone = false

        // Cancel any pending debounced autosave so a stale .recording snapshot can never overwrite
        // the converged terminal state the caller writes after stop (BLOCKER-1 / MAJOR convergence).
        autosaveWorkItem?.cancel()
        autosaveWorkItem = nil

        durationTimer?.invalidate()
        durationTimer = nil

        let finalChunk = fileWriteQueue.sync { () -> PendingChunk? in
            // Drain any remaining aligned mixer data before closing the file.
            if let mixer = self.mixer {
                for block in mixer.flush(drain: true) {
                    self.appendMixedBlock(block)
                }
            }
            self.mixer = nil
            stateLock.withLock {
                $0.isActive = false
                $0.isPausedAtomic = false
                $0.acceptingAudioCallbacks = false
            }
            return flushCurrentSegmentLocked(reason: .stopFlush, allowShortSegment: true)
        }
        if let finalChunk {
            enqueueRealtimeChunk(finalChunk)
        }

        audioCapture?.delegate = nil
        audioCapture = nil

        stateLock.withLock { state in
            if let start = state.currentSilenceStart {
                let totalTime = Double(state.framesWritten) / self.targetSampleRate
                state.silenceMarkers.append((time: start, duration: totalTime - start))
                state.currentSilenceStart = nil
            }
        }

        fileWriteQueue.sync {}
        audioFile = nil
        recordingFileURL = nil
        systemAudioConverter = nil
        micAudioConverter = nil

        if let realtimeCoordinator {
            Task {
                await realtimeCoordinator.markInputClosed()
            }
        }

        onRecordingStateChanged?()

        let microphoneResult: MeetingMicrophoneHALStopResult = if shouldStopStandaloneMicrophone {
            await microphoneHAL.stop(generation: microphoneGeneration, timeout: microphoneTimeout)
        } else {
            .stopped
        }
        let cleanupPending = microphoneResult != .stopped
        let payload = MeetingRecordingStopPayload(
            url: url,
            duration: duration,
            microphoneCleanupPending: cleanupPending
        )
        logger.info("Meeting recording stopped. Duration: \(duration, format: .fixed(precision: 1))s")
        let result: MeetingRecordingStopResult = cleanupPending ? .timedOut(payload) : .stopped(payload)
        #if DEBUG
        if let stopCompletionGateForTesting {
            await stopCompletionGateForTesting.value()
            self.stopCompletionGateForTesting = nil
        }
        #endif
        completedStopResult = result
        completion.resolve(result)
        #if DEBUG
        if autoCompleteLifecycleAfterTestStop {
            autoCompleteLifecycleAfterTestStop = false
            completeMeetingPersistence(meetingID: meetingID)
        }
        #endif
        return result
    }

    #if DEBUG
    @MainActor
    func holdStopCompletionForTesting(
        until gate: OneShotResult<Void>,
        reusedWaiterObserved: OneShotResult<Void>
    ) {
        stopCompletionGateForTesting = gate
        reusedStopWaiterObservedForTesting = reusedWaiterObserved
    }
    #endif

    func finalizeTranscription() async -> RealtimeFinalizationResult {
        guard let realtimeCoordinator else {
            return RealtimeFinalizationResult(segments: liveSegments, failedSegmentCount: 0)
        }

        await realtimeCoordinator.markInputClosed()
        let result = await realtimeCoordinator.finalize()
        await MainActor.run {
            self.liveSegments = result.segments
            self.pendingSegmentCount = 0
            self.failedSegmentCount = result.failedSegmentCount
            self.isLiveTranscribing = false
            self.isFinalizingTranscript = false
        }
        self.realtimeCoordinator = nil
        return result
    }

    func pauseRecording() {
        guard isRecording, !isPaused else { return }
        isPaused = true
        stateLock.withLock { $0.isPausedAtomic = true }
        let pendingChunk = fileWriteQueue.sync { () -> PendingChunk? in
            // Drain whatever the mixer currently holds, then reset so resume starts from a
            // clean time base (no inter-stream crack across the pause boundary).
            if let mixer = self.mixer {
                for block in mixer.flush(drain: true) {
                    self.appendMixedBlock(block)
                }
                mixer.reset()
            }
            return flushCurrentSegmentLocked(reason: .pauseBoundary, allowShortSegment: true)
        }
        if let pendingChunk {
            enqueueRealtimeChunk(pendingChunk)
        }
    }

    func resumeRecording() {
        guard isRecording, isPaused else { return }
        isPaused = false
        stateLock.withLock { $0.isPausedAtomic = false }
    }

    /// SCStream died mid-recording but the microphone is still available → keep recording on
    /// the mic alone instead of stopping and losing the rest of the meeting (B3). Spins up the
    /// standalone AVAudioEngine mic tap (same path as the macOS-14 fallback) so audio keeps
    /// flowing into the mixer's mic stream as `.nan` tail-append.
    /// - Returns: `true` if the recording continues mic-only; `false` if degrade is impossible
    ///   (no mic) and the caller should perform a fatal stop instead.
    @MainActor
    @discardableResult
    func degradeToMicOnly(microphoneTimeout: TimeInterval = 5) async -> Bool {
        guard isRecording else { return false }
        // Switch the EFFECTIVE capture mode to .micOnly so the `feed` mode gate accepts mic
        // buffers (a `.systemOnly` session has needsMicrophone == false and would otherwise
        // drop every mic buffer → silent data loss). Also flips evaluateSignalArrival to stop
        // evaluating the now-dead system stream. Done under stateLock since `feed` reads it on
        // audio-callback threads (MAJOR-1 / MAJOR-2).
        let priorMode = transitionEffectiveModeToMicOnly()

        // Already running a separate mic engine (macOS 14 path) → it survives the SCStream
        // death, so we are effectively already mic-only.
        // The existing HAL controller retains its configuration observer.
        if usesStandaloneMicrophone {
            degradedToMicOnly = true
            return true
        }
        let generation = microphoneHALGeneration
        let result = await microphoneHAL.start(
            generation: generation,
            timeout: microphoneTimeout,
            beforeRestart: makeStandaloneMicrophoneRestartPreparation(),
            tapHandler: makeStandaloneMicrophoneTapHandler()
        )
        guard isRecording, microphoneHALGeneration == generation else {
            if result == .started {
                _ = await microphoneHAL.stop(generation: generation, timeout: microphoneTimeout)
            }
            return false
        }
        guard result == .started else {
            // Mic could not start → revert effective mode so we do not falsely accept buffers,
            // and let the caller perform a fatal stop + finalize (content preserved).
            stateLock.withLock { $0.effectiveMode = priorMode }
            return false
        }
        usesStandaloneMicrophone = true
        degradedToMicOnly = true
        logger.info("Degraded to microphone-only recording after SCStream failure")
        return true
    }

    private func transitionEffectiveModeToMicOnly() -> RecordingMode {
        stateLock.withLock { state -> RecordingMode in
            let prior = state.effectiveMode
            state.effectiveMode = .micOnly
            // A segment straddling the SCStream failure must be attributed only from samples
            // captured after the switch.
            state.segSysEnergy = 0
            state.segMicEnergy = 0
            state.segSysActiveBlocks = 0
            state.segMicActiveBlocks = 0
            state.segBlockCount = 0
            return prior
        }
    }

    func startLiveTranscription() {
        isLiveTranscribing = true
    }

    func stopLiveTranscription() {
        isLiveTranscribing = false
    }

    // MARK: - SystemAudioCaptureDelegate

    func systemAudioCapture(_ capture: SystemAudioCapture, didOutputSystemAudio buffer: AVAudioPCMBuffer, pts: TimeInterval) {
        feed(buffer, source: .system, pts: pts, converterKeyPath: \.systemAudioConverter, label: "system")
    }

    func systemAudioCapture(_ capture: SystemAudioCapture, didOutputMicrophoneAudio buffer: AVAudioPCMBuffer, pts: TimeInterval) {
        feed(buffer, source: .mic, pts: pts, converterKeyPath: \.micAudioConverter, label: "mic")
    }

    /// Resample → feed mixer → write aligned blocks. All mixer access is serialized on
    /// fileWriteQueue, so the mixer itself needs no internal lock.
    private func feed(
        _ buffer: AVAudioPCMBuffer,
        source: DualStreamMixer.Source,
        pts: TimeInterval,
        converterKeyPath: ReferenceWritableKeyPath<MeetingRecorder, AVAudioConverter?>,
        label: String
    ) {
        // Mode-gated source filtering (defence in depth — even if a stream mis-delivers):
        // systemOnly drops mic buffers; micOnly drops system buffers. Snapshot the synchronized
        // effective mode once (it can be mutated mid-session by degradeToMicOnly).
        let mode = currentMode
        switch source {
        case .system where !mode.needsSystemAudio: return
        case .mic where !mode.needsMicrophone: return
        default: break
        }

        fileWriteQueue.sync {
            // Resample INSIDE fileWriteQueue so the per-stream AVAudioConverter property is
            // accessed (lazy create + use) only on this serial queue. The config-change handler
            // (`rebuildSeparateMicTap`) nils `micAudioConverter` on the SAME queue, so device
            // hot-switch can no longer race converter create vs. teardown (ISSUE-6: previously
            // convert ran on the audio thread while the notification thread nil-ed the converter
            // → potential ARC over-release / dropped buffer).
            guard let converted = self.convertToOutputFormat(buffer, converterKeyPath: converterKeyPath, label: label),
                  let channelData = converted.floatChannelData else { return }
            let n = Int(converted.frameLength)
            guard n > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: channelData[0], count: n))

            // Signal-arrival evidence is independent of the pause/accept gate: a buffer
            // reaching us proves the stream is alive even if we choose not to write it while
            // paused. Set BEFORE the pause gate so "start → pause within 5s → resume" never
            // falsely reports the system-audio-missing banner (B2).
            if source == .system { self.systemBufferEverArrived = true }
            if source == .mic { self.micBufferEverArrived = true }

            let shouldAccept = self.stateLock.withLock { $0.acceptingAudioCallbacks && $0.isActive && !$0.isPausedAtomic }
            guard shouldAccept, let mixer = self.mixer else { return }
            mixer.append(source, samples: samples, startTime: pts)
            for block in mixer.flush(drain: false) {
                self.appendMixedBlock(block)
            }
        }
    }

    // MARK: - Audio Processing

    /// Crash-safety switch (R4 design_hardening §1.2.2): meeting audio defaults to WAV/PCM16 instead
    /// of AAC/CAF. WAV is raw PCM behind a `RIFF`/`data` header written at open time, so a hard kill
    /// (SIGKILL / power loss) leaves the captured samples fully on disk — only the trailing chunk-size
    /// fields stay stale, which launch recovery rewrites (`MeetingStorage.salvageWAVHeaderIfNeeded`).
    /// An AAC `.caf` container, by contrast, only finalizes its packet table on close → a hard kill
    /// can make the whole file undecodable. Cost: ~115 MB/hour (16 kHz mono PCM16) vs ~21 MB AAC,
    /// accepted for data safety. AAC remains the `catch` fallback (and old `.caf` meetings still play
    /// — playback/export drive off the stored `audioFileName` extension, never a hardcoded `.wav`).
    static let useWAVForCrashSafety = true

    private func createAudioFile(in directory: URL, outputFormat: AVAudioFormat) throws -> URL {
        if MeetingRecorder.useWAVForCrashSafety {
            do {
                return try createWAVAudioFile(in: directory)
            } catch {
                // WAV failed (unexpected) → fall back to AAC so recording still starts.
                logger.error("WAV audio file creation failed, falling back to AAC: \(error.localizedDescription)")
                return try createAACAudioFile(in: directory)
            }
        }
        do {
            return try createAACAudioFile(in: directory)
        } catch {
            return try createWAVAudioFile(in: directory)
        }
    }

    /// Primary crash-safe path: 16 kHz mono PCM16 WAV. Header (RIFF/fmt/data) is written by
    /// `AVAudioFile(forWriting:)` at open; PCM frames are appended progressively.
    private func createWAVAudioFile(in directory: URL) throws -> URL {
        let wavURL = directory.appendingPathComponent("recording.wav")
        let wavSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        audioFile = try AVAudioFile(
            forWriting: wavURL,
            settings: wavSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        useWAVFallback = true
        return wavURL
    }

    /// Legacy / fallback path: AAC in a `.caf` container (smaller, but crash-unsafe — see
    /// `useWAVForCrashSafety`). Kept so backward compat + a WAV-open failure both still record.
    private func createAACAudioFile(in directory: URL) throws -> URL {
        let cafURL = directory.appendingPathComponent("recording.caf")
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        audioFile = try AVAudioFile(
            forWriting: cafURL,
            settings: aacSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        useWAVFallback = false
        return cafURL
    }

    private func convertToOutputFormat(
        _ buffer: AVAudioPCMBuffer,
        converterKeyPath: ReferenceWritableKeyPath<MeetingRecorder, AVAudioConverter?>,
        label: String
    ) -> AVAudioPCMBuffer? {
        if buffer.format.sampleRate == targetSampleRate && buffer.format.channelCount == targetChannels {
            return buffer
        }

        if self[keyPath: converterKeyPath] == nil {
            guard let converter = AVAudioConverter(from: buffer.format, to: outputFormat) else {
                logger.error("Cannot create \(label) audio converter: \(buffer.format) → \(self.outputFormat)")
                return nil
            }
            self[keyPath: converterKeyPath] = converter
        }

        guard let converter = self[keyPath: converterKeyPath] else { return nil }

        let ratio = buffer.format.sampleRate / targetSampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) / ratio))
        guard let convertedBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: capacity
        ) else { return nil }

        var error: NSError?
        var hasData = true
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if hasData {
                hasData = false
                outStatus.pointee = .haveData
                return buffer
            } else {
                outStatus.pointee = .noDataNow
                return nil
            }
        }

        converter.convert(to: convertedBuffer, error: &error, withInputFrom: inputBlock)
        guard error == nil, convertedBuffer.frameLength > 0 else { return nil }
        return convertedBuffer
    }

    /// Write a time-aligned mixed block to file + drive segmentation / RMS publishing.
    /// Called on fileWriteQueue to serialize all file writes + mixer access.
    private func appendMixedBlock(_ block: DualStreamMixer.MixedBlock) {
        guard let currentFile = audioFile else { return }
        let samplesToWrite = block.samples
        let frameCount = samplesToWrite.count
        guard frameCount > 0 else { return }

        var sumSquares: Float = 0
        for sample in samplesToWrite {
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(max(frameCount, 1)))

        // Record debounce timestamps whenever a stream is above the signal threshold. Read
        // on the main thread by refreshDebouncedSignals to drive the steady has-signal label.
        let now = ProcessInfo.processInfo.systemUptime
        if block.systemRMS > signalRMSThreshold { lastSystemSignalTime = now }
        if block.micRMS > signalRMSThreshold { lastMicSignalTime = now }

        // Throttle @Observable publishes (~30ms) to avoid main-thread storms.
        if now - lastRMSPublish >= rmsPublishInterval {
            lastRMSPublish = now
            let sysRMS = block.systemRMS
            let mRMS = block.micRMS
            DispatchQueue.main.async {
                self.currentRMS = rms
                self.systemRMS = sysRMS
                self.micRMS = mRMS
            }
        }

        let pendingChunk = stateLock.withLock { state in
            let previousFramesWritten = state.framesWritten
            let previousTime = Double(previousFramesWritten) / self.targetSampleRate

            if state.currentSegmentSamples.isEmpty {
                state.currentSegmentStartOffset = previousFramesWritten
            }
            state.currentSegmentSamples.append(contentsOf: samplesToWrite)
            state.framesWritten += Int64(frameCount)

            // —— A: per-source energy accumulation (dominant-source attribution, same critical
            // section as segmentation, no extra lock, no I/O under lock). ——
            let sysR = Double(block.systemRMS)
            let micR = Double(block.micRMS)
            state.segSysEnergy += sysR * sysR
            state.segMicEnergy += micR * micR
            if block.systemRMS >= MeetingRecorder.sourceActiveRMS { state.segSysActiveBlocks += 1 }
            if block.micRMS >= MeetingRecorder.sourceActiveRMS { state.segMicActiveBlocks += 1 }
            state.segBlockCount += 1

            if rms < self.silenceThreshold {
                if state.currentSilenceStart == nil {
                    state.currentSilenceStart = previousTime
                }
            } else if let start = state.currentSilenceStart {
                let silenceDuration = previousTime - start
                if silenceDuration >= self.minSilenceDuration {
                    state.silenceMarkers.append((time: start, duration: silenceDuration))
                }
                state.currentSilenceStart = nil
            }

            let segmentDuration = Double(state.currentSegmentSamples.count) / self.targetSampleRate
            let totalTime = Double(state.framesWritten) / self.targetSampleRate
            let trailingSilence = state.currentSilenceStart.map { max(0, totalTime - $0) } ?? 0

            if segmentDuration >= self.maxSegmentDuration {
                return self.makePendingChunkLocked(
                    state: &state,
                    reason: .maxDuration,
                    trimTrailingSilence: trailingSilence >= self.minSilenceDuration ? trailingSilence : 0,
                    allowShortSegment: false
                )
            }

            if segmentDuration >= self.minSegmentDuration, trailingSilence >= self.minSilenceDuration {
                return self.makePendingChunkLocked(
                    state: &state,
                    reason: .silenceBoundary,
                    trimTrailingSilence: trailingSilence,
                    allowShortSegment: false
                )
            }

            return nil
        }

        if let pendingChunk {
            enqueueRealtimeChunk(pendingChunk)
        }

        do {
            guard let mixedBuffer = AVAudioPCMBuffer(
                pcmFormat: currentFile.processingFormat,
                frameCapacity: AVAudioFrameCount(samplesToWrite.count)
            ) else {
                logger.error("Failed to create mixed audio buffer")
                return
            }
            mixedBuffer.frameLength = AVAudioFrameCount(samplesToWrite.count)
            if let destData = mixedBuffer.floatChannelData {
                samplesToWrite.withUnsafeBufferPointer { src in
                    destData[0].initialize(from: src.baseAddress!, count: samplesToWrite.count)
                }
            }
            try currentFile.write(from: mixedBuffer)
        } catch {
            logger.error("Failed to write audio buffer: \(error.localizedDescription)")
        }
    }

    // MARK: - Robustness

    /// Called on the duration timer (main thread). After `signalGracePeriod` of ACTIVE
    /// (non-paused) recording, if no buffer has ever arrived on a stream, flag it missing.
    /// The flag auto-clears the moment that stream starts delivering buffers (hysteresis).
    /// Does NOT stop recording — UI-only diagnostics. Decoupled from the pause gate (B2).
    private func evaluateSignalArrival() {
        let (sysArrived, micArrived) = fileWriteQueue.sync {
            (self.systemBufferEverArrived, self.micBufferEverArrived)
        }
        let mode = currentMode  // synchronized snapshot (may have changed via degradeToMicOnly)

        // System stream — only evaluated when the mode actually uses system audio (micOnly
        // never shows a system-audio-missing banner).
        if mode.needsSystemAudio {
            if !systemSignalCheckDone {
                if activeElapsed >= signalGracePeriod {
                    systemSignalCheckDone = true
                    if !sysArrived { systemSignalMissing = true }
                }
            } else if systemSignalMissing, sysArrived {
                systemSignalMissing = false // late arrival → clear the warning
            }
        }

        // Microphone stream (symmetric) — only when the mode uses the mic (systemOnly never
        // shows a mic-missing banner).
        if mode.needsMicrophone {
            if !micSignalCheckDone {
                if activeElapsed >= signalGracePeriod {
                    micSignalCheckDone = true
                    if !micArrived { micSignalMissing = true }
                }
            } else if micSignalMissing, micArrived {
                micSignalMissing = false
            }
        }
    }

    /// Update the debounced has-signal Bools (single source of truth for the UI text label).
    /// A stream "has signal" if it produced RMS above threshold within the last
    /// `signalHoldWindow` seconds — so brief speech pauses do not flip the label (M2).
    private func refreshDebouncedSignals() {
        let now = ProcessInfo.processInfo.systemUptime
        let (lastSys, lastMic) = fileWriteQueue.sync {
            (self.lastSystemSignalTime, self.lastMicSignalTime)
        }
        let sysActive = lastSys > 0 && (now - lastSys) <= signalHoldWindow
        let micActive = lastMic > 0 && (now - lastMic) <= signalHoldWindow
        if systemHasSignal != sysActive { systemHasSignal = sysActive }
        if micHasSignal != micActive { micHasSignal = micActive }
    }

    private func flushCurrentSegmentLocked(reason: PendingChunk.FlushReason, allowShortSegment: Bool) -> PendingChunk? {
        stateLock.withLock { state in
            let totalTime = Double(state.framesWritten) / self.targetSampleRate
            let trailingSilence = state.currentSilenceStart.map { max(0, totalTime - $0) } ?? 0
            return self.makePendingChunkLocked(
                state: &state,
                reason: reason,
                trimTrailingSilence: reason == .stopFlush ? 0 : trailingSilence,
                allowShortSegment: allowShortSegment
            )
        }
    }

    /// Decide a segment's dominant source from accumulated per-source energy + active-block
    /// counts. Pure function (no side effects) → directly unit-testable. `static` so tests can
    /// drive it without an instance.
    static func decideSegmentSource(
        sysEnergy: Double, micEnergy: Double,
        sysActive: Int, micActive: Int, blockCount: Int
    ) -> TranscriptSource {
        guard blockCount > 0 else { return .unknown }

        // 1) whole segment near-silent → unknown.
        let anyActive = max(sysActive, micActive)
        if Double(anyActive) / Double(blockCount) < sourceMinActiveBlockRatio {
            return .unknown
        }

        // 2) both clearly active → mixed (cross-talk).
        let strongActive = max(sysActive, micActive)
        let weakActive = min(sysActive, micActive)
        if strongActive > 0,
           Double(weakActive) / Double(strongActive) >= sourceMixedActiveRatio {
            return .mixed
        }

        // 3) single-source dominance: energy ratio ≥ dominanceRatio.
        if sysEnergy >= micEnergy * sourceDominanceRatio { return .system }
        if micEnergy >= sysEnergy * sourceDominanceRatio { return .microphone }

        // 4) energies close but not over the mixed active-ratio → take the larger (we already
        //    passed the "has active" gate in step 1).
        return sysEnergy >= micEnergy ? .system : .microphone
    }

    private func makePendingChunkLocked(
        state: inout InternalState,
        reason: PendingChunk.FlushReason,
        trimTrailingSilence: TimeInterval,
        allowShortSegment: Bool
    ) -> PendingChunk? {
        guard !state.currentSegmentSamples.isEmpty else { return nil }

        let trimSampleCount = max(0, min(
            Int(trimTrailingSilence * targetSampleRate),
            state.currentSegmentSamples.count
        ))

        let keptSampleCount = max(0, state.currentSegmentSamples.count - trimSampleCount)
        let keptSamples = Array(state.currentSegmentSamples.prefix(keptSampleCount))

        // Compute the segment source from accumulated energy BEFORE the defer resets it. (defer
        // runs only on return, so reading state.seg* in the function body is safe.) Covers all
        // return paths — accumulators are always reset, so one segment's energy never bleeds into
        // the next, even for dropped short/empty segments.
        let segSource = MeetingRecorder.decideSegmentSource(
            sysEnergy: state.segSysEnergy, micEnergy: state.segMicEnergy,
            sysActive: state.segSysActiveBlocks, micActive: state.segMicActiveBlocks,
            blockCount: state.segBlockCount
        )

        defer {
            state.currentSegmentSamples.removeAll(keepingCapacity: true)
            state.currentSegmentStartOffset = state.framesWritten
            state.currentSilenceStart = nil
            state.segSysEnergy = 0
            state.segMicEnergy = 0
            state.segSysActiveBlocks = 0
            state.segMicActiveBlocks = 0
            state.segBlockCount = 0
        }

        guard !keptSamples.isEmpty else { return nil }

        let segmentDuration = Double(keptSamples.count) / targetSampleRate
        let segmentRMS = rms(of: keptSamples)
        if !allowShortSegment, segmentDuration < minSegmentDuration {
            return nil
        }
        if allowShortSegment, segmentDuration < minShortSegmentDuration, segmentRMS < silenceThreshold * 1.5 {
            return nil
        }

        let startTime = Double(state.currentSegmentStartOffset) / targetSampleRate
        let endOffset = state.currentSegmentStartOffset + Int64(keptSamples.count)
        let endTime = Double(endOffset) / targetSampleRate
        let index = state.nextSegmentIndex
        state.nextSegmentIndex += 1

        #if DEBUG
        state.decidedSourcesProbe.append(segSource)
        #endif

        return PendingChunk(
            index: index,
            startTime: startTime,
            endTime: endTime,
            wavData: samplesToWAV(keptSamples),
            attemptCount: 0,
            finalCompensationAttempted: false,
            reason: reason,
            source: segSource
        )
    }

    private func enqueueRealtimeChunk(_ chunk: PendingChunk) {
        guard let realtimeCoordinator else { return }
        Task {
            await realtimeCoordinator.enqueue(chunk)
        }
    }

    @MainActor
    private func applyRealtimeSnapshot(_ snapshot: RealtimePipelineSnapshot) {
        let segmentsChanged = liveSegments != snapshot.segments
        liveSegmentRows = snapshot.rows
        liveSegments = snapshot.segments
        pendingSegmentCount = snapshot.pendingCount
        failedSegmentCount = snapshot.failedCount
        isLiveTranscribing = snapshot.isPipelineActive
        // BLOCKER-1 / MINOR-2: drive incremental persistence from the recorder's segment-
        // finalization path (not a SwiftUI onChange), and trigger on ANY segment change —
        // including in-place text updates from a successful retry, not just count changes.
        if segmentsChanged {
            scheduleAutoSave()
        }
    }

    // MARK: - Recorder-owned autosave (BLOCKER-1)

    /// 250ms-debounced incremental flush of the live segments + duration to disk. Fires from the
    /// segment-finalization path and the duration heartbeat, so persistence is independent of any
    /// open window. No-op until the recorder owns an active meeting identity.
    /// Main thread only.
    @MainActor
    func scheduleAutoSave() {
        guard let id = activeMeetingID, isRecording else { return }
        autosaveWorkItem?.cancel()
        let segs = liveSegments
        let dur = currentDuration
        let work = DispatchWorkItem { [weak self] in
            // OPEN-6: use the result-returning form so a real disk-write failure (disk full /
            // permission / I/O) drives the indicator to its failure state instead of falsely
            // reporting "已自动保存". `.notFound` (meeting missing) and `.writeFailed` both → false.
            let outcome = MeetingStorage.shared.updateMeetingResult(id: id) { m in
                m.segments = segs
                m.duration = dur
                m.lastFlushedAt = Date()
                // status stays .recording — never flipped by an incremental flush.
            }
            let ok: Bool
            if case .written = outcome { ok = true } else { ok = false }
            DispatchQueue.main.async {
                self?.onAutoSaveResult?(ok)
            }
        }
        autosaveWorkItem = work
        autosaveQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Cancel any pending debounced autosave so a stale `.recording` snapshot can never overwrite a
    /// converged terminal state written by stop / finalize. Main thread only.
    @MainActor
    func cancelAutoSave() {
        autosaveWorkItem?.cancel()
        autosaveWorkItem = nil
    }

    /// Synchronous flush of the current segments + duration. Used by app-terminate / will-sleep so
    /// the latest state is on disk before the process can be suspended/killed. Returns true if a
    /// flush ran (a meeting was active). Caller-thread-agnostic snapshot read is unsafe off-main;
    /// callers must invoke this on the main thread.
    @MainActor
    @discardableResult
    func flushAutoSaveSynchronously() -> Bool {
        guard let id = activeMeetingID else { return false }
        let segs = liveSegments
        let dur = currentDuration
        // OPEN-6: honest write outcome (see scheduleAutoSave).
        let outcome = MeetingStorage.shared.updateMeetingResult(id: id) { m in
            m.segments = segs
            m.duration = dur
            m.lastFlushedAt = Date()
        }
        let ok: Bool
        if case .written = outcome { ok = true } else { ok = false }
        onAutoSaveResult?(ok)
        return true
    }

    private func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Float = 0
        for sample in samples {
            sumSquares += sample * sample
        }
        return sqrt(sumSquares / Float(samples.count))
    }

    // MARK: - Chunking

    func computeChunks(minDuration: TimeInterval = 15, maxDuration: TimeInterval = 30) -> [(startTime: TimeInterval, endTime: TimeInterval)] {
        let markers = stateLock.withLock { $0.silenceMarkers }

        var chunks: [(startTime: TimeInterval, endTime: TimeInterval)] = []
        var currentStart: TimeInterval = 0

        let sorted = markers.sorted { $0.time < $1.time }
        for marker in sorted {
            let elapsed = marker.time - currentStart
            if elapsed >= minDuration {
                let splitPoint = marker.time + marker.duration / 2
                chunks.append((startTime: currentStart, endTime: splitPoint))
                currentStart = splitPoint
            }
        }

        if currentStart < currentDuration {
            chunks.append((startTime: currentStart, endTime: currentDuration))
        }

        var result: [(startTime: TimeInterval, endTime: TimeInterval)] = []
        for chunk in chunks {
            let chunkDuration = chunk.endTime - chunk.startTime
            if chunkDuration <= maxDuration {
                result.append(chunk)
            } else {
                var start = chunk.startTime
                while start < chunk.endTime {
                    let end = min(start + maxDuration, chunk.endTime)
                    result.append((startTime: start, endTime: end))
                    start = end
                }
            }
        }

        return result
    }

    func extractChunkWAV(from fileURL: URL, startTime: TimeInterval, endTime: TimeInterval) throws -> Data {
        let sourceFile = try AVAudioFile(forReading: fileURL)
        let sampleRate = sourceFile.processingFormat.sampleRate

        let startFrame = AVAudioFramePosition(startTime * sampleRate)
        let endFrame = min(AVAudioFramePosition(endTime * sampleRate), sourceFile.length)
        let frameCount = AVAudioFrameCount(endFrame - startFrame)

        guard frameCount > 0 else {
            throw MeetingRecorderError.fileError("Empty chunk: \(startTime)-\(endTime)")
        }

        sourceFile.framePosition = startFrame

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: sourceFile.processingFormat,
            frameCapacity: frameCount
        ) else {
            throw MeetingRecorderError.fileError("Cannot create read buffer")
        }

        try sourceFile.read(into: buffer, frameCount: frameCount)
        return pcmBufferToWAV(buffer)
    }

    // MARK: - WAV Conversion Helpers

    private func pcmBufferToWAV(_ buffer: AVAudioPCMBuffer) -> Data {
        let frameCount = Int(buffer.frameLength)
        let sampleRate = UInt32(buffer.format.sampleRate)
        let channels = Int(buffer.format.channelCount)

        var pcmData = Data(capacity: frameCount * 2)
        if let channelData = buffer.floatChannelData {
            for i in 0..<frameCount {
                var sample: Float = 0
                for channel in 0..<channels {
                    sample += channelData[channel][i]
                }
                sample /= Float(channels)
                sample = max(-1.0, min(1.0, sample))
                let int16 = Int16(sample * Float(Int16.max))
                var littleEndian = int16.littleEndian
                pcmData.append(Data(bytes: &littleEndian, count: 2))
            }
        }

        var wavData = createWAVHeader(dataSize: pcmData.count, sampleRate: sampleRate)
        wavData.append(pcmData)
        return wavData
    }

    private func samplesToWAV(_ samples: [Float]) -> Data {
        let sampleRate = UInt32(targetSampleRate)

        var pcmData = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let int16 = Int16(clamped * Float(Int16.max))
            var littleEndian = int16.littleEndian
            pcmData.append(Data(bytes: &littleEndian, count: 2))
        }

        var wavData = createWAVHeader(dataSize: pcmData.count, sampleRate: sampleRate)
        wavData.append(pcmData)
        return wavData
    }

    private func createWAVHeader(dataSize: Int, sampleRate: UInt32 = 16000) -> Data {
        var header = Data()
        let totalSize = 36 + dataSize
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        header.append(contentsOf: "RIFF".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(totalSize).littleEndian) { Array($0) })
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: channels.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        header.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        header.append(contentsOf: "data".utf8)
        header.append(contentsOf: withUnsafeBytes(of: UInt32(dataSize).littleEndian) { Array($0) })

        return header
    }
}

// MARK: - Realtime Transcription Coordinator

struct RealtimeFinalizationResult: Sendable {
    let segments: [TranscriptSegment]
    let failedSegmentCount: Int
}

private struct PendingChunk: Sendable {
    enum FlushReason: String, Sendable {
        case silenceBoundary
        case maxDuration
        case pauseBoundary
        case stopFlush
    }

    let index: Int
    let startTime: TimeInterval
    let endTime: TimeInterval
    let wavData: Data
    let attemptCount: Int
    let finalCompensationAttempted: Bool
    let reason: FlushReason
    let source: TranscriptSource

    func incrementedAttempt() -> PendingChunk {
        PendingChunk(
            index: index,
            startTime: startTime,
            endTime: endTime,
            wavData: wavData,
            attemptCount: attemptCount + 1,
            finalCompensationAttempted: finalCompensationAttempted,
            reason: reason,
            source: source
        )
    }

    func finalCompensationChunk() -> PendingChunk {
        PendingChunk(
            index: index,
            startTime: startTime,
            endTime: endTime,
            wavData: wavData,
            attemptCount: attemptCount,
            finalCompensationAttempted: true,
            reason: reason,
            source: source
        )
    }
}

private struct RealtimePipelineSnapshot: Sendable {
    let rows: [MeetingRecorder.LiveSegmentRow]
    let segments: [TranscriptSegment]
    let pendingCount: Int
    let failedCount: Int
    let isPipelineActive: Bool
}

private actor RealtimeSegmentCoordinator {
    private let maxConcurrent = 2
    private let maxRetries = 2
    private let updateHandler: @Sendable (RealtimePipelineSnapshot) -> Void

    private var queued: [PendingChunk] = []
    private var inFlight: [Int: PendingChunk] = [:]
    private var completed: [Int: TranscriptSegment] = [:]
    private var failed: [Int: PendingChunk] = [:]
    private var knownChunks: [Int: PendingChunk] = [:]
    private var failureReasons: [Int: String] = [:]
    private var scheduledRetryCount = 0
    private var inputClosed = false
    private var didRunFinalCompensation = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(updateHandler: @escaping @Sendable (RealtimePipelineSnapshot) -> Void) {
        self.updateHandler = updateHandler
    }

    func enqueue(_ chunk: PendingChunk) {
        failed.removeValue(forKey: chunk.index)
        failureReasons.removeValue(forKey: chunk.index)
        knownChunks[chunk.index] = chunk
        queued.append(chunk)
        publishSnapshot()
        pumpIfNeeded()
    }

    func markInputClosed() {
        inputClosed = true
        publishSnapshot()
        resumeWaitersIfDrained()
    }

    func finalize() async -> RealtimeFinalizationResult {
        inputClosed = true

        while true {
            pumpIfNeeded()

            if queued.isEmpty, inFlight.isEmpty, scheduledRetryCount == 0 {
                if !failed.isEmpty, !didRunFinalCompensation {
                    didRunFinalCompensation = true
                    let failedChunks = failed
                        .values
                        .sorted { $0.index < $1.index }
                        .map { $0.finalCompensationChunk() }
                    failed.removeAll()
                    queued.append(contentsOf: failedChunks)
                    publishSnapshot()
                    continue
                }

                let orderedSegments = completed.values.sorted { $0.index < $1.index }
                publishSnapshot()
                return RealtimeFinalizationResult(
                    segments: orderedSegments,
                    failedSegmentCount: failed.count
                )
            }

            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    private func pumpIfNeeded() {
        while inFlight.count < maxConcurrent, !queued.isEmpty {
            let chunk = queued.removeFirst()
            inFlight[chunk.index] = chunk
            publishSnapshot()
            Task {
                await self.process(chunk)
            }
        }
    }

    private func process(_ chunk: PendingChunk) async {
        do {
            let text = try await ASRService.transcribe(audioData: chunk.wavData, context: HotwordStore.injectionContext())
            handleCompletion(chunk, text: text)
        } catch {
            handleFailure(chunk, error: error)
        }
    }

    private func handleCompletion(_ chunk: PendingChunk, text: String) {
        inFlight.removeValue(forKey: chunk.index)

        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.isEmpty {
            completed[chunk.index] = TranscriptSegment(
                index: chunk.index,
                startTime: chunk.startTime,
                endTime: chunk.endTime,
                text: normalized,
                source: chunk.source
            )
            failureReasons.removeValue(forKey: chunk.index)
        } else {
            failed[chunk.index] = chunk
            failureReasons[chunk.index] = "语音内容未识别成功"
        }

        publishSnapshot()
        pumpIfNeeded()
        resumeWaitersIfDrained()
    }

    private func handleFailure(_ chunk: PendingChunk, error: Error) {
        inFlight.removeValue(forKey: chunk.index)

        if shouldRetry(chunk: chunk, error: error) {
            scheduleRetry(for: chunk.incrementedAttempt())
            publishSnapshot()
            resumeWaitersIfDrained()
            return
        }

        failed[chunk.index] = chunk
        failureReasons[chunk.index] = failureReason(from: error)
        publishSnapshot()
        pumpIfNeeded()
        resumeWaitersIfDrained()
    }

    private func scheduleRetry(for chunk: PendingChunk) {
        scheduledRetryCount += 1
        let delaySeconds: UInt64 = chunk.attemptCount == 1 ? 1 : 3

        Task {
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            self.enqueueRetry(chunk)
        }
    }

    private func enqueueRetry(_ chunk: PendingChunk) {
        scheduledRetryCount = max(0, scheduledRetryCount - 1)
        queued.insert(chunk, at: 0)
        publishSnapshot()
        pumpIfNeeded()
        resumeWaitersIfDrained()
    }

    private func shouldRetry(chunk: PendingChunk, error: Error) -> Bool {
        guard !chunk.finalCompensationAttempted else { return false }
        guard chunk.attemptCount < maxRetries else { return false }
        if let asrError = error as? ASRService.ASRError {
            switch asrError {
            case .httpError(let statusCode):
                return statusCode >= 500
            case .invalidResponse, .missingTextField,
                .invalidBaseURL, .unsupportedScheme, .missingHost:
                return false
            case .networkError(let wrappedError):
                if let urlError = wrappedError as? URLError {
                    switch urlError.code {
                    case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost:
                        return true
                    default:
                        return false
                    }
                }
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost:
                return true
            default:
                return false
            }
        }
        return true
    }

    private func publishSnapshot() {
        let orderedRows = knownChunks.values
            .sorted { $0.index < $1.index }
            .map { chunk in
                let status: MeetingRecorder.LiveSegmentRow.Status
                let text: String?
                let failureReason: String?

                if let segment = completed[chunk.index] {
                    status = .completed
                    text = segment.text
                    failureReason = nil
                } else if inFlight[chunk.index] != nil {
                    status = .processing
                    text = nil
                    failureReason = nil
                } else if failed[chunk.index] != nil {
                    status = .failed
                    text = nil
                    failureReason = failureReasons[chunk.index]
                } else {
                    status = .pending
                    text = nil
                    failureReason = nil
                }

                return MeetingRecorder.LiveSegmentRow(
                    index: chunk.index,
                    startTime: chunk.startTime,
                    endTime: chunk.endTime,
                    status: status,
                    text: text,
                    failureReason: failureReason
                )
            }

        updateHandler(
            RealtimePipelineSnapshot(
                rows: orderedRows,
                segments: completed.values.sorted { $0.index < $1.index },
                pendingCount: queued.count + inFlight.count + scheduledRetryCount,
                failedCount: failed.count,
                isPipelineActive: !inputClosed || !queued.isEmpty || !inFlight.isEmpty || scheduledRetryCount > 0
            )
        )
    }

    private func failureReason(from error: Error) -> String {
        if let asrError = error as? ASRService.ASRError {
            switch asrError {
            case .httpError(let statusCode):
                return statusCode >= 500 ? "识别服务暂时不可用" : "识别服务拒绝了该音频段"
            case .invalidResponse, .missingTextField:
                return "识别服务返回了无效结果"
            case .invalidBaseURL, .unsupportedScheme, .missingHost:
                return "ASR 服务地址配置无效，请在菜单中打开“ASR 服务地址设置...”修正"
            case .networkError(let wrappedError):
                if let urlError = wrappedError as? URLError {
                    switch urlError.code {
                    case .timedOut:
                        return "识别请求超时"
                    case .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost:
                        return "网络连接中断，未能识别该音频段"
                    default:
                        return "网络异常，未能识别该音频段"
                    }
                }
                return "网络异常，未能识别该音频段"
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "识别请求超时"
            default:
                return "网络异常，未能识别该音频段"
            }
        }
        return "该音频段识别失败"
    }

    private func resumeWaitersIfDrained() {
        guard inputClosed, queued.isEmpty, inFlight.isEmpty, scheduledRetryCount == 0 else { return }
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }
}

// MARK: - Errors

enum MeetingRecorderError: LocalizedError {
    case alreadyRecording
    case notRecording
    case fileError(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "Already recording"
        case .notRecording:
            return "Not recording"
        case .fileError(let message):
            return "File error: \(message)"
        }
    }
}
