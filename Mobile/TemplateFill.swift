import SwiftData
import SwiftUI
import UIKit

struct TemplateFill: View {
    @Environment(\.dismiss) private var dismiss
    @Query private var definitions: [TemplateVariableDefinition]
    @State private var fields: [Field] = []
    @FocusState private var focusedItem: UUID?
    @State private var keyboardVisible = false
    private var compactEntry: Bool {
        (keyboardVisible || focusedItem != nil) && fields.count <= 2 &&
            fields.allSatisfy { !$0.variable.isRepeatable }
    }

    private let initialFieldID: String?
    @State private var requestedItem: UUID?
    private let title: String
    private let template: PromptTemplate
    private let onCopy: (String) -> Bool

    init(prompt: Prompt, initialFieldID: String? = nil, onCopy: @escaping (String) -> Bool) {
        let promptID = prompt.id
        _definitions = Query(
            filter: #Predicate<TemplateVariableDefinition> { $0.promptID == promptID },
            sort: \TemplateVariableDefinition.order
        )
        self.initialFieldID = initialFieldID
        title = prompt.title
        template = PromptTemplate(prompt.content)
        self.onCopy = onCopy
    }

    private struct Item: Identifiable {
        let id = UUID()
        var text: String = ""
    }

    private struct Field: Identifiable {
        let variable: PromptTemplateVariable
        let label: String
        var items: [Item]
        var id: String { variable.id }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    if !compactEntry {
                        Section { Text(verbatim: title).font(.headline) }
                    }
                    ForEach($fields) { $field in
                        Section {
                            if field.variable.isRepeatable {
                                listEditor($field)
                            } else {
                                TextField(tr("输入内容", "Enter a value"), text: $field.items[0].text, axis: .vertical)
                                    .focused($focusedItem, equals: field.items[0].id)
                                    .accessibilityLabel(field.label)
                                    .id(field.items[0].id)
                                    .onChange(of: requestedItem, initial: true) { _, _ in
                                        focusIfRequested(field.items[0].id)
                                    }
                            }
                        } header: {
                            Text(verbatim: field.label).textCase(nil)
                        }
                    }
                    Section(tr("实时预览", "Live Preview")) {
                        InlinePromptText(content: template.source, values: values, lists: lists, separator: tr("、", ", ")) { fieldID in
                            requestFocus(fieldID, using: proxy)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .listSectionSpacing(compactEntry ? .compact : .default)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    keyboardVisible = true
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    keyboardVisible = false
                }
                .onChange(of: fields.isEmpty) { _, empty in
                    if !empty, let initialFieldID { requestFocus(initialFieldID, using: proxy) }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(tr("填写变量", "Fill Variables"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("取消", "Cancel")) { dismiss() }
                }
            }
            .promptBottomBar {
                PromptBottomAction {
                    guard isComplete else { return }
                    if onCopy(preview) { dismiss() }
                }
                .disabled(!isComplete)
            }
            .onAppear(perform: loadDefaults)
        }
        .tint(.blue)
    }

    private func requestFocus(_ fieldID: String, using proxy: ScrollViewProxy) {
        guard let target = fields.first(where: { $0.id == fieldID })?.items.first else { return }
        requestedItem = target.id
        proxy.scrollTo(target.id, anchor: .center)
    }

    // A Form creates distant rows lazily. Focus once the requested input is mounted.
    private func focusIfRequested(_ item: UUID) {
        guard requestedItem == item else { return }
        requestedItem = nil
        focusedItem = item
    }

    private func loadDefaults() {
        guard fields.isEmpty else { return }
        fields = template.fields.map { variable in
            let definition = definitions.first {
                $0.name == variable.name && $0.isRepeatable == variable.isRepeatable
            }
            let label = definition?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Field(
                variable: variable,
                label: label.isEmpty ? variable.name : label,
                items: [Item(text: definition?.defaultValue ?? "")]
            )
        }
    }

    @ViewBuilder
    private func listEditor(_ field: Binding<Field>) -> some View {
        let items = field.wrappedValue.items
        let name = field.wrappedValue.label
        let limit = PromptTemplate.maximumRepeatableValueCount
        ForEach(field.items) { $item in
            let number = (items.firstIndex { $0.id == item.id } ?? 0) + 1
            let placeholder = tr("第 \(number) 项", "Item \(number)")
            HStack {
                TextField(placeholder, text: $item.text, axis: .vertical)
                    .focused($focusedItem, equals: item.id)
                    .accessibilityLabel("\(name), \(placeholder)")
                if items.count > 1 {
                    Button(role: .destructive) {
                        let id = item.id
                        guard field.wrappedValue.items.count > 1 else { return }
                        field.wrappedValue.items.removeAll { $0.id == id }
                    } label: {
                        Image(systemName: "minus.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(tr("移除\(name)第 \(number) 项", "Remove item \(number) from \(name)"))
                }
            }
            .id(item.id)
            .onChange(of: requestedItem, initial: true) { _, _ in focusIfRequested(item.id) }
        }
        Button {
            guard field.wrappedValue.items.count < limit else { return }
            let item = Item()
            field.wrappedValue.items.append(item)
            focusedItem = item.id
        } label: {
            HStack {
                Label(tr("添加一项", "Add Item"), systemImage: "plus.circle")
                Spacer()
                Text("\(items.count) / \(limit)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(items.count >= limit)
    }

    private var values: [String: String] {
        Dictionary(uniqueKeysWithValues: fields.filter { !$0.variable.isRepeatable }.map {
            ($0.variable.name, $0.items[0].text)
        })
    }

    private var lists: [String: [String]] {
        Dictionary(uniqueKeysWithValues: fields.filter { $0.variable.isRepeatable }.map {
            ($0.variable.name, $0.items.map(\.text))
        })
    }

    private var isComplete: Bool {
        template.hasVariables && template.unresolvedFields(values: values, repeatableValues: lists).isEmpty
    }

    private var preview: String {
        func filled(_ value: String) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return template.render(
            values: values.filter { filled($0.value) },
            repeatableValues: lists.mapValues { $0.filter(filled) }.filter { !$0.value.isEmpty },
            listSeparator: tr("、", ", ")
        )
    }
}
