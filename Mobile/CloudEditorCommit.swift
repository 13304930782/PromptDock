import Foundation
import SwiftData

@MainActor
enum CloudEditorCommit {
    enum Failure: Error { case deleted, invalidDraft }

    struct Snapshot {
        let title: String
        let category: String
        let content: String
        let isFavorite: Bool
        let selectedTags: Set<String>

        init(title: String, category: String, content: String, isFavorite: Bool = false,
             selectedTags: Set<String> = []) {
            self.title = title
            self.category = category
            self.content = content
            self.isFavorite = isFavorite
            self.selectedTags = selectedTags
        }

        init(_ prompt: Prompt, selectedTags: Set<String> = []) {
            self.init(title: prompt.title, category: prompt.category, content: prompt.content,
                      isFavorite: prompt.isFavorite, selectedTags: selectedTags)
        }
    }

    // Only fields unchanged since the sheet opened can be replaced by the draft.
    private static func apply(_ draft: Snapshot, opening: Snapshot?, to row: Prompt,
                              in context: ModelContext) throws {
        let current = Snapshot(row)
        let base = opening ?? current
        func pick<T: Equatable>(_ field: KeyPath<Snapshot, T>) -> T {
            current[keyPath: field] == base[keyPath: field] ? draft[keyPath: field] : current[keyPath: field]
        }
        let title = pick(\.title), category = pick(\.category), content = pick(\.content)
        let favorite = pick(\.isFavorite)
        let lost = (draft.title != base.title && draft.title != title)
            || (draft.category != base.category && draft.category != category)
            || (draft.content != base.content && draft.content != content)
        if lost {
            let id = row.id
            let versions = try context.fetch(FetchDescriptor<PromptVersion>(predicate: #Predicate { $0.promptID == id }))
            if !versions.contains(where: { $0.title == draft.title && $0.category == draft.category && $0.content == draft.content }) {
                // Detached input for the version service, never inserted as a Prompt.
                let losing = Prompt(id: id, title: draft.title, category: draft.category, content: draft.content)
                try Phase1Service.captureVersionIfChanged(for: losing, title: title, category: category,
                                                          content: content, in: context)
            }
        }
        guard title != row.title || category != row.category || content != row.content || favorite != row.isFavorite else { return }
        try Phase1Service.captureVersionIfChanged(for: row, title: title, category: category, content: content, in: context)
        row.title = title
        row.category = category
        row.content = content
        row.isFavorite = favorite
        row.updatedDate = .now
    }

    // An edit that disappeared while the sheet was open must never become a create.
    private static func target(_ promptID: UUID?, in context: ModelContext) throws -> Prompt? {
        guard let id = promptID else { return nil }
        let descriptor = FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == id })
        guard let current = try context.fetch(descriptor).first else { throw Failure.deleted }
        return current
    }

    /// Save text with the platform editor's initial metadata, without presenting a sheet.
    @discardableResult
    static func save(existing: Prompt?, title: String, body: String, opening: Snapshot? = nil, in context: ModelContext) throws -> Prompt {
        #if os(macOS)
        let viewModel = PromptViewModel()
        let categories = try context.fetch(FetchDescriptor<PromptCategory>(sortBy: [
            SortDescriptor(\PromptCategory.sortOrder), SortDescriptor(\PromptCategory.createdDate)
        ]))
        let draft = PromptDraft(
            title: title, category: opening?.category ?? existing?.category ?? viewModel.preferredNewPromptCategory(from: categories),
            content: body, isFavorite: opening?.isFavorite ?? existing?.isFavorite ?? false
        )
        return try save(promptID: existing?.id, draft: draft, using: viewModel, opening: opening, in: context)
        #else
        let categories = try context.fetch(FetchDescriptor<PromptCategory>(sortBy: [SortDescriptor(\PromptCategory.sortOrder)]))
        let tags = try context.fetch(FetchDescriptor<PromptTag>(sortBy: [SortDescriptor(\PromptTag.name)]))
        let selected = Set(tags.filter { tag in existing.map { tag.promptIDs.contains($0.id) } ?? false }.map(\.name))
        return try save(
            promptID: existing?.id, title: title, body: body,
            category: opening?.category ?? existing?.category ?? categories.first?.name ?? "Uncategorized",
            selectedTags: opening?.selectedTags ?? selected, categories: categories, tags: tags, opening: opening, in: context
        )
        #endif
    }

