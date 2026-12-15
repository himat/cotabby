import Foundation

/// File overview:
/// Immutable value types returned by the read-only typing-history inspection API and the isolated
/// "Test My Writing" comparison runner.
///
/// Why a separate file from `TypingHistoryModels.swift`:
/// `TypingHistoryModels` holds the durable archive records and user preferences persisted on disk.
/// The types here are ephemeral diagnostic projections — phrase-table match evidence, scored
/// retrieved passages, and before/after comparison results — consumed by Settings and unit tests
/// without coupling the live recording/vault schema to UI-facing inspection views.

/// Evidence for one predicted token along a `TypingHistoryPhrasePredictor` continuation chain.
///
/// Each step records only counts that exist in the predictor's live n-gram tables (never invented
/// counts for contexts pruned during index construction).
nonisolated struct TypingHistoryPhraseTokenMatch: Equatable, Sendable {
    /// Which n-gram table and filtering path produced this token.
    nonisolated enum LookupKind: String, Equatable, Sendable {
        /// Exact 3-word context lookup after a word boundary (or a subsequent step in the chain).
        case threeWord
        /// Stricter 2-word backoff lookup after a word boundary when the 3-word context was absent.
        case twoWord
        /// First-step 3-word lookup filtered by an unfinished partial word at the caret.
        case threeWordPartial
        /// First-step 2-word backoff lookup filtered by an unfinished partial word at the caret.
        case twoWordPartial

        var displayLabel: String {
            switch self {
            case .threeWord:
                return "3-word match"
            case .twoWord:
                return "2-word backoff"
            case .threeWordPartial:
                return "3-word partial match"
            case .twoWordPartial:
                return "2-word partial backoff"
            }
        }

        var isPartial: Bool {
            self == .threeWordPartial || self == .twoWordPartial
        }
    }

    /// Display spelling chosen by the predictor (or `"\n"` for a multi-line break token).
    let token: String
    /// How many times this winning token followed the lookup context in typing history.
    let matchCount: Int
    /// Total occurrences across all eligible candidate tokens for the lookup context (and partial
    /// prefix filter, when applicable).
    let eligibleTotal: Int
    /// Whether this token came from the 3-word table, 2-word backoff, and/or partial-word filter.
    let lookupKind: LookupKind

    /// Fraction of eligible occurrences accounted for by the winning token.
    var share: Double {
        guard eligibleTotal > 0 else { return 0 }
        return Double(matchCount) / Double(eligibleTotal)
    }
}

/// Complete read-only result of running `TypingHistoryPhrasePredictor` on a prefix.
nonisolated struct TypingHistoryPhraseMatch: Equatable, Sendable {
    /// The exact continuation string that would be inserted after the prefix.
    let continuation: String
    /// Per-token match evidence in prediction order.
    let steps: [TypingHistoryPhraseTokenMatch]

    /// Winner count of the first predicted token that triggered the phrase shortcut.
    var leadingMatchCount: Int {
        steps.first?.matchCount ?? 0
    }

    /// Eligible total occurrences for the first predicted token.
    var leadingEligibleTotal: Int {
        steps.first?.eligibleTotal ?? 0
    }

    /// Lookup path (3-word vs 2-word vs partial) used for the first predicted token.
    var leadingLookupKind: TypingHistoryPhraseTokenMatch.LookupKind {
        steps.first?.lookupKind ?? .threeWord
    }

    /// Smallest per-token winner count across the returned chain.
    var weakestMatchCount: Int {
        steps.map(\.matchCount).min() ?? 0
    }
}

/// One bounded passage retrieved from `TypingHistoryIndex` along with its boosted IDF score.
///
/// Carries only the bounded excerpt (never the full stored record) so diagnostics and Settings
/// surfaces stay tight and never dump entire historical documents.
nonisolated struct TypingHistoryRetrievedExample: Equatable, Sendable, Identifiable {
    let passage: String
    let score: Double

    var id: String { passage }
}

/// Read-only result of inspecting `TypingHistoryIndex` example retrieval for a prefix.
nonisolated struct TypingHistoryExampleInspection: Equatable, Sendable {
    /// Up to 2 bounded passages that passed the IDF threshold, self-match filter, and deduplication.
    let examples: [TypingHistoryRetrievedExample]
    /// Number of whitespace-separated words in the inspected prefix.
    let prefixWordCount: Int
    /// Minimum word count required before `TypingHistoryQuery.stableText` emits a query block.
    let minimumWordsForRetrieval: Int
    /// True when the prefix has fewer than `minimumWordsForRetrieval` words and no window title,
    /// so example retrieval cannot form a query block yet.
    let isPrefixTooShortForExamples: Bool

    /// User-facing explanation shown in Evidence when the prefix is too short for example retrieval.
    var shortPrefixHint: String? {
        guard isPrefixTooShortForExamples else { return nil }
        return "Example retrieval needs at least \(minimumWordsForRetrieval) words in the prefix "
            + "(currently \(prefixWordCount)); shorter prefixes can still trigger phrase shortcuts."
    }
}

