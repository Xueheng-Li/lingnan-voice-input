import Foundation

/// Shared Bearer-token auth for remote ASR + diarization proxies.
/// Empty by default (header omitted). Configure an in-app override if your endpoint requires auth.
enum APIAuth {
    /// Default token is empty; configure via Settings when using an authenticated remote endpoint.
    static let defaultToken = ""

    /// Resolve the effective token: non-empty override wins, else compiled default.
    static func resolvedToken(override: String?) -> String {
        if let override, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return override.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return defaultToken
    }

    /// Set `Authorization: Bearer <token>` on the request. Omits the header when the
    /// resolved token is empty (never sends a bare "Bearer ").
    static func authorize(_ request: inout URLRequest, override: String?) {
        let token = resolvedToken(override: override)
        guard !token.isEmpty else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
}

private struct LLMUserOverrideSnapshot: Codable, Equatable {
    var baseURL: String?
    var model: String?
    var apiKey: String?
}

struct LLMUserOverride: Equatable {
    var baseURL: String?
    var model: String?
    var apiKey: String?

    var isEmpty: Bool {
        baseURL == nil && model == nil && apiKey == nil
    }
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
}

/// Shared UserDefaults wrapper for IPC between the main app and keyboard extension
/// via App Group container.
final class SharedDefaults {

    static let shared = SharedDefaults()

    static let appGroupID = "group.com.example.lingnanvoice"

    private let defaults: UserDefaults

    private init() {
        guard let defaults = UserDefaults(suiteName: SharedDefaults.appGroupID) else {
            fatalError("Failed to create UserDefaults for App Group: \(SharedDefaults.appGroupID)")
        }
        self.defaults = defaults
    }

    // MARK: - Keys

    private enum Key {
        static let lastTranscription      = "lastTranscription"
        static let isRecordingRequested    = "isRecordingRequested"
        static let isRecordingActive       = "isRecordingActive"
        static let transcriptionReady      = "transcriptionReady"
        static let backgroundAudioActive   = "backgroundAudioActive"
        static let keyboardModeEnabledPreference = "keyboardModeEnabledPreference"
        static let sessionTimeoutMinutes   = "sessionTimeoutMinutes"
        static let totalDictationSeconds   = "totalDictationSeconds"
        static let totalWordsTranscribed   = "totalWordsTranscribed"
        static let aiRefineEnabled         = "aiRefineEnabled"
        static let customRefineTemplate    = "customRefineTemplate"
        static let customRefinePrompt      = "customRefinePrompt"
        static let llmUserOverrideSnapshot = "llmUserOverrideSnapshot"
        static let llmBaseURLOverride      = "llmBaseURL"
        static let llmModelOverride        = "llmModel"
        static let llmApiKeyOverride       = "llmApiKey"
        static let asrBaseURLOverride      = "asrBaseURL"
        static let streamingToken          = "streamingToken"
        static let diarizationEnabled      = "diarizationEnabled"
        static let diarizationBaseURLOverride = "diarizationBaseURL"   // matches DiarizationService.defaultsKey
        static let diarizationAutoIdentify = "diarizationAutoIdentify"
        static let apiAuthTokenOverride    = "apiAuthToken"
        static let watchProgressiveChunkingEnabled = "watchProgressiveChunkingEnabled"
        static let segmentedDictationEnabled = "segmentedDictationEnabled"
    }

    // MARK: - Transcription State

    /// The most recent transcribed text.
    var lastTranscription: String {
        get { defaults.string(forKey: Key.lastTranscription) ?? "" }
        set { defaults.set(newValue, forKey: Key.lastTranscription) }
    }

    /// Current streaming token batch (written by main app, read by keyboard extension).
    /// Calls synchronize() to minimize cross-process read-stale-cache risk.
    var streamingToken: String {
        get { defaults.string(forKey: Key.streamingToken) ?? "" }
        set { defaults.set(newValue, forKey: Key.streamingToken); defaults.synchronize() }
    }

    /// Keyboard extension sets this to `true` to request that the main app starts recording.
    var isRecordingRequested: Bool {
        get { defaults.bool(forKey: Key.isRecordingRequested) }
        set { defaults.set(newValue, forKey: Key.isRecordingRequested) }
    }

