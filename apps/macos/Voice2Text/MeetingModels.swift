import Foundation

// Meeting status enum
enum MeetingStatus: String, Codable, Sendable {
    case recording
    case finalizing
    case summarizing
    case completed
    case failed
    /// A session whose recording was interrupted (crash / kill / power loss) and was downgraded
    /// from `.recording`/`.finalizing`/`.summarizing` to `.interrupted` by launch-time recovery
    /// (`reconcileInterruptedRecordings`). Distinct from `.failed` (ASR failure): content is
    /// preserved, the session is just "not cleanly finished".
    case interrupted

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        switch rawValue {
        case "recording":
            self = .recording
        case "transcribing", "finalizing":
            self = .finalizing
        case "summarizing":
            self = .summarizing
        case "completed":
            self = .completed
        case "failed":
            self = .failed
        case "interrupted":
            self = .interrupted
        default:
            // Backward / forward compatible: unknown status (old data, or a future case read by
            // an older build) degrades to .completed rather than throwing, so legacy / new JSON
            // never fails to decode.
            self = .completed
        }
    }

    /// A meeting whose recorder is still writing its directory (`.recording` / `.finalizing`).
    /// Deleting or editing such a meeting from the browse window races the active recorder and can
    /// corrupt the on-disk recording — so write operations (delete / title edit) must be gated off.
    /// Pure predicate (unit-tested) reused by both delete entry points + the read-only banner.
    var isActiveRecordingSession: Bool {
        self == .recording || self == .finalizing
    }

    /// Whether the browse UI may delete a meeting with this status. Mirrors `isActiveRecordingSession`
    /// (never delete an actively-recording / finalizing meeting). Pure + unit-tested.
    var canDelete: Bool { !isActiveRecordingSession }
}

/// The dominant audio source of a transcript segment. macOS dual-stream recording semantics
/// (system audio = the other party / microphone = me). Assigned by the dominant-RMS attribution
/// algorithm when a segment is finalized; legacy data decodes to `.unknown`.
enum TranscriptSource: String, Codable, Sendable {
    case microphone   // me (microphone dominant)
    case system       // the other party (system audio dominant)
    case mixed        // both speaking (cross-talk)
    case unknown      // undecidable / legacy data / both silent

    /// Custom decode: any unknown/missing raw value safely degrades to `.unknown`, so old JSON
    /// (no source key, or a future case) never fails to decode.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TranscriptSource(rawValue: raw) ?? .unknown
    }

    /// Short Chinese label for UI (R3 rendering). Defined here so the model layer needn't change later.
    var displayLabel: String {
        switch self {
        case .microphone: return "我"
        case .system:     return "对方"
        case .mixed:      return "双方"
        case .unknown:    return ""
        }
    }
}

// A single transcription segment
struct TranscriptSegment: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let index: Int           // order in the full transcript
    let startTime: TimeInterval  // seconds from start of recording
    let endTime: TimeInterval
    let text: String
    let source: TranscriptSource  // dominant audio source (me / other / both / unknown)
    /// Diarization speaker id (e.g. "spk_0"); nil = never diarized / unknown. Orthogonal to `source`:
    /// diarization stamps this WITHOUT ever altering text/source/times (transcribe-then-align). `var`
    /// so the pure merge can stamp it in place; legacy JSON (no key) → nil; nil encode omits the key.
    var speaker: String?

    init(index: Int, startTime: TimeInterval, endTime: TimeInterval, text: String,
         source: TranscriptSource = .unknown, speaker: String? = nil) {
        self.id = UUID()
        self.index = index
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.source = source
        self.speaker = speaker
    }

    enum CodingKeys: String, CodingKey { case id, index, startTime, endTime, text, source, speaker }

    // Custom decode: legacy JSON (no `source`/`speaker` key) → .unknown / nil. Synthesized encode
    // still writes `source` (CodingKeys explicit) and omits `speaker` when nil (encodeIfPresent
    // semantics for Optional) → never-diarized meeting JSON stays byte-identical.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.index = try c.decode(Int.self, forKey: .index)
        self.startTime = try c.decode(TimeInterval.self, forKey: .startTime)
        self.endTime = try c.decode(TimeInterval.self, forKey: .endTime)
        self.text = try c.decode(String.self, forKey: .text)
        self.source = try c.decodeIfPresent(TranscriptSource.self, forKey: .source) ?? .unknown
        self.speaker = try c.decodeIfPresent(String.self, forKey: .speaker)
    }
}

// Meeting summary generated by LLM
struct MeetingSummary: Codable, Sendable {
    let overview: String
    let keyPoints: [String]
    let decisions: [String]
    let actionItems: [ActionItem]
    let followUps: [String]
    let generatedAt: Date
    let model: String  // which LLM model was used
}

struct ActionItem: Codable, Identifiable, Sendable {
    let id: UUID
    let description: String
    let assignee: String?
    let deadline: String?

    init(description: String, assignee: String? = nil, deadline: String? = nil) {
        self.id = UUID()
        self.description = description
        self.assignee = assignee
        self.deadline = deadline
    }
}

