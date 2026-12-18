import Foundation

struct LLMRuntimeConfig: Equatable {
    var baseURL: String
    var model: String
    var apiKey: String
}

enum LLMConfigurationSource: Equatable {
    case env
    case partialOverride
    case custom

    var summary: String {
        switch self {
        case .env:
            return "env 文件"
        case .partialOverride:
            return "部分自定义"
        case .custom:
            return "自定义设置"
        }
    }
}

enum LLMConnectionResult {
    case success(models: [String])
    case modelNotFound(available: [String])
    case unauthorized
    case networkError(Error)
    case httpError(statusCode: Int, body: String)
    case invalidURL
    case invalidResponse
}

class LLMService {
    static let shared = LLMService()
    private static let fallbackConfig = LLMRuntimeConfig(
        baseURL: "https://openrouter.ai/api",
        model: "google/gemini-3-flash-preview",
        apiKey: ""
    )

    private let configLock = NSLock()
    private var envConfig: LLMRuntimeConfig
    private var effectiveConfig: LLMRuntimeConfig
    private var userOverride: LLMUserOverride

    private let longTimeoutSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config)
    }()

    private init() {
        self.envConfig = Self.fallbackConfig
        self.effectiveConfig = Self.fallbackConfig
        self.userOverride = SharedDefaults.shared.llmUserOverride()
        reloadConfigurationFromStorage()
    }

    var currentConfig: LLMRuntimeConfig {
        withConfigLock { effectiveConfig }
    }

    var envBackedConfig: LLMRuntimeConfig {
        withConfigLock { envConfig }
    }

    var currentOverride: LLMUserOverride {
        withConfigLock { userOverride }
    }

    var configurationSource: LLMConfigurationSource {
        let override = currentOverride
        let overrideCount = [override.baseURL, override.model, override.apiKey]
            .compactMap { $0 }
            .count
        if overrideCount == 0 {
            return .env
        }
        return overrideCount == 3 ? .custom : .partialOverride
    }

    func reloadConfigurationFromStorage() {
        let newEnvConfig = loadEnvConfig()
        let newOverride = SharedDefaults.shared.llmUserOverride()
        let newEffectiveConfig = Self.applyUserOverrides(newOverride, to: newEnvConfig)
        withConfigLock {
            envConfig = newEnvConfig
            userOverride = newOverride
            effectiveConfig = newEffectiveConfig
        }
        #if DEBUG
        print("[LLM] Config reloaded — model: \(newEffectiveConfig.model), baseURL: \(newEffectiveConfig.baseURL)")
        #endif
    }

    private func loadEnvConfig() -> LLMRuntimeConfig {
        var config = Self.fallbackConfig

        // Look for .env in the app bundle or Documents directory
        let possiblePaths = [
            Bundle.main.path(forResource: ".env", ofType: nil),
            Bundle.main.path(forResource: "env", ofType: nil),
        ].compactMap { $0 }

        var envPath: String? = possiblePaths.first

        // Also check Documents directory
        if envPath == nil {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let docsEnv = docs.appendingPathComponent(".env").path
            if FileManager.default.fileExists(atPath: docsEnv) {
                envPath = docsEnv
            }
        }

        guard let path = envPath, let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return config
        }

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)

            switch key {
            case "base_url": config.baseURL = value
            case "model": config.model = value
            case "api_key": config.apiKey = value
            default: break
            }
        }

        return config
    }

    private static func applyUserOverrides(_ override: LLMUserOverride, to config: LLMRuntimeConfig) -> LLMRuntimeConfig {
        LLMRuntimeConfig(
            baseURL: override.baseURL ?? config.baseURL,
            model: override.model ?? config.model,
            apiKey: override.apiKey ?? config.apiKey
        )
    }

    // Allow runtime configuration
    func configure(baseURL: String? = nil, model: String? = nil, apiKey: String? = nil) {
        withConfigLock {
            effectiveConfig = LLMRuntimeConfig(
                baseURL: baseURL ?? effectiveConfig.baseURL,
                model: model ?? effectiveConfig.model,
                apiKey: apiKey ?? effectiveConfig.apiKey
            )
        }
    }

    var isConfigured: Bool {
        let config = currentConfig
        return !config.apiKey.isEmpty && !config.baseURL.isEmpty
    }

    static func validateBaseURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              components.host != nil else {
            return nil
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func checkConnection(baseURL: String, apiKey: String, model: String?) async -> LLMConnectionResult {
        var urlString = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !urlString.isEmpty else { return .invalidURL }

        // Build /v1/models URL using same logic as chatCompletion
        if urlString.hasSuffix("/v1/chat/completions") {
            // Strip /chat/completions, keep /v1
            urlString = String(urlString.dropLast("/chat/completions".count))
            urlString += "/models"
        } else if urlString.hasSuffix("/chat/completions") {
            urlString = String(urlString.dropLast("/chat/completions".count))
            if !urlString.hasSuffix("/v1") {
                urlString += "/v1"
            }
            urlString += "/models"
        } else if urlString.hasSuffix("/api") {
            urlString += "/v1/models"
        } else if urlString.hasSuffix("/v1") {
            urlString += "/models"
        } else {
            urlString += "/v1/models"
        }

        guard let url = URL(string: urlString) else { return .invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            return .networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return .invalidResponse
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            return .unauthorized
        }

        guard httpResponse.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            return .httpError(statusCode: httpResponse.statusCode, body: body)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArray = json["data"] as? [[String: Any]] else {
            return .invalidResponse
        }

        let models = dataArray.compactMap { $0["id"] as? String }

        if let targetModel = model, !targetModel.isEmpty {
            if !models.contains(targetModel) {
                return .modelNotFound(available: models)
            }
        }

        return .success(models: models)
    }

    // MARK: - Meeting Summarization

    private func buildSummarizationPrompts(transcript: String, hasSpeakerLabels: Bool) -> (system: String, user: String) {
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

        if hasSpeakerLabels {
            systemPrompt += "\n\n说话人标注说明：转写每行可能以方括号包裹的说话人姓名开头（如 `[说话人 1]` 或用户自定义的姓名 `[张三]`），表示该行由这位说话人发言；无前缀＝紧接上一位说话人的同一发言或无法判定的片段。请在行动项(actionItems)的 assignee 中尽量填写对应说话人姓名（如「张三」「说话人 2」）；无法判断时 assignee 用 null；不要臆造未在转写中出现的说话人或归属。"
        }

        let userPrompt = "以下是会议转写文本，请生成会议摘要：\n\n\(transcript)"
        return (systemPrompt, userPrompt)
    }

    func summarizeMeeting(transcript: String, hasSpeakerLabels: Bool = false) async throws -> MeetingSummary {
        let (systemPrompt, userPrompt) = buildSummarizationPrompts(transcript: transcript, hasSpeakerLabels: hasSpeakerLabels)
        let responseText = try await chatCompletion(
            system: systemPrompt,
            user: userPrompt,
            timeout: 300,
            session: longTimeoutSession
        )
        return try parseSummaryResponse(responseText)
    }

    func summarizeMeetingStreaming(
        transcript: String,
        hasSpeakerLabels: Bool = false,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> MeetingSummary {
        let (systemPrompt, userPrompt) = buildSummarizationPrompts(transcript: transcript, hasSpeakerLabels: hasSpeakerLabels)
        var accumulated = ""
        try await streamingChatCompletion(
            system: systemPrompt,
            user: userPrompt,
            temperature: 0.3,
            maxTokens: 4096,
            timeout: 300,
            session: longTimeoutSession,
            onChunk: { chunk in
                accumulated += chunk
                onToken(chunk)
            }
        )
        return try parseSummaryResponse(stripThinkingTokens(accumulated))
    }

    // MARK: - OpenAI-Compatible Chat Completion

    private func chatCompletion(
        system: String, user: String,
        temperature: Double = 0.3,
        maxTokens: Int = 4096,
        timeout: TimeInterval = 120,
        session: URLSession? = nil
    ) async throws -> String {
        let config = currentConfig
        // Build URL: normalize base_url → .../v1/chat/completions
        // Handles: .../v1, .../v1/, .../api, .../api/, bare domain, already-complete URL
        var urlString = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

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
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "temperature": temperature,
            "max_tokens": maxTokens
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let usedSession = session ?? URLSession.shared
        let (data, response) = try await usedSession.data(for: request)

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

        return stripThinkingTokens(content)
    }

    private func stripThinkingTokens(_ text: String) -> String {
        var result = text
        while let startRange = result.range(of: "<think>"),
              let endRange = result.range(of: "</think>", range: startRange.upperBound..<result.endIndex) {
            result.removeSubrange(startRange.lowerBound..<endRange.upperBound)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Response Parsing

    private func parseSummaryResponse(_ text: String) throws -> MeetingSummary {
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
            model: currentConfig.model
        )
    }

    // MARK: - Meeting Title Generation

    /// 同时生成会议标题和 3 个关键词标签（一次 LLM 调用）
    func generateMeetingTitleAndTags(transcript: String) async throws -> (title: String, tags: [String]) {
        let systemPrompt = """
        你是会议标题和标签生成器。根据会议转写文本，输出如下 JSON（不要输出其他内容）：
        {"title": "8-20字的会议标题", "tags": ["关键词1", "关键词2", "关键词3"]}

        规则：
        - title：简短准确，概括核心主题，不加引号
        - tags：3个关键词，每个2-4字，名词或短语，不重复，不含标点
        """
        let truncated = String(transcript.prefix(2000))
        let userPrompt = "请为以下会议生成标题和标签：\n\n\(truncated)"

        let responseText = try await chatCompletion(
            system: systemPrompt,
            user: userPrompt,
            temperature: 0.3,
            maxTokens: 128,
            timeout: 30
        )
        return parseTitleAndTagsResponse(responseText, defaultTitle: "未命名会议", maxTitleLength: 30)
    }

    func generateMeetingTitle(transcript: String) async throws -> String {
        let systemPrompt = "你是会议标题生成器。根据会议转写文本，生成一个简短、准确的会议标题（8-20字），概括会议的核心主题。只返回标题文字，不要加引号、标点或其他内容。"
        let truncated = String(transcript.prefix(2000))
        let userPrompt = "请为以下会议生成标题：\n\n\(truncated)"

        let result = try await chatCompletion(
            system: systemPrompt,
            user: userPrompt,
            temperature: 0.3,
            maxTokens: 64,
            timeout: 30
        )
        let title = result.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019}\u{300A}\u{300B}\u{3010}\u{3011}"))
        return title.isEmpty ? "未命名会议" : String(title.prefix(30))
    }

    // MARK: - Voice Memo Organization

    func organizeVoiceMemo(text: String) async throws -> String {
        let systemPrompt = """
        你是一个智能备忘录整理助手。请对语音转写的备忘录内容进行整理，输出格式如下：

        ## 摘要
        用1-2句话概括备忘内容

        ## 要点
        - 提取的要点1
        - 提取的要点2
        ...

        ## 待办事项
        - [ ] 提取的待办1（如有）
        ...

        规则：
        1. 修正口语化表达为书面语
        2. 去除语气词、重复内容
        3. 保留所有关键信息
        4. 如果没有待办事项，省略该部分
        5. 直接输出整理结果，不要额外解释
        """
        let userPrompt = "请整理以下语音备忘录：\n\n\(text)"

        return try await chatCompletion(
            system: systemPrompt,
            user: userPrompt,
            temperature: 0.3,
            maxTokens: 2048,
            timeout: 30
        )
    }

    /// 同时生成备忘标题和 3 个关键词标签（一次 LLM 调用）
    func generateMemoTitleAndTags(text: String) async throws -> (title: String, tags: [String]) {
        let systemPrompt = """
        你是备忘标题和标签生成器。根据备忘内容，输出如下 JSON（不要输出其他内容）：
        {"title": "4-12字的备忘标题", "tags": ["关键词1", "关键词2", "关键词3"]}

        规则：
        - title：简短准确，不加引号
        - tags：3个关键词，每个2-4字，名词或短语，不重复，不含标点
        """
        let truncated = String(text.prefix(1000))
        let userPrompt = "请为以下备忘生成标题和标签：\n\n\(truncated)"

        let responseText = try await chatCompletion(
            system: systemPrompt,
            user: userPrompt,
            temperature: 0.3,
            maxTokens: 160,
            timeout: 15
        )
        return parseTitleAndTagsResponse(responseText, defaultTitle: "语音备忘", maxTitleLength: 20)
    }

    func generateMemoTitle(text: String) async throws -> String {
        let systemPrompt = "你是标题生成器。根据备忘录内容，生成一个简短、准确的标题（4-12字）。只返回标题文字，不要加引号、标点或其他内容。"
        let truncated = String(text.prefix(1000))
        let userPrompt = "请为以下备忘录生成标题：\n\n\(truncated)"

        let result = try await chatCompletion(
            system: systemPrompt,
            user: userPrompt,
            temperature: 0.3,
            maxTokens: 32,
            timeout: 15
        )
        let title = result.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019}\u{300A}\u{300B}\u{3010}\u{3011}"))
        return title.isEmpty ? "语音备忘" : String(title.prefix(20))
    }

    // MARK: - Title + Tags Response Parsing

    /// 解析 {"title": "...", "tags": [...]} JSON 响应，失败时降级：tags 返回空数组
    private func parseTitleAndTagsResponse(
        _ text: String,
        defaultTitle: String,
        maxTitleLength: Int
    ) -> (title: String, tags: [String]) {
        let quoteSet = CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019}\u{300A}\u{300B}\u{3010}\u{3011}")
        var jsonString = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if jsonString.hasPrefix("```json") { jsonString = String(jsonString.dropFirst(7)) }
        else if jsonString.hasPrefix("```") { jsonString = String(jsonString.dropFirst(3)) }
        if jsonString.hasSuffix("```") { jsonString = String(jsonString.dropLast(3)) }
        jsonString = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Isolate the JSON object substring { ... } from any surrounding prose/labels.
        if let lo = jsonString.firstIndex(of: "{"), let hi = jsonString.lastIndex(of: "}"), lo < hi {
            jsonString = String(jsonString[lo...hi])
        }

        func cleanTitle(_ s: String) -> String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: quoteSet)
            return String(t.prefix(maxTitleLength))
        }

        // 1) Strict JSON parse (handles the well-formed case).
        if let data = jsonString.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var title = cleanTitle(json["title"] as? String ?? "")
            if title.isEmpty { title = defaultTitle }
            let tags: [String] = (json["tags"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(3)
                .map { String($0.prefix(10)) }
            return (title, tags)
        }

        // 2) Robust regex fallback for truncated / wrapped / invalid JSON
        //    (e.g. maxTokens cut the JSON mid-tags, leaving "title" intact but the object unparseable).
        func firstCapture(_ pattern: String, in s: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
            let range = NSRange(s.startIndex..., in: s)
            guard let m = re.firstMatch(in: s, options: [], range: range), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: s) else { return nil }
            return String(s[r])
        }
        let src = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // complete title value: "title": "..."
        if let t = firstCapture("\"title\"\\s*:\\s*\"([^\"]+)\"", in: src) {
            return (cleanTitle(t).isEmpty ? defaultTitle : cleanTitle(t), regexTags(src))
        }
        // truncated title value (no closing quote): "title": "....
        if let t = firstCapture("\"title\"\\s*:\\s*\"(.+)", in: src) {
            let cleaned = cleanTitle(t.replacingOccurrences(of: "\"", with: ""))
            if !cleaned.isEmpty { return (cleaned, regexTags(src)) }
        }

        // 3) Last resort: strip JSON noise so we NEVER surface raw `{"title": ...` to the user.
        var fallback = src
        for token in ["```json", "```", "{", "}", "\"title\"", "\"tags\"", ":", "[", "]"] {
            fallback = fallback.replacingOccurrences(of: token, with: " ")
        }
        fallback = cleanTitle(fallback)
        return (fallback.isEmpty ? defaultTitle : fallback, [])
    }

    /// Best-effort tag extraction from a possibly-truncated JSON-ish string.
    private func regexTags(_ s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "\"tags\"\\s*:\\s*\\[([^\\]]*)", options: []) else { return [] }
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, options: [], range: range), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return [] }
        return String(s[r])
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'\n\t")) }
            .filter { !$0.isEmpty }
            .prefix(3)
            .map { String($0.prefix(10)) }
    }

    // MARK: - Text Refinement

    static let refineTemplatePlaceholder = RefineTemplateConfig.placeholder
    static let defaultRefineTemplate = RefineTemplateConfig.defaultTemplate
    static let minimalRefineSystemPrompt = "你是语音转写润色助手。严格遵循用户消息中的要求，只输出最终润色结果，不解释。"

    func refineText(_ rawText: String, customPrompt: String? = nil) async -> String? {
        guard isConfigured, rawText.count >= 4 else { return nil }
        do {
            let renderedTemplate = try Self.renderRefineTemplate(
                Self.resolveRefineTemplate(customTemplate: customPrompt),
                transcript: rawText
            )
            let result = try await chatCompletion(
                system: Self.minimalRefineSystemPrompt,
                user: renderedTemplate,
                temperature: 0.2,
                maxTokens: min(max(rawText.count * 2, 256), 1024),
                timeout: 15
            )
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            print("[LLM] refineText failed: \(error)")
            return nil
        }
    }

    /// Streaming version of refineText — yields token chunks as they arrive from the LLM.
    func refineTextStream(_ rawText: String, customPrompt: String? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard isConfigured, rawText.count >= 4 else {
                    continuation.finish()
                    return
                }
                let maxTokens = min(max(rawText.count * 2, 256), 1024)
                do {
                    let renderedTemplate = try Self.renderRefineTemplate(
                        Self.resolveRefineTemplate(customTemplate: customPrompt),
                        transcript: rawText
                    )
                    try await streamingChatCompletion(
                        system: Self.minimalRefineSystemPrompt,
                        user: renderedTemplate,
                        temperature: 0.2,
                        maxTokens: maxTokens,
                        timeout: 15
                    ) { chunk in
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    print("[LLM] refineTextStream failed: \(error)")
                    continuation.finish(throwing: error)
                }
            }
            // Cancel the URLSession request when consumer cancels iteration
            continuation.onTermination = { _ in task.cancel() }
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
        onChunk: @escaping (String) -> Void
    ) async throws {
        let config = currentConfig
        var urlString = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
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
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": config.model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": true
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let usedSession = session ?? URLSession.shared
        let (asyncBytes, response) = try await usedSession.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw LLMError.invalidResponse }
        guard httpResponse.statusCode == 200 else {
            var errorData = Data()
            for try await byte in asyncBytes { errorData.append(byte) }
            let body = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw LLMError.httpError(statusCode: httpResponse.statusCode, body: body)
        }

        for try await line in asyncBytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let dataStr = String(line.dropFirst(6))
            if dataStr == "[DONE]" { break }
            guard let data = dataStr.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String,
                  !content.isEmpty else { continue }
            onChunk(content)
        }
    }

    private func withConfigLock<T>(_ body: () -> T) -> T {
        configLock.lock()
        defer { configLock.unlock() }
        return body()
    }
}

enum LLMError: LocalizedError {
    case invalidURL(String)
    case invalidResponse
    case httpError(statusCode: Int, body: String)
    case parseError(String)
    case invalidRefineTemplate(String)
    case notConfigured

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .invalidResponse: return "Invalid response"
        case .httpError(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .parseError(let msg): return "Parse error: \(msg)"
        case .invalidRefineTemplate(let message): return message
        case .notConfigured: return "LLM service not configured (missing API key)"
        }
    }

    /// 永久性配置类错误：换网络/单纯重试修不了，该去检查设置。
    /// 4xx（鉴权 401/403、参数 400、模型不存在 404 等）为 permanent；
    /// 408（请求超时）与 429（限流）是瞬态，除外。invalidResponse / parseError
    /// 可能是服务瞬时抽风（如网关 502 页），保持 recoverable。
    /// （CODE-P2-5：对齐 macOS「永久错不推高 consecutiveASRFailures」的分类哲学。）
    var isPermanentConfigurationError: Bool {
        switch self {
        case .httpError(let code, _):
            return (400...499).contains(code) && code != 408 && code != 429
        case .invalidURL, .notConfigured, .invalidRefineTemplate:
            return true
        case .invalidResponse, .parseError:
            return false
        }
    }
}
