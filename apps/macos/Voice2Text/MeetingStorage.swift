import AVFoundation
import Foundation

class MeetingStorage {
    static let shared = MeetingStorage()

    private let fileManager = FileManager.default
    /// Serializes all JSON reads/writes so concurrent incremental flushes + the launch reconcile
    /// can never corrupt `meeting.json`. Combined with `.atomic` (write-temp-then-rename), a
    /// crash leaves either the old complete file or the new complete file — never a partial one.
    private let persistQueue = DispatchQueue(label: "com.example.lingnanvoice.macos.meetingPersist")

    private var meetingsBaseDir: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("Voice2Text/Meetings")
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Directory Management

    func meetingDirectory(for meeting: Meeting) -> URL {
        let dir = meetingsBaseDir.appendingPathComponent(meeting.directoryName + "_" + meeting.id.uuidString.prefix(8))
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func audioFileURL(for meeting: Meeting) -> URL? {
        let dir = meetingDirectory(for: meeting)

        // If meeting has explicit audio file name, try that first
        if let audioFileName = meeting.audioFileName {
            let url = dir.appendingPathComponent(audioFileName)
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }

        // Fallback when no explicit audioFileName: probe both formats. WAV is the current
        // crash-safe default (R4); CAF is the legacy AAC format. Either may exist — the explicit
        // `audioFileName` above already disambiguates per-meeting; this only covers stubs that
        // never recorded a name. Order is cosmetic since the explicit name wins.
        let cafURL = dir.appendingPathComponent("recording.caf")
        if fileManager.fileExists(atPath: cafURL.path) {
            return cafURL
        }

        let wavURL = dir.appendingPathComponent("recording.wav")
        if fileManager.fileExists(atPath: wavURL.path) {
            return wavURL
        }

        return nil
    }

    func recordingFileURL(for meeting: Meeting) -> URL {
        let dir = meetingDirectory(for: meeting)
        // Prefer existing file format
        let cafURL = dir.appendingPathComponent("recording.caf")
        if fileManager.fileExists(atPath: cafURL.path) {
            return cafURL
        }
        return dir.appendingPathComponent("recording.wav")
    }

    // MARK: - Meeting CRUD

    // Public API serializes through persistQueue; the *Unlocked helpers carry the actual logic so
    // composite ops (updateMeeting / reconcile) reuse them inside a single queue.sync.

    func saveMeeting(_ meeting: Meeting) throws {
        try persistQueue.sync { try saveMeetingUnlocked(meeting) }
    }

    func loadAllMeetings() -> [Meeting] {
        persistQueue.sync { loadAllMeetingsUnlocked() }
    }

    func loadMeeting(id: UUID) -> Meeting? {
        persistQueue.sync { loadMeetingUnlocked(id: id) }
    }

    func deleteMeeting(_ meeting: Meeting) throws {
        try persistQueue.sync {
            let dir = meetingDirectory(for: meeting)
            if fileManager.fileExists(atPath: dir.path) {
                try fileManager.removeItem(at: dir)
            }
        }
    }

    /// Load → mutate → atomic write-back. The incremental-autosave primitive. If no meeting.json
    /// exists yet (extremely early), this is a silent no-op (returns nil).
    ///
    /// NOTE: this convenience form swallows a disk-write failure (returns the mutated in-memory value
    /// even if the write threw). Callers that must report honest success — e.g. the autosave
    /// indicator (OPEN-6) — should use `updateMeetingResult` instead, which surfaces write failures.
    @discardableResult
    func updateMeeting(id: UUID, mutate: (inout Meeting) -> Void) -> Meeting? {
        persistQueue.sync {
            guard var meeting = loadMeetingUnlocked(id: id) else { return nil }
            mutate(&meeting)
            try? saveMeetingUnlocked(meeting)
            return meeting
        }
    }

    /// Outcome of an honest load→mutate→write. Distinguishes "meeting not on disk" from
    /// "write actually failed" so the autosave indicator never claims success after a failed
    /// disk write (OPEN-6 / design B6 honesty).
    enum UpdateOutcome {
        case written(Meeting)   // mutate ran AND the atomic disk write succeeded
        case notFound           // no meeting.json for this id (silent no-op, not an error)
        case writeFailed(Error) // load + mutate ran but the atomic write threw (disk full / perms / I/O)
    }

    /// Load → mutate → atomic write-back that reports the true write outcome. Used by autosave so a
    /// failed write surfaces honestly (orange indicator) instead of a false "已自动保存".
    @discardableResult
    func updateMeetingResult(id: UUID, mutate: (inout Meeting) -> Void) -> UpdateOutcome {
        persistQueue.sync {
            guard var meeting = loadMeetingUnlocked(id: id) else { return .notFound }
            mutate(&meeting)
            do {
                try saveMeetingUnlocked(meeting)
                return .written(meeting)
            } catch {
                return .writeFailed(error)
            }
        }
    }

    /// Launch recovery: any session still marked `.recording` / `.finalizing` / `.summarizing`
    /// is a killed orphan and is downgraded to `.interrupted` so it reappears (deletable,
    /// summarizable, not locked) in the browse list. Content (transcript + source) is preserved.
    ///
    /// MAJOR-2 (integration_audit / OPEN-1): the OLD 60s age guard left a session that crashed
    /// <60s after start permanently stuck at `.recording` — a fake "正在录音" red row that could
    /// never be deleted and locked its detail. This is a single-instance menu-bar app: reconcile
    /// runs once at launch BEFORE any recording starts, and `liveRecordingID` (the recorder's
    /// active meeting, normally nil at launch) is excluded — so there is no in-process false
    /// positive to dodge and the guard was actively harmful. It is removed: ALL orphaned sessions
    /// are reconciled regardless of age.
    ///
    /// Audio recovery is best-effort: re-open the file to read its real duration; if it won't open
    /// AND it is a crash-truncated WAV, rewrite the stale `RIFF`/`data` chunk-size fields from the
    /// actual byte count (§1.2.2 改动2), then re-open. Old `.caf` orphans that can't open keep the
    /// last-flushed manifest duration (graceful degrade — transcript still recovered).
    func reconcileInterruptedRecordings(excluding liveRecordingID: UUID? = nil) {
        persistQueue.sync {
            for meeting in loadAllMeetingsUnlocked() {
                switch meeting.status {
                case .recording, .finalizing, .summarizing: break
                default: continue
                }
                // Never touch the meeting a live recorder currently owns (defensive: at launch the
                // recorder is never recording, so this is normally nil).
                if let live = liveRecordingID, live == meeting.id { continue }
                // MAJOR-1 re-check: reconcile runs async, so a recording may have STARTED after this
                // call was dispatched (after `liveRecordingID` was sampled). Re-read the recorder's
                // live id at write time so an in-progress recording can never be downgraded mid-scan.
                // (Reading two value-typed properties off-main is a benign racy read; the worst case
                // is skipping or not-skipping a single iteration, both of which are safe — a real
                // active recording's id matching means we MUST skip.)
                if MeetingRecorder.shared.hasActiveMeetingLifecycle,
                   MeetingRecorder.shared.activeMeetingID == meeting.id { continue }

                var fixed = meeting
                if let recovered = recoverAudioDuration(for: meeting), recovered > 0 {
                    fixed.duration = recovered
                } else if let url = audioFileURL(for: meeting),
                          url.pathExtension.lowercased() == "wav",
                          let salvaged = salvageWAVHeaderIfNeeded(at: url), salvaged > 0 {
                    // Crash-truncated WAV: header rewritten in place → re-open for the real duration.
                    fixed.duration = recoverAudioDuration(for: meeting) ?? salvaged
                }
                fixed.status = .interrupted
                // R5 provenance: mark this session as recovered so a later successful re-summarize
                // (status → .completed) still keeps a lightweight "曾中断恢复" trace in the export
                // footer (R4 interaction MINOR-2). Additive; nil/false for clean recordings.
                fixed.wasRecovered = true
                try? saveMeetingUnlocked(fixed)
            }
        }
    }

    /// Salvage a crash-truncated WAV whose `RIFF`/`data` chunk-size fields are stale (they are
    /// written at open time with a placeholder size; a clean stop backfills them, a hard kill does
    /// not). The raw PCM bytes are fully on disk — we just rewrite the two UInt32-LE size fields
    /// from the actual file length so `AVAudioFile`/`AVAudioPlayer` can decode it.
    ///
    /// BLOCKER (R4 review): `AVAudioFile(forWriting:)` does NOT write a canonical 44-byte header —
    /// on macOS it emits `JUNK`@12 / `fmt `@48 / `FLLR`@72 / `data`@4088 (PCM body @ 4096), with the
    /// `data` size field left at 0 after a hard kill. The old fixed-offset salvage read "JUNK" where
    /// it expected "fmt " and bailed → real recordings were never salvaged. This walks the actual
    /// RIFF chunk structure from offset 12, locating the `fmt ` and `data` chunks wherever they sit
    /// (skipping `JUNK`/`FLLR`/padding), reads channels/sampleRate/bits from the located `fmt `
    /// chunk, and rewrites the `data` chunk size at its real field offset + the RIFF size at offset 4
    /// — based on the real `data` body offset, not a hardcoded 44. Returns the recovered duration in
    /// seconds, or nil if the file is too short / not RIFF-WAVE / has no `data` chunk.
    ///
    /// Safety: only rewrites when the size fields are actually stale (data-size field doesn't already
    /// equal `fileSize − dataBodyOffset`, OR RIFF size doesn't equal `fileSize − 8`). A healthy
    /// clean-closed file is left byte-for-byte untouched (idempotent). Little-endian throughout.
    /// - Note: writes in place via `FileHandle`.
    @discardableResult
    func salvageWAVHeaderIfNeeded(at url: URL) -> TimeInterval? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let fileSizeNum = attrs[.size] as? NSNumber else { return nil }
        let fileSize = fileSizeNum.intValue
        // Smallest meaningful RIFF/WAVE with a fmt + data chunk header is 44 bytes; require body too.
        guard fileSize > 44 else { return nil }

        guard let handle = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? handle.close() }

