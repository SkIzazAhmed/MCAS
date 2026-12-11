// SearchEngineTests.swift — the ranked search: all words, ranking, typos, full text.

import XCTest
@testable import MCAS

final class SearchEngineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ id: Int64, _ text: String, daysAgo: Double = 1, pinned: Bool = false,
                       ocr: String? = nil, app: String? = nil) -> SearchEntry {
        SearchEntry(id: id, text: text, ocrText: ocr, appName: app,
                    createdAt: now.addingTimeInterval(-daysAgo * 86_400), isPinned: pinned)
    }

    private func search(_ entries: [SearchEntry], _ query: String) -> [Int64] {
        SearchEngine(entries: entries).search(query, now: now)
    }

    // MARK: Misses things

    func testAllWordsInAnyOrder() {
        let entries = [
            entry(1, "Bangalore → Barcelona flight on 15 Feb"),
            entry(2, "flight times"),
            entry(3, "Bangalore weather"),
        ]
        XCTAssertEqual(search(entries, "flight bangalore"), [1], "both words required, any order")
    }

    func testAccentsAndCaseDontMatter() {
        XCTAssertEqual(search([entry(1, "Café Coffee Day")], "CAFE coffee"), [1])
    }

    func testFindsWordsInImagesAndAppNames() {
        let entries = [
            entry(1, "Screenshot 1440×900", ocr: "Invoice #2291 total 4,500"),
            entry(2, "meeting notes", app: "Notion"),
        ]
        XCTAssertEqual(search(entries, "invoice"), [1])
        XCTAssertEqual(search(entries, "notion"), [2])
    }

    func testPartOfAWordStillMatches() {
        XCTAssertEqual(search([entry(1, "unbelievable")], "believ"), [1])
    }

    // MARK: Wrong order

    func testWholeWordBeatsStartBeatsMiddle() {
        let entries = [
            entry(1, "catalogue of things"),   // "cat" starts a word
            entry(2, "concatenate strings"),   // "cat" inside a word
            entry(3, "the cat sat"),           // "cat" is a word
        ]
        XCTAssertEqual(search(entries, "cat"), [3, 1, 2])
    }

    func testPhraseBeatsScatteredWords() {
        let entries = [
            entry(1, "open the developer tools, then open the summit page"),
            entry(2, "Open Developers Summit 2027 schedule"),
        ]
        XCTAssertEqual(search(entries, "developers summit").first, 2)
    }

    func testRecentAndPinnedRankHigherWhenMatchIsEqual() {
        let entries = [
            entry(1, "project notes", daysAgo: 30),
            entry(2, "project notes v2", daysAgo: 0.1),
            entry(3, "project plan", daysAgo: 60, pinned: true),
        ]
        let results = search(entries, "project")
        XCTAssertEqual(results.first, 2, "newest first among equal matches")
        XCTAssertLessThan(results.firstIndex(of: 3)!, results.firstIndex(of: 1)!, "pinned beats old")
    }

    // MARK: Typos

    func testTyposAreForgiven() {
        let entries = [entry(1, "I will receive the parcel"), entry(2, "Bangalore office address")]
        XCTAssertEqual(search(entries, "recieve"), [1], "swapped letters")
        XCTAssertEqual(search(entries, "banglore"), [2], "missing letter")
        XCTAssertEqual(search(entries, "adress"), [2])
    }

    func testExactMatchesBeatTypos() {
        let entries = [entry(1, "form"), entry(2, "from here")]
        // "from" is a whole word in 2; "form" is only a typo away, so it comes second.
        XCTAssertEqual(search(entries, "from"), [2, 1])
    }

    func testShortWordsDontFuzzyMatch() {
        XCTAssertTrue(search([entry(1, "cat")], "cut").isEmpty)
    }

    func testEditDistance() {
        func d(_ a: String, _ b: String) -> Int {
            SearchEngine.editDistance(a.unicodeScalars.map(\.value), b.unicodeScalars.map(\.value), limit: 3)
        }
        XCTAssertEqual(d("receive", "recieve"), 1)
        XCTAssertEqual(d("kitten", "sitting"), 3)
        XCTAssertEqual(d("same", "same"), 0)
    }

    // MARK: Basics

    func testEmptyQueryFindsNothing() {
        XCTAssertTrue(search([entry(1, "anything")], "   ").isEmpty)
    }

    func testLargeHistoryStaysFast() {
        let entries = (0..<5_000).map { i in
            entry(Int64(i), "Item \(i): lorem ipsum dolor sit amet consectetur adipiscing elit \(i % 97)", daysAgo: Double(i % 60))
        }
        let engine = SearchEngine(entries: entries)
        measure { _ = engine.search("dolor ipsm", now: now) } // includes a typo → full fuzzy pass
    }
}

final class FullTextSearchStoreTests: XCTestCase {
    func testSearchesBeyondTheFirst1000Characters() throws {
        let store = try HistoryStore.inMemory()
        let long = String(repeating: "filler words here. ", count: 120) + "the secret word is pineapple"
        try store.save(TestSupport.textClip(long, at: Date(timeIntervalSince1970: 1_800_000_000)))

        let service = SearchService()
        XCTAssertEqual(service.search("pineapple", store: store).count, 1)
    }

    func testServiceSeesNewItemsAfterInvalidate() throws {
        let store = try HistoryStore.inMemory()
        let service = SearchService()
        XCTAssertTrue(service.search("hello", store: store).isEmpty)

        let item = try store.save(TestSupport.textClip("hello world", at: .now))
        service.invalidate()

        XCTAssertEqual(service.search("hello", store: store), [try XCTUnwrap(item.id)])
        XCTAssertEqual(try store.items(withIDs: [try XCTUnwrap(item.id)]).first?.previewText, "hello world")
    }
}
