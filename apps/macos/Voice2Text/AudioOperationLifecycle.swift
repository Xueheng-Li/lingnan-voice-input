import AVFoundation
import Foundation

struct AudioHALOperation: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case start
        case restart
        case stop
    }

    let id: UInt64
    let generation: UInt64
    let kind: Kind
}

struct AudioHALOperationArbiter: Equatable, Sendable {
    enum RetirementDestination: Equatable, Sendable {
        case idle
        case active(UInt64)
        case recovering(UInt64)
        case finishStop(AudioHALOperation)
    }

    enum State: Equatable, Sendable {
        case idle
        case active(UInt64)
        case recovering(UInt64)
        case running(AudioHALOperation)
        case retiring(AudioHALOperation, RetirementDestination)
    }

    enum BeginDisposition: Equatable, Sendable {
        case accepted
        case busy
        case workerPoisoned
    }

    enum StopBeginDisposition: Equatable, Sendable {
        case enqueue
        case waitForCurrentWorker
        case busy
        case workerPoisoned
    }

    enum RetirementAction: Equatable, Sendable {
        case none
        case finishStop(AudioHALOperation)
    }

    enum MissingRestartSessionDestination: Equatable, Sendable {
        case idle
        case recovering
    }

    private(set) var state: State = .idle
    private var restartReturnDestination: RetirementDestination?

    mutating func beginStart(_ operation: AudioHALOperation) -> BeginDisposition {
        guard operation.kind == .start else { return .busy }
        switch state {
        case .idle:
            state = .running(operation)
            return .accepted
        case .retiring:
            return .workerPoisoned
        case .active, .recovering, .running:
            return .busy
        }
    }

    mutating func beginRestart(_ operation: AudioHALOperation) -> BeginDisposition {
        guard operation.kind == .restart else { return .busy }
        switch state {
        case .active(let generation) where generation == operation.generation:
            restartReturnDestination = .active(generation)
            state = .running(operation)
            return .accepted
        case .recovering(let generation) where generation == operation.generation:
            restartReturnDestination = .recovering(generation)
            state = .running(operation)
            return .accepted
        case .retiring:
            return .workerPoisoned
        case .idle, .active, .recovering, .running:
            return .busy
        }
    }

    mutating func beginStop(_ operation: AudioHALOperation) -> StopBeginDisposition {
        guard operation.kind == .stop else { return .busy }
        switch state {
        case .active(let generation) where generation == operation.generation:
            state = .running(operation)
            return .enqueue
        case .recovering(let generation) where generation == operation.generation:
            state = .running(operation)
            return .enqueue
        case .running(let current)
            where current.kind == .restart && current.generation == operation.generation:
            state = .retiring(current, .finishStop(operation))
            return .waitForCurrentWorker
        case .retiring(let current, .active(let generation))
            where current.kind == .restart && generation == operation.generation:
            state = .retiring(current, .finishStop(operation))
            return .waitForCurrentWorker
        case .retiring(let current, .recovering(let generation))
            where current.kind == .restart && generation == operation.generation:
            state = .retiring(current, .finishStop(operation))
            return .waitForCurrentWorker
        case .retiring:
            return .workerPoisoned
        case .idle, .active, .recovering, .running:
            return .busy
        }
    }

    mutating func abandon(_ operation: AudioHALOperation) -> Bool {
        guard state == .running(operation) else { return false }
        let destination: RetirementDestination
        switch operation.kind {
        case .start, .stop:
            destination = .idle
        case .restart:
            destination = restartReturnDestination ?? .active(operation.generation)
            restartReturnDestination = nil
        }
        state = .retiring(operation, destination)
        return true
    }

    func canContinue(_ operation: AudioHALOperation) -> Bool {
        state == .running(operation)
    }

    func ownsWorker(_ operation: AudioHALOperation) -> Bool {
        switch state {
        case .running(operation), .retiring(operation, _):
            return true
        default:
            return false
        }
    }

