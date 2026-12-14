import XCTest
@testable import PromptDockMobile

final class InlinePromptTests: XCTestCase {
    @MainActor func testFilledValuesAreLiteralAndNotLinks() async {
        let (body, ids) = InlinePromptText.preview("{{x}} {{y[]}} {{z}}", values: ["x":"{{z}}", "z":" "], lists: ["y":["a","b"]])
        XCTAssertTrue(String(body.characters).hasPrefix("{{z}} a、b "))
        XCTAssertEqual(ids, ["value:z"])
    }

    @MainActor func testLinksUseParserIdentityAndLeaveLiteralBracesAlone() async throws {
        let template = #"🧑‍🏫给{{年级}}的{{ 年级[] }}写{{年级}}，\{{原文}}"#
        let (preview, ids) = InlinePromptText.preview(template)
        XCTAssertEqual(ids, ["value:年级", "list:年级", "value:年级"])
        let body = String(preview.characters)
        XCTAssertFalse(body.contains("{{年级"))
        XCTAssertTrue(body.hasSuffix("{{原文}}"))
        XCTAssertEqual(preview.runs.compactMap { $0.link?.lastPathComponent }, ["0", "1", "2"])
    }
}
