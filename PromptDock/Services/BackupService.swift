import Foundation
import ImageIO
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PromptDockBackup: Codable, Equatable {
    static let currentFormatVersion = 2

    var formatVersion: Int
    var createdAt: Date
    var appVersion: String
    var prompts: [PromptRecord]
    var categories: [CategoryRecord]
    var versions: [VersionRecord] = []
    var tags: [TagRecord] = []
    var smartCollections: [SmartCollectionRecord] = []
    var variableDefinitions: [VariableDefinitionRecord] = []

    struct PromptRecord: Codable, Equatable {
        var id: UUID
        var title: String
        var category: String
        var content: String
        var createdDate: Date
        var updatedDate: Date
        var isFavorite: Bool
    }

    struct CategoryRecord: Codable, Equatable {
        var id: UUID
        var name: String
        var systemImage: String
        var sortOrder: Int
        var createdDate: Date
        var isBuiltIn: Bool
        var iconKind: CategoryIconKind
        var iconEmoji: String?
        var iconImageData: Data?
    }

    struct VersionRecord: Codable, Equatable {
        var id: UUID
        var promptID: UUID
        var title: String
        var category: String
        var content: String
        var createdAt: Date
    }

    struct TagRecord: Codable, Equatable {
        var id: UUID
        var name: String
        var color: PromptTagColor
        var promptIDs: [UUID]
        var createdAt: Date
    }

    struct SmartCollectionRecord: Codable, Equatable {
        var id: UUID
        var name: String
        var query: String
        var category: String?
        var tagIDs: [UUID]
        var favoriteOnly: Bool
        var updatedWithinDays: Int?
        var matchAll: Bool
        var createdAt: Date
    }

    struct VariableDefinitionRecord: Codable, Equatable {
        var id: UUID
        var promptID: UUID
        var name: String
        var label: String
        var defaultValue: String
        var order: Int
        var isRepeatable: Bool
    }

    var summary: BackupSummary {
        BackupSummary(
            promptCount: prompts.count,
            categoryCount: categories.count,
            createdAt: createdAt
        )
    }
}

struct BackupSummary: Equatable {
    let promptCount: Int
    let categoryCount: Int
    let createdAt: Date
}

enum BackupImportMode {
    case merge
    case replace
}

struct BackupImportResult: Equatable {
    let promptCount: Int
    let categoryCount: Int
    let safetyBackupURL: URL?
}

enum BackupError: LocalizedError {
    case undoChanged
    case undoUnverified
    case stalePreview
    case fileTooLarge
    case unsupportedVersion(Int)
    case tooManyItems
    case duplicatePromptID
    case conflictingPrompt(String)
    case conflictingLinks
    case duplicateCategoryID
    case duplicateCategoryName(String)
    case invalidPrompt
    case invalidCategory
    case invalidEmoji(String)
    case invalidImage(String)

    var errorDescription: String? {
        switch self {
        case .undoChanged:
            backupText("恢复后有新改动，已暂停撤回和同步。当前资料和撤回副本都已保留。",
                       "Your library changed after the restore. Undo and sync are paused. Your edits and undo copy are safe.")
        case .undoUnverified:
            backupText("无法核实恢复后的资料，已停止撤回。当前资料和撤回副本均已保留。同步未开启。",
                       "Undo stopped because the restored library could not be verified. Both copies are safe. Sync is off.")
        case .stalePreview:
            backupText("资料库已更改或有未保存的编辑。请保存后重新预览备份。",
                       "The library changed or has unsaved edits. Save your edits and preview the backup again.")
        case .fileTooLarge:
            String(localized: "The backup is larger than 100 MB.")
        case .unsupportedVersion(let version):
            String(
                localized: "This backup uses unsupported format version \(version)."
            )
        case .tooManyItems:
            String(
                localized: "The backup contains more items than PromptDock can safely import."
            )
        case .duplicatePromptID:
            String(localized: "The backup contains duplicate prompt identifiers.")
        case .conflictingPrompt(let title):
            String(localized: "“\(title)” differs from the backup. Nothing was imported because merging could overwrite your changes.")
        case .conflictingLinks:
            String(localized: "The backup’s categories or linked details conflict with this library. Nothing was imported.")
        case .duplicateCategoryID:
            String(localized: "The backup contains duplicate category identifiers.")
        case .duplicateCategoryName(let name):
            String(
                localized: "The backup contains more than one category named “\(name)”."
            )
        case .invalidPrompt:
            String(
                localized: "The backup contains a prompt with a missing title, category, or content."
            )
        case .invalidCategory:
            String(localized: "The backup contains an invalid category.")
        case .invalidEmoji(let name):
            String(
                localized: "The icon for “\(name)” is not a single emoji or character."
            )
        case .invalidImage(let name):
            String(
                localized: "The local image for “\(name)” is missing or invalid."
            )
        }
    }
}

