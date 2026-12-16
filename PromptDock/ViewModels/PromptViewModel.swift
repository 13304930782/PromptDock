import SwiftData
import SwiftUI

// A draft may outlive the category shown when the editor opened. This is local UI
// state only: retain the selected row, not a mutable model or a name-based link.
struct NewPromptCategory: Hashable {
    let id: UUID
    let rowID: PersistentIdentifier

    init(_ category: PromptCategory) {
        id = category.id
        rowID = category.persistentModelID
    }

    static func initial(named name: String, in categories: [PromptCategory]) -> Self? {
        let key = CategoryNameIdentity.normalized(name)
        let matches = categories.filter { !$0.isDeleted && CategoryNameIdentity.normalized($0.name) == key }
        return matches.count == 1 ? Self(matches[0]) : nil
    }

    func committedName(in context: ModelContext) throws -> String {
        guard !context.hasChanges else { throw CategoryValidationError.pendingChanges }
        let reader = ModelContext(context.container)
        let rows = try reader.fetch(FetchDescriptor<PromptCategory>())
        guard let row = rows.first(where: { Self($0) == self }) else { throw SelectionError() }
        let name = CategoryNameIdentity.trimmed(row.name)
        guard !name.isEmpty, Self.initial(named: name, in: rows) == self else { throw SelectionError() }
        return name
    }

    struct SelectionError: LocalizedError {
        var errorDescription: String? {
            let language = AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "") ?? .system
            return language.text(english: "That category is no longer available. Choose a category again. Your draft is still here.",
                                 chinese: "原分类已不可用，请重新选择分类。草稿已保留。")
        }
    }
}

struct PromptDraft: Equatable {
    var title: String
    var category: String
    var content: String
    var isFavorite: Bool
    var creationCategory: NewPromptCategory?

    init(
        title: String = "",
        category: String = "Teaching",
        content: String = "",
        isFavorite: Bool = false
    ) {
        self.title = title
        self.category = category
        self.content = content
        self.isFavorite = isFavorite
    }

    init(prompt: Prompt) {
        title = prompt.title
        category = prompt.category
        content = prompt.content
        isFavorite = prompt.isFavorite
    }

    var isValid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

#if !PROMPTDOCK_CLOUD_DIRECT
// A sheet owns immutable input. Neither a refreshed query nor a deleted model can change its intent.
struct PromptEditOpening {
    let id: UUID
    let rowID: PersistentIdentifier
    let draft: PromptDraft

    init(_ prompt: Prompt) {
        id = prompt.id
        rowID = prompt.persistentModelID
        draft = PromptDraft(prompt: prompt)
    }
}

enum PromptEditFailure: LocalizedError {
    case deleted, conflict

    var errorDescription: String? {
        let language = AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "") ?? .system
        switch self {
        case .deleted:
            return language.text(english: "This prompt was deleted. Copy your draft before closing.",
                                 chinese: "这条提示词已被删除。请先复制草稿再关闭。")
        case .conflict:
            return language.text(english: "This prompt changed in another window. Your draft wasn’t saved. Copy it before reopening the prompt.",
                                 chinese: "这条提示词已在其他窗口更改，草稿尚未保存。请先复制草稿，再重新打开提示词。")
        }
    }
}
#endif

enum PromptValidationError: LocalizedError {
    case missingTitle
    case missingContent

    var errorDescription: String? {
        switch self {
        case .missingTitle:
            "Enter a title for the prompt."
        case .missingContent:
            "Enter the prompt content."
        }
    }
}

enum PromptSection: Hashable, Identifiable {
    case all
    case favorites
    case category(String)

    var id: String {
        switch self {
        case .all: "library.all"
        case .favorites: "library.favorites"
        case .category(let name): "category.\(name)"
        }
    }

    var title: String {
        switch self {
        case .all: "All Prompts"
        case .favorites: "Favorites"
        case .category(let name): name
        }
    }

