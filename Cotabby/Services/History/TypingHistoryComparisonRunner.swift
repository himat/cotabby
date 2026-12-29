import Combine
import CoreGraphics
import Foundation

/// File overview:
/// Runs isolated side-by-side ("Without history" vs "With history") autocomplete comparisons for
/// Settings > Context > Typing History > Test My Writing.
///
/// Ownership and isolation:
/// Built once by `CotabbyAppEnvironment` and injected into Settings (`SettingsCoordinator` ->
/// `SettingsContainerView` -> `ContextPaneView` -> `TypingHistorySectionView` ->
/// `TypingHistoryTestView`). It intentionally bypasses `SuggestionCoordinator`,
/// `SuggestionEngineRouter`, `FocusTrackingModel`, `OverlayController`, `SuggestionInserter`,
/// `PerformanceMetricsStore`, `SuggestionQualityMetricsStore`, clipboard, OCR, recording, and
/// `CotabbyLogger.llmIO` debug-content logging.
///
/// Single-sequence safety:
/// `LlamaRuntimeCore` owns one live native sequence slot. Every comparison runs sequentially
/// inside one cancellable `@MainActor` `Task`, awaiting any cancelled prior task before starting
/// the next decode and never issuing concurrent decodes or blind KV-cache resets.
@MainActor
final class TypingHistoryComparisonRunner: ObservableObject {
    enum ActiveRun: Equatable {
        case adHoc(prefix: String)
        case savedPrefix(String)
        case allSaved(currentPrefix: String, completed: Int, total: Int)

        var currentPrefix: String {
            switch self {
            case .adHoc(let prefix):
                return prefix
            case .savedPrefix(let prefix):
                return prefix
            case .allSaved(let currentPrefix, _, _):
                return currentPrefix
            }
        }
    }

    @Published private(set) var savedPrefixes: [String]
    @Published private(set) var adHocResult: TypingHistoryComparisonResult?
    @Published private(set) var resultsByPrefix: [String: TypingHistoryComparisonResult] = [:]
    @Published private(set) var activeRun: ActiveRun?

    var isRunning: Bool {
        activeRun != nil
    }

    private let typingHistoryStore: TypingHistoryStore
    private let suggestionSettings: SuggestionSettingsModel
    private let llamaEngine: any SuggestionGenerating
    private let foundationModelEngine: any SuggestionGenerating
    private let configuration: SuggestionConfiguration
    private let prefixStore: TypingHistoryTestPrefixStore

    private var activeTask: Task<Void, Never>?
    private var runSequence: UInt64 = 0

    init(
        typingHistoryStore: TypingHistoryStore,
        suggestionSettings: SuggestionSettingsModel,
        llamaEngine: any SuggestionGenerating,
        foundationModelEngine: any SuggestionGenerating,
        configuration: SuggestionConfiguration = .standard,
        prefixStore: TypingHistoryTestPrefixStore = TypingHistoryTestPrefixStore()
    ) {
        self.typingHistoryStore = typingHistoryStore
        self.suggestionSettings = suggestionSettings
        self.llamaEngine = llamaEngine
        self.foundationModelEngine = foundationModelEngine
        self.configuration = configuration
        self.prefixStore = prefixStore
        self.savedPrefixes = prefixStore.load()
    }

    // MARK: - Saved prefixes

    func addSavedPrefix(_ prefix: String) {
        let updated = TypingHistoryTestPrefixStore.adding(prefix, to: savedPrefixes)
        guard updated != savedPrefixes else { return }
        savedPrefixes = updated
        prefixStore.save(updated)
    }

    func removeSavedPrefix(_ prefix: String) {
        let updated = TypingHistoryTestPrefixStore.removing(prefix, from: savedPrefixes)
        guard updated != savedPrefixes else { return }
        if let activeRun {
            switch activeRun {
            case .savedPrefix(let active) where active == prefix:
                cancel()
            case .allSaved:
                cancel()
            case .adHoc, .savedPrefix:
                break
            }
        }
        savedPrefixes = updated
        resultsByPrefix.removeValue(forKey: prefix)
        prefixStore.save(updated)
    }

    // MARK: - Running & cancelling comparisons

    /// Cancels any in-flight ad-hoc comparison and clears stale ad-hoc output when the user edits
    /// the ad-hoc input field.
    func handleAdHocPrefixEdited() {
        if case .adHoc = activeRun {
            cancel()
        }
        adHocResult = nil
    }

    func compareAdHoc(prefix: String) {
        guard TypingHistoryTestPrefixStore.isValidPrefix(prefix) else { return }
        startRun(initialState: .adHoc(prefix: prefix)) { [weak self] runID in
            guard let self else { return }
            do {
                let result = try await self.runComparison(for: prefix)
                guard self.runSequence == runID, !Task.isCancelled else { return }
                self.adHocResult = result
            } catch is CancellationError {
                return
            } catch SuggestionClientError.cancelled {
                return
            } catch {
                guard self.runSequence == runID, !Task.isCancelled else { return }
                self.adHocResult = self.failedResult(for: prefix, message: error.localizedDescription)
            }
        }
    }

