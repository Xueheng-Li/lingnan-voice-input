import Cocoa
import Carbon.HIToolbox

/// The minimal "common-prefix" edit that rewrites one provisional hypothesis into the next.
/// `backspaces` is counted in graphemes (Swift `Character`); `inserted` is what to type afterwards.
struct ProvisionalEdit: Equatable {
    let backspaces: Int          // number of grapheme clusters to delete from the tail
    let inserted: String         // text to type after the backspaces
    let resultingProvisional: String

    var isNoOp: Bool { backspaces == 0 && inserted.isEmpty }
}

/// Keyboard IO backend for the provisional text controller. Production uses a CGEvent-backed sink;
/// tests inject a recording double. Round 3's Electron downgrade = inject a commit-only / no-backspace
/// sink implementation, with no change to controller logic.
protocol ProvisionalKeystrokeSink: AnyObject {
    /// Delete `count` grapheme clusters at the cursor (kVK_Delete `count` times).
    func backspace(_ count: Int)
    /// Type `text` directly (no clipboard) — used for the diff "append" portion.
    func type(_ text: String)
    /// Apply one correction atomically after any session/generation entrance check.
    func performEdit(backspaces: Int, inserted: String)
}

extension ProvisionalKeystrokeSink {
    func performEdit(backspaces: Int, inserted: String) {
        if backspaces > 0 { backspace(backspaces) }
        if !inserted.isEmpty { type(inserted) }
    }
}

/// Production keystroke sink: CGEvent backspaces + `TextInserter.typeToken` direct typing.
/// Itself performs NO dispatching — the controller already serializes every call through the
/// shared `insertionQueue`, so the sink must run synchronously on whatever queue invoked it.
final class CGEventKeystrokeSink: ProvisionalKeystrokeSink {
    func backspace(_ count: Int) {
        guard count > 0 else { return }
        TextInserter.pressDelete(times: count)
    }

    func type(_ text: String) {
        guard !text.isEmpty else { return }
        TextInserter.typeToken(text)
    }
}

/// Maintains the "provisional string" currently shown at the cursor and rewrites it with the
/// minimal common-prefix diff (backspace the divergent suffix, retype the new suffix). All keyboard
/// IO is dispatched onto the AppState-owned serial `insertionQueue` so backspace/type stays ordered
/// with every other insertion in the session.
///
/// Round 2 implements only the ideal path (native target app, no user intervention). `canCorrect` /
/// `abort()` are Round 3 hooks that exist but default to the ideal branch.
@MainActor
final class ProvisionalTextController {
    /// The text currently shown at the cursor that may still be overwritten by a later hypothesis.
    /// Empty == provisional region is clean (cursor sits at a committed boundary).
    private(set) var provisional: String = ""
    /// Monotonic counter, bumped on every update/commit/reset. Used for diagnostics/tests; the
    /// orchestration-side staleness authority is AppState's `hybridGeneration` (kept separate).
    private(set) var generation: UInt64 = 0
    /// Round 3 hook: whether correction (backspace-retype) is allowed in the current target app.
    /// `false` → commit-only degrade (Electron / user intervention). Round 2 keeps it `true`.
    var canCorrect: Bool = true

    /// Round 3 (H4 mitigation): hard cap on backspaces a single correction may issue. A diff is
    /// bounded by `provisional.count` by construction, so exceeding it means something pathological
    /// (IME/autocorrect mutated the visible text out from under us). When that happens we skip the
    /// correction entirely — keep the old provisional on screen and let the next Layer B reconcile —
    /// rather than risk deleting characters we don't actually own. Generous on purpose.
    static let maxCorrectionBackspaces = 64

    private let insertionQueue: DispatchQueue
    private let sink: ProvisionalKeystrokeSink

    init(insertionQueue: DispatchQueue, sink: ProvisionalKeystrokeSink) {
        self.insertionQueue = insertionQueue
        self.sink = sink
    }

    // MARK: - Pure diff (unit-testable, no side effects, no keyboard IO)

    /// Compute the minimal common-prefix edit that rewrites `old` into `new`:
    ///   P = length of the longest common prefix counted in `Character` (grapheme clusters)
    ///   backspaces = old.count(Character) - P
    ///   inserted  = `new` with its first P characters dropped
    ///
    /// Comparing `[Character]` is grapheme-cluster safe by construction: combining marks ("é" =
    /// e + ◌́), emoji ZWJ / skin-tone sequences, and CJK all count as a single `Character`, so the
    /// backspace count matches what kVK_Delete deletes (one grapheme per press). `typeToken`
    /// internally chunks the inserted string along UTF-16 surrogate-pair boundaries.
    nonisolated static func computePrefixEdit(old: String, new: String) -> ProvisionalEdit {
        let o = Array(old)   // [Character]
        let n = Array(new)
        var p = 0
        let limit = min(o.count, n.count)
        while p < limit && o[p] == n[p] {
            p += 1
        }
        let backspaces = o.count - p
        let inserted = String(n[p...])
        return ProvisionalEdit(backspaces: backspaces, inserted: inserted, resultingProvisional: new)
    }

