import AVFoundation
import Foundation
import Testing
@testable import Voice2Text

@Suite("Audio Startup Tests", .serialized)
struct AudioStartupTests {
    private final class ManualDeadlineToken: AudioDeadlineCancellation {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private final class ManualDeadlineScheduler: AudioDeadlineScheduling {
        private struct Entry {
            let token: ManualDeadlineToken
            let action: () -> Void
        }

        private let lock = NSLock()
        private var entries: [Entry] = []

        func schedule(
            after delay: TimeInterval,
            _ action: @escaping () -> Void
        ) -> AudioDeadlineCancellation {
            _ = delay
            let token = ManualDeadlineToken()
            lock.lock()
            entries.append(Entry(token: token, action: action))
            lock.unlock()
            return token
        }

        @discardableResult
        func fireNext() -> Bool {
            let entry: Entry?
            lock.lock()
            if let index = entries.firstIndex(where: { !$0.token.isCancelled }) {
                entry = entries.remove(at: index)
            } else {
                entry = nil
            }
            lock.unlock()
            entry?.action()
            return entry != nil
        }
    }

    private final class ControlledHALSession: AudioHALSession {
        let nativeSampleRate: Double = 48_000
        let inputDevice: ActiveInputDevice
        let shouldPersistUID: Bool
        private let stopGate: DispatchSemaphore?
        private let onDeinit: (() -> Void)?
        private let lock = NSLock()
        private var storedStopCount = 0
        private var configurationCallback: (() -> Void)?
        private var retiredConfigurationCallback: (() -> Void)?
        var canActivateForPublication = true

        init(
            inputDevice: ActiveInputDevice,
            shouldPersistUID: Bool = false,
            stopGate: DispatchSemaphore? = nil,
            onDeinit: (() -> Void)? = nil
        ) {
            self.inputDevice = inputDevice
            self.shouldPersistUID = shouldPersistUID
            self.stopGate = stopGate
            self.onDeinit = onDeinit
        }

        deinit { onDeinit?() }

        func activateForPublication(onConfigurationChange: @escaping () -> Void) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard canActivateForPublication else { return false }
            configurationCallback = onConfigurationChange
            return true
        }

        func deactivateConfigurationTracking() {
            lock.lock()
            retiredConfigurationCallback = configurationCallback
            configurationCallback = nil
            lock.unlock()
        }

        func triggerConfigurationChange() {
            lock.lock()
            let callback = configurationCallback
            lock.unlock()
            callback?()
        }

        func triggerRetiredConfigurationChange() {
            lock.lock()
            let callback = retiredConfigurationCallback
            lock.unlock()
            callback?()
        }

        func stopAndRemoveTap() {
            lock.lock()
            storedStopCount += 1
            lock.unlock()
            stopGate?.wait()
        }

