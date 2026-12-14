import SwiftUI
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
        XCTAssertEqual(preview.runs[\.link].compactMap { $0.0?.lastPathComponent }, ["0", "1", "2"])
    }

    @MainActor func testPencilAndLabelShareOneStyledLink() async throws {
        let (blank, _) = InlinePromptText.preview("{{年级}}")
        XCTAssertEqual(String(blank.characters), "\u{2009}\u{1F589}\u{a0}年级\u{2009}")
        let icon = try XCTUnwrap(blank.range(of: "\u{1F589}"))
        XCTAssertNotNil(blank[icon].font)
        XCTAssertEqual(blank.link?.absoluteString, "promptdock-field://fill/0")
        XCTAssertEqual(blank.foregroundColor, Color.blue)
        XCTAssertEqual(blank.backgroundColor, Color.blue.opacity(0.11))
        XCTAssertEqual(blank.underlineStyle, .single)
    }
}
