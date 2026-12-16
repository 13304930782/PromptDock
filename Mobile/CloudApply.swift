import Foundation
import SwiftData

@MainActor
enum CloudApply {
    private enum ApplyError: Error {
        case duplicateLocalID, invalidReference, invalidVariable
    }

    /// The input is the entire merged library, not a delta. The caller owns safety backups.
    static func apply(_ library: PromptDockBackup, to context: ModelContext) throws {
        try validate(library)
        do {
            try reconcile(library.categories, in: context, id: \.id, modelID: \PromptCategory.id, make: {
                PromptCategory(id: $0.id, name: $0.name, sortOrder: $0.sortOrder)
            }) { model, row in
                if model.name != row.name { model.name = row.name }
                if model.systemImage != row.systemImage { model.systemImage = row.systemImage }
                if model.sortOrder != row.sortOrder { model.sortOrder = row.sortOrder }
                if model.createdDate != row.createdDate { model.createdDate = row.createdDate }
                if model.isBuiltIn != row.isBuiltIn { model.isBuiltIn = row.isBuiltIn }
                if model.iconKindRawValue != row.iconKind.rawValue { model.iconKind = row.iconKind }
                if model.iconEmoji != row.iconEmoji { model.iconEmoji = row.iconEmoji }
                if model.iconImageData != row.iconImageData { model.iconImageData = row.iconImageData }
            }
            try reconcile(library.prompts, in: context, id: \.id, modelID: \Prompt.id, make: {
                Prompt(id: $0.id, title: $0.title, category: $0.category, content: $0.content)
            }) { model, row in
                if model.title != row.title { model.title = row.title }
                if model.category != row.category { model.category = row.category }
                if model.content != row.content { model.content = row.content }
                if model.createdDate != row.createdDate { model.createdDate = row.createdDate }
                if model.updatedDate != row.updatedDate { model.updatedDate = row.updatedDate }
                if model.isFavorite != row.isFavorite { model.isFavorite = row.isFavorite }
            }
            try reconcile(library.versions, in: context, id: \.id, modelID: \PromptVersion.id, make: {
                PromptVersion(id: $0.id, promptID: $0.promptID, title: $0.title, category: $0.category, content: $0.content)
            }) { model, row in
                if model.promptID != row.promptID { model.promptID = row.promptID }
                if model.title != row.title { model.title = row.title }
                if model.category != row.category { model.category = row.category }
                if model.content != row.content { model.content = row.content }
                if model.createdAt != row.createdAt { model.createdAt = row.createdAt }
            }
            try reconcile(library.tags, in: context, id: \.id, modelID: \PromptTag.id, make: {
                PromptTag(id: $0.id, name: $0.name)
            }) { model, row in
                if model.name != row.name { model.name = row.name }
                if model.colorRawValue != row.color.rawValue { model.color = row.color }
                if model.promptIDs != row.promptIDs { model.promptIDs = row.promptIDs }
                if model.createdAt != row.createdAt { model.createdAt = row.createdAt }
            }
            try reconcile(library.smartCollections, in: context, id: \.id, modelID: \SmartCollection.id, make: {
                SmartCollection(id: $0.id, name: $0.name)
            }) { model, row in
                if model.name != row.name { model.name = row.name }
                if model.query != row.query { model.query = row.query }
                if model.category != row.category { model.category = row.category }
                if model.tagIDs != row.tagIDs { model.tagIDs = row.tagIDs }
                if model.favoriteOnly != row.favoriteOnly { model.favoriteOnly = row.favoriteOnly }
                if model.updatedWithinDays != row.updatedWithinDays { model.updatedWithinDays = row.updatedWithinDays }
                if model.matchAll != row.matchAll { model.matchAll = row.matchAll }
                if model.createdAt != row.createdAt { model.createdAt = row.createdAt }
            }
            try reconcile(library.variableDefinitions, in: context, id: \.id, modelID: \TemplateVariableDefinition.id, make: {
                TemplateVariableDefinition(id: $0.id, promptID: $0.promptID, name: $0.name)
            }) { model, row in
                if model.promptID != row.promptID { model.promptID = row.promptID }
                if model.name != row.name { model.name = row.name }
                if model.label != row.label { model.label = row.label }
                if model.defaultValue != row.defaultValue { model.defaultValue = row.defaultValue }
                if model.order != row.order { model.order = row.order }
                if model.isRepeatable != row.isRepeatable { model.isRepeatable = row.isRepeatable }
            }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func reconcile<Row, Model: PersistentModel>(
        _ rows: [Row], in context: ModelContext,
        id: KeyPath<Row, UUID>, modelID: KeyPath<Model, UUID>,
        make: (Row) -> Model, update: (Model, Row) -> Void
    ) throws {
        var remaining: [UUID: Model] = [:]
        for model in try context.fetch(FetchDescriptor<Model>()) {
            guard remaining.updateValue(model, forKey: model[keyPath: modelID]) == nil else {
                throw ApplyError.duplicateLocalID
            }
        }
        for row in rows {
            if let model = remaining.removeValue(forKey: row[keyPath: id]) {
                update(model, row)
            } else {
                let model = make(row)
                update(model, row)
                context.insert(model)
            }
        }
        for model in remaining.values { context.delete(model) }
    }

    private static func validate(_ library: PromptDockBackup) throws {
        // Checks UUID uniqueness within every table and normalized category names.
        try BackupService.validate(library)
        guard library.categories.allSatisfy({ $0.sortOrder <= Int.max / 2 }) else {
            throw BackupError.invalidCategory
        }
        let categories = Set(library.categories.map { CategoryNameIdentity.normalized($0.name) })
        let prompts = Set(library.prompts.map(\.id))
        let tags = Set(library.tags.map(\.id))
        // A version's category is historical and may no longer exist.
        guard library.prompts.allSatisfy({ categories.contains(CategoryNameIdentity.normalized($0.category)) }),
              library.versions.allSatisfy({ prompts.contains($0.promptID) }) else {
            throw ApplyError.invalidReference
        }
        for tag in library.tags {
            let ids = Set(tag.promptIDs)
            guard ids.count == tag.promptIDs.count, ids.isSubset(of: prompts) else {
                throw ApplyError.invalidReference
            }
        }
        for collection in library.smartCollections {
            let ids = Set(collection.tagIDs)
            guard ids.count == collection.tagIDs.count, ids.isSubset(of: tags) else {
                throw ApplyError.invalidReference
            }
            if let name = collection.category, !name.isEmpty, !categories.contains(CategoryNameIdentity.normalized(name)) {
                throw ApplyError.invalidReference
            }
        }
        var names: [UUID: Set<String>] = [:]
        for variable in library.variableDefinitions {
            guard prompts.contains(variable.promptID), !CategoryNameIdentity.trimmed(variable.name).isEmpty,
                  names[variable.promptID, default: []].insert(variable.name).inserted else {
                throw ApplyError.invalidVariable
            }
        }
    }
}
