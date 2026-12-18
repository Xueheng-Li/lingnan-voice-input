import Testing
import Foundation
@testable import Voice2TextiOS

@Suite("WatchAudioIngestor processed-id dedup fence")
struct WatchIngestDedupTests {

    private let cap = WatchAudioIngestor.processedCap
    private func uuids(_ n: Int) -> [String] { (0..<n).map { _ in UUID().uuidString } }

    // MARK: pure prunedProcessedList

    @Test("add new appends")
    func addNewAppends() {
        #expect(WatchAudioIngestor.prunedProcessedList(["A"], adding: "B", cap: cap) == ["A", "B"])
    }

    @Test("duplicate is a no-op (count stays)")
    func duplicateNoOp() {
        #expect(WatchAudioIngestor.prunedProcessedList(["A", "B"], adding: "B", cap: cap) == ["A", "B"])
    }

    @Test("add to empty")
    func addToEmpty() {
        #expect(WatchAudioIngestor.prunedProcessedList([], adding: "A", cap: cap) == ["A"])
    }

    @Test("prunes oldest when over cap, order preserved")
    func prunesOldestWhenOverCap() {
        let base = uuids(cap)
        let out = WatchAudioIngestor.prunedProcessedList(base, adding: "NEW", cap: cap)
        #expect(out.count == cap)
        #expect(out.last == "NEW")
        #expect(out.first == base[1])   // oldest dropped
    }

    @Test("prunes multiple if start already over cap")
    func prunesMultipleIfStartOverCap() {
        let out = WatchAudioIngestor.prunedProcessedList(uuids(cap + 5), adding: "NEW", cap: cap)
        #expect(out.count == cap)
        #expect(out.last == "NEW")
    }

    @Test("under cap → no prune")
    func underCapNoPrune() {
        let out = WatchAudioIngestor.prunedProcessedList(uuids(cap - 1), adding: "NEW", cap: cap)
        #expect(out.count == cap)
    }

    @Test("order preserved oldest→newest")
    func orderPreservedOldestFirst() {
        #expect(WatchAudioIngestor.prunedProcessedList(["A", "B", "C"], adding: "D", cap: 10) == ["A", "B", "C", "D"])
    }

    // MARK: thin wiring tests over real isProcessed/markProcessed (DEBUG seams)

    private func freshDefaults() -> (UserDefaults, String) {
        let name = "test.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test("markProcessed then isProcessed true; a different id false")
    func markThenIsProcessed() {
        let (d, name) = freshDefaults()
        defer { d.removePersistentDomain(forName: name) }
        let ing = WatchAudioIngestor.testMakeIngestor(defaults: d)
        let id = UUID()
        ing._test_markProcessed(id)
        #expect(ing._test_isProcessed(id) == true)
        #expect(ing._test_isProcessed(UUID()) == false)
    }

    @Test("markProcessed is idempotent (array length unchanged)")
    func markIsIdempotent() {
        let (d, name) = freshDefaults()
        defer { d.removePersistentDomain(forName: name) }
        let ing = WatchAudioIngestor.testMakeIngestor(defaults: d)
        let id = UUID()
        ing._test_markProcessed(id)
        ing._test_markProcessed(id)
        #expect(d.stringArray(forKey: WatchAudioIngestor.processedKey)?.count == 1)
    }

    @Test("unprocessed id defaults to false on a fresh suite")
    func unprocessedDefaultFalse() {
        let (d, name) = freshDefaults()
        defer { d.removePersistentDomain(forName: name) }
        let ing = WatchAudioIngestor.testMakeIngestor(defaults: d)
        #expect(ing._test_isProcessed(UUID()) == false)
    }
}
