import Testing
import Foundation
import WatchConnectivity
@testable import Voice2TextiOS

@Suite("WatchConnectivityManager.deriveSyncStatus truth table")
struct WatchSyncStatusTests {

    private func derive(pending: Int, delivered: Bool, activation: WCSessionActivationState,
                        reachable: Bool, outstanding: Int, companion: Bool) -> WatchSyncStatus {
        WatchConnectivityManager.deriveSyncStatus(
            pendingCount: pending,
            activationState: activation,
            isCompanionAppInstalled: companion,
            isReachable: reachable,
            outstandingTransferCount: outstanding,
            hasEverDelivered: delivered)
    }

    @Test("row1: pending 0 wins even if never delivered → .synced")
    func row1() {
        #expect(derive(pending: 0, delivered: false, activation: .activated, reachable: true,
                       outstanding: 0, companion: true) == .synced)
    }

    @Test("row2: pending 0 with backlog-ish flags → .synced")
    func row2() {
        #expect(derive(pending: 0, delivered: true, activation: .activated, reachable: true,
                       outstanding: 1, companion: true) == .synced)
    }

    @Test("row3: never delivered + backlog beats syncing → .needsFirstLaunch")
    func row3() {
        #expect(derive(pending: 2, delivered: false, activation: .activated, reachable: true,
                       outstanding: 1, companion: true) == .needsFirstLaunch)
    }

    @Test("row4: never delivered + backlog, all off → .needsFirstLaunch")
    func row4() {
        #expect(derive(pending: 2, delivered: false, activation: .notActivated, reachable: false,
                       outstanding: 0, companion: false) == .needsFirstLaunch)
    }

    @Test("row5: delivered + activated + reachable + in-flight → .syncing")
    func row5() {
        #expect(derive(pending: 2, delivered: true, activation: .activated, reachable: true,
                       outstanding: 1, companion: true) == .syncing)
    }

    @Test("row6: reachable but nothing in flight → .waitingForPhone")
    func row6() {
        #expect(derive(pending: 2, delivered: true, activation: .activated, reachable: true,
                       outstanding: 0, companion: true) == .waitingForPhone)
    }

    @Test("row7: unreachable (outstanding>0 alone insufficient) → .waitingForPhone")
    func row7() {
        #expect(derive(pending: 2, delivered: true, activation: .activated, reachable: false,
                       outstanding: 1, companion: true) == .waitingForPhone)
    }

    @Test("row8: not activated → .waitingForPhone")
    func row8() {
        #expect(derive(pending: 2, delivered: true, activation: .notActivated, reachable: true,
                       outstanding: 1, companion: true) == .waitingForPhone)
    }

    @Test("row9: companionInstalled is NOT consulted — still .syncing when reachable+in-flight")
    func row9() {
        #expect(derive(pending: 2, delivered: true, activation: .activated, reachable: true,
                       outstanding: 1, companion: false) == .syncing)
    }

    @Test("row10: inactive + unreachable + backlog → .waitingForPhone")
    func row10() {
        #expect(derive(pending: 1, delivered: true, activation: .inactive, reachable: false,
                       outstanding: 0, companion: false) == .waitingForPhone)
    }
}