    var systemImage: String {
        switch self {
        case .all: "square.stack"
        case .favorites: "star"
        case .category: "folder"
        }
    }

    var localizedTitle: LocalizedStringKey {
        LocalizedStringKey(title)
    }

    static let librarySections: [PromptSection] = [.all, .favorites]
}

@MainActor
final class PromptViewModel: ObservableObject {
    @Published var selectedSection: PromptSection = .all
    @Published var selectedPromptID: UUID?
    @Published var searchText = ""

    var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
    }

    func preferredNewPromptCategory(
        from categories: [PromptCategory]
    ) -> String {
        switch selectedSection {
        case .category(let name):
            name
        case .all, .favorites:
            categories.first?.name
                ?? CategoryService.defaultCategories[0].name
        }
    }

    func filteredPrompts(
        from prompts: [Prompt],
        locale: Locale = .autoupdatingCurrent
    ) -> [Prompt] {
        let sectionPrompts: [Prompt]
        switch selectedSection {
        case .all:
            sectionPrompts = prompts
        case .favorites:
            sectionPrompts = prompts.filter(\.isFavorite)
        case .category(let name):
            let sectionKey = CategoryNameIdentity.normalized(name)
            sectionPrompts = prompts.filter {
                CategoryNameIdentity.normalized($0.category) == sectionKey
            }
        }

        guard hasSearchQuery else { return sectionPrompts }
        return PromptSearchService.results(
            in: sectionPrompts,
            query: searchText,
            locale: locale
        )
    }

    func selectedPrompt(in prompts: [Prompt]) -> Prompt? {
        guard let selectedPromptID else { return nil }
        return prompts.first { $0.id == selectedPromptID }
    }

    func reconcileSelection(
        in prompts: [Prompt],
        locale: Locale = .autoupdatingCurrent
    ) {
        let visiblePrompts = filteredPrompts(from: prompts, locale: locale)

        if let selectedPromptID,
           visiblePrompts.contains(where: { $0.id == selectedPromptID }) {
            return
        }

        selectedPromptID = visiblePrompts.first?.id
    }

    func searchResultPosition(in prompts: [Prompt]) -> String {
        guard !prompts.isEmpty else { return "0 of 0" }
        guard let selectedPromptID,
              let index = prompts.firstIndex(where: {
                  $0.id == selectedPromptID
              }) else {
            return "0 of \(prompts.count)"
        }

        return "\(index + 1) of \(prompts.count)"
    }

    func selectNextSearchResult(in prompts: [Prompt]) {
        selectSearchResult(in: prompts, offset: 1)
    }

    func selectPreviousSearchResult(in prompts: [Prompt]) {
        selectSearchResult(in: prompts, offset: -1)
    }

    @discardableResult
    func createPrompt(
        from draft: PromptDraft,
        in context: ModelContext
    ) throws -> Prompt {
        let values = try validatedValues(from: draft)
        // Non-window imports and fixtures may supply only a name. A new editor
        // always carries a choice; never fall back to the draft name if it expired.
        let category = try draft.creationCategory?.committedName(in: context) ?? values.category
        let prompt = Prompt(
            title: values.title,
            category: category,
            content: values.content,
            isFavorite: draft.isFavorite
        )

        context.insert(prompt)

        do {
            try context.save()
            return prompt
        } catch {
            context.rollback()
            throw error
        }
    }

    #if !PROMPTDOCK_CLOUD_DIRECT
    func commitEdit(_ opening: PromptEditOpening, draft: PromptDraft, in context: ModelContext) throws {
        guard !context.hasChanges else { throw CategoryValidationError.pendingChanges }
        let reader = ModelContext(context.container)
        let id = opening.id
        let descriptor = FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == id })
        guard let saved = try reader.fetch(descriptor).first, saved.persistentModelID == opening.rowID else {
            throw PromptEditFailure.deleted
        }
        // A registered model may lag another context. Don't write through a stale instance.
        let current = PromptDraft(prompt: saved)
        guard let row = try context.fetch(descriptor).first, !row.isDeleted,
              row.persistentModelID == opening.rowID, PromptDraft(prompt: row) == current else {
            throw PromptEditFailure.conflict
        }
        let input = try validatedValues(from: draft)
        let base = opening.draft
        func merge<T: Equatable>(_ key: KeyPath<PromptDraft, T>, _ proposed: T) throws -> T {
            let old = base[keyPath: key], latest = current[keyPath: key]
            if draft[keyPath: key] == old { return latest }
            guard latest == old || latest == proposed else { throw PromptEditFailure.conflict }
            return proposed
        }
        let merged = try PromptDraft(title: merge(\.title, input.title), category: merge(\.category, input.category),
                                     content: merge(\.content, input.content), isFavorite: merge(\.isFavorite, draft.isFavorite))
        let category = CategoryNameIdentity.normalized(merged.category)
        guard !category.isEmpty, try reader.fetch(FetchDescriptor<PromptCategory>()).filter({
            CategoryNameIdentity.normalized($0.name) == category
        }).count == 1 else { throw CategoryValidationError.invalidReference }
        try persistEdit(merged, to: row, in: context)
    }
    #endif

    func updatePrompt(
        _ prompt: Prompt,
        from draft: PromptDraft,
        in context: ModelContext
    ) throws {
        let values = try validatedValues(from: draft)
        let validated = PromptDraft(title: values.title, category: values.category,
                                    content: values.content, isFavorite: draft.isFavorite)
        try persistEdit(validated, to: prompt, in: context)
    }

    private func persistEdit(_ merged: PromptDraft, to row: Prompt, in context: ModelContext) throws {
        let contentChanged = row.title != merged.title || row.category != merged.category || row.content != merged.content
        guard contentChanged || row.isFavorite != merged.isFavorite else { return }
        do {
            if contentChanged {
                try Phase1Service.captureVersionIfChanged(for: row, title: merged.title, category: merged.category,
                                                          content: merged.content, in: context)
                row.title = merged.title
                row.category = merged.category
                row.content = merged.content
                row.updatedDate = .now
            }
            if row.isFavorite != merged.isFavorite { row.isFavorite = merged.isFavorite }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    func deletePrompt(
        _ prompt: Prompt,
        in context: ModelContext
    ) throws {
        guard prompt.modelContext === context, !prompt.isDeleted else { throw CocoaError(.fileNoSuchFile) }
        let deletedPromptID = prompt.id
        try Phase1Service.deletePrompt(prompt, in: context)
        if selectedPromptID == deletedPromptID { selectedPromptID = nil }
    }

    func toggleFavorite(
        for prompt: Prompt,
        in context: ModelContext
    ) throws {
        #if PROMPTDOCK_CLOUD_DIRECT
        try DailyFavorite.toggle(prompt, in: context)
        #else
        prompt.isFavorite.toggle()

        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        #endif
    }

    private func validatedValues(
        from draft: PromptDraft
    ) throws -> (title: String, category: String, content: String) {
        let title = draft.title.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !title.isEmpty else {
            throw PromptValidationError.missingTitle
        }
        guard !draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PromptValidationError.missingContent
        }

        return (
            title,
            CategoryNameIdentity.trimmed(draft.category),
            draft.content
        )
    }

    private func selectSearchResult(
        in prompts: [Prompt],
        offset: Int
    ) {
        guard !prompts.isEmpty else {
            selectedPromptID = nil
            return
        }

        let currentIndex = prompts.firstIndex(where: {
            $0.id == selectedPromptID
        }) ?? (offset > 0 ? -1 : 0)
        let nextIndex = (currentIndex + offset + prompts.count)
            % prompts.count

        selectedPromptID = prompts[nextIndex].id
    }
}
