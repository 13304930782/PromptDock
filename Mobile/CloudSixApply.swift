#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Foundation
import SwiftData

@MainActor
enum SixApply {
    private enum Table: String { case category, prompt, version, tag, collection, variable }
    private enum ApplyError: Error { case invalidKey, mismatchedID, duplicateLocalID }
    private typealias Changes = [UUID: LegacyProjection.Row]
    private typealias Backup = PromptDockBackup

    /// The caller owns the transaction, including rollback if staging or validation fails.
    static func stage(_ changes: LegacyProjection.Records, in context: ModelContext) throws {
        var grouped: [Table: Changes] = [:]
        for (key, row) in changes {
            let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let table = Table(rawValue: String(parts[0])),
                  let id = UUID(uuidString: String(parts[1])), parts[1] == id.uuidString else {
                throw ApplyError.invalidKey
            }
            grouped[table, default: [:]][id] = row
        }

        try apply(grouped[.category], in: context, id: \Backup.CategoryRecord.id, modelID: \PromptCategory.id, make: {
            PromptCategory(id: $0.id, name: $0.name, sortOrder: $0.sortOrder)
        }) { model, row in
            model.name = row.name
            model.systemImage = row.systemImage
            model.sortOrder = row.sortOrder
            model.createdDate = row.createdDate
            model.isBuiltIn = row.isBuiltIn
            model.iconKind = row.iconKind
            model.iconEmoji = row.iconEmoji
            model.iconImageData = row.iconImageData
        }
        try apply(grouped[.prompt], in: context, id: \Backup.PromptRecord.id, modelID: \Prompt.id, make: {
            Prompt(id: $0.id, title: $0.title, category: $0.category, content: $0.content)
        }) { model, row in
            model.title = row.title
            model.category = row.category
            model.content = row.content
            model.createdDate = row.createdDate
            model.updatedDate = row.updatedDate
            model.isFavorite = row.isFavorite
        }
        try apply(grouped[.version], in: context, id: \Backup.VersionRecord.id, modelID: \PromptVersion.id, make: {
            PromptVersion(id: $0.id, promptID: $0.promptID, title: $0.title, category: $0.category, content: $0.content)
        }) { model, row in
            model.promptID = row.promptID
            model.title = row.title
            model.category = row.category
            model.content = row.content
            model.createdAt = row.createdAt
        }
        try apply(grouped[.tag], in: context, id: \Backup.TagRecord.id, modelID: \PromptTag.id, make: {
            PromptTag(id: $0.id, name: $0.name)
        }) { model, row in
            model.name = row.name
            model.color = row.color
            model.promptIDs = row.promptIDs
            model.createdAt = row.createdAt
        }
        try apply(grouped[.collection], in: context, id: \Backup.SmartCollectionRecord.id, modelID: \SmartCollection.id, make: {
            SmartCollection(id: $0.id, name: $0.name)
        }) { model, row in
            model.name = row.name
            model.query = row.query
            model.category = row.category
            model.tagIDs = row.tagIDs
            model.favoriteOnly = row.favoriteOnly
            model.updatedWithinDays = row.updatedWithinDays
            model.matchAll = row.matchAll
            model.createdAt = row.createdAt
        }
        try apply(grouped[.variable], in: context, id: \Backup.VariableDefinitionRecord.id, modelID: \TemplateVariableDefinition.id, make: {
            TemplateVariableDefinition(id: $0.id, promptID: $0.promptID, name: $0.name)
        }) { model, row in
            // Never import a wire default. New variables start empty; existing ones keep their value.
            model.promptID = row.promptID
            model.name = row.name
            model.label = row.label
            model.order = row.order
            model.isRepeatable = row.isRepeatable
        }

        // Validate references across the pending batch and unchanged rows. The materialized
        // snapshot is for validation only; it is never written back to SwiftData.
        let pending = try BackupService.makeBackup(in: context)
        _ = try CloudLibrary(library: pending).materialized(over: pending)
    }

    #if DEBUG
    /// Backfill only missing values from the old device-local store, never from cloud rows.
    static func restoreDefaults(_ defaults: [UUID: String], in context: ModelContext) throws {
        guard !defaults.isEmpty else { return }
        for model in try context.fetch(FetchDescriptor<TemplateVariableDefinition>()) {
            if model.defaultValue.isEmpty, let value = defaults[model.id], !value.isEmpty {
                model.defaultValue = value
            }
        }
    }
    #endif

    private static func apply<Row: Decodable, Model: PersistentModel>(
        _ changes: Changes?, in context: ModelContext,
        id: KeyPath<Row, UUID>, modelID: KeyPath<Model, UUID>,
        make: (Row) -> Model, update: (Model, Row) -> Void
    ) throws {
        guard let changes else { return }
        var existing: [UUID: Model] = [:]
        for model in try context.fetch(FetchDescriptor<Model>()) {
            let key = model[keyPath: modelID]
            guard existing.updateValue(model, forKey: key) == nil else { throw ApplyError.duplicateLocalID }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        for (key, change) in changes {
            switch change {
            case .tombstone:
                if let model = existing[key] { context.delete(model) }
            case .live(let payload):
                let row = try decoder.decode(Row.self, from: payload)
                guard row[keyPath: id] == key else { throw ApplyError.mismatchedID }
                if let model = existing[key] {
                    update(model, row)
                } else {
                    let model = make(row)
                    update(model, row)
                    context.insert(model)
                }
            }
        }
    }
}
#endif
