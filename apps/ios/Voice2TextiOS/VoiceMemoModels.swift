import Foundation

/// 语音备忘的状态 — 与 Meeting 的 status 对齐，用于崩溃恢复 / 孤儿清理判定
enum VoiceMemoStatus: String, Codable {
    case recording        // 正在录音
    case transcribing     // 已停录，等待最后一段 ASR
    case completed        // 正常完成（默认值，向后兼容）
    case failed           // 启动期 recoverOrphans 降级
}

/// A single voice memo with raw transcript and optional AI-organized content
struct VoiceMemo: Codable, Identifiable, Hashable {
    let id: UUID
    var title: String
    let createdAt: Date
    var rawTranscript: String
    var organizedContent: String?
    var organizingModel: String?
    var tags: [String]?
    // R2 新增字段（全部 Optional，向后兼容旧 memo.json）
    var audioFileName: String?       // 录音文件名（在 memo 目录内）
    var duration: TimeInterval?      // 录音时长（秒）
    var status: VoiceMemoStatus?     // 录音/转写状态
    // R5: Watch capture de-dup key (nil for phone-recorded memos). Optional Codable →
    // missing key in existing memo.json decodes as nil, fully backward-compatible.
    // Deliberately NOT part of ==/hash (see below).
    var watchCaptureId: UUID?

    // Cached formatters (DateFormatter is expensive to create)
    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let directoryFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return f
    }()

    var dateFormatted: String {
        Self.displayFormatter.string(from: createdAt)
    }

    var directoryName: String {
        Self.directoryFormatter.string(from: createdAt)
    }

    var wordCount: Int { rawTranscript.count }

    var preview: String {
        String(rawTranscript.prefix(100))
    }

    init(rawTranscript: String, title: String = "", status: VoiceMemoStatus? = nil) {
        self.id = UUID()
        self.createdAt = Date()
        self.rawTranscript = rawTranscript
        self.title = title.isEmpty ? "语音备忘" : title
        self.status = status
    }

    /// R5: Watch-ingest init. Lets the ingestor set `createdAt = recordedAt`, the
    /// duration, and the de-dup id explicitly (the default init hardcodes id/createdAt
    /// and cannot carry watchCaptureId/duration).
    init(watchCaptureId: UUID,
         createdAt: Date,
         duration: TimeInterval,
         status: VoiceMemoStatus,
         rawTranscript: String = "",
         title: String = "⌚ 手表备忘") {   // R7 Flag B: provenance placeholder (parity with Meeting "⌚ 手表录音")
        self.id = UUID()
        self.createdAt = createdAt
        self.rawTranscript = rawTranscript
        self.title = title.isEmpty ? "语音备忘" : title
        self.duration = duration
        self.status = status
        self.watchCaptureId = watchCaptureId
        self.audioFileName = nil          // stamped after the WAV is moved into place
    }

    /// True if a real (non-empty) audio file exists in the memo directory.
    /// Cheap-ish: one FileManager attribute call per row; called from List rows so
    /// we keep the work to header attribute lookups, not data reads.
    var audioFileExists: Bool {
        VoiceMemoStorage.shared.hasAudioFile(for: self)
    }

    /// True iff the memo is "orphan-looking" from a UI perspective:
    /// no transcript, no organized content, no tags AND no audio file.
    /// Used by list view to render the dimmed "未保存音频" row.
    var isUIOrphan: Bool {
        let raw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let org = (organizedContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTags = !(tags ?? []).isEmpty
        return raw.isEmpty && org.isEmpty && !hasTags && !audioFileExists
    }

    /// R3: list-layer "show as orphan" final judgement.
    /// = isUIOrphan OR (status == .failed AND no transcript AND no audio).
    /// Mirrors `VoiceMemoStorage.isOrphan` (cleanup version) minus the 60s window —
    /// list UI wants to dim a freshly-failed empty recording immediately.
    var isOrphan: Bool {
        if isUIOrphan { return true }
        if status == .failed,
           rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (organizedContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (tags ?? []).isEmpty,
           !audioFileExists {
            return true
        }
        return false
    }

    /// Draft (未审): has audio or some content but UI considers it incomplete.
    /// Currently we mark a memo as draft when transcript is empty but it is NOT
    /// a UI orphan (i.e. there is audio on disk OR organizedContent / tags).
    var isUIDraft: Bool {
        let raw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.isEmpty else { return false }
        return !isUIOrphan
    }

    /// R7 Flag A: a Watch-origin memo whose deferred AI pipeline (ingest ASR or the
    /// reconciler's LLM step) has not yet reached `.completed`. Mirrors Meeting's R6
    /// dual-gate: such a memo is "AI 整理中…", NOT a 未审 draft. Used by the list to
    /// (i) show an honest in-progress subtitle and (ii) suppress the misleading
    /// "未审" badge while the pipeline is still working.
    var isWatchInProgress: Bool {
        guard watchCaptureId != nil else { return false }
        if status == .transcribing { return true }
        // Defensive: still claimed by ingest / reconciler even if the persisted
        // status field lags (parity with MeetingRecordView's registry-lock gate).
        return ActiveRecordingRegistry.shared.isLocked(memo: id)
    }

    // Hashable by id
    static func == (lhs: VoiceMemo, rhs: VoiceMemo) -> Bool {
        lhs.id == rhs.id
        && lhs.title == rhs.title
        && lhs.tags == rhs.tags
        && lhs.organizedContent == rhs.organizedContent
        && lhs.organizingModel == rhs.organizingModel
    }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension Notification.Name {
    static let voiceMemoDidUpdate = Notification.Name("voiceMemoDidUpdate")
}

enum VoiceMemoTextMerge {
    static func normalizedSegment(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func append(existing: String, newSegment: String) -> String? {
        guard let normalized = normalizedSegment(newSegment) else { return nil }
        let current = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty {
            return normalized
        }
        return current + "\n" + normalized
    }
}
