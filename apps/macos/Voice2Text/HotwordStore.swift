import Foundation

/// Local hotword library for Qwen3-ASR proper-noun biasing (macOS).
/// Plain text, newline / comma / Chinese-comma / semicolon separated. Injected as
/// the ASR `context` (system_prompt) on every transcription call.
///
/// Additive: when disabled or empty after flattening, callers receive `nil` and the
/// request body is byte-for-byte unchanged from before this feature. Mirrors
/// `RefineTemplateConfig`'s static-UserDefaults wrapper pattern — no `@Observable`
/// / `@MainActor` instance needed (reads/writes are stateless `UserDefaults` ops;
/// `UserDefaults.standard` is itself thread-safe; writes happen on the menu/editor
/// main-thread callbacks; reads return a value-type `String` snapshot).
enum HotwordStore {
    static let rawTextKey = "hotwordRawText"
    static let enabledKey = "hotwordEnabled"
    static let seededKey  = "hotwordSeeded"   // sentinel: distinguishes "never seeded" from "user cleared"
    static let maxLength  = 8_192             // generous; editor shows char count

    // MARK: Lifecycle

    /// Call once on app launch (AppDelegate). First-ever launch seeds the default
    /// list; thereafter never overwrites (respects user edits / clears). The
    /// `hotwordSeeded` sentinel is the correctness lynchpin: a user who deliberately
    /// clears the library has `seeded == true` set by `saveRawText("")`, so we never
    /// re-flood the seed over their choice.
    static func seedIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: seededKey) else { return }
        // Only seed rawText if the user has not already set anything (defensive).
        if defaults.string(forKey: rawTextKey) == nil {
            defaults.set(HotwordSeed.defaultText, forKey: rawTextKey)
        }
        // Default enabled = true on first seed (object check so a later toggle persists).
        if defaults.object(forKey: enabledKey) == nil {
            defaults.set(true, forKey: enabledKey)
        }
        defaults.set(true, forKey: seededKey)
    }

    // MARK: Accessors

    /// Total enable switch. Defaults to `true` when never set (matches seed default).
    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else { return true }
        return defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: enabledKey)
    }

    /// Current raw editable text (what the editor shows). nil-safe → "".
    static func rawText(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: rawTextKey) ?? ""
    }

    static func saveRawText(_ text: String, defaults: UserDefaults = .standard) {
        let clipped = String(text.prefix(maxLength))
        defaults.set(clipped, forKey: rawTextKey)
        // Saving (even empty) marks seeded so we never re-seed over a user's choice.
        defaults.set(true, forKey: seededKey)
    }

    static func resetToSeed(defaults: UserDefaults = .standard) {
        defaults.set(HotwordSeed.defaultText, forKey: rawTextKey)
        defaults.set(true, forKey: seededKey)
    }

    // MARK: Injection

    /// The string actually sent to ASR as `context`. Returns `nil` when disabled or
    /// empty after flattening → caller omits the multipart parts entirely (byte-for-byte
    /// fallback to the no-hotword path).
    static func injectionContext(defaults: UserDefaults = .standard) -> String? {
        guard isEnabled(defaults: defaults) else { return nil }
        let flat = Self.flatten(rawText(defaults: defaults))
        return flat.isEmpty ? nil : flat
    }

    // MARK: Flatten (pure — unit-testable)

    /// Split on newline / comma / Chinese comma / Chinese enumeration comma / semicolon,
    /// trim, drop empties, stable-dedup (case-insensitive for ASCII, exact for CJK),
    /// join with newline. NO weights, NO command sentences — entries only.
    ///
    /// Separators deliberately EXCLUDE the space so multi-word proper nouns
    /// (`Claude Code`, `Model Context Protocol`, `混合 logit`) survive as single entries.
    static func flatten(_ raw: String) -> String {
        let separators = CharacterSet(charactersIn: "\n\r,，、；;")
        let parts = raw.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var out: [String] = []
        for p in parts {
            let key = p.lowercased()
            if seen.insert(key).inserted { out.append(p) }
        }
        return out.joined(separator: "\n")
    }
}
