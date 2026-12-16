import Foundation
import SwiftData

@Model
final class PromptVersion {
    @Attribute(.unique) var id: UUID
    var promptID: UUID
    var title: String
    var category: String
    var content: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        promptID: UUID,
        title: String,
        category: String,
        content: String,
        createdAt: Date = .now
    ) {
        self.id = id
        self.promptID = promptID
        self.title = title
        self.category = category
        self.content = content
        self.createdAt = createdAt
    }
}

enum PromptTagColor: String, Codable, CaseIterable, Identifiable {
    case gray, red, orange, yellow, green, blue, purple

    var id: String { rawValue }
}

@Model
final class PromptTag {
    @Attribute(.unique) var id: UUID
    var name: String
    var colorRawValue: String
    var promptIDs: [UUID]
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        color: PromptTagColor = .gray,
        promptIDs: [UUID] = [],
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.colorRawValue = color.rawValue
        self.promptIDs = promptIDs
        self.createdAt = createdAt
    }

    var color: PromptTagColor {
        get { PromptTagColor(rawValue: colorRawValue) ?? .gray }
        set { colorRawValue = newValue.rawValue }
    }
}

@Model
final class SmartCollection {
    @Attribute(.unique) var id: UUID
    var name: String
    var query: String
    var category: String?
    var tagIDs: [UUID]
    var favoriteOnly: Bool
    var updatedWithinDays: Int?
    var matchAll: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        query: String = "",
        category: String? = nil,
        tagIDs: [UUID] = [],
        favoriteOnly: Bool = false,
        updatedWithinDays: Int? = nil,
        matchAll: Bool = true,
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.query = query
        self.category = category
        self.tagIDs = tagIDs
        self.favoriteOnly = favoriteOnly
        self.updatedWithinDays = updatedWithinDays
        self.matchAll = matchAll
        self.createdAt = createdAt
    }
}

@Model
final class TemplateVariableDefinition {
    @Attribute(.unique) var id: UUID
    var promptID: UUID
    var name: String
    var label: String
    var defaultValue: String
    var order: Int
    var isRepeatable: Bool

    init(
        id: UUID = UUID(),
        promptID: UUID,
        name: String,
        label: String? = nil,
        defaultValue: String = "",
        order: Int = 0,
        isRepeatable: Bool = false
    ) {
        self.id = id
        self.promptID = promptID
        self.name = name
        self.label = label ?? name
        self.defaultValue = defaultValue
        self.order = order
        self.isRepeatable = isRepeatable
    }
}

extension PromptTag {
    /// Returns an alert message on refusal or failure. Never save or roll back another edit.
    @MainActor
    func deleteIfUnused(in context: ModelContext) -> String? {
        guard !context.hasChanges else {
            return String(localized: "Save your pending changes and try again.")
        }
        let stale = String(localized: "The library has changed or contains an invalid link. Check it before trying again.")
        guard modelContext === context, !isDeleted else { return stale }
        do {
            // The Settings queries may not yet reflect changes committed by another context.
            let reader = ModelContext(context.container)
            let tagID = id
            let rows = try reader.fetch(FetchDescriptor<PromptTag>(predicate: #Predicate { $0.id == tagID }))
            guard rows.count == 1, let row = rows.first,
                  row.persistentModelID == persistentModelID, row.name == name, row.promptIDs == promptIDs,
                  row.colorRawValue == colorRawValue, row.createdAt == createdAt else {
                return stale
            }
            let rules = try reader.fetch(FetchDescriptor<SmartCollection>())
            if let rule = rules.first(where: { $0.tagIDs.contains(tagID) }) {
                return String(localized: "The smart collection “\(rule.name)” uses this tag. Change its filter before deleting the tag.")
            }
            context.delete(self)
            try context.save()
            return nil
        } catch {
            context.rollback()
            return String(localized: "Could not delete the tag. Check your library and try again.")
        }
    }
}

@MainActor
enum Phase1Service {
    static let maximumPromptVersions = 50

    private static func checkedReader(for prompt: Prompt, in context: ModelContext) throws -> ModelContext {
        guard !context.hasChanges else { throw CategoryValidationError.pendingChanges }
        guard prompt.modelContext === context, !prompt.isDeleted else { throw CocoaError(.fileNoSuchFile) }
        let reader = ModelContext(context.container)
        let id = prompt.id
        let rows = try reader.fetch(FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == id }))
        guard rows.count == 1, let row = rows.first, row.persistentModelID == prompt.persistentModelID,
              row.title == prompt.title, row.content == prompt.content, row.category == prompt.category,
              row.updatedDate == prompt.updatedDate, row.isFavorite == prompt.isFavorite else {
            throw CategoryValidationError.invalidReference
        }
        return reader
    }