    /// Round 3 (H4 safety cap, §7): should this correction be skipped because its backspace count is
    /// abnormally large? A normal prefix diff never exceeds the current provisional length; a value
    /// beyond `maxBackspaces` signals the visible text was mutated externally (IME/autocorrect) — skip
    /// rather than mass-delete. Pure / unit-testable.
    nonisolated static func shouldSkipCorrection(edit: ProvisionalEdit, maxBackspaces: Int) -> Bool {
        edit.backspaces > maxBackspaces
    }

    // MARK: - Public API

    /// Layer A provisional update: rewrite the provisional region from `provisional` to `hypothesis`
    /// with the minimal common-prefix diff. `generation` is bumped. Never presses Return.
    @discardableResult
    func updateProvisional(to hypothesis: String) -> ProvisionalEdit {
        applyEdit(target: hypothesis, clearAfter: false)
    }

    /// Layer B commit: rewrite the provisional region to `finalText` (same minimal diff), then clear
    /// the provisional region — `finalText` becomes immutable history and the cursor returns to a
    /// clean boundary. `generation` is bumped.
    @discardableResult
    func commit(_ finalText: String) -> ProvisionalEdit {
        applyEdit(target: finalText, clearAfter: true)
    }

    /// Abandon the current provisional hypothesis but KEEP whatever was already typed into the target
    /// app (no backspaces): treat `provisional` as an accomplished fact, clear the internal string,
    /// bump `generation`. Used by the Layer B failure fallback and stop-time wind-down — the
    /// non-destructive floor ("never delete text the user already saw").
    func acceptProvisionalAsIs() {
        provisional = ""
        generation &+= 1
    }

    /// Round 3 safety hook (Round 2: equivalent to `acceptProvisionalAsIs()` + latch `canCorrect=false`):
    /// stop all further correction and commit the current state as final.
    func abort() {
        canCorrect = false
        acceptProvisionalAsIs()
    }

    /// P2 (Esc cancel): delete the provisional text from the target app (backspace it to ""). Reuses the
    /// correction safety rules — only when backspacing is allowed (`canCorrect`, i.e. not Electron
    /// commit-only / not after user intervention) and the region is no longer than K =
    /// `maxCorrectionBackspaces`. Returns `true` when the deletion was enqueued (or there was nothing to
    /// delete); `false` means nothing was touched and the caller must treat the text as already on
    /// screen (promote it). The caller guarantees the session token is still valid and the insertion
    /// generation has not advanced, so the keystrokes actually run.
    ///
    /// `isStillSafe` (C2) is evaluated on the insertion queue right before the backspaces. When it fails
    /// (the caret moved to another app / Secure Input after the caller's MainActor check) no key is sent:
    /// the text stays where it was typed and `onRefused` is called ON THE INSERTION QUEUE with that text,
    /// so the caller can account it as inserted. The caller makes that hop hold the queue until its
    /// MainActor bookkeeping is done, so a later insertion barrier sees it (round-2 C2 residue).
    @discardableResult
    func retractProvisional(
        isStillSafe: (@Sendable () -> Bool)? = nil,
        onRefused: (@Sendable (String) -> Void)? = nil
    ) -> Bool {
        guard !provisional.isEmpty else { return true }
        guard Self.canRetract(provisional: provisional, canCorrect: canCorrect) else { return false }
        let text = provisional
        let count = text.count
        generation &+= 1
        provisional = ""
        insertionQueue.async { [sink] in
            if let isStillSafe, !isStillSafe() {
                onRefused?(text)
                return
            }
            sink.performEdit(backspaces: count, inserted: "")
        }
        return true
    }

    /// Pure: may the provisional region be deleted on cancel?
    static func canRetract(provisional: String, canCorrect: Bool) -> Bool {
        canCorrect && provisional.count <= maxCorrectionBackspaces
    }

    /// Hard reset (session switch / force-reset): clear the provisional string and generation baseline
    /// WITHOUT any keyboard IO (the caller is responsible for the target app). Never backspaces text
    /// the user already saw.
    func reset() {
        provisional = ""
        generation &+= 1
    }

    // MARK: - Private

    private func applyEdit(target: String, clearAfter: Bool) -> ProvisionalEdit {
        let edit = Self.computePrefixEdit(old: provisional, new: target)

        // Round 3 (H4): a pathologically large backspace count means the visible text was mutated out
        // from under us — skip this update entirely (keep old provisional, no IO, no state change),
        // letting the next Layer B commit reconcile. Only applies to corrections (clearAfter=false);
        // a commit (clearAfter=true) must still land its final text, so we don't skip it.
        if !clearAfter && canCorrect && Self.shouldSkipCorrection(edit: edit, maxBackspaces: Self.maxCorrectionBackspaces) {
            return edit
        }

        generation &+= 1

        // Round 3 commit-only degrade: when correction isn't allowed, skip backspaces and only append
        // the brand-new suffix (best-effort, no destructive deletes). Round 2 keeps canCorrect=true.
        let allowBackspace = canCorrect
        let backspaces = allowBackspace ? edit.backspaces : 0
        let inserted = edit.inserted

        if !(backspaces == 0 && inserted.isEmpty) {
            // Capture value-type snapshot so the closure doesn't retain mutable controller state.
            let captured = (backspaces, inserted)
            insertionQueue.async { [sink] in
                sink.performEdit(backspaces: captured.0, inserted: captured.1)
            }
        }

        provisional = clearAfter ? "" : target
        return edit
    }
}
