import SwiftUI
import SwiftData
import UIKit

struct PromptEditor: View {
    struct Seed: Identifiable {
        let id: UUID
        let title: String
        let content: String
        let category: String

        init(_ prompt: Prompt) {
            id = prompt.id
            title = prompt.title
            content = prompt.content
            category = prompt.category
        }
    }

    let seed: Seed?
    @Query(sort: \PromptCategory.sortOrder) private var categories: [PromptCategory]
    @Query(sort: \PromptTag.name) private var tags: [PromptTag]

    private let initialCategory: String?
    private let onCreated: ((UUID) -> Void)?

    init(seed: Seed? = nil, initialCategory: String? = nil, onCreated: ((UUID) -> Void)? = nil) {
        self.seed = seed
        self.initialCategory = initialCategory
        self.onCreated = onCreated
    }

    var body: some View {
        PromptForm(seed: seed, categories: categories, tags: tags, initialCategory: initialCategory, onCreated: onCreated)
    }
}

private struct EditorDraft: Equatable {
    var title: String
    var content: String
    var category: String
    var tags: Set<String>

    var valid: Bool {
        !CategoryNameIdentity.trimmed(title).isEmpty && !CategoryNameIdentity.trimmed(content).isEmpty
    }
}

private struct PromptForm: View {
    let promptID: UUID?
    let categories: [PromptCategory]
    let tags: [PromptTag]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    #if PD_ROUND
    @Environment(\.sampleSave) private var sampleSave
    #endif
    @State private var original: EditorDraft
    @State private var draft: EditorDraft
    @State private var confirmDiscard = false
    @State private var addingCategory = false
    @State private var newCategory = ""
    @State private var invalidVariable = false
    @State private var saveError: String?
    @ScaledMetric private var editorHeight: CGFloat = 200

    private let onCreated: ((UUID) -> Void)?