    /// These links are UUIDs, not SwiftData relationships. Do not depend on a
    /// view's filtered query (or delete a shared tag) when removing a prompt.
    static func deletePrompt(_ prompt: Prompt, in context: ModelContext) throws {
        let reader = try checkedReader(for: prompt, in: context)
        let id = prompt.id
        let versions = try context.fetch(FetchDescriptor<PromptVersion>(
            predicate: #Predicate { $0.promptID == id }))
        let variables = try context.fetch(FetchDescriptor<TemplateVariableDefinition>(
            predicate: #Predicate { $0.promptID == id }))
        let tags = try context.fetch(FetchDescriptor<PromptTag>())
        func memberships(_ rows: [PromptTag]) -> [UUID: [UUID]] {
            var links = [UUID: [UUID]]()
            for tag in rows where tag.promptIDs.contains(id) { links[tag.id] = tag.promptIDs }
            return links
        }
        guard memberships(tags) == memberships(try reader.fetch(FetchDescriptor<PromptTag>())),
              versions.allSatisfy({ $0.promptID == id }), variables.allSatisfy({ $0.promptID == id }) else {
            throw CategoryValidationError.invalidReference
        }
        for version in versions { context.delete(version) }
        for variable in variables { context.delete(variable) }
        for tag in tags where tag.promptIDs.contains(id) {
            tag.promptIDs.removeAll { $0 == id }
        }
        context.delete(prompt)
        do { try context.save() }
        catch {
            context.rollback()
            throw error
        }
    }

    static func captureVersionIfChanged(
        for prompt: Prompt,
        title: String,
        category: String,
        content: String,
        in context: ModelContext
    ) throws {
        guard prompt.title != title || prompt.category != category || prompt.content != content else {
            return
        }

        context.insert(PromptVersion(
            promptID: prompt.id,
            title: prompt.title,
            category: prompt.category,
            content: prompt.content
        ))

        let promptID = prompt.id
        let versions = try context.fetch(FetchDescriptor<PromptVersion>(
            predicate: #Predicate { $0.promptID == promptID },
            sortBy: [SortDescriptor(\PromptVersion.createdAt, order: .reverse)]
        ))
        for version in versions.dropFirst(maximumPromptVersions) {
            context.delete(version)
        }
    }

    static func restore(
        _ version: PromptVersion,
        to prompt: Prompt,
        in context: ModelContext
    ) throws {
        let reader = try checkedReader(for: prompt, in: context)
        guard version.modelContext === context, !version.isDeleted, version.promptID == prompt.id else {
            throw CategoryValidationError.invalidReference
        }
        let versionID = version.id
        let stored = try reader.fetch(FetchDescriptor<PromptVersion>(predicate: #Predicate { $0.id == versionID }))
        guard let row = stored.first, stored.count == 1, row.persistentModelID == version.persistentModelID,
              row.promptID == prompt.id, row.title == version.title, row.content == version.content else {
            throw CategoryValidationError.invalidReference
        }
        // A version stores a label, not a category ID. Restore text only; a namesake may be unrelated.
        let key = CategoryNameIdentity.normalized(prompt.category)
        let categories = try reader.fetch(FetchDescriptor<PromptCategory>())
        let matches = categories.filter { CategoryNameIdentity.normalized($0.name) == key }
        guard matches.count <= 1 else { throw CategoryValidationError.duplicateName }
        guard !key.isEmpty, !matches.isEmpty else { throw CategoryValidationError.invalidReference }
        let title = version.title, content = version.content
        do {
            try captureVersionIfChanged(for: prompt, title: title, category: prompt.category, content: content, in: context)
            prompt.title = title
            prompt.content = content
            prompt.updatedDate = .now
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    static func ensureVariableDefinitions(
        for prompt: Prompt,
        in context: ModelContext
    ) throws -> [TemplateVariableDefinition] {
        let template = PromptTemplate(prompt.content)
        let promptID = prompt.id
        let existing = try context.fetch(FetchDescriptor<TemplateVariableDefinition>(
            predicate: #Predicate { $0.promptID == promptID },
            sortBy: [SortDescriptor(\TemplateVariableDefinition.order)]
        ))
        var byName = Dictionary(uniqueKeysWithValues: existing.map { ($0.name, $0) })
        for (index, field) in template.fields.enumerated() where byName[field.name] == nil {
            let definition = TemplateVariableDefinition(
                promptID: prompt.id,
                name: field.name,
                order: index,
                isRepeatable: field.isRepeatable
            )
            context.insert(definition)
            byName[field.name] = definition
        }
        try context.save()
        return byName.values.sorted { $0.order < $1.order }
    }

    static func matches(
        _ prompt: Prompt,
        collection: SmartCollection,
        tags: [PromptTag],
        now: Date = .now
    ) -> Bool {
        var checks: [Bool] = []
        let query = collection.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            checks.append([prompt.title, prompt.category, prompt.content].joined(separator: " ")
                .localizedCaseInsensitiveContains(query))
        }
        if let category = collection.category, !category.isEmpty {
            checks.append(CategoryNameIdentity.normalized(prompt.category) == CategoryNameIdentity.normalized(category))
        }
        if collection.favoriteOnly { checks.append(prompt.isFavorite) }
        if let days = collection.updatedWithinDays {
            checks.append(prompt.updatedDate >= now.addingTimeInterval(-Double(days) * 86_400))
        }
        if !collection.tagIDs.isEmpty {
            let promptTagIDs = Set(tags.filter { $0.promptIDs.contains(prompt.id) }.map(\PromptTag.id))
            let matched = collection.tagIDs.filter(promptTagIDs.contains).count
            checks.append(collection.matchAll ? matched == collection.tagIDs.count : matched > 0)
        }
        return checks.isEmpty || (collection.matchAll ? checks.allSatisfy { $0 } : checks.contains(true))
    }
}
