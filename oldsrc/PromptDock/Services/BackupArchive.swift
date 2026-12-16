import Foundation
import SwiftUI
import UniformTypeIdentifiers

private enum LibraryBackupError: LocalizedError {
    case invalidReference, variableConflict, invalidOrder

    var errorDescription: String? {
        switch self {
        case .invalidReference:
            backupText("备份含有缺失或重复的关联记录。", "The backup contains missing or duplicate references.")
        case .variableConflict:
            backupText("同一提示词的变量名称或标识符冲突。", "Conflicting variable names or identifiers for a prompt.")
        case .invalidOrder:
            backupText("备份中的分类顺序无效。", "The category order in this backup is invalid.")
        }
    }
}

// The shared validator checks IDs in all six tables. Also check the keys used by
// Phase1Service, including collisions that exist only in the merged library.
enum LibraryBackupValidation {
    private struct VariableKey: Hashable {
        let prompt: UUID
        let name: String
    }

    static func validate(_ backup: PromptDockBackup, mergingWith local: PromptDockBackup? = nil) throws {
        try BackupService.validate(backup)
        if let local { try BackupService.validate(local) }
        try checkLinks(in: [local, backup].compactMap { $0 }) { _, error in throw error }
    }

    /// Count every broken edge and each duplicate after its first occurrence.
    /// This is a snapshot diagnostic, not a repair plan or an export authorization.
    static func issues(in backup: PromptDockBackup) -> [String: Int] {
        var counts: [String: Int] = [:]
        func duplicates<T: Hashable>(_ values: [T], _ key: String) {
            let excess = values.count - Set(values).count
            if excess > 0 { counts[key] = excess }
        }

        // The shared validator stops at the first error. On failure, check all
        // identities and reuse its field and image rules one row at a time.
        do {
            try BackupService.validate(backup)
        } catch {
            duplicates(backup.prompts.map(\.id), "duplicatePromptID")
            duplicates(backup.categories.map(\.id), "duplicateCategoryID")
            duplicates(backup.versions.map(\.id), "duplicateVersionID")
            duplicates(backup.tags.map(\.id), "duplicateTagID")
            duplicates(backup.smartCollections.map(\.id), "duplicateCollectionID")
            duplicates(backup.variableDefinitions.map(\.id), "duplicateVariableID")
            duplicates(backup.categories.map { CategoryNameIdentity.normalized($0.name) }, "duplicateCategoryName")
            if case BackupError.unsupportedVersion = error { counts["unsupportedVersion"] = 1 }

            // Only the two primary tables have size limits. Other tables' duplicate
            // IDs also throw tooManyItems, so disambiguate without copying limits.
            var probe = PromptDockBackup(formatVersion: PromptDockBackup.currentFormatVersion,
                                         createdAt: backup.createdAt, appVersion: backup.appVersion,
                                         prompts: backup.prompts, categories: backup.categories)
            do { try BackupService.validate(probe) }
            catch BackupError.tooManyItems { counts["tooManyItems"] = 1 }
            catch { /* Other failures are counted by identity or by row. */ }
            probe.categories = []
            for prompt in backup.prompts {
                probe.prompts = [prompt]
                do { try BackupService.validate(probe) }
                catch { counts["invalidPrompt", default: 0] += 1 }
            }
            probe.prompts = []
            for category in backup.categories {
                probe.categories = [category]
                do { try BackupService.validate(probe) }
                catch BackupError.invalidEmoji { counts["invalidEmoji", default: 0] += 1 }
                catch BackupError.invalidImage { counts["invalidImage", default: 0] += 1 }
                catch { counts["invalidCategory", default: 0] += 1 }
            }
        }
        checkLinks(in: [backup]) { key, _ in counts[key, default: 0] += 1 }
        return counts
    }

    // Validation throws the same first error as before; diagnostics keep scanning.
    private static func checkLinks(in libraries: [PromptDockBackup],
                                   report: (String, LibraryBackupError) throws -> Void) rethrows {
        var variables: [VariableKey: UUID] = [:]
        var identifiers: [UUID: VariableKey] = [:]
        for library in libraries {
            // BackupService computes a next order before renumbering the categories.
            for category in library.categories where category.sortOrder > Int.max / 2 {
                try report("invalidOrder", .invalidOrder)
            }
            let prompts = Set(library.prompts.map(\.id))
            let tags = Set(library.tags.map(\.id))
            let names = Set(library.categories.map { CategoryNameIdentity.normalized($0.name) })
            for prompt in library.prompts where !names.contains(CategoryNameIdentity.normalized(prompt.category)) {
                try report("missingPromptCategory", .invalidReference)
            }
            // Version category names are historical snapshots, not live references.
            for version in library.versions where !prompts.contains(version.promptID) {
                try report("orphanVersion", .invalidReference)
            }
            for tag in library.tags {
                var seen = Set<UUID>()
                for id in tag.promptIDs {
                    if !seen.insert(id).inserted { try report("duplicateTagMember", .invalidReference) }
                    if !prompts.contains(id) { try report("missingTagMember", .invalidReference) }
                }
            }
            for collection in library.smartCollections {
                var seen = Set<UUID>()
                for id in collection.tagIDs {
                    if !seen.insert(id).inserted { try report("duplicateCollectionTag", .invalidReference) }
                    if !tags.contains(id) { try report("missingCollectionTag", .invalidReference) }
                }
                if let name = collection.category, !name.isEmpty,
                   !names.contains(CategoryNameIdentity.normalized(name)) {
                    try report("missingCollectionCategory", .invalidReference)
                }
            }
            for definition in library.variableDefinitions {
                if !prompts.contains(definition.promptID) { try report("orphanVariable", .invalidReference) }
                let key = VariableKey(prompt: definition.promptID, name: definition.name)
                if CategoryNameIdentity.trimmed(definition.name).isEmpty {
                    try report("emptyVariableName", .variableConflict)
                }
                if let id = variables[key], id != definition.id { try report("variableNameConflict", .variableConflict) }
                if let existing = identifiers[definition.id], existing != key { try report("variableIDConflict", .variableConflict) }
                variables[key] = definition.id
                identifiers[definition.id] = key
            }
        }
    }
}

