#if os(watchOS)
import Foundation
import os.log

/// R2 — watch-side progressive chunk sealer (Option A: byte-range reader). DEFAULT-OFF.
///
/// PASSIVE side observer of the recorder's canonical `Recordings/{captureId}.wav`. While armed, a
/// ~60s timer reads the bytes WRITTEN PAST a running offset, wraps them in a fresh 16k/mono/16-bit
/// RIFF/WAVE container, and enqueues that as a progressive chunk (`Outbox/{captureId}.{seq}.wav` +
/// sidecar, `isFinal=false`) so the iPhone can begin transcribing DURING the recording.
///
/// HARD CONTRACT:
///   - Armed ONLY when `SharedDefaults.shared.watchProgressiveChunkingEnabled == true`. When OFF the
///     timer is never created → byte-for-byte the pre-R2 behavior.
///   - It NEVER touches the recorder, the session, pause/resume, or `finalizeStop`. It only READS the
///     on-disk file (AVAudioRecorder LinearPCM streams PCM to disk as it records; the placeholder
///     RIFF/data size header is irrelevant — we read raw PCM past the 44-byte header by byte offset).
///   - The single FULL file is STILL sealed + sent at Finish as the authority (`isFinal=true`), so a
///     chunk gap never loses audio (the full file backfills). Chunks are an accelerator, not authority.
final class WatchProgressiveChunker {

    static let shared = WatchProgressiveChunker()
    private init() {}

    private let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchChunker")
    private let fm = FileManager.default

    /// Canonical RIFF/WAVE PCM16 header is 44 bytes; raw PCM follows. We read past this offset.
    private static let headerBytes = 44
    private static let interval: TimeInterval = 60   // seal cadence (~60s)
    private static let sampleRate: UInt32 = 16_000

    // Active-take state (main-actor mutated via the timer; recorder is the clock authority).
    private var timer: Timer?
    private var captureId: UUID?
    private var channel: WatchCaptureChannel = .voiceMemo
    private var recordedAt: Date = Date()
    private var fileURL: URL?
    private var readOffset: Int = WatchProgressiveChunker.headerBytes   // next byte to read (past header)
    private var nextSeq: Int = 0
    private var emittedSeconds: TimeInterval = 0      // audio seconds already sealed into chunks

    /// Arm the sealer for a freshly-started take — NO-OP unless the flag is ON. Safe to call from the
    /// router's record-begin path (after `recorder.start` returns the file URL).
    @MainActor
    func armIfEnabled(captureId: UUID, channel: WatchCaptureChannel, recordedAt: Date, fileURL: URL) {
        guard SharedDefaults.shared.watchProgressiveChunkingEnabled else { return }
        disarm()   // clear any stale state
        self.captureId = captureId
        self.channel = channel
        self.recordedAt = recordedAt
        self.fileURL = fileURL
        self.readOffset = Self.headerBytes
        self.nextSeq = 0
        self.emittedSeconds = 0
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.sealAvailable(isFinal: false)
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        log.notice("chunker armed id=\(captureId.uuidString, privacy: .public)")
    }

    /// Seal whatever bytes remain past the offset as the FINAL chunk (`isFinal=true`) — only if armed.
    /// Lets a chunked capture finalize on the iPhone (all seqs present + isFinal → reconciler summary).
    /// Called by the router on the stop path, BEFORE `disarm()`. No-op when not armed (flag OFF).
    @MainActor
    func sealFinalTailIfArmed() {
        guard timer != nil, captureId != nil, fileURL != nil else { return }
        sealAvailable(isFinal: true)
    }

    /// Disarm (stop the timer + clear state). Called on the router's stop path. The single full file
    /// remains the Finish authority/fallback (enqueued separately by the router).
    @MainActor
    func disarm() {
        timer?.invalidate()
        timer = nil
        captureId = nil
        fileURL = nil
        readOffset = Self.headerBytes
        nextSeq = 0
        emittedSeconds = 0
    }

    /// Read bytes written past `readOffset`, wrap as a chunk, enqueue. Clamped to whole PCM frames.
    @MainActor
    private func sealAvailable(isFinal: Bool) {
        guard let captureId, let fileURL else { return }
        guard let total = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? nil,
              total > readOffset else { return }
        // Read only whole 16-bit mono frames (2 bytes) past the offset.
        let avail = (total - readOffset) & ~1
        guard avail >= 2 else { return }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(readOffset))
            guard let pcm = try handle.read(upToCount: avail), pcm.count >= 2 else { return }

            let seq = nextSeq
            let chunkSeconds = Double(pcm.count / 2) / Double(Self.sampleRate)
            let wav = Self.wrapPCM16(pcm)

            // Stage the chunk WAV to a temp file, then move into the outbox (chunk-scoped name) +
            // enqueue. The full file authority is never disturbed.
            let tmp = fm.temporaryDirectory.appendingPathComponent("\(captureId.uuidString).\(seq).wav")
            try wav.write(to: tmp, options: .atomic)
            let meta = WatchCaptureMetadata(
                captureId: captureId, channel: channel, recordedAt: recordedAt,
                durationSeconds: chunkSeconds, seq: seq, isFinal: isFinal)
            try WatchOutbox.shared.addChunk(sourceWAV: tmp, metadata: meta)
            WatchConnectivityManager.shared.flushOutbox()

            readOffset += pcm.count
            emittedSeconds += chunkSeconds
            nextSeq += 1
            log.notice("chunker sealed seq=\(seq) bytes=\(pcm.count) id=\(captureId.uuidString, privacy: .public)")
        } catch {
            log.error("chunker seal failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Wrap raw little-endian Int16 PCM bytes in a canonical 16k/mono/16-bit RIFF/WAVE container.
    /// Watch-local (pure) twin of the iOS `pcm16WAV` (which is iOS-target-only); byte-identical layout.
    static func wrapPCM16(_ pcm: Data, sampleRate: UInt32 = sampleRate) -> Data {
        let dataSize = pcm.count
        let channels: UInt16 = 1
        let bits: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
        let blockAlign = channels * (bits / 8)

        var h = Data()
        func a32(_ v: UInt32) { h.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        func a16(_ v: UInt16) { h.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }

        h.append(contentsOf: "RIFF".utf8); a32(UInt32(36 + dataSize)); h.append(contentsOf: "WAVE".utf8)
        h.append(contentsOf: "fmt ".utf8); a32(16); a16(1); a16(channels); a32(sampleRate)
        a32(byteRate); a16(blockAlign); a16(bits)
        h.append(contentsOf: "data".utf8); a32(UInt32(dataSize))
        h.append(pcm)
        return h
    }
}
#endif