    func compareSavedPrefix(_ prefix: String) {
        guard TypingHistoryTestPrefixStore.isValidPrefix(prefix) else { return }
        startRun(initialState: .savedPrefix(prefix)) { [weak self] runID in
            guard let self else { return }
            do {
                let result = try await self.runComparison(for: prefix)
                guard self.runSequence == runID, !Task.isCancelled else { return }
                self.resultsByPrefix[prefix] = result
            } catch is CancellationError {
                return
            } catch SuggestionClientError.cancelled {
                return
            } catch {
                guard self.runSequence == runID, !Task.isCancelled else { return }
                self.resultsByPrefix[prefix] = self.failedResult(for: prefix, message: error.localizedDescription)
            }
        }
    }

    func runAllSavedPrefixes() {
        let prefixes = savedPrefixes
        guard let first = prefixes.first else { return }
        startRun(initialState: .allSaved(currentPrefix: first, completed: 0, total: prefixes.count)) { [weak self] runID in
            guard let self else { return }
            for (index, prefix) in prefixes.enumerated() {
                guard self.runSequence == runID, !Task.isCancelled else { return }
                self.activeRun = .allSaved(currentPrefix: prefix, completed: index, total: prefixes.count)
                do {
                    let result = try await self.runComparison(for: prefix)
                    guard self.runSequence == runID, !Task.isCancelled else { return }
                    self.resultsByPrefix[prefix] = result
                } catch is CancellationError {
                    return
                } catch SuggestionClientError.cancelled {
                    return
                } catch {
                    guard self.runSequence == runID, !Task.isCancelled else { return }
                    self.resultsByPrefix[prefix] = self.failedResult(for: prefix, message: error.localizedDescription)
                }
            }
        }
    }

    func cancel() {
        runSequence += 1
        activeTask?.cancel()
        activeRun = nil
    }

    // MARK: - Sequential single-slot execution

    private func startRun(
        initialState: ActiveRun,
        operation: @escaping @MainActor (UInt64) async -> Void
    ) {
        let previousTask = activeTask
        previousTask?.cancel()
        runSequence += 1
        let currentRunID = runSequence
        activeRun = initialState
        activeTask = Task { @MainActor [weak self] in
            // Wait for any cancelled native decode to finish unwinding before starting the next
            // request on LlamaRuntimeCore's single sequence slot.
            await previousTask?.value
            guard let self, self.runSequence == currentRunID, !Task.isCancelled else { return }
            await operation(currentRunID)
            if self.runSequence == currentRunID {
                self.activeRun = nil
                self.activeTask = nil
            }
        }
    }

    // MARK: - Core comparison logic

