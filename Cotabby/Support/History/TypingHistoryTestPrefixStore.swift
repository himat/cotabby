import Foundation

/// File overview:
/// Persists the user's saved "Test My Writing" prefixes in `UserDefaults`.
///
/// Why a dedicated small store under `Support/History/`:
/// Saved test prefixes belong to the typing-history inspection workflow rather than the global
/// autocomplete settings snapshot (`SuggestionSettingsSnapshot`). Keeping them here lets Settings
/// and `TypingHistoryComparisonRunner` persist exact user-authored test prefixes — including
/// trailing spaces, which change word-boundary vs partial-word lookup — without coupling them to
/// `SuggestionSettingsStore` migrations or Reset All Settings.
nonisolated struct TypingHistoryTestPrefixStore {
    static let defaultsKey = "cotabbyTypingHistoryTestPrefixes"
    static let maximumSavedPrefixes = 50
    static let maximumPrefixCharacters = 500

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func load() -> [String] {
        let raw = userDefaults.stringArray(forKey: Self.defaultsKey) ?? []
        return Self.sanitized(raw)
    }

    func save(_ prefixes: [String]) {
        let clean = Self.sanitized(prefixes)
        if clean.isEmpty {
            userDefaults.removeObject(forKey: Self.defaultsKey)
        } else {
            userDefaults.set(clean, forKey: Self.defaultsKey)
        }
    }

    /// True when `prefix` contains at least one non-whitespace character.
    static func isValidPrefix(_ prefix: String) -> Bool {
        !prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Bounds character length while preserving exact leading and trailing whitespace.
    static func normalized(_ prefix: String) -> String? {
        guard isValidPrefix(prefix) else { return nil }
        guard prefix.count > maximumPrefixCharacters else { return prefix }
        return String(prefix.prefix(maximumPrefixCharacters))
    }

    /// Drops blank entries, removes exact duplicates while preserving first-seen order and exact
    /// trailing spaces, and enforces `maximumSavedPrefixes`.
    static func sanitized(_ prefixes: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in prefixes {
            guard result.count < maximumSavedPrefixes else { break }
            guard let normalized = normalized(raw) else { continue }
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    /// Appends `prefix` if valid and not already present (exact match, preserving trailing spaces).
    static func adding(_ prefix: String, to prefixes: [String]) -> [String] {
        let clean = sanitized(prefixes)
        guard clean.count < maximumSavedPrefixes,
              let normalized = normalized(prefix),
              !clean.contains(normalized)
        else {
            return clean
        }
        return clean + [normalized]
    }

    /// Removes any exact match for `prefix` while preserving the order of remaining prefixes.
    static func removing(_ prefix: String, from prefixes: [String]) -> [String] {
        sanitized(prefixes).filter { $0 != prefix }
    }
}
