import Testing
import Foundation
@testable import Voice2Text

// R2: AI meeting-minutes pipeline — thinking-token stripping, source-tagged transcript,
// source-aware prompt, and structured-JSON parsing from a streamed accumulation string.

@Suite("R2 Meeting Summary Pipeline")
struct MeetingSummaryPipelineTests {

    private var llm: LLMService { LLMService.shared }

    // MARK: - stripThinkingTokens

    @Test("stripThinkingTokens removes a single closed <think> span")
    func stripSingleThink() {
        let input = "<think>let me reason about this</think>{\"overview\":\"ok\"}"
        let result = llm.stripThinkingTokens(input)
        #expect(result == "{\"overview\":\"ok\"}")
    }

    @Test("stripThinkingTokens removes multiple closed <think> spans")
    func stripMultipleThink() {
        let input = "<think>a</think>foo<think>b</think>bar"
        let result = llm.stripThinkingTokens(input)
        #expect(result == "foobar")
    }

    @Test("stripThinkingTokens removes multiple sequential (non-nested) think spans")
    func stripSequentialThinkSpans() {
        // Two SEQUENTIAL <think>…</think> blocks (the realistic "multiple reasoning passes" case —
        // reasoning models emit well-formed sequential spans, never true nesting). Each open is
        // matched to its first following close; the loop repeats until no <think> open tag remains.
        let input = "<think>pass one</think>{\"overview\":\"x\",<think>pass two</think>\"keyPoints\":[]}"
        let result = llm.stripThinkingTokens(input)
        #expect(!result.contains("<think>"))
        #expect(result == "{\"overview\":\"x\",\"keyPoints\":[]}")
    }

    @Test("stripThinkingTokens leaves an unclosed <think> intact (data never lost)")
    func stripUnclosedThink() {
        let input = "<think>reasoning that never closes {\"overview\":\"x\"}"
        let result = llm.stripThinkingTokens(input)
        // No </think> → nothing removed; original (trimmed) text preserved.
        #expect(result == "<think>reasoning that never closes {\"overview\":\"x\"}")
    }

    @Test("stripThinkingTokens passes through text with no think tokens")
    func stripNoThink() {
        let input = "{\"overview\":\"plain json, no reasoning\"}"
        let result = llm.stripThinkingTokens(input)
        #expect(result == input)
    }

    // MARK: - sourceTaggedTranscript / hasSourceLabels

