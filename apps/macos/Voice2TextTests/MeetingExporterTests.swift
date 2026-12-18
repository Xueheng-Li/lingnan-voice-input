import Testing
import Foundation
@testable import Voice2Text

@Suite("MeetingExporter Tests")
struct MeetingExporterTests {

    // MARK: Fixtures

    private func makeSourcedMeeting() -> Meeting {
        var m = Meeting(title: "产品路线图评审")
        m.duration = 754
        m.status = .completed
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 12, text: "我们下周的预算大概能批多少？", source: .system),
            TranscriptSegment(index: 1, startTime: 12, endTime: 21, text: "还有上线时间能不能提前？", source: .system),
            TranscriptSegment(index: 2, startTime: 21, endTime: 30, text: "初步是二十万。", source: .microphone),
            TranscriptSegment(index: 3, startTime: 30, endTime: 34, text: "好的好的。", source: .mixed),
        ]
        m.summary = MeetingSummary(
            overview: "本次评审确认了 Q3 的三个优先级。",
            keyPoints: ["预算二十万", "上线提前"],
            decisions: ["按时上线"],
            actionItems: [ActionItem(description: "财务复核预算", assignee: "我", deadline: "周五")],
            followUps: ["跟进市场反馈"],
            generatedAt: Date(),
            model: "test-model"
        )
        return m
    }

    private func makeLegacyMeeting() -> Meeting {
        var m = Meeting(title: "旧会议")
        m.status = .completed
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 5, text: "第一段", source: .unknown),
            TranscriptSegment(index: 1, startTime: 5, endTime: 10, text: "第二段", source: .unknown),
        ]
        return m
    }

    // MARK: composeMarkdown / formatTranscript

    @Test("Markdown contains source prefixes (我/对方/双方)")
    func markdownHasSourcePrefixes() {
        let md = MeetingExporter.composeMarkdown(for: makeSourcedMeeting(),
                                                 includeSummary: true, includeTranscript: true)
        #expect(md.contains("对方："))
        #expect(md.contains("我："))
        #expect(md.contains("双方："))
    }

    @Test("Markdown contains all 5 minutes sections")
    func markdownHasAllSections() {
        let md = MeetingExporter.composeMarkdown(for: makeSourcedMeeting(),
                                                 includeSummary: true, includeTranscript: true)
        #expect(md.contains("会议摘要"))
        #expect(md.contains("概述"))
        #expect(md.contains("要点"))
        #expect(md.contains("决定事项"))
        #expect(md.contains("行动项"))
        #expect(md.contains("待跟进"))
        #expect(md.contains("完整转写"))
    }

    @Test("Consecutive same-source segments only label first line")
    func consecutiveSourceMerge() {
        let t = MeetingExporter.formatTranscript(makeSourcedMeeting())
        // Only one "对方：" prefix for the two consecutive .system segments.
        let count = t.components(separatedBy: "对方：").count - 1
        #expect(count == 1)
    }

    @Test("Legacy meeting (all unknown) degrades to plain transcript, no prefixes, no minutes")
    func legacyDegrades() {
        let m = makeLegacyMeeting()
        let md = MeetingExporter.composeMarkdown(for: m, includeSummary: true, includeTranscript: true)
        #expect(!md.contains("我："))
        #expect(!md.contains("对方："))
        #expect(!md.contains("会议摘要"))   // no summary → section omitted
        #expect(md.contains("第一段"))
        #expect(md.contains("第二段"))
    }

    // MARK: plainText

    @Test("Plain text strips markdown markers")
    func plainTextNoMarkers() throws {
        let data = try MeetingExporter.data(for: makeSourcedMeeting(), format: .plainText,
                                            includeSummary: true, includeTranscript: true)
        let txt = String(decoding: data, as: UTF8.self)
        // No heading markers at the start of lines.
        for line in txt.components(separatedBy: "\n") {
            #expect(!line.hasPrefix("# "))
            #expect(!line.hasPrefix("## "))
            #expect(!line.hasPrefix("### "))
            #expect(!line.hasPrefix("- "))
        }
        // Source prefixes survive into plain text.
        #expect(txt.contains("对方："))
        #expect(txt.contains("我："))
    }

    // MARK: docx

    @Test("DOCX is a valid ZIP containing word/document.xml with body text")
    func docxIsValidZip() throws {
        let data = MeetingExporter.generateDOCX(title: "产品路线图评审",
                                                date: Date(),
                                                markdown: MeetingExporter.composeMarkdown(
                                                    for: makeSourcedMeeting(),
                                                    includeSummary: true, includeTranscript: true))
        // ZIP magic
        #expect(data.count > 4)
        #expect(Array(data.prefix(4)) == [0x50, 0x4B, 0x03, 0x04])  // PK\x03\x04

        // Unzip via /usr/bin/unzip to verify structure + content.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let zipURL = tmp.appendingPathComponent("doc.docx")
        try data.write(to: zipURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-o", zipURL.path, "-d", tmp.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let docXMLURL = tmp.appendingPathComponent("word/document.xml")
        #expect(FileManager.default.fileExists(atPath: docXMLURL.path))
        let docXML = try String(contentsOf: docXMLURL, encoding: .utf8)
        #expect(docXML.contains("产品路线图评审"))
        #expect(docXML.contains("会议摘要"))
        #expect(docXML.contains("w:document"))
    }

    // MARK: docx render → final-format → inspect (R4 §2.2, stronger than the above)

    /// Helper: unzip a .docx to a temp dir, returning the dir + extracted file list.
    private func extractDocx(_ data: Data) throws -> (dir: URL, files: [String]) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let zipURL = tmp.appendingPathComponent("out.docx")
        try data.write(to: zipURL)
        // 1) ZIP integrity (CRC of the WHOLE archive) via `unzip -t`.
        let test = Process()
        test.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        test.arguments = ["-t", zipURL.path]
        let tp = Pipe(); test.standardOutput = tp; test.standardError = tp
        try test.run(); test.waitUntilExit()
        #expect(test.terminationStatus == 0, "unzip -t (archive CRC) must pass")
        // 2) Extract.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-o", zipURL.path, "-d", tmp.path]
        let pipe = Pipe(); proc.standardOutput = pipe; proc.standardError = pipe
        try proc.run(); proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        let files = (try? FileManager.default.subpathsOfDirectory(atPath: tmp.path)) ?? []
        return (tmp, files)
    }

    @Test("DOCX render+inspect: unzip -t passes, document.xml well-formed, body has minutes + 我/对方 text")
    func docxRenderAndInspect() throws {
        let m = makeSourcedMeeting()
        let md = MeetingExporter.composeMarkdown(for: m, includeSummary: true, includeTranscript: true)
        let data = MeetingExporter.generateDOCX(title: m.title, date: m.createdAt, markdown: md)

        let (dir, files) = try extractDocx(data)
        defer { try? FileManager.default.removeItem(at: dir) }

        // (5) all required OOXML parts present.
        for required in ["[Content_Types].xml", "_rels/.rels",
                         "word/_rels/document.xml.rels", "word/numbering.xml", "word/document.xml"] {
            #expect(files.contains(required), "missing OOXML part: \(required)")
        }

        // (2) document.xml is WELL-FORMED XML (XMLParser, in-process — not just substring matching).
        let docXMLURL = dir.appendingPathComponent("word/document.xml")
        let xmlData = try Data(contentsOf: docXMLURL)
        let parser = XMLParser(data: xmlData)
        #expect(parser.parse(), "word/document.xml must be well-formed XML; parser error: \(String(describing: parser.parserError))")

        // (3) body contains the minutes sections + (4) the 我/对方 transcript text.
        let docXML = String(decoding: xmlData, as: UTF8.self)
        for section in ["会议摘要", "概述", "要点", "决定事项", "行动项", "待跟进", "完整转写"] {
            #expect(docXML.contains(section), "minutes section missing: \(section)")
        }
        #expect(docXML.contains("初步是二十万。"), "microphone (我) line must survive into docx")
        #expect(docXML.contains("我们下周的预算大概能批多少？"), "system (对方) line must survive into docx")
    }

    // MARK: txt / md structure (R4 §2.2)

    @Test("Markdown has all minutes section headers + interrupted note for .interrupted meeting")
    func markdownStructureAndInterruptedNote() {
        var m = makeSourcedMeeting()
        m.status = .interrupted
        let md = MeetingExporter.composeMarkdown(for: m, includeSummary: true, includeTranscript: true)
        for header in ["## 会议摘要", "### 概述", "### 要点", "### 决定事项",
                       "### 行动项", "### 待跟进", "## 完整转写"] {
            #expect(md.contains(header), "md missing header: \(header)")
        }
        #expect(md.contains("> （本次会议录制中断"), "interrupted meeting must carry the 录制中断 blockquote")
    }

    // MARK: R5 — recovered-then-completed provenance footer (plan #3)

    @Test("Recovered meeting that converged to .completed keeps the 曾中断恢复 export footer")
    func recoveredCompletedKeepsProvenanceFooter() {
        var m = makeSourcedMeeting()
        // Simulate: reconcile marked it recovered, a later successful summary converged it.
        m.status = .completed
        m.wasRecovered = true
        let md = MeetingExporter.composeMarkdown(for: m, includeSummary: true, includeTranscript: true)
        // The live "录制中断" top note must NOT fire (status is no longer .interrupted)…
        #expect(!md.contains("> （本次会议录制中断，内容为已保留部分）"),
                "converged meeting must not show the live interrupted top note")
        // …but the lightweight provenance footer MUST persist.
        #expect(md.contains("> （本次会议曾因录制中断被恢复"),
                "recovered+completed meeting must keep the 曾中断恢复 footer trace")
    }

    @Test("Clean completed meeting has neither interrupted note nor provenance footer")
    func cleanMeetingHasNoProvenance() {
        let m = makeSourcedMeeting()  // status .completed, wasRecovered nil by default
        let md = MeetingExporter.composeMarkdown(for: m, includeSummary: true, includeTranscript: true)
        #expect(!md.contains("录制中断"), "clean meeting must carry no interruption wording at all")
        #expect(!md.contains("曾因录制中断"), "clean meeting must carry no provenance footer")
    }

    // MARK: OPEN-22 — summary markdown-injection sanitization

    @Test("Summary text starting with markdown markers is neutralized (no phantom heading/bullet)")
    func summaryMarkdownInjectionSanitized() throws {
        var m = Meeting(title: "注入测试")
        m.duration = 60
        m.status = .completed
        m.segments = [TranscriptSegment(index: 0, startTime: 0, endTime: 4, text: "正文", source: .system)]
        m.summary = MeetingSummary(
            overview: "## 这是伪标题\n### 第二行也想当标题",   // embedded newline + leading markers
            keyPoints: ["- 这个要点想伪装成列表项标记", "## 要点里的伪标题"],
            decisions: ["> 引用注入"],
            actionItems: [ActionItem(description: "# 行动项伪标题", assignee: nil, deadline: nil)],
            followUps: ["* 星号列表注入"],
            generatedAt: Date(),
            model: "t"
        )

        // Inspect the SUMMARY rendering directly (formatSummary) — this is exactly what OPEN-22
        // protects. The document title heading (`# <title>` from composeMarkdown) is a legitimate
        // structural heading and is intentionally NOT part of this check.
        let summaryMD = MeetingExporter.formatSummary(m.summary!)
        // The injected markers must NOT survive as line-leading structure. Each summary value is one
        // logical line; the only legitimate line-leading markers are our own "## 会议摘要" / "### …"
        // section headers and "- " bullets. No LLM text may re-introduce a heading/quote/alt-bullet.
        let realHeaders: Set<String> = ["## 会议摘要", "### 概述", "### 要点", "### 决定事项", "### 行动项", "### 待跟进"]
        for line in summaryMD.components(separatedBy: "\n") {
            if realHeaders.contains(line) { continue }
            #expect(!line.hasPrefix("## "))
            #expect(!line.hasPrefix("### "))
            #expect(!line.hasPrefix("# "))
            #expect(!line.hasPrefix("> "))
            #expect(!line.hasPrefix("* "))
        }
        // The original CONTENT (minus the marker) must still be present.
        #expect(summaryMD.contains("这是伪标题"))
        #expect(summaryMD.contains("这个要点想伪装成列表项标记"))
        #expect(summaryMD.contains("引用注入"))
        #expect(summaryMD.contains("行动项伪标题"))
        // Embedded newline collapsed to a space → no phantom heading line.
        #expect(!summaryMD.contains("\n### 第二行也想当标题"))
        #expect(summaryMD.contains("第二行也想当标题"))

        // And the docx body stays well-formed with the sanitized text.
        let md = MeetingExporter.composeMarkdown(for: m, includeSummary: true, includeTranscript: false)
        let data = MeetingExporter.generateDOCX(title: m.title, date: m.createdAt, markdown: md)
        let (dir, _) = try extractDocx(data)
        defer { try? FileManager.default.removeItem(at: dir) }
        let xmlData = try Data(contentsOf: dir.appendingPathComponent("word/document.xml"))
        #expect(XMLParser(data: xmlData).parse())
    }

    @Test("sanitizeSummaryText strips a single leading marker + flattens newlines")
    func sanitizeUnit() {
        #expect(MeetingExporter.sanitizeSummaryText("## 标题") == "标题")
        #expect(MeetingExporter.sanitizeSummaryText("- 项目") == "项目")
        #expect(MeetingExporter.sanitizeSummaryText("> 引用") == "引用")
        #expect(MeetingExporter.sanitizeSummaryText("普通文本") == "普通文本")
        #expect(MeetingExporter.sanitizeSummaryText("第一行\n## 第二行") == "第一行 ## 第二行")
    }

    // MARK: defaultFilename / sanitize

    @Test("Default filename sanitizes illegal chars + carries extension")
    func defaultFilenameSanitizes() {
        var m = Meeting(title: "项目/评审: \"草稿\"")
        m.duration = 60
        let name = MeetingExporter.defaultFilename(for: m, format: .docx)
        #expect(name.hasSuffix(".docx"))
        #expect(!name.contains("/"))
        #expect(!name.contains(":"))
        #expect(!name.contains("\""))
        #expect(name.contains("项目"))
        #expect(name.contains("评审"))
    }

    @Test("Empty title falls back to 会议记录")
    func emptyTitleFallback() {
        let m = Meeting(title: "")
        let name = MeetingExporter.defaultFilename(for: m, format: .markdown)
        #expect(name.hasPrefix("会议记录"))
        #expect(name.hasSuffix(".md"))
    }

    // MARK: active-segment binary search

    @Test("activeIndex binary search finds the correct segment")
    func activeIndexSearch() {
        let rows = [
            TranscriptRow(id: UUID(), segmentIndex: 0, timeLabel: "", startTime: 0, endTime: 12, source: .system, showSourceLabel: true, text: "a"),
            TranscriptRow(id: UUID(), segmentIndex: 1, timeLabel: "", startTime: 12, endTime: 21, source: .system, showSourceLabel: false, text: "b"),
            TranscriptRow(id: UUID(), segmentIndex: 2, timeLabel: "", startTime: 21, endTime: 30, source: .microphone, showSourceLabel: true, text: "c"),
        ]
        #expect(MeetingDetailView.activeIndex(in: rows, at: -1) == nil)
        #expect(MeetingDetailView.activeIndex(in: rows, at: 0) == 0)
        #expect(MeetingDetailView.activeIndex(in: rows, at: 11.9) == 0)
        #expect(MeetingDetailView.activeIndex(in: rows, at: 12) == 1)
        #expect(MeetingDetailView.activeIndex(in: rows, at: 25) == 2)
        #expect(MeetingDetailView.activeIndex(in: rows, at: 999) == 2)
        #expect(MeetingDetailView.activeIndex(in: [], at: 5) == nil)
    }
}
