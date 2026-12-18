#if os(watchOS)
import Foundation
import WatchConnectivity
import os.log

/// Disk-authoritative outbox for finished watch captures awaiting transfer to the iPhone.
///
/// Each pending capture = `Outbox/{captureId}.wav` + `Outbox/{captureId}.json`
/// (the encoded `WatchCaptureMetadata`). No in-memory authority for the items themselves —
/// they survive app exit / relaunch. The `inFlight` map is an in-memory optimization only;
/// the real "handed but not delivered" persistence is the OS `outstandingFileTransfers` queue.
final class WatchOutbox {

    static let shared = WatchOutbox()

    private let fm = FileManager.default
    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchOutbox")

    /// In-flight markers held in memory only. On relaunch this is empty, but
    /// `outstandingFileTransfers` re-populates and the flush guard skips those (see
    /// `WatchConnectivityManager.flushOutbox`) so we never re-hand an OS-queued item.
    private var inFlight: [UUID: WCSessionFileTransfer] = [:]
    private let lock = NSLock()

    struct Item {
        let wavURL: URL
        let sidecarURL: URL
        let metadata: WatchCaptureMetadata
    }

    private init() {}

    private var dir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let d = docs.appendingPathComponent("Outbox", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func wavURL(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).wav") }
    private func jsonURL(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }

    // R2: chunk-scoped filenames. A progressive chunk lives as `{captureId}.{seq}.wav` + `.{seq}.json`
    // so multiple chunks of one captureId coexist in the outbox without colliding with the single full
    // file (`{captureId}.wav`). Additive — the single-file paths above are untouched.
    private func chunkWavURL(_ id: UUID, _ seq: Int) -> URL { dir.appendingPathComponent("\(id.uuidString).\(seq).wav") }
    private func chunkJsonURL(_ id: UUID, _ seq: Int) -> URL { dir.appendingPathComponent("\(id.uuidString).\(seq).json") }

    /// Move the recorded WAV into the outbox and write the sidecar. Idempotent on captureId.
    ///
    /// Atomic-enqueue ordering (the crash-safety contract): the WAV bytes are moved into `Outbox/`
    /// FIRST, then the sidecar JSON is written via `.atomic` (temp + atomic rename). The JSON's
    /// existence is the commit marker — a crash never leaves a sidecar pointing at a partial/absent
    /// wav. Moving (not copying) the source also deletes the `Recordings/` working copy in the same
    /// step, so there is never a window where both copies are authoritative.
    func add(sourceWAV: URL, metadata: WatchCaptureMetadata) throws {
        let dst = wavURL(metadata.captureId)
        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
        try fm.moveItem(at: sourceWAV, to: dst)           // removes the Recordings/ working copy
        let data = try JSONEncoder.outbox.encode(metadata)
        try data.write(to: jsonURL(metadata.captureId), options: .atomic)
        log.notice("outbox add id=\(metadata.captureId.uuidString, privacy: .public)")
    }

    /// R2: persist a progressive chunk to the outbox (chunk-scoped filenames). Same atomic ordering as
    /// `add`: move the chunk WAV in FIRST, then write the sidecar `.atomic`. The single full file
    /// (`{captureId}.wav`) is unaffected — chunks and the full file coexist until each is delivered.
    /// Idempotent on (captureId, seq).
    func addChunk(sourceWAV: URL, metadata: WatchCaptureMetadata) throws {
        let seq = metadata.seq ?? 0
        let dst = chunkWavURL(metadata.captureId, seq)
        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
        try fm.moveItem(at: sourceWAV, to: dst)
        let data = try JSONEncoder.outbox.encode(metadata)
        try data.write(to: chunkJsonURL(metadata.captureId, seq), options: .atomic)
        log.notice("outbox addChunk id=\(metadata.captureId.uuidString, privacy: .public) seq=\(seq)")
    }

    /// All pending items currently on disk (sidecar parses successfully and wav exists).
    /// R2: chunk sidecars (`meta.seq != nil`) resolve to the chunk-scoped WAV; legacy single-file
    /// sidecars (seq == nil) resolve to `{captureId}.wav` exactly as before.
    func pendingItems() -> [Item] {
        let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.pathExtension == "json" }.compactMap { j in
            guard let data = try? Data(contentsOf: j),
                  let meta = try? JSONDecoder.outbox.decode(WatchCaptureMetadata.self, from: data)
            else { return nil }
            let wav = meta.seq.map { chunkWavURL(meta.captureId, $0) } ?? wavURL(meta.captureId)
            guard fm.fileExists(atPath: wav.path) else { return nil }  // orphan sidecar → skip
            return Item(wavURL: wav, sidecarURL: j, metadata: meta)
        }
    }

