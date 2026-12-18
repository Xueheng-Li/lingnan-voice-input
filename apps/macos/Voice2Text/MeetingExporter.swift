import Foundation
import AppKit
import UniformTypeIdentifiers

// MARK: - Export Format

/// macOS export targets. Ported from iOS `DocumentExporter.ExportFormat` minus `.image`/`.html`
/// (no WKWebView screenshot path on macOS in R3). All three formats are pure-Foundation.
enum ExportFormat: String, CaseIterable, Identifiable {
    case plainText, markdown, docx

    var id: String { rawValue }

    var label: String {
        switch self {
        case .plainText: return "纯文本 (.txt)"
        case .markdown:  return "Markdown (.md)"
        case .docx:      return "Word (.docx)"
        }
    }

    var fileExtension: String {
        switch self {
        case .plainText: return "txt"
        case .markdown:  return "md"
        case .docx:      return "docx"
        }
    }

    /// UTType for NSSavePanel.allowedContentTypes. md has no system UTType → use plainText and let
    /// the suggested filename carry the `.md` suffix. docx → the OOXML word UTType (with fallback).
    var utType: UTType {
        switch self {
        case .plainText: return .plainText
        case .markdown:  return .plainText
        case .docx:
            return UTType("org.openxmlformats.wordprocessingml.document")
                ?? UTType(filenameExtension: "docx")
                ?? .data
        }
    }
}

// MARK: - Export Engine (pure functions — no NSSavePanel / disk side effects → unit-testable)

/// Assembles + serializes one meeting's exportable content. The content is always:
/// AI minutes (all 5 sections) + a source-tagged transcript (我/对方/双方 prefixes via R1
/// attribution; old meetings with no source labels degrade to plain timestamped transcript).
enum MeetingExporter {

    // MARK: Content assembly

    /// Source-tagged, timestamped transcript for export/copy (richer than the LLM prompt string).
    /// Rules mirror `Meeting.sourceTaggedTranscript`: `.microphone`→「我：」, `.system`→「对方：」,
    /// `.mixed`→「双方：」, `.unknown`→ no prefix. Consecutive same-source segments only label on the
    /// first line of each run. Each line carries a `[mm:ss - mm:ss]` timestamp.
    /// Backward compat: an all-`.unknown` meeting degrades to bare `[time] text` (no 我/对方 prefix).
    static func formatTranscript(_ meeting: Meeting) -> String {
        let sorted = meeting.segments.sorted { $0.index < $1.index }
        guard !sorted.isEmpty else { return "" }
        var lines: [String] = []
        var lastSource: TranscriptSource? = nil
        for seg in sorted {
            let time = "[\(formatClock(seg.startTime)) - \(formatClock(seg.endTime))]"
            if seg.source != .unknown, seg.source != lastSource {
                lines.append("\(time) \(seg.source.displayLabel)：\(seg.text)")
            } else {
                lines.append("\(time) \(seg.text)")
            }
            lastSource = seg.source
        }
        return lines.joined(separator: "\n")
    }

    /// AI minutes rendered as Markdown — all 5 sections (overview / keyPoints / decisions /
    /// actionItems / followUps). Empty sections are omitted. This is now the single source of truth
    /// for the exported summary structure (the legacy `MeetingStorage.exportFiles` was removed).
    static func formatSummary(_ summary: MeetingSummary) -> String {
        var text = "## 会议摘要\n\n"
        text += "### 概述\n\(sanitizeSummaryText(summary.overview))\n\n"
        if !summary.keyPoints.isEmpty {
            text += "### 要点\n"
            for point in summary.keyPoints { text += "- \(sanitizeSummaryText(point))\n" }
            text += "\n"
        }
        if !summary.decisions.isEmpty {
            text += "### 决定事项\n"
            for d in summary.decisions { text += "- \(sanitizeSummaryText(d))\n" }
            text += "\n"
        }
        if !summary.actionItems.isEmpty {
            text += "### 行动项\n"
            for item in summary.actionItems {
                text += "- \(sanitizeSummaryText(item.description))"
                if let a = item.assignee, !a.isEmpty { text += "（负责人：\(sanitizeSummaryText(a))）" }
                if let d = item.deadline, !d.isEmpty { text += " [截止：\(sanitizeSummaryText(d))]" }
                text += "\n"
            }
            text += "\n"
        }
        if !summary.followUps.isEmpty {
            text += "### 待跟进\n"
            for f in summary.followUps { text += "- \(sanitizeSummaryText(f))\n" }
            text += "\n"
        }
        return text
    }