@MainActor
enum BackupService {
    nonisolated static let maximumBackupByteCount = 100 * 1_024 * 1_024
    private nonisolated static let maximumPromptCount = 100_000
    private nonisolated static let maximumCategoryCount = 10_000

    static func makeBackup(in context: ModelContext) throws -> PromptDockBackup {
        let prompts = try context.fetch(
            FetchDescriptor<Prompt>(
                sortBy: [SortDescriptor(\Prompt.createdDate)]
            )
        )
        let categories = try context.fetch(
            FetchDescriptor<PromptCategory>(
                sortBy: [
                    SortDescriptor(\PromptCategory.sortOrder),
                    SortDescriptor(\PromptCategory.createdDate)
                ]
            )
        )
        let versions = try context.fetch(FetchDescriptor<PromptVersion>())
        let tags = try context.fetch(FetchDescriptor<PromptTag>())
        let smartCollections = try context.fetch(FetchDescriptor<SmartCollection>())
        let variableDefinitions = try context.fetch(
            FetchDescriptor<TemplateVariableDefinition>(
                sortBy: [SortDescriptor(\TemplateVariableDefinition.order)]
            )
        )

        return PromptDockBackup(
            formatVersion: PromptDockBackup.currentFormatVersion,
            createdAt: .now,
            appVersion: appVersion,
            prompts: prompts.map {
                PromptDockBackup.PromptRecord(
                    id: $0.id,
                    title: $0.title,
                    category: $0.category,
                    content: $0.content,
                    createdDate: $0.createdDate,
                    updatedDate: $0.updatedDate,
                    isFavorite: $0.isFavorite
                )
            },
            categories: categories.map {
                PromptDockBackup.CategoryRecord(
                    id: $0.id,
                    name: $0.name,
                    systemImage: $0.systemImage,
                    sortOrder: $0.sortOrder,
                    createdDate: $0.createdDate,
                    isBuiltIn: $0.isBuiltIn,
                    iconKind: $0.iconKind,
                    iconEmoji: $0.iconEmoji,
                    iconImageData: $0.iconImageData
                )
            },
            versions: versions.map {
                PromptDockBackup.VersionRecord(
                    id: $0.id,
                    promptID: $0.promptID,
                    title: $0.title,
                    category: $0.category,
                    content: $0.content,
                    createdAt: $0.createdAt
                )
            },
            tags: tags.map {
                PromptDockBackup.TagRecord(
                    id: $0.id,
                    name: $0.name,
                    color: $0.color,
                    promptIDs: $0.promptIDs,
                    createdAt: $0.createdAt
                )
            },
            smartCollections: smartCollections.map {
                PromptDockBackup.SmartCollectionRecord(
                    id: $0.id,
                    name: $0.name,
                    query: $0.query,
                    category: $0.category,
                    tagIDs: $0.tagIDs,
                    favoriteOnly: $0.favoriteOnly,
                    updatedWithinDays: $0.updatedWithinDays,
                    matchAll: $0.matchAll,
                    createdAt: $0.createdAt
                )
            },
            variableDefinitions: variableDefinitions.map {
                PromptDockBackup.VariableDefinitionRecord(
                    id: $0.id,
                    promptID: $0.promptID,
                    name: $0.name,
                    label: $0.label,
                    defaultValue: $0.defaultValue,
                    order: $0.order,
                    isRepeatable: $0.isRepeatable
                )
            }
        )
    }