    /// Main app sets this to `true` while recording is in progress.
    var isRecordingActive: Bool {
        get { defaults.bool(forKey: Key.isRecordingActive) }
        set { defaults.set(newValue, forKey: Key.isRecordingActive) }
    }

    /// Main app sets this to `true` when a transcription result is ready to be consumed.
    var transcriptionReady: Bool {
        get { defaults.bool(forKey: Key.transcriptionReady) }
        set { defaults.set(newValue, forKey: Key.transcriptionReady) }
    }

    // MARK: - Background Session

    /// Whether the main app's background audio session is currently alive.
    var backgroundAudioActive: Bool {
        get { defaults.bool(forKey: Key.backgroundAudioActive) }
        set { defaults.set(newValue, forKey: Key.backgroundAudioActive) }
    }

    /// Whether the user wants keyboard voice mode to stay enabled.
    var keyboardModeEnabledPreference: Bool {
        get {
            if defaults.object(forKey: Key.keyboardModeEnabledPreference) != nil {
                return defaults.bool(forKey: Key.keyboardModeEnabledPreference)
            }
            return backgroundAudioActive
        }
        set {
            defaults.set(newValue, forKey: Key.keyboardModeEnabledPreference)
            defaults.synchronize()
        }
    }

    /// Configurable timeout in minutes for the background audio session.
    /// 0 = 永不超时（对应 Picker "永不" tag(0)）；key 未设置时默认 60 分钟。
    var sessionTimeoutMinutes: Int {
        get {
            // 用 object(forKey:) 区分"用户明确选了 0（永不）"与"从未设置过"
            guard defaults.object(forKey: Key.sessionTimeoutMinutes) != nil else { return 60 }
            return defaults.integer(forKey: Key.sessionTimeoutMinutes)
        }
        set { defaults.set(newValue, forKey: Key.sessionTimeoutMinutes) }
    }

    // MARK: - Statistics

    /// Cumulative total recording time in seconds.
    var totalDictationSeconds: Int {
        get { defaults.integer(forKey: Key.totalDictationSeconds) }
        set { defaults.set(newValue, forKey: Key.totalDictationSeconds) }
    }

    /// Cumulative total number of words transcribed.
    var totalWordsTranscribed: Int {
        get { defaults.integer(forKey: Key.totalWordsTranscribed) }
        set { defaults.set(newValue, forKey: Key.totalWordsTranscribed) }
    }

    // MARK: - AI Refine

    /// Whether AI text refinement is enabled for keyboard extension output.
    var aiRefineEnabled: Bool {
        get { defaults.bool(forKey: Key.aiRefineEnabled) }
        set {
            defaults.set(newValue, forKey: Key.aiRefineEnabled)
            defaults.synchronize()
        }
    }

    /// Raw custom AI refinement template for editor use. May contain invalid historical values.
    var customRefineTemplateDraft: String? {
        get {
            if let current = normalizedValue(forKey: Key.customRefineTemplate) {
                return current
            }
            return migrateLegacyCustomRefineTemplateIfNeeded()
        }
        set {
            if let newValue {
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    defaults.removeObject(forKey: Key.customRefineTemplate)
                    defaults.removeObject(forKey: Key.customRefinePrompt)
                    defaults.synchronize()
                    return
                }
                defaults.set(trimmed, forKey: Key.customRefineTemplate)
                defaults.removeObject(forKey: Key.customRefinePrompt)
            } else {
                defaults.removeObject(forKey: Key.customRefineTemplate)
                defaults.removeObject(forKey: Key.customRefinePrompt)
            }
            defaults.synchronize()
        }
    }

    /// Valid custom template for runtime use. `nil` means use the default template.
    var customRefineTemplate: String? {
        get {
            guard let draft = customRefineTemplateDraft else { return nil }
            return RefineTemplateConfig.validate(draft) == .valid ? draft : nil
        }
        set { customRefineTemplateDraft = newValue }
    }