    /// OPEN-22: neutralize markdown markers inside LLM-supplied summary text so a keyPoint/decision
    /// that itself begins with `## `, `### `, `# `, `- `, or `> ` is not re-parsed as a heading /
    /// list / quote by the downstream `plainTextFromMarkdown` / DOCX line classifier (which would
    /// mis-render the structure — wrong heading levels, phantom bullets). Flattens embedded newlines
    /// to spaces (the summary is rendered one logical line per item) and strips a leading marker.
    /// Transcript lines are immune (always `[mm:ss]`-prefixed); only the summary body needs this.
    static func sanitizeSummaryText(_ raw: String) -> String {
        // Collapse any embedded CR/LF to a single space so a multi-line value can't break the
        // single-line section structure (a stray `\n## x` would otherwise become a real heading).
        var s = raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        // Strip leading block-level markers so the value renders as plain text, not structure.
        // MINOR-4 (R4 review): loop until no marker remains so a doubly-prefixed injection
        // (e.g. "## - text" → "- text" → "text") cannot leak a residual marker into the classifier.
        let markers = ["### ", "## ", "# ", "> ", "- ", "* ", "+ "]
        var changed = true
        while changed {
            changed = false
            let leading = s.drop { $0 == " " }
            for marker in markers where leading.hasPrefix(marker) {
                let prefixSpaces = s.prefix { $0 == " " }
                s = String(prefixSpaces) + String(leading.dropFirst(marker.count))
                changed = true
                break
            }
        }
        return s
    }

    /// Single Markdown document: title + meta + (minutes) + (transcript). docx/txt serializers
    /// derive from this. `includeSummary` is ignored when the meeting has no summary.
    static func composeMarkdown(for meeting: Meeting,
                                includeSummary: Bool,
                                includeTranscript: Bool) -> String {
        var md = "# \(meeting.title.isEmpty ? "会议记录" : meeting.title)\n\n"
        md += "\(meeting.dateFormatted) · 时长 \(meeting.durationFormatted) · \(meeting.wordCount)字\n\n"

        if meeting.status == .interrupted {
            md += "> （本次会议录制中断，内容为已保留部分）\n\n"
        }

        if includeSummary, let summary = meeting.summary {
            md += formatSummary(summary)
        }

        if includeTranscript {
            let transcript = formatTranscript(meeting)
            if !transcript.isEmpty {
                md += "## 完整转写\n\n\(transcript)\n"
            }
        }

        // R5 provenance footer: a recovered (`.interrupted`) session that was later successfully
        // re-summarized converges to `.completed`, so the top "录制中断" note no longer fires. Keep a
        // lightweight, text-only trace in the footer so the export still tells the reader the audio
        // /transcript may be a salvaged-and-resumed remnant (R4 interaction MINOR-2 / R5 plan #3).
        if meeting.status != .interrupted, meeting.wasRecovered == true {
            md += "\n---\n\n> （本次会议曾因录制中断被恢复，内容为已保留部分）\n"
        }
        return md
    }

    // MARK: Serialization

    static func data(for meeting: Meeting,
                     format: ExportFormat,
                     includeSummary: Bool,
                     includeTranscript: Bool) throws -> Data {
        let md = composeMarkdown(for: meeting,
                                 includeSummary: includeSummary,
                                 includeTranscript: includeTranscript)
        switch format {
        case .plainText: return Data(plainTextFromMarkdown(md).utf8)
        case .markdown:  return Data(md.utf8)
        case .docx:      return generateDOCX(title: meeting.title.isEmpty ? "会议记录" : meeting.title,
                                             date: meeting.createdAt, markdown: md)
        }
    }

