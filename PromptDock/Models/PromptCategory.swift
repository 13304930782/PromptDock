import Foundation
import SwiftData
import SwiftUI

enum CategoryIconKind: String, Codable, CaseIterable {
    case sfSymbol
    case emoji
    case localImage
}

struct CategoryIconDraft {
    var kind: CategoryIconKind
    var emoji: String?
    var imageData: Data?

    static let defaultEmoji = CategoryIconDraft(
        kind: .emoji,
        emoji: "📁",
        imageData: nil
    )

    init(
        kind: CategoryIconKind,
        emoji: String? = nil,
        imageData: Data? = nil
    ) {
        self.kind = kind
        self.emoji = emoji
        self.imageData = imageData
    }

    init(category: PromptCategory) {
        kind = category.iconKind
        emoji = category.iconEmoji
        imageData = category.iconImageData
    }
}

@Model
final class PromptCategory {
    @Attribute(.unique) var id: UUID
    var name: String
    var systemImage: String
    var sortOrder: Int
    var createdDate: Date
    var isBuiltIn: Bool
    var iconKindRawValue: String = CategoryIconKind.sfSymbol.rawValue
    var iconEmoji: String?
    @Attribute(.externalStorage) var iconImageData: Data?

    init(
        id: UUID = UUID(),
        name: String,
        systemImage: String = "folder",
        sortOrder: Int,
        createdDate: Date = .now,
        isBuiltIn: Bool = false,
        iconKind: CategoryIconKind = .sfSymbol,
        iconEmoji: String? = nil,
        iconImageData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.systemImage = systemImage
        self.sortOrder = sortOrder
        self.createdDate = createdDate
        self.isBuiltIn = isBuiltIn
        iconKindRawValue = iconKind.rawValue
        self.iconEmoji = iconEmoji
        self.iconImageData = iconImageData
    }

    var iconKind: CategoryIconKind {
        get {
            CategoryIconKind(rawValue: iconKindRawValue) ?? .sfSymbol
        }
        set {
            iconKindRawValue = newValue.rawValue
        }
    }
}

enum CategoryValidationError: LocalizedError {
    case missingName
    case duplicateName
    case builtInCategory
    case usedByCollection(String)
    case pendingChanges
    case ambiguousOrder
    case invalidReference

    var errorDescription: String? {
        switch self {
        case .usedByCollection(let name):
            String(localized: "The smart collection “\(name)” uses this category. Change its filter before deleting the category.")
        case .pendingChanges:
            String(localized: "Save your pending changes and try again.")
        case .ambiguousOrder:
            String(localized: "Reorder the categories before deleting this category.")
        case .invalidReference:
            String(localized: "The library has changed or contains an invalid link. Check it before trying again.")
        case .missingName:
            String(localized: "Enter a category name.")
        case .duplicateName:
            String(localized: "A category with this name already exists.")
        case .builtInCategory:
            String(localized: "Built-in categories cannot be changed.")
        }
    }
}

@MainActor
enum CategoryService {
    struct DefaultCategory {
        let name: String
        let systemImage: String
    }

    static let defaultCategories: [DefaultCategory] = [
        DefaultCategory(name: "Teaching", systemImage: "graduationcap"),
        DefaultCategory(
            name: "Coding",
            systemImage: "chevron.left.forwardslash.chevron.right"
        ),
        DefaultCategory(name: "AI", systemImage: "sparkles"),
        DefaultCategory(name: "Writing", systemImage: "pencil.line")
    ]