/// Snapshot of what `TypingHistoryStore` knows about a prefix at a point in time, produced without
/// mutating live sticky retrieval caches or recording state.
nonisolated struct TypingHistoryInspection: Equatable, Sendable {
    let prefix: String
    let recordCount: Int
    let isRecordingEnabled: Bool
    let isUsingHistoryEnabled: Bool
    let isIndexReady: Bool
    /// Winning phrase shortcut match, or `nil` when history is not confident enough to shortcut.
    let phraseMatch: TypingHistoryPhraseMatch?
    /// Whether `phraseMatch?.continuation` passes `InsertionSafetyGate.isSafeToInsert`, mirroring
    /// `TypingHistoryPhraseEngine`.
    let isPhraseSafeToInsert: Bool
    /// Bounded passages and short-prefix metadata from `TypingHistoryIndex`.
    let exampleInspection: TypingHistoryExampleInspection

    /// The phrase match only when it is both confident and safe to insert.
    var safePhraseMatch: TypingHistoryPhraseMatch? {
        guard isPhraseSafeToInsert else { return nil }
        return phraseMatch
    }

    /// Convenience accessor for the bounded retrieved passages (0...2).
    var retrievedExamples: [TypingHistoryRetrievedExample] {
        exampleInspection.examples
    }
}

/// Compact badge classifying how the "With history" completion was produced.
nonisolated enum TypingHistoryComparisonSourceBadge: Equatable, Sendable {
    case phraseShortcut
    case modelWithExamples(Int)
    case noHistoryMatched
    case endpointUnsupported
    case failed

    var label: String {
        switch self {
        case .phraseShortcut:
            return "Phrase shortcut"
        case .modelWithExamples(let count):
            return count == 1 ? "Model + 1 example" : "Model + \(count) examples"
        case .noHistoryMatched:
            return "No history matched"
        case .endpointUnsupported:
            return "Local engines only"
        case .failed:
            return "Error"
        }
    }
}

/// Completed side-by-side comparison payload for a single prefix.
nonisolated struct TypingHistoryComparisonOutcome: Equatable, Sendable {
    /// Completion produced by the active local engine with no phrase shortcut and no examples.
    let withoutHistoryText: String
    /// Suppression reason from the baseline run, if the model/normalizer withheld output.
    let withoutHistorySuppressionReason: String?
    /// Completion produced with typing history enabled (phrase shortcut or model + retained examples).
    let withHistoryText: String
    /// Suppression reason from the history-conditioned run, if any.
    let withHistorySuppressionReason: String?
    /// How many retrieved examples survived `BaseCompletionPromptRenderer` / `PromptSectionBudget`
    /// (or the Apple Intelligence prompt) for the "With history" model run. Zero for phrase shortcuts
    /// and reused baselines.
    let retainedExampleCount: Int
    /// True when no phrase matched and zero examples were retained, so the runner reused the
    /// baseline completion instead of running the local model a second time.
    let reusedBaseline: Bool
    /// True when `TypingHistoryIndex` returned examples, but none survived the prompt budget.
    let wereRetrievedExamplesDroppedByBudget: Bool
    /// True when Apple Intelligence fell back to the local Open Source model for this comparison.
    let usedAppleLanguageFallback: Bool
}

/// Full result of comparing one prefix in the "Test My Writing" surface.
nonisolated struct TypingHistoryComparisonResult: Equatable, Sendable {
    nonisolated enum Status: Equatable, Sendable {
        case compared(TypingHistoryComparisonOutcome)
        case endpointUnsupported(String)
        case failed(String)
    }

    let prefix: String
    let engineKind: SuggestionEngineKind
    let inspection: TypingHistoryInspection
    let status: Status

    var sourceBadge: TypingHistoryComparisonSourceBadge {
        switch status {
        case .endpointUnsupported:
            return .endpointUnsupported
        case .failed:
            return .failed
        case .compared(let outcome):
            if inspection.safePhraseMatch != nil {
                return .phraseShortcut
            }
            if outcome.retainedExampleCount > 0 {
                return .modelWithExamples(outcome.retainedExampleCount)
            }
            return .noHistoryMatched
        }
    }
}