    @Test("hasSourceLabels false when all segments are unknown")
    func hasSourceLabelsAllUnknown() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "a", source: .unknown),
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "b", source: .unknown),
        ]
        #expect(m.hasSourceLabels == false)
    }

    @Test("hasSourceLabels true when any segment has a source")
    func hasSourceLabelsSome() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "a", source: .unknown),
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "b", source: .microphone),
        ]
        #expect(m.hasSourceLabels == true)
    }

    @Test("sourceTaggedTranscript prefixes 我/对方/双方 and leaves unknown unprefixed")
    func sourceTaggedPrefixes() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "你好", source: .microphone),
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "请讲", source: .system),
            TranscriptSegment(index: 2, startTime: 2, endTime: 3, text: "插话", source: .mixed),
            TranscriptSegment(index: 3, startTime: 3, endTime: 4, text: "静音段", source: .unknown),
        ]
        let expected = "我：你好\n对方：请讲\n双方：插话\n静音段"
        #expect(m.sourceTaggedTranscript == expected)
    }

    @Test("sourceTaggedTranscript collapses consecutive same-source runs (label only on run start)")
    func sourceTaggedRunCollapse() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "第一句", source: .microphone),
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "第二句", source: .microphone),
            TranscriptSegment(index: 2, startTime: 2, endTime: 3, text: "对方说", source: .system),
            TranscriptSegment(index: 3, startTime: 3, endTime: 4, text: "对方继续", source: .system),
        ]
        let expected = "我：第一句\n第二句\n对方：对方说\n对方继续"
        #expect(m.sourceTaggedTranscript == expected)
    }

    @Test("sourceTaggedTranscript sorts by index before serializing")
    func sourceTaggedSorted() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "second", source: .system),
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "first", source: .microphone),
        ]
        #expect(m.sourceTaggedTranscript == "我：first\n对方：second")
    }

    // MARK: - buildSummarizationPrompts source-aware branch

    @Test("buildSummarizationPrompts adds attribution instruction when hasSpeakerLabels")
    func promptWithSpeakerLabels() {
        let (system, user) = llm.buildSummarizationPrompts(transcript: "我：测试", hasSpeakerLabels: true)
        #expect(system.contains("说话人标注说明"))
        #expect(system.contains("对方"))
        #expect(system.contains("assignee 写「对方」"))
        #expect(user.contains("我：测试"))
    }

    @Test("buildSummarizationPrompts omits attribution instruction without speaker labels")
    func promptWithoutSpeakerLabels() {
        let (system, _) = llm.buildSummarizationPrompts(transcript: "plain", hasSpeakerLabels: false)
        #expect(!system.contains("说话人标注说明"))
        #expect(system.contains("会议助手"))
    }

    // MARK: - speakerTaggedTranscript (R4 — LLM summary by speaker name)

    @Test("speakerTaggedTranscript prefixes [显示名] per speaker run; nil/unknown unprefixed")
    func speakerTaggedPrefixes() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "你好", speaker: "spk_0"),
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "继续", speaker: "spk_0"),
            TranscriptSegment(index: 2, startTime: 2, endTime: 3, text: "请讲", speaker: "spk_1"),
            TranscriptSegment(index: 3, startTime: 3, endTime: 4, text: "静音段", speaker: nil),
        ]
        // spk_0 → 说话人 1, spk_1 → 说话人 2 (appearance order); run collapse; nil unprefixed.
        let expected = "[说话人 1] 你好\n继续\n[说话人 2] 请讲\n静音段"
        #expect(m.speakerTaggedTranscript == expected)
    }

    @Test("speakerTaggedTranscript uses custom speakerNames when present")
    func speakerTaggedCustomNames() {
        var m = Meeting(title: "T")
        m.segments = [
            TranscriptSegment(index: 0, startTime: 0, endTime: 1, text: "甲说", speaker: "spk_0"),
            TranscriptSegment(index: 1, startTime: 1, endTime: 2, text: "乙说", speaker: "spk_1"),
        ]
        m.speakerNames = ["spk_0": "张三"]
        #expect(m.speakerTaggedTranscript == "[张三] 甲说\n[说话人 2] 乙说")
    }

    @Test("buildSummarizationPrompts(.speaker) emits speaker-name attribution branch")
    func promptSpeakerAttribution() {
        let (system, user) = llm.buildSummarizationPrompts(transcript: "[张三]测试", attribution: .speaker)
        #expect(system.contains("说话人标注说明"))
        #expect(system.contains("方括号"))
        #expect(system.contains("说话人姓名"))
        #expect(!system.contains("对方"))   // speaker branch, not the source 我/对方 branch
        #expect(user.contains("[张三]测试"))
    }

    // MARK: - parseSummaryResponse from streamed-JSON-with-thinking accumulation

    @Test("parseSummaryResponse parses all five sections from a thinking+fenced JSON accumulation")
    func parseStreamedJSONWithThinking() throws {
        // Simulates an accumulated stream: a <think> block, a markdown fence, then the JSON.
        let accumulated = """
        <think>The user wants a structured summary. Let me extract decisions and owners.</think>
        ```json
        {
            "overview": "本次会议确认了 Q3 的优先级与预算。",
            "keyPoints": ["优先级排序", "预算上限 20 万"],
            "decisions": ["上线时间锁定 7 月第二周"],
            "actionItems": [
                {"description": "财务复核预算", "assignee": "对方", "deadline": "本周五"},
                {"description": "整理需求清单", "assignee": "我", "deadline": null}
            ],
            "followUps": ["法务条款二次确认"]
        }
        ```
        """
        let cleaned = llm.stripThinkingTokens(accumulated)
        #expect(!cleaned.contains("<think>"))
        let summary = try llm.parseSummaryResponse(cleaned)

        #expect(summary.overview == "本次会议确认了 Q3 的优先级与预算。")
        #expect(summary.keyPoints.count == 2)
        #expect(summary.decisions.count == 1)
        #expect(summary.actionItems.count == 2)
        #expect(summary.followUps.count == 1)
        #expect(summary.actionItems[0].assignee == "对方")
        #expect(summary.actionItems[1].assignee == "我")
        // deadline JSON null decodes to nil
        #expect(summary.actionItems[1].deadline == nil)
    }

    @Test("parseSummaryResponse uses safe defaults for missing fields")
    func parseMinimalJSON() throws {
        let json = "{\"overview\":\"只有概述\"}"
        let summary = try llm.parseSummaryResponse(json)
        #expect(summary.overview == "只有概述")
        #expect(summary.keyPoints.isEmpty)
        #expect(summary.decisions.isEmpty)
        #expect(summary.actionItems.isEmpty)
        #expect(summary.followUps.isEmpty)
    }

    // MARK: - parseTitleAndTagsResponse

    @Test("parseTitleAndTagsResponse parses plain title+tags JSON")
    func parseTitleTagsPlain() {
        let (title, tags) = llm.parseTitleAndTagsResponse(
            "{\"title\": \"Q3 预算评审会\", \"tags\": [\"预算\", \"Q3\", \"决策\"]}")
        #expect(title == "Q3 预算评审会")
        #expect(tags == ["预算", "Q3", "决策"])
    }

    @Test("parseTitleAndTagsResponse strips a ```json fence and trims whitespace/blank tags")
    func parseTitleTagsFenced() {
        let response = """
        ```json
        {"title": "  周会同步  ", "tags": ["进度", "  ", "风险"]}
        ```
        """
        let (title, tags) = llm.parseTitleAndTagsResponse(response)
        #expect(title == "周会同步")
        // blank tag dropped, others trimmed
        #expect(tags == ["进度", "风险"])
    }

    @Test("parseTitleAndTagsResponse tolerates garbage / non-JSON with empty defaults")
    func parseTitleTagsGarbage() {
        let (title, tags) = llm.parseTitleAndTagsResponse("抱歉，我无法生成标题。")
        #expect(title == "")
        #expect(tags.isEmpty)
    }
}
