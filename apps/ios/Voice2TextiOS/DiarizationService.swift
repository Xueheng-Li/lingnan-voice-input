import Foundation

// MARK: - Endpoint config

struct DiarizationEndpointConfig: Equatable {
    let baseURL: URL
    let submitURL: URL
    let healthURL: URL

    /// Poll URL for a given job id: {base}/v1/audio/diarize/{job_id}
    func pollURL(jobID: String) -> URL {
        submitURL.appendingPathComponent(jobID)
    }
}

// MARK: - Wire models (snake_case mirrors the contract JSON keys exactly)

enum DiarizationJobStatus: String, Codable, Sendable {
    case queued, processing, completed, failed
}

struct DiarizationSubmitResponse: Codable, Sendable {
    let job_id: String
    let status: DiarizationJobStatus
}

struct DiarizationSpeakerTurn: Codable, Sendable, Equatable {
    let start: Double
    let end: Double
    let speaker: String
}

/// Per-segment speaker assignment. `speaker` may be the literal `"unknown"` (zero-overlap segment).
struct SegmentSpeaker: Codable, Sendable, Equatable {
    let index: Int
    let speaker: String
}

struct DiarizationResult: Codable, Sendable {
    let speaker_count: Int
    let speaker_timeline: [DiarizationSpeakerTurn]
    let segment_speakers: [SegmentSpeaker]?
    let engine: String?
    let model: String?
}

/// `{code, message}` error object, used both for sync (400/404/500) and async (failed) surfaces.
struct DiarizationServiceError: Codable, Sendable {
    let code: String
    let message: String
}

/// Wrapper for the synchronous error body shape `{"error": {code, message}}`.
private struct DiarizationErrorEnvelope: Codable {
    let error: DiarizationServiceError?
}

struct DiarizationPollResponse: Codable, Sendable {
    let job_id: String
    let status: DiarizationJobStatus
    let error: DiarizationServiceError?
    let result: DiarizationResult?
}

struct DiarizationHealth: Codable, Sendable {
    let status: String
    let engine: String?
    let model: String?
    let model_loaded: Bool?
    let queue_depth: Int?
}

// MARK: - Segment time-range DTO (client → server `segments` form field)

struct SegmentTimeRange: Codable, Equatable, Sendable {
    let index: Int
    let start: Double
    let end: Double
}

// MARK: - Service

struct DiarizationService {
    static let defaultsKey = "diarizationBaseURL"   // matches SharedDefaults.Key.diarizationBaseURLOverride
    static let defaultBaseURL = URL(string: "http://127.0.0.1:19528")!
    static let defaultBaseURLString = "http://127.0.0.1:19528"
    static let submitPath = "/v1/audio/diarize"
    static let healthPath = "/health"

