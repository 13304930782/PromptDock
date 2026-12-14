import CoreText
import SwiftUI

/// Use the editor's parser. Only private numeric link destinations are generated;
/// no prompt text, user values or variable names leave this view.
struct InlinePromptText: View {
    let content: String
    var values: [String: String] = [:]
    var lists: [String: [String]] = [:]
    var separator: String = "、"
    let onFill: (String) -> Void

    static func preview(_ source: String, values: [String: String] = [:], lists: [String: [String]] = [:], separator: String = "、") -> (AttributedString, [String]) {
        var result = AttributedString()
        var ids: [String] = []
        var cursor = source.startIndex
        func literal(_ text: Substring) -> AttributedString {
            AttributedString(String(text).replacingOccurrences(of: "\\{{", with: "{{"))
        }
        for token in PromptTemplate.matches(in: source) {
            guard let range = Range(token.range, in: source) else { continue }
            result += literal(source[cursor..<range.lowerBound])
            func visible(_ value: String) -> Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let field = token.variable
            let replacement = field.isRepeatable ? lists[field.name]?.filter(visible).joined(separator: separator) : values[field.name]
            if let replacement, visible(replacement) {
                result += AttributedString(replacement)
                cursor = range.upperBound
                continue
            }
            let name = token.variable.name.replacingOccurrences(of: " ", with: "\u{a0}")
            var blank = AttributedString("\u{2009}")
            blank += Self.pencil
            var label = AttributedString("\u{a0}\(name)\u{2009}")
            label.inlinePresentationIntent = .stronglyEmphasized
            blank += label
            blank.link = URL(string: "promptdock-field://fill/\(ids.count)")
            blank.foregroundColor = Color.blue
            blank.backgroundColor = Color.blue.opacity(0.11)
            blank.underlineStyle = .single
            ids.append(token.variable.id)
            result += blank
            cursor = range.upperBound
        }
        result += literal(source[cursor...])
        return (result, ids)
    }

    var body: some View {
        let (text, ids) = Self.preview(content, values: values, lists: lists, separator: separator)
        Text(text).tint(.blue)
            .environment(\.openURL, OpenURLAction { destination in
                guard destination.scheme == "promptdock-field", destination.host == "fill",
                      let index = Int(destination.lastPathComponent), ids.indices.contains(index) else { return .discarded }
                onFill(ids[index])
                return .handled
            })
    }
}

private extension InlinePromptText {
    // Keep the icon inside the same tappable text link. System fonts don't
    // consistently cover U+1F589, so register our single-glyph face once.
    static let pencil: AttributedString = {
        guard let data = Data(base64Encoded: pencilFont, options: .ignoreUnknownCharacters),
              let provider = CGDataProvider(data: data as CFData),
              let face = CGFont(provider),
              CTFontManagerRegisterGraphicsFont(face, nil) else {
            return AttributedString("✎")
        }
        var icon = AttributedString("\u{1F589}")
        #if os(macOS)
        icon.font = .custom("PromptDockPencil", size: 12, relativeTo: .body)
        #else
        icon.font = .custom("PromptDockPencil", size: 16, relativeTo: .body)
        #endif
        return icon
    }()

    // TrueType, 1024 units/em. Source: 16×16 SVG, stroke 1.6, round joins,
    // M2 14l1-4L11.5 1.5q1-1 2 0l1 1q1 1 0 2L6 13zM10 3l3 3
    static let pencilFont = """
    AAEAAAAKAIAAAwAgT1MvMkVXRysAAAEoAAAAYGNtYXAAHuvFAAABkAAAAFBnbHlmwh08EwAAAegAAACGaGVhZDER/C4AAACs
    AAAANmhoZWEG+wJvAAAA5AAAACRobXR4A34AAAAAAYgAAAAGbG9jYQBDAAAAAAHgAAAABm1heHAABgAnAAABCAAAACBuYW1l
    5Dj2WwAAAnAAAACrcG9zdNIQahUAAAMcAAAALQABAAAAAQAAsjb9/V8PPPUAAQQAAAAAAOdFXBUAAAAA50VcFQA9AAoDNgMC
    AAAAAwACAAAAAAAAAAEAAAOE/yQAAANAAD4ACQM3AAEAAAAAAAAAAAAAAAAAAAABAAEAAAACACUAAwAAAAAAAgAAAAAAAAAA
    AAAAAAAAAAAAAwNAAZAABQAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAPz8/PwAA
    /////wOE/yQAAAOEANwAAAAAAAAAAAAAAAAAAAAgAAADQAAAAD4AAAAAAAMAAAADAAAAHAADAAEAAAAcAAMACgAAADQABAAY
    AAAAAgACAAAAAP//AAD//wABAAAADAAAAAAAHAAAAAAAAAABAAH1iQAB9YkAAAABAAAAAABDAAAAAwA9AAoDNgMCABUAGgAk
    AAA3NzY3ATYyFxcWFAcBBgcHBi4CJyY3NwEnAQE3NjQnJyYiBwdANAIJAbomViY0Jyf+RggL0AgQDgoCA2SCAUZh/roB4jEN
    DTQOEg4wPtALCAG6Jyc0JlYm/kYJAjQCAgkNCAo5IQFGYf66ASAwDhIONA0NMQAAAAAACABmAAEAAAAAAAEAEAAAAAEAAAAA
    AAIABwAQAAEAAAAAAAQAEAAAAAEAAAAAAAYAEAAAAAMAAQQJAAEAIAAXAAMAAQQJAAIADgA3AAMAAQQJAAQAIAAXAAMAAQQJ
    AAYAIAAXUHJvbXB0RG9ja1BlbmNpbFJlZ3VsYXIAUAByAG8AbQBwAHQARABvAGMAawBQAGUAbgBjAGkAbABSAGUAZwB1AGwA
    YQByAAACAAAAAAAA/5wAPAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAECBnBlbmNpbAAAAA==
    """
}
