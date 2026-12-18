import Foundation

struct ASRService {
    static let modelName = "Qwen3-ASR-1.7B"

    // MARK: - Endpoint resolution (in-app configurable, stateless每次解析)

    /// 默认 ASR 服务 base 前缀（override 为空时回退）。
    /// 请在 App 设置页填入你自建的局域网或公网 ASR 服务地址（兼容 OpenAI /v1/audio/transcriptions）。
    static let defaultBaseURL = "http://127.0.0.1:19527/v1"

    /// 规范化 base：去首尾空白；去掉末尾所有 '/'；空/全空白/纯斜杠 → nil（交调用方回退默认）。
    static func normalizedBase(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var s = trimmed
        while s.hasSuffix("/") { s.removeLast() }
        return s.isEmpty ? nil : s
    }

    /// 软纠正：用户误填完整转写/健康路径时剥除尾缀还原为 base。返回 (base, 是否剥除)。
    /// 入参应为已 normalizedBase 的串。
    static func sanitizeBase(_ base: String) -> (base: String, didStrip: Bool) {
        var b = base
        // 先剥掉 query (?) 与 fragment (#)，避免带 ?foo=bar 的完整路径漏纠正。
        if let qIndex = b.firstIndex(of: "?") { b = String(b[..<qIndex]) }
        if let fIndex = b.firstIndex(of: "#") { b = String(b[..<fIndex]) }
        var stripped = false
        if b.hasSuffix("/audio/transcriptions") {
            b = String(b.dropLast("/audio/transcriptions".count)); stripped = true
        } else if b.hasSuffix("/models") {
            b = String(b.dropLast("/models".count)); stripped = true
        }
        if stripped { while b.hasSuffix("/") { b.removeLast() } }
        return (b, stripped)
    }

    /// 当前生效 base：override（已 normalize）优先，空则默认常量。
    static func resolveBaseURL() -> String {
        normalizedBase(SharedDefaults.shared.asrBaseURLOverride) ?? defaultBaseURL
    }

    /// base + "/audio/transcriptions"，失败兜底默认常量（永不强解包用户输入）。
    static func makeTranscribeURL(from rawBase: String?) -> URL {
        let base = normalizedBase(rawBase) ?? defaultBaseURL
        return URL(string: base + "/audio/transcriptions")
            ?? URL(string: defaultBaseURL + "/audio/transcriptions")!
    }

    /// base + "/models"。
    static func makeHealthURL(from rawBase: String?) -> URL {
        let base = normalizedBase(rawBase) ?? defaultBaseURL
        return URL(string: base + "/models")
            ?? URL(string: defaultBaseURL + "/models")!
    }

    // MARK: - Async transcription jobs (R2)

    /// POST base + "/jobs"（创建整段转写 job）。base 应为已 resolve 的 /v1 前缀，失败兜底默认常量。
    static func jobsCreateURL(base: String) -> URL {
        URL(string: base + "/jobs") ?? URL(string: defaultBaseURL + "/jobs")!
    }

    /// GET/DELETE base + "/jobs/{id}"（轮询状态 / 清理）。用 asrJob 快照 base，防用户改地址后打错服务器。
    static func jobStatusURL(base: String, jobId: String) -> URL {
        URL(string: base + "/jobs/\(jobId)") ?? URL(string: defaultBaseURL + "/jobs/\(jobId)")!
    }

    /// 调用点用：当前生效的转写/健康 URL（每次读 SharedDefaults override）。
    static var resolvedTranscribeURL: URL { makeTranscribeURL(from: SharedDefaults.shared.asrBaseURLOverride) }
    static var resolvedHealthURL: URL { makeHealthURL(from: SharedDefaults.shared.asrBaseURLOverride) }

    /// 供设置页摘要展示。
    static var currentBaseURL: String { resolveBaseURL() }

