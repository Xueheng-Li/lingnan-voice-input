import Foundation

/// Shared Bearer-token auth for remote ASR + diarization endpoints.
/// The header is omitted whenever the resolved token is empty (default for localhost).
enum APIAuth {
    static let defaultsKey = "apiAuthToken"

    /// Default token is empty for local loopback services. Configure a Bearer token
    /// via Settings if your remote ASR or diarization proxy requires authentication.
    static let defaultToken = ""

    /// User override read from UserDefaults (trimmed; empty → nil).
    static func storedOverride(from defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: defaultsKey) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Effective token: non-empty override wins, else compiled default.
    static func resolvedToken(from defaults: UserDefaults = .standard) -> String {
        storedOverride(from: defaults) ?? defaultToken
    }

    /// Set `Authorization: Bearer <token>`; omits the header when the resolved token is empty.
    static func authorize(_ request: inout URLRequest, defaults: UserDefaults = .standard) {
        let token = resolvedToken(from: defaults)
        guard !token.isEmpty else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
}

struct ASREndpointConfig: Equatable {
    let baseURL: URL
    let transcriptionURL: URL
    let healthURL: URL
}

struct ASRService {
    static let defaultsKey = "asrBaseURL"
    /// Default ASR endpoint = the local Mac MLX service (LocalASRServiceManager.localBaseURL, :19527).
    static let defaultBaseURL = URL(string: "http://127.0.0.1:19527")!
    static let legacyDefaultMigrationKey = "asrLegacyDefaultMigrationDoneV2"
    static let transcriptionPath = "/v1/audio/transcriptions"
    static let healthPath = "/v1/models"
    static let modelName = "Qwen3-ASR-1.7B"

    /// Dedicated URLSession with waitsForConnectivity to handle cold-start network scenarios.
    private static let dedicatedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    /// Track last successful ASR interaction to throttle prewarm requests.
    private static let successTimeLock = NSLock()
    private static var _lastSuccessTime: TimeInterval = 0
    private static var lastSuccessTime: TimeInterval {
        get { successTimeLock.lock(); defer { successTimeLock.unlock() }; return _lastSuccessTime }
        set { successTimeLock.lock(); defer { successTimeLock.unlock() }; _lastSuccessTime = newValue }
    }

    /// Prewarm interval: only prewarm if last success was more than 5 minutes ago.
    private static let prewarmInterval: TimeInterval = 300

    enum ASRError: LocalizedError {
        case invalidResponse
        case httpError(statusCode: Int)
        case missingTextField
        case invalidBaseURL(String)
        case unsupportedScheme(String)
        case missingHost(String)
        case networkError(Error)

        var errorDescription: String? {
            switch self {
            case .invalidResponse:
                return "ASR 服务返回无效响应"
            case .httpError(let statusCode):
                return "ASR 服务返回 HTTP \(statusCode)"
            case .missingTextField:
                return "ASR 响应缺少 text 字段"
            case .invalidBaseURL(let rawValue):
                return "请输入有效的 ASR 地址：\(rawValue)"
            case .unsupportedScheme(let scheme):
                return "ASR 地址仅支持 http 或 https：\(scheme)"
            case .missingHost(let rawValue):
                return "ASR 地址缺少主机名：\(rawValue)"
            case .networkError(let error):
                return "网络错误：\(error.localizedDescription)"
            }
        }
    }

    static func normalizedBaseURL(from raw: String?) throws -> URL {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return defaultBaseURL
        }

        guard var components = URLComponents(string: trimmed) else {
            throw ASRError.invalidBaseURL(trimmed)
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else {
            throw ASRError.invalidBaseURL(trimmed)
        }
        guard scheme == "http" || scheme == "https" else {
            throw ASRError.unsupportedScheme(scheme)
        }
        guard let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            throw ASRError.missingHost(trimmed)
        }

        components.scheme = scheme
        components.host = host
        components.query = nil
        components.fragment = nil

        var normalizedPath = components.percentEncodedPath
        let knownSuffixes = [
            transcriptionPath,
            healthPath,
            "/v1",
        ]
        for suffix in knownSuffixes {
            if normalizedPath.hasSuffix(suffix) {
                normalizedPath.removeLast(suffix.count)
                break
            }
        }
        while normalizedPath.hasSuffix("/") && !normalizedPath.isEmpty {
            normalizedPath.removeLast()
        }
        components.percentEncodedPath = normalizedPath

        guard let normalizedURL = components.url else {
            throw ASRError.invalidBaseURL(trimmed)
        }
        return normalizedURL
    }

    static func storedBaseURLString(from defaults: UserDefaults = .standard) -> String? {
        // Keep tests deterministic even if another suite leaves an invalid value in UserDefaults.standard.
        if RuntimeEnvironment.isRunningTests, defaults === UserDefaults.standard {
            return nil
        }
        migrateLegacyDefaultsIfNeeded(in: defaults)
        return defaults.string(forKey: defaultsKey)
    }

