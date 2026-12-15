@testable import Cotabby
import XCTest

final class TypingHistoryIndexTests: XCTestCase {
    private func record(_ text: String, app: String = "com.microsoft.Outlook", domain: String? = nil) -> TypingHistoryRecord {
        TypingHistoryRecord(
            id: UUID(), bundleIdentifier: app, domain: domain,
            createdAt: Date(), updatedAt: Date(), text: text, source: .imported
        )
    }

    private func query(_ text: String, app: String = "com.microsoft.Outlook", domain: String? = nil, field: String = "") -> TypingHistoryQuery {
        TypingHistoryQuery(text: text, bundleIdentifier: app, domain: domain, currentFieldText: field)
    }

    /// Ranks then filters the way `TypingHistoryStore` does, so these tests exercise the production path.
    private func rankedExamples(
        in index: TypingHistoryIndex,
        for query: TypingHistoryQuery,
        limit: Int = 2,
        maxCharacters: Int = 320
    ) -> [String] {
        TypingHistoryIndex.examples(
            from: index.candidates(for: query, maxCharacters: maxCharacters),
            currentFieldText: query.currentFieldText,
            limit: limit
        )
    }

    func test_returnsThePassageThatSharesTheMostInformativeWords() {
        let index = TypingHistoryIndex(records: [
            record("The Imperum POC for the SOC team starts Monday. We will connect Microsoft Sentinel first."),
            record("Dinner tonight at eight? I can book the Italian place near the station if you like."),
            record("Our quarterly report covers revenue, hiring and the office move planned for spring.")
        ])

        let examples = rankedExamples(in: index, for: query("schedule the Imperum POC with Sentinel for the SOC"))

        XCTAssertEqual(examples.first?.contains("Sentinel"), true)
        XCTAssertFalse(examples.contains { $0.contains("Dinner") })
    }

    func test_weakOverlapReturnsNothing() {
        let index = TypingHistoryIndex(records: [
            record("The Imperum POC for the SOC team starts Monday. We will connect Microsoft Sentinel first.")
        ])

        XCTAssertEqual(rankedExamples(in: index, for: query("the team")), [])
    }

    func test_anOlderSnapshotOfTheSameFieldIsSkipped() {
        let draft = "Hi Arnaud, the Imperum POC with Sentinel is ready for the SOC team to review this week."
        let index = TypingHistoryIndex(records: [record(draft)])

        XCTAssertEqual(rankedExamples(in: index, for: query("Imperum POC Sentinel SOC review", field: draft + " Let me")), [])
    }

    func test_versionsOfTheDraftNeverCrowdOutAUsableExample() {
        // Seven earlier versions of the field's own text outrank the one usable example; they
        // must not fill every candidate slot and leave nothing to show.
        let draft = "Status: the Imperum POC with Sentinel connectors is ready for SOC review this week and "
        let usable = "Separately, the Imperum connectors for Sentinel passed review yesterday."
        let index = TypingHistoryIndex(
            records: (0..<7).map { record(draft + "version \($0) ends here.") } + [record(usable, domain: "github.com")]
        )
        let lookup = query(draft, domain: "github.com", field: draft)

        XCTAssertEqual(TypingHistoryIndex.examples(from: index.candidates(for: lookup), currentFieldText: draft), [usable])
    }

    func test_passageIsBoundedAndKeepsWholeSentences() {
        let long = "Short opener here. " + String(repeating: "Filler words about nothing in particular. ", count: 20)
            + "The Imperum POC uses Sentinel connectors for SOC alerts. " + String(repeating: "More filler text follows. ", count: 20)
        let index = TypingHistoryIndex(records: [record(long)])

        let passage = rankedExamples(in: index, for: query("Imperum POC Sentinel connectors SOC alerts"), maxCharacters: 120).first

        XCTAssertNotNil(passage)
        XCTAssertLessThanOrEqual(passage?.count ?? .max, 120)
        XCTAssertEqual(passage?.contains("The Imperum POC uses Sentinel connectors for SOC alerts."), true)
    }

    func test_sameSiteWinsATie() {
        let index = TypingHistoryIndex(records: [
            record("Pipeline status for the Imperum connector build is green again today.", app: "com.google.Chrome", domain: "github.com"),
            record("Pipeline status for the Imperum connector build is green again today!", app: "com.google.Chrome", domain: "claude.ai")
        ])

        let examples = rankedExamples(in: index, for: query("Imperum connector pipeline build status", app: "com.google.Chrome", domain: "claude.ai"), limit: 1)

        XCTAssertEqual(examples, ["Pipeline status for the Imperum connector build is green again today!"])
    }

