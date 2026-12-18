import CryptoKit
import Foundation

protocol ThoughtDiarySemanticProvider {
    var providerName: String { get }
    var providerVersion: String { get }
    var supportsSynchronousHotPath: Bool { get }

    func embed(_ request: ThoughtDiarySemanticEmbeddingRequest) throws -> ThoughtDiarySemanticEmbeddingResponse
    func rerank(_ request: ThoughtDiarySemanticRerankRequest) throws -> ThoughtDiarySemanticRerankResponse
}

struct ThoughtDiaryLocalRuleBasedSemanticProvider: ThoughtDiarySemanticProvider {
    let providerName = "local-rule-based"
    let providerVersion = "1"
    let supportsSynchronousHotPath = true

    func embed(_ request: ThoughtDiarySemanticEmbeddingRequest) throws -> ThoughtDiarySemanticEmbeddingResponse {
        let items = request.items.map { item in
            ThoughtDiarySemanticEmbeddingItem(
                stableKey: item.stableKey,
                vector: deterministicVector(for: item.textFingerprint),
                dimension: 8,
                fingerprint: item.textFingerprint,
                cached: false
            )
        }
        return ThoughtDiarySemanticEmbeddingResponse(
            schemaVersion: request.schemaVersion,
            requestID: request.requestID,
            provider: providerName,
            model: "hash-v1",
            items: items
        )
    }

    func rerank(_ request: ThoughtDiarySemanticRerankRequest) throws -> ThoughtDiarySemanticRerankResponse {
        let ranked = request.candidates
            .map { candidate in
                let score = score(for: candidate, query: request.query)
                return ThoughtDiarySemanticRankedCandidate(
                    stableKey: candidate.stableKey,
                    rank: 0,
                    score: score,
                    reasons: reasons(for: candidate, query: request.query, score: score)
                )
            }
            .sorted { lhs, rhs in
                if lhs.score == rhs.score {
                    return lhs.stableKey < rhs.stableKey
                }
                return lhs.score > rhs.score
            }
            .enumerated()
            .map { index, candidate in
                ThoughtDiarySemanticRankedCandidate(
                    stableKey: candidate.stableKey,
                    rank: index + 1,
                    score: candidate.score,
                    reasons: candidate.reasons
                )
            }

        return ThoughtDiarySemanticRerankResponse(
            schemaVersion: request.schemaVersion,
            requestID: request.requestID,
            provider: providerName,
            model: "local-rerank-v1",
            rankedCandidates: Array(ranked.prefix(max(1, request.topK)))
        )
    }

    private func deterministicVector(for fingerprint: String) -> [Double] {
        let digest = SHA256.hash(data: Data(fingerprint.utf8))
        let bytes = Array(digest)
        return stride(from: 0, to: 16, by: 2).map { index in
            let value = Double(Int(bytes[index]) << 8 | Int(bytes[index + 1]))
            return value / 65535.0
        }
    }

    private func score(for candidate: ThoughtDiarySemanticCandidate, query: String) -> Double {
        let normalizedQuery = normalize(query)
        let normalizedText = normalize(candidate.text)
        let overlap = Set(normalizedQuery).intersection(Set(normalizedText)).count
        let metadataBoost = candidate.metadata.values
            .map(normalize)
            .filter { normalizedQuery.contains($0) || $0.contains(normalizedQuery) }
            .count
        return (candidate.scoreHint ?? 0) + Double(overlap) * 0.15 + Double(metadataBoost) * 0.25
    }

    private func reasons(for candidate: ThoughtDiarySemanticCandidate, query: String, score: Double) -> [String] {
        var reasons: [String] = []
        if let scoreHint = candidate.scoreHint, scoreHint > 0 {
            reasons.append("score-hint")
        }
        let normalizedQuery = normalize(query)
        if normalize(candidate.text).contains(normalizedQuery) {
            reasons.append("text-overlap")
        }
        if candidate.metadata.values.map(normalize).contains(where: { $0.contains(normalizedQuery) }) {
            reasons.append("metadata-overlap")
        }
        if reasons.isEmpty, score > 0 {
            reasons.append("local-similarity")
        }
        return reasons
    }

    private func normalize(_ value: String) -> String {
        value
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
    }
}

struct ThoughtDiaryFallbackSemanticProvider: ThoughtDiarySemanticProvider {
    let primary: ThoughtDiarySemanticProvider?
    let fallback: ThoughtDiarySemanticProvider

    init(
        primary: ThoughtDiarySemanticProvider? = nil,
        fallback: ThoughtDiarySemanticProvider = ThoughtDiaryLocalRuleBasedSemanticProvider()
    ) {
        self.primary = primary
        self.fallback = fallback
    }

    var providerName: String {
        primary?.providerName ?? fallback.providerName
    }

    var providerVersion: String {
        primary?.providerVersion ?? fallback.providerVersion
    }

    var supportsSynchronousHotPath: Bool {
        // The fallback provider itself is always synchronous-safe because
        // it can immediately run local deterministic logic.
        true
    }

    func embed(_ request: ThoughtDiarySemanticEmbeddingRequest) throws -> ThoughtDiarySemanticEmbeddingResponse {
        do {
            if let primary, primary.supportsSynchronousHotPath {
                return try primary.embed(request)
            }
        } catch {
            return try fallback.embed(request)
        }
        return try fallback.embed(request)
    }

    func rerank(_ request: ThoughtDiarySemanticRerankRequest) throws -> ThoughtDiarySemanticRerankResponse {
        do {
            if let primary, primary.supportsSynchronousHotPath {
                return try primary.rerank(request)
            }
        } catch {
            return try fallback.rerank(request)
        }
        return try fallback.rerank(request)
    }
}