    enum ASRError: LocalizedError {
        case invalidResponse
        case httpError(statusCode: Int)
        case missingTextField
        case networkError(Error)

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "服务响应格式异常（可能不是兼容的 ASR 服务）"
            case .httpError(let code): return "服务端错误 HTTP \(code)"
            case .missingTextField: return "响应缺少文本字段"
            case .networkError(let e): return "网络连接失败：\(e.localizedDescription)"
            }
        }
    }

    // MARK: - Non-streaming transcription

    static func transcribe(audioData: Data) async throws -> String {
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: Self.resolvedTranscribeURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        APIAuth.authorize(&request, override: SharedDefaults.shared.apiAuthToken)
        request.timeoutInterval = 30  // Keep 30s for large chunks on slow mobile connections

        var body = Data()
        // file field
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n")
        body.append("Content-Type: audio/wav\r\n\r\n")
        body.append(audioData)
        body.append("\r\n")
        // model field
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        body.append("\(modelName)\r\n")
        // closing boundary
        body.append("--\(boundary)--\r\n")
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw ASRError.networkError(error) }

        guard let http = response as? HTTPURLResponse else { throw ASRError.invalidResponse }
        guard http.statusCode == 200 else { throw ASRError.httpError(statusCode: http.statusCode) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else { throw ASRError.missingTextField }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Streaming transcription (SSE)

    static func transcribeStreaming(audioData: Data) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    let boundary = "Boundary-\(UUID().uuidString)"
                    var request = URLRequest(url: Self.resolvedTranscribeURL)
                    request.httpMethod = "POST"
                    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                    APIAuth.authorize(&request, override: SharedDefaults.shared.apiAuthToken)
                    request.timeoutInterval = 15

                    var body = Data()
                    // file field
                    body.append("--\(boundary)\r\n")
                    body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n")
                    body.append("Content-Type: audio/wav\r\n\r\n")
                    body.append(audioData)
                    body.append("\r\n")
                    // model field
                    body.append("--\(boundary)\r\n")
                    body.append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
                    body.append("\(modelName)\r\n")
                    // stream field
                    body.append("--\(boundary)\r\n")
                    body.append("Content-Disposition: form-data; name=\"stream\"\r\n\r\n")
                    body.append("true\r\n")
                    // closing boundary
                    body.append("--\(boundary)--\r\n")
                    request.httpBody = body

                    let (bytes, response) = try await URLSession.shared.bytes(for: request)

                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        continuation.finish()
                        return
                    }

                    var passedMarker = false

                    for try await line in bytes.lines {
                        guard Task.isCancelled == false else { break }

                        // SSE lines start with "data: "
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))

                        // Stream termination
                        if payload == "[DONE]" { break }

                        // Parse JSON: {"choices":[{"delta":{"content":"..."}}]}
                        guard let jsonData = payload.data(using: .utf8),
                              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                              let choices = json["choices"] as? [[String: Any]],
                              let delta = choices.first?["delta"] as? [String: Any],
                              let content = delta["content"] as? String else { continue }

                        // Filter out prefix tokens before and including <asr_text> marker
                        if passedMarker == false {
                            if content.contains("<asr_text>") {
                                // Extract any text after the marker in this same token
                                if let range = content.range(of: "<asr_text>") {
                                    let after = String(content[range.upperBound...])
                                    let trimmed = after.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if trimmed.isEmpty == false {
                                        continuation.yield(trimmed)
                                    }
                                }
                                passedMarker = true
                            }
                            // Skip all tokens before the marker
                            continue
                        }

                        // Strip closing marker if present
                        if content.contains("</asr_text>") {
                            let cleaned = content.replacingOccurrences(of: "</asr_text>", with: "")
                            if cleaned.isEmpty == false {
                                continuation.yield(cleaned)
                            }
                            continue
                        }

                        // Yield meaningful text chunks after the marker
                        if content.isEmpty == false {
                            continuation.yield(content)
                        }
                    }
                } catch {
                    // Stream interrupted — finish gracefully
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Health check

    static func checkHealth() async throws -> (status: String, model: String) {
        try await checkHealth(at: resolvedHealthURL)
    }

    static func checkHealth(at url: URL) async throws -> (status: String, model: String) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        APIAuth.authorize(&request, override: SharedDefaults.shared.apiAuthToken)
        request.timeoutInterval = 5

        let (data, response): (Data, URLResponse)
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw ASRError.networkError(error) }

        guard let http = response as? HTTPURLResponse else { throw ASRError.invalidResponse }
        guard http.statusCode == 200 else { throw ASRError.httpError(statusCode: http.statusCode) }

        // vLLM /v1/models returns {"object":"list","data":[{"id":"model-name",...}]}
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["data"] as? [[String: Any]],
              let firstModel = models.first,
              let modelId = firstModel["id"] as? String else { throw ASRError.invalidResponse }

        return ("ok", modelId)
    }
}

enum ASREndpointSource: Equatable {
    case `default`
    case custom
    var summary: String {
        switch self {
        case .default: return "默认地址"
        case .custom:  return "自定义"
        }
    }
}

extension ASRService {
    static var endpointSource: ASREndpointSource {
        normalizedBase(SharedDefaults.shared.asrBaseURLOverride) == nil ? .default : .custom
    }
}

private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) { append(data) }
    }
}
