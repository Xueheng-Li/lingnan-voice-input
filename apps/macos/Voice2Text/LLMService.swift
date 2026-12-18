import Foundation


struct TestConnectionResult {
    let modelName: String
    let latencyMs: Int
}
enum RefineTemplateValidationResult: Equatable {
    case valid
    case empty
    case missingPlaceholder
    case invalidPlaceholderFormat
    case tooLong

    var errorMessage: String? {
        switch self {
        case .valid, .empty:
            return nil
        case .missingPlaceholder:
            return "缺少 {{TRANSCRIPT}}，保存前请补回"
        case .invalidPlaceholderFormat:
            return "占位符格式错误，请使用 {{TRANSCRIPT}}"
        case .tooLong:
            return "模板过长，请精简后再保存"
        }
    }
}

enum RefineTemplateConfig {
    static let placeholder = "{{TRANSCRIPT}}"
    static let maxTemplateLength = 8_192
    static let customTemplateKey = "aiRefineCustomTemplate"
    static let legacyPromptKey = "aiRefineCustomPrompt"
    static let legacySuffix = "\n\n原始转写：\n\(placeholder)"
    static let defaultTemplate = """
    请将下面的语音转写润色为自然、简洁、忠实原意的书面中文。

    要求：
    1. 删除口头禅、重复和无意义语气词。
    2. 修正明显的语法问题和断句，补全合适的标点。
    3. 保留原意，不额外扩写，不总结，不解释。
    4. 如果原文已经很通顺，只做必要微调。
    5. 只输出润色后的最终文本。

    原始转写：
    \(placeholder)
    """

    static func validate(_ template: String) -> RefineTemplateValidationResult {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .empty
        }
        if trimmed.count > maxTemplateLength {
            return .tooLong
        }
        if trimmed.contains(placeholder) {
            return .valid
        }
        if trimmed.localizedCaseInsensitiveContains("{{transcript}}") ||
            trimmed.contains("{TRANSCRIPT}") ||
            trimmed.contains("[[TRANSCRIPT]]") {
            return .invalidPlaceholderFormat
        }
        return .missingPlaceholder
    }

    static func wrapLegacyPromptIfNeeded(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard !trimmed.contains(placeholder) else { return trimmed }
        return trimmed + legacySuffix
    }

    static func draftTemplate(from defaults: UserDefaults = .standard) -> String? {
        if let current = normalizedString(forKey: customTemplateKey, defaults: defaults) {
            return current
        }
        return migrateLegacyTemplateIfNeeded(defaults: defaults)
    }

    static func effectiveTemplate(from defaults: UserDefaults = .standard) -> String? {
        guard let draft = draftTemplate(from: defaults) else { return nil }
        return validate(draft) == .valid ? draft : nil
    }

    static func saveCustomTemplate(_ template: String?, defaults: UserDefaults = .standard) {
        guard let template else {
            defaults.removeObject(forKey: customTemplateKey)
            defaults.removeObject(forKey: legacyPromptKey)
            return
        }
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: customTemplateKey)
            defaults.removeObject(forKey: legacyPromptKey)
        } else {
            defaults.set(trimmed, forKey: customTemplateKey)
            defaults.removeObject(forKey: legacyPromptKey)
        }
    }

    @discardableResult
    static func migrateLegacyTemplateIfNeeded(defaults: UserDefaults = .standard) -> String? {
        guard let legacyValue = normalizedString(forKey: legacyPromptKey, defaults: defaults) else {
            return nil
        }
        let migrated = wrapLegacyPromptIfNeeded(legacyValue)
        guard !migrated.isEmpty else { return nil }
        defaults.set(migrated, forKey: customTemplateKey)
        defaults.removeObject(forKey: legacyPromptKey)
        return migrated
    }

    private static func normalizedString(forKey key: String, defaults: UserDefaults) -> String? {
        guard let value = defaults.string(forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum LLMProvider: String, CaseIterable {
    case openAICompatible = "openai_compatible"
    case ollamaNative = "ollama_native"

    var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI Compatible"
        case .ollamaNative: return "Ollama Native"
        }
    }

    init?(storageValue: String) {
        switch storageValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "openai", "openai_compatible", "openai-compatible":
            self = .openAICompatible
        case "ollama", "ollama_native", "ollama-native":
            self = .ollamaNative
        default:
            return nil
        }
    }
}

class LLMService {
    static let shared = LLMService()

    private static let providerDefaultsKey = "llmProvider"

    private var provider: LLMProvider
    private var baseURL: String
    private var model: String
    private var apiKey: String

