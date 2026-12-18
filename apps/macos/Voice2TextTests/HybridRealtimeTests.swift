import Foundation
import Testing
@testable import Voice2Text

// MARK: - computePrefixEdit (pure diff) — grapheme-cluster safe

@Suite("Hybrid: computePrefixEdit")
struct HybridPrefixEditTests {

    @Test("Pure growth: 今天 → 今天天气 = 0 backspaces, append 天气")
    func pureGrowth() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "今天", new: "今天天气")
        #expect(edit.backspaces == 0)
        #expect(edit.inserted == "天气")
        #expect(edit.resultingProvisional == "今天天气")
    }

    @Test("Tail change: 今天是 → 今天事 = 1 backspace, append 事")
    func tailChange() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "今天是", new: "今天事")
        #expect(edit.backspaces == 1)
        #expect(edit.inserted == "事")
    }

    @Test("Full replacement: abc → xyz = 3 backspaces, append xyz")
    func fullReplacement() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "abc", new: "xyz")
        #expect(edit.backspaces == 3)
        #expect(edit.inserted == "xyz")
    }

    @Test("Prefix shrinks: 今天天气不错 → 今天 = 4 backspaces, no append")
    func prefixShrinks() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "今天天气不错", new: "今天")
        #expect(edit.backspaces == 4)
        #expect(edit.inserted == "")
    }

    @Test("Empty → non-empty: '' → 你好 = 0 backspaces, append 你好")
    func emptyToNonEmpty() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "", new: "你好")
        #expect(edit.backspaces == 0)
        #expect(edit.inserted == "你好")
    }

    @Test("Non-empty → empty: abc → '' = 3 backspaces, no append")
    func nonEmptyToEmpty() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "abc", new: "")
        #expect(edit.backspaces == 3)
        #expect(edit.inserted == "")
    }

    @Test("Identical strings: no-op edit")
    func identical() {
        let edit = ProvisionalTextController.computePrefixEdit(old: "hello", new: "hello")
        #expect(edit.backspaces == 0)
        #expect(edit.inserted == "")
        #expect(edit.isNoOp)
    }

    @Test("Emoji skin-tone modifier counts as grapheme: 👍 → 👍🏽 = 1 backspace")
    func emojiSkinTone() {
        // "👍" and "👍🏽" share NO common Character prefix (the modifier forms a new grapheme cluster),
        // so the single old grapheme is backspaced and the new one retyped.
        let edit = ProvisionalTextController.computePrefixEdit(old: "👍", new: "👍🏽")
        #expect(edit.backspaces == 1)
        #expect(edit.inserted == "👍🏽")
    }

    @Test("ZWJ family emoji is one grapheme: a → a👨‍👩‍👧 = 0 backspaces, append family")
    func zwjFamily() {
        let family = "👨‍👩‍👧"
        let edit = ProvisionalTextController.computePrefixEdit(old: "a", new: "a" + family)
        #expect(edit.backspaces == 0)
        #expect(edit.inserted == family)
        // Sanity: the family emoji is a single Swift Character despite many UTF-16 units.
        #expect(family.count == 1)
    }

    @Test("Combining mark: cafe + ◌́ replacing e — diff stays grapheme-accurate")
    func combiningMark() {
        // "café" composed as "caf" + "e" + U+0301 → the last grapheme is "é" (e + combining acute).
        let precomposed = "café"                 // single 'é'
        let decomposed = "cafe\u{0301}"          // e + combining acute → still grapheme "é"
        // Both are 4 graphemes; comparing equal precomposed → no-op.
        let same = ProvisionalTextController.computePrefixEdit(old: precomposed, new: precomposed)
        #expect(same.backspaces == 0)
        // From "cafe" (4 plain) to decomposed "café" (4, last differs) → 1 backspace + retype "é".
        let edit = ProvisionalTextController.computePrefixEdit(old: "cafe", new: decomposed)
        #expect(edit.backspaces == 1)
        #expect(edit.inserted == "é")
        #expect(decomposed.count == 4)
    }
}

// MARK: - Staleness pure function

@Suite("Hybrid: staleness")
struct HybridStalenessTests {

    @Test("Same generation is fresh")
    func sameGenFresh() {
        #expect(AppState.isStaleHybridResult(resultGen: 5, currentGen: 5) == false)
    }

