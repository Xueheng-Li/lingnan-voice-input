import Foundation
import WatchConnectivity
import Observation
import os.log

/// Observable pending-transfer count surface. Lives in `Shared` so both platforms compile it,
/// but is only mutated on the watch this round. R3 UI binds to
/// `WatchConnectivityManager.shared.transferState.pendingCount`. Kept as a separate `@Observable`
/// type so the `NSObject`/WCSessionDelegate manager stays free of KVO/Observation retrofitting.
@Observable
final class WatchTransferState {
    var pendingCount: Int = 0
}

/// Cross-platform (iOS + watchOS) wrapper around WCSession.
///
/// Round 1: activation + logging only.
/// R2 (watch side): durable outbox + `transferFile(...)` (watch → iPhone audio relay) + pending count.
/// The iPhone-side `didReceive file:` handler is fully implemented below (routes voiceMemo → VoiceMemo
/// ingest, meeting → Meeting ingest via `WatchAudioIngestor`).
final class WatchConnectivityManager: NSObject, WCSessionDelegate {

    static let shared = WatchConnectivityManager()

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchConnectivity")

    /// Observable backlog count (outbox-not-yet-handed ∪ OS outstanding transfers). Mutated on watch.
    let transferState = WatchTransferState()

    private override init() {
        super.init()
    }

    /// Guards against a double `activate()` (R2: iOS now activates on `App.init` AND any legacy
    /// caller). WCSession itself tolerates a re-activate, but we skip the redundant delegate-set +
    /// activate so the launch-path call is the single effective one.
    private var hasRequestedActivation = false

    /// Activate the WCSession if the platform supports it. Idempotent: safe to call more than once
    /// (iPhone now from `App.init` launch path, watch in its App init). Subsequent calls are no-ops.
    func activate() {
        guard WCSession.isSupported() else {
            log.notice("WCSession not supported on this device; skipping activation.")
            return
        }
        guard !hasRequestedActivation else {
            log.notice("WCSession activate() already requested; skipping duplicate.")
            return
        }
        hasRequestedActivation = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
        log.notice("WCSession activate() requested.")
    }

    // MARK: - WCSessionDelegate (required on BOTH platforms)

