import Foundation

/// Conservative ASR endpoint failover. When the primary local ASR endpoint keeps failing with
/// recoverable errors (network / 5xx), temporarily route transcription to a configured fallback
/// endpoint, and silently fail back to local once a health probe confirms it has recovered.
///
/// Design constraints (see round-4/design_tech.md §T3):
/// - Decision is a PURE function (`decideFailover`) — the coordinator only performs the switch.
/// - Permanent errors (4xx auth/format) do NOT trigger failover — switching endpoints can't fix them.
/// - Fail-back has exactly ONE gate: the local probe is healthy. Never blindly switch back.
/// - The pre-failover endpoint is held in an in-memory `savedPrimaryURLString`, fully isolated from
///   `LocalASRServiceManager`'s persistent `localASR_previousBaseURL` sentinel, so failover (a
///   transient, in-session, auto-reversing state) never pollutes the user's manual switch history.

/// The decision a failover evaluation reaches. Pure / unit-testable.
enum FailoverDecision: Equatable {
    case stay
    case failoverToFallback   // primary → public fallback
    case failBackToPrimary    // fallback → primary (only when probe healthy)
}

/// Inputs to the failover decision. All values are read on the main thread before the call.
struct FailoverInputs: Equatable {
    let onFallback: Bool            // currently routed to the public fallback?
    let consecutiveFailures: Int    // consecutive recoverable failures (any success resets to 0)
    let lastErrorRetryable: Bool    // was the most recent failure recoverable? (4xx → false → don't switch)
    let primaryProbeHealthy: Bool?  // periodic local-probe result (nil = not probed this tick)
}

enum ASRFailover {
    static let fallbackDefaultsKey = "asrFallbackBaseURL"

    /// Default placeholder fallback ASR endpoint. Override via `UserDefaults` key `asrFallbackBaseURL`
    /// or environment variable `ASR_FALLBACK_URL` when using a remote backup server.
    static let publicFallbackBaseURL = URL(string: "https://asr.example.com")!

    static func resolvedFallbackBaseURL(from defaults: UserDefaults = .standard) -> URL {
        if let raw = defaults.string(forKey: fallbackDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw) {
            return url
        }
        if let env = ProcessInfo.processInfo.environment["ASR_FALLBACK_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty,
           let url = URL(string: env) {
            return url
        }
        return publicFallbackBaseURL
    }

    /// Pure decision (unit-tested). Conservative on the way out, strict on the way back.
    static func decideFailover(_ i: FailoverInputs, failoverThreshold: Int) -> FailoverDecision {
        if i.onFallback {
            // Fail-back ONLY when the local probe confirms health.
            return (i.primaryProbeHealthy == true) ? .failBackToPrimary : .stay
        }
        // On primary: only consecutive RECOVERABLE failures at/above threshold switch us out.
        guard i.lastErrorRetryable, i.consecutiveFailures >= failoverThreshold else { return .stay }
        return .failoverToFallback
    }
}

/// Owns the temporary endpoint swap. Reuses the existing `UserDefaults asrBaseURL` so the rest of the
/// app (and `ASRService.validatedConfig`) picks up the new endpoint with zero extra plumbing.
@MainActor
final class EndpointFailoverCoordinator {
    private(set) var onFallback = false
    /// The endpoint string in effect just before failover (typically the local `:19527`). In-memory
    /// only — deliberately NOT written to `localASR_previousBaseURL`.
    private var savedPrimaryURLString: String?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Switch transcription to the configured fallback, remembering the current primary in memory.
    func failoverToFallback() {
        guard !onFallback else { return }
        savedPrimaryURLString = defaults.string(forKey: ASRService.defaultsKey)
        defaults.set(ASRFailover.resolvedFallbackBaseURL(from: defaults).absoluteString, forKey: ASRService.defaultsKey)
        onFallback = true
    }

    /// Restore the pre-failover primary (nil → remove the override → fall back to local default).
    func failBackToPrimary() {
        guard onFallback else { return }
        if let saved = savedPrimaryURLString {
            defaults.set(saved, forKey: ASRService.defaultsKey)
        } else {
            defaults.removeObject(forKey: ASRService.defaultsKey)
        }
        savedPrimaryURLString = nil
        onFallback = false
    }

    /// Hard reset (session teardown): drop the fallback state WITHOUT touching UserDefaults if we're
    /// not currently on the fallback. If we ARE on the fallback, restore the primary first.
    func reset() {
        if onFallback {
            failBackToPrimary()
        }
        savedPrimaryURLString = nil
        onFallback = false
    }
}