    /// After the first short block the query moves in larger steps, so long texts refresh their
    /// examples (and re-decode that prompt section) less often.
    func test_stableTextUsesLargerBlocksAfterTheFirst() {
        let words = (1...60).map { "w\($0)" }
        let text = { (count: Int) in words.prefix(count).joined(separator: " ") }
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(7)), "")
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(8)), text(8))
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(15)), text(8))
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(23)), text(16))
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(24)), text(24))
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(47)), text(24))
        XCTAssertEqual(TypingHistoryQuery.stableText(from: text(48)), text(48))
    }

    func test_stableTextOnlyChangesOnWholeWordBlocks() {
        XCTAssertEqual(TypingHistoryQuery.stableText(from: "one two three", wordsPerBlock: 4), "")
        XCTAssertEqual(TypingHistoryQuery.stableText(from: "a b c d e f", wordsPerBlock: 4), "a b c d")
        XCTAssertEqual(
            TypingHistoryQuery.stableText(from: "a b c d e f g", wordsPerBlock: 4),
            TypingHistoryQuery.stableText(from: "a b c d e f", wordsPerBlock: 4)
        )
    }

    // MARK: - Read-only inspection

    func test_inspectExamples_preservesBoostedIDFScoresThroughDedupeAndSelfMatchFiltering() {
        let draft = "Imperum Sentinel connectors deployment pipeline review Monday SOC team "
        let duplicate = "Separately, Imperum Sentinel connectors deployment pipeline passed SOC review Monday."
        let second = "Yesterday the SOC team validated Imperum Sentinel connectors deployment pipeline review."
        let index = TypingHistoryIndex(records: [
            record(draft + "already written earlier.", app: "com.apple.mail"),
            record(duplicate, app: "com.google.Chrome", domain: "claude.ai"),
            record(duplicate, app: "com.apple.mail"),
            record(second, app: "com.apple.mail")
        ])

        let inspection = index.inspectExamples(
            for: draft,
            bundleIdentifier: "com.google.Chrome",
            domain: "claude.ai"
        )

        XCTAssertFalse(inspection.isPrefixTooShortForExamples)
        XCTAssertNil(inspection.shortPrefixHint)
        XCTAssertEqual(inspection.examples.count, 2)
        XCTAssertEqual(inspection.examples[0].passage, duplicate)
        XCTAssertEqual(inspection.examples[1].passage, second)
        XCTAssertGreaterThan(inspection.examples[0].score, inspection.examples[1].score)
    }

    func test_inspectExamples_returnsBoundedPassagesCappedAtTwo() {
        let longBody = String(repeating: "Context filler sentence about schedules. ", count: 12)
        let records = [
            record(longBody + "Imperum Sentinel connectors deployment pipeline completed for SOC analysts on Monday."),
            record(longBody + "Imperum Sentinel connectors deployment pipeline alert triage moved for SOC analysts."),
            record(longBody + "Imperum Sentinel connectors deployment pipeline docs refreshed for SOC analysts today.")
        ]
        let index = TypingHistoryIndex(records: records)

        let inspection = index.inspectExamples(
            for: "Imperum Sentinel connectors deployment pipeline SOC analysts summary ",
            maxCharacters: 140
        )

        XCTAssertEqual(inspection.examples.count, 2)
        for example in inspection.examples {
            XCTAssertLessThanOrEqual(example.passage.count, 140)
            XCTAssertGreaterThanOrEqual(example.score, 6.0)
        }
    }

    func test_inspectExamples_reportsShortPrefixHintWhenFewerThanEightWordsAndNoTitle() {
        let index = TypingHistoryIndex(records: [
            record("The Imperum POC for the SOC team starts Monday. We will connect Microsoft Sentinel first.")
        ])

        let inspection = index.inspectExamples(for: "Imperum Sentinel SOC ")

        XCTAssertTrue(inspection.isPrefixTooShortForExamples)
        XCTAssertEqual(inspection.prefixWordCount, 3)
        XCTAssertEqual(inspection.minimumWordsForRetrieval, 8)
        XCTAssertEqual(inspection.examples, [])
        XCTAssertNotNil(inspection.shortPrefixHint)
    }

    func test_inspectExamples_usesWindowTitleEvenWhenPrefixHasFewerThanEightWords() {
        let index = TypingHistoryIndex(records: [
            record("The Imperum POC for the SOC team starts Monday. We will connect Microsoft Sentinel first.")
        ])

        let inspection = index.inspectExamples(
            for: "Hi team,",
            windowTitle: "Imperum POC Sentinel SOC Monday schedule"
        )

        XCTAssertFalse(inspection.isPrefixTooShortForExamples)
        XCTAssertNil(inspection.shortPrefixHint)
        XCTAssertEqual(inspection.examples.count, 1)
    }
}