    /// Dedicated session — long resource timeout (a full submit→poll flow can take a couple of minutes
    /// on local CPU), waitsForConnectivity for cold-start. Mirrors `ASRService`'s session shape.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = true
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 600
        return URLSession(configuration: c)
    }()

    // MARK: - Errors

    enum DiarizationError: LocalizedError {
        case invalidBaseURL(String)
        case unsupportedScheme(String)
        case missingHost(String)
        case invalidResponse
        case httpError(statusCode: Int)
        case service(code: String, message: String)
        case timedOut
        case cancelled
        case networkError(Error)

        var errorDescription: String? {
            switch self {
            case .invalidBaseURL(let raw):
                return "请输入有效的说话人识别服务地址：\(raw)"
            case .unsupportedScheme(let scheme):
                return "识别服务地址仅支持 http 或 https：\(scheme)"
            case .missingHost(let raw):
                return "识别服务地址缺少主机名：\(raw)"
            case .invalidResponse:
                return "说话人识别服务返回了无效响应"
            case .httpError(let code):
                return "说话人识别服务返回 HTTP \(code)"
            case .service(_, let message):
                return message
            case .timedOut:
                return "识别超时，请重试或缩短录音"
            case .cancelled:
                return "已取消"
            case .networkError:
                return "无法连接说话人识别服务（请确认本机服务已启动）"
            }
        }

        var isCancellation: Bool { if case .cancelled = self { return true }; return false }
    }

    // MARK: - URL normalization (mirrors macOS)

    static func normalizedBaseURL(from raw: String?) throws -> URL {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return defaultBaseURL }

        guard var components = URLComponents(string: trimmed) else {
            throw DiarizationError.invalidBaseURL(trimmed)
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else {
            throw DiarizationError.invalidBaseURL(trimmed)
        }
        guard scheme == "http" || scheme == "https" else {
            throw DiarizationError.unsupportedScheme(scheme)
        }
        guard let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            throw DiarizationError.missingHost(trimmed)
        }

        components.scheme = scheme
        components.host = host
        components.query = nil
        components.fragment = nil

        var normalizedPath = components.percentEncodedPath
        let knownSuffixes = [submitPath, healthPath, "/v1"]
        for suffix in knownSuffixes where normalizedPath.hasSuffix(suffix) {
            normalizedPath.removeLast(suffix.count)
            break
        }
        while normalizedPath.hasSuffix("/") && !normalizedPath.isEmpty {
            normalizedPath.removeLast()
        }
        components.percentEncodedPath = normalizedPath

        guard let normalizedURL = components.url else {
            throw DiarizationError.invalidBaseURL(trimmed)
        }
        return normalizedURL
    }

    /// iOS adaptation: read the override from the App-Group `SharedDefaults` (stateless, re-read
    /// each call, exactly like `ASRService.resolvedTranscribeURL`). No UserDefaults threading.
    static func storedBaseURLString() -> String? {
        SharedDefaults.shared.diarizationBaseURLOverride
    }

    static func validatedConfig() throws -> DiarizationEndpointConfig {
        let baseURL = try normalizedBaseURL(from: storedBaseURLString())
        return DiarizationEndpointConfig(
            baseURL: baseURL,
            submitURL: derivedURL(from: baseURL, path: submitPath),
            healthURL: derivedURL(from: baseURL, path: healthPath)
        )
    }

    static func config() -> DiarizationEndpointConfig {
        (try? validatedConfig()) ?? DiarizationEndpointConfig(
            baseURL: defaultBaseURL,
            submitURL: derivedURL(from: defaultBaseURL, path: submitPath),
            healthURL: derivedURL(from: defaultBaseURL, path: healthPath)
        )
    }

    /// Endpoint-source label (默认地址 / 自定义) for the Settings summary — mirrors `ASRService.endpointSource`.
    static var endpointSource: DiarizationEndpointSource {
        storedBaseURLString() == nil ? .default : .custom
    }

    /// Resolved base URL string for the Settings summary line.
    static var currentBaseURLString: String {
        (try? validatedConfig().baseURL.absoluteString) ?? defaultBaseURLString
    }

    private static func derivedURL(from baseURL: URL, path: String) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let basePath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = basePath.isEmpty ? path : "/\(basePath)\(path)"
        return components.url ?? baseURL.appendingPathComponent(String(path.dropFirst()))
    }

    // MARK: - segments builder (pure)

    static func timeRanges(for meeting: Meeting) -> [SegmentTimeRange] {
        meeting.segments.sorted { $0.index < $1.index }
            .map { SegmentTimeRange(index: $0.index, start: $0.startTime, end: $0.endTime) }
    }

    // MARK: - MIME guess

    private static func mimeType(forFileName name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "wav": return "audio/wav"
        case "caf": return "audio/x-caf"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "aac": return "audio/aac"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Submit + poll (async/await, cancellable, capped)

    /// Submit the audio + segment time-ranges, poll until terminal, return the diarization result.
    /// Throws `DiarizationError.cancelled` on Task cancellation, `.timedOut` past `maxWait`.
    static func diarize(audioData: Data,
                        audioFileName: String,
                        segments: [SegmentTimeRange],
                        numSpeakers: Int? = nil,
                        pollInterval: TimeInterval = 1.5,
                        maxWait: TimeInterval = 300) async throws -> DiarizationResult {
        let cfg = try validatedConfig()
        let submit = try await submitJob(cfg, audioData: audioData, audioFileName: audioFileName,
                                         segments: segments, numSpeakers: numSpeakers)
        let deadline = Date().addingTimeInterval(maxWait)
        while true {
            do {
                try Task.checkCancellation()
            } catch {
                throw DiarizationError.cancelled
            }
            let poll = try await pollJob(cfg, jobID: submit.job_id)
            switch poll.status {
            case .completed:
                guard let r = poll.result else { throw DiarizationError.invalidResponse }
                return r
            case .failed:
                throw DiarizationError.service(code: poll.error?.code ?? "diarization_failed",
                                               message: poll.error?.message ?? "说话人识别失败")
            case .queued, .processing:
                if Date() >= deadline { throw DiarizationError.timedOut }
                do {
                    try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
                } catch {
                    throw DiarizationError.cancelled
                }
            }
        }
    }

    private static func submitJob(_ cfg: DiarizationEndpointConfig,
                                  audioData: Data,
                                  audioFileName: String,
                                  segments: [SegmentTimeRange],
                                  numSpeakers: Int?) async throws -> DiarizationSubmitResponse {
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: cfg.submitURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        APIAuth.authorize(&request, override: SharedDefaults.shared.apiAuthToken)

        var body = Data()
        // file part
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(audioFileName)\"\r\n")
        body.append("Content-Type: \(mimeType(forFileName: audioFileName))\r\n\r\n")
        body.append(audioData)
        body.append("\r\n")
        // segments part (JSON array string), only when non-empty
        if !segments.isEmpty {
            let encoder = JSONEncoder()
            if let segData = try? encoder.encode(segments),
               let segString = String(data: segData, encoding: .utf8) {
                body.append("--\(boundary)\r\n")
                body.append("Content-Disposition: form-data; name=\"segments\"\r\n\r\n")
                body.append(segString)
                body.append("\r\n")
            }
        }
        // num_speakers part (only when a positive hint is provided)
        if let n = numSpeakers, n > 0 {
            body.append("--\(boundary)\r\n")
            body.append("Content-Disposition: form-data; name=\"num_speakers\"\r\n\r\n")
            body.append("\(n)\r\n")
        }
        body.append("--\(boundary)--\r\n")
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DiarizationError.networkError(error)
        }
        guard let http = response as? HTTPURLResponse else { throw DiarizationError.invalidResponse }

        // 202 / 200 → success body {job_id,status}
        if http.statusCode == 200 || http.statusCode == 202 {
            guard let submit = try? JSONDecoder().decode(DiarizationSubmitResponse.self, from: data) else {
                throw DiarizationError.invalidResponse
            }
            return submit
        }
        // Non-2xx: try to decode {"error":{code,message}}
        if let env = try? JSONDecoder().decode(DiarizationErrorEnvelope.self, from: data), let e = env.error {
            throw DiarizationError.service(code: e.code, message: e.message)
        }
        throw DiarizationError.httpError(statusCode: http.statusCode)
    }

    private static func pollJob(_ cfg: DiarizationEndpointConfig, jobID: String) async throws -> DiarizationPollResponse {
        var request = URLRequest(url: cfg.pollURL(jobID: jobID))
        request.httpMethod = "GET"
        APIAuth.authorize(&request, override: SharedDefaults.shared.apiAuthToken)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DiarizationError.networkError(error)
        }
        guard let http = response as? HTTPURLResponse else { throw DiarizationError.invalidResponse }

        // 404 → terminal failure (job expired / lost).
        if http.statusCode == 404 {
            if let env = try? JSONDecoder().decode(DiarizationErrorEnvelope.self, from: data), let e = env.error {
                throw DiarizationError.service(code: e.code, message: e.message)
            }
            throw DiarizationError.service(code: "job_not_found", message: "识别会话已失效，请重试")
        }
        guard http.statusCode == 200 else {
            throw DiarizationError.httpError(statusCode: http.statusCode)
        }
        guard let poll = try? JSONDecoder().decode(DiarizationPollResponse.self, from: data) else {
            throw DiarizationError.invalidResponse
        }
        return poll
    }

    // MARK: - Health

    static func checkHealth() async throws -> DiarizationHealth {
        let cfg = try validatedConfig()
        var request = URLRequest(url: cfg.healthURL)
        request.httpMethod = "GET"
        APIAuth.authorize(&request, override: SharedDefaults.shared.apiAuthToken)
        request.timeoutInterval = 5

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DiarizationError.networkError(error)
        }
        guard let http = response as? HTTPURLResponse else { throw DiarizationError.invalidResponse }
        guard http.statusCode == 200 else { throw DiarizationError.httpError(statusCode: http.statusCode) }
        guard let health = try? JSONDecoder().decode(DiarizationHealth.self, from: data) else {
            throw DiarizationError.invalidResponse
        }
        return health
    }

    // MARK: - Pure merge (non-destructive; never touches text/times)

    struct MergeOutput: Equatable {
        let segments: [TranscriptSegment]
        let speakerNames: [String: String]?
    }

    /// Stamp `.speaker` onto matching segments BY INDEX (not array offset). `"unknown"`/empty → nil.
    /// Default-labels only speaker ids that don't already have a user name; existing names are
    /// preserved (re-diarize never clobbers user renames). Never touches text/start/end/id/index.
    static func merge(segmentSpeakers: [SegmentSpeaker], into meeting: Meeting) -> MergeOutput {
        // index → speaker id (last write wins on duplicate index)
        let byIndex = Dictionary(segmentSpeakers.map { ($0.index, $0.speaker) },
                                 uniquingKeysWith: { _, last in last })

        var newSegments = meeting.segments
        for i in newSegments.indices {
            if let spk = byIndex[newSegments[i].index] {
                let trimmed = spk.trimmingCharacters(in: .whitespacesAndNewlines)
                newSegments[i].speaker = (trimmed == "unknown" || trimmed.isEmpty) ? nil : trimmed
            }
            // segments with no entry keep their existing speaker value (idempotent re-merge)
        }

        // Default-label newly-appearing speaker ids, by appearance order, preserving existing names.
        var names = meeting.speakerNames ?? [:]
        var seen = Set<String>()
        var ordered: [String] = []
        for seg in newSegments.sorted(by: { $0.index < $1.index }) {
            if let s = seg.speaker, !seen.contains(s) { seen.insert(s); ordered.append(s) }
        }
        for (n, id) in ordered.enumerated() where names[id] == nil {
            names[id] = defaultSpeakerName(forOrder: n)
        }
        return MergeOutput(segments: newSegments, speakerNames: names.isEmpty ? nil : names)
    }

    /// Default display name based on appearance order (1-based for humans), independent of id digits.
    static func defaultSpeakerName(forOrder n: Int) -> String { "说话人 \(n + 1)" }
}

// MARK: - Endpoint source (Settings summary)

enum DiarizationEndpointSource {
    case `default`
    case custom

    var summary: String {
        switch self {
        case .default: return "默认地址"
        case .custom:  return "自定义"
        }
    }
}

// MARK: - Multipart body helper

private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) { append(data) }
    }
}
