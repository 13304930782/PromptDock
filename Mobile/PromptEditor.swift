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

    init(seed: Seed? = nil) { self.seed = seed }

    var body: some View {
        PromptForm(seed: seed, categories: categories, tags: tags)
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
    @State private var original: EditorDraft
    @State private var draft: EditorDraft
    @State private var confirmDiscard = false
    @State private var addingCategory = false
    @State private var newCategory = ""
    @State private var saveError: String?
    @ScaledMetric private var editorHeight: CGFloat = 200

    init(seed: PromptEditor.Seed?, categories: [PromptCategory], tags: [PromptTag]) {
        self.promptID = seed?.id
        self.categories = categories
        self.tags = tags
        let initial = EditorDraft(
            title: seed?.title ?? "", content: seed?.content ?? "",
            category: seed?.category ?? categories.first?.name ?? "Uncategorized",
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
                    PromptTextView(text: $draft.content)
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
        let title = CategoryNameIdentity.trimmed(draft.title)
        do {
            let prompt: Prompt?
            if let id = promptID {
                let descriptor = FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == id })
                guard let current = try context.fetch(descriptor).first else {
                    saveError = tr("这条提示词已被删除。请先复制草稿再关闭。", "This prompt was deleted. Copy your draft before closing.")
                    return
                }
                prompt = current
            } else {
                prompt = nil
            }
            let category = matchingCategory(draft.category)?.name ?? draft.category
            // Stage new metadata here, rather than committing it before the prompt.
            if !category.isEmpty && !categories.contains(where: { $0.name == category }) {
                context.insert(PromptCategory(name: category, sortOrder: (categories.last?.sortOrder ?? -1) + 1))
            }
            let item: Prompt
            if let prompt {
                try Phase1Service.captureVersionIfChanged(for: prompt, title: title, category: category, content: draft.content, in: context)
                item = prompt
                item.title = title
                item.category = category
                item.content = draft.content
                item.updatedDate = .now
            } else {
                item = Prompt(title: title, category: category, content: draft.content)
                context.insert(item)
            }
            for tag in tags {
                let selected = draft.tags.contains(tag.name)
                if selected && !tag.promptIDs.contains(item.id) { tag.promptIDs.append(item.id) }
                if !selected && tag.promptIDs.contains(item.id) { tag.promptIDs.removeAll { $0 == item.id } }
            }
            for name in draft.tags.subtracting(tags.map(\.name)) {
                context.insert(PromptTag(name: name, promptIDs: [item.id]))
            }
            try context.save()
            dismiss()
        } catch {
            context.rollback()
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
private struct PromptTextView: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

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
        init(text: Binding<String>) { _text = text }

        func textViewDidChange(_ textView: UITextView) { text = textView.text }
        @objc func insertScalar() { insert(list: false) }
        @objc func list() { insert(list: true) }

        private func insert(list: Bool) {
            guard let view else { return }
            view.unmarkText()
            let range = view.selectedRange
            guard range.location != NSNotFound else { return }
            let selected = (view.text as NSString).substring(with: range)
            let name = selected.isEmpty ? tr("名称", "name") : selected
            view.insertText("{{" + name + (list ? "[]}}" : "}}"))
            if selected.isEmpty {
                view.selectedRange = NSRange(location: range.location + 2, length: name.utf16.count)
            }
            view.scrollRangeToVisible(view.selectedRange)
        }
    }
}
