import SwiftUI
import UIKit
import XCTest
@testable import PromptDockMobile

final class VariableInsertionTests: XCTestCase {
    @MainActor private func insert(_ source: String, range: NSRange, list: Bool, invalid: Bool = false) -> UITextView {
        let view = UITextView()
        view.text = source
        view.selectedRange = range
        var warned = false
        let coordinator = PromptTextView.Coordinator(text: .constant(source)) { warned = true }
        view.delegate = coordinator
        coordinator.view = view
        if list { coordinator.list() } else { coordinator.insertScalar() }
        XCTAssertEqual(warned, invalid, source)
        if invalid {
            XCTAssertEqual(view.text, source)
            XCTAssertEqual(view.selectedRange, range)
        }
        return view
    }

    @MainActor func testConversionAndFill() async {
        for selected in ["x", "{{ x }}", "{{x[]}}"] {
            for list in [false, true] {
                let range = NSRange(location: 2, length: selected.utf16.count)
                let view = insert("🎯\(selected)!", range: range, list: list)
                XCTAssertEqual(view.text, list ? "🎯{{x[]}}!" : "🎯{{x}}!")
                let template = PromptTemplate(view.text)
                XCTAssertEqual(template.fields, [.init(name: "x", kind: list ? .list : .value)])
                let filled = template.render(values: ["x": "A"], repeatableValues: ["x": ["A", "B"]])
                XCTAssertEqual(filled, list ? "🎯A、B!" : "🎯A!")
            }
        }
    }

    @MainActor func testRejectsInvalidSelectionsAndPartialTokens() async {
        for list in [false, true] {
            for source in ["x{", "y}", " \t ", "a\nb", "x\r\n", "a\u{2028}b", "{{ }}", "{{x}}{{y}}"] {
                _ = insert(source, range: NSRange(source.startIndex..., in: source), list: list, invalid: true)
            }
            for range in [NSMakeRange(2, 1), NSMakeRange(1, 4), NSMakeRange(2, 0)] {
                _ = insert("{{x}}", range: range, list: list, invalid: true)
            }
            _ = insert("\\x", range: NSMakeRange(1, 1), list: list, invalid: true)
        }
    }

    @MainActor func testCursorInsertsAndSelectsDefaultName() async {
        for list in [false, true] {
            let view = insert("🎯!", range: NSMakeRange(2, 0), list: list)
            let name = tr("名称", "name")
            XCTAssertEqual(view.text, "🎯{{\(name)\(list ? "[]" : "")}}!")
            XCTAssertEqual(view.selectedRange, NSMakeRange(4, name.utf16.count))
        }
    }
}