    /// One-shot migration hook kept for compatibility with earlier persisted defaults.
    private static func migrateLegacyDefaultsIfNeeded(in defaults: UserDefaults) {
        if RuntimeEnvironment.isRunningTests, defaults === UserDefaults.standard {
            return
        }
        if defaults.bool(forKey: legacyDefaultMigrationKey) {
            return
        }
        defaults.set(true, forKey: legacyDefaultMigrationKey)
    }

    static func validatedConfig(from defaults: UserDefaults = .standard) throws -> ASREndpointConfig {
        let baseURL = try normalizedBaseURL(from: storedBaseURLString(from: defaults))
        return ASREndpointConfig(
            baseURL: baseURL,
            transcriptionURL: derivedURL(from: baseURL, path: transcriptionPath),
            healthURL: derivedURL(from: baseURL, path: healthPath)
        )
    }

    static func config(from defaults: UserDefaults = .standard) -> ASREndpointConfig {
        (try? validatedConfig(from: defaults)) ?? ASREndpointConfig(
            baseURL: defaultBaseURL,
            transcriptionURL: derivedURL(from: defaultBaseURL, path: transcriptionPath),
            healthURL: derivedURL(from: defaultBaseURL, path: healthPath)
        )
    }

    static func currentEndpointLabel(from defaults: UserDefaults = .standard) -> String {
        if let config = try? validatedConfig(from: defaults) {
            return endpointLabel(for: config.baseURL)
        }
        return "配置无效"
    }

    static func currentEndpointSummary(from defaults: UserDefaults = .standard) -> String {
        if let config = try? validatedConfig(from: defaults) {
            return "\(endpointLabel(for: config.baseURL)) · \(endpointDetail(for: config.baseURL))"
        }

        let raw = storedBaseURLString(from: defaults)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw, !raw.isEmpty {
            return "配置无效 · \(raw)"
        }
        return "\(endpointLabel(for: defaultBaseURL)) · \(endpointDetail(for: defaultBaseURL))"
    }

    /// R4 (T3): when the failover coordinator has temporarily routed us to the public proxy, the
    /// endpoint menu line must read as an informational "临时公网…自动切回" rather than as if the user
    /// permanently changed their default. `onFallback` is supplied by AppState's coordinator.
    static func failoverMenuSummary(onFallback: Bool, from defaults: UserDefaults = .standard) -> String {
        guard onFallback else { return currentEndpointMenuSummary(from: defaults) }
        let host = ASRFailover.resolvedFallbackBaseURL(from: defaults).host ?? "备用端点"
        return "临时备用（\(host)）⤳ 本地恢复后自动切回"
    }

    static func currentEndpointMenuSummary(from defaults: UserDefaults = .standard) -> String {
        if let config = try? validatedConfig(from: defaults) {
            return "\(endpointLabel(for: config.baseURL)) · \(endpointDetail(for: config.baseURL))"
        }

        let raw = storedBaseURLStringForDisplay(from: defaults)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw, !raw.isEmpty {
            return "配置无效 · \(truncatedMenuDetail(raw))"
        }
        return "\(endpointLabel(for: defaultBaseURL)) · \(endpointDetail(for: defaultBaseURL))"
    }

    static func endpointLabel(for baseURL: URL) -> String {
        guard let host = baseURL.host?.lowercased() else { return "自定义" }
        // Local ASR service detection (before general LAN check)
        if (host == "localhost" || host == "127.0.0.1") && baseURL.port == LocalASRServiceManager.localPort {
            return "本地"
        }
        if host == defaultBaseURL.host?.lowercased() && baseURL.port == defaultBaseURL.port {
            return "公网"
        }
        if host == "localhost" || host == "127.0.0.1" || isPrivateLAN(host: host) {
            return "局域网"
        }
        if isZeroTier(host: host) {
            return "ZeroTier"
        }
        return "自定义"
    }

    static func endpointDetail(for baseURL: URL) -> String {
        guard let host = baseURL.host, !host.isEmpty else {
            return baseURL.absoluteString
        }

        let port = baseURL.port.map { ":\($0)" } ?? ""
        let path = baseURL.path == "/" || baseURL.path.isEmpty ? "" : baseURL.path
        return "\(host)\(port)\(path)"
    }

    private static func storedBaseURLStringForDisplay(from defaults: UserDefaults) -> String? {
        defaults.string(forKey: defaultsKey)
    }

    private static func truncatedMenuDetail(_ raw: String, limit: Int = 48) -> String {
        guard raw.count > limit else { return raw }
        let prefix = raw.prefix(limit - 1)
        return "\(prefix)…"
    }

