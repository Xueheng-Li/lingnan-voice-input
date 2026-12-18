import Foundation
import Testing
@testable import Voice2Text

// MARK: - Round-1 P0 丢尾 regression guard
//
// The standard-mode segment scheduler used to `currentPolishTask?.cancel()` the previous in-flight
// transcription whenever a new segment arrived, and `cancel()` it again at stop. Under the cloud WS
// backend (default ON) the per-segment handshake is slow enough that the previous segment was often
// still in flight, so the cancel surfaced as `CancellationError → ledger.markDiscarded` and the whole
// segment's audio + text was lost (故障 B 丢尾).
//
// The fix mirrors the realtime branch verbatim: each new segment captures the previous task and
// `await prev.result` before starting, and stop drains (bounded) instead of cancelling. There is no
// new state machine — it's the same `previousTask` serial chain.
//
// These tests model that exact Swift-concurrency pattern (independently of AppState's AVAudioEngine /
// UI coupling, which can't run headless) and assert the two invariants the regression violated:
//   1. EVERY enqueued segment runs to completion — none is cancelled/dropped.
//   2. Segments complete in FIFO order (insertion-queue ordering is preserved).

/// Minimal stand-in for the standard/realtime serial-await scheduler in `Voice2TextApp.swift`
/// (`onSegmentReady` → `let previousTask = currentPolishTask; currentPolishTask = Task { await prev... }`).
/// `process` represents `transcribeAndInsert`; it records the segment id in completion order.
private actor SerialSegmentScheduler {
    private(set) var completedOrder: [Int] = []
    private(set) var cancelledCount = 0
    private var currentTask: Task<Void, Never>?

    /// Mirrors the fixed standard/realtime `onSegmentReady`: chain on the previous task, never cancel it.
    func enqueue(_ id: Int, work: @escaping @Sendable () async -> Void) {
        let previousTask = currentTask
        currentTask = Task { [weak self] in
            if let previousTask {
                _ = await previousTask.result
            }
            guard !Task.isCancelled else {
                await self?.noteCancelled()
                return
            }
            await work()
            await self?.noteCompleted(id)
        }
    }

    /// Mirrors the fixed standard/realtime stop: await (do NOT cancel) the in-flight chain.
    func drainAtStop() async {
        let prev = currentTask
        currentTask = nil
        if let prev {
            await prev.value
        }
    }

    private func noteCompleted(_ id: Int) { completedOrder.append(id) }
    private func noteCancelled() { cancelledCount += 1 }
}

@Suite("Standard segment serialization (P0 丢尾 guard)")
struct StandardSegmentSerializationTests {

    @Test("Every in-flight segment runs — none is cancelled/dropped")
    func noSegmentDropped() async {
        let scheduler = SerialSegmentScheduler()
        // Segment 0 is slow (simulates a still-in-flight cloud WS handshake); segments 1 & 2 arrive
        // while it is running. Under the OLD cancel-drop behaviour, segments 0/1 would be cancelled.
        await scheduler.enqueue(0) { try? await Task.sleep(nanoseconds: 30_000_000) }
        await scheduler.enqueue(1) { try? await Task.sleep(nanoseconds: 5_000_000) }
        await scheduler.enqueue(2) { }

        await scheduler.drainAtStop()

        let completed = await scheduler.completedOrder
        let cancelled = await scheduler.cancelledCount
        #expect(completed.count == 3)          // all three landed
        #expect(cancelled == 0)                // nothing was discarded
        #expect(Set(completed) == Set([0, 1, 2]))
    }

    @Test("Segments complete in FIFO order (insertion-queue ordering preserved)")
    func fifoOrdering() async {
        let scheduler = SerialSegmentScheduler()
        // Earlier segments are deliberately slower than later ones; serial await must still serialize
        // them in arrival order rather than completion-speed order.
        await scheduler.enqueue(0) { try? await Task.sleep(nanoseconds: 40_000_000) }
        await scheduler.enqueue(1) { try? await Task.sleep(nanoseconds: 20_000_000) }
        await scheduler.enqueue(2) { try? await Task.sleep(nanoseconds: 1_000_000) }
        await scheduler.enqueue(3) { }

        await scheduler.drainAtStop()

        let completed = await scheduler.completedOrder
        #expect(completed == [0, 1, 2, 3])
    }

    @Test("Stop drains the recording-period in-flight tail segment instead of cancelling it")
    func stopDrainsTailSegment() async {
        let scheduler = SerialSegmentScheduler()
        // A tail segment is still mid-flight when stop fires; drainAtStop must let it finish.
        await scheduler.enqueue(0) { }
        await scheduler.enqueue(1) { try? await Task.sleep(nanoseconds: 25_000_000) }  // the in-flight tail

        await scheduler.drainAtStop()  // mirrors stopListening's bounded await (not cancel)

        let completed = await scheduler.completedOrder
        let cancelled = await scheduler.cancelledCount
        #expect(completed.contains(1))         // tail segment survived stop
        #expect(cancelled == 0)
    }

    // Anti-regression: demonstrates that the OLD cancel-drop pattern would have lost segments, locking
    // in WHY the fix is required. If someone reintroduces `cancel()` into the standard scheduler, the
    // production path regresses to this lossy behaviour.
    @Test("Cancel-drop pattern (the old bug) loses in-flight segments")
    func cancelDropPatternLosesSegments() async {
        actor CancelDropScheduler {
            private(set) var completed: [Int] = []
            private(set) var cancelled = 0
            private var current: Task<Void, Never>?

            func enqueue(_ id: Int, work: @escaping @Sendable () async -> Void) {
                current?.cancel()  // the old standard behaviour
                current = Task { [weak self] in
                    await work()
                    if Task.isCancelled { await self?.note(cancelled: true); return }
                    await self?.note(id: id)
                }
            }
            func drain() async { let c = current; current = nil; await c?.value }
            private func note(id: Int) { completed.append(id) }
            private func note(cancelled: Bool) { self.cancelled += 1 }
        }

        let s = CancelDropScheduler()
        await s.enqueue(0) { try? await Task.sleep(nanoseconds: 30_000_000) }  // cancelled by seg 1
        await s.enqueue(1) { try? await Task.sleep(nanoseconds: 30_000_000) }  // cancelled by seg 2
        await s.enqueue(2) { }
        await s.drain()

        let completed = await s.completed
        // Old behaviour: at least one earlier segment is lost (not all three survive).
        #expect(completed.count < 3)
    }
}