func backupText(_ chinese: String, _ english: String) -> String {
    let choice = UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? ""
    return (AppLanguage(rawValue: choice) ?? .system).text(english: english, chinese: chinese)
}

// Original 1.0 files predate versions, tags, smart collections and variables.
// Do not silently accept a truncated v2 document as a v1 library.
extension PromptDockBackup {
    private enum Field: String, CodingKey {
        case formatVersion, createdAt, appVersion, prompts, categories, versions, tags, smartCollections, variableDefinitions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Field.self)
        let version = try c.decode(Int.self, forKey: .formatVersion)
        guard (1...Self.currentFormatVersion).contains(version) else { throw BackupError.unsupportedVersion(version) }
        if version == 1 && [Field.versions, .tags, .smartCollections, .variableDefinitions].contains(where: c.contains) {
            throw PortableBackup.Failure.invalidFile
        }
        func rows<R: Decodable>(_ field: Field) throws -> [R] {
            if version == 1 && !c.contains(field) { return [] }
            return try c.decode([R].self, forKey: field)
        }
        self.init(formatVersion: version, createdAt: try c.decode(Date.self, forKey: .createdAt),
                  appVersion: try c.decode(String.self, forKey: .appVersion),
                  prompts: try c.decode([PromptRecord].self, forKey: .prompts),
                  categories: try c.decode([CategoryRecord].self, forKey: .categories),
                  versions: try rows(.versions), tags: try rows(.tags), smartCollections: try rows(.smartCollections),
                  variableDefinitions: try rows(.variableDefinitions))
    }
}

extension UTType {
    static let promptDockBackup = UTType(exportedAs: "com.banghequ.promptdock.backup", conformingTo: .data)
}

// The system exporter only ever receives final bytes. No temporary plaintext
// URL or user password is kept around while the destination is chosen.
struct BackupArchive: FileDocument {
    static var readableContentTypes: [UTType] { [.promptDockBackup, .json] }
    let data: Data
    let type: UTType

    init(configuration: ReadConfiguration) throws {
        #if OFFLINE_APP
        guard BackupService.acceptsExternalImports else { throw Denial.archive }
        Audit.hit("import.read")
        #endif
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        type = try PortableBackup.classify(data) == .encrypted ? .promptDockBackup : .json
        self.data = data
    }

    init(_ library: PromptDockBackup, password: String?, confirmation: String?) async throws {
        try Task.checkCancellation()
        try LibraryBackupValidation.validate(library)
        let json = try BackupService.encode(library)
        guard json.count <= BackupService.maximumBackupByteCount else { throw BackupError.fileTooLarge }
        switch (password, confirmation) {
        case let (password?, confirmation?):
            let sealed = try await PortableBackup.seal(json, password: password)
            try await Self.verify(sealed: sealed, original: json, confirmation: confirmation)
            data = sealed
            type = .promptDockBackup
        case (nil, nil):
            data = json
            type = .json
        default:
            throw PortableBackup.Failure.invalidPassword
        }
        try Task.checkCancellation()
    }

    static func verify(sealed: Data, original: Data, confirmation: String) async throws {
        let reopened = try await PortableBackup.open(sealed, password: confirmation)
        guard reopened == original else { throw PortableBackup.Failure.invalidFile }
        _ = try BackupInput.checked(reopened)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum BackupInput {
    case locked(Data)
    case verified(PromptDockBackup)

    static func read(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        #if OFFLINE_APP
        guard BackupService.acceptsExternalImports else { throw Denial.archive }
        Audit.hit("import.scope")
        #endif
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        #if OFFLINE_APP
        Audit.hit("import.read")
        #endif
        let data = try BoundedFileReader.read(url: url, maximumByteCount: PortableBackup.maximumFileBytes)
        try Task.checkCancellation()
        if LocalSafetyCopy.recognizes(data) {
            return .verified(try checked(LocalSafetyCopy.open(data)))
        }
        switch try PortableBackup.classify(data) {
        case .encrypted: return .locked(data)
        case .plain: return .verified(try checked(data))
        }
    }

    static func unlock(_ data: Data, password: String) async throws -> PromptDockBackup {
        #if OFFLINE_APP
        guard BackupService.acceptsExternalImports else { throw Denial.archive }
        #endif
        return try checked(await PortableBackup.open(data, password: password))
    }

    fileprivate static func checked(_ bytes: Data) throws -> PromptDockBackup {
        let library = try BackupService.decode(bytes)
        try LibraryBackupValidation.validate(library)
        try Task.checkCancellation()
        return library
    }
}