    @Test("Result superseded by a newer A / by commit is stale")
    func supersededStale() {
        #expect(AppState.isStaleHybridResult(resultGen: 4, currentGen: 5) == true)
        #expect(AppState.isStaleHybridResult(resultGen: 5, currentGen: 6) == true)
    }
}

// MARK: - Commit-epoch ownership pure function (cross-utterance Layer B race guard)

@Suite("Hybrid: commit-epoch ownership")
struct HybridCommitOwnershipTests {

    @Test("A B task still owns the provisional when its epoch is the latest")
    func ownsWhenEpochMatches() {
        // B_N dispatched at epoch 7; no newer utterance started → still owns, may commit/acceptAsIs.
        #expect(AppState.hybridCommitOwnsProvisional(commitEpoch: 7, currentEpoch: 7) == true)
    }

    @Test("A late B abandons when a newer utterance bumped the epoch")
    func abandonsWhenSuperseded() {
        // B_N dispatched at epoch 7, but B_{N+1} (next utterance) bumped current to 8 → B_N must NOT
        // commit/acceptProvisionalAsIs onto the next utterance's draft.
        #expect(AppState.hybridCommitOwnsProvisional(commitEpoch: 7, currentEpoch: 8) == false)
        // Several utterances may have started while a slow B was in flight.
        #expect(AppState.hybridCommitOwnsProvisional(commitEpoch: 7, currentEpoch: 10) == false)
    }

    @Test("Epoch ownership is independent of the Layer A staleness generation")
    func independentFromGeneration() {
        // The two counters move independently; ownership only compares commit epochs.
        #expect(AppState.hybridCommitOwnsProvisional(commitEpoch: 0, currentEpoch: 0) == true)
        #expect(AppState.hybridCommitOwnsProvisional(commitEpoch: 1, currentEpoch: 0) == false)
    }
}

// MARK: - ProvisionalTextController behavior (recording sink double)

@MainActor
@Suite("Hybrid: ProvisionalTextController behavior")
struct ProvisionalControllerTests {

    private final class RecordingSink: ProvisionalKeystrokeSink {
        enum Call: Equatable {
            case backspace(Int)
            case type(String)
        }
        var calls: [Call] = []
        func backspace(_ count: Int) { calls.append(.backspace(count)) }
        func type(_ text: String) { calls.append(.type(text)) }
    }

    /// Serial queue we own so we can flush it synchronously as a barrier in tests.
    private func makeController() -> (ProvisionalTextController, RecordingSink, DispatchQueue) {
        let queue = DispatchQueue(label: "test.insertion")
        let sink = RecordingSink()
        let controller = ProvisionalTextController(insertionQueue: queue, sink: sink)
        return (controller, sink, queue)
    }

    private func drain(_ queue: DispatchQueue) {
        queue.sync {}   // barrier: returns only after all previously enqueued async work ran
    }

    @Test("updateProvisional types the appended suffix and tracks provisional + generation")
    func updateAppends() {
        let (controller, sink, queue) = makeController()
        controller.updateProvisional(to: "今天")
        controller.updateProvisional(to: "今天天气")
        drain(queue)
        #expect(sink.calls == [.type("今天"), .type("天气")])
        #expect(controller.provisional == "今天天气")
        #expect(controller.generation == 2)
    }

    @Test("updateProvisional backspaces then retypes on tail change")
    func updateTailChange() {
        let (controller, sink, queue) = makeController()
        controller.updateProvisional(to: "今天是")
        controller.updateProvisional(to: "今天事")
        drain(queue)
        #expect(sink.calls == [.type("今天是"), .backspace(1), .type("事")])
        #expect(controller.provisional == "今天事")
    }

    @Test("commit applies the final diff then clears the provisional region")
    func commitClears() {
        let (controller, sink, queue) = makeController()
        controller.updateProvisional(to: "你好世")
        controller.commit("你好世界")
        drain(queue)
        #expect(sink.calls == [.type("你好世"), .type("界")])
        #expect(controller.provisional == "")
    }

    @Test("acceptProvisionalAsIs keeps typed text on screen (no backspaces) and clears state")
    func acceptAsIs() {
        let (controller, sink, queue) = makeController()
        controller.updateProvisional(to: "草稿文本")
        drain(queue)
        sink.calls.removeAll()
        controller.acceptProvisionalAsIs()
        drain(queue)
        #expect(sink.calls.isEmpty)             // no keyboard IO — text stays as-is
        #expect(controller.provisional == "")
    }

