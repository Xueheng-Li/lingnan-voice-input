import Foundation

/// Round 4 (T1): per-segment transcription success ledger. A pure @MainActor state machine that
/// tracks every transcription attempt across all three routes (standard / realtime / hybrid Layer B
/// commit) so the menu diagnostic line, the "有声音却无转写" supervisor (T4), and failover (T3) can
/// reason about whether we are actually getting text out. This is a READ-ONLY overlay on the existing
/// insertion path — it never inserts or backspaces; it only counts.
///
/// Threading: all state is main-thread read/write (no lock, no actor — matches the R1/R2 model). The
/// watchdog tick and UI read the immutable `snapshot`.

/// Which route produced a ledger segment. Counts are merged for the user (they don't care which path),
/// but the route is kept for diagnostics / future use.
enum LedgerRoute: Equatable {
    case standard
    case realtime
    case hybridCommit
}

/// Lifecycle of a single transcription segment. Value type — transitions are unit-testable.
enum LedgerSegmentState: Equatable {
    case captured                                  // audio captured, not yet sent
    case sent                                      // sent to ASR, awaiting result
    case success(chars: Int)                       // returned non-empty text and inserted
    case failed(reason: String, retryable: Bool)   // ASR / network error
    case empty                                     // ASR returned but produced no text / hallucination
    case discarded                                 // stale retry: accounted but NOT re-inserted (T2 staleness)
    /// P3 (D5): ASR succeeded but the insertion was withheld (the frontmost app changed since the segment
    /// was bound, or Secure Input is on). The text went to the fallback card + session clipboard buffer,
    /// never to the cursor — so it is NOT a success, but the link is healthy.
    case withheld(chars: Int)

    /// Legal transitions (pure, unit-testable). `captured → sent`; `sent → success|failed|empty`;
    /// `failed(retryable) → sent` (a retry attempt); `failed → discarded` (expired / exhausted); all
    /// else illegal.
    static func canTransition(from: LedgerSegmentState, to: LedgerSegmentState) -> Bool {
        switch (from, to) {
        case (.captured, .sent):
            return true
        case (.sent, .success), (.sent, .failed), (.sent, .empty), (.sent, .withheld):
            return true
        case (.failed(_, let retryable), .sent):
            return retryable
        case (.failed, .discarded):
            return true
        case (.sent, .discarded):
            // A sent segment can be force-discarded on stale/stop wind-down.
            return true
        case (.captured, .discarded):
            // P2: a cancel can discard a segment opened but never sent.
            return true
        default:
            return false
        }
    }
}

struct LedgerSegment: Identifiable, Equatable {
    let id: UInt64
    let route: LedgerRoute
    let createdAt: TimeInterval
    var state: LedgerSegmentState
    var attempts: Int                              // total send attempts (incl. first)
    var lastAttemptAt: TimeInterval
}

/// Immutable snapshot exposed to the UI / watchdog. `recentSuccessAt` drives the T4 stall window.
struct LedgerSnapshot: Equatable {
    let success: Int
    let successfulCharacters: Int
    let failed: Int
    let empty: Int
    let inFlight: Int
    let retrying: Int
    let recentSuccessAt: TimeInterval
    var withheld: Int = 0
    var discarded: Int = 0
}

@MainActor
final class TranscriptionLedger {
    private var segments: [UInt64: LedgerSegment] = [:]
    private var nextId: UInt64 = 0

    private(set) var successCount = 0
    private(set) var failedCount = 0          // terminal failed (retries exhausted) — NOT retryable-pending
    private(set) var emptyCount = 0
    private(set) var inFlightCount = 0        // sent state
    private(set) var retryingCount = 0        // failed(retryable:true) currently awaiting/queued for retry
    private(set) var discardedCount = 0
    private(set) var withheldCount = 0
    private(set) var recentSuccessAt: TimeInterval = 0

    /// Total non-discarded segments that ever reached a terminal "we tried" state — used as the
    /// "已转写 N 段" denominator (success + empty + terminal-failed + retrying).
    var transcribedSegmentCount: Int {
        successCount + emptyCount + failedCount + retryingCount + withheldCount
    }

    /// Any segment was opened this session (D9: a hold-to-talk chord no longer cancels after this).
    var hasSegments: Bool { !segments.isEmpty }

    var snapshot: LedgerSnapshot {
        LedgerSnapshot(
            success: successCount,
            successfulCharacters: segments.values.reduce(into: 0) { total, segment in
                if case .success(let chars) = segment.state {
                    total += chars
                }
            },
            failed: failedCount,
            empty: emptyCount,
            inFlight: inFlightCount,
            retrying: retryingCount,
            recentSuccessAt: recentSuccessAt,
            withheld: withheldCount,
            discarded: discardedCount
        )
    }