// Main Meeting model - stored as JSON file.
// `Sendable` (MAJOR-4): every stored property is an immutable-by-construction value type whose
// element types are already `Sendable` (TranscriptSegment / MeetingSummary / ActionItem /
// MeetingStatus). Declaring it here lets the export coordinator hand a Meeting value snapshot
// across the `Task.detached` actor boundary without an unchecked-Sendable hole (Swift 6 strict
// concurrency safe). Behavior is identical today.
struct Meeting: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var title: String
    let createdAt: Date
    var duration: TimeInterval  // total recording duration in seconds
    var status: MeetingStatus
    var audioFileName: String?  // "recording.caf" or "recording.wav"
    var segments: [TranscriptSegment]
    var summary: MeetingSummary?
    /// Most recent incremental flush time (crash-recovery diagnostics + debugging). nil for
    /// legacy data and freshly created meetings.
    var lastFlushedAt: Date?
    /// Number of segments that were queued for ASR but failed to transcribe (partial data loss).
    /// Set when finalization reports `failedSegmentCount > 0`. Drives the failed-segment honesty
    /// signal that must SURVIVE status convergence: a `.failed`→`.completed` convergence is only
    /// allowed when this is 0 (no lost audio); a meeting with `failedSegmentCount > 0` keeps a
    /// visible "有失败分段" banner/indicator even after a good summary lands (UI MAJOR-1). nil/0 for
    /// legacy data and clean recordings.
    var failedSegmentCount: Int?

    /// True when some audio segments were queued for ASR but never transcribed — i.e. real,
    /// unrecoverable transcript loss the user should keep seeing regardless of status.
    var hasFailedSegments: Bool { (failedSegmentCount ?? 0) > 0 }

    /// Provenance flag (R5): set to `true` by launch-time recovery (`reconcileInterruptedRecordings`)
    /// when a killed orphan was downgraded to `.interrupted`. UNLIKE `status`, this is NOT cleared
    /// when the meeting is later re-summarized and converges to `.completed` — so a recovered
    /// session keeps a lightweight "曾中断恢复" provenance trace in the EXPORT footer even after it
    /// reads as completed (R4 interaction MINOR-2 / R5 plan #3). nil/false for legacy data and
    /// sessions that finished cleanly.
    var wasRecovered: Bool? = nil

    /// Diarization display-name map: speaker id ("spk_0") → user-facing name ("张三"). Decoupled from
    /// each segment's `speaker` id so a re-diarize (which re-stamps `spk_*` ids) keeps user renames.
    /// nil = never diarized; nil encode omits the key → legacy JSON stays byte-identical (R2).
    var speakerNames: [String: String]? = nil

    /// True when this meeting was recovered from an interrupted recording at some point (live
    /// `.interrupted` status OR the persisted provenance flag). Drives the export provenance note.
    var didRecoverFromInterruption: Bool { status == .interrupted || (wasRecovered ?? false) }

    // Computed
    var fullTranscript: String {
        segments.sorted { $0.index < $1.index }.map(\.text).joined(separator: "\n")
    }

    /// True when at least one segment has a usable source attribution (non-`.unknown`). Drives
    /// whether summarization runs the source-aware prompt branch.
    var hasSourceLabels: Bool {
        segments.contains { $0.source != .unknown }
    }

    /// Transcript serialized for the LLM with per-segment source prefixes. Only differs from
    /// `fullTranscript` when `hasSourceLabels` is true. Rules: `.microphone`→「我：」,
    /// `.system`→「对方：」, `.mixed`→「双方：」, `.unknown`→ no prefix (bare text). Consecutive
    /// same-source segments only label on the first line of each run (fewer tokens + more natural).
    /// `fullTranscript` is intentionally left unchanged so export/copy semantics stay stable.
    var sourceTaggedTranscript: String {
        let sorted = segments.sorted { $0.index < $1.index }
        var lines: [String] = []
        var lastSource: TranscriptSource? = nil
        for seg in sorted {
            let label: String
            switch seg.source {
            case .microphone: label = "我"
            case .system:     label = "对方"
            case .mixed:      label = "双方"
            case .unknown:    label = ""
            }
            if seg.source != .unknown, seg.source != lastSource {
                lines.append("\(label)：\(seg.text)")
            } else {
                lines.append(seg.text)
            }
            lastSource = seg.source
        }
        return lines.joined(separator: "\n")
    }

    /// Transcript serialized for the LLM with per-segment SPEAKER prefixes (person identity), used
    /// when ≥2 distinct speakers were detected. Each speaker-run's first line is prefixed with
    /// `[displayName]` (resolves through `speakerNames`, else "说话人 N"); consecutive same-speaker
    /// segments only label on the first line. Mirrors `sourceTaggedTranscript` exactly but on the
    /// speaker dimension. `fullTranscript` / `sourceTaggedTranscript` stay untouched (non-destructive;
    /// export/copy semantics unchanged). Speaker attribution is strictly more specific than source,
    /// so the summary call site prefers this over `sourceTaggedTranscript` when speakers exist.
    var speakerTaggedTranscript: String {
        let sorted = segments.sorted { $0.index < $1.index }
        var lines: [String] = []
        var lastSpeaker: String? = nil
        for seg in sorted {
            let resolved = displayName(forSpeaker: seg.speaker)   // nil for nil / "unknown"
            if let name = resolved, seg.speaker != lastSpeaker {
                // Format parity with iOS fullTranscript: `[name] text` (space after `]`).
                lines.append("[\(name)] \(seg.text)")
            } else {
                lines.append(seg.text)
            }
            lastSpeaker = seg.speaker
        }
        return lines.joined(separator: "\n")
    }

    var directoryName: String {
        let formatter = DateFormatter()
        // Pin locale + calendar so the directory name is stable across system region settings
        // (the reconcile write-back path must hit the orphan's ORIGINAL directory — MINOR-6).
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        return formatter.string(from: createdAt)
    }

    var durationFormatted: String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return String(format: "%d:%02d:%02d", hours, mins, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    var dateFormatted: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: createdAt)
    }

    var wordCount: Int {
        fullTranscript.count  // Chinese characters count
    }

    init(title: String = "") {
        self.id = UUID()
        self.title = title
        self.createdAt = Date()
        self.duration = 0
        self.status = .recording
        self.segments = []
        self.lastFlushedAt = nil
        self.failedSegmentCount = nil
    }

    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, duration, status, audioFileName, segments, summary, lastFlushedAt
        case failedSegmentCount, wasRecovered, speakerNames
    }

    // Custom decode: every new/optional field uses decodeIfPresent so legacy JSON (no status /
    // no lastFlushedAt / no source) decodes without throwing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.duration = try c.decode(TimeInterval.self, forKey: .duration)
        self.status = try c.decodeIfPresent(MeetingStatus.self, forKey: .status) ?? .completed
        self.audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName)
        self.segments = try c.decodeIfPresent([TranscriptSegment].self, forKey: .segments) ?? []
        self.summary = try c.decodeIfPresent(MeetingSummary.self, forKey: .summary)
        self.lastFlushedAt = try c.decodeIfPresent(Date.self, forKey: .lastFlushedAt)
        self.failedSegmentCount = try c.decodeIfPresent(Int.self, forKey: .failedSegmentCount)
        self.wasRecovered = try c.decodeIfPresent(Bool.self, forKey: .wasRecovered)
        self.speakerNames = try c.decodeIfPresent([String: String].self, forKey: .speakerNames)
    }

    // Hashable conformance (by id only)
    static func == (lhs: Meeting, rhs: Meeting) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - Speaker (diarization) helpers — pure, shared by bubble / roster / legend

