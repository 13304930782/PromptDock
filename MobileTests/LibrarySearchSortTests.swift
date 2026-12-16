import XCTest
@testable import PromptDockMobile

final class LibrarySearchSortTests: XCTestCase {
    @MainActor
    func testSearchOrderChangesWithoutChangingMembership() {
        let newest = Prompt(title: "Zulu", category: "B", content: "Swift", updatedDate: Date(timeIntervalSince1970: 300))
        let exact = Prompt(title: "Swift", category: "B", content: "Example", updatedDate: Date(timeIntervalSince1970: 100))
        let first = Prompt(title: "Alpha", category: "B", content: "Swift", updatedDate: Date(timeIntervalSince1970: 200))
        let other = Prompt(title: "Other", category: "B", content: "Example")
        let prompts = [other, first, newest, exact]
        func titles(_ sort: LibrarySearchSort) -> [String] {
            sort.results(in: prompts, query: "swift", locale: Locale(identifier: "en_US")).map(\.title)
        }
        XCTAssertEqual(titles(.relevance), ["Swift", "Zulu", "Alpha"])
        XCTAssertEqual(titles(.updated), ["Zulu", "Alpha", "Swift"])
        XCTAssertEqual(titles(.title), ["Alpha", "Swift", "Zulu"])
    }

    @MainActor
    func testSearchAliasesDoNotJoinFieldsOrChangeWithLanguage() {
        let prompt = Prompt(title: "Café Alpha", category: "Coding", content: "Beta")
        for language in ["en", "zh-Hans"] {
            let locale = Locale(identifier: language)
            for query in ["编程", "coding", "CAFÉ", "cafe"] {
                XCTAssertEqual(PromptSearchService.results(in: [prompt], query: query, locale: locale).map(\.id), [prompt.id])
            }
            for query in ["Alpha Coding", "Coding Beta", "Alpha 编程"] {
                XCTAssertTrue(PromptSearchService.results(in: [prompt], query: query, locale: locale).isEmpty)
            }
        }
        XCTAssertTrue(Phase1Service.matches(prompt, collection: SmartCollection(name: "Original", query: "Alpha Coding"), tags: []))
    }
}