    func hasQueuedStop(_ operation: AudioHALOperation) -> Bool {
        guard case .retiring(_, .finishStop(let queued)) = state else { return false }
        return queued == operation
    }

    mutating func finishSuccess(_ operation: AudioHALOperation) -> Bool {
        guard state == .running(operation) else { return false }
        switch operation.kind {
        case .start, .restart:
            state = .active(operation.generation)
            if operation.kind == .restart {
                restartReturnDestination = nil
            }
        case .stop:
            state = .idle
        }
        return true
    }

    mutating func finishFailure(_ operation: AudioHALOperation) -> Bool {
        guard state == .running(operation) else { return false }
        switch operation.kind {
        case .start, .stop:
            state = .idle
        case .restart:
            switch restartReturnDestination ?? .active(operation.generation) {
            case .active(let generation):
                state = .active(generation)
            case .recovering(let generation):
                state = .recovering(generation)
            case .idle, .finishStop:
                state = .idle
            }
            restartReturnDestination = nil
        }
        return true
    }

    /// A restart failure can preserve `.active` only while the old session is still usable. Once
    /// the worker has detached that session, publishing `.active` would create a logical session
    /// with no physical engine. This focused transition keeps the shared default semantics intact
    /// for pre-worker failures while allowing restart owners to report the unavailable state.
    mutating func finishRestartWithoutActiveSession(
        _ operation: AudioHALOperation,
        destination: MissingRestartSessionDestination = .idle
    ) -> Bool {
        guard operation.kind == .restart, state == .running(operation) else { return false }
        restartReturnDestination = nil
        switch destination {
        case .idle:
            state = .idle
        case .recovering:
            state = .recovering(operation.generation)
        }
        return true
    }

    mutating func retire(_ operation: AudioHALOperation) -> RetirementAction? {
        guard case .retiring(let current, let destination) = state, current == operation else {
            return nil
        }
        if operation.kind == .restart {
            restartReturnDestination = nil
        }
        switch destination {
        case .idle:
            state = .idle
            return RetirementAction.none
        case .active(let generation):
            state = .active(generation)
            return RetirementAction.none
        case .recovering(let generation):
            state = .recovering(generation)
            return RetirementAction.none
        case .finishStop(let stop):
            state = .idle
            return .finishStop(stop)
        }
    }

    /// Retire a timed-out restart after its old session was detached. A queued stop still receives
    /// its exactly-once completion; the owner explicitly chooses whether the logical session survives.
    mutating func retireRestartWithoutActiveSession(
        _ operation: AudioHALOperation,
        destination missingSessionDestination: MissingRestartSessionDestination = .idle
    ) -> RetirementAction? {
        guard operation.kind == .restart,
              case .retiring(let current, let destination) = state,
              current == operation else {
            return nil
        }
        restartReturnDestination = nil
        if case .finishStop(let stop) = destination {
            state = .idle
            return .finishStop(stop)
        }
        switch missingSessionDestination {
        case .idle:
            state = .idle
        case .recovering:
            state = .recovering(operation.generation)
        }
        return RetirementAction.none
    }

    func isSessionAcceptingAudio(generation: UInt64) -> Bool {
        switch state {
        case .active(generation):
            return true
        case .retiring(let operation, .active(let activeGeneration))
            where operation.kind == .restart
                && operation.generation == generation
                && activeGeneration == generation:
            return true
        case .running(let operation)
            where operation.kind == .restart && operation.generation == generation:
            return true
        default:
            return false
        }
    }

    func isLogicalSessionActive(generation: UInt64? = nil) -> Bool {
        let currentGeneration: UInt64?
        switch state {
        case .active(let active):
            currentGeneration = active
        case .recovering(let recovering):
            currentGeneration = recovering
        case .running(let operation) where operation.kind == .restart:
            currentGeneration = operation.generation
        case .retiring(let operation, .active(let active)) where operation.kind == .restart:
            currentGeneration = active
        case .retiring(let operation, .recovering(let recovering)) where operation.kind == .restart:
            currentGeneration = recovering
        default:
            currentGeneration = nil
        }
        guard let generation else { return currentGeneration != nil }
        return currentGeneration == generation
    }