    init(seed: PromptEditor.Seed?, categories: [PromptCategory], tags: [PromptTag],
         initialCategory: String?, onCreated: ((UUID) -> Void)?) {
        self.onCreated = onCreated
        self.promptID = seed?.id
        self.categories = categories
        self.tags = tags
        let initial = EditorDraft(
            title: seed?.title ?? "", content: seed?.content ?? "",
            category: seed?.category ?? initialCategory ?? categories.first?.name ?? "Uncategorized",
            tags: Set(tags.filter { tag in seed.map { tag.promptIDs.contains($0.id) } ?? false }.map(\.name))
        )
        _original = State(initialValue: initial)
        _draft = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(tr("标题", "Title"), text: $draft.title, axis: .vertical)
                        .font(.headline)
                    PromptTextView(text: $draft.content) { invalidVariable = true }
                        .alert(tr("无法插入变量", "Can’t Insert Variable"), isPresented: $invalidVariable) {
                            Button(tr("好", "OK"), role: .cancel) {}
                        } message: {
                            Text(tr("请选择完整的占位符或不含花括号的单行非空名称。", "Select a whole placeholder or a nonblank single-line name without braces."))
                        }
                        .frame(height: editorHeight)
                        .overlay(alignment: .topLeading) {
                            if draft.content.isEmpty {
                                Text(tr("输入提示词正文", "Enter your prompt"))
                                    .foregroundStyle(Color(uiColor: .placeholderText))
                                    .padding(.top, 8).allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                } footer: {
                    if !draft.valid {
                        Text(tr("标题和正文不能为空。", "Title and prompt text are required."))
                    }
                }
                #if !PD_ROUND
                Section {
                    categoryMenu
                    NavigationLink {
                        TagSelection(tags: tags.map(\.name), selected: $draft.tags)
                    } label: {
                        LabeledContent {
                            Text(draft.tags.isEmpty ? tr("无", "None") : draft.tags.sorted().joined(separator: ", "))
                                .multilineTextAlignment(.trailing)
                        } label: {
                            Label(tr("标签", "Tags"), systemImage: "tag")
                        }
                    }
                }
                #endif
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(promptID == nil ? tr("新建提示词", "New Prompt") : tr("编辑提示词", "Edit Prompt"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("取消", "Cancel")) {
                        if draft == original { dismiss() } else { confirmDiscard = true }
                    }
                    .confirmationDialog(tr("放弃未保存的更改？", "Discard unsaved changes?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button(tr("放弃更改", "Discard Changes"), role: .destructive) { dismiss() }
                        Button(tr("继续编辑", "Keep Editing"), role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("保存", "Save"), action: save).disabled(!draft.valid)
                }
            }
            .alert(tr("无法保存", "Couldn’t Save"), isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button(tr("好", "OK"), role: .cancel) {}
            } message: { Text(saveError ?? "") }
        }
        .interactiveDismissDisabled(draft != original)
    }

    private var categoryMenu: some View {
        Menu {
            Picker(tr("分类", "Category"), selection: $draft.category) {
                ForEach(categories) { category in
                    Text(categoryName(category.name)).tag(category.name)
                }
                if !categories.contains(where: { $0.name == draft.category }) {
                    Text(categoryName(draft.category)).tag(draft.category)
                }
            }
            Button(tr("新建分类", "New Category"), systemImage: "plus") {
                newCategory = ""
                addingCategory = true
            }
        } label: {
            LabeledContent {
                HStack {
                    Text(categoryName(draft.category))
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            } label: {
                Label(tr("分类", "Category"), systemImage: "folder").foregroundStyle(.primary)
            }
        }
        .alert(tr("新建分类", "New Category"), isPresented: $addingCategory) {
            TextField(tr("分类名称", "Category name"), text: $newCategory)
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("选择", "Select")) {
                let name = CategoryNameIdentity.trimmed(newCategory)
                guard !name.isEmpty else { return }
                draft.category = matchingCategory(name)?.name ?? name
            }
        } message: { Text(tr("同名分类将直接选中。", "An existing category with this name will be selected.")) }
    }

    private func matchingCategory(_ name: String) -> PromptCategory? {
        let key = CategoryNameIdentity.normalized(name)
        return categories.first {
            CategoryNameIdentity.normalized($0.name) == key || CategoryNameIdentity.normalized(categoryName($0.name)) == key
        }
    }

    private func save() {
        guard draft.valid else { return }
        do {
            #if PD_ROUND
            guard let sampleSave else { throw CloudEditorCommit.Failure.invalidDraft }
            try sampleSave(promptID, draft.title, draft.content)
            #else
            let saved = try CloudEditorCommit.save(
                promptID: promptID, title: draft.title, body: draft.content,
                category: original.category == draft.category ? draft.category : (matchingCategory(draft.category)?.name ?? draft.category),
                selectedTags: draft.tags, categories: categories, tags: tags,
                opening: CloudEditorCommit.Snapshot(title: original.title, category: original.category,
                                                    content: original.content, selectedTags: original.tags),
                in: context
            )
            if promptID == nil { onCreated?(saved.id) }
            #if !(DEBUG && PD_SIX_DEMO)
            if promptID == nil { LibraryBackups.shared.noteUserCreatedPrompt() }
            #endif
            #endif
            dismiss()
        } catch CloudEditorCommit.Failure.deleted {
            saveError = tr("这条提示词已被删除。请先复制草稿再关闭。", "This prompt was deleted. Copy your draft before closing.")
        } catch {
            saveError = error.localizedDescription
        }
    }
}

private struct TagSelection: View {
    let tags: [String]
    @Binding var selected: Set<String>
    @State private var added: [String] = []
    @State private var entry = ""

    private var choices: [String] {
        let staged = selected.subtracting(tags).union(added)
        return staged.sorted() + tags
    }