    /// Executes one isolated comparison for `prefix` without touching live AX, metrics, recording,
    /// clipboard, visual/OCR, or app context.
    func runComparison(for prefix: String) async throws -> TypingHistoryComparisonResult {
        try Task.checkCancellation()
        let liveSettings = suggestionSettings.snapshot
        let activeEngine = liveSettings.selectedEngine
        let inspection = typingHistoryStore.inspect(
            prefix: prefix,
            maxWords: liveSettings.effectiveWordRange.highWords,
            allowsNewlines: liveSettings.isMultiLineEnabled
        )

        if activeEngine == .openAICompatible {
            return TypingHistoryComparisonResult(
                prefix: prefix,
                engineKind: .openAICompatible,
                inspection: inspection,
                status: .endpointUnsupported(
                    "Typing history only runs on local engines (Apple Intelligence or Open Source). "
                        + "Switch away from Local Endpoint in Engine & Model to run a comparison."
                )
            )
        }

        let isolatedSettings = Self.isolatedSettingsSnapshot(from: liveSettings)
        let syntheticContext = Self.syntheticEndOfFieldContext(for: prefix)

        let baselineBuild = SuggestionRequestFactory.buildRequest(
            context: syntheticContext,
            settings: isolatedSettings,
            configuration: configuration,
            clipboardContext: nil,
            visualContextSummary: nil,
            historyExamples: []
        )

        let baseline = try await generateLocal(
            for: baselineBuild.request,
            selectedEngine: activeEngine,
            allowsAppleFallback: suggestionSettings.isAppleLanguageFallbackEnabled
        )
        try Task.checkCancellation()

        let baselineText = Self.displayCompletion(from: baseline.result, prefix: prefix)

        // Check safe phrase shortcut first, matching `TypingHistoryPhraseEngine` (including
        // `InsertionSafetyGate`). Retrieved examples remain visible inside `inspection`.
        if let safePhrase = inspection.safePhraseMatch {
            let outcome = TypingHistoryComparisonOutcome(
                withoutHistoryText: baselineText,
                withoutHistorySuppressionReason: baseline.result.suppressionReason,
                withHistoryText: safePhrase.continuation,
                withHistorySuppressionReason: nil,
                retainedExampleCount: 0,
                reusedBaseline: false,
                wereRetrievedExamplesDroppedByBudget: false,
                usedAppleLanguageFallback: baseline.usedAppleFallback
            )
            return TypingHistoryComparisonResult(
                prefix: prefix,
                engineKind: activeEngine,
                inspection: inspection,
                status: .compared(outcome)
            )
        }

        let retrievedPassages = inspection.retrievedExamples.map(\.passage)
        let historyBuild = SuggestionRequestFactory.buildRequest(
            context: syntheticContext,
            settings: isolatedSettings,
            configuration: configuration,
            clipboardContext: nil,
            visualContextSummary: nil,
            historyExamples: retrievedPassages
        )

        let expectedRetained = (activeEngine == .llamaOpenSource || baseline.usedAppleFallback)
            ? historyBuild.basePromptRetainedHistoryExamples
            : historyBuild.retainedHistoryExamples

        // No phrase shortcut and zero examples retained after prompt budgeting: reuse baseline
        // instead of running the local model a second time on an identical prompt.
        if expectedRetained.isEmpty {
            let outcome = TypingHistoryComparisonOutcome(
                withoutHistoryText: baselineText,
                withoutHistorySuppressionReason: baseline.result.suppressionReason,
                withHistoryText: baselineText,
                withHistorySuppressionReason: baseline.result.suppressionReason,
                retainedExampleCount: 0,
                reusedBaseline: true,
                wereRetrievedExamplesDroppedByBudget: !retrievedPassages.isEmpty,
                usedAppleLanguageFallback: baseline.usedAppleFallback
            )
            return TypingHistoryComparisonResult(
                prefix: prefix,
                engineKind: activeEngine,
                inspection: inspection,
                status: .compared(outcome)
            )
        }

        let withHistory = try await generateLocal(
            for: historyBuild.request,
            selectedEngine: activeEngine,
            allowsAppleFallback: suggestionSettings.isAppleLanguageFallbackEnabled
        )
        try Task.checkCancellation()

        let actualRetained = (activeEngine == .llamaOpenSource || withHistory.usedAppleFallback)
            ? historyBuild.basePromptRetainedHistoryExamples
            : historyBuild.retainedHistoryExamples
        let withHistoryText = Self.displayCompletion(from: withHistory.result, prefix: prefix)

        let outcome = TypingHistoryComparisonOutcome(
            withoutHistoryText: baselineText,
            withoutHistorySuppressionReason: baseline.result.suppressionReason,
            withHistoryText: withHistoryText,
            withHistorySuppressionReason: withHistory.result.suppressionReason,
            retainedExampleCount: actualRetained.count,
            reusedBaseline: false,
            wereRetrievedExamplesDroppedByBudget: !retrievedPassages.isEmpty && actualRetained.isEmpty,
            usedAppleLanguageFallback: baseline.usedAppleFallback || withHistory.usedAppleFallback
        )
        return TypingHistoryComparisonResult(
            prefix: prefix,
            engineKind: activeEngine,
            inspection: inspection,
            status: .compared(outcome)
        )
    }

    // MARK: - Local engine dispatch

    private struct LocalGenerationOutcome {
        let result: SuggestionResult
        let usedAppleFallback: Bool
    }

    private func generateLocal(
        for request: SuggestionRequest,
        selectedEngine: SuggestionEngineKind,
        allowsAppleFallback: Bool
    ) async throws -> LocalGenerationOutcome {
        switch selectedEngine {
        case .llamaOpenSource:
            let result = try await llamaEngine.generateSuggestion(for: request)
            return LocalGenerationOutcome(result: result, usedAppleFallback: false)
        case .appleIntelligence:
            do {
                let result = try await foundationModelEngine.generateSuggestion(for: request)
                return LocalGenerationOutcome(result: result, usedAppleFallback: false)
            } catch SuggestionClientError.unsupportedLanguageOrLocale(let message) {
                guard allowsAppleFallback else {
                    return LocalGenerationOutcome(
                        result: SuggestionResult(
                            generation: request.generation,
                            rawText: "",
                            text: "",
                            latency: 0,
                            suppressionReason: "appleLanguageUnsupported"
                        ),
                        usedAppleFallback: false
                    )
                }
                do {
                    let fallback = try await llamaEngine.generateSuggestion(for: request)
                    return LocalGenerationOutcome(result: fallback, usedAppleFallback: true)
                } catch SuggestionClientError.cancelled {
                    throw SuggestionClientError.cancelled
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw SuggestionClientError.unavailable(
                        "\(message) Open Source fallback also failed: \(error.localizedDescription)"
                    )
                }
            }
        case .openAICompatible:
            throw SuggestionClientError.unavailable("Typing history only runs on local engines.")
        }
    }

