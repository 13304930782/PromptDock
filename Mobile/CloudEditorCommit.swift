import Foundation
import SwiftData

@MainActor
enum CloudEditorCommit {
    enum Failure: Error { case deleted, invalidDraft }

    // An edit that disappeared while the sheet was open must never become a create.
    private static func target(_ promptID: UUID?, in context: ModelContext) throws -> Prompt? {
        guard let id = promptID else { return nil }
        let descriptor = FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == id })
        guard let current = try context.fetch(descriptor).first else { throw Failure.deleted }
        return current
    }

    /// Save text with the platform editor's initial metadata, without presenting a sheet.
    @discardableResult
    static func save(existing: Prompt?, title: String, body: String, in context: ModelContext) throws -> Prompt {
        #if os(macOS)
        let viewModel = PromptViewModel()
        let categories = try context.fetch(FetchDescriptor<PromptCategory>(sortBy: [
            SortDescriptor(\PromptCategory.sortOrder), SortDescriptor(\PromptCategory.createdDate)
        ]))
        let draft = PromptDraft(
            title: title, category: existing?.category ?? viewModel.preferredNewPromptCategory(from: categories),
            content: body, isFavorite: existing?.isFavorite ?? false
        )
        return try save(promptID: existing?.id, draft: draft, using: viewModel, in: context)
        #else
        let categories = try context.fetch(FetchDescriptor<PromptCategory>(sortBy: [SortDescriptor(\PromptCategory.sortOrder)]))
        let tags = try context.fetch(FetchDescriptor<PromptTag>(sortBy: [SortDescriptor(\PromptTag.name)]))
        let selected = Set(tags.filter { tag in existing.map { tag.promptIDs.contains($0.id) } ?? false }.map(\.name))
        return try save(
            promptID: existing?.id, title: title, body: body,
            category: existing?.category ?? categories.first?.name ?? "Uncategorized",
            selectedTags: selected, categories: categories, tags: tags, in: context
        )
        #endif
    }

    #if os(macOS)
    static func save(
        promptID: UUID?, draft: PromptDraft, using viewModel: PromptViewModel, in context: ModelContext
    ) throws -> Prompt {
        guard let prompt = try target(promptID, in: context) else {
            return try viewModel.createPrompt(from: draft, in: context)
        }
        try viewModel.updatePrompt(prompt, from: draft, in: context)
        return prompt
    }
    #else
    @discardableResult
    static func save(
        promptID: UUID?, title: String, body: String, category: String, selectedTags: Set<String>,
        categories: [PromptCategory], tags: [PromptTag], in context: ModelContext
    ) throws -> Prompt {
        let title = CategoryNameIdentity.trimmed(title)
        guard !title.isEmpty, !CategoryNameIdentity.trimmed(body).isEmpty else { throw Failure.invalidDraft }
        do {
            let prompt = try target(promptID, in: context)
            // Stage new metadata here, rather than committing it before the prompt.
            if !category.isEmpty && !categories.contains(where: { $0.name == category }) {
                context.insert(PromptCategory(name: category, sortOrder: (categories.last?.sortOrder ?? -1) + 1))
            }
            let item: Prompt
            if let prompt {
                try Phase1Service.captureVersionIfChanged(for: prompt, title: title, category: category, content: body, in: context)
                item = prompt
                item.title = title
                item.category = category
                item.content = body
                item.updatedDate = .now
            } else {
                item = Prompt(title: title, category: category, content: body)
                context.insert(item)
            }
            for tag in tags {
                let selected = selectedTags.contains(tag.name)
                if selected && !tag.promptIDs.contains(item.id) { tag.promptIDs.append(item.id) }
                if !selected && tag.promptIDs.contains(item.id) { tag.promptIDs.removeAll { $0 == item.id } }
            }
            for name in selectedTags.subtracting(tags.map(\.name)) {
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
    #endif
}