    static func ensureCategories(
        for prompts: [Prompt],
        in context: ModelContext
    ) throws {
        let existing = try context.fetch(FetchDescriptor<PromptCategory>())
        var knownNames = Set(existing.map { CategoryNameIdentity.normalized($0.name) })
        var nextOrder = (existing.map(\.sortOrder).max() ?? -1) + 1
        var insertedCategory = false

        for definition in defaultCategories {
            guard knownNames.insert(CategoryNameIdentity.normalized(definition.name)).inserted
            else { continue }

            context.insert(
                PromptCategory(
                    name: definition.name,
                    systemImage: definition.systemImage,
                    sortOrder: nextOrder,
                    isBuiltIn: true
                )
            )
            nextOrder += 1
            insertedCategory = true
        }

        for prompt in prompts {
            let name = CategoryNameIdentity.trimmed(prompt.category)
            guard !name.isEmpty,
                  knownNames.insert(CategoryNameIdentity.normalized(name)).inserted
            else { continue }

            context.insert(
                PromptCategory(
                    name: name,
                    sortOrder: nextOrder
                )
            )
            nextOrder += 1
            insertedCategory = true
        }

        guard insertedCategory else { return }

        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    @discardableResult
    static func createCategory(
        named proposedName: String,
        icon: CategoryIconDraft = .defaultEmoji,
        in context: ModelContext
    ) throws -> PromptCategory {
        guard !context.hasChanges else { throw CategoryValidationError.pendingChanges }
        let name = CategoryNameIdentity.trimmed(proposedName)
        guard !name.isEmpty else {
            throw CategoryValidationError.missingName
        }

        let existing = try context.fetch(FetchDescriptor<PromptCategory>())
        guard !existing.contains(where: {
            CategoryNameIdentity.normalized($0.name)
                == CategoryNameIdentity.normalized(name)
        }) else {
            throw CategoryValidationError.duplicateName
        }

        let category = PromptCategory(
            name: name,
            sortOrder: (existing.map(\.sortOrder).max() ?? -1) + 1,
            iconKind: icon.kind,
            iconEmoji: icon.emoji,
            iconImageData: icon.imageData
        )
        context.insert(category)

        do {
            try context.save()
            return category
        } catch {
            context.rollback()
            throw error
        }
    }

    static func moveCategories(
        _ categories: [PromptCategory],
        from source: IndexSet,
        to destination: Int,
        in context: ModelContext
    ) throws {
        guard !context.hasChanges else { throw CategoryValidationError.pendingChanges }
        var reordered = categories
        reordered.move(fromOffsets: source, toOffset: destination)

        for (index, category) in reordered.enumerated() {
            category.sortOrder = index
        }

        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    static func editableName(of category: PromptCategory, in context: ModelContext) throws -> String {
        guard !context.hasChanges else { throw CategoryValidationError.pendingChanges }
        guard category.modelContext === context, !category.isDeleted else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard !category.isBuiltIn else {
            throw CategoryValidationError.builtInCategory
        }
        return category.name
    }

    // UI snapshots may be filtered or stale. Resolve all references before making any changes.
    private static func references(
        to category: PromptCategory,
        in context: ModelContext
    ) throws -> (categories: [PromptCategory], prompts: [Prompt], rules: [SmartCollection]) {
        let key = CategoryNameIdentity.normalized(try editableName(of: category, in: context))
        let categories = try context.fetch(FetchDescriptor<PromptCategory>())
        guard categories.contains(where: { $0 === category }) else { throw CocoaError(.fileNoSuchFile) }
        let names = categories.map { CategoryNameIdentity.normalized($0.name) }
        guard !names.contains("") else { throw CategoryValidationError.missingName }
        guard Set(names).count == names.count else { throw CategoryValidationError.duplicateName }

        // A fetch in the UI context can return cached values after a different context saved.
        let reader = ModelContext(context.container)
        let current = try reader.fetch(FetchDescriptor<PromptCategory>())
        var byID = [UUID: PromptCategory]()
        for row in categories { byID[row.id] = row }
        guard byID.count == categories.count, current.count == categories.count, current.allSatisfy({ live in
            guard let row = byID[live.id] else { return false }
            return row.persistentModelID == live.persistentModelID && row.name == live.name &&
                row.sortOrder == live.sortOrder && row.createdDate == live.createdDate && row.isBuiltIn == live.isBuiltIn
        }) else { throw CategoryValidationError.invalidReference }
        func members(_ source: ModelContext) throws -> [Prompt] {
            try source.fetch(FetchDescriptor<Prompt>()).filter {
                CategoryNameIdentity.normalized($0.category) == key
            }
        }
        let prompts = try members(context)
        guard Set(prompts.map(\.persistentModelID)) == Set(try members(reader).map(\.persistentModelID)) else {
            throw CategoryValidationError.invalidReference
        }
        // V1 predates smart collections.
        guard context.container.schema.entities.contains(where: { $0.name == "SmartCollection" }) else {
            return (categories, prompts, [])
        }
        func matchingRules(_ source: ModelContext) throws -> [SmartCollection] {
            try source.fetch(FetchDescriptor<SmartCollection>()).filter {
                $0.category.map(CategoryNameIdentity.normalized) == key
            }
        }
        let rules = try matchingRules(context)
        guard Set(rules.map(\.persistentModelID)) == Set(try matchingRules(reader).map(\.persistentModelID)) else {
            throw CategoryValidationError.invalidReference
        }
        return (categories, prompts, rules)
    }

    @discardableResult
    static func renameCategory(
        _ category: PromptCategory,
        to proposedName: String,
        icon: CategoryIconDraft? = nil,
        prompts _: [Prompt] = [],
        in context: ModelContext
    ) throws -> String {
        let related = try references(to: category, in: context)
        let name = CategoryNameIdentity.trimmed(proposedName)
        guard !name.isEmpty else {
            throw CategoryValidationError.missingName
        }

        guard !related.categories.contains(where: {
            $0.id != category.id
                && CategoryNameIdentity.normalized($0.name)
                    == CategoryNameIdentity.normalized(name)
        }) else {
            throw CategoryValidationError.duplicateName
        }

        category.name = name
        if let icon {
            apply(icon, to: category)
        }
        let updatedDate = Date.now

        for prompt in related.prompts {
            prompt.category = name
            prompt.updatedDate = updatedDate
        }

        for rule in related.rules { rule.category = name }

        do {
            try context.save()
            return name
        } catch {
            context.rollback()
            throw error
        }
    }

    @discardableResult
    static func deleteCategory(
        _ category: PromptCategory,
        categories _: [PromptCategory] = [],
        prompts _: [Prompt] = [],
        in context: ModelContext
    ) throws -> String? {
        let related = try references(to: category, in: context)
        if let rule = related.rules.first { throw CategoryValidationError.usedByCollection(rule.name) }
        let remainingCategories = related.categories
            .filter { $0.id != category.id }
            .sorted {
                if $0.sortOrder == $1.sortOrder {
                    return $0.createdDate < $1.createdDate
                }
                return $0.sortOrder < $1.sortOrder
            }
        for (a, b) in zip(remainingCategories, remainingCategories.dropFirst())
            where a.sortOrder == b.sortOrder && a.createdDate == b.createdDate {
            throw CategoryValidationError.ambiguousOrder
        }
        var destination = remainingCategories.first

        if destination == nil, !related.prompts.isEmpty {
            let fallback = PromptCategory(
                name: "Uncategorized",
                sortOrder: 0
            )
            context.insert(fallback)
            destination = fallback
        }

        let updatedDate = Date.now

        if let destination {
            for prompt in related.prompts {
                prompt.category = destination.name
                prompt.updatedDate = updatedDate
            }
        }

        context.delete(category)
        for (index, remainingCategory) in remainingCategories.enumerated() {
            remainingCategory.sortOrder = index
        }

        do {
            try context.save()
            return destination?.name
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func apply(
        _ icon: CategoryIconDraft,
        to category: PromptCategory
    ) {
        category.iconKind = icon.kind
        category.iconEmoji = icon.kind == .emoji ? icon.emoji : nil
        category.iconImageData = icon.kind == .localImage
            ? icon.imageData
            : nil
    }
}