    func pendingCaptureIds() -> [UUID] { pendingItems().map { $0.metadata.captureId } }

    /// Remove a delivered (or aborted) single-file capture from disk + clear its in-flight marker.
    func remove(captureId: UUID) {
        try? fm.removeItem(at: wavURL(captureId))
        try? fm.removeItem(at: jsonURL(captureId))
        lock.lock(); inFlight[captureId] = nil; lock.unlock()
    }

    /// R2: remove a delivered progressive CHUNK (by captureId + seq). The full-file `remove` above is
    /// untouched; chunk transfers are retired here so a delivered chunk's bytes don't linger.
    func removeChunk(captureId: UUID, seq: Int) {
        try? fm.removeItem(at: chunkWavURL(captureId, seq))
        try? fm.removeItem(at: chunkJsonURL(captureId, seq))
    }

    // MARK: in-flight bookkeeping

    func isInFlight(captureId: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return inFlight[captureId] != nil
    }

    func markInFlight(captureId: UUID, transfer: WCSessionFileTransfer) {
        lock.lock(); inFlight[captureId] = transfer; lock.unlock()
    }

    func clearInFlight(captureId: UUID) {
        lock.lock(); inFlight[captureId] = nil; lock.unlock()
    }

    // MARK: - R8 crash-orphan salvage

    private var recordingsDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Recordings", isDirectory: true)
    }

    /// Startup sweep for crash-mid-record orphans: a `.wav` left in `Recordings/` after a crash that
    /// killed the app before `enqueueCapture` ran (so it has no sidecar and was never handed off).
    /// Qualifying-duration orphans are adopted into the durable outbox via the same atomic `add`
    /// (default channel `.voiceMemo` — the safest container; the active channel died with the process,
    /// recovering the audio beats losing it). Too-short orphans are deleted. Idempotent: an id already
    /// present in `Outbox/` is just cleaned from `Recordings/`. Run ONCE at launch, before any record,
    /// so it can never race an active take.
    func salvageOrphanRecordings() {
        let files = (try? fm.contentsOfDirectory(at: recordingsDir, includingPropertiesForKeys: nil)) ?? []
        for wav in files where wav.pathExtension == "wav" {
            guard let id = UUID(uuidString: wav.deletingPathExtension().lastPathComponent) else { continue }
            // Already adopted into the outbox in a prior launch → just drop the stale Recordings/ copy.
            if fm.fileExists(atPath: wavURL(id).path) {
                try? fm.removeItem(at: wav)
                continue
            }
            let dur = wavDurationSeconds(wav)
            // Keep-biased gate: a crash-mid-record WAV has a stale/zeroed `data`-size field, so the
            // ONLY confident "too short" signal is an actual on-disk byte count that is itself below
            // the minimum. `wavDurationSeconds` already prefers real bytes over the declared field;
            // we only discard when it is CONFIDENTLY sub-minimum (>0 and below the floor). A duration
            // of exactly 0 means "unparseable / unknown" → bias toward KEEP, never delete real audio.
            if dur > 0, dur < WatchAudioRecorder.minimumDuration {
                try? fm.removeItem(at: wav)
                log.notice("salvage: dropped confidently-too-short orphan \(id.uuidString, privacy: .public) dur=\(dur, format: .fixed(precision: 2))")
            } else {
                let recordedAt = (try? wav.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                let meta = WatchCaptureMetadata(captureId: id,
                                                channel: .voiceMemo,
                                                recordedAt: recordedAt,
                                                durationSeconds: dur)
                do {
                    try add(sourceWAV: wav, metadata: meta)
                    log.notice("salvage: adopted orphan \(id.uuidString, privacy: .public) dur=\(dur, format: .fixed(precision: 2))")
                } catch {
                    log.error("salvage: adopt failed \(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    // `wavDurationSeconds` was lifted (R2) to `Shared/WatchWAVDuration.swift` as a cross-platform free
    // function so it is iOS-unit-testable; the call site above uses it directly. Identical math/bytes.
}

private extension JSONEncoder {
    static let outbox: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}

private extension JSONDecoder {
    static let outbox: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
#endif