extension Meeting {
    /// True when at least one segment carries a real (non-nil) speaker id. Drives whether the
    /// speaker dimension / roster entry renders. nil/"unknown" segments don't count.
    var hasSpeakerLabels: Bool { segments.contains { $0.speaker != nil } }

    /// Speaker ids that actually appear, ordered by first appearance (segment index ascending) and
    /// stable across opens. Excludes nil / "unknown". Used by roster list + order-based default
    /// names + order-based color assignment.
    var detectedSpeakerIDs: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for seg in segments.sorted(by: { $0.index < $1.index }) {
            if let s = seg.speaker, s != "unknown", !seen.contains(s) {
                seen.insert(s); ordered.append(s)
            }
        }
        return ordered
    }

    /// Number of distinct detected speakers.
    var speakerCount: Int { detectedSpeakerIDs.count }

    /// Resolved display name for a speaker id: user name if set & non-blank, else "说话人 N" by
    /// appearance order (1-based). nil / "unknown" → nil (caller falls back to the source axis).
    func displayName(forSpeaker spkId: String?) -> String? {
        guard let id = spkId, id != "unknown" else { return nil }
        if let name = speakerNames?[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        let order = detectedSpeakerIDs.firstIndex(of: id) ?? 0
        return "说话人 \(order + 1)"
    }

    /// Stable palette index for a speaker id, by appearance order modulo the palette size. nil for
    /// nil / unknown / never-appearing ids. Rename never changes the color; only re-diarize can.
    func colorIndex(forSpeaker spkId: String?) -> Int? {
        guard let id = spkId, let i = detectedSpeakerIDs.firstIndex(of: id) else { return nil }
        return i % SpeakerPalette.count
    }
}

// MARK: - Speaker color palette (8 hues; deliberately skips pure green/blue — reserved for 我/对方)

import SwiftUI

/// 8 distinct, dark-mode-safe system hues for diarization speakers. Green & blue are intentionally
/// excluded because the source axis (我=green / 对方=blue) already owns them. Index assignment is
/// order-based (see `Meeting.colorIndex(forSpeaker:)`) so it is stable & deterministic.
enum SpeakerPalette {
    static let colors: [Color] = [
        .indigo, .teal, .orange, .pink, .brown, .purple, .mint, .cyan
    ]
    static var count: Int { colors.count }

    /// Color for a palette index (wraps via modulo, so any Int is safe).
    static func color(at index: Int) -> Color {
        guard !colors.isEmpty else { return .secondary }
        let i = ((index % colors.count) + colors.count) % colors.count
        return colors[i]
    }
}
