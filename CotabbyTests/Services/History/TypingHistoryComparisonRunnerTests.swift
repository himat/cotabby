import CryptoKit
import Foundation
import XCTest
@testable import Cotabby

private final class ComparisonTestKeyStore: TypingHistoryKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?

    func existingKey() throws -> SymmetricKey? {
        lock.withLock { key }
    }

    func createKey() throws -> SymmetricKey {
        lock.withLock {
            let created = SymmetricKey(size: .bits256)
            key = created
            return created
        }
    }

    func deleteKey() throws {
        lock.withLock { key = nil }
    }
}

@MainActor
private final class RecordingSuggestionEngine: SuggestionGenerating {
    private(set) var requests: [SuggestionRequest] = []
    private(set) var resetCount = 0
    private(set) var activeCount = 0
    private(set) var maxConcurrentCount = 0
    var handler: ((SuggestionRequest) async throws -> SuggestionResult)?

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        requests.append(request)
        activeCount += 1
        maxConcurrentCount = max(maxConcurrentCount, activeCount)
        defer { activeCount -= 1 }
        if let handler {
            return try await handler(request)
        }
        let text = request.historyExamples.isEmpty ? "baseline reply" : "history shaped reply"
        return SuggestionResult(
            generation: request.generation,
            rawText: text,
            text: text,
            latency: 0.01,
            spacingIsExact: true
        )
    }

    func resetCachedGenerationContext() async {
        resetCount += 1
    }
}