    /// Whether an error is recoverable and worth retrying. R4: exposed `internal` so AppState's
    /// per-segment ledger / retry / failover decisions can classify caught errors with the same
    /// policy as the built-in single retry (and so it can be unit-tested directly).
    static func isRecoverableError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet:
                return true
            default:
                return false
            }
        }
        if let asrError = error as? ASRError, case .httpError(let code) = asrError {
            return [408, 429, 500, 502, 503, 504].contains(code)
        }
        return false
    }

    /// Send WAV audio data to the vLLM ASR API and return the transcribed text.
    /// Automatically retries once on recoverable errors after a 0.5s delay.
    /// - Parameter timeout: Optional timeout in seconds. When nil, uses default 30s.
    /// - Parameter context: Optional hotword / domain text injected as the ASR
    ///   `context` (system_prompt) + OpenAI-style `prompt` multipart fields to bias
    ///   recognition toward proper nouns. When nil/empty, the request body is
    ///   byte-for-byte identical to the no-hotword path.
    static func transcribe(audioData: Data, timeout: TimeInterval? = nil, context: String? = nil) async throws -> String {
        do {
            return try await performTranscribe(audioData: audioData, timeout: timeout, context: context)
        } catch {
            guard isRecoverableError(error) else { throw error }
            print("[ASRService] Recoverable error, retrying after 0.5s: \(error.localizedDescription)")
            try await Task.sleep(nanoseconds: 500_000_000)
            return try await performTranscribe(audioData: audioData, timeout: timeout, context: context)
        }
    }

    /// Core transcription request logic.
    private static func performTranscribe(audioData: Data, timeout: TimeInterval? = nil, context: String? = nil) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        let config = try validatedConfig()

        var request = URLRequest(url: config.transcriptionURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        APIAuth.authorize(&request)
        request.timeoutInterval = timeout ?? 30  // Default 30s; realtime mode uses 8s

        // Build multipart/form-data body
        var body = Data()
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n")
        body.append("Content-Type: audio/wav\r\n\r\n")
        body.append(audioData)
        body.append("\r\n")
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        body.append("\(modelName)\r\n")

        // Hotword / context injection (ADDITIVE). Only when non-empty so the
        // no-hotword path is byte-for-byte identical to before. Send BOTH
        // `context` (local-asr-service system_prompt) and `prompt`
        // (OpenAI/vLLM standard) with the SAME value so a failover to the public
        // vLLM proxy degrades gracefully (vLLM reads `prompt`, ignores `context`;
        // local server prefers `context`, falls back to `prompt`).
        if let context = context?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            body.append("--\(boundary)\r\n")
            body.append("Content-Disposition: form-data; name=\"context\"\r\n\r\n")
            body.append("\(context)\r\n")
            body.append("--\(boundary)\r\n")
            body.append("Content-Disposition: form-data; name=\"prompt\"\r\n\r\n")
            body.append("\(context)\r\n")
        }

        body.append("--\(boundary)--\r\n")
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await dedicatedSession.data(for: request)
        } catch {
            throw ASRError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ASRError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            throw ASRError.httpError(statusCode: httpResponse.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw ASRError.missingTextField
        }

        lastSuccessTime = ProcessInfo.processInfo.systemUptime
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prewarm the ASR connection by sending a lightweight health check.
    /// Only executes if more than 5 minutes have elapsed since the last successful ASR call.
    static func prewarmConnection() async {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSuccessTime > prewarmInterval else {
            print("[ASRService] Prewarm skipped — last success \(String(format: "%.0f", now - lastSuccessTime))s ago")
            return
        }
        do {
            let result = try await checkHealth()
            lastSuccessTime = ProcessInfo.processInfo.systemUptime
            print("[ASRService] Prewarm succeeded — model: \(result.model)")
        } catch {
            print("[ASRService] Prewarm failed: \(error.localizedDescription)")
        }
    }

    /// Check ASR service health via vLLM /v1/models endpoint. Returns the model id as both status and model name.
    /// R4 (T3): `baseURL == nil` (default) probes the currently-configured endpoint (existing behavior,
    /// keeps every prior no-arg call source-compatible). A non-nil `baseURL` probes that specific endpoint
    /// (used by the failover loop to test whether the LOCAL endpoint has recovered while routed to public).
    static func checkHealth(baseURL: URL? = nil) async throws -> (status: String, model: String) {
        let healthURL: URL
        if let baseURL {
            healthURL = derivedURL(from: baseURL, path: healthPath)
        } else {
            healthURL = try validatedConfig().healthURL
        }
        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        APIAuth.authorize(&request)
        request.timeoutInterval = 5

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await dedicatedSession.data(for: request)
        } catch {
            throw ASRError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ASRError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            throw ASRError.httpError(statusCode: httpResponse.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArray = json["data"] as? [[String: Any]],
              let firstModel = dataArray.first,
              let modelId = firstModel["id"] as? String else {
            throw ASRError.invalidResponse
        }

        return (status: "ok", model: modelId)
    }

    private static func derivedURL(from baseURL: URL, path: String) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let basePath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = basePath.isEmpty ? path : "/\(basePath)\(path)"
        return components.url ?? baseURL.appendingPathComponent(String(path.dropFirst()))
    }

    private static func isZeroTier(host: String) -> Bool {
        let octets = host.split(separator: ".")
        guard octets.count == 4 else { return false }
        return octets.first == "100"
    }

    private static func isPrivateLAN(host: String) -> Bool {
        let octets = host.split(separator: ".")
        guard octets.count == 4,
              let first = Int(octets[0]),
              let second = Int(octets[1]) else {
            return false
        }

        if first == 10 || first == 127 { return true }
        if first == 192 && second == 168 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        return false
    }
}

// MARK: - Data Extension for Multipart Body Building

private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) {
            append(data)
        }
    }
}