    /// Meeting summarization can stream a large JSON for minutes; needs long request/resource
    /// windows so the long structured output never trips the default 60s URLSession timeout.
    /// (Mirrors iOS LLMService: request 300s / resource 600s.)
    private let longTimeoutSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }()

    private init() {
        // Defaults (from .env)
        self.provider = .openAICompatible
        self.baseURL = "https://openrouter.ai/api"
        self.model = "google/gemini-3-flash-preview"
        self.apiKey = ""

        // Try to load from env file
        let providerConfiguredFromEnv = loadEnvFile()

        // UserDefaults override (UI settings take priority)
        var hasExplicitProvider = providerConfiguredFromEnv
        if let savedProvider = UserDefaults.standard.string(forKey: Self.providerDefaultsKey),
           let parsedProvider = LLMProvider(storageValue: savedProvider) {
            self.provider = parsedProvider
            hasExplicitProvider = true
        }
        if let savedURL = UserDefaults.standard.string(forKey: "llmBaseURL"), !savedURL.isEmpty {
            self.baseURL = savedURL
        }
        if let savedModel = UserDefaults.standard.string(forKey: "llmModel"), !savedModel.isEmpty {
            self.model = savedModel
        }
        if let savedKey = UserDefaults.standard.string(forKey: "llmApiKey"), !savedKey.isEmpty {
            self.apiKey = savedKey
        }

        if !hasExplicitProvider {
            self.provider = inferredProvider(for: self.baseURL)
        }

        logConfigSource()
    }

    /// Ordered env-file search paths. First existing file wins (lower index = higher priority among
    /// FILE sources). UserDefaults / in-app Settings still override all of these afterwards.
    ///
    /// Precedence (highest → lowest):
    ///   1. In-app Settings → UserDefaults (`llmBaseURL`/`llmModel`/`llmApiKey`/`llmProvider`)
    ///   2. App-bundle `.env` / `env` (shipped with a packaged build)
    ///   3. `~/.config/voice2text/env` (user-global config)
    ///   4. `<repo>/Voice2Text/env` (dev/repo file next to the macOS project)   ← R4 request item 5
    ///   5. `<repo>/.env` (repo-root)                                            ← R4 request item 5
    ///
    /// Items 4–5 let the user edit the in-repo env files and have the dev build honor them as a
    /// fallback config source. None of these files are committed (gitignored); no key is hardcoded.
    private func envSearchPaths() -> [(label: String, path: String)] {
        var paths: [(String, String)] = []

        // 2. App bundle (packaged build).
        if let p = Bundle.main.path(forResource: ".env", ofType: nil) { paths.append(("bundle .env", p)) }
        if let p = Bundle.main.path(forResource: "env", ofType: nil) { paths.append(("bundle env", p)) }

        // 3. User-global config directory.
        let home = FileManager.default.homeDirectoryForCurrentUser
        paths.append(("~/.config/lingnan-voice-input/env", home.appendingPathComponent(".config/lingnan-voice-input/env").path))
        paths.append(("~/.config/voice2text/env", home.appendingPathComponent(".config/voice2text/env").path))

        // 4–5. Optional repo-root env files (configured via LINGNAN_VOICE_ROOT or relative to dev build).
        if let envRoot = ProcessInfo.processInfo.environment["LINGNAN_VOICE_ROOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envRoot.isEmpty {
            paths.append(("<repo>/apps/macos/env", envRoot + "/apps/macos/env"))
            paths.append(("<repo>/.env", envRoot + "/.env"))
        }
        let repoGuess = home.appendingPathComponent("lingnan-voice-input").path
        paths.append(("~/lingnan-voice-input/apps/macos/env", repoGuess + "/apps/macos/env"))
        paths.append(("~/lingnan-voice-input/.env", repoGuess + "/.env"))

        return paths
    }

    /// Loads the first existing env file from `envSearchPaths()`. Returns whether a `provider` was
    /// explicitly set by that file. Logs (no secrets) which source supplied base_url / model.
    @discardableResult
    private func loadEnvFile() -> Bool {
        var chosenLabel: String? = nil
        var content: String? = nil
        for candidate in envSearchPaths() {
            if FileManager.default.fileExists(atPath: candidate.path),
               let c = try? String(contentsOfFile: candidate.path, encoding: .utf8) {
                chosenLabel = candidate.label
                content = c
                break
            }
        }

        guard let content, let chosenLabel else {
            print("[LLMService] No env file found in search paths; using built-in defaults (UserDefaults may still override).")
            return false
        }

        var providerConfigured = false
        var sawBaseURL = false
        var sawModel = false

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)

            switch key {
            case "provider":
                if let parsedProvider = LLMProvider(storageValue: value) {
                    self.provider = parsedProvider
                    providerConfigured = true
                }
            case "base_url": self.baseURL = value; sawBaseURL = true
            case "model": self.model = value; sawModel = true
            case "api_key": self.apiKey = value
            default: break
            }
        }

        // Honest startup log of the CONFIG SOURCE (no api_key, ever). UserDefaults overrides applied
        // after this in init() are logged separately by `logConfigSource()`.
        print("[LLMService] env source: \(chosenLabel) → base_url=\(sawBaseURL ? baseURL : "(unset)") model=\(sawModel ? model : "(unset)")")

        return providerConfigured
    }

    /// Startup diagnostic (no secrets): which source ultimately supplied base_url / model after the
    /// UserDefaults overrides in init(). Called once from init().
    private func logConfigSource() {
        let urlSource = (UserDefaults.standard.string(forKey: "llmBaseURL")?.isEmpty == false)
            ? "Settings/UserDefaults" : "env file / default"
        let modelSource = (UserDefaults.standard.string(forKey: "llmModel")?.isEmpty == false)
            ? "Settings/UserDefaults" : "env file / default"
        print("[LLMService] effective config — base_url=\(baseURL) (from \(urlSource)), model=\(model) (from \(modelSource)), apiKey=\(apiKey.isEmpty ? "(empty)" : "(set)")")
    }

    func reloadFromEnv() {
        // Reset to defaults
        provider = .openAICompatible
        baseURL = "https://openrouter.ai/api"
        model = "google/gemini-3-flash-preview"
        apiKey = ""

        // Re-load from env files
        let providerConfigured = loadEnvFile()
        if !providerConfigured {
            provider = inferredProvider(for: baseURL)
        }
    }

    // Allow runtime configuration
    func configure(provider: LLMProvider? = nil, baseURL: String? = nil, model: String? = nil, apiKey: String? = nil) {
        if let provider { self.provider = provider }
        if let b = baseURL { self.baseURL = b }
        if let m = model { self.model = m }
        if let k = apiKey { self.apiKey = k }
    }

    var configuredProvider: LLMProvider {
        provider
    }

    var isConfigured: Bool {
        !apiKey.isEmpty && !baseURL.isEmpty
    }

    // MARK: - Meeting Summarization

    /// Attribution dimension the summary prompt should explain to the model.
    /// - `.none`: plain transcript, no per-line prefixes.
    /// - `.source`: lines prefixed with 我/对方/双方 (audio channel); route assignee to 我 vs 对方.
    /// - `.speaker`: lines prefixed with `[显示名]` (person identity, e.g. `[张三]`/`[说话人 1]`);
    ///   route assignee to the speaker display name. Speaker is strictly more specific than source,
    ///   so when ≥2 speakers exist the call site prefers `.speaker` over `.source`.
    enum SummaryAttribution {
        case none
        case source
        case speaker
    }

    /// Builds the (system, user) prompt pair for meeting summarization. The `attribution` dimension
    /// selects which per-line prefix convention the system prompt explains so the model can route
    /// decisions / action items to the right party. Internal (not private) so unit tests can assert
    /// the attribution instruction.
    func buildSummarizationPrompts(transcript: String, attribution: SummaryAttribution) -> (system: String, user: String) {
        var systemPrompt = """
        你是一个专业的会议助手。请根据会议转写文本生成结构化的会议摘要。

        请严格按照以下 JSON 格式输出（不要输出其他内容）：
        {
            "overview": "3-5句话的会议概述",
            "keyPoints": ["要点1", "要点2", ...],
            "decisions": ["决定1", "决定2", ...],
            "actionItems": [
                {"description": "行动项描述", "assignee": "负责人或null", "deadline": "截止日期或null"}
            ],
            "followUps": ["待跟进事项1", "待跟进事项2", ...]
        }

        如果某个字段没有相关内容，使用空数组 []。
        """

        switch attribution {
        case .none:
            break
        case .source:
            systemPrompt += """


            说话人标注说明：转写每行可能以「我：」或「对方：」或「双方：」开头，分别表示——
            - 「我」＝本机麦克风录入，即使用本应用的人（通常是会议记录者本人）；
            - 「对方」＝系统音频录入，即通话/会议中的其他参与者；
            - 「双方」＝同一时间双方同时说话（串音）；
            - 无前缀＝无法判定来源的片段。

            请充分利用该信息：
            1. overview 中如涉及立场/诉求，明确区分是「我方」还是「对方」提出；
            2. decisions / actionItems 中准确归属责任人——若某行动项由「对方」承诺，assignee 写「对方」；由「我」承诺，assignee 写「我」；无法判断则 assignee 用 null；
            3. 不要臆造未在转写中出现的归属。
            """
        case .speaker:
            systemPrompt += """


            说话人标注说明：转写每行可能以方括号包裹的说话人姓名开头（如 `[说话人 1]` 或用户自定义的姓名 `[张三]`），表示该行由这位说话人发言；无前缀＝紧接上一位说话人的同一发言或无法判定的片段。

            请充分利用该信息：
            1. overview 中如涉及立场/诉求，尽量点明由哪位说话人提出；
            2. decisions / actionItems 中准确归属责任人——assignee 尽量填写对应说话人的姓名（如「张三」「说话人 2」）；无法判断时 assignee 用 null；
            3. 不要臆造未在转写中出现的说话人或归属。
            """
        }

        let userPrompt = "以下是会议转写文本，请生成会议摘要：\n\n\(transcript)"
        return (systemPrompt, userPrompt)
    }

    /// Back-compat overload: `hasSpeakerLabels` historically meant the SOURCE (我/对方) dimension at
    /// every call site. Maps true → `.source`, false → `.none`.
    func buildSummarizationPrompts(transcript: String, hasSpeakerLabels: Bool) -> (system: String, user: String) {
        buildSummarizationPrompts(transcript: transcript, attribution: hasSpeakerLabels ? .source : .none)
    }

    func summarizeMeeting(transcript: String, attribution: SummaryAttribution = .none) async throws -> MeetingSummary {
        let (systemPrompt, userPrompt) = buildSummarizationPrompts(
            transcript: transcript, attribution: attribution)
        let responseText = try await chatCompletion(
            system: systemPrompt, user: userPrompt,
            temperature: 0.3, maxTokens: 4096, timeout: 300, session: longTimeoutSession)
        // chatCompletion already strips <think> tokens before returning.
        return try parseSummaryResponse(responseText)
    }

    /// Back-compat overload (`hasSpeakerLabels` == SOURCE dimension). true → `.source`, false → `.none`.
    func summarizeMeeting(transcript: String, hasSpeakerLabels: Bool) async throws -> MeetingSummary {
        try await summarizeMeeting(transcript: transcript, attribution: hasSpeakerLabels ? .source : .none)
    }

    /// Streaming meeting summarization. Accumulates every SSE chunk then strips thinking-tokens and
    /// parses ONCE (the partial JSON is invalid mid-stream). `onToken` is only a "still alive"
    /// progress signal — callers must NOT render the raw partial JSON as content.
    func summarizeMeetingStreaming(
        transcript: String,
        attribution: SummaryAttribution = .none,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> MeetingSummary {
        let (systemPrompt, userPrompt) = buildSummarizationPrompts(
            transcript: transcript, attribution: attribution)
        var accumulated = ""
        try await streamingChatCompletion(
            system: systemPrompt, user: userPrompt,
            temperature: 0.3, maxTokens: 4096, timeout: 300, session: longTimeoutSession,
            onChunk: { chunk in
                accumulated += chunk
                onToken(chunk)
            }
        )
        return try parseSummaryResponse(stripThinkingTokens(accumulated))
    }

    /// Back-compat overload (`hasSpeakerLabels` == SOURCE dimension). true → `.source`, false → `.none`.
    func summarizeMeetingStreaming(
        transcript: String,
        hasSpeakerLabels: Bool,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> MeetingSummary {
        try await summarizeMeetingStreaming(
            transcript: transcript,
            attribution: hasSpeakerLabels ? .source : .none,
            onToken: onToken)
    }

    /// One LLM call producing a short title (+ optional tags) for the meeting. macOS currently only
    /// uses `title` (no `tags` storage field yet — see R2 design §6.3), but the call returns both so
    /// R3 can wire tags with zero LLM changes. Transcript is truncated to 2000 chars; 30s timeout.
    func generateMeetingTitleAndTags(transcript: String) async throws -> (title: String, tags: [String]) {
        let snippet = String(transcript.prefix(2000))
        let systemPrompt = """
        你是一个会议助手。请根据会议转写文本生成一个简洁的标题和最多 3 个标签。

        请严格按照以下 JSON 格式输出（不要输出其他内容）：
        {"title": "简洁的会议标题（不超过 20 字）", "tags": ["标签1", "标签2", "标签3"]}
        """
        let userPrompt = "以下是会议转写文本：\n\n\(snippet)"
        let responseText = try await chatCompletion(
            system: systemPrompt, user: userPrompt,
            temperature: 0.3, maxTokens: 256, timeout: 30, session: longTimeoutSession)
        return parseTitleAndTagsResponse(responseText)
    }

    /// Title-only fallback (used if the title+tags call is unavailable / fails downstream).
    func generateMeetingTitle(transcript: String) async throws -> String {
        try await generateMeetingTitleAndTags(transcript: transcript).title
    }

    /// Internal (not private) so unit tests can assert fence/garbage tolerance of the title parser.
    func parseTitleAndTagsResponse(_ text: String) -> (title: String, tags: [String]) {
        var jsonString = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if jsonString.hasPrefix("```json") {
            jsonString = String(jsonString.dropFirst(7))
        } else if jsonString.hasPrefix("```") {
            jsonString = String(jsonString.dropFirst(3))
        }
        if jsonString.hasSuffix("```") {
            jsonString = String(jsonString.dropLast(3))
        }
        jsonString = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let data = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", [])
        }
        let title = (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tags: [String] = (json["tags"] as? [String])?.compactMap { (raw: String) -> String? in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        } ?? []
        return (title, tags)
    }

    /// Removes any `<think>…</think>` spans (reasoning-model noise) so JSON parsing isn't polluted.
    /// Loops to handle multiple/nested closed spans; an unclosed `<think>` with no `</think>` is left
    /// intact (parse will then fail and the caller surfaces a retry — data is never lost).
    /// Internal (not private) so unit tests can assert stripping behavior.
    func stripThinkingTokens(_ text: String) -> String {
        var result = text
        while let startRange = result.range(of: "<think>"),
              let endRange = result.range(of: "</think>", range: startRange.upperBound..<result.endIndex) {
            result.removeSubrange(startRange.lowerBound..<endRange.upperBound)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - AI Polish (Refine Text)

    static let refineTemplatePlaceholder = RefineTemplateConfig.placeholder
    static let defaultRefineTemplate = RefineTemplateConfig.defaultTemplate
    static let minimalRefineSystemPrompt = "你是语音转写润色助手。严格遵循用户消息中的要求，只输出最终润色结果，不解释。"

    func refineText(_ rawText: String, customPrompt: String? = nil) async -> String? {
        guard isConfigured, rawText.count >= 4 else { return nil }
        do {
            let maxTokens = min(max(rawText.count * 2, 256), 1024)
            let renderedTemplate = try Self.renderRefineTemplate(
                Self.resolveRefineTemplate(customTemplate: customPrompt),
                transcript: rawText
            )
            let result: String
            if prefersOllamaNativeRefineAPI {
                result = try await ollamaChatCompletion(
                    system: Self.minimalRefineSystemPrompt,
                    user: renderedTemplate,
                    temperature: 0.2,
                    maxTokens: maxTokens,
                    timeout: 15
                )
            } else {
                result = try await chatCompletion(
                    system: Self.minimalRefineSystemPrompt,
                    user: renderedTemplate,
                    temperature: 0.2,
                    maxTokens: maxTokens,
                    timeout: 15
                )
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            print("[LLM] refineText failed: \(error)")
            return nil
        }
    }

    /// Streaming refine with true backpressure: onToken is awaited for each chunk,
    /// so the producer cannot advance until the consumer finishes processing each token.
    /// This ensures text appears in the target app exactly as the LLM generates it.
    func refineTextStream(
        _ rawText: String,
        customPrompt: String? = nil,
        onToken: @escaping (String) async throws -> Void
    ) async throws {
        guard isConfigured, rawText.count >= 4 else { return }
        let maxTokens = min(max(rawText.count * 2, 256), 1024)
        let renderedTemplate = try Self.renderRefineTemplate(
            Self.resolveRefineTemplate(customTemplate: customPrompt),
            transcript: rawText
        )
        if prefersOllamaNativeRefineAPI {
            try await streamingOllamaChatCompletion(
                system: Self.minimalRefineSystemPrompt,
                user: renderedTemplate,
                temperature: 0.2,
                maxTokens: maxTokens,
                timeout: 15,
                onChunk: onToken
            )
        } else {
            try await streamingChatCompletion(
                system: Self.minimalRefineSystemPrompt,
                user: renderedTemplate,
                temperature: 0.2,
                maxTokens: maxTokens,
                timeout: 15,
                onChunk: onToken
            )
        }
    }

    static func validateRefineTemplate(_ template: String) -> RefineTemplateValidationResult {
        RefineTemplateConfig.validate(template)
    }

    static func resolveRefineTemplate(customTemplate: String?) -> String {
        guard let customTemplate else { return defaultRefineTemplate }
        switch validateRefineTemplate(customTemplate) {
        case .valid:
            return customTemplate
        case .empty:
            return defaultRefineTemplate
        case .missingPlaceholder, .invalidPlaceholderFormat, .tooLong:
            print("[LLM] Invalid refine template detected at runtime, falling back to default template")
            return defaultRefineTemplate
        }
    }

    static func renderRefineTemplate(_ template: String, transcript: String) throws -> String {
        guard validateRefineTemplate(template) == .valid else {
            throw LLMError.invalidRefineTemplate("模板必须包含 \(refineTemplatePlaceholder)")
        }
        let rendered = template.replacingOccurrences(of: refineTemplatePlaceholder, with: transcript)
        let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMError.invalidRefineTemplate("模板渲染后为空")
        }
        return rendered
    }

    // MARK: - SSE Streaming Completion

    private func streamingChatCompletion(
        system: String, user: String,
        temperature: Double = 0.3,
        maxTokens: Int = 4096,
        timeout: TimeInterval = 120,
        session: URLSession? = nil,
        onChunk: @escaping (String) async throws -> Void
    ) async throws {
        var urlString = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if urlString.hasSuffix("/v1/chat/completions") || urlString.hasSuffix("/chat/completions") {
            // use as-is
        } else {
            if urlString.hasSuffix("/api") {
                urlString += "/v1"
            } else if !urlString.hasSuffix("/v1") {
                urlString += "/v1"
            }
            urlString += "/chat/completions"
        }
        guard let url = URL(string: urlString) else { throw LLMError.invalidURL(urlString) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": true
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let streamStartedAt = Date()
        print("[LLM] Starting streaming refine request to \(url.host ?? url.absoluteString)")
        let (asyncBytes, response) = try await (session ?? URLSession.shared).bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        guard httpResponse.statusCode == 200 else {
            var errorData = Data()
            for try await byte in asyncBytes { errorData.append(byte) }
            let errBody = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw LLMError.httpError(statusCode: httpResponse.statusCode, body: errBody)
        }

        var chunkCount = 0
        var firstChunkLatencyMs: Int?
        for try await rawLine in asyncBytes.lines {
            guard let dataStr = sseDataPayload(from: rawLine) else { continue }
            if dataStr == "[DONE]" { break }
            guard let data = dataStr.data(using: .utf8) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("[LLM] Ignoring non-JSON stream event: \(dataStr.prefix(160))")
                continue
            }

            let fragments = extractStreamFragments(from: json)
            guard !fragments.isEmpty else { continue }

            for fragment in fragments where !fragment.isEmpty {
                chunkCount += 1
                if firstChunkLatencyMs == nil {
                    firstChunkLatencyMs = Int(Date().timeIntervalSince(streamStartedAt) * 1000)
                    print("[LLM] First stream chunk after \(firstChunkLatencyMs ?? 0) ms")
                }
                try await onChunk(fragment)
            }
        }

        guard chunkCount > 0 else {
            throw LLMError.emptyStream
        }

        let totalLatencyMs = Int(Date().timeIntervalSince(streamStartedAt) * 1000)
        print("[LLM] Stream completed with \(chunkCount) chunks in \(totalLatencyMs) ms")
    }

    // MARK: - OpenAI-Compatible Chat Completion

    private func chatCompletion(system: String, user: String) async throws -> String {
        try await chatCompletion(system: system, user: user, temperature: 0.3, maxTokens: 4096, timeout: 120, session: nil)
    }

    private func chatCompletion(system: String, user: String, temperature: Double, maxTokens: Int, timeout: TimeInterval) async throws -> String {
        try await chatCompletion(system: system, user: user, temperature: temperature, maxTokens: maxTokens, timeout: timeout, session: nil)
    }

    private func chatCompletion(system: String, user: String, temperature: Double, maxTokens: Int, timeout: TimeInterval, session: URLSession?) async throws -> String {
        if effectiveProvider == .ollamaNative {
            return try await ollamaChatCompletion(
                system: system,
                user: user,
                temperature: temperature,
                maxTokens: maxTokens,
                timeout: timeout
            )
        }

        // Build URL: normalize base_url → .../v1/chat/completions
        // Handles: .../v1, .../v1/, .../api, .../api/, bare domain, already-complete URL
        var urlString = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if urlString.hasSuffix("/v1/chat/completions") {
            // Already complete — use as-is
        } else if urlString.hasSuffix("/chat/completions") {
            // Has /chat/completions but missing /v1 — unusual, use as-is
        } else {
            // Strip known API prefixes that need /v1 appended
            if urlString.hasSuffix("/api") {
                urlString += "/v1"
            } else if !urlString.hasSuffix("/v1") {
                urlString += "/v1"
            }
            urlString += "/chat/completions"
        }

        guard let url = URL(string: urlString) else {
            throw LLMError.invalidURL(urlString)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "temperature": temperature,
            "max_tokens": maxTokens
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await (session ?? URLSession.shared).data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw LLMError.httpError(statusCode: httpResponse.statusCode, body: errorBody)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw LLMError.parseError("Failed to parse chat completion response")
        }

        // Strip reasoning-model <think>…</think> noise from all non-streaming completions so
        // summarize/title parsing isn't polluted. Streaming paths strip after full accumulation.
        return stripThinkingTokens(content)
    }

    private var prefersOllamaNativeRefineAPI: Bool {
        effectiveProvider == .ollamaNative
    }

    private func ollamaChatCompletion(
        system: String,
        user: String,
        temperature: Double,
        maxTokens: Int,
        timeout: TimeInterval
    ) async throws -> String {
        let request = try ollamaChatRequest(
            system: system,
            user: user,
            temperature: temperature,
            maxTokens: maxTokens,
            timeout: timeout,
            stream: false
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw LLMError.httpError(statusCode: httpResponse.statusCode, body: errorBody)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw LLMError.parseError("Failed to parse Ollama chat response")
        }

        return content
    }

    private func streamingOllamaChatCompletion(
        system: String,
        user: String,
        temperature: Double,
        maxTokens: Int,
        timeout: TimeInterval,
        onChunk: @escaping (String) async throws -> Void
    ) async throws {
        let request = try ollamaChatRequest(
            system: system,
            user: user,
            temperature: temperature,
            maxTokens: maxTokens,
            timeout: timeout,
            stream: true
        )

        let streamStartedAt = Date()
        print("[LLM] Starting Ollama native streaming refine request")
        let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        guard httpResponse.statusCode == 200 else {
            var errorData = Data()
            for try await byte in asyncBytes { errorData.append(byte) }
            let errBody = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw LLMError.httpError(statusCode: httpResponse.statusCode, body: errBody)
        }

        var chunkCount = 0
        var firstChunkLatencyMs: Int?
        for try await rawLine in asyncBytes.lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if let error = json["error"] as? String {
                throw LLMError.parseError("Ollama stream error: \(error)")
            }

            if let message = json["message"] as? [String: Any],
               let content = message["content"] as? String,
               !content.isEmpty {
                chunkCount += 1
                if firstChunkLatencyMs == nil {
                    firstChunkLatencyMs = Int(Date().timeIntervalSince(streamStartedAt) * 1000)
                    print("[LLM] First Ollama stream chunk after \(firstChunkLatencyMs ?? 0) ms")
                }
                try await onChunk(content)
            }

            if let done = json["done"] as? Bool, done {
                break
            }
        }

        guard chunkCount > 0 else {
            throw LLMError.emptyStream
        }

        let totalLatencyMs = Int(Date().timeIntervalSince(streamStartedAt) * 1000)
        print("[LLM] Ollama stream completed with \(chunkCount) chunks in \(totalLatencyMs) ms")
    }

    private func ollamaChatRequest(
        system: String,
        user: String,
        temperature: Double,
        maxTokens: Int,
        timeout: TimeInterval,
        stream: Bool
    ) throws -> URLRequest {
        guard let url = ollamaChatURL() else {
            throw LLMError.invalidURL(baseURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "stream": stream,
            "think": false,
            "options": [
                "temperature": temperature,
                "num_predict": maxTokens
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func ollamaChatURL() -> URL? {
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else {
            return nil
        }
        components.path = "/api/chat"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private var effectiveProvider: LLMProvider {
        provider
    }

    private func inferredProvider(for baseURL: String) -> LLMProvider {
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else {
            return .openAICompatible
        }
        if url.port == 11434 { return .ollamaNative }
        if let host = url.host?.lowercased(), host.contains("ollama") { return .ollamaNative }
        return .openAICompatible
    }

    // MARK: - Response Parsing

    /// Internal (not private) so unit tests can assert parsing of a streamed-JSON-with-thinking
    /// accumulation string into the five structured sections.
    func parseSummaryResponse(_ text: String) throws -> MeetingSummary {
        // Extract JSON from response (handle markdown code blocks)
        var jsonString = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if jsonString.hasPrefix("```json") {
            jsonString = String(jsonString.dropFirst(7))
        } else if jsonString.hasPrefix("```") {
            jsonString = String(jsonString.dropFirst(3))
        }
        if jsonString.hasSuffix("```") {
            jsonString = String(jsonString.dropLast(3))
        }
        jsonString = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let data = jsonString.data(using: .utf8) else {
            throw LLMError.parseError("Failed to convert response to data")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.parseError("Failed to parse JSON: \(jsonString.prefix(200))")
        }

        let overview = json["overview"] as? String ?? "无摘要"
        let keyPoints = json["keyPoints"] as? [String] ?? []
        let decisions = json["decisions"] as? [String] ?? []
        let followUps = json["followUps"] as? [String] ?? []

        var actionItems: [ActionItem] = []
        if let items = json["actionItems"] as? [[String: Any]] {
            for item in items {
                let desc = item["description"] as? String ?? ""
                let assignee = item["assignee"] as? String
                let deadline = item["deadline"] as? String
                actionItems.append(ActionItem(description: desc, assignee: assignee, deadline: deadline))
            }
        }

        return MeetingSummary(
            overview: overview,
            keyPoints: keyPoints,
            decisions: decisions,
            actionItems: actionItems,
            followUps: followUps,
            generatedAt: Date(),
            model: model
        )
    }

    private func sseDataPayload(from rawLine: String) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix(":") else { return nil }
        guard line.hasPrefix("data:") else { return nil }
        return String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
    }

    private func extractStreamFragments(from json: [String: Any]) -> [String] {
        guard let choices = json["choices"] as? [[String: Any]] else { return [] }

        var fragments: [String] = []
        for choice in choices {
            if let delta = choice["delta"] as? [String: Any] {
                fragments.append(contentsOf: extractTextFragments(from: delta["content"]))
            }
            if let message = choice["message"] as? [String: Any] {
                fragments.append(contentsOf: extractTextFragments(from: message["content"]))
            }
            if let text = choice["text"] as? String, !text.isEmpty {
                fragments.append(text)
            }
        }
        return fragments
    }

    private func extractTextFragments(from value: Any?) -> [String] {
        guard let value else { return [] }

        if let text = value as? String {
            return text.isEmpty ? [] : [text]
        }

        if let items = value as? [Any] {
            var fragments: [String] = []
            for item in items {
                if let text = item as? String, !text.isEmpty {
                    fragments.append(text)
                    continue
                }
                guard let dict = item as? [String: Any] else { continue }

                if let text = dict["text"] as? String, !text.isEmpty {
                    fragments.append(text)
                    continue
                }
                if let nested = dict["content"] as? String, !nested.isEmpty {
                    fragments.append(nested)
                    continue
                }
                if let nestedItems = dict["content"] as? [Any] {
                    fragments.append(contentsOf: extractTextFragments(from: nestedItems))
                }
            }
            return fragments
        }

        return []
    }

    // MARK: - Test Connection

    static func testConnection(provider: LLMProvider, baseURL: String, model: String, apiKey: String) async throws -> TestConnectionResult {
        let start = Date()

        // Ephemeral session with strict 10s timeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)

        let url: URL
        var request: URLRequest

        if provider == .ollamaNative {
            guard var components = URLComponents(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else {
                throw LLMError.invalidURL(baseURL)
            }
            components.path = "/api/chat"
            components.query = nil
            components.fragment = nil
            guard let u = components.url else { throw LLMError.invalidURL(baseURL) }
            url = u

            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }

            let body: [String: Any] = [
                "model": model,
                "messages": [["role": "user", "content": "Hi"]],
                "stream": false,
                "think": false,
                "options": ["num_predict": 1]
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else {
            var urlString = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if urlString.hasSuffix("/v1/chat/completions") || urlString.hasSuffix("/chat/completions") {
                // use as-is
            } else {
                if urlString.hasSuffix("/api") {
                    urlString += "/v1"
                } else if !urlString.hasSuffix("/v1") {
                    urlString += "/v1"
                }
                urlString += "/chat/completions"
            }
            guard let u = URL(string: urlString) else { throw LLMError.invalidURL(urlString) }
            url = u

            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

            let body: [String: Any] = [
                "model": model,
                "messages": [["role": "user", "content": "Hi"]],
                "max_tokens": 1
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: request)
        let latencyMs = Int(Date().timeIntervalSince(start) * 1000)

        guard let httpResponse = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        guard httpResponse.statusCode == 200 else {
            let errBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw LLMError.httpError(statusCode: httpResponse.statusCode, body: errBody)
        }

        let responseModel: String
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let m = json["model"] as? String {
            responseModel = m
        } else {
            responseModel = model
        }

        return TestConnectionResult(modelName: responseModel, latencyMs: latencyMs)
    }
}

enum LLMError: LocalizedError {
    case invalidURL(String)
    case invalidResponse
    case httpError(statusCode: Int, body: String)
    case parseError(String)
    case emptyStream
    case invalidRefineTemplate(String)
    case notConfigured

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .invalidResponse: return "Invalid response"
        case .httpError(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .parseError(let msg): return "Parse error: \(msg)"
        case .emptyStream: return "Stream finished without any text fragments"
        case .invalidRefineTemplate(let message): return message
        case .notConfigured: return "LLM service not configured (missing API key)"
        }
    }
}
