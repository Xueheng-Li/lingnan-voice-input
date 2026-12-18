import Foundation

/// Which iPhone pipeline a watch capture routes into. Raw values are the wire contract — DO NOT rename.
public enum WatchCaptureChannel: String, Codable, CaseIterable, Sendable {
    case voiceMemo = "voiceMemo"   // → VoiceMemo pipeline (default channel)
    case meeting   = "meeting"     // → Meeting pipeline (mic-only, offline in-person)
}

/// Envelope handed alongside the WAV via `WCSession.transferFile(_:metadata:)`.
/// Also persisted as the outbox JSON sidecar. SCHEMA IS LOAD-BEARING for R5/R6.
///
/// Design rationale:
/// - `UUID → String`, `Date → epoch Double`, `enum → rawValue` because WCSession `metadata` is a
///   `[String: Any]` plist payload; sending raw `UUID`/`enum` would crash the transfer. Number /
///   String / Double / Bool are all plist-native.
/// - `init?(metadata:)` is **fail-soft on everything except `captureId`** — captureId is the de-dup
///   identity R5/R6 keys on, so its absence is the only fatal case. A schema bump that adds fields
///   leaves old decoders intact; a missing channel degrades to `.voiceMemo` rather than dropping audio.
/// - The struct is `Codable` so the outbox sidecar (`{captureId}.json`) uses the same type via
///   `JSONEncoder`/`JSONDecoder` — one source of truth, two serializations (JSON on disk, plist dict
///   on the wire). Pure `import Foundation` so it compiles clean on iOS + watchOS.
public struct WatchCaptureMetadata: Codable, Equatable, Sendable {

    public let captureId: UUID            // stable de-dup key across retries
    public let channel: WatchCaptureChannel
    public let recordedAt: Date           // when recording started (UTC instant)
    public let durationSeconds: Double
    public let sampleRate: Int            // 16000
    public let channels: Int              // 1
    public let schemaVersion: Int         // current = 1

    // MARK: R2 — progressive-chunking extension (OPTIONAL, backward compatible)
    //
    // `seq`/`isFinal` are nil for every legacy single-file capture (no keys on the wire / sidecar).
    // A nil-seq capture is the WHOLE take and routes through the UNCHANGED single-file ingest path.
    // SEMANTICS when present:
    //   - `seq`     : 0-based chunk ordinal within one captureId. seq 0 = first chunk (mints the object).
    //   - `isFinal` : true on the LAST chunk of a multi-chunk capture (and on the single full-file
    //                 fallback the watch still sends at Finish). Triggers finalization once all seqs present.
    // The single-file (nil) case is semantically equivalent to seq 0 + isFinal true, but is deliberately
    // kept on its own untouched code path so default behavior is byte-for-byte unchanged.
    public let seq: Int?                  // nil = legacy single-file capture (whole take)
    public let isFinal: Bool?             // nil = legacy single-file capture (whole take)

    public static let currentSchemaVersion = 1

    public init(captureId: UUID,
                channel: WatchCaptureChannel,
                recordedAt: Date,
                durationSeconds: Double,
                sampleRate: Int = 16_000,
                channels: Int = 1,
                schemaVersion: Int = WatchCaptureMetadata.currentSchemaVersion,
                seq: Int? = nil,
                isFinal: Bool? = nil) {
        self.captureId = captureId
        self.channel = channel
        self.recordedAt = recordedAt
        self.durationSeconds = durationSeconds
        self.sampleRate = sampleRate
        self.channels = channels
        self.schemaVersion = schemaVersion
        self.seq = seq
        self.isFinal = isFinal
    }

    /// Convenience: is this metadata part of a progressive multi-chunk capture? (seq present)
    public var isChunked: Bool { seq != nil }

    // MARK: WCSession metadata dictionary keys (the wire keys — stable strings)
    private enum MetaKey {
        static let captureId       = "captureId"        // String (UUID.uuidString)
        static let channel         = "channel"          // String (rawValue)
        static let recordedAt      = "recordedAt"       // Double (epoch seconds since 1970)
        static let durationSeconds = "durationSeconds"  // Double
        static let sampleRate      = "sampleRate"       // Int
        static let channels        = "channels"         // Int
        static let schemaVersion   = "schemaVersion"    // Int
        static let seq             = "seq"              // Int  (OPTIONAL; absent on legacy single-file)
        static let isFinal         = "isFinal"          // Bool (OPTIONAL; absent on legacy single-file)
    }

    /// WCSession metadata accepts ONLY property-list types (String/Number/Date/Data/Array/Dict/Bool).
    /// We deliberately encode UUID→String, Date→epoch Double, enum→rawValue so the dict is
    /// trivially plist-safe and version-tolerant.
    public func toMetadataDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            MetaKey.captureId:       captureId.uuidString,
            MetaKey.channel:         channel.rawValue,
            MetaKey.recordedAt:      recordedAt.timeIntervalSince1970,
            MetaKey.durationSeconds: durationSeconds,
            MetaKey.sampleRate:      sampleRate,
            MetaKey.channels:        channels,
            MetaKey.schemaVersion:   schemaVersion
        ]
        // R2: only emit the chunk keys when present, so a legacy single-file capture's wire dict is
        // byte-for-byte identical to pre-R2 (a nil-seq decode on the other end reproduces today exactly).
        if let seq { dict[MetaKey.seq] = seq }
        if let isFinal { dict[MetaKey.isFinal] = isFinal }
        return dict
    }

    /// Defensive decoder. Returns nil ONLY if the irreplaceable identity (captureId) is missing/malformed.
    /// Everything else falls back to sane defaults so a future schema bump never hard-fails ingest.
    public init?(metadata: [String: Any]) {
        guard
            let idString = metadata[MetaKey.captureId] as? String,
            let id = UUID(uuidString: idString)
        else { return nil }

        self.captureId = id

        // channel: unknown/missing → .voiceMemo (safest default container)
        if let raw = metadata[MetaKey.channel] as? String,
           let ch = WatchCaptureChannel(rawValue: raw) {
            self.channel = ch
        } else {
            self.channel = .voiceMemo
        }

        // recordedAt: epoch Double preferred; tolerate a real Date too (defensive).
        if let epoch = metadata[MetaKey.recordedAt] as? Double {
            self.recordedAt = Date(timeIntervalSince1970: epoch)
        } else if let date = metadata[MetaKey.recordedAt] as? Date {
            self.recordedAt = date
        } else {
            self.recordedAt = Date()
        }

        self.durationSeconds = (metadata[MetaKey.durationSeconds] as? Double) ?? 0
        self.sampleRate      = (metadata[MetaKey.sampleRate] as? Int) ?? 16_000
        self.channels        = (metadata[MetaKey.channels] as? Int) ?? 1
        self.schemaVersion   = (metadata[MetaKey.schemaVersion] as? Int) ?? 1

        // R2: chunk fields are OPTIONAL — absent keys decode to nil, which the ingestor treats
        // EXACTLY as a legacy whole-take capture. A dict carrying them opts into the chunk path.
        self.seq             = metadata[MetaKey.seq] as? Int
        self.isFinal         = metadata[MetaKey.isFinal] as? Bool
    }
}