@MainActor
final class TypingHistoryComparisonRunnerTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("typing-history-comparison-\(UUID().uuidString)")
        defaults = IsolatedUserDefaults.make()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStore() -> TypingHistoryStore {
        let vault = TypingHistoryVault(
            fileURL: directory.appendingPathComponent("TypingHistory.sealed"),
            keyStore: ComparisonTestKeyStore()
        )
        return TestLifetime.retain(
            TypingHistoryStore(vault: vault, userDefaults: defaults, loadsArchive: false)
        )
    }

    private func makeSettings(engine: SuggestionEngineKind = .llamaOpenSource) -> SuggestionSettingsModel {
        let settings = TestLifetime.retain(
            SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        )
        settings.selectEngine(engine)
        return settings
    }

    private func importRows(_ rows: [[String: Any]], into store: TypingHistoryStore) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("export-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: rows).write(to: url)
        await store.importCotypistExport(from: url)
        await waitUntil { store.isIndexReady }
    }

    private func makeRunner(
        store: TypingHistoryStore,
        settings: SuggestionSettingsModel,
        llama: RecordingSuggestionEngine? = nil,
        foundation: RecordingSuggestionEngine? = nil,
        configuration: SuggestionConfiguration = .standard
    ) -> (TypingHistoryComparisonRunner, RecordingSuggestionEngine, RecordingSuggestionEngine) {
        let retainedLlama = TestLifetime.retain(llama ?? RecordingSuggestionEngine())
        let retainedFoundation = TestLifetime.retain(foundation ?? RecordingSuggestionEngine())
        let runner = TestLifetime.retain(
            TypingHistoryComparisonRunner(
                typingHistoryStore: store,
                suggestionSettings: settings,
                llamaEngine: retainedLlama,
                foundationModelEngine: retainedFoundation,
                configuration: configuration,
                prefixStore: TypingHistoryTestPrefixStore(userDefaults: defaults)
            )
        )
        return (runner, retainedLlama, retainedFoundation)
    }

    func test_runComparison_usesSyntheticEndOfFieldRequestWithNoClipboardVisualOrAppContext() async throws {
        let store = makeStore()
        let settings = makeSettings(engine: .llamaOpenSource)
        settings.setClipboardContextEnabled(true)
        settings.setSurfaceContextEnabled(true)
        let (runner, llama, _) = makeRunner(store: store, settings: settings)

        _ = try await runner.runComparison(for: "Quick test prefix ")

        XCTAssertEqual(llama.requests.count, 1)
        let request = try XCTUnwrap(llama.requests.first)
        XCTAssertEqual(request.context.precedingText, "Quick test prefix ")
        XCTAssertEqual(request.context.trailingText, "")
        XCTAssertEqual(request.context.applicationName, "")
        XCTAssertEqual(request.context.bundleIdentifier, "")
        XCTAssertNil(request.context.windowTitle)
        XCTAssertNil(request.context.focusedURLString)
        XCTAssertNil(request.clipboardContext)
        XCTAssertNil(request.visualContextSummary)
        XCTAssertNil(request.surfaceContext)
        XCTAssertEqual(llama.resetCount, 0)
    }

    func test_runComparison_phraseShortcutWinsWithoutSecondModelCallAndRetainsExamplesInEvidence() async throws {
        let store = makeStore()
        let rows: [[String: Any]] = (0..<6).map { index in
            [
                "appBundleIdentifier": "com.apple.mail",
                "textUpToCursor": "Update \(index): Imperum Sentinel connectors deployment completed for SOC analysts. "
                    + "Please let me know if you have any questions."
            ]
        }
        try await importRows(rows, into: store)
        let settings = makeSettings(engine: .llamaOpenSource)
        let (runner, llama, _) = makeRunner(store: store, settings: settings)

        let prefix = "Imperum Sentinel connectors deployment SOC analysts completed review today, please let me know "
        let result = try await runner.runComparison(for: prefix)

        XCTAssertEqual(llama.requests.count, 1, "Phrase shortcut should not trigger a second model call")
        XCTAssertEqual(result.sourceBadge, .phraseShortcut)
        XCTAssertFalse(result.inspection.retrievedExamples.isEmpty, "Retrieved examples remain available in evidence")
        guard case .compared(let outcome) = result.status else {
            return XCTFail("Expected compared outcome")
        }
        XCTAssertEqual(outcome.withoutHistoryText, "baseline reply")
        XCTAssertEqual(outcome.withHistoryText, "if you have any questions.")
        XCTAssertFalse(outcome.reusedBaseline)
    }

    func test_runComparison_unsafePhraseFallsThroughToModelWithExamples() async throws {
        let store = makeStore()
        // Include a bidi override character so InsertionSafetyGate rejects the phrase shortcut.
        let rows: [[String: Any]] = (0..<6).map { index in
            [
                "appBundleIdentifier": "com.apple.mail",
                "textUpToCursor": "Notes \(index): Imperum Sentinel connectors deployment verified for SOC analysts. "
                    + "Please send the\u{202E} report."
            ]
        }
        try await importRows(rows, into: store)
        let settings = makeSettings(engine: .llamaOpenSource)
        let (runner, llama, _) = makeRunner(store: store, settings: settings)

        let prefix = "Imperum Sentinel connectors deployment verified SOC analysts summary today, please send "
        let result = try await runner.runComparison(for: prefix)

        XCTAssertNotNil(result.inspection.phraseMatch)
        XCTAssertFalse(result.inspection.isPhraseSafeToInsert)
        XCTAssertEqual(llama.requests.count, 2)
        XCTAssertEqual(result.sourceBadge, .modelWithExamples(result.inspection.retrievedExamples.count))
    }

    func test_runComparison_modelWithRetainedExamplesRunsSecondCallAndReportsCount() async throws {
        let store = makeStore()
        let rows: [[String: Any]] = [
            [
                "appBundleIdentifier": "com.apple.mail",
                "textUpToCursor": "Imperum Sentinel connectors deployment finished cleanly for SOC analysts pipeline on Monday."
            ],
            [
                "appBundleIdentifier": "com.apple.mail",
                "textUpToCursor": "SOC analysts validated Imperum Sentinel connectors deployment pipeline yesterday morning."
            ]
        ]
        try await importRows(rows, into: store)
        let settings = makeSettings(engine: .llamaOpenSource)
        let (runner, llama, _) = makeRunner(store: store, settings: settings)

        let prefix = "Imperum Sentinel connectors deployment pipeline SOC analysts review update Monday "
        let result = try await runner.runComparison(for: prefix)

        XCTAssertEqual(llama.requests.count, 2)
        XCTAssertTrue(llama.requests[0].historyExamples.isEmpty)
        XCTAssertEqual(llama.requests[1].historyExamples.count, 2)
        XCTAssertEqual(result.sourceBadge, .modelWithExamples(2))
        guard case .compared(let outcome) = result.status else {
            return XCTFail("Expected compared outcome")
        }
        XCTAssertEqual(outcome.withoutHistoryText, "baseline reply")
        XCTAssertEqual(outcome.withHistoryText, "history shaped reply")
        XCTAssertEqual(outcome.retainedExampleCount, 2)
        XCTAssertFalse(outcome.reusedBaseline)
        XCTAssertEqual(llama.resetCount, 0)
    }

    func test_runComparison_noPhraseAndNoExamplesReusesBaselineWithoutSecondModelCall() async throws {
        let store = makeStore()
        let settings = makeSettings(engine: .llamaOpenSource)
        let (runner, llama, _) = makeRunner(store: store, settings: settings)

        let result = try await runner.runComparison(for: "Completely unfamiliar topic ")

        XCTAssertEqual(llama.requests.count, 1)
        XCTAssertEqual(result.sourceBadge, .noHistoryMatched)
        guard case .compared(let outcome) = result.status else {
            return XCTFail("Expected compared outcome")
        }
        XCTAssertEqual(outcome.withoutHistoryText, "baseline reply")
        XCTAssertEqual(outcome.withHistoryText, "baseline reply")
        XCTAssertTrue(outcome.reusedBaseline)
        XCTAssertFalse(outcome.wereRetrievedExamplesDroppedByBudget)
    }

    func test_runComparison_examplesDroppedByPromptBudgetReuseBaselineWithoutSecondModelCall() async throws {
        let store = makeStore()
        let rows: [[String: Any]] = [
            [
                "appBundleIdentifier": "com.apple.mail",
                "textUpToCursor": "Imperum Sentinel connectors deployment pipeline verified for SOC analysts on Monday "
                    + "after checking every single alert routing rule across production workspaces."
            ]
        ]
        try await importRows(rows, into: store)
        let settings = makeSettings(engine: .llamaOpenSource)
        let tinyBudgetConfig = SuggestionConfiguration(
            maxPredictionTokens: SuggestionConfiguration.standard.maxPredictionTokens,
            debounceMilliseconds: SuggestionConfiguration.standard.debounceMilliseconds,
            temperature: SuggestionConfiguration.standard.temperature,
            topK: SuggestionConfiguration.standard.topK,
            topP: SuggestionConfiguration.standard.topP,
            minP: SuggestionConfiguration.standard.minP,
            repetitionPenalty: SuggestionConfiguration.standard.repetitionPenalty,
            randomSeed: SuggestionConfiguration.standard.randomSeed,
            maxPrefixWords: SuggestionConfiguration.standard.maxPrefixWords,
            maxPrefixCharacters: SuggestionConfiguration.standard.maxPrefixCharacters,
            maxPrefixWordsFoundationModel: SuggestionConfiguration.standard.maxPrefixWordsFoundationModel,
            maxPrefixCharactersFoundationModel: SuggestionConfiguration.standard.maxPrefixCharactersFoundationModel,
            maxSuffixCharacters: SuggestionConfiguration.standard.maxSuffixCharacters,
            llamaPromptTokenBudget: 25,
            defaultUserName: nil,
            defaultWordCountPreset: .fourToSeven,
            focusPollIntervalMilliseconds: SuggestionConfiguration.standard.focusPollIntervalMilliseconds
        )
        let (runner, llama, _) = makeRunner(
            store: store,
            settings: settings,
            configuration: tinyBudgetConfig
        )

        let prefix = "Imperum Sentinel connectors deployment pipeline SOC analysts summary for Monday "
        let result = try await runner.runComparison(for: prefix)

        XCTAssertEqual(result.inspection.retrievedExamples.count, 1)
        XCTAssertEqual(llama.requests.count, 1, "Dropped prompt examples must reuse baseline without a second call")
        XCTAssertEqual(result.sourceBadge, .noHistoryMatched)
        guard case .compared(let outcome) = result.status else {
            return XCTFail("Expected compared outcome")
        }
        XCTAssertTrue(outcome.reusedBaseline)
        XCTAssertTrue(outcome.wereRetrievedExamplesDroppedByBudget)
        XCTAssertEqual(outcome.retainedExampleCount, 0)
    }

    func test_runComparison_openAICompatibleEndpointSurfacesNoteAndCallsNoEngine() async throws {
        let store = makeStore()
        let settings = makeSettings(engine: .openAICompatible)
        let (runner, llama, foundation) = makeRunner(store: store, settings: settings)

        let result = try await runner.runComparison(for: "Best regards, ")

        XCTAssertEqual(llama.requests.count, 0)
        XCTAssertEqual(foundation.requests.count, 0)
        XCTAssertEqual(result.sourceBadge, .endpointUnsupported)
        guard case .endpointUnsupported(let note) = result.status else {
            return XCTFail("Expected endpointUnsupported status")
        }
        XCTAssertTrue(note.lowercased().contains("local"))
    }

    func test_runAllSavedPrefixes_executesSequentiallyAndPersistsPrefixes() async {
        let store = makeStore()
        let settings = makeSettings(engine: .llamaOpenSource)
        let llama = RecordingSuggestionEngine()
        llama.handler = { request in
            try await Task.sleep(for: .milliseconds(15))
            return SuggestionResult(
                generation: request.generation,
                rawText: "done",
                text: "done",
                latency: 0.01,
                spacingIsExact: true
            )
        }
        let (runner, retainedLlama, _) = makeRunner(store: store, settings: settings, llama: llama)
        runner.addSavedPrefix("Best regards, ")
        runner.addSavedPrefix("Kind regards,")

        runner.runAllSavedPrefixes()
        await waitUntil { !runner.isRunning && runner.resultsByPrefix.count == 2 }

        XCTAssertEqual(retainedLlama.maxConcurrentCount, 1, "Comparisons must run strictly sequentially")
        XCTAssertEqual(runner.savedPrefixes, ["Best regards, ", "Kind regards,"])
        XCTAssertNotNil(runner.resultsByPrefix["Best regards, "])
        XCTAssertNotNil(runner.resultsByPrefix["Kind regards,"])
        XCTAssertEqual(TypingHistoryTestPrefixStore(userDefaults: defaults).load(), ["Best regards, ", "Kind regards,"])
    }

    func test_cancel_abortsInFlightRunCleanly() async {
        let store = makeStore()
        let settings = makeSettings(engine: .llamaOpenSource)
        let llama = RecordingSuggestionEngine()
        llama.handler = { request in
            try await Task.sleep(for: .seconds(5))
            return SuggestionResult(
                generation: request.generation,
                rawText: "late",
                text: "late",
                latency: 5,
                spacingIsExact: true
            )
        }
        let (runner, retainedLlama, _) = makeRunner(store: store, settings: settings, llama: llama)

        runner.compareAdHoc(prefix: "Best regards, ")
        await waitUntil { retainedLlama.requests.count == 1 }
        runner.cancel()

        XCTAssertFalse(runner.isRunning)
        XCTAssertNil(runner.adHocResult)
    }
}