        // Read the whole header region up to (but not including) the PCM body. The body can start as
        // far in as 4096 for an AVAudioFile-written WAV, so read a generous prefix; cap at fileSize.
        let prefixLen = min(fileSize, 8192)
        guard let head = try? handle.read(upToCount: prefixLen), head.count == prefixLen else { return nil }
        // FileHandle/Data subscripts are absolute-index based; normalize to a 0-based byte array.
        let bytes = [UInt8](head)
        func u16(_ off: Int) -> UInt16? {
            guard off + 2 <= bytes.count else { return nil }
            return UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8)
        }
        func u32(_ off: Int) -> UInt32? {
            guard off + 4 <= bytes.count else { return nil }
            return UInt32(bytes[off]) | (UInt32(bytes[off + 1]) << 8)
                | (UInt32(bytes[off + 2]) << 16) | (UInt32(bytes[off + 3]) << 24)
        }
        func tag(_ off: Int) -> String? {
            guard off + 4 <= bytes.count else { return nil }
            return String(decoding: bytes[off..<off + 4], as: UTF8.self)
        }

        // Verify "RIFF"...."WAVE" container.
        guard tag(0) == "RIFF", tag(8) == "WAVE" else { return nil }

        // Walk chunks from offset 12: <4-byte id><4-byte LE size><body, padded to even length>.
        // Locate the `fmt ` chunk (for format fields) and the `data` chunk (size field + body).
        var channels = 1
        var sampleRate: Double = 0
        var bitsPerSample = 16
        var dataSizeFieldOffset: Int? = nil   // absolute offset of the `data` chunk's 4-byte size field
        var dataBodyOffset: Int? = nil        // absolute offset where PCM body begins
        var foundFmt = false

        var off = 12
        while off + 8 <= bytes.count {
            guard let id = tag(off), let sizeU = u32(off + 4) else { break }
            let size = Int(sizeU)
            let bodyOff = off + 8

            if id == "fmt " {
                // fmt body: [audioFormat u16][channels u16][sampleRate u32][byteRate u32]
                //           [blockAlign u16][bitsPerSample u16]
                if let ch = u16(bodyOff + 2), let sr = u32(bodyOff + 4), let bps = u16(bodyOff + 14) {
                    channels = max(1, Int(ch))
                    sampleRate = Double(sr)
                    bitsPerSample = max(8, Int(bps))
                    foundFmt = true
                }
            } else if id == "data" {
                dataSizeFieldOffset = off + 4
                dataBodyOffset = bodyOff
                break  // body extends to EOF; stop walking.
            }

            // Advance past this chunk (body + word-alignment padding). A stale 0-size chunk would
            // otherwise stall the walk — but `data` is the only stale one and we break above; the
            // header chunks (JUNK/fmt /FLLR) always carry their real sizes.
            let advance = 8 + size + (size & 1)
            guard advance > 8 else { break }   // defensive: never loop on a zero-size non-data chunk
            off += advance
        }

        guard foundFmt, sampleRate > 0,
              let dataSizeOff = dataSizeFieldOffset, let bodyOff = dataBodyOffset,
              bodyOff <= fileSize else { return nil }

        let dataBytes = fileSize - bodyOff
        let storedDataSize = u32(dataSizeOff).map(Int.init) ?? -1
        let storedRiffSize = u32(4).map(Int.init) ?? -1
        let correctRiffSize = fileSize - 8

        let bytesPerFrame = channels * (bitsPerSample / 8)
        guard bytesPerFrame > 0 else { return nil }
        let frames = dataBytes / bytesPerFrame
        let duration = Double(frames) / sampleRate

        // Already correct (clean stop, or a prior salvage) → no rewrite, just report the duration.
        if storedDataSize == dataBytes && storedRiffSize == correctRiffSize {
            return duration
        }

        // Rewrite RIFF chunk size @ offset 4 and the `data` chunk size at its real field offset.
        func leBytes(_ value: UInt32) -> Data {
            var v = value.littleEndian
            return Data(bytes: &v, count: 4)
        }
        do {
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: leBytes(UInt32(correctRiffSize)))
            try handle.seek(toOffset: UInt64(dataSizeOff))
            try handle.write(contentsOf: leBytes(UInt32(dataBytes)))
            try handle.synchronize()
        } catch {
            return nil
        }

        return duration
    }

    // MARK: - Unlocked helpers (call only inside persistQueue)

    private func saveMeetingUnlocked(_ meeting: Meeting) throws {
        let dir = meetingDirectory(for: meeting)
        let metadataURL = dir.appendingPathComponent("meeting.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(meeting)
        try data.write(to: metadataURL, options: .atomic)  // write-temp-then-rename
    }

    private func loadAllMeetingsUnlocked() -> [Meeting] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: meetingsBaseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return [] }

        var meetings: [Meeting] = []
        for dir in contents {
            let metadataURL = dir.appendingPathComponent("meeting.json")
            guard let data = try? Data(contentsOf: metadataURL) else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let meeting = try? decoder.decode(Meeting.self, from: data) {
                meetings.append(meeting)
            }
        }
        return meetings.sorted { $0.createdAt > $1.createdAt }
    }

    private func loadMeetingUnlocked(id: UUID) -> Meeting? {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: meetingsBaseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        ) else { return nil }

        let suffix = "_" + id.uuidString.prefix(8)
        for dir in contents where dir.lastPathComponent.hasSuffix(suffix) {
            let metadataURL = dir.appendingPathComponent("meeting.json")
            guard let data = try? Data(contentsOf: metadataURL) else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let meeting = try? decoder.decode(Meeting.self, from: data), meeting.id == id {
                return meeting
            }
        }
        return nil
    }

    /// Re-open a meeting's audio (read-only) and return its real duration in seconds. A crash-
    /// truncated AAC container may fail to open → returns nil (caller keeps the manifest duration).
    private func recoverAudioDuration(for meeting: Meeting) -> TimeInterval? {
        guard let url = audioFileURL(for: meeting) else { return nil }
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let sr = f.processingFormat.sampleRate
        guard sr > 0 else { return nil }
        return Double(f.length) / sr
    }

    // MARK: - Storage Stats

    func totalStorageBytes() -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: meetingsBaseDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return 0 }

        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    func totalStorageFormatted() -> String {
        let bytes = totalStorageBytes()
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