    var body: some View {
        List {
            HStack {
                TextField(tr("新标签", "New tag"), text: $entry).submitLabel(.done).onSubmit(add)
                Button(tr("添加", "Add"), action: add)
                    .buttonStyle(.borderless).disabled(CategoryNameIdentity.trimmed(entry).isEmpty)
            }
            ForEach(choices, id: \.self) { name in
                Button {
                    if !selected.insert(name).inserted { selected.remove(name) }
                } label: {
                    HStack {
                        Text(name).foregroundStyle(.primary)
                        Spacer()
                        if selected.contains(name) { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityAddTraits(selected.contains(name) ? .isSelected : [])
            }
        }
        .navigationTitle(tr("标签", "Tags"))
    }

    private func add() {
        let name = CategoryNameIdentity.trimmed(entry)
        guard !name.isEmpty else { return }
        let existing = choices.first { CategoryNameIdentity.normalized($0) == CategoryNameIdentity.normalized(name) }
        if existing == nil { added.insert(name, at: 0) }
        selected.insert(existing ?? name)
        entry = ""
    }
}

// UITextView exposes the actual selection and input accessory on iOS 17.
struct PromptTextView: UIViewRepresentable {
    @Binding var text: String

    let onInvalidSelection: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onInvalidSelection: onInvalidSelection) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.backgroundColor = .clear
        view.accessibilityLabel = tr("提示词正文", "Prompt text")
        view.delegate = context.coordinator
        let bar = UIToolbar()
        let variable = UIBarButtonItem(title: tr("插入变量", "Variable"), style: .plain, target: context.coordinator, action: #selector(Coordinator.insertScalar))
        let list = UIBarButtonItem(title: tr("插入列表", "List"), style: .plain, target: context.coordinator, action: #selector(Coordinator.list))
        let done = UIBarButtonItem(barButtonSystemItem: .done, target: view, action: #selector(UIResponder.resignFirstResponder))
        bar.items = [variable, .fixedSpace(18), list, .flexibleSpace(), done]
        bar.sizeToFit()
        view.inputAccessoryView = bar
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text && view.markedTextRange == nil { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var text: String
        weak var view: UITextView?
        let onInvalidSelection: () -> Void

        init(text: Binding<String>, onInvalidSelection: @escaping () -> Void) {
            _text = text
            self.onInvalidSelection = onInvalidSelection
        }

        func textViewDidChange(_ textView: UITextView) { text = textView.text }
        @objc func insertScalar() { insert(list: false) }
        @objc func list() { insert(list: true) }

        private func insert(list: Bool) {
            guard let view else { return }
            view.unmarkText()
            let range = view.selectedRange
            guard range.location != NSNotFound else { return }
            let source = view.text as NSString
            let selected = source.substring(with: range)
            guard selected.rangeOfCharacter(from: .newlines) == nil else { return onInvalidSelection() }

            var name = range.length == 0 ? tr("名称", "name") : selected.trimmingCharacters(in: .whitespaces)
            for match in PromptTemplate.matches(in: view.text) {
                // A caret strictly inside a token is also a partial edit.
                guard range.location < NSMaxRange(match.range), NSMaxRange(range) > match.range.location else { continue }
                guard range == match.range else { return onInvalidSelection() }
                name = match.variable.name
            }

            // Validate in context: even a valid token is literal after an escape.
            let replacement = "{{" + name + (list ? "[]}}" : "}}")
            let candidate = source.replacingCharacters(in: range, with: replacement)
            let target = NSRange(location: range.location, length: replacement.utf16.count)
            let field = PromptTemplateVariable(name: name, kind: list ? .list : .value)
            guard PromptTemplate.matches(in: candidate).contains(where: { $0.range == target && $0.variable == field }) else {
                return onInvalidSelection()
            }
            view.insertText(replacement)
            if range.length == 0 {
                view.selectedRange = NSRange(location: range.location + 2, length: name.utf16.count)
            }
            view.scrollRangeToVisible(view.selectedRange)
        }
    }
}
