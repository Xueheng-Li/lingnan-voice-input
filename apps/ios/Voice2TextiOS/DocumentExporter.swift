import Foundation

// MARK: - Export Format

enum ExportFormat: String, CaseIterable, Identifiable {
    case plainText, docx, html, image
    var id: String { rawValue }
    var label: String {
        switch self {
        case .plainText: "纯文本"
        case .docx: "Word"
        case .html: "HTML"
        case .image: "图片"
        }
    }
    var fileExtension: String {
        switch self {
        case .plainText: "txt"
        case .docx: "docx"
        case .html: "html"
        case .image: "png"
        }
    }
}

// MARK: - Exportable Content Protocol

protocol ExportableContent {
    var exportTitle: String { get }
    var exportDate: Date { get }
    var summaryMarkdown: String? { get }
    var summaryLabel: String { get }
    var transcriptPlain: String? { get }
    var transcriptLabel: String { get }
    var audioFileURL: URL? { get }
}

// MARK: - Meeting Conformance

extension Meeting: ExportableContent {
    var exportTitle: String { title }
    var exportDate: Date { createdAt }

    var summaryMarkdown: String? {
        guard let s = summary else { return nil }
        var text = "# 会议摘要\n\n"
        text += "## 概述\n\(s.overview)\n\n"
        text += "## 要点\n"
        for point in s.keyPoints { text += "- \(point)\n" }
        text += "\n## 决定事项\n"
        for d in s.decisions { text += "- \(d)\n" }
        text += "\n## 行动项\n"
        for item in s.actionItems {
            text += "- \(item.description)"
            if let a = item.assignee { text += " (负责人: \(a))" }
            if let d = item.deadline { text += " [截止: \(d)]" }
            text += "\n"
        }
        if !s.followUps.isEmpty {
            text += "\n## 待跟进\n"
            for f in s.followUps { text += "- \(f)\n" }
        }
        return text
    }

    var summaryLabel: String { "AI 摘要" }

    var transcriptPlain: String? {
        let t = fullTranscript
        return t.isEmpty ? nil : t
    }

    var transcriptLabel: String { "完整转写" }

    var audioFileURL: URL? { MeetingStorage.shared.audioFileURL(for: self) }
}

// MARK: - VoiceMemo Conformance

extension VoiceMemo: ExportableContent {
    var exportTitle: String { title }
    var exportDate: Date { createdAt }

    var summaryMarkdown: String? { organizedContent }

    var summaryLabel: String { "AI 整理" }

    var transcriptPlain: String? {
        rawTranscript.isEmpty ? nil : rawTranscript
    }

    var transcriptLabel: String { "原始转写" }

    var audioFileURL: URL? { nil }
}

// MARK: - Document Exporter

struct DocumentExporter {

    private static let exportDir: URL = {
        FileManager.default.temporaryDirectory.appendingPathComponent("voice2text_export")
    }()

    // MARK: Public API

    static func cleanExportDirectory() {
        try? FileManager.default.removeItem(at: exportDir)
    }

    /// Generate a file for one content piece in the specified format.
    /// Returns the URL to the generated temporary file.
    static func exportFile(
        title: String,
        date: Date,
        content: String,
        contentLabel: String,
        format: ExportFormat
    ) throws -> URL {
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let sanitizedTitle = sanitizeFilename(title)
        let filename = "\(sanitizedTitle)_\(contentLabel).\(format.fileExtension)"
        let fileURL = exportDir.appendingPathComponent(filename)

        switch format {
        case .plainText:
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
        case .html:
            let html = generateHTML(title: title, date: date, markdown: content)
            try html.write(to: fileURL, atomically: true, encoding: .utf8)
        case .docx:
            let data = generateDOCX(title: title, date: date, markdown: content)
            try data.write(to: fileURL)
        case .image:
            // Image export uses exportScreenshot() instead
            fatalError("Use exportScreenshot() for image format")
        }
        return fileURL
    }

    /// Generate a screenshot (PNG) for one content piece via off-screen WKWebView.
    @MainActor
    static func exportScreenshot(title: String, date: Date, content: String, contentLabel: String) async throws -> URL {
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let html = generateHTML(title: title, date: date, markdown: content, forScreenshot: true)
        let pngData = try await HTMLScreenshotter.render(html: html)
        let filename = "\(sanitizeFilename(title))_\(contentLabel).png"
        let fileURL = exportDir.appendingPathComponent(filename)
        try pngData.write(to: fileURL)
        return fileURL
    }

    // MARK: - HTML Generator

    static func generateHTML(title: String, date: Date, markdown: String, forScreenshot: Bool = false) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let dateStr = dateFormatter.string(from: date)

        let bodyHTML = markdownToHTML(markdown)

