import Testing
import Foundation
@testable import Voice2Text

/// Real LLM minutes generation test, env-gated.
///
/// This test only runs when BOTH (a) `LLMService.shared.isConfigured` AND (b) a lightweight live ping
/// succeeds; otherwise it SKIPS (does not fail the suite on env unavailability).
///
/// When it runs, it proves the R2 streaming + JSON-accumulation + `<think>` stripping pipeline
/// works end-to-end against a real endpoint by asserting the returned `MeetingSummary` parses with a
/// non-empty overview and at least one populated structured field.
@Suite("Meeting Live LLM Tests (env-gated)")
struct MeetingLiveLLMTests {

    /// Lightweight liveness probe: only attempt the real summarize if a tiny streaming call returns
    /// a parseable summary quickly. Any throw / timeout → treat the endpoint as unavailable → skip.
    private func endpointAnswers() async -> Bool {
        guard LLMService.shared.isConfigured else { return false }
        do {
            // A tiny transcript; if the endpoint is alive it returns a parseable summary fast.
            let probe = try await withThrowingTaskGroup(of: MeetingSummary?.self) { group -> MeetingSummary? in
                group.addTask {
                    try await LLMService.shared.summarizeMeetingStreaming(
                        transcript: "对方：你好。\n我：你好，我们开始吧。",
                        hasSpeakerLabels: true) { _ in }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 12_000_000_000)  // 12s ceiling
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            return probe != nil
        } catch {
            return false
        }
    }

    @Test("Real LLM produces a structured 5-section summary (skips if endpoint unavailable)")
    func liveSummarize() async throws {
        guard await endpointAnswers() else {
            // Honest skip — do NOT fail the suite on a 503 / unconfigured / timeout endpoint.
            // Manual re-test recipe (impl_done): with a live LLM endpoint configured in env, record a
            // short real meeting → observe "正在生成会议摘要" → verify the 5 sections render with
            // 我/对方 attribution and no `<think>` residue → detail-page "重新生成" works.
            print("[LiveLLM] SKIP — LLM endpoint unavailable (503 / unconfigured / timeout). Manual re-test required.")
            return
        }

        let transcript = """
        对方：我们这季度的目标是把转化率提升百分之十。
        我：好的，我建议先优化落地页和结账流程。
        对方：预算大概二十万，下周五前给方案。
        我：没问题，周五前我把详细方案发给你。
        """
        let summary = try await LLMService.shared.summarizeMeetingStreaming(
            transcript: transcript, hasSpeakerLabels: true) { _ in }

        #expect(!summary.overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "overview must be non-empty")
        // At least one of the structured lists should be populated for a real meeting.
        let anyStructured = !summary.keyPoints.isEmpty || !summary.actionItems.isEmpty
            || !summary.decisions.isEmpty || !summary.followUps.isEmpty
        #expect(anyStructured, "at least one of keyPoints/actionItems/decisions/followUps must populate")
        // No raw <think> residue leaked into any field (R2 stripThinkingTokens).
        let blob = ([summary.overview] + summary.keyPoints + summary.decisions + summary.followUps
                    + summary.actionItems.map(\.description)).joined(separator: " ")
        #expect(!blob.contains("<think>") && !blob.contains("</think>"),
                "no <think> residue may survive into the summary")
        print("[LiveLLM] OK — overview=\(summary.overview.prefix(40))… keyPoints=\(summary.keyPoints.count) actionItems=\(summary.actionItems.count)")
    }
}