    /// Legacy alias kept for call sites that have not been migrated yet.
    var customRefinePrompt: String? {
        get { customRefineTemplate }
        set { customRefineTemplate = newValue }
    }

    // MARK: - LLM Overrides

    var llmBaseURLOverride: String? {
        get { llmUserOverride().baseURL }
        set { mutateLLMUserOverride { $0.baseURL = newValue } }
    }

    var llmModelOverride: String? {
        get { llmUserOverride().model }
        set { mutateLLMUserOverride { $0.model = newValue } }
    }

    var llmApiKeyOverride: String? {
        get { llmUserOverride().apiKey }
        set { mutateLLMUserOverride { $0.apiKey = newValue } }
    }

    func llmUserOverride() -> LLMUserOverride {
        let snapshot = readLLMOverrideSnapshot()
        return LLMUserOverride(
            baseURL: snapshot.baseURL,
            model: snapshot.model,
            apiKey: snapshot.apiKey
        )
    }

    func saveLLMUserOverride(_ override: LLMUserOverride) {
        writeLLMOverrideSnapshot(
            LLMUserOverrideSnapshot(
                baseURL: normalize(override.baseURL),
                model: normalize(override.model),
                apiKey: normalize(override.apiKey)
            )
        )
    }

    func clearLLMOverrides() {
        defaults.removeObject(forKey: Key.llmUserOverrideSnapshot)
        defaults.removeObject(forKey: Key.llmBaseURLOverride)
        defaults.removeObject(forKey: Key.llmModelOverride)
        defaults.removeObject(forKey: Key.llmApiKeyOverride)
        defaults.synchronize()
    }

    // MARK: - ASR Overrides

    /// 用户自定义 ASR base_url（已 normalize：去空白；空串视为 nil → 走默认端点）。
    var asrBaseURLOverride: String? {
        get { normalizedValue(forKey: Key.asrBaseURLOverride) }
        set { setNormalizedValue(newValue, forKey: Key.asrBaseURLOverride); defaults.synchronize() }
    }

    /// 清除 ASR 端点自定义，回退默认常量。
    func clearASROverride() {
        defaults.removeObject(forKey: Key.asrBaseURLOverride)
        defaults.synchronize()
    }

    // MARK: - Diarization (Speaker recognition)

    /// Opt-in gate. Default false (feature ships OFF — locked decision). Absent key → false.
    var diarizationEnabled: Bool {
        get { defaults.bool(forKey: Key.diarizationEnabled) }
        set { defaults.set(newValue, forKey: Key.diarizationEnabled); defaults.synchronize() }
    }

    /// Optional: run diarization automatically once a recording finishes (default false; only
    /// reachable while `diarizationEnabled == true`).
    var diarizationAutoIdentify: Bool {
        get { defaults.bool(forKey: Key.diarizationAutoIdentify) }
        set { defaults.set(newValue, forKey: Key.diarizationAutoIdentify); defaults.synchronize() }
    }

    /// User-custom diarization base_url (normalized: trimmed; empty → nil → default endpoint).
    var diarizationBaseURLOverride: String? {
        get { normalizedValue(forKey: Key.diarizationBaseURLOverride) }
        set { setNormalizedValue(newValue, forKey: Key.diarizationBaseURLOverride); defaults.synchronize() }
    }

    /// 清除说话人识别端点自定义，回退默认常量。
    func clearDiarizationOverride() {
        defaults.removeObject(forKey: Key.diarizationBaseURLOverride)
        defaults.synchronize()
    }

    // MARK: - API Auth Token

    /// User-custom Bearer token override (normalized: trimmed; empty → nil → compiled default).
    var apiAuthToken: String? {
        get { normalizedValue(forKey: Key.apiAuthTokenOverride) }
        set { setNormalizedValue(newValue, forKey: Key.apiAuthTokenOverride); defaults.synchronize() }
    }

    /// Effective token (override → compiled default). Used by ASR/diarization request builders.
    var resolvedAPIAuthToken: String { APIAuth.resolvedToken(override: apiAuthToken) }

    // MARK: - Watch progressive chunking (R2)