    /// Allocate a new segment (`.captured`) and return its id.
    @discardableResult
    func openSegment(route: LedgerRoute, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UInt64 {
        let id = nextId
        nextId &+= 1
        segments[id] = LedgerSegment(
            id: id,
            route: route,
            createdAt: now,
            state: .captured,
            attempts: 0,
            lastAttemptAt: now
        )
        return id
    }

    /// captured → sent (also used to re-send a failed(retryable) segment on retry).
    func markSent(_ id: UInt64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var seg = segments[id] else { return }
        // Re-sending a retryable failure: drop it out of the retrying tally before re-entering flight.
        if case .failed(_, let retryable) = seg.state, retryable {
            retryingCount = max(0, retryingCount - 1)
        }
        guard LedgerSegmentState.canTransition(from: seg.state, to: .sent) else { return }
        seg.state = .sent
        seg.attempts += 1
        seg.lastAttemptAt = now
        segments[id] = seg
        inFlightCount += 1
    }

    func markSuccess(_ id: UInt64, chars: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var seg = segments[id] else { return }
        let target = LedgerSegmentState.success(chars: chars)
        guard LedgerSegmentState.canTransition(from: seg.state, to: target) else { return }
        leaveState(seg.state)
        seg.state = target
        segments[id] = seg
        successCount += 1
        recentSuccessAt = now
    }

    /// Streaming insertion commits one token at a time. Once the segment is successful, keep its
    /// character count synchronized with the text that has actually reached the insertion target.
    func updateSuccessCharacterCount(_ id: UInt64, chars: Int) {
        guard var seg = segments[id], case .success = seg.state else { return }
        seg.state = .success(chars: chars)
        segments[id] = seg
    }

    /// `refreshesLinkHealth == true` is used only when the ASR returned speech that the disfluency filter
    /// removed entirely (e.g. 「呃。」): the link is demonstrably healthy, so `recentSuccessAt` is refreshed
    /// to keep the T4 stall supervisor from blaming the link while the user only says fillers. The
    /// default (`false`) keeps the original behaviour for plain ASR-empty / hallucination results.
    func markEmpty(
        _ id: UInt64,
        refreshesLinkHealth: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard var seg = segments[id] else { return }
        guard LedgerSegmentState.canTransition(from: seg.state, to: .empty) else { return }
        leaveState(seg.state)
        seg.state = .empty
        segments[id] = seg
        emptyCount += 1
        if refreshesLinkHealth {
            recentSuccessAt = now
        }
    }

    /// Mark a failure. `retryable == true` parks it in the retrying tally (a retry is queued by AppState);
    /// `retryable == false` is terminal and bumps `failedCount`.
    func markFailed(_ id: UInt64, reason: String, retryable: Bool) {
        guard var seg = segments[id] else { return }
        let target = LedgerSegmentState.failed(reason: reason, retryable: retryable)
        guard LedgerSegmentState.canTransition(from: seg.state, to: target) else { return }
        leaveState(seg.state)
        seg.state = target
        segments[id] = seg
        if retryable {
            retryingCount += 1
        } else {
            failedCount += 1
        }
    }

    /// Stale retry that won't be re-inserted (accounted only). Drops out of the retrying tally.
    func markDiscarded(_ id: UInt64) {
        guard var seg = segments[id] else { return }
        guard LedgerSegmentState.canTransition(from: seg.state, to: .discarded) else { return }
        leaveState(seg.state)
        seg.state = .discarded
        segments[id] = seg
        discardedCount += 1
    }

    /// P3 (D5): the ASR result was withheld from the cursor (target changed / Secure Input). Not a
    /// success (no `successCount`), but the link is demonstrably healthy, so `recentSuccessAt` is
    /// refreshed — T4 must not report 「转写连不上」 for text that merely went to the fallback card.
    func markWithheld(_ id: UInt64, chars: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var seg = segments[id] else { return }
        let target = LedgerSegmentState.withheld(chars: chars)
        guard LedgerSegmentState.canTransition(from: seg.state, to: target) else { return }
        leaveState(seg.state)
        seg.state = target
        segments[id] = seg
        withheldCount += 1
        recentSuccessAt = now
    }

    /// P2 cancel: every segment that has not reached a terminal outcome — `captured`, `sent`,
    /// `failed(retryable: true)` — becomes `discarded`. `success` / `empty` / `withheld` /
    /// `failed(terminal)` are untouched. Must run AFTER the insertion barrier (an admitted transaction
    /// may still mark its segment successful). Returns the number of segments discarded.
    @discardableResult
    func discardOutstanding() -> Int {
        var count = 0
        for (id, seg) in segments {
            let outstanding: Bool
            switch seg.state {
            case .captured, .sent: outstanding = true
            case .failed(_, let retryable): outstanding = retryable
            default: outstanding = false
            }
            guard outstanding else { continue }
            leaveState(seg.state)
            var updated = seg
            updated.state = .discarded
            segments[id] = updated
            discardedCount += 1
            count += 1
        }
        return count
    }

    /// Clear all per-session state (called from every session-reset point).
    func resetSession() {
        segments.removeAll()
        nextId = 0
        successCount = 0
        failedCount = 0
        emptyCount = 0
        inFlightCount = 0
        retryingCount = 0
        discardedCount = 0
        withheldCount = 0
        recentSuccessAt = 0
    }

    /// Decrement the tally a segment is leaving, so re-entry into a new state doesn't double-count.
    private func leaveState(_ state: LedgerSegmentState) {
        switch state {
        case .sent:
            inFlightCount = max(0, inFlightCount - 1)
        case .failed(_, let retryable):
            if retryable { retryingCount = max(0, retryingCount - 1) }
            else { failedCount = max(0, failedCount - 1) }
        case .success:
            successCount = max(0, successCount - 1)
        case .empty:
            emptyCount = max(0, emptyCount - 1)
        case .withheld:
            withheldCount = max(0, withheldCount - 1)
        case .captured, .discarded:
            break
        }
    }
}