    var activeGeneration: UInt64? {
        switch state {
        case .active(let generation):
            return generation
        case .recovering(let generation):
            return generation
        case .running(let operation) where operation.kind == .restart:
            return operation.generation
        case .retiring(let operation, .active(let generation)) where operation.kind == .restart:
            return generation
        case .retiring(let operation, .recovering(let generation)) where operation.kind == .restart:
            return generation
        default:
            return nil
        }
    }

    var isHALAvailableForNewSession: Bool { state == .idle }

    var isWorkerRetiring: Bool {
        if case .retiring = state { return true }
        return false
    }
}

final class OneShotResult<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Value, Never>] = []
    private var resolvedValue: Value?
    private var isResolved = false

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isResolved {
                let value = resolvedValue!
                lock.unlock()
                continuation.resume(returning: value)
                return
            }
            self.continuations.append(continuation)
            lock.unlock()
        }
    }

    @discardableResult
    func resolve(_ value: Value) -> Bool {
        let continuations: [CheckedContinuation<Value, Never>]
        lock.lock()
        guard !isResolved else {
            lock.unlock()
            return false
        }
        isResolved = true
        resolvedValue = value
        continuations = self.continuations
        self.continuations.removeAll()
        lock.unlock()
        continuations.forEach { $0.resume(returning: value) }
        return true
    }
}

protocol AudioDeadlineCancellation: AnyObject {
    func cancel()
}

protocol AudioDeadlineScheduling: AnyObject {
    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> AudioDeadlineCancellation
}

final class DispatchAudioDeadlineScheduler: AudioDeadlineScheduling {
    private let queue: DispatchQueue

    init(queue: DispatchQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.audioDeadline", qos: .utility)) {
        self.queue = queue
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> AudioDeadlineCancellation {
        let item = DispatchWorkItem(block: action)
        queue.asyncAfter(deadline: .now() + max(0.001, delay), execute: item)
        return DispatchAudioDeadlineCancellation(item: item)
    }
}

private final class DispatchAudioDeadlineCancellation: AudioDeadlineCancellation {
    private let item: DispatchWorkItem

    init(item: DispatchWorkItem) {
        self.item = item
    }

    func cancel() {
        item.cancel()
    }
}

protocol AudioHALSession: AnyObject {
    var nativeSampleRate: Double { get }
    var inputDevice: ActiveInputDevice { get }
    var shouldPersistUID: Bool { get }
    var physicalSessionID: ObjectIdentifier { get }
    func activateForPublication(onConfigurationChange: @escaping () -> Void) -> Bool
    func deactivateConfigurationTracking()
    func stopAndRemoveTap()
}

extension AudioHALSession {
    var physicalSessionID: ObjectIdentifier { ObjectIdentifier(self) }
    func activateForPublication(onConfigurationChange: @escaping () -> Void) -> Bool {
        _ = onConfigurationChange
        return true
    }
    func deactivateConfigurationTracking() {}
}

protocol AudioHALPreparing: AnyObject {
    func prepare(
        request: ContinuousAudioStartRequest,
        isValid: () -> Bool,
        tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) throws -> AudioHALSession
}

enum AudioHALPreparationError: Error, Equatable {
    case cancelled
    case permissionDenied
    case noInputDevice
    case invalidInputFormat
    case deviceBindingFailed
    case inputStreamNotReady
    case engineStartFailed

    var startFailure: ContinuousAudioStartFailure {
        switch self {
        case .cancelled, .engineStartFailed:
            return .engineStartFailed
        case .permissionDenied:
            return .permissionDenied
        case .noInputDevice:
            return .noInputDevice
        case .invalidInputFormat:
            return .invalidInputFormat
        case .deviceBindingFailed:
            return .deviceBindingFailed
        case .inputStreamNotReady:
            return .inputStreamNotReady
        }
    }
}
