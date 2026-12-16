import SwiftUI
import SwiftData

struct EditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorSchemeContrast) private var contrast

    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case title, body
    }

    private let isNew: Bool
    private let categories: [PromptCategory]
    private let onSave: (PromptDraft) throws -> Void

    @State private var initialDraft: PromptDraft
    @State private var showingDiscardConfirmation = false
    @State private var title: String
    @State private var category: String
    @State private var creationChoice: NewPromptCategory?
    @Query(sort: [SortDescriptor(\PromptCategory.sortOrder), SortDescriptor(\PromptCategory.createdDate)])
    private var liveCategories: [PromptCategory]
    @State private var content: String
    @State private var isFavorite: Bool
    @State private var errorMessage: String?

    init(prompt: Prompt?, categories: [PromptCategory], initialCategory: String = "Teaching",
         onSave: @escaping (PromptDraft) throws -> Void) {
        self.init(opening: prompt.map(PromptDraft.init(prompt:)), categories: categories,
                  initialCategory: initialCategory, initialChoice: NewPromptCategory.initial(named: initialCategory, in: categories), onSave: onSave)
    }

    init(
        opening: PromptDraft?,
        categories: [PromptCategory],
        initialCategory: String = "Teaching",
        initialChoice: NewPromptCategory? = nil,
        onSave: @escaping (PromptDraft) throws -> Void
    ) {
        isNew = opening == nil
        self.categories = categories
        self.onSave = onSave

        let draft = opening
            ?? PromptDraft(category: initialCategory)
        _initialDraft = State(initialValue: draft)
        _title = State(initialValue: draft.title)
        _category = State(initialValue: draft.category)
        _creationChoice = State(initialValue: initialChoice)
        _content = State(initialValue: draft.content)
        _isFavorite = State(initialValue: draft.isFavorite)
    }

    private var draft: PromptDraft {
        PromptDraft(
            title: title,
            category: category,
            content: content,
            isFavorite: isFavorite
        )
    }

    private var hasChanges: Bool {
        title != initialDraft.title || category != initialDraft.category
            || content != initialDraft.content || isFavorite != initialDraft.isFavorite
    }

    private var promptTemplate: PromptTemplate {
        PromptTemplate(content)
    }

    private var sheetTitle: LocalizedStringKey {
        isNew ? "New Prompt" : "Edit Prompt"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            VStack(alignment: .leading, spacing: 12) {
                                titleField
                                #if !PD_ROUND
                                metadata
                                #endif
                            }
                            // Keep the text editor scrollable independently and let the sheet
                            // scroll as well when the guide does not fit in the initial viewport.
                            contentField(height: min(290, max(200, viewport.size.height - 185)))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(24)
                    }
                }

                actions
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle(sheetTitle)
        }
        // This sheet belongs to a library window that is at least 820 points wide.
        .frame(width: 600)
        .frame(minHeight: 480, idealHeight: 560)
        .onAppear {
            if isNew {
                focusedField = .title
            }
        }
        .interactiveDismissDisabled(hasChanges)
        .alert("Discard unsaved changes?", isPresented: $showingDiscardConfirmation) {
            Button("Continue Editing", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
        .alert(
            "Unable to Save Prompt",
            isPresented: errorIsPresented
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }
    }

    private var titleField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Title")
                .font(.headline)
                .accessibilityHidden(true)

            TextField("Title", text: $title, prompt: Text(verbatim: ""))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focusedField, equals: .title)
                .accessibilityLabel("Prompt Title")
                .accessibilityIdentifier("editor-title")
        }
    }

    private func contentField(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Prompt Body", comment: "The main text field in the prompt editor.")
                .font(.headline)
                .accessibilityHidden(true)

            TextEditor(text: $content)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: height)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            focusedField == .body
                                ? Color(nsColor: .keyboardFocusIndicatorColor)
                                : Color(nsColor: contrast == .increased ? .labelColor : .separatorColor),
                            lineWidth: focusedField == .body || contrast == .increased ? 2 : 1
                        )
                        .allowsHitTesting(false)
                }
                .focused($focusedField, equals: .body)
                .accessibilityLabel("Prompt Body")
                .accessibilityIdentifier("editor-content")

            #if !PD_ROUND
            variableHelp
            #endif
        }
    }

    private var variableHelp: some View {
        let template = promptTemplate

        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Label {
                if template.hasVariables {
                    Text(
                        "\(template.fields.count) variables detected, including \(template.repeatableVariables.count) repeatable.",
                        comment: "The first number is the total number of template variables, the second is the number that are repeatable."
                    )
                } else {
                    Text(
                        "Use {{name}} for one value, or {{filename[]}} for a repeatable list with an Add button."
                    )
                }
            } icon: {
                Image(systemName: "curlybraces")
            }
            .accessibilityElement(children: .combine)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button {
                openWindow(id: "template-guide")
            } label: {
                Label(
                    "Variable Guide",
                    systemImage: "questionmark.circle"
                )
            }
            .buttonStyle(.link)
            .fixedSize()
            .help("Open the variable guide")
        }
        .font(.system(size: 12))
        .foregroundStyle(contrast == .increased ? .primary : .secondary)
    }

    private var metadata: some View {
        HStack(spacing: 12) {
            Group {
                if isNew {
                    Picker("Category", selection: newCategorySelection) {
                        if newCategorySelection.wrappedValue == nil {
                            Text(verbatim: locale.language.languageCode?.identifier == "zh" ? "请选择分类" : "Choose a category")
                                .tag(nil as NewPromptCategory?)
                        }
                        ForEach(liveCategories, id: \.persistentModelID) { row in
                            Text(BuiltInCategoryPresentation.displayName(for: row.name, locale: locale))
                                .tag(Optional(NewPromptCategory(row)))
                        }
                    }
                } else {
                    existingCategoryPicker
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 260, alignment: .leading)

            Spacer(minLength: 8)

            Toggle("Favorite", isOn: $isFavorite)
                .toggleStyle(.checkbox)
                .fixedSize()
        }
        .frame(minHeight: 32)
    }

    private var newCategorySelection: Binding<NewPromptCategory?> {
        Binding(get: {
            liveCategories.contains { NewPromptCategory($0) == creationChoice } ? creationChoice : nil
        }, set: { value in
            creationChoice = value
            if let row = liveCategories.first(where: { NewPromptCategory($0) == value }) { category = row.name }
        })
    }

    private var existingCategoryPicker: some View {
        Picker("Category", selection: $category) {
            ForEach(categoryOptions, id: \.self) { name in
                Text(BuiltInCategoryPresentation.displayName(for: name, locale: locale))
                    .tag(name)
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel", action: requestCancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("editor-cancel")
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.isValid)
                    .accessibilityIdentifier("editor-save")
            }
            .controlSize(.large)
            .padding(.horizontal, 24)
            .frame(minHeight: 56)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    errorMessage = nil
                }
            }
        )
    }

    private var categoryOptions: [String] {
        var names = categories.map(\.name)
        if !category.isEmpty,
           !names.contains(where: {
               CategoryNameIdentity.normalized($0)
                   == CategoryNameIdentity.normalized(category)
           }) {
            names.append(category)
        }
        return names.isEmpty ? ["Teaching"] : names
    }

    private func requestCancel() {
        if hasChanges {
            showingDiscardConfirmation = true
        } else {
            dismiss()
        }
    }

    private func save() {
        do {
            var draft = self.draft
            #if !PD_ROUND
            if isNew {
                guard let creationChoice else { throw NewPromptCategory.SelectionError() }
                draft.creationCategory = creationChoice
            }
            #endif
            try onSave(draft)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct EditorView_Previews: PreviewProvider {
    static var previews: some View {
        EditorView(
            opening: nil,
            categories: [
                PromptCategory(name: "Teaching", sortOrder: 0)
            ]
        ) { _ in }
    }
}