    private func failedResult(for prefix: String, message: String) -> TypingHistoryComparisonResult {
        let liveSettings = suggestionSettings.snapshot
        let inspection = typingHistoryStore.inspect(
            prefix: prefix,
            maxWords: liveSettings.effectiveWordRange.highWords,
            allowsNewlines: liveSettings.isMultiLineEnabled
        )
        return TypingHistoryComparisonResult(
            prefix: prefix,
            engineKind: liveSettings.selectedEngine,
            inspection: inspection,
            status: .failed(message)
        )
    }

    // MARK: - Synthetic request helpers

    /// Copies the user's current autocomplete settings while disabling clipboard, surface/app, and
    /// visual/OCR context so both sides of a comparison isolate typing history cleanly.
    static func isolatedSettingsSnapshot(
        from live: SuggestionSettingsSnapshot
    ) -> SuggestionSettingsSnapshot {
        SuggestionSettingsSnapshot(
            isGloballyEnabled: live.isGloballyEnabled,
            isTemporarilyPaused: false,
            disabledAppBundleIdentifiers: live.disabledAppBundleIdentifiers,
            suggestInIntegratedTerminals: live.suggestInIntegratedTerminals,
            isLowPowerModeAutoDisableEnabled: live.isLowPowerModeAutoDisableEnabled,
            selectedEngine: live.selectedEngine,
            selectedWordCountPreset: live.selectedWordCountPreset,
            isUsingCustomWordCountRange: live.isUsingCustomWordCountRange,
            customWordCountRange: live.customWordCountRange,
            isClipboardContextEnabled: false,
            isSurfaceContextEnabled: false,
            userName: live.userName,
            customRules: live.customRules,
            extendedContext: live.extendedContext,
            responseLanguages: live.responseLanguages,
            debounceMilliseconds: live.debounceMilliseconds,
            focusPollIntervalMilliseconds: live.focusPollIntervalMilliseconds,
            isMultiLineEnabled: live.isMultiLineEnabled,
            suggestWithinWords: live.suggestWithinWords,
            showFollowingWords: live.showFollowingWords,
            autoAcceptTrailingPunctuation: live.autoAcceptTrailingPunctuation,
            addSpaceAfterAccept: live.addSpaceAfterAccept,
            streamSuggestionsWhileGenerating: false,
            predictAheadWhileTyping: false,
            isFastModeEnabled: true,
            mirrorPreference: live.mirrorPreference,
            acceptanceGranularity: live.acceptanceGranularity,
            suppressCompletionsOnTypo: live.suppressCompletionsOnTypo,
            offerTypoCorrections: live.offerTypoCorrections,
            enabledSpellingDictionaryCodes: live.enabledSpellingDictionaryCodes,
            automaticallyFixTypos: live.automaticallyFixTypos,
            doubleTapAcceptsEntireSuggestion: live.doubleTapAcceptsEntireSuggestion,
            tabLeavesSingleLineFields: live.tabLeavesSingleLineFields,
            fullAcceptanceOverrideBundleIdentifiers: live.fullAcceptanceOverrideBundleIdentifiers,
            acceptShortcutAvailability: live.acceptShortcutAvailability
        )
    }

    /// Builds a synthetic end-of-field context with no app name, bundle identifier, window title,
    /// URL, or placeholder so neither prompt renderer injects host-app context.
    static func syntheticEndOfFieldContext(for prefix: String) -> FocusedInputContext {
        let snapshot = FocusedInputSnapshot(
            applicationName: "",
            bundleIdentifier: "",
            processIdentifier: 0,
            elementIdentifier: "typing-history-comparison",
            role: "AXTextArea",
            subrole: nil,
            caretRect: .zero,
            inputFrameRect: nil,
            caretSource: "synthetic",
            caretQuality: .estimated,
            observedCharWidth: nil,
            precedingText: prefix,
            trailingText: "",
            selection: NSRange(location: (prefix as NSString).length, length: 0),
            isSecure: false,
            focusedURLString: nil,
            windowTitle: nil,
            fieldPlaceholder: nil
        )
        return FocusedInputContext(snapshot: snapshot, generation: 1)
    }

    /// Applies the production spacing rule (`GhostSpaceBoundary`) so the rendered completion
    /// attaches to `prefix` exactly as ghost text would in a live field.
    static func displayCompletion(from result: SuggestionResult, prefix: String) -> String {
        guard !result.text.isEmpty else { return "" }
        return GhostSpaceBoundary.adjusted(
            result.text,
            precedingText: prefix,
            requestPrecedingText: result.spacingIsExact ? prefix : nil
        )
    }
}