    nonisolated static func encode(_ backup: PromptDockBackup) throws -> Data {
        try validate(backup)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(backup)
    }

    nonisolated static func decode(_ data: Data) throws -> PromptDockBackup {
        guard data.count <= maximumBackupByteCount else {
            throw BackupError.fileTooLarge
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let backup = try decoder.decode(PromptDockBackup.self, from: data)
        try validate(backup)
        return backup
    }

    nonisolated static func validate(_ backup: PromptDockBackup) throws {
        guard (1...PromptDockBackup.currentFormatVersion).contains(backup.formatVersion) else {
            throw BackupError.unsupportedVersion(backup.formatVersion)
        }
        guard backup.prompts.count <= maximumPromptCount,
              backup.categories.count <= maximumCategoryCount
        else {
            throw BackupError.tooManyItems
        }
        guard Set(backup.prompts.map(\.id)).count == backup.prompts.count else {
            throw BackupError.duplicatePromptID
        }
        guard Set(backup.categories.map(\.id)).count == backup.categories.count else {
            throw BackupError.duplicateCategoryID
        }
        guard Set(backup.versions.map(\.id)).count == backup.versions.count,
              Set(backup.tags.map(\.id)).count == backup.tags.count,
              Set(backup.smartCollections.map(\.id)).count == backup.smartCollections.count,
              Set(backup.variableDefinitions.map(\.id)).count == backup.variableDefinitions.count
        else {
            throw BackupError.tooManyItems
        }

        var categoryNames = Set<String>()
        for category in backup.categories {
            let name = CategoryNameIdentity.trimmed(category.name)
            guard !name.isEmpty, !category.systemImage.isEmpty else {
                throw BackupError.invalidCategory
            }
            guard categoryNames.insert(CategoryNameIdentity.normalized(name)).inserted else {
                throw BackupError.duplicateCategoryName(name)
            }

            switch category.iconKind {
            case .sfSymbol:
                break
            case .emoji:
                guard let emoji = category.iconEmoji,
                      emoji.count == 1
                else {
                    throw BackupError.invalidEmoji(name)
                }
            case .localImage:
                guard let data = category.iconImageData,
                      !data.isEmpty,
                      data.count <= CategoryImageProcessor.maximumSourceByteCount,
                      let source = CGImageSourceCreateWithData(
                        data as CFData,
                        nil
                      ),
                      CGImageSourceGetCount(source) > 0
                else {
                    throw BackupError.invalidImage(name)
                }
            }
        }

        for prompt in backup.prompts {
            guard !CategoryNameIdentity.trimmed(prompt.title).isEmpty,
                  !CategoryNameIdentity.trimmed(prompt.category).isEmpty,
                  !CategoryNameIdentity.trimmed(prompt.content).isEmpty
            else {
                throw BackupError.invalidPrompt
            }
        }
    }

    #if OFFLINE_APP
    // Neither a file URL nor a decoded payload carries proof of local origin.
    nonisolated static var acceptsExternalImports: Bool { false }
    #endif

    static func importBackup(
        _ backup: PromptDockBackup,
        mode: BackupImportMode,
        in context: ModelContext,
        createsSafetyBackup: Bool = true,
        expectedLocal: PromptDockBackup? = nil,
        writeSafetyCopy: @MainActor (PromptDockBackup) throws -> URL = { try LocalSafetyCopy.write($0) },
        save: @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) throws -> BackupImportResult {
        #if OFFLINE_APP
        // Only the synchronous, authenticated OfflineLibrary.restore transaction
        // may use this entry, including when the caller supplies custom closures.
        guard OfflineLibrary.consume(context), mode == .replace else { throw Denial.archive }
        #endif
        try validate(backup)
        try Task.checkCancellation()
        // Never let a failed import roll back unrelated edits, nor a successful
        // one implicitly save them. Keep the preview's private defaults too.
        guard !context.hasChanges else { throw BackupError.stalePreview }
        let local = try makeBackup(in: context)
        if let expectedLocal, !sameLibrary(expectedLocal, local) { throw BackupError.stalePreview }
        try validate(local)
        #if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
        // Never replace beneath a live observer. While a replacement is
        // quarantined do not overwrite its rollback slot with a second one.
        let pendingRestore = try SixStore.replacementPending(context)
        if mode == .replace {
            guard !LibrarySync.shared.enabled, !LibrarySync.shared.busy, createsSafetyBackup else { throw BackupError.stalePreview }
            #if OFFLINE_APP
            guard Lab.undoRequested == pendingRestore else { throw BackupError.stalePreview }
            #endif
            if pendingRestore {
                guard let fence = try SixStore.restoreJournal(context)?.1.restoreFence,
                      try SixStore.libraryDigest(backup) == fence.original,
                      let baseline = fence.restored else { throw BackupError.undoUnverified }
                guard try SixStore.libraryDigest(local) == baseline,
                      try SixStore.libraryDigest(makeBackup(in:ModelContext(context.container))) == baseline else {
                    throw BackupError.undoChanged
                }
            }
        }
        #endif
        try preflight(backup, mode: mode, local: local, container: context.container)
        let safetyBackupURL: URL?
        // A permitted forward merge can revise an unedited prompt. Its timestamp
        // alone does not prove ancestry, so retain the previous library too.
        let originals = Dictionary(uniqueKeysWithValues: local.prompts.map { ($0.id, $0) })
        let revisesPrompt = backup.prompts.contains { row in
            guard let old = originals[row.id] else { return false }
            return old.title != row.title || old.content != row.content || old.category != row.category
        }
        if createsSafetyBackup && (mode == .replace || revisesPrompt) {
            let recovery = try recoverySnapshot(local)
            #if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
            if mode == .replace && !pendingRestore {
                // Reject a source that would lose values to normalization on undo.
                let scratch = ModelContext(context.container)
                scratch.autosaveEnabled = false
                defer { scratch.rollback() }
                let roundTrip = try decode(encode(recovery))
                try stage(roundTrip,mode:.replace,local:local,in:scratch)
                guard try SixStore.libraryDigest(makeBackup(in:scratch)) == SixStore.libraryDigest(local) else { throw BackupError.stalePreview }
            }
            #endif
            safetyBackupURL = try writeSafetyCopy(recovery)
        } else {
            safetyBackupURL = nil
        }

        var committed = false
        defer {
            if !committed, let safetyBackupURL { LocalSafetyCopy.discard(safetyBackupURL) }
        }
        // Saving the protected copy may take time. Check both the editor and
        // the store, without rolling back anything if either has changed.
        guard !context.hasChanges, try sameLibrary(local, makeBackup(in: context)) else {
            throw BackupError.stalePreview
        }
        try Task.checkCancellation()
        do {
            // DailyRows observes didSave on this exact context. Publish only a
            // single complete transaction, never an intermediate empty library.
            #if OFFLINE_APP
            Audit.hit("import.mutate")
            #endif
            try stage(backup, mode: mode, local: local, in: context)
            #if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
            if mode == .replace {
                guard !LibrarySync.shared.enabled, !LibrarySync.shared.busy,
                      try SixStore.replacementPending(context) == pendingRestore else { throw BackupError.stalePreview }
                try SixStore.stageReplacement(context,original:local,incoming:backup,undo:pendingRestore)
            }
            #endif
            guard try sameLibrary(local, makeBackup(in: ModelContext(context.container))) else {
                throw BackupError.stalePreview
            }
            try Task.checkCancellation()
            #if OFFLINE_APP
            Audit.hit("import.save")
            #endif
            try save(context)
            committed = true
        } catch {
            context.rollback()
            throw error
        }

        return BackupImportResult(
            promptCount: backup.prompts.count,
            categoryCount: backup.categories.count,
            safetyBackupURL: safetyBackupURL
        )
    }

    private static func recoverySnapshot(_ local: PromptDockBackup) throws -> PromptDockBackup {
        // Early Mac libraries may have prompt categories only by name. Supply
        // the folders replacement would create, so this copy also passes the
        // file picker's strict validation. Never drop a broken linked record.
        var result = local
        var names = Set(local.categories.map { CategoryNameIdentity.normalized($0.name) })
        for prompt in local.prompts {
            let name = CategoryNameIdentity.trimmed(prompt.category)
            guard names.insert(CategoryNameIdentity.normalized(name)).inserted else { continue }
            result.categories.append(.init(id: UUID(), name: name, systemImage: "folder",
                                           sortOrder: result.categories.count, createdDate: local.createdAt,
                                           isBuiltIn: false, iconKind: .emoji, iconEmoji: "📁"))
        }
        try LibraryBackupValidation.validate(result)
        return result
    }

    // Fetch order is not defined for ties or unsorted tables. Ignore export
    // time but compare every row field, including nested identifier ordering.
    private static func sameLibrary(_ a: PromptDockBackup, _ b: PromptDockBackup) -> Bool {
        func equal<Row: Equatable>(_ left: [Row], _ right: [Row], id: KeyPath<Row, UUID>) -> Bool {
            guard left.count == right.count else { return false }
            if left == right { return true }
            var rows: [UUID: Row] = [:]
            for row in left { rows[row[keyPath: id]] = row }
            return right.allSatisfy { rows.removeValue(forKey: $0[keyPath: id]) == $0 }
        }
        return a.formatVersion == b.formatVersion && a.appVersion == b.appVersion
            && equal(a.prompts, b.prompts, id: \.id)
            && equal(a.categories, b.categories, id: \.id)
            && equal(a.versions, b.versions, id: \.id)
            && equal(a.tags, b.tags, id: \.id)
            && equal(a.smartCollections, b.smartCollections, id: \.id)
            && equal(a.variableDefinitions, b.variableDefinitions, id: \.id)
    }

    private static func preflight(
        _ backup: PromptDockBackup, mode: BackupImportMode, local: PromptDockBackup, container: ModelContainer
    ) throws {
        let scratch = ModelContext(container)
        scratch.autosaveEnabled = false
        defer { scratch.rollback() }
        guard try sameLibrary(local, makeBackup(in: scratch)) else { throw BackupError.stalePreview }
        try stage(backup, mode: mode, local: local, in: scratch)
        let staged = try makeBackup(in: scratch)
        try LibraryBackupValidation.validate(staged)
        guard try encode(staged).count <= maximumBackupByteCount else { throw BackupError.fileTooLarge }
    }

    private static func stage(
        _ backup: PromptDockBackup, mode: BackupImportMode, local: PromptDockBackup, in context: ModelContext
    ) throws {
        switch mode {
        case .merge:
            let existing = try context.fetch(FetchDescriptor<Prompt>())
            let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            let updates = try promptUpdates(in: backup, matching: byID)
            let incoming = try newLinkedRecords(in: backup, matching: local)
            try merge(incoming, byID: byID, updates: updates, in: context)
            insertPhase1Records(incoming, in: context)
        case .replace:
            guard backup.categories.allSatisfy({ $0.sortOrder <= Int.max / 2 }) else {
                throw BackupError.invalidCategory
            }
            try replace(with: backup, in: context)
            insertPhase1Records(backup, in: context)
        }
    }

    private static func promptUpdates(
        in backup: PromptDockBackup,
        matching byID: [UUID: Prompt]
    ) throws -> Set<UUID> {
        guard !byID.isEmpty else { return [] }
        var updates = Set<UUID>()
        for record in backup.prompts {
            guard let local = byID[record.id] else { continue }
            let sameText = (local.title == record.title || local.title == CategoryNameIdentity.trimmed(record.title))
                && (local.content == record.content || local.content == CategoryNameIdentity.trimmed(record.content))
                && CategoryNameIdentity.normalized(local.category) == CategoryNameIdentity.normalized(record.category)
            if sameText && local.isFavorite == record.isFavorite { continue }
            // A manual backup carries no common revision. Allow a forward update
            // of the original record, not a timestamp contest between edits.
            // Favorites alone don't reliably advance updatedDate. Compare in
            // wire precision because JSON stores seconds since 1970.
            guard !sameText, local.modelContext?.hasChanges == false,
                  !local.isFavorite || record.isFavorite,
                  local.createdDate.timeIntervalSince1970 == record.createdDate.timeIntervalSince1970,
                  local.updatedDate == local.createdDate,
                  record.updatedDate.timeIntervalSince1970 > local.updatedDate.timeIntervalSince1970 else {
                throw BackupError.conflictingPrompt(local.title)
            }
            updates.insert(record.id)
        }
        return updates
    }

    // These records have no edit ancestry. Only insert new identities or skip
    // exact replays; never blend two revisions of a linked record by field.
    private static func newLinkedRecords(
        in backup: PromptDockBackup, matching local: PromptDockBackup
    ) throws -> PromptDockBackup {
        func additions<Row: Equatable>(
            _ rows: [Row], _ existing: [Row], id: KeyPath<Row, UUID>,
            date: WritableKeyPath<Row, Date>? = nil
        ) throws -> [Row] {
            let index = Dictionary(uniqueKeysWithValues: existing.map { ($0[keyPath: id], $0) })
            return try rows.filter { row in
                guard var current = index[row[keyPath: id]] else { return true }
                // Dates can round through the backup's seconds-since-1970 codec.
                if let date, current[keyPath: date].timeIntervalSince1970 == row[keyPath: date].timeIntervalSince1970 {
                    current[keyPath: date] = row[keyPath: date]
                }
                guard current == row else { throw BackupError.conflictingLinks }
                return false
            }
        }

        var result = backup
        result.categories = try additions(backup.categories, local.categories, id: \.id, date: \.createdDate)
        let names = Dictionary(grouping: local.categories) { CategoryNameIdentity.normalized($0.name) }
        result.categories = try result.categories.filter { row in
            guard let matches = names[CategoryNameIdentity.normalized(row.name)] else { return true }
            // Independent installations generate distinct UUIDs for the same
            // built-in categories. Keep this device's identity and ordering.
            guard matches.count == 1, let current = matches.first,
                  current.isBuiltIn, row.isBuiltIn, current.name == row.name,
                  CategoryService.defaultCategories.contains(where: { $0.name == row.name }),
                  current.systemImage == row.systemImage, current.iconKind == row.iconKind,
                  current.iconEmoji == row.iconEmoji, current.iconImageData == row.iconImageData else {
                throw BackupError.conflictingLinks
            }
            return false
        }
        result.versions = try additions(backup.versions, local.versions, id: \.id, date: \.createdAt)
        result.tags = try additions(backup.tags, local.tags, id: \.id, date: \.createdAt)
        result.smartCollections = try additions(backup.smartCollections, local.smartCollections, id: \.id, date: \.createdAt)
        result.variableDefinitions = try additions(backup.variableDefinitions, local.variableDefinitions, id: \.id)

        let prompts = Set(local.prompts.map(\.id) + backup.prompts.map(\.id))
        let tags = Set(local.tags.map(\.id) + backup.tags.map(\.id))
        let categories = Set(names.keys)
            .union(result.categories.map { CategoryNameIdentity.normalized($0.name) })
            .union(backup.prompts.map { CategoryNameIdentity.normalized($0.category) })
        guard (local.categories + result.categories).allSatisfy({ $0.sortOrder <= Int.max / 2 }),
              result.versions.allSatisfy({ prompts.contains($0.promptID) }),
              result.tags.allSatisfy({ tag in
                  let ids = Set(tag.promptIDs)
                  return ids.count == tag.promptIDs.count && ids.isSubset(of: prompts)
              }),
              result.smartCollections.allSatisfy({ collection in
                  let ids = Set(collection.tagIDs)
                  if let name = collection.category, !name.isEmpty,
                     !categories.contains(CategoryNameIdentity.normalized(name)) { return false }
                  return ids.count == collection.tagIDs.count && ids.isSubset(of: tags)
              }) else {
            throw BackupError.conflictingLinks
        }
        var fields: [UUID: Set<String>] = [:]
        for variable in local.variableDefinitions + result.variableDefinitions {
            guard prompts.contains(variable.promptID), fields[variable.promptID, default: []].insert(variable.name).inserted else {
                throw BackupError.conflictingLinks
            }
        }
        return result
    }

    private static func merge(
        _ backup: PromptDockBackup,
        byID: [UUID: Prompt],
        updates: Set<UUID>,
        in context: ModelContext
    ) throws {
        var prompts: [Prompt] = []
        var categories = try context.fetch(FetchDescriptor<PromptCategory>())

        let additions = backup.categories.map(makeCategory)
        additions.forEach(context.insert)
        categories.append(contentsOf: additions)

        for record in backup.prompts {
            if let prompt = byID[record.id] {
                guard updates.contains(record.id) else { continue }
                apply(record, to: prompt)
                prompts.append(prompt)
            } else {
                let prompt = makePrompt(from: record)
                context.insert(prompt)
                prompts.append(prompt)
            }
        }

        canonicalizePromptCategories(prompts, using: categories)
        insertMissingCategories(for: prompts, categories: &categories, in: context)
        insertDefaultCategoriesIfEmpty(&categories, in: context)
    }

    private static func replace(
        with backup: PromptDockBackup,
        in context: ModelContext
    ) throws {
        for version in try context.fetch(FetchDescriptor<PromptVersion>()) {
            context.delete(version)
        }
        for tag in try context.fetch(FetchDescriptor<PromptTag>()) {
            context.delete(tag)
        }
        for collection in try context.fetch(FetchDescriptor<SmartCollection>()) {
            context.delete(collection)
        }
        for definition in try context.fetch(FetchDescriptor<TemplateVariableDefinition>()) {
            context.delete(definition)
        }
        for prompt in try context.fetch(FetchDescriptor<Prompt>()) {
            context.delete(prompt)
        }
        for category in try context.fetch(FetchDescriptor<PromptCategory>()) {
            context.delete(category)
        }

        var categories = backup.categories.map(makeCategory)
        let prompts = backup.prompts.map(makePrompt)
        categories.forEach(context.insert)
        prompts.forEach(context.insert)
        canonicalizePromptCategories(prompts, using: categories)
        insertMissingCategories(for: prompts, categories: &categories, in: context)
        insertDefaultCategoriesIfEmpty(&categories, in: context)
        normalizeSortOrder(categories)
    }

    private static func insertPhase1Records(
        _ backup: PromptDockBackup,
        in context: ModelContext
    ) {
        for record in backup.versions {
            context.insert(PromptVersion(
                id: record.id,
                promptID: record.promptID,
                title: record.title,
                category: record.category,
                content: record.content,
                createdAt: record.createdAt
            ))
        }
        for record in backup.tags {
            context.insert(PromptTag(
                id: record.id,
                name: record.name,
                color: record.color,
                promptIDs: record.promptIDs,
                createdAt: record.createdAt
            ))
        }
        for record in backup.smartCollections {
            context.insert(SmartCollection(
                id: record.id,
                name: record.name,
                query: record.query,
                category: record.category,
                tagIDs: record.tagIDs,
                favoriteOnly: record.favoriteOnly,
                updatedWithinDays: record.updatedWithinDays,
                matchAll: record.matchAll,
                createdAt: record.createdAt
            ))
        }
        for record in backup.variableDefinitions {
            context.insert(TemplateVariableDefinition(
                id: record.id,
                promptID: record.promptID,
                name: record.name,
                label: record.label,
                defaultValue: record.defaultValue,
                order: record.order,
                isRepeatable: record.isRepeatable
            ))
        }
    }

    private static func insertMissingCategories(
        for prompts: [Prompt],
        categories: inout [PromptCategory],
        in context: ModelContext
    ) {
        var names = Set(categories.map { CategoryNameIdentity.normalized($0.name) })
        var nextOrder = (categories.map(\.sortOrder).max() ?? -1) + 1

        for prompt in prompts {
            let name = CategoryNameIdentity.trimmed(prompt.category)
            guard names.insert(CategoryNameIdentity.normalized(name)).inserted
            else { continue }
            let category = PromptCategory(
                name: name,
                sortOrder: nextOrder,
                iconKind: .emoji,
                iconEmoji: "📁"
            )
            nextOrder += 1
            context.insert(category)
            categories.append(category)
        }
    }

    private static func canonicalizePromptCategories(
        _ prompts: [Prompt],
        using categories: [PromptCategory]
    ) {
        let canonicalNames = categories.reduce(into: [String: String]()) {
            result, category in
            let key = CategoryNameIdentity.normalized(category.name)
            if result[key] == nil {
                result[key] = category.name
            }
        }

        for prompt in prompts {
            let key = CategoryNameIdentity.normalized(prompt.category)
            if let canonicalName = canonicalNames[key] {
                prompt.category = canonicalName
            }
        }
    }

    private static func normalizeSortOrder(_ categories: [PromptCategory]) {
        let ordered = categories.sorted {
            if $0.sortOrder != $1.sortOrder {
                return $0.sortOrder < $1.sortOrder
            }
            if $0.createdDate != $1.createdDate {
                return $0.createdDate < $1.createdDate
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        for (index, category) in ordered.enumerated() {
            category.sortOrder = index
        }
    }

    private static func insertDefaultCategoriesIfEmpty(
        _ categories: inout [PromptCategory],
        in context: ModelContext
    ) {
        guard categories.isEmpty else { return }

        for (index, definition) in CategoryService.defaultCategories.enumerated() {
            let category = PromptCategory(
                name: definition.name,
                systemImage: definition.systemImage,
                sortOrder: index,
                isBuiltIn: true
            )
            context.insert(category)
            categories.append(category)
        }
    }

    private static func makePrompt(
        from record: PromptDockBackup.PromptRecord
    ) -> Prompt {
        Prompt(
            id: record.id,
            title: record.title,
            category: CategoryNameIdentity.trimmed(record.category),
            content: record.content,
            createdDate: record.createdDate,
            updatedDate: record.updatedDate,
            isFavorite: record.isFavorite
        )
    }

    private static func apply(
        _ record: PromptDockBackup.PromptRecord,
        to prompt: Prompt
    ) {
        prompt.title = record.title
        prompt.category = CategoryNameIdentity.trimmed(record.category)
        prompt.content = record.content
        prompt.createdDate = record.createdDate
        prompt.updatedDate = record.updatedDate
        prompt.isFavorite = record.isFavorite
    }

    private static func makeCategory(
        from record: PromptDockBackup.CategoryRecord
    ) -> PromptCategory {
        PromptCategory(
            id: record.id,
            name: CategoryNameIdentity.trimmed(record.name),
            systemImage: record.systemImage,
            sortOrder: record.sortOrder,
            createdDate: record.createdDate,
            isBuiltIn: record.isBuiltIn,
            iconKind: record.iconKind,
            iconEmoji: record.iconEmoji,
            iconImageData: record.iconImageData
        )
    }

    private nonisolated static var appVersion: String {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "Unknown"
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "Unknown"
        return "\(version) (\(build))"
    }

}