    @Test("reset clears provisional without keyboard IO")
    func resetNoIO() {
        let (controller, sink, queue) = makeController()
        controller.updateProvisional(to: "abc")
        drain(queue)
        sink.calls.removeAll()
        controller.reset()
        drain(queue)
        #expect(sink.calls.isEmpty)
        #expect(controller.provisional == "")
    }

    @Test("commit-only degrade (canCorrect=false) appends new suffix without backspacing")
    func commitOnlyDegrade() {
        let (controller, sink, queue) = makeController()
        controller.updateProvisional(to: "今天是")
        drain(queue)
        sink.calls.removeAll()
        controller.canCorrect = false
        controller.updateProvisional(to: "今天事")    // tail changed; with no backspace, just append "事"
        drain(queue)
        #expect(sink.calls == [.type("事")])
        #expect(controller.provisional == "今天事")
    }
}

// MARK: - R3: self/other-event区分 (H1 命门)

@Suite("R3: isSelfInjectedEvent")
struct SelfInjectedEventTests {

    @Test("magic userData → ours")
    func magicIsOurs() {
        #expect(HotkeyManager.isSelfInjectedEvent(eventUserData: InjectionTag.magic) == true)
    }

    @Test("userData=0 → the user (no suppression-window副闸; userData magic is the sole authority)")
    func zeroIsUser() {
        #expect(HotkeyManager.isSelfInjectedEvent(eventUserData: 0) == false)
    }

    @Test("a non-magic non-zero userData → the user")
    func otherSourceIsUser() {
        #expect(HotkeyManager.isSelfInjectedEvent(eventUserData: 42) == false)
    }
}

// MARK: - R3: Electron / unreliable-injection app list (H2)

@Suite("R3: isCommitOnlyTarget")
struct CommitOnlyTargetTests {

    @Test("known Electron apps match")
    func knownMatch() {
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.microsoft.VSCode") == true)
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.tinyspeck.slackmacgap") == true)
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.hnc.Discord") == true)
    }

    @Test("native apps do not match")
    func nativeNoMatch() {
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.apple.Safari") == false)
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.tencent.xinWeChat") == false)
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.apple.Notes") == false)
    }

    @Test("nil bundle id → false (kept native; other guards still apply)")
    func nilIsFalse() {
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: nil) == false)
    }

    @Test("case-insensitive + dotted-prefix matching")
    func caseAndPrefix() {
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "COM.MICROSOFT.VSCODE") == true)
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.electron.someshell") == true)
        // bare prefix (no dotted suffix) still matches exactly
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "notion.id") == true)
        // a different id that merely starts with the same letters must NOT match (no dotted boundary)
        #expect(AppState.isCommitOnlyTarget(bundleIdentifier: "com.electronics.app") == false)
    }
}

// MARK: - R3: backspace cap (H4 mitigation)

@Suite("R3: shouldSkipCorrection")
struct ShouldSkipCorrectionTests {

    private func edit(_ backspaces: Int) -> ProvisionalEdit {
        ProvisionalEdit(backspaces: backspaces, inserted: "", resultingProvisional: "")
    }

    @Test("over the cap → skip")
    func overCap() {
        #expect(ProvisionalTextController.shouldSkipCorrection(edit: edit(65), maxBackspaces: 64) == true)
    }

    @Test("at the cap → do not skip")
    func atCap() {
        #expect(ProvisionalTextController.shouldSkipCorrection(edit: edit(64), maxBackspaces: 64) == false)
    }

    @Test("under the cap → do not skip")
    func underCap() {
        #expect(ProvisionalTextController.shouldSkipCorrection(edit: edit(3), maxBackspaces: 64) == false)
    }

    @Test("a full replacement past the cap is gated by the pure decision")
    func pureGateOnFullReplacement() {
        // old=2 chars, no common prefix → 2 backspaces; a cap of 1 must skip it.
        let e = ProvisionalTextController.computePrefixEdit(old: "你好", new: "世界")
        #expect(e.backspaces == 2)
        #expect(ProvisionalTextController.shouldSkipCorrection(edit: e, maxBackspaces: 1) == true)
        #expect(ProvisionalTextController.shouldSkipCorrection(edit: e, maxBackspaces: 2) == false)
    }
}
