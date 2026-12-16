import XCTest
@testable import PromptDockMobile

final class TemplateRenderingTests: XCTestCase {
    @MainActor func testOnlyTemplateLiteralsAreUnescaped() async {
        let values = ["x": #"\{{raw}}"#]
        let lists = ["x": ["a", "\\{{item}}\nb"]]
        let code = "  let path = #\"C:\\tmp\"#\n"
        let cases = [
            (#"\{{原文}}"#, "{{原文}}"),
            (#"🧩\{{原文}}:{{x}}/{{x}}"#, #"🧩{{原文}}:\{{raw}}/\{{raw}}"#),
            ("{{x[]}}+{{x[]}}", "a、\\{{item}}\nb+a、\\{{item}}\nb"),
            (code, code)
        ]
        for (source, expected) in cases {
            let template = PromptTemplate(source)
            let (preview, links) = InlinePromptText.preview(source, values: values, lists: lists)
            let rendered = template.render(values: values, repeatableValues: lists)
            XCTAssertTrue(links.isEmpty)
            XCTAssertEqual(Array(String(preview.characters).utf8), Array(expected.utf8), source)
            XCTAssertEqual(Array(rendered.utf8), Array(expected.utf8), source)
            XCTAssertEqual(Array(template.source.utf8), Array(source.utf8))
        }
    }

    func testNoUnescapingAcrossValuesOrWithinSeparators() {
        let template = PromptTemplate("{{a}}{{b}} {{items[]}} {{ missing }}")
        let output = template.render(
            values: ["a": "\\", "b": "{{x}}"],
            repeatableValues: ["items": ["1", "2"]],
            listSeparator: #"\{{sep}}"#
        )
        XCTAssertEqual(output, #"\{{x}} 1\{{sep}}2 {{ missing }}"#)
    }
}