    /// Plain-text version of the Markdown: drops heading markers (`#`/`##`/`###`) and list markers
    /// (`- `), keeps text + structure. Used for .txt and clipboard.
    static func plainTextFromMarkdown(_ markdown: String) -> String {
        var out: [String] = []
        for raw in markdown.components(separatedBy: "\n") {
            var line = raw
            // strip blockquote marker
            if line.hasPrefix("> ") { line = String(line.dropFirst(2)) }
            // strip heading markers (longest first)
            if line.hasPrefix("### ") { line = String(line.dropFirst(4)) }
            else if line.hasPrefix("## ") { line = String(line.dropFirst(3)) }
            else if line.hasPrefix("# ") { line = String(line.dropFirst(2)) }
            // strip unordered-list marker → bullet
            else if line.hasPrefix("- ") { line = "• " + String(line.dropFirst(2)) }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    /// Default filename: `<sanitized title>_<yyyy-MM-dd_HHmm>.<ext>`. Title empty → "会议记录".
    static func defaultFilename(for meeting: Meeting, format: ExportFormat) -> String {
        let base = sanitizeFilename(meeting.title.isEmpty ? "会议记录" : meeting.title)
        return "\(base)_\(meeting.directoryName).\(format.fileExtension)"
    }

    /// Default filename for the raw audio export, preserving the source extension.
    static func defaultAudioFilename(for meeting: Meeting, ext: String) -> String {
        let base = sanitizeFilename(meeting.title.isEmpty ? "会议记录" : meeting.title)
        return "\(base)_\(meeting.directoryName).\(ext)"
    }

    // MARK: - DOCX Generator (ported verbatim from iOS DocumentExporter — pure Foundation OOXML zip)

    static func generateDOCX(title: String, date: Date, markdown: String) -> Data {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let dateStr = dateFormatter.string(from: date)

        var bodyXML = ""

        // Title paragraph
        bodyXML += """
        <w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr>\
        <w:r><w:rPr><w:b/><w:sz w:val="48"/></w:rPr>\
        <w:t xml:space="preserve">\(xmlEscape(title))</w:t></w:r></w:p>
        """

        // Date paragraph
        bodyXML += """
        <w:p><w:r><w:rPr><w:color w:val="888888"/><w:sz w:val="20"/></w:rPr>\
        <w:t xml:space="preserve">\(xmlEscape(dateStr))</w:t></w:r></w:p>
        """

        let lines = markdown.components(separatedBy: "\n")
        var inList = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("### ") {
                if inList { inList = false }
                let heading = String(trimmed.dropFirst(4))
                bodyXML += """
                <w:p><w:pPr><w:pStyle w:val="Heading2"/></w:pPr>\
                <w:r><w:rPr><w:b/><w:sz w:val="24"/></w:rPr>\
                <w:t xml:space="preserve">\(xmlEscape(heading))</w:t></w:r></w:p>
                """
            } else if trimmed.hasPrefix("## ") {
                if inList { inList = false }
                let heading = String(trimmed.dropFirst(3))
                bodyXML += """
                <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr>\
                <w:r><w:rPr><w:b/><w:sz w:val="28"/></w:rPr>\
                <w:t xml:space="preserve">\(xmlEscape(heading))</w:t></w:r></w:p>
                """
            } else if trimmed.hasPrefix("# ") {
                if inList { inList = false }
                let heading = String(trimmed.dropFirst(2))
                bodyXML += """
                <w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr>\
                <w:r><w:rPr><w:b/><w:sz w:val="36"/></w:rPr>\
                <w:t xml:space="preserve">\(xmlEscape(heading))</w:t></w:r></w:p>
                """
            } else if trimmed.hasPrefix("> ") {
                if inList { inList = false }
                let quote = String(trimmed.dropFirst(2))
                bodyXML += """
                <w:p><w:r><w:rPr><w:i/><w:color w:val="888888"/></w:rPr>\
                <w:t xml:space="preserve">\(xmlEscape(quote))</w:t></w:r></w:p>
                """
            } else if trimmed.hasPrefix("- ") {
                inList = true
                let item = String(trimmed.dropFirst(2))
                bodyXML += """
                <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr>\
                <w:r><w:t xml:space="preserve">\(xmlEscape(item))</w:t></w:r></w:p>
                """
            } else if trimmed.isEmpty {
                if inList { inList = false }
                bodyXML += "<w:p/>"
            } else {
                if inList { inList = false }
                bodyXML += """
                <w:p><w:r><w:t xml:space="preserve">\(xmlEscape(trimmed))</w:t></w:r></w:p>
                """
            }
        }

        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:wpc="http://schemas.microsoft.com/office/word/2010/wordprocessingCanvas" \
        xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" \
        xmlns:o="urn:schemas-microsoft-com:office:office" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" \
        xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math" \
        xmlns:v="urn:schemas-microsoft-com:vml" \
        xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" \
        xmlns:w10="urn:schemas-microsoft-com:office:word" \
        xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" \
        xmlns:wne="http://schemas.microsoft.com/office/word/2006/wordml" \
        mc:Ignorable="w14 wp14">\
        <w:body>\
        \(bodyXML)\
        </w:body></w:document>
        """

        let numberingXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
        <w:abstractNum w:abstractNumId="0">\
        <w:lvl w:ilvl="0">\
        <w:start w:val="1"/>\
        <w:numFmt w:val="bullet"/>\
        <w:lvlText w:val="\u{2022}"/>\
        <w:lvlJc w:val="left"/>\
        </w:lvl></w:abstractNum>\
        <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>\
        </w:numbering>
        """

        let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>\
        <Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>\
        </Types>
        """

        let relsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>\
        </Relationships>
        """

        let docRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>\
        </Relationships>
        """

        let files: [(path: String, data: Data)] = [
            ("[Content_Types].xml", Data(contentTypesXML.utf8)),
            ("_rels/.rels", Data(relsXML.utf8)),
            ("word/_rels/document.xml.rels", Data(docRelsXML.utf8)),
            ("word/numbering.xml", Data(numberingXML.utf8)),
            ("word/document.xml", Data(documentXML.utf8)),
        ]

        return buildZIP(files: files)
    }

    // MARK: - Helpers

    static func sanitizeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-_"))
            .union(CharacterSet(charactersIn: "\u{4e00}"..."\u{9fff}"))  // CJK Unified Ideographs
        let sanitized = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : Character("_") }
        let result = String(sanitized).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if result.isEmpty { return "会议记录" }
        return String(result.prefix(50))
    }

    static func xmlEscape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func formatClock(_ time: TimeInterval) -> String {
        let total = max(0, Int(time))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Minimal ZIP Encoder (STORE only)

    private static func buildZIP(files: [(path: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()
        var localHeaderOffsets: [UInt32] = []

        for (path, fileData) in files {
            let pathData = Data(path.utf8)
            let crc = crc32(fileData)
            let size = UInt32(fileData.count)
            let offset = UInt32(archive.count)
            localHeaderOffsets.append(offset)

            appendUInt32(&archive, 0x04034b50)
            appendUInt16(&archive, 20)
            appendUInt16(&archive, 0x0800)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt32(&archive, crc)
            appendUInt32(&archive, size)
            appendUInt32(&archive, size)
            appendUInt16(&archive, UInt16(pathData.count))
            appendUInt16(&archive, 0)
            archive.append(pathData)
            archive.append(fileData)
        }

        let centralDirectoryOffset = UInt32(archive.count)

        for (i, (path, fileData)) in files.enumerated() {
            let pathData = Data(path.utf8)
            let crc = crc32(fileData)
            let size = UInt32(fileData.count)

            appendUInt32(&centralDirectory, 0x02014b50)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 0x0800)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, size)
            appendUInt32(&centralDirectory, size)
            appendUInt16(&centralDirectory, UInt16(pathData.count))
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, 0)
            appendUInt32(&centralDirectory, localHeaderOffsets[i])
            centralDirectory.append(pathData)
        }

        archive.append(centralDirectory)

        let centralDirectorySize = UInt32(centralDirectory.count)
        let entryCount = UInt16(files.count)
        appendUInt32(&archive, 0x06054b50)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, entryCount)
        appendUInt16(&archive, entryCount)
        appendUInt32(&archive, centralDirectorySize)
        appendUInt32(&archive, centralDirectoryOffset)
        appendUInt16(&archive, 0)

        return archive
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        data.append(Data(bytes: &le, count: 2))
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        data.append(Data(bytes: &le, count: 4))
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var crc = UInt32(i)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
            return crc
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crc32Table[index]
        }
        return crc ^ 0xFFFFFFFF
    }
}

// MARK: - Export Coordinator (NSSavePanel / NSPasteboard / audio copy — UI-side glue)

/// The single export entry point for detail + list + recording windows. Consolidates the three
/// previously-duplicated export paths (Detail/List NSSharingServicePicker + MeetingWindow inline txt).
@MainActor
enum MeetingExportCoordinator {

    /// Present an NSSavePanel and write a single document (txt/md/docx). Heavy serialization runs
    /// off-main; the write + completion run on main. `onComplete` reports success(URL)/failure(error);
    /// user cancel is silent (no callback).
    static func presentSavePanel(meeting: Meeting,
                                 format: ExportFormat,
                                 includeSummary: Bool,
                                 includeTranscript: Bool,
                                 anchorWindow: NSWindow?,
                                 onComplete: ((Result<URL, Error>) -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = MeetingExporter.defaultFilename(for: meeting, format: format)
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let handler: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .OK, let url = panel.url else { return }  // cancel = silent
            Task.detached(priority: .userInitiated) {
                do {
                    let data = try MeetingExporter.data(for: meeting, format: format,
                                                        includeSummary: includeSummary,
                                                        includeTranscript: includeTranscript)
                    try data.write(to: url, options: .atomic)
                    await MainActor.run {
                        revealInFinder(url)
                        onComplete?(.success(url))
                    }
                } catch {
                    await MainActor.run { onComplete?(.failure(error)) }
                }
            }
        }
        if let w = anchorWindow {
            panel.beginSheetModal(for: w, completionHandler: handler)
        } else {
            panel.begin { handler($0) }
        }
    }

    /// Export the raw audio file: copy CAF/WAV (no re-encode) to a user-chosen location. Works even
    /// when playback can't decode the file (a byte copy never needs decoding).
    static func presentAudioSavePanel(meeting: Meeting,
                                      anchorWindow: NSWindow?,
                                      onComplete: ((Result<URL, Error>) -> Void)? = nil) {
        guard let src = MeetingStorage.shared.audioFileURL(for: meeting) else { return }
        let ext = src.pathExtension.isEmpty ? "caf" : src.pathExtension
        let panel = NSSavePanel()
        panel.nameFieldStringValue = MeetingExporter.defaultAudioFilename(for: meeting, ext: ext)
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .audio]
        panel.canCreateDirectories = true

        let handler: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .OK, let url = panel.url else { return }
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                try FileManager.default.copyItem(at: src, to: url)
                revealInFinder(url)
                onComplete?(.success(url))
            } catch {
                onComplete?(.failure(error))
            }
        }
        if let w = anchorWindow {
            panel.beginSheetModal(for: w, completionHandler: handler)
        } else {
            panel.begin { handler($0) }
        }
    }

    /// Copy the full content (minutes + source-tagged transcript) to the clipboard as plain text.
    static func copyToClipboard(meeting: Meeting,
                                includeSummary: Bool = true,
                                includeTranscript: Bool = true) {
        let md = MeetingExporter.composeMarkdown(for: meeting,
                                                 includeSummary: includeSummary,
                                                 includeTranscript: includeTranscript)
        let text = MeetingExporter.plainTextFromMarkdown(md)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Surface a write/copy failure as a non-silent alert.
    static func presentError(_ error: Error, anchorWindow: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "导出失败"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        if let w = anchorWindow {
            alert.beginSheetModal(for: w, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    private static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