        let colorSchemeRule = forScreenshot ? "html { color-scheme: light; }\n        " : ""
        let bodyPadding = forScreenshot ? "padding: 32px 24px;" : "padding: 24px 16px;"
        let darkModeCSS = forScreenshot ? "" : """

                @media (prefers-color-scheme: dark) {
                    body { color: #f5f5f7; background: #1c1c1e; }
                    h2 { border-bottom-color: #38383a; }
                    .subtitle { color: #98989d; }
                }
        """

        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="UTF-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(xmlEscape(title))</title>
        <style>
        \(colorSchemeRule)* { margin: 0; padding: 0; box-sizing: border-box; }
        body {
            font-family: -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
            max-width: 720px;
            margin: 0 auto;
            \(bodyPadding)
            line-height: 1.7;
            color: #1d1d1f;
            background: #ffffff;
        }
        h1 { font-size: 1.5em; margin-bottom: 4px; }
        .subtitle { color: #6e6e73; font-size: 0.9em; margin-bottom: 24px; }
        h2 { font-size: 1.15em; margin-top: 20px; margin-bottom: 8px; border-bottom: 1px solid #e5e5ea; padding-bottom: 4px; }
        p { margin-bottom: 12px; }
        ul { padding-left: 20px; margin-bottom: 12px; }
        li { margin-bottom: 6px; }\(darkModeCSS)
        </style>
        </head>
        <body>
        <h1>\(xmlEscape(title))</h1>
        <p class="subtitle">\(xmlEscape(dateStr))</p>
        \(bodyHTML)
        </body>
        </html>
        """
    }

    // MARK: - DOCX Generator

    static func generateDOCX(title: String, date: Date, markdown: String) -> Data {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let dateStr = dateFormatter.string(from: date)

        // Build document.xml body paragraphs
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

        // Parse markdown lines
        let lines = markdown.components(separatedBy: "\n")
        var inList = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("## ") {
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
            } else if trimmed.hasPrefix("- ") {
                inList = true
                let item = String(trimmed.dropFirst(2))
                bodyXML += """
                <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr>\
                <w:r><w:t xml:space="preserve">\(xmlEscape(item))</w:t></w:r></w:p>
                """
            } else if trimmed.isEmpty {
                if inList { inList = false }
                // empty paragraph for spacing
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
        if result.isEmpty { return "export" }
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

    // MARK: - Markdown → HTML

    private static func markdownToHTML(_ markdown: String) -> String {
        var html = ""
        let lines = markdown.components(separatedBy: "\n")
        var inList = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("## ") {
                if inList { html += "</ul>\n"; inList = false }
                let heading = String(trimmed.dropFirst(3))
                html += "<h2>\(xmlEscape(heading))</h2>\n"
            } else if trimmed.hasPrefix("# ") {
                if inList { html += "</ul>\n"; inList = false }
                let heading = String(trimmed.dropFirst(2))
                html += "<h2>\(xmlEscape(heading))</h2>\n"
            } else if trimmed.hasPrefix("- ") {
                if !inList { html += "<ul>\n"; inList = true }
                let item = String(trimmed.dropFirst(2))
                html += "<li>\(xmlEscape(item))</li>\n"
            } else if trimmed.isEmpty {
                if inList { html += "</ul>\n"; inList = false }
            } else {
                if inList { html += "</ul>\n"; inList = false }
                html += "<p>\(xmlEscape(trimmed))</p>\n"
            }
        }

        if inList { html += "</ul>\n" }
        return html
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

            // Local file header
            appendUInt32(&archive, 0x04034b50)  // signature
            appendUInt16(&archive, 20)           // version needed
            appendUInt16(&archive, 0x0800)       // general purpose bit flag (UTF-8)
            appendUInt16(&archive, 0)            // compression method (STORE)
            appendUInt16(&archive, 0)            // last mod file time
            appendUInt16(&archive, 0)            // last mod file date
            appendUInt32(&archive, crc)          // crc-32
            appendUInt32(&archive, size)         // compressed size
            appendUInt32(&archive, size)         // uncompressed size
            appendUInt16(&archive, UInt16(pathData.count))  // file name length
            appendUInt16(&archive, 0)            // extra field length
            archive.append(pathData)
            archive.append(fileData)
        }

        let centralDirectoryOffset = UInt32(archive.count)

        for (i, (path, fileData)) in files.enumerated() {
            let pathData = Data(path.utf8)
            let crc = crc32(fileData)
            let size = UInt32(fileData.count)

            // Central directory file header
            appendUInt32(&centralDirectory, 0x02014b50)  // signature
            appendUInt16(&centralDirectory, 20)           // version made by
            appendUInt16(&centralDirectory, 20)           // version needed
            appendUInt16(&centralDirectory, 0x0800)       // general purpose bit flag (UTF-8)
            appendUInt16(&centralDirectory, 0)            // compression method (STORE)
            appendUInt16(&centralDirectory, 0)            // last mod file time
            appendUInt16(&centralDirectory, 0)            // last mod file date
            appendUInt32(&centralDirectory, crc)          // crc-32
            appendUInt32(&centralDirectory, size)         // compressed size
            appendUInt32(&centralDirectory, size)         // uncompressed size
            appendUInt16(&centralDirectory, UInt16(pathData.count))  // file name length
            appendUInt16(&centralDirectory, 0)            // extra field length
            appendUInt16(&centralDirectory, 0)            // file comment length
            appendUInt16(&centralDirectory, 0)            // disk number start
            appendUInt16(&centralDirectory, 0)            // internal file attributes
            appendUInt32(&centralDirectory, 0)            // external file attributes
            appendUInt32(&centralDirectory, localHeaderOffsets[i])  // relative offset
            centralDirectory.append(pathData)
        }

        archive.append(centralDirectory)

        // End of central directory record
        let centralDirectorySize = UInt32(centralDirectory.count)
        let entryCount = UInt16(files.count)
        appendUInt32(&archive, 0x06054b50)       // signature
        appendUInt16(&archive, 0)                 // number of this disk
        appendUInt16(&archive, 0)                 // disk where central directory starts
        appendUInt16(&archive, entryCount)        // number of central directory records on this disk
        appendUInt16(&archive, entryCount)        // total number of central directory records
        appendUInt32(&archive, centralDirectorySize)
        appendUInt32(&archive, centralDirectoryOffset)
        appendUInt16(&archive, 0)                 // comment length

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

    // MARK: - CRC32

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
