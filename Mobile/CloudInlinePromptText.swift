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
            var blank = AttributedString("\u{2009}✎\u{a0}\(name)\u{2009}")
            blank.link = URL(string: "promptdock-field://fill/\(ids.count)")
            blank.foregroundColor = Color.blue
            blank.backgroundColor = Color.blue.opacity(0.11)
            blank.inlinePresentationIntent = .stronglyEmphasized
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