    /// R2 opt-in: watch-side progressive chunk sealing (every ~60s seal a chunk and transfer it so
    /// transcription begins during a long recording). DEFAULT **OFF** — the watch is hardware-only
    /// verifiable, so the single-file-at-Finish behavior stays the unconditional default. Absent key →
    /// false → byte-for-byte current behavior (the chunk timer is never armed).
    var watchProgressiveChunkingEnabled: Bool {
        get { defaults.bool(forKey: Key.watchProgressiveChunkingEnabled) }
        set { defaults.set(newValue, forKey: Key.watchProgressiveChunkingEnabled); defaults.synchronize() }
    }

    /// 首页语音输入边录边用 Silero VAD 切段、逐段转写（默认开启，未设置 = true）。无 UI，
    /// 出问题时可写 false 退回“录完整段 → 一次转写”的旧路径。
    var segmentedDictationEnabled: Bool {
        get { defaults.object(forKey: Key.segmentedDictationEnabled) == nil ? true : defaults.bool(forKey: Key.segmentedDictationEnabled) }
        set { defaults.set(newValue, forKey: Key.segmentedDictationEnabled); defaults.synchronize() }
    }

    // MARK: - Debug

    /// Debug log message from keyboard extension (for troubleshooting IPC).
    var debugLog: String {
        get { defaults.string(forKey: "debugLog") ?? "" }
        set { defaults.set(newValue, forKey: "debugLog"); defaults.synchronize() }
    }

    // MARK: - Reset

    /// Clears all transcription-related state (does not reset statistics or configuration).
    func clear() {
        lastTranscription = ""
        isRecordingRequested = false
        isRecordingActive = false
        transcriptionReady = false
    }

    private func normalizedValue(forKey key: String) -> String? {
        guard let value = defaults.string(forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func normalize(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func setNormalizedValue(_ value: String?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(trimmed, forKey: key)
        }
    }

    @discardableResult
    private func migrateLegacyCustomRefineTemplateIfNeeded() -> String? {
        guard let legacyValue = normalizedValue(forKey: Key.customRefinePrompt) else {
            return nil
        }
        let migrated = RefineTemplateConfig.wrapLegacyPromptIfNeeded(legacyValue)
        guard !migrated.isEmpty else { return nil }
        defaults.set(migrated, forKey: Key.customRefineTemplate)
        defaults.removeObject(forKey: Key.customRefinePrompt)
        defaults.synchronize()
        return migrated
    }

    private func readLLMOverrideSnapshot() -> LLMUserOverrideSnapshot {
        if let data = defaults.data(forKey: Key.llmUserOverrideSnapshot),
           let snapshot = try? JSONDecoder().decode(LLMUserOverrideSnapshot.self, from: data) {
            return snapshot
        }

        let legacySnapshot = LLMUserOverrideSnapshot(
            baseURL: normalizedValue(forKey: Key.llmBaseURLOverride),
            model: normalizedValue(forKey: Key.llmModelOverride),
            apiKey: normalizedValue(forKey: Key.llmApiKeyOverride)
        )

        if legacySnapshot != LLMUserOverrideSnapshot(baseURL: nil, model: nil, apiKey: nil) {
            writeLLMOverrideSnapshot(legacySnapshot)
        }
        return legacySnapshot
    }

    private func writeLLMOverrideSnapshot(_ snapshot: LLMUserOverrideSnapshot) {
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Key.llmUserOverrideSnapshot)
        } else {
            defaults.removeObject(forKey: Key.llmUserOverrideSnapshot)
        }
        defaults.removeObject(forKey: Key.llmBaseURLOverride)
        defaults.removeObject(forKey: Key.llmModelOverride)
        defaults.removeObject(forKey: Key.llmApiKeyOverride)
        defaults.synchronize()
    }

    private func mutateLLMUserOverride(_ mutate: (inout LLMUserOverrideSnapshot) -> Void) {
        var snapshot = readLLMOverrideSnapshot()
        mutate(&snapshot)
        snapshot.baseURL = normalize(snapshot.baseURL)
        snapshot.model = normalize(snapshot.model)
        snapshot.apiKey = normalize(snapshot.apiKey)
        writeLLMOverrideSnapshot(snapshot)
    }
}
