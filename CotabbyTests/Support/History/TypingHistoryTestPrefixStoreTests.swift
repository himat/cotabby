@testable import Cotabby
import Foundation
import XCTest

final class TypingHistoryTestPrefixStoreTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = IsolatedUserDefaults.make()
    }

    func test_loadAndSave_roundTripsPreservingExactTrailingSpaces() {
        let store = TypingHistoryTestPrefixStore(userDefaults: defaults)
        let prefixes = [
            "Best regards, ",
            "Best regards,",
            "please let me know  "
        ]

        store.save(prefixes)

        XCTAssertEqual(store.load(), prefixes)
    }

    func test_adding_deduplicatesExactMatchesWhileKeepingTrailingSpaceVariantsDistinct() {
        var prefixes: [String] = []
        prefixes = TypingHistoryTestPrefixStore.adding("Best regards, ", to: prefixes)
        prefixes = TypingHistoryTestPrefixStore.adding("Best regards, ", to: prefixes)
        prefixes = TypingHistoryTestPrefixStore.adding("Best regards,", to: prefixes)

        XCTAssertEqual(prefixes, ["Best regards, ", "Best regards,"])
    }

    func test_adding_ignoresBlankAndWhitespaceOnlyPrefixes() {
        var prefixes = ["Best regards, "]
        prefixes = TypingHistoryTestPrefixStore.adding("", to: prefixes)
        prefixes = TypingHistoryTestPrefixStore.adding("   \n\t ", to: prefixes)

        XCTAssertEqual(prefixes, ["Best regards, "])
    }

    func test_removing_removesOnlyTheExactMatchingPrefix() {
        let initial = ["Best regards, ", "Best regards,", "Kind regards, "]

        let updated = TypingHistoryTestPrefixStore.removing("Best regards,", from: initial)

        XCTAssertEqual(updated, ["Best regards, ", "Kind regards, "])
    }

    func test_sanitized_enforcesMaximumCountAndDropsDuplicatesInOrder() {
        let overCap = (0..<(TypingHistoryTestPrefixStore.maximumSavedPrefixes + 10))
            .map { "Prefix number \($0) " }
        let withDuplicates = ["", "   ", "Prefix number 0 "] + overCap

        let sanitized = TypingHistoryTestPrefixStore.sanitized(withDuplicates)

        XCTAssertEqual(sanitized.count, TypingHistoryTestPrefixStore.maximumSavedPrefixes)
        XCTAssertEqual(sanitized.first, "Prefix number 0 ")
    }
}
