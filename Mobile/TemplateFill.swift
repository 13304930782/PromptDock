import SwiftData
import SwiftUI

struct TemplateFill: View {
    @Environment(\.dismiss) private var dismiss
    @Query private var definitions: [TemplateVariableDefinition]
    @State private var fields: [Field] = []
    @FocusState private var focusedItem: UUID?

    private let title: String
    private let template: PromptTemplate
    private let onCopy: (String) -> Bool

    init(prompt: Prompt, onCopy: @escaping (String) -> Bool) {
        let promptID = prompt.id
        _definitions = Query(
            filter: #Predicate<TemplateVariableDefinition> { $0.promptID == promptID },
            sort: \TemplateVariableDefinition.order
        )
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
            Form {
                Section {
                    Text(verbatim: title).font(.headline)
                }
                ForEach($fields) { $field in
                    Section {
                        if field.variable.isRepeatable {
                            listEditor($field)
                        } else {
                            TextField(tr("输入内容", "Enter a value"), text: $field.items[0].text, axis: .vertical)
                                .accessibilityLabel(field.label)
                        }
                    } header: {
                        Text(verbatim: field.label).textCase(nil)
                    }
                }
                Section(tr("实时预览", "Live Preview")) {
                    Text(verbatim: preview)
                        .fixedSize(horizontal: false, vertical: true)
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    guard isComplete else { return }
                    if onCopy(preview) { dismiss() }
                } label: {
                    Label(tr("复制提示词", "Copy Prompt"), systemImage: "doc.on.doc")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!isComplete)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(.bar)
            }
            .onAppear(perform: loadDefaults)
        }
        .tint(.blue)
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