        var stopCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedStopCount
        }
    }

    private final class ControlledHALPreparer: AudioHALPreparing {
        struct Step {
            let gate: DispatchSemaphore?
            let honorCancellation: Bool
            let session: ControlledHALSession
            let error: AudioHALPreparationError?

            init(
                gate: DispatchSemaphore?,
                honorCancellation: Bool,
                session: ControlledHALSession,
                error: AudioHALPreparationError? = nil
            ) {
                self.gate = gate
                self.honorCancellation = honorCancellation
                self.session = session
                self.error = error
            }
        }

        private let lock = NSLock()
        private var steps: [Step]
        private var storedCallCount = 0

        init(steps: [Step]) {
            self.steps = steps
        }

        func prepare(
            request: ContinuousAudioStartRequest,
            isValid: () -> Bool,
            tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) throws -> AudioHALSession {
            _ = request
            let step: Step
            lock.lock()
            storedCallCount += 1
            storedTapHandlers.append(tapHandler)
            step = steps.removeFirst()
            lock.unlock()
            step.gate?.wait()
            if step.honorCancellation, !isValid() {
                throw AudioHALPreparationError.cancelled
            }
            if let error = step.error {
                throw error
            }
            return step.session
        }

        private var storedTapHandlers: [(AVAudioPCMBuffer, AVAudioTime) -> Void] = []

        func emit(buffer: AVAudioPCMBuffer, preparationIndex: Int) {
            lock.lock()
            let handler = storedTapHandlers[preparationIndex]
            lock.unlock()
            handler(buffer, AVAudioTime(sampleTime: 0, atRate: buffer.format.sampleRate))
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedCallCount
        }
    }

    private struct StubInputDeviceProvider: AudioInputDeviceProviding {
        let devices: [AudioInputDeviceDescriptor]

        func inputDevices() throws -> [AudioInputDeviceDescriptor] { devices }
    }

    private final class MutableInputDeviceProvider: AudioInputDeviceProviding {
        private let lock = NSLock()
        private var snapshots: [[AudioInputDeviceDescriptor]]
        private var current: [AudioInputDeviceDescriptor]

        init(snapshots: [[AudioInputDeviceDescriptor]]) {
            self.snapshots = snapshots
            current = snapshots.first ?? []
        }

        func inputDevices() throws -> [AudioInputDeviceDescriptor] {
            lock.lock()
            defer { lock.unlock() }
            if !snapshots.isEmpty {
                current = snapshots.removeFirst()
            }
            return current
        }

        func currentDefaultInputDeviceID() throws -> UInt32? {
            lock.lock()
            defer { lock.unlock() }
            return current.first(where: { $0.isSystemDefault && $0.isUsableInput })?.id
        }

        func inputDevice(id: UInt32) throws -> AudioInputDeviceDescriptor? {
            lock.lock()
            defer { lock.unlock() }
            return current.first(where: { $0.id == id })
        }
    }

    private final class RecordingCandidatePreparer: AudioHALCandidatePreparing {
        struct Call: Equatable {
            let deviceID: UInt32
            let role: InputDeviceSelectionRole
            let fallbackReason: InputDeviceFallbackReason?
            let shouldPersistUID: Bool
        }

        private(set) var calls: [Call] = []
        var failingDeviceIDs: Set<UInt32> = []
        var failuresRemaining = 0

        func prepareCandidate(
            device: AudioInputDeviceDescriptor,
            role: InputDeviceSelectionRole,
            fallbackReason: InputDeviceFallbackReason?,
            shouldPersistUID: Bool,
            devices: [AudioInputDeviceDescriptor],
            isValid: () -> Bool,
            tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) throws -> AudioHALSession {
            _ = devices
            _ = tapHandler
            guard isValid() else { throw AudioHALPreparationError.cancelled }
            calls.append(Call(
                deviceID: device.id,
                role: role,
                fallbackReason: fallbackReason,
                shouldPersistUID: shouldPersistUID
            ))
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                throw AudioHALPreparationError.engineStartFailed
            }
            if failingDeviceIDs.contains(device.id) {
                throw AudioHALPreparationError.engineStartFailed
            }
            return ControlledHALSession(
                inputDevice: ActiveInputDevice(
                    id: device.id,
                    uid: device.uid,
                    name: device.name,
                    selectionRole: role,
                    fallbackReason: fallbackReason
                ),
                shouldPersistUID: shouldPersistUID
            )
        }
    }

    private final class ScriptedReadinessWaiter: AudioHALReadinessWaiting {
        private var beforeWait: [(() -> Void)?]
        private(set) var waitCount = 0

        init(beforeWait: [(() -> Void)?] = []) {
            self.beforeWait = beforeWait
        }

        func waitUntil(
            timeout: TimeInterval,
            isValid: () -> Bool,
            predicate: () -> Bool
        ) -> AudioHALReadinessWaitOutcome {
            _ = timeout
            waitCount += 1
            if !beforeWait.isEmpty {
                beforeWait.removeFirst()?()
            }
            for _ in 0..<4 {
                guard isValid() else { return .cancelled }
                if predicate() { return .ready }
            }
            return .timedOut
        }
    }

    private final class FakeAudioHALInputBackend: AudioHALInputBackend {
        var configurationRevision: UInt64 = 0
        var isConfigurationObservationInstalled = true
        var boundDeviceID: UInt32
        var outputFormat: AudioHALStreamFormatSnapshot
        var bufferOnStart: AVAudioPCMBuffer?
        private(set) var boundDeviceIDs: [UInt32] = []
        private(set) var formatAtTapInstall: AudioHALStreamFormatSnapshot?
        private(set) var installCount = 0
        private(set) var startCount = 0
        private(set) var cleanupCount = 0
        private var tapHandler: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
        private var configurationCallback: (() -> Void)?

        init(boundDeviceID: UInt32, outputFormat: AudioHALStreamFormatSnapshot) {
            self.boundDeviceID = boundDeviceID
            self.outputFormat = outputFormat
        }

        func bindInputDevice(_ deviceID: UInt32) throws {
            boundDeviceIDs.append(deviceID)
            boundDeviceID = deviceID
        }

        func currentBoundInputDeviceID() throws -> UInt32 { boundDeviceID }

        func outputFormatSnapshot() -> AudioHALStreamFormatSnapshot { outputFormat }

        func installNegotiatedTap(_ handler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) {
            installCount += 1
            formatAtTapInstall = outputFormat
            tapHandler = handler
        }

        func start() throws {
            startCount += 1
            if let bufferOnStart {
                emit(bufferOnStart)
            }
        }

        func activateConfigurationTracking(
            expectedRevision: UInt64,
            onConfigurationChange: @escaping () -> Void
        ) -> Bool {
            guard configurationRevision == expectedRevision else { return false }
            configurationCallback = onConfigurationChange
            return true
        }

        func deactivateConfigurationTracking() {
            configurationCallback = nil
        }

        func noteCallbackFormatDrift() {
            configurationRevision &+= 1
            configurationCallback?()
        }

        func stopAndRemoveTap() {
            cleanupCount += 1
            configurationCallback = nil
            tapHandler = nil
        }

        func advanceConfigurationRevision() {
            configurationRevision &+= 1
            configurationCallback?()
        }

        func emit(_ buffer: AVAudioPCMBuffer) {
            tapHandler?(buffer, AVAudioTime(sampleTime: 0, atRate: buffer.format.sampleRate))
        }
    }

    private final class ControlledMeetingHALSession: MeetingMicrophoneHALSession {
        let configurationChangeObject: AnyObject? = nil
        private let stopGate: DispatchSemaphore?
        private let lock = NSLock()
        private var storedStopCount = 0
        private var storedStopWasMainThread: Bool?

        init(stopGate: DispatchSemaphore? = nil) {
            self.stopGate = stopGate
        }

        func stopAndRemoveTap() {
            lock.lock()
            storedStopCount += 1
            storedStopWasMainThread = Thread.isMainThread
            lock.unlock()
            stopGate?.wait()
        }

        var stopCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedStopCount
        }

        var stopWasMainThread: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return storedStopWasMainThread
        }
    }

    private final class ControlledMeetingHALPreparer: MeetingMicrophoneHALPreparing {
        struct Step {
            let gate: DispatchSemaphore?
            let honorCancellation: Bool
            let session: ControlledMeetingHALSession
        }

        private let lock = NSLock()
        private var steps: [Step]
        private var storedCallCount = 0
        private var storedPrepareWasMainThread: Bool?

        init(steps: [Step]) {
            self.steps = steps
        }

        func prepare(
            isValid: () -> Bool,
            tapHandler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void
        ) throws -> MeetingMicrophoneHALSession {
            _ = tapHandler
            let step: Step
            lock.lock()
            storedCallCount += 1
            storedPrepareWasMainThread = Thread.isMainThread
            step = steps.removeFirst()
            lock.unlock()
            step.gate?.wait()
            if step.honorCancellation, !isValid() {
                throw MeetingMicrophoneHALFailure.cancelled
            }
            return step.session
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return storedCallCount
        }

        var prepareWasMainThread: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return storedPrepareWasMainThread
        }
    }

    private final class RecordingKeystrokeSink: ProvisionalKeystrokeSink {
        private(set) var backspaces: [Int] = []
        private(set) var typed: [String] = []

        func backspace(_ count: Int) { backspaces.append(count) }
        func type(_ text: String) { typed.append(text) }
    }

    private final class BlockingCorrectionSink: ProvisionalKeystrokeSink, @unchecked Sendable {
        private let lock = NSLock()
        private let token: DictationSessionToken
        private let typeEntered: OneShotResult<Void>
        private let typeRelease: DispatchSemaphore
        private var shouldBlockType = false
        private var storedBackspaces: [Int] = []
        private var storedTyped: [String] = []

        init(
            token: DictationSessionToken,
            typeEntered: OneShotResult<Void>,
            typeRelease: DispatchSemaphore
        ) {
            self.token = token
            self.typeEntered = typeEntered
            self.typeRelease = typeRelease
        }

        func armBlockingCorrection() {
            lock.lock()
            shouldBlockType = true
            lock.unlock()
        }

        func backspace(_ count: Int) {
            lock.lock()
            storedBackspaces.append(count)
            lock.unlock()
            token.invalidate()
        }

        func type(_ text: String) {
            lock.lock()
            let shouldBlock = shouldBlockType
            storedTyped.append(text)
            lock.unlock()
            if shouldBlock {
                typeEntered.resolve(())
                typeRelease.wait()
            }
        }

        var backspaces: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return storedBackspaces
        }

        var typed: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storedTyped
        }
    }

    private final class DeinitProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var storedWasMainThread: Bool?

        func record() {
            lock.lock()
            storedWasMainThread = Thread.isMainThread
            lock.unlock()
        }

        var wasMainThread: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return storedWasMainThread
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storedValue = false

        func set() {
            lock.lock()
            storedValue = true
            lock.unlock()
        }

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
    }

    private static func request(generation: UInt64) -> ContinuousAudioStartRequest {
        ContinuousAudioStartRequest(
            generation: generation,
            timeout: 5,
            transcriptionMode: .standard,
            preferredInputDeviceUID: nil
        )
    }

    private static func audioBuffer(
        sampleRate: Double,
        frameLength: AVAudioFrameCount = 32,
        amplitude: Float = 0
    ) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength)!
        buffer.frameLength = frameLength
        if amplitude != 0, let samples = buffer.floatChannelData?[0] {
            for index in 0..<Int(frameLength) {
                samples[index] = amplitude
            }
        }
        return buffer
    }

    private static func sinePCM(
        sampleRate: Double,
        frequency: Double,
        frameCount: Int,
        amplitude: Double = 0.75
    ) -> Data {
        var samples = [Int16](repeating: 0, count: frameCount)
        for index in samples.indices {
            let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
            samples[index] = Int16(sin(phase) * amplitude * Double(Int16.max))
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    private static func pcmRMS(_ data: Data) -> Double {
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { partial, sample in
            let normalized = Double(sample) / Double(Int16.max)
            return partial + normalized * normalized
        }
        return sqrt(sum / Double(samples.count))
    }

    /// MainActor: the conditions read arrays that recorder callbacks append to on the main queue;
    /// evaluating them on the cooperative pool was a data race (heap corruption under load).
    @MainActor
    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Controlled worker did not reach the expected barrier")
    }

    private let preferred = AudioInputDeviceDescriptor(
        id: 10,
        uid: "insta-uid",
        name: "External USB Mic",
        inputChannelCount: 1,
        isSystemDefault: false
    )
    private let systemDefault = AudioInputDeviceDescriptor(
        id: 20,
        uid: "builtin-uid",
        name: "Mac Microphone",
        inputChannelCount: 2,
        isSystemDefault: true
    )

    @Test("Persisted UID wins even when its display name changes")
    func persistedUIDWins() {
        let renamed = AudioInputDeviceDescriptor(
            id: 10,
            uid: "insta-uid",
            name: "Renamed Camera Microphone",
            inputChannelCount: 1,
            isSystemDefault: false
        )

        let result = PreferredInputDeviceResolver.resolve(
            devices: [systemDefault, renamed],
            persistedUID: "insta-uid"
        )

        #expect(result?.device == renamed)
        #expect(result?.selectionRole == .preferred)
        #expect(result?.shouldPersistUID == false)
    }

    @Test("Exact discovery name selects preferred mic and requests UID persistence")
    func exactNameDiscovery() {
        let result = PreferredInputDeviceResolver.resolve(
            devices: [systemDefault, preferred],
            persistedUID: nil
        )

        #expect(result?.device == preferred)
        #expect(result?.selectionRole == .preferred)
        #expect(result?.shouldPersistUID == true)
    }

    @Test("Similar names do not fuzzy-match the preferred microphone")
    func similarNameFallsBackToDefault() {
        let virtual = AudioInputDeviceDescriptor(
            id: 30,
            uid: "virtual",
            name: "External USB Mic Virtual",
            inputChannelCount: 1,
            isSystemDefault: false
        )

        let result = PreferredInputDeviceResolver.resolve(
            devices: [virtual, systemDefault],
            persistedUID: nil
        )

        #expect(result?.device == systemDefault)
        #expect(result?.selectionRole == .systemDefaultFallback)
        #expect(result?.fallbackReason == .preferredUnavailable)
    }

    @Test("Devices without input channels are ignored")
    func outputOnlyPreferredIsIgnored() {
        let outputOnly = AudioInputDeviceDescriptor(
            id: 10,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 0,
            isSystemDefault: false
        )

        let result = PreferredInputDeviceResolver.resolve(
            devices: [outputOnly, systemDefault],
            persistedUID: "insta-uid"
        )

        #expect(result?.device == systemDefault)
        #expect(result?.selectionRole == .systemDefaultFallback)
    }

    @Test("Resolver reports no route when no usable default exists")
    func noUsableInput() {
        let result = PreferredInputDeviceResolver.resolve(
            devices: [],
            persistedUID: nil
        )

        #expect(result == nil)
    }

    @Test("Invalid saved UID migrates through exact-name discovery")
    func invalidSavedUIDFallsThroughToExactName() {
        let result = PreferredInputDeviceResolver.resolve(
            devices: [systemDefault, preferred],
            persistedUID: "detached-old-uid"
        )

        #expect(result?.device == preferred)
        #expect(result?.selectionRole == .preferred)
        #expect(result?.shouldPersistUID == true)
    }

    @Test("Duplicate exact names resolve deterministically by UID then device id")
    func duplicateExactNamesUseStableOrder() {
        let later = AudioInputDeviceDescriptor(
            id: 5,
            uid: "z-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: false
        )
        let earlier = AudioInputDeviceDescriptor(
            id: 99,
            uid: "a-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: false
        )

        let result = PreferredInputDeviceResolver.resolve(
            devices: [later, earlier, systemDefault],
            persistedUID: nil
        )

        #expect(result?.device == earlier)
        #expect(result?.shouldPersistUID == true)
    }

    @Test("Production preparer falls back when preferred candidate preparation fails")
    func productionPreparerFallsBackAfterPreferredFailure() throws {
        let candidate = RecordingCandidatePreparer()
        candidate.failingDeviceIDs = [preferred.id]
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [preferred, systemDefault]),
            candidatePreparer: candidate
        )

        let session = try preparer.prepare(
            request: Self.request(generation: 1),
            isValid: { true },
            tapHandler: { _, _ in }
        )

        #expect(candidate.calls == [
            .init(deviceID: preferred.id, role: .preferred, fallbackReason: nil, shouldPersistUID: true),
            .init(
                deviceID: systemDefault.id,
                role: .systemDefaultFallback,
                fallbackReason: .preferredNotReady,
                shouldPersistUID: false
            )
        ])
        #expect(session.inputDevice.name == systemDefault.name)
        #expect(session.shouldPersistUID == false)
        session.stopAndRemoveTap()
    }

    @Test("System-default preferred input skips binding and uses callback sample rate")
    func systemDefaultPreferredInputUsesNegotiatedRoute() throws {
        let instaDefault = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: 1_578,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            )
        )
        backend.bufferOnStart = Self.audioBuffer(sampleRate: 44_100)
        let waiter = ScriptedReadinessWaiter()
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [instaDefault]),
            backendFactory: { backend },
            readinessWaiter: waiter
        )
        var forwardedBuffers = 0

        let session = try preparer.prepare(
            request: ContinuousAudioStartRequest(
                generation: 1,
                timeout: 5,
                transcriptionMode: .standard,
                preferredInputDeviceUID: "insta-uid"
            ),
            isValid: { true },
            tapHandler: { _, _ in forwardedBuffers += 1 }
        )

        #expect(backend.boundDeviceIDs.isEmpty)
        #expect(backend.installCount == 1)
        #expect(backend.startCount == 1)
        #expect(session.inputDevice.name == "External USB Mic")
        #expect(session.nativeSampleRate == 44_100)
        #expect(forwardedBuffers == 0)
        #expect(session.activateForPublication(onConfigurationChange: {}))
        backend.emit(Self.audioBuffer(sampleRate: 44_100))
        #expect(forwardedBuffers == 1)
        session.stopAndRemoveTap()
    }

    @Test("Direct binding waits for stale 44.1 kHz format to stabilize at 48 kHz")
    func directBindingWaitsForTargetFormat() throws {
        let direct = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: false,
            nominalSampleRate: 48_000
        )
        let fallback = AudioInputDeviceDescriptor(
            id: 20,
            uid: "builtin-uid",
            name: "Mac Microphone",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 44_100
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: 1_578,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            )
        )
        let waiter = ScriptedReadinessWaiter(beforeWait: [{
            #expect(backend.installCount == 0)
            #expect(backend.startCount == 0)
            #expect(backend.boundDeviceIDs == [direct.id])
            #expect(backend.configurationRevision == 0)
            backend.outputFormat = AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            )
            backend.advanceConfigurationRevision()
        }, nil])
        backend.bufferOnStart = Self.audioBuffer(sampleRate: 48_000)
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [direct, fallback]),
            backendFactory: { backend },
            readinessWaiter: waiter
        )

        let session = try preparer.prepare(
            request: ContinuousAudioStartRequest(
                generation: 2,
                timeout: 5,
                transcriptionMode: .standard,
                preferredInputDeviceUID: "insta-uid"
            ),
            isValid: { true },
            tapHandler: { _, _ in }
        )

        #expect(backend.boundDeviceIDs == [103])
        #expect(backend.formatAtTapInstall?.sampleRate == 48_000)
        #expect(waiter.waitCount == 2)
        #expect(session.nativeSampleRate == 48_000)
        session.stopAndRemoveTap()
    }

    @Test("Equal-rate direct binding still requires a post-bind configuration revision")
    func equalRateDirectBindingRequiresPostBindRevision() throws {
        let direct = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: false,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: 20,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            )
        )
        backend.bufferOnStart = Self.audioBuffer(sampleRate: 48_000)
        let waiter = ScriptedReadinessWaiter(beforeWait: [{
            #expect(backend.boundDeviceIDs == [direct.id])
            #expect((try? backend.currentBoundInputDeviceID()) == direct.id)
            #expect(backend.configurationRevision == 0)
            backend.advanceConfigurationRevision()
        }, nil])
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [direct]),
            backendFactory: { backend },
            readinessWaiter: waiter
        )

        let session = try preparer.prepare(
            request: Self.request(generation: 22),
            isValid: { true },
            tapHandler: { _, _ in }
        )

        #expect(backend.boundDeviceIDs == [direct.id])
        #expect(backend.configurationRevision == 1)
        #expect(waiter.waitCount == 2)
        #expect(session.activateForPublication(onConfigurationChange: {}) == true)
        session.stopAndRemoveTap()
    }

    @Test("Ready candidate rejects a configuration revision change before publication")
    func candidateRevisionChangeBeforePublicationIsRejected() throws {
        let defaultDevice = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: defaultDevice.id,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            )
        )
        backend.bufferOnStart = Self.audioBuffer(sampleRate: 44_100)
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [defaultDevice]),
            backendFactory: { backend },
            readinessWaiter: ScriptedReadinessWaiter()
        )
        var forwardedBuffers = 0

        let session = try preparer.prepare(
            request: Self.request(generation: 23),
            isValid: { true },
            tapHandler: { _, _ in forwardedBuffers += 1 }
        )
        backend.advanceConfigurationRevision()

        #expect(session.activateForPublication(onConfigurationChange: {}) == false)
        backend.emit(Self.audioBuffer(sampleRate: 44_100))
        #expect(forwardedBuffers == 0)
        session.stopAndRemoveTap()
    }

    @Test("Published candidate rejects callback format drift and signals configuration change")
    func callbackFormatDriftStopsForwarding() throws {
        let defaultDevice = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: defaultDevice.id,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            )
        )
        backend.bufferOnStart = Self.audioBuffer(sampleRate: 44_100)
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [defaultDevice]),
            backendFactory: { backend },
            readinessWaiter: ScriptedReadinessWaiter()
        )
        var forwardedBuffers = 0
        var configurationChanges = 0
        let session = try preparer.prepare(
            request: Self.request(generation: 24),
            isValid: { true },
            tapHandler: { _, _ in forwardedBuffers += 1 }
        )
        #expect(session.activateForPublication { configurationChanges += 1 })

        backend.emit(Self.audioBuffer(sampleRate: 48_000))
        backend.emit(Self.audioBuffer(sampleRate: 44_100))

        #expect(configurationChanges == 1)
        #expect(forwardedBuffers == 0)
        session.stopAndRemoveTap()
    }

    @Test("Callback format drift before publication invalidates the candidate")
    func callbackFormatDriftBeforePublicationRejectsCandidate() throws {
        let defaultDevice = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: defaultDevice.id,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            )
        )
        backend.bufferOnStart = Self.audioBuffer(sampleRate: 44_100)
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [defaultDevice]),
            backendFactory: { backend },
            readinessWaiter: ScriptedReadinessWaiter()
        )
        var forwardedBuffers = 0

        let session = try preparer.prepare(
            request: Self.request(generation: 26),
            isValid: { true },
            tapHandler: { _, _ in forwardedBuffers += 1 }
        )
        backend.emit(Self.audioBuffer(sampleRate: 48_000))

        #expect(session.activateForPublication(onConfigurationChange: {}) == false)
        backend.emit(Self.audioBuffer(sampleRate: 44_100))
        #expect(forwardedBuffers == 0)
        session.stopAndRemoveTap()
    }

    @Test("Fallback re-enumerates and uses the new current system default")
    func fallbackRefreshesCurrentSystemDefault() throws {
        let oldPreferredDefault = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true
        )
        let newDefault = AudioInputDeviceDescriptor(
            id: 20,
            uid: "builtin-uid",
            name: "Mac Microphone",
            inputChannelCount: 1,
            isSystemDefault: true
        )
        let provider = MutableInputDeviceProvider(snapshots: [
            [oldPreferredDefault],
            [newDefault]
        ])
        let candidate = RecordingCandidatePreparer()
        candidate.failingDeviceIDs = [oldPreferredDefault.id]
        let preparer = SystemAudioHALPreparer(
            deviceProvider: provider,
            candidatePreparer: candidate
        )

        let session = try preparer.prepare(
            request: ContinuousAudioStartRequest(
                generation: 25,
                timeout: 5,
                transcriptionMode: .standard,
                preferredInputDeviceUID: "insta-uid"
            ),
            isValid: { true },
            tapHandler: { _, _ in }
        )

        #expect(candidate.calls.map(\.deviceID) == [oldPreferredDefault.id, newDefault.id])
        #expect(session.inputDevice.id == newDefault.id)
        #expect(session.inputDevice.fallbackReason == .preferredNotReady)
        session.stopAndRemoveTap()
    }

    @Test("Refreshed preferred mic default remains preferred and persists discovered UID")
    func refreshedPreferredDefaultKeepsPreferredIdentity() throws {
        let initialPreferred = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: false
        )
        let initialDefault = AudioInputDeviceDescriptor(
            id: 20,
            uid: "builtin-uid",
            name: "Mac Microphone",
            inputChannelCount: 1,
            isSystemDefault: true
        )
        let refreshedPreferred = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true
        )
        let provider = MutableInputDeviceProvider(snapshots: [
            [initialPreferred, initialDefault],
            [refreshedPreferred, initialDefault]
        ])
        let candidate = RecordingCandidatePreparer()
        candidate.failuresRemaining = 1
        let preparer = SystemAudioHALPreparer(
            deviceProvider: provider,
            candidatePreparer: candidate
        )

        let session = try preparer.prepare(
            request: ContinuousAudioStartRequest(
                generation: 27,
                timeout: 5,
                transcriptionMode: .standard,
                preferredInputDeviceUID: nil
            ),
            isValid: { true },
            tapHandler: { _, _ in }
        )

        #expect(candidate.calls.map(\.deviceID) == [initialPreferred.id, refreshedPreferred.id])
        #expect(candidate.calls.last?.role == .preferred)
        #expect(candidate.calls.last?.fallbackReason == nil)
        #expect(candidate.calls.last?.shouldPersistUID == true)
        #expect(session.inputDevice.selectionRole == .preferred)
        #expect(session.shouldPersistUID)
        session.stopAndRemoveTap()
    }

    @Test("Candidate preparation requires an installed configuration observer")
    func missingConfigurationObserverRejectsCandidate() {
        let defaultDevice = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: defaultDevice.id,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            )
        )
        backend.isConfigurationObservationInstalled = false
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [defaultDevice]),
            backendFactory: { backend },
            readinessWaiter: ScriptedReadinessWaiter()
        )

        do {
            _ = try preparer.prepare(
                request: Self.request(generation: 28),
                isValid: { true },
                tapHandler: { _, _ in }
            )
            Issue.record("Expected missing configuration observation to reject startup")
        } catch let error as AudioHALPreparationError {
            #expect(error == .engineStartFailed)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(backend.installCount == 0)
        #expect(backend.startCount == 0)
        #expect(backend.cleanupCount == 2)
    }

    @Test("Engine start without a callback cannot publish a session")
    func noCallbackIsNotStartupSuccess() {
        let instaDefault = AudioInputDeviceDescriptor(
            id: 103,
            uid: "insta-uid",
            name: "External USB Mic",
            inputChannelCount: 1,
            isSystemDefault: true,
            nominalSampleRate: 48_000
        )
        let backend = FakeAudioHALInputBackend(
            boundDeviceID: 1_578,
            outputFormat: AudioHALStreamFormatSnapshot(
                AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            )
        )
        let preparer = SystemAudioHALPreparer(
            deviceProvider: StubInputDeviceProvider(devices: [instaDefault]),
            backendFactory: { backend },
            readinessWaiter: ScriptedReadinessWaiter()
        )

        do {
            _ = try preparer.prepare(
                request: Self.request(generation: 3),
                isValid: { true },
                tapHandler: { _, _ in }
            )
            Issue.record("Expected a missing callback to fail startup")
        } catch let error as AudioHALPreparationError {
            #expect(error == .inputStreamNotReady)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(backend.startCount == 2)
        #expect(backend.cleanupCount == 2)
    }

    @Test("Failed preferred preparation exposes no UID persistence and never changes system default")
    func failedPreparationHasNoPersistenceOrGlobalDefaultMutationPath() {
        let candidate = RecordingCandidatePreparer()
        candidate.failingDeviceIDs = [preferred.id, systemDefault.id]
        let provider = StubInputDeviceProvider(devices: [preferred, systemDefault])
        let preparer = SystemAudioHALPreparer(
            deviceProvider: provider,
            candidatePreparer: candidate
        )

        do {
            _ = try preparer.prepare(
                request: Self.request(generation: 2),
                isValid: { true },
                tapHandler: { _, _ in }
            )
            Issue.record("Expected both candidate preparations to fail")
        } catch {
            #expect(candidate.calls.count == 2)
            #expect(candidate.calls.last?.shouldPersistUID == false)
            // The production seam exposes enumeration and per-engine candidate binding only; there
            // is intentionally no API capable of setting CoreAudio's global default input device.
            #expect(provider.devices.first(where: \.isSystemDefault) == systemDefault)
        }
    }

    @Test("Startup timeout keeps the HAL slot poisoned until worker retirement")
    func timeoutDiscardsLateCompletion() {
        var arbiter = AudioHALOperationArbiter()
        let first = AudioHALOperation(id: 1, generation: 1, kind: .start)
        let second = AudioHALOperation(id: 2, generation: 2, kind: .start)

        #expect(arbiter.beginStart(first) == .accepted)
        #expect(arbiter.beginStart(second) == .busy)
        let didAbandon = arbiter.abandon(first)
        #expect(didAbandon)
        #expect(arbiter.beginStart(second) == .workerPoisoned)
        let retirement = arbiter.retire(first)
        #expect(retirement == AudioHALOperationArbiter.RetirementAction.none)
        #expect(arbiter.state == .idle)
        #expect(arbiter.beginStart(second) == .accepted)
    }

    @Test("Only the matching startup operation can publish")
    func generationFence() {
        var arbiter = AudioHALOperationArbiter()
        let current = AudioHALOperation(id: 7, generation: 7, kind: .start)
        let stale = AudioHALOperation(id: 6, generation: 7, kind: .start)

        #expect(arbiter.beginStart(current) == .accepted)
        #expect(arbiter.finishSuccess(stale) == false)
        #expect(arbiter.state == .running(current))
        let didPublish = arbiter.finishSuccess(current)
        #expect(didPublish)
        #expect(arbiter.state == .active(7))
    }

    @Test("Stop requested during restart retires restart before finishing stop")
    func stopWaitsForRestartRetirement() {
        var arbiter = AudioHALOperationArbiter()
        let start = AudioHALOperation(id: 1, generation: 9, kind: .start)
        let restart = AudioHALOperation(id: 2, generation: 9, kind: .restart)
        let stop = AudioHALOperation(id: 3, generation: 9, kind: .stop)

        #expect(arbiter.beginStart(start) == .accepted)
        let didStart = arbiter.finishSuccess(start)
        #expect(didStart)
        #expect(arbiter.beginRestart(restart) == .accepted)
        #expect(arbiter.beginStop(stop) == .waitForCurrentWorker)
        #expect(arbiter.hasQueuedStop(stop))
        #expect(arbiter.retire(restart) == .finishStop(stop))
        #expect(arbiter.state == .idle)
        #expect(arbiter == AudioHALOperationArbiter())
    }

    @Test("Production recorder rejects a new start until late startup cleanup retires")
    func productionLateStartupCleanupPoisonsSlot() async {
        let scheduler = ManualDeadlineScheduler()
        let prepareGate = DispatchSemaphore(value: 0)
        let cleanupGate = DispatchSemaphore(value: 0)
        let lateSession = ControlledHALSession(
            inputDevice: Self.device,
            stopGate: cleanupGate
        )
        let nextSession = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: prepareGate, honorCancellation: false, session: lateSession),
            .init(gate: nil, honorCancellation: true, session: nextSession)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)

        let first = Task { await recorder.startContinuousRecording(request: Self.request(generation: 1)) }
        await waitUntil { preparer.callCount == 1 }
        #expect(scheduler.fireNext())
        #expect(await first.value == .timedOut)

        prepareGate.signal()
        await waitUntil { lateSession.stopCount == 1 }
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 2)) == .workerPoisoned)

        cleanupGate.signal()
        await recorder.waitUntilHALAvailable()
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 2)) == .started(Self.device))
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Configuration change between preparation and publication cannot report started")
    func publicationActivationFailureRejectsStart() async {
        let session = ControlledHALSession(inputDevice: Self.device)
        session.canActivateForPublication = false
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: session)
        ])
        let recorder = AudioRecorder(
            halPreparer: preparer,
            deadlineScheduler: ManualDeadlineScheduler()
        )

        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 12)) == .failed(.invalidInputFormat))
        #expect(session.stopCount == 1)
        #expect(recorder.debugHALState == .idle)
        #expect(recorder.isRecording == false)
    }

    @Test("Production cancel keeps busy until worker retires, then permits restart")
    func productionCancellationRetiresBeforeRestart() async {
        let scheduler = ManualDeadlineScheduler()
        let prepareGate = DispatchSemaphore(value: 0)
        let cancelledSession = ControlledHALSession(inputDevice: Self.device)
        let nextSession = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: prepareGate, honorCancellation: true, session: cancelledSession),
            .init(gate: nil, honorCancellation: true, session: nextSession)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)

        let start = Task { await recorder.startContinuousRecording(request: Self.request(generation: 10)) }
        await waitUntil { preparer.callCount == 1 }
        let cancellation = Task {
            await recorder.cancelPendingStart(generation: 10, timeout: 5)
        }
        await waitUntil {
            if case .retiring = recorder.debugHALState { return true }
            return false
        }
        prepareGate.signal()

        #expect(await start.value == .cancelled)
        #expect(await cancellation.value == .retired)
        #expect(cancelledSession.stopCount == 0)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 11)) == .started(Self.device))
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Production stop returns at deadline and keeps slot poisoned through physical cleanup")
    func productionStopDeadlineRetiresPhysically() async {
        let scheduler = ManualDeadlineScheduler()
        let cleanupGate = DispatchSemaphore(value: 0)
        let firstSession = ControlledHALSession(inputDevice: Self.device, stopGate: cleanupGate)
        let nextSession = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: firstSession),
            .init(gate: nil, honorCancellation: true, session: nextSession)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 20)) == .started(Self.device))

        let stop = Task { await recorder.stopContinuousRecording(timeout: 5) }
        await waitUntil { firstSession.stopCount == 1 }
        #expect(scheduler.fireNext())
        guard case .timedOut(let payload) = await stop.value else {
            Issue.record("Expected stop timeout")
            return
        }
        #expect(payload.remainingAudio == nil)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 21)) == .workerPoisoned)

        cleanupGate.signal()
        await recorder.waitUntilHALAvailable()
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 21)) == .started(Self.device))
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Stop wins against an in-flight restart and suppresses late recovery publication")
    @MainActor
    func productionStopWinsRestartPublishRace() async {
        let scheduler = ManualDeadlineScheduler()
        let restartGate = DispatchSemaphore(value: 0)
        let original = ControlledHALSession(inputDevice: Self.device)
        let candidate = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: restartGate, honorCancellation: false, session: candidate)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 30)) == .started(Self.device))
        var recoveryEvents: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { recoveryEvents.append($0) }

        recorder.debugRequestEngineRestart(generation: 30)
        await waitUntil { preparer.callCount == 2 }
        let stop = Task { await recorder.stopContinuousRecording(timeout: 5) }
        await waitUntil {
            if case .retiring(_, .finishStop(_)) = recorder.debugHALState { return true }
            return false
        }
        restartGate.signal()

        guard case .stopped = await stop.value else {
            Issue.record("Expected queued stop to complete after restart retirement")
            return
        }
        await Task.yield()
        #expect(candidate.stopCount == 1)
        #expect(recoveryEvents == [.recovering(reason: .watchdog)])
        #expect(recorder.debugHALState == .idle)
    }

    @Test("Restart timeout publishes once and late success only retires its candidate")
    @MainActor
    func productionRestartTimeoutIsExactlyOnce() async {
        let scheduler = ManualDeadlineScheduler()
        let restartGate = DispatchSemaphore(value: 0)
        let original = ControlledHALSession(inputDevice: Self.device)
        let candidate = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: restartGate, honorCancellation: false, session: candidate)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 40)) == .started(Self.device))
        var events: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { events.append($0) }

        recorder.debugRequestEngineRestart(generation: 40)
        await waitUntil { preparer.callCount == 2 }
        #expect(scheduler.fireNext())
        await waitUntil { events.count == 2 }
        #expect(events == [
            .recovering(reason: .watchdog),
            .timedOut(reason: .watchdog)
        ])

        restartGate.signal()
        await waitUntil { candidate.stopCount == 1 }
        await Task.yield()
        #expect(events.count == 2)
        #expect(recorder.debugHALState == .recovering(40))
        guard case .stopped = await recorder.stopContinuousRecording(timeout: 5) else {
            Issue.record("Expected detached timeout to remain stoppable")
            return
        }
        #expect(recorder.debugHALState == .idle)
    }

    @Test("Restart timeout before worker entry leaves the active session running")
    @MainActor
    func restartTimeoutBeforeWorkerEntryPreservesActiveSession() async {
        let scheduler = ManualDeadlineScheduler()
        let original = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 45)) == .started(Self.device))
        var events: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { events.append($0) }

        let workerEntered = OneShotResult<Void>()
        let releaseWorker = DispatchSemaphore(value: 0)
        recorder.debugBlockHALQueue(entered: workerEntered, release: releaseWorker)
        await workerEntered.value()

        recorder.debugRequestEngineRestart(generation: 45)
        #expect(scheduler.fireNext())
        await waitUntil { events == [.timedOut(reason: .watchdog)] }

        releaseWorker.signal()
        await recorder.debugDrainHALQueue()

        #expect(preparer.callCount == 1)
        #expect(original.stopCount == 0)
        #expect(recorder.debugHALState == .active(45))

        preparer.emit(
            buffer: Self.audioBuffer(sampleRate: 48_000, frameLength: 4_800, amplitude: 0.2),
            preparationIndex: 0
        )

        guard case .stopped(let payload) = await recorder.stopContinuousRecording(timeout: 5) else {
            Issue.record("Expected preserved active session to remain physically stoppable")
            return
        }
        #expect(payload.remainingAudio?.count == 3_244)
        #expect(original.stopCount == 1)
    }

    @Test("Recovery is published before blocked old-session teardown returns")
    @MainActor
    func recoveryPrecedesBlockedTeardown() async {
        let teardownGate = DispatchSemaphore(value: 0)
        let original = ControlledHALSession(inputDevice: Self.device, stopGate: teardownGate)
        let replacement = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: nil, honorCancellation: true, session: replacement)
        ])
        let recorder = AudioRecorder(
            halPreparer: preparer,
            deadlineScheduler: ManualDeadlineScheduler()
        )
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 451)) == .started(Self.device))
        var events: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { events.append($0) }

        recorder.debugRequestEngineRestart(reason: .configChange, generation: 451)
        await waitUntil { original.stopCount == 1 && !events.isEmpty }

        #expect(events == [.recovering(reason: .configChange)])
        #expect(recorder.activeInputDevice == nil)
        #expect(recorder.debugHALState == .running(
            AudioHALOperation(id: 2, generation: 451, kind: .restart)
        ))

        teardownGate.signal()
        await waitUntil { recorder.debugHALState == .active(451) && events.count == 2 }
        #expect(events.last == .recovered(
            reason: .configChange,
            inputDevice: Self.device,
            shouldPersistUID: false
        ))
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Detached restart failure remains recovering, retryable, and stoppable")
    @MainActor
    func detachedRestartFailureUsesRecoveringState() async {
        let original = ControlledHALSession(inputDevice: Self.device)
        let failedCandidate = ControlledHALSession(inputDevice: Self.device)
        let recoveredCandidate = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(
                gate: nil,
                honorCancellation: true,
                session: failedCandidate,
                error: .inputStreamNotReady
            ),
            .init(gate: nil, honorCancellation: true, session: recoveredCandidate)
        ])
        let recorder = AudioRecorder(
            halPreparer: preparer,
            deadlineScheduler: ManualDeadlineScheduler()
        )
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 47)) == .started(Self.device))
        var events: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { events.append($0) }

        recorder.debugRequestEngineRestart(generation: 47)
        await waitUntil { events.count == 2 }

        #expect(events == [
            .recovering(reason: .watchdog),
            .inputUnavailable(reason: .watchdog, failure: .inputStreamNotReady)
        ])
        #expect(recorder.debugHALState == AudioHALOperationArbiter.State.recovering(47))
        #expect(recorder.activeInputDevice == nil)
        #expect(recorder.isRecording)

        recorder.debugRequestEngineRestart(generation: 47)
        await waitUntil { events.count == 3 }
        #expect(events.last == .recovered(
            reason: .watchdog,
            inputDevice: Self.device,
            shouldPersistUID: false
        ))
        #expect(recorder.debugHALState == AudioHALOperationArbiter.State.active(47))

        guard case .stopped = await recorder.stopContinuousRecording(timeout: 5) else {
            Issue.record("Expected recovered logical session to remain stoppable")
            return
        }
    }

    @Test("Pre-worker retry timeout returns to recovering origin")
    @MainActor
    func recoveringRetryTimeoutPreservesRecoveringState() async {
        let scheduler = ManualDeadlineScheduler()
        let original = ControlledHALSession(inputDevice: Self.device)
        let failedCandidate = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(
                gate: nil,
                honorCancellation: true,
                session: failedCandidate,
                error: .inputStreamNotReady
            )
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 452)) == .started(Self.device))
        var events: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { events.append($0) }

        recorder.debugRequestEngineRestart(generation: 452)
        await waitUntil { recorder.debugHALState == .recovering(452) && events.count == 2 }

        let workerEntered = OneShotResult<Void>()
        let releaseWorker = DispatchSemaphore(value: 0)
        recorder.debugBlockHALQueue(entered: workerEntered, release: releaseWorker)
        await workerEntered.value()
        recorder.debugRequestEngineRestart(generation: 452)
        #expect(scheduler.fireNext())
        await waitUntil { events.last == .timedOut(reason: .watchdog) }

        releaseWorker.signal()
        await recorder.debugDrainHALQueue()

        #expect(preparer.callCount == 2)
        #expect(recorder.debugHALState == .recovering(452))
        #expect(recorder.activeInputDevice == nil)
        guard case .stopped = await recorder.stopContinuousRecording(timeout: 5) else {
            Issue.record("Expected recovering session to remain stoppable after retry timeout")
            return
        }
    }

    @Test("Late configuration notification from retired physical session is ignored")
    @MainActor
    func retiredPhysicalSessionCannotRestartReplacement() async {
        let original = ControlledHALSession(inputDevice: Self.device)
        let replacement = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: nil, honorCancellation: true, session: replacement)
        ])
        let recorder = AudioRecorder(
            halPreparer: preparer,
            deadlineScheduler: ManualDeadlineScheduler()
        )
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 48)) == .started(Self.device))

        recorder.debugRequestEngineRestart(reason: .configChange, generation: 48)
        await waitUntil { recorder.debugHALState == .active(48) && preparer.callCount == 2 }
        original.triggerRetiredConfigurationChange()
        await recorder.debugDrainHALQueue()

        #expect(preparer.callCount == 2)
        #expect(recorder.debugHALState == .active(48))
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Rate-tagged assembly preserves arbitrary 4096-frame callback boundaries")
    func rateTaggedAssemblyPreservesCallbackBoundaries() throws {
        let sourceRate = 44_100.0
        let joinedSource = Self.sinePCM(
            sampleRate: sourceRate,
            frequency: 997,
            frameCount: 8_192
        )
        let splitOffset = 4_096 * MemoryLayout<Int16>.stride
        let first = Data(joinedSource.prefix(splitOffset))
        let second = Data(joinedSource.suffix(from: splitOffset))
        let split = try #require(AudioRateTaggedPCMAssembler.assemble([
            AudioRateTaggedPCMChunk(pcmData: first, sampleRate: sourceRate, streamID: 1),
            AudioRateTaggedPCMChunk(pcmData: second, sampleRate: sourceRate, streamID: 1)
        ], targetSampleRate: 16_000))
        let oneShot = try #require(AudioRateTaggedPCMAssembler.assemble([
            AudioRateTaggedPCMChunk(pcmData: joinedSource, sampleRate: sourceRate, streamID: 1)
        ], targetSampleRate: 16_000))

        #expect(split == oneShot)
        let actualFrames = split.count / MemoryLayout<Int16>.stride
        let expectedFrames = Double(8_192) * 16_000 / sourceRate
        #expect(abs(Double(actualFrames) - expectedFrames) <= 1.0)
    }

    @Test("Rate-tagged assembly filters frequencies above destination Nyquist")
    func rateTaggedAssemblyUsesBandLimitedConversion() throws {
        let frameCount = 4_096 * 4
        let low = try #require(AudioRateTaggedPCMAssembler.assemble([
            AudioRateTaggedPCMChunk(
                pcmData: Self.sinePCM(sampleRate: 48_000, frequency: 1_000, frameCount: frameCount),
                sampleRate: 48_000,
                streamID: 1
            )
        ], targetSampleRate: 16_000))
        let aboveNyquist = try #require(AudioRateTaggedPCMAssembler.assemble([
            AudioRateTaggedPCMChunk(
                pcmData: Self.sinePCM(sampleRate: 48_000, frequency: 12_000, frameCount: frameCount),
                sampleRate: 48_000,
                streamID: 1
            )
        ], targetSampleRate: 16_000))

        #expect(Self.pcmRMS(aboveNyquist) < Self.pcmRMS(low) * 0.2)
    }

    @Test("Restart preserves exact 44.1 and 48 kHz chunk rates at stop assembly")
    @MainActor
    func restartKeepsCanonicalPCMRate() async {
        let original = ControlledHALSession(inputDevice: Self.device)
        let replacement = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: nil, honorCancellation: true, session: replacement)
        ])
        let recorder = AudioRecorder(
            halPreparer: preparer,
            deadlineScheduler: ManualDeadlineScheduler()
        )
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 49)) == .started(Self.device))
        preparer.emit(
            buffer: Self.audioBuffer(sampleRate: 44_100, frameLength: 4_096, amplitude: 0.2),
            preparationIndex: 0
        )

        recorder.debugRequestEngineRestart(generation: 49)
        await waitUntil { recorder.debugHALState == .active(49) && preparer.callCount == 2 }
        preparer.emit(
            buffer: Self.audioBuffer(sampleRate: 48_000, frameLength: 4_096, amplitude: 0.2),
            preparationIndex: 1
        )

        guard case .stopped(let payload) = await recorder.stopContinuousRecording(timeout: 5) else {
            Issue.record("Expected canonical-rate stop payload")
            return
        }
        let wav = payload.remainingAudio
        let actualFrames = ((wav?.count ?? 44) - 44) / MemoryLayout<Int16>.stride
        let expectedFrames = (4_096.0 * 16_000 / 44_100) + (4_096.0 * 16_000 / 48_000)
        #expect(abs(Double(actualFrames) - expectedFrames) <= 2.0)
    }

    @Test("A queued stop after pre-worker restart timeout still performs physical cleanup")
    @MainActor
    func queuedStopAfterPreWorkerRestartTimeoutStopsActiveSession() async {
        let scheduler = ManualDeadlineScheduler()
        let original = ControlledHALSession(inputDevice: Self.device)
        let preparer = ControlledHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 46)) == .started(Self.device))

        let workerEntered = OneShotResult<Void>()
        let releaseWorker = DispatchSemaphore(value: 0)
        recorder.debugBlockHALQueue(entered: workerEntered, release: releaseWorker)
        await workerEntered.value()

        recorder.debugRequestEngineRestart(generation: 46)
        #expect(scheduler.fireNext())
        let stop = Task { await recorder.stopContinuousRecording(timeout: 5) }
        await waitUntil {
            if case .retiring(_, .finishStop(_)) = recorder.debugHALState { return true }
            return false
        }

        releaseWorker.signal()
        guard case .stopped = await stop.value else {
            Issue.record("Expected queued stop to finish after physical cleanup")
            return
        }

        #expect(preparer.callCount == 1)
        #expect(original.stopCount == 1)
        #expect(recorder.debugHALState == .idle)
    }

    @Test("Restart releases the old session on the HAL worker and publishes only value snapshots")
    @MainActor
    func restartReleasesOldSessionOffMain() async {
        let scheduler = ManualDeadlineScheduler()
        let probe = DeinitProbe()
        let candidate = ControlledHALSession(
            inputDevice: Self.device,
            shouldPersistUID: true
        )
        let preparer = ControlledHALPreparer(steps: [
            .init(
                gate: nil,
                honorCancellation: true,
                session: ControlledHALSession(
                    inputDevice: Self.device,
                    onDeinit: { probe.record() }
                )
            ),
            .init(gate: nil, honorCancellation: true, session: candidate)
        ])
        let recorder = AudioRecorder(halPreparer: preparer, deadlineScheduler: scheduler)
        #expect(await recorder.startContinuousRecording(request: Self.request(generation: 50)) == .started(Self.device))
        var events: [AudioEngineRecoveryEvent] = []
        recorder.onEngineRecoveryEvent = { events.append($0) }

        recorder.debugRequestEngineRestart(reason: .configChange, generation: 50)
        await waitUntil { events.count == 2 && probe.wasMainThread != nil }

        #expect(probe.wasMainThread == false)
        #expect(events == [
            .recovering(reason: .configChange),
            .recovered(reason: .configChange, inputDevice: Self.device, shouldPersistUID: true)
        ])
        _ = await recorder.stopContinuousRecording(timeout: 5)
    }

    @Test("Meeting microphone start and stop stay off the main thread")
    @MainActor
    func meetingMicrophoneHALRunsOffMain() async {
        let scheduler = ManualDeadlineScheduler()
        let session = ControlledMeetingHALSession()
        let preparer = ControlledMeetingHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: session)
        ])
        let controller = MeetingMicrophoneHALController(
            preparer: preparer,
            deadlineScheduler: scheduler
        )

        #expect(await controller.start(generation: 1, timeout: 5, tapHandler: { _, _ in }) == .started)
        #expect(preparer.prepareWasMainThread == false)
        #expect(await controller.stop(generation: 1, timeout: 5) == .stopped)
        #expect(session.stopWasMainThread == false)
    }

    @Test("Meeting microphone rebuild and conversion reset stay on the HAL worker")
    @MainActor
    func meetingMicrophoneRestartRunsOffMain() async {
        let scheduler = ManualDeadlineScheduler()
        let original = ControlledMeetingHALSession()
        let replacement = ControlledMeetingHALSession()
        let restartPreparationProbe = DeinitProbe()
        let preparer = ControlledMeetingHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: nil, honorCancellation: true, session: replacement)
        ])
        let controller = MeetingMicrophoneHALController(
            preparer: preparer,
            deadlineScheduler: scheduler
        )

        #expect(await controller.start(
            generation: 3,
            timeout: 5,
            beforeRestart: { restartPreparationProbe.record() },
            tapHandler: { _, _ in }
        ) == .started)
        #expect(await controller.restart(generation: 3, timeout: 5) == .restarted)

        #expect(original.stopCount == 1)
        #expect(original.stopWasMainThread == false)
        #expect(restartPreparationProbe.wasMainThread == false)
        #expect(preparer.callCount == 2)
        #expect(await controller.stop(generation: 3, timeout: 5) == .stopped)
        #expect(replacement.stopWasMainThread == false)
    }

    @Test("Meeting startup timeout poisons the slot until late cleanup retires")
    func meetingStartupTimeoutRetiresBeforeReuse() async {
        let scheduler = ManualDeadlineScheduler()
        let prepareGate = DispatchSemaphore(value: 0)
        let cleanupGate = DispatchSemaphore(value: 0)
        let lateSession = ControlledMeetingHALSession(stopGate: cleanupGate)
        let nextSession = ControlledMeetingHALSession()
        let preparer = ControlledMeetingHALPreparer(steps: [
            .init(gate: prepareGate, honorCancellation: false, session: lateSession),
            .init(gate: nil, honorCancellation: true, session: nextSession)
        ])
        let controller = MeetingMicrophoneHALController(
            preparer: preparer,
            deadlineScheduler: scheduler
        )

        let first = Task {
            await controller.start(generation: 1, timeout: 5, tapHandler: { _, _ in })
        }
        await waitUntil { preparer.callCount == 1 }
        #expect(scheduler.fireNext())
        #expect(await first.value == .timedOut)

        prepareGate.signal()
        await waitUntil { lateSession.stopCount == 1 }
        #expect(await controller.start(generation: 2, timeout: 5, tapHandler: { _, _ in }) == .workerPoisoned)

        cleanupGate.signal()
        await controller.waitUntilAvailable()
        #expect(await controller.start(generation: 2, timeout: 5, tapHandler: { _, _ in }) == .started)
        #expect(await controller.stop(generation: 2, timeout: 5) == .stopped)
    }

    @Test("Meeting restart timeout before worker begins preserves the active microphone")
    func meetingRestartTimeoutBeforeWorkerPreservesActiveSession() async {
        let scheduler = ManualDeadlineScheduler()
        let session = ControlledMeetingHALSession()
        let unusedReplacement = ControlledMeetingHALSession()
        let preparer = ControlledMeetingHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: session),
            .init(gate: nil, honorCancellation: true, session: unusedReplacement)
        ])
        let controller = MeetingMicrophoneHALController(
            preparer: preparer,
            deadlineScheduler: scheduler
        )
        #expect(await controller.start(generation: 7, timeout: 5, tapHandler: { _, _ in }) == .started)

        let workerEntered = OneShotResult<Void>()
        let workerRelease = DispatchSemaphore(value: 0)
        controller.debugBlockWorker(entered: workerEntered, release: workerRelease)
        await workerEntered.value()
        let restart = Task { await controller.restart(generation: 7, timeout: 5) }
        await waitUntil {
            if case .running(let operation) = controller.debugState {
                return operation.kind == .restart
            }
            return false
        }
        #expect(scheduler.fireNext())
        #expect(await restart.value == .timedOutPreservingActiveSession)
        #expect(session.stopCount == 0)

        workerRelease.signal()
        await controller.debugDrainWorker()
        #expect(controller.debugState == .active(7))
        #expect(session.stopCount == 0)
        #expect(preparer.callCount == 1)

        #expect(await controller.stop(generation: 7, timeout: 5) == .stopped)
        #expect(session.stopCount == 1)
    }

    @Test("Meeting restart timeout after old session stops retires unavailable")
    func meetingRestartTimeoutDuringReplacementDoesNotPublishFakeActiveSession() async {
        let scheduler = ManualDeadlineScheduler()
        let replacementGate = DispatchSemaphore(value: 0)
        let original = ControlledMeetingHALSession()
        let lateReplacement = ControlledMeetingHALSession()
        let preparer = ControlledMeetingHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: original),
            .init(gate: replacementGate, honorCancellation: false, session: lateReplacement)
        ])
        let controller = MeetingMicrophoneHALController(
            preparer: preparer,
            deadlineScheduler: scheduler
        )
        #expect(await controller.start(generation: 9, timeout: 5, tapHandler: { _, _ in }) == .started)

        let restart = Task { await controller.restart(generation: 9, timeout: 5) }
        await waitUntil { original.stopCount == 1 && preparer.callCount == 2 }
        #expect(scheduler.fireNext())
        #expect(await restart.value == .timedOutMicrophoneUnavailable)
        #expect(await controller.start(generation: 10, timeout: 5, tapHandler: { _, _ in }) == .workerPoisoned)

        replacementGate.signal()
        await waitUntil { lateReplacement.stopCount == 1 }
        await controller.waitUntilAvailable()
        #expect(controller.debugState == .idle)
        #expect(original.stopCount == 1)
    }

    @Test("Meeting stop timeout returns while physical cleanup keeps the slot poisoned")
    func meetingStopTimeoutPreservesRetirement() async {
        let scheduler = ManualDeadlineScheduler()
        let stopGate = DispatchSemaphore(value: 0)
        let session = ControlledMeetingHALSession(stopGate: stopGate)
        let preparer = ControlledMeetingHALPreparer(steps: [
            .init(gate: nil, honorCancellation: true, session: session)
        ])
        let controller = MeetingMicrophoneHALController(
            preparer: preparer,
            deadlineScheduler: scheduler
        )
        #expect(await controller.start(generation: 11, timeout: 5, tapHandler: { _, _ in }) == .started)

        let stop = Task { await controller.stop(generation: 11, timeout: 5) }
        await waitUntil { session.stopCount == 1 }
        #expect(scheduler.fireNext())
        #expect(await stop.value == .timedOut)
        #expect(await controller.start(generation: 12, timeout: 5, tapHandler: { _, _ in }) == .workerPoisoned)

        stopGate.signal()
        await controller.waitUntilAvailable()
        #expect(controller.debugState == .idle)
    }

    @Test("Bounded timeout returns without awaiting a non-cooperative loser")
    @MainActor
    func boundedTimeoutDoesNotAwaitLoser() async {
        let scheduler = ManualDeadlineScheduler()
        let operationResult = OneShotResult<Int>()
        let raced = Task { @MainActor in
            try await AppState.withBoundedTimeout(
                seconds: 5,
                deadlineScheduler: scheduler
            ) {
                await operationResult.value()
            }
        }

        await Task.yield()
        #expect(scheduler.fireNext())
        do {
            _ = try await raced.value
            Issue.record("Expected bounded timeout")
        } catch is AppState.BoundedTimeoutError {
            // Expected: the waiting task returned even though the operation has not completed.
        } catch {
            Issue.record("Unexpected timeout error: \(error)")
        }
        operationResult.resolve(42)
    }

    @Test("Invalidated session token suppresses queued hybrid keystrokes")
    func invalidatedSessionSuppressesHybridKeystrokes() {
        let token = DictationSessionToken(id: 1)
        let base = RecordingKeystrokeSink()
        let sink = SessionBoundProvisionalKeystrokeSink(sessionToken: token, base: base)

        sink.type("current")
        token.invalidate()
        sink.backspace(7)
        sink.type("stale")

        #expect(base.typed == ["current"])
        #expect(base.backspaces.isEmpty)
    }

    @Test("Stale operation completion cannot clear a replacement session slot")
    func staleOperationCannotReleaseReplacementSlot() {
        let slot = DictationOperationSlot()
        let firstSession = DictationSessionToken(id: 1)
        let stale = DictationWorkToken(id: 10, sessionToken: firstSession)
        #expect(slot.begin(stale))

        slot.reset()
        let secondSession = DictationSessionToken(id: 2)
        let replacement = DictationWorkToken(id: 11, sessionToken: secondSession)
        #expect(slot.begin(replacement))

        slot.finishIfOwned(stale)
        #expect(slot.owns(replacement))
        #expect(slot.isOccupied)
    }

    @Test("Insertion generation barrier drains entered work and rejects late stale work")
    func insertionGenerationBarrierClosesCheckThenActRace() async {
        let executor = DictationInsertionExecutor()
        let firstGeneration = await executor.advanceGeneration()
        let entered = OneShotResult<Void>()
        let release = DispatchSemaphore(value: 0)
        let oldAction = Task {
            await executor.perform(generation: firstGeneration, isValid: { true }) {
                entered.resolve(())
                release.wait()
            }
        }
        await entered.value()

        let nextGeneration = OneShotResult<UInt64>()
        Task {
            nextGeneration.resolve(await executor.advanceGeneration())
        }
        release.signal()
        #expect((await oldAction.value).executed)
        let secondGeneration = await nextGeneration.value()

        let staleRan = LockedFlag()
        let staleAccepted = await executor.perform(generation: firstGeneration, isValid: { true }) {
            staleRan.set()
        }
        let currentRan = LockedFlag()
        let currentAccepted = await executor.perform(generation: secondGeneration, isValid: { true }) {
            currentRan.set()
        }

        #expect(staleAccepted.accepted == false)
        #expect(staleRan.value == false)
        #expect(currentAccepted.executed)
        #expect(currentRan.value)
    }

    @Test("Hybrid correction completes type after invalidation and barrier waits for the full edit")
    @MainActor
    func hybridCorrectionIsAtomicAfterQueueEntrance() async {
        let executor = DictationInsertionExecutor()
        let generation = await executor.advanceGeneration()
        let token = DictationSessionToken(id: 44)
        let typeEntered = OneShotResult<Void>()
        let typeRelease = DispatchSemaphore(value: 0)
        let base = BlockingCorrectionSink(
            token: token,
            typeEntered: typeEntered,
            typeRelease: typeRelease
        )
        let sink = SessionBoundProvisionalKeystrokeSink(
            sessionToken: token,
            base: base,
            isExecutionCurrent: { executor.isCurrentOnQueue(generation) }
        )
        let controller = ProvisionalTextController(insertionQueue: executor.queue, sink: sink)
        controller.updateProvisional(to: "abc")
        await executor.drain()

        base.armBlockingCorrection()
        controller.updateProvisional(to: "ax")
        await typeEntered.value()
        #expect(token.isValid == false)

        let barrierCompleted = LockedFlag()
        let barrier = Task {
            _ = await executor.advanceGeneration()
            barrierCompleted.set()
        }
        for _ in 0..<100 { await Task.yield() }
        #expect(barrierCompleted.value == false)

        typeRelease.signal()
        await barrier.value
        #expect(base.backspaces == [2])
        #expect(base.typed == ["abc", "x"])
        #expect(barrierCompleted.value)
    }

    private static let device = ActiveInputDevice(
        id: 99,
        uid: "controlled-input",
        name: "Controlled Microphone",
        selectionRole: .preferred,
        fallbackReason: nil
    )
}