    func session(_ session: WCSession,
                 activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        if let error {
            log.error("WCSession activation failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        log.notice("WCSession activated. state=\(activationState.rawValue, privacy: .public)")
        #if os(iOS)
        log.notice("iOS reachability: paired=\(session.isPaired), watchAppInstalled=\(session.isWatchAppInstalled), reachable=\(session.isReachable)")
        #elseif os(watchOS)
        log.notice("watchOS reachability: companionInstalled=\(session.isCompanionAppInstalled), reachable=\(session.isReachable)")
        // The real first effective flush of any backlog persisted across launches.
        if activationState == .activated { flushOutbox() }
        #endif
    }

    #if os(watchOS)
    /// Success of a watch→iPhone file transfer. The ONLY place pendingCount decrements and the ONLY
    /// place outbox files are deleted. On error we keep the item + clear inFlight for a later re-hand.
    func session(_ session: WCSession,
                 didFinish fileTransfer: WCSessionFileTransfer,
                 error: Error?) {
        let id = (fileTransfer.file.metadata?["captureId"] as? String).flatMap(UUID.init)
        // R2: a chunk transfer carries `seq` in its metadata; the full file (or legacy) has none.
        let seq = fileTransfer.file.metadata?["seq"] as? Int
        if let error {
            log.error("transfer failed id=\(id?.uuidString ?? "?", privacy: .public): \(error.localizedDescription, privacy: .public)")
            if let id { WatchOutbox.shared.clearInFlight(captureId: id) }
        } else {
            log.notice("transfer finished id=\(id?.uuidString ?? "?", privacy: .public) seq=\(seq.map(String.init) ?? "-", privacy: .public)")
            if let id {
                if let seq { WatchOutbox.shared.removeChunk(captureId: id, seq: seq) }
                else { WatchOutbox.shared.remove(captureId: id) }
            }
            // R8: first successful delivery permanently retires the "needs first launch" guidance.
            Self.hasEverDelivered = true
        }
        recomputePendingCount()
    }

    /// R8: reachability flips false→true (iPhone came back). Poke the pending count to repaint
    /// `syncStatus` (reachability isn't `@Observable`) and immediately try to push the backlog —
    /// previously the only flush triggers were activation / foreground / enqueue, so a backgrounded
    /// watch with a queued item never advanced until the user reopened the app.
    func sessionReachabilityDidChange(_ session: WCSession) {
        log.notice("watchOS reachabilityDidChange reachable=\(session.isReachable, privacy: .public)")
        recomputePendingCount()           // re-assign pendingCount → SwiftUI re-reads syncStatus
        if session.isReachable { flushOutbox() }
    }
    #endif

    /// Incoming live message (no payload acted on this round). R2+ will route this.
    func session(_ session: WCSession,
                 didReceiveMessage message: [String: Any]) {
        log.notice("didReceiveMessage keys=\(message.keys.joined(separator: ","), privacy: .public)")
        // R2: route control messages
    }

    /// Incoming file transfer (iPhone side). Implemented: routes voiceMemo → VoiceMemo ingest and
    /// meeting → Meeting ingest via `WatchAudioIngestor` — Phase 1 synchronously decodes/dedups/mints
    /// the memo and moves the WAV out of the reclaimed temp URL; Phase 2 runs ASR in a background task.
    func session(_ session: WCSession,
                 didReceive file: WCSessionFile) {
        log.notice("didReceive file at \(file.fileURL.lastPathComponent, privacy: .public)")
        #if os(iOS) && MAIN_APP
        // PHASE 1 — synchronous: decode + dedup + mint memo + MOVE the WAV out of
        // the temp URL. This MUST run to completion before we return, because
        // WCSession reclaims file.fileURL the instant this delegate method returns.
        let outcome = WatchAudioIngestor.shared.ingestSynchronously(
            tempFileURL: file.fileURL,
            metadata: file.metadata ?? [:]
        )

        // PHASE 2 — async: ASR runs after the move, inside a background task.
        switch outcome {
        case .created(let job):
            WatchAudioIngestor.shared.runASR(job)
            WatchIngestBackfillScheduler.scheduleBackfillIfNeeded()   // R7
        case .createdMeeting(let job):
            WatchAudioIngestor.shared.runMeetingASR(job)
            WatchIngestBackfillScheduler.scheduleBackfillIfNeeded()   // R7
        case .chunk(let job):                                        // R2 progressive chunk
            WatchAudioIngestor.shared.runChunkASR(job)
            WatchIngestBackfillScheduler.scheduleBackfillIfNeeded()   // R7
        case .skipped:
            break
        }
        #endif
    }

    // MARK: - iOS-only delegate methods

    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {
        log.notice("sessionDidBecomeInactive")
    }

    func sessionDidDeactivate(_ session: WCSession) {
        log.notice("sessionDidDeactivate")
        // Re-activate to allow switching to a newly-paired watch.
        WCSession.default.activate()
    }
    #endif
}

// MARK: - R8 sync status (cross-platform: pure logic, iOS-testable)

/// Honest, connection-aware sync status surfaced by the chip + `PendingStatusView`. Derived from
/// WCSession reachability + the outbox backlog + the persisted `hasEverDelivered` flag.
/// Lifted out of the `#if os(watchOS)` guard (R1) so the pure `deriveSyncStatus` is iOS-unit-testable;
/// `WCSessionActivationState` comes from `import WatchConnectivity`, available on both platforms.
enum WatchSyncStatus: Equatable {
    case needsFirstLaunch   // backlog>0 AND never delivered → guide "open iPhone Voice2Text once"
    case synced             // backlog == 0
    case syncing            // backlog>0, activated + reachable + a transfer actually in flight
    case waitingForPhone    // backlog>0 but not currently transferring (phone unreachable / not ready)
}

extension WatchConnectivityManager {
    /// Pure derivation — all inputs explicit so it is trivially unit-testable with no WCSession mock.
    static func deriveSyncStatus(pendingCount: Int,
                                 activationState: WCSessionActivationState,
                                 isCompanionAppInstalled: Bool,
                                 isReachable: Bool,
                                 outstandingTransferCount: Int,
                                 hasEverDelivered: Bool) -> WatchSyncStatus {
        // 1) Never delivered + real backlog → first-launch guidance (highest priority).
        if !hasEverDelivered && pendingCount > 0 { return .needsFirstLaunch }
        // 2) No backlog → synced.
        if pendingCount == 0 { return .synced }
        // 3) Backlog + session activated + reachable + a transfer actually in flight → syncing.
        if activationState == .activated && isReachable && outstandingTransferCount > 0 {
            return .syncing
        }
        // 4) Backlog but nothing in flight (unreachable / companion not installed / pre-handoff race)
        //    → saved, waiting for the phone. Companion-not-installed folds here (no state explosion).
        return .waitingForPhone
    }
}

// MARK: - R2 watch-side outbox transfer glue

#if os(watchOS)
extension WatchConnectivityManager {

    /// Persist a finished capture to the durable outbox (move into Outbox/ + atomic sidecar), then
    /// attempt to flush. Durable first, best-effort send second. Safe to call off the main thread.
    func enqueueCapture(fileURL: URL, metadata: WatchCaptureMetadata) {
        do {
            try WatchOutbox.shared.add(sourceWAV: fileURL, metadata: metadata)
        } catch {
            log.error("enqueueCapture: outbox add failed: \(error.localizedDescription, privacy: .public)")
            return   // do NOT delete the source on failure; keep for retry/diagnosis
        }
        recomputePendingCount()
        flushOutbox()
    }

    /// Transfer every not-yet-handed outbox item. Idempotent: items already handed are skipped via
    /// the in-memory `inFlight` marker AND the OS `outstandingFileTransfers` metadata scan (the
    /// single most important correctness guard against re-handing after a relaunch).
    func flushOutbox() {
        guard WCSession.default.activationState == .activated else {
            log.notice("flushOutbox: session not activated; deferring.")
            recomputePendingCount()
            return
        }
        // R2: identity is (captureId, seq) — a chunk carries seq, the full/legacy file has seq == nil.
        // Keying the OS-outstanding skip-set on this composite lets multiple chunks of one captureId be
        // handed concurrently while still never re-handing the SAME (captureId,seq) after a relaunch.
        func transferKey(captureId: UUID, seq: Int?) -> String { "\(captureId.uuidString)#\(seq.map(String.init) ?? "full")" }
        let osInFlight = Set(WCSession.default.outstandingFileTransfers.compactMap { t -> String? in
            guard let id = (t.file.metadata?["captureId"] as? String).flatMap(UUID.init) else { return nil }
            return transferKey(captureId: id, seq: t.file.metadata?["seq"] as? Int)
        })
        let pending = WatchOutbox.shared.pendingItems()
        for item in pending {
            let key = transferKey(captureId: item.metadata.captureId, seq: item.metadata.seq)
            // Single-file items keep the legacy in-flight marker; chunk items rely on the OS skip-set
            // (the in-flight map can't distinguish seqs of one captureId).
            if item.metadata.seq == nil && WatchOutbox.shared.isInFlight(captureId: item.metadata.captureId) { continue }
            if osInFlight.contains(key) { continue }
            let transfer = WCSession.default.transferFile(item.wavURL,
                                                          metadata: item.metadata.toMetadataDictionary())
            if item.metadata.seq == nil {
                WatchOutbox.shared.markInFlight(captureId: item.metadata.captureId, transfer: transfer)
            }
            log.notice("flushOutbox: handed \(key, privacy: .public)")
        }
        recomputePendingCount()
    }

    /// pendingCount = outbox sidecars not yet confirmed-done ∪ OS outstanding transfers (union by
    /// captureId to avoid double counting an item mid-handoff).
    func recomputePendingCount() {
        let outboxIds = Set(WatchOutbox.shared.pendingCaptureIds())
        let osIds = Set(WCSession.default.outstandingFileTransfers.compactMap {
            ($0.file.metadata?["captureId"] as? String).flatMap(UUID.init)
        })
        let count = outboxIds.union(osIds).count
        Task { @MainActor in self.transferState.pendingCount = count }
    }
}

// MARK: - R8 sync / first-launch surfacing (watch)

extension WatchConnectivityManager {

    private enum WatchSyncDefaultsKey {
        static let hasEverDelivered = "watch.hasEverDelivered"
    }

    /// Persisted "a watch→iPhone transfer has succeeded at least once" flag. Drives `.needsFirstLaunch`
    /// and the self-destructing first-run banner. Once true, never reset (a later reinstall folds into
    /// `.waitingForPhone`, not back to first-launch — the user already knows the flow).
    static var hasEverDelivered: Bool {
        get { UserDefaults.standard.bool(forKey: WatchSyncDefaultsKey.hasEverDelivered) }
        set { UserDefaults.standard.set(newValue, forKey: WatchSyncDefaultsKey.hasEverDelivered) }
    }

    /// Live status read from the real WCSession + outbox backlog. SwiftUI repaint is anchored on
    /// `transferState.pendingCount` (the `@Observable` here); reachability changes poke it via
    /// `sessionReachabilityDidChange`.
    var syncStatus: WatchSyncStatus {
        let s = WCSession.default
        return Self.deriveSyncStatus(
            pendingCount: transferState.pendingCount,
            activationState: s.activationState,
            isCompanionAppInstalled: s.isCompanionAppInstalled,
            isReachable: s.isReachable,
            outstandingTransferCount: s.outstandingFileTransfers.count,
            hasEverDelivered: Self.hasEverDelivered)
    }
}
#endif