    #if os(macOS)
    static func save(
        promptID: UUID?, draft: PromptDraft, using viewModel: PromptViewModel,
        opening: Snapshot? = nil, in context: ModelContext
    ) throws -> Prompt {
        guard let prompt = try target(promptID, in: context) else {
            return try viewModel.createPrompt(from: draft, in: context)
        }
        guard let opening else {
            try viewModel.updatePrompt(prompt, from: draft, in: context)
            return prompt
        }
        func clean(_ value: String, original: String) -> String {
            value == original ? original : value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let local = Snapshot(title: clean(draft.title, original: opening.title),
                             category: clean(draft.category, original: opening.category),
                             content: clean(draft.content, original: opening.content), isFavorite: draft.isFavorite)
        guard !CategoryNameIdentity.trimmed(local.title).isEmpty else { throw PromptValidationError.missingTitle }
        guard !CategoryNameIdentity.trimmed(local.content).isEmpty else { throw PromptValidationError.missingContent }
        do {
            try apply(local, opening: opening, to: prompt, in: context)
            try context.save()
            return prompt
        } catch {
            context.rollback()
            throw error
        }
    }
    #else
    @discardableResult
    static func save(
        promptID: UUID?, title: String, body: String, category: String, selectedTags: Set<String>,
        categories: [PromptCategory], tags: [PromptTag], opening: Snapshot? = nil, in context: ModelContext
    ) throws -> Prompt {
        let trimmedTitle = CategoryNameIdentity.trimmed(title)
        guard !trimmedTitle.isEmpty, !CategoryNameIdentity.trimmed(body).isEmpty else { throw Failure.invalidDraft }
        do {
            let prompt = try target(promptID, in: context)
            // A tag can be created or removed before the query driving the sheet refreshes.
            let tags = opening == nil ? tags : try context.fetch(FetchDescriptor<PromptTag>())
            let item: Prompt
            var selection = selectedTags
            if let prompt {
                let local = Snapshot(title: opening?.title == title ? title : trimmedTitle,
                                     category: category, content: body, isFavorite: prompt.isFavorite)
                let previousCategory = prompt.category
                try apply(local, opening: opening, to: prompt, in: context)
                item = prompt
                if let opening {
                    let current = Set(tags.filter { $0.promptIDs.contains(prompt.id) }.map(\.name))
                    selection = current.subtracting(opening.selectedTags.subtracting(selectedTags))
                        .union(selectedTags.subtracting(opening.selectedTags))
                }
                if previousCategory != item.category { stageCategory(item.category, categories: categories, in: context) }
            } else {
                item = Prompt(title: trimmedTitle, category: category, content: body)
                context.insert(item)
                stageCategory(category, categories: categories, in: context)
            }
            for tag in tags {
                let selected = selection.contains(tag.name)
                if selected && !tag.promptIDs.contains(item.id) { tag.promptIDs.append(item.id) }
                if !selected && tag.promptIDs.contains(item.id) { tag.promptIDs.removeAll { $0 == item.id } }
            }
            for name in selection.subtracting(tags.map(\.name)) {
                context.insert(PromptTag(name: name, promptIDs: [item.id]))
            }
            try context.save()
            return item
        } catch Failure.deleted {
            throw Failure.deleted
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func stageCategory(_ category: String, categories: [PromptCategory], in context: ModelContext) {
        if !category.isEmpty && !categories.contains(where: { $0.name == category }) {
            context.insert(PromptCategory(name: category, sortOrder: (categories.last?.sortOrder ?? -1) + 1))
        }
    }
    #endif
}
