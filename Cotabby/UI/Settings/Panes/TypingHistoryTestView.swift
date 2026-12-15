import Foundation
import SwiftUI

/// File overview:
/// The "Test My Writing" disclosure inside Settings > Context > Typing History.
///
/// Presentation only: delegates persistence and sequential local-engine comparison execution to
/// `TypingHistoryComparisonRunner`, and reads stored counts and preferences from
/// `TypingHistoryStore`. Uses an ordinary SwiftUI `TextField` (intentionally NOT
/// `ContextLivePreviewField` and NOT AX-whitelisted) so typing prefixes here never triggers live
/// Accessibility capture, overlay rendering, metrics recording, or typing-history recording.
struct TypingHistoryTestView: View {
    @ObservedObject var store: TypingHistoryStore
    @ObservedObject var suggestionSettings: SuggestionSettingsModel
    @ObservedObject var runner: TypingHistoryComparisonRunner

    @Environment(\.settingsHighlightedItem) private var highlightedItem
    @State private var isExpanded = false
    @State private var adHocPrefix = ""

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                statusHeader
                if let callout = statusCallout {
                    SettingsCalloutView(callout: callout)
                }
                adHocSection
                Divider()
                savedPrefixesSection
            }
            .padding(.top, 8)
        } label: {
            SettingsRowLabel(
                title: "Test My Writing",
                description: "Compare completions with and without your typing history on custom prefixes.",
                systemImage: "text.magnifyingglass"
            )
        }
        .settingsItem(.testMyWriting)
        .onAppear {
            if highlightedItem == .testMyWriting {
                isExpanded = true
            }
        }
        .onChange(of: highlightedItem) { _, item in
            if item == .testMyWriting {
                isExpanded = true
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                runner.cancel()
            }
        }
        .onDisappear {
            runner.cancel()
        }
    }

    // MARK: - Status header & callouts

    private var statusHeader: some View {
        HStack(spacing: 8) {
            statusPill(entryStatusLabel, isActive: store.status == .ready && store.recordCount > 0)
            statusPill(
                store.preferences.isRecording ? "Recording: On" : "Recording: Off",
                isActive: store.preferences.isRecording
            )
            statusPill(
                store.preferences.isUsingHistory ? "Use History: On" : "Use History: Off",
                isActive: store.preferences.isUsingHistory
            )
            statusPill(
                suggestionSettings.selectedEngine.displayLabel,
                isActive: suggestionSettings.selectedEngine != .openAICompatible
            )
            if store.status == .ready, !store.isIndexReady {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Indexing…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var entryStatusLabel: String {
        switch store.status {
        case .loading:
            return "Opening history…"
        case .unavailable:
            return "History unavailable"
        case .ready:
            return store.recordCount == 1 ? "1 entry" : "\(store.recordCount) entries"
        }
    }

    private func statusPill(_ title: String, isActive: Bool) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.14) : Color(nsColor: .quaternaryLabelColor).opacity(0.25))
            )
    }

    private var statusCallout: SettingsPaneCallout? {
        if suggestionSettings.selectedEngine == .openAICompatible {
            return SettingsPaneCallout(
                tone: .warning,
                message: "Typing history only runs on local engines (Apple Intelligence or Open Source). "
                    + "Switch away from Local Endpoint in Engine & Model to compare completions."
            )
        }
        if case .unavailable(let message) = store.status {
            return SettingsPaneCallout(tone: .warning, message: message)
        }
        if store.status == .ready, store.recordCount == 0 {
            let message = store.preferences.isRecording
                ? "No typing history stored yet. Keep typing in other apps or import a Cotypist export, "
                    + "then test prefixes here."
                : "No typing history stored yet and recording is off. Turn on Record What I Type or "
                    + "import a Cotypist export to verify how Cotabby learns your writing."
            return SettingsPaneCallout(tone: .info, message: message)
        }
        if !store.preferences.isRecording {
            return SettingsPaneCallout(
                tone: .info,
                message: "Recording is off. You can still test existing history here, "
                    + "but new typing will not be recorded until you turn Record What I Type on."
            )
        }
        if !store.preferences.isUsingHistory {
            return SettingsPaneCallout(
                tone: .info,
                message: "Use My Typing History is currently off for live suggestions. Comparisons below "
                    + "preview what your stored history would contribute when enabled."
            )
        }
        return nil
    }

    // MARK: - Ad-hoc prefix test

    private var canRunComparisons: Bool {
        suggestionSettings.selectedEngine != .openAICompatible && store.status == .ready
    }

    private var canCompareAdHoc: Bool {
        canRunComparisons
            && !runner.isRunning
            && TypingHistoryTestPrefixStore.isValidPrefix(adHocPrefix)
    }

    private var canSaveAdHocPrefix: Bool {
        guard let normalized = TypingHistoryTestPrefixStore.normalized(adHocPrefix) else {
            return false
        }
        return !runner.savedPrefixes.contains(normalized)
            && runner.savedPrefixes.count < TypingHistoryTestPrefixStore.maximumSavedPrefixes
    }

    private var isRunningAdHoc: Bool {
        if case .adHoc = runner.activeRun {
            return true
        }
        return false
    }

    private var adHocSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Try a prefix")
                .font(.subheadline.weight(.medium))

            HStack(spacing: 8) {
                TextField("Type a prefix (e.g. \"Best regards, \")", text: $adHocPrefix)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if canCompareAdHoc {
                            runner.compareAdHoc(prefix: adHocPrefix)
                        }
                    }
                    .onChange(of: adHocPrefix) { _, _ in
                        runner.handleAdHocPrefixEdited()
                    }

                if isRunningAdHoc {
                    ProgressView()
                        .controlSize(.small)
                    Button("Stop") { runner.cancel() }
                } else {
                    Button("Compare") { runner.compareAdHoc(prefix: adHocPrefix) }
                        .disabled(!canCompareAdHoc)
                }

                Button("Save Prefix") { runner.addSavedPrefix(adHocPrefix) }
                    .disabled(!canSaveAdHocPrefix)
            }

            if adHocPrefix.hasSuffix(" ") {
                Text("Trailing space preserved — tests word-boundary continuation.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let result = runner.adHocResult {
                TypingHistoryComparisonCardView(result: result)
            }
        }
    }

    // MARK: - Saved prefixes

    private var savedPrefixesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(runner.savedPrefixes.isEmpty ? "Saved Prefixes" : "Saved Prefixes (\(runner.savedPrefixes.count))")
                    .font(.subheadline.weight(.medium))

                Spacer(minLength: 0)

                if let activeRun = runner.activeRun, case .allSaved(_, let completed, let total) = activeRun {
                    ProgressView()
                        .controlSize(.small)
                    Text("Comparing \(min(completed + 1, total)) of \(total)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button("Stop") { runner.cancel() }
                } else {
                    Button("Run All") { runner.runAllSavedPrefixes() }
                        .disabled(runner.savedPrefixes.isEmpty || !canRunComparisons || runner.isRunning)
                }
            }

            if runner.savedPrefixes.isEmpty {
                Text("Save prefixes you care about to compare them together after typing or importing history.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(runner.savedPrefixes, id: \.self) { prefix in
                        savedPrefixRow(prefix)
                    }
                }
            }
        }
    }

    private func savedPrefixRow(_ prefix: String) -> some View {
        let isRunningThisPrefix = runner.activeRun?.currentPrefix == prefix
            && !isRunningAdHoc
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 4) {
                    Text(prefix)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(2)
                        .truncationMode(.head)
                    if prefix.hasSuffix(" ") {
                        Text("␣")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .help("Ends with a trailing space")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isRunningThisPrefix {
                    ProgressView()
                        .controlSize(.small)
                    Button("Stop") { runner.cancel() }
                        .controlSize(.small)
                } else {
                    Button("Compare") { runner.compareSavedPrefix(prefix) }
                        .controlSize(.small)
                        .disabled(!canRunComparisons || runner.isRunning)
                }

                Button {
                    runner.removeSavedPrefix(prefix)
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Remove saved prefix")
                .accessibilityLabel("Remove saved prefix")
            }

            if let result = runner.resultsByPrefix[prefix] {
                TypingHistoryComparisonCardView(result: result)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }
}

/// Renders one "Without history" vs "With history" comparison card, its compact source badge, and
/// an expandable Evidence disclosure showing phrase-shortcut statistics or retrieved passages.
private struct TypingHistoryComparisonCardView: View {
    let result: TypingHistoryComparisonResult
    @State private var isEvidenceExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sourceBadgeView
                if case .compared(let outcome) = result.status, outcome.usedAppleLanguageFallback {
                    Text("Open Source fallback")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            switch result.status {
            case .endpointUnsupported(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .failed(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            case .compared(let outcome):
                comparisonColumns(outcome)
                if outcome.wereRetrievedExamplesDroppedByBudget {
                    Text("Retrieved examples did not fit the current prompt budget; reused the baseline completion.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if outcome.reusedBaseline {
                    Text("No phrase shortcut matched and no examples were added; reused the baseline completion.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            DisclosureGroup("Evidence", isExpanded: $isEvidenceExpanded) {
                evidenceContent
                    .padding(.top, 6)
            }
            .font(.caption)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    private var sourceBadgeView: some View {
        let badge = result.sourceBadge
        let tint: Color = switch badge {
        case .phraseShortcut:
            .green
        case .modelWithExamples:
            .accentColor
        case .noHistoryMatched:
            .secondary
        case .endpointUnsupported:
            .orange
        case .failed:
            .red
        }
        return Text(badge.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.14))
            )
    }

    private func comparisonColumns(_ outcome: TypingHistoryComparisonOutcome) -> some View {
        let didChange = outcome.withHistoryText != outcome.withoutHistoryText
        return HStack(alignment: .top, spacing: 10) {
            completionBox(
                title: "Without history",
                completion: outcome.withoutHistoryText,
                suppressionReason: outcome.withoutHistorySuppressionReason,
                highlighted: false
            )
            completionBox(
                title: "With history",
                completion: outcome.withHistoryText,
                suppressionReason: outcome.withHistorySuppressionReason,
                highlighted: didChange
            )
        }
    }

    private func completionBox(
        title: String,
        completion: String,
        suppressionReason: String?,
        highlighted: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if completion.isEmpty {
                Text(suppressionReason.map { "No suggestion (\($0))" } ?? "No suggestion")
                    .font(.callout)
                    .italic()
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                (Text(result.prefix).foregroundStyle(.secondary)
                    + Text(completion).fontWeight(.medium).foregroundStyle(.primary))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    highlighted ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor).opacity(0.6),
                    lineWidth: 1
                )
        )
    }

    private var evidenceContent: some View {
        let inspection = result.inspection
        return VStack(alignment: .leading, spacing: 8) {
            if !inspection.isIndexReady {
                Text("Typing-history index was still building when this comparison ran.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Phrase match details
            VStack(alignment: .leading, spacing: 4) {
                Text("Phrase shortcut")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if let phrase = inspection.phraseMatch {
                    let sharePercent = Int((phrase.steps.first?.share ?? 0) * 100)
                    Text(
                        "Leading match: \(phrase.leadingMatchCount)/\(phrase.leadingEligibleTotal) "
                            + "(\(sharePercent)%) via \(phrase.leadingLookupKind.displayLabel)"
                    )
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

                    if !inspection.isPhraseSafeToInsert {
                        Text("Refused by insertion safety gate — fell through to the model.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(phrase.steps.enumerated()), id: \.offset) { _, step in
                            let tokenLabel = step.token == "\n" ? "↵" : step.token
                            Text("• \"\(tokenLabel)\" — \(step.matchCount)/\(step.eligibleTotal) (\(step.lookupKind.displayLabel))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("No confident phrase shortcut matched this prefix.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Retrieved examples
            VStack(alignment: .leading, spacing: 4) {
                Text("Retrieved examples")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if !inspection.retrievedExamples.isEmpty {
                    if case .compared(let outcome) = result.status, inspection.safePhraseMatch == nil {
                        Text(
                            "\(inspection.retrievedExamples.count) retrieved, "
                                + "\(outcome.retainedExampleCount) kept in prompt."
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    ForEach(Array(inspection.retrievedExamples.enumerated()), id: \.offset) { index, example in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Example \(index + 1) · Score \(String(format: "%.1f", example.score))")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Text("“\(example.passage)”")
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.45))
                        )
                    }
                } else if let hint = inspection.exampleInspection.shortPrefixHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No past writing passages met the similarity threshold.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
