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
        var variables: [VariableKey: UUID] = [:]
        var identifiers: [UUID: VariableKey] = [:]
        for library in [local, backup].compactMap({ $0 }) {
            // BackupService computes a next order before renumbering the categories.
            guard library.categories.allSatisfy({ $0.sortOrder <= Int.max / 2 }) else {
                throw LibraryBackupError.invalidOrder
            }
            let prompts = Set(library.prompts.map(\.id))
            let tags = Set(library.tags.map(\.id))
            let names = Set(library.categories.map { CategoryNameIdentity.normalized($0.name) })
            // Version category names are historical snapshots, not live references.
            guard library.prompts.allSatisfy({ names.contains(CategoryNameIdentity.normalized($0.category)) }),
                  library.versions.allSatisfy({ prompts.contains($0.promptID) }) else {
                throw LibraryBackupError.invalidReference
            }
            for tag in library.tags {
                let ids = Set(tag.promptIDs)
                guard ids.count == tag.promptIDs.count, ids.isSubset(of: prompts) else {
                    throw LibraryBackupError.invalidReference
                }
            }
            for collection in library.smartCollections {
                let ids = Set(collection.tagIDs)
                guard ids.count == collection.tagIDs.count, ids.isSubset(of: tags) else {
                    throw LibraryBackupError.invalidReference
                }
                if let name = collection.category, !name.isEmpty,
                   !names.contains(CategoryNameIdentity.normalized(name)) {
                    throw LibraryBackupError.invalidReference
                }
            }
            for definition in library.variableDefinitions {
                guard prompts.contains(definition.promptID) else { throw LibraryBackupError.invalidReference }
                let key = VariableKey(prompt: definition.promptID, name: definition.name)
                guard !CategoryNameIdentity.trimmed(definition.name).isEmpty,
                      variables[key] == nil || variables[key] == definition.id,
                      identifiers[definition.id] == nil || identifiers[definition.id] == key else {
                    throw LibraryBackupError.variableConflict
                }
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
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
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
        try checked(await PortableBackup.open(data, password: password))
    }

    fileprivate static func checked(_ bytes: Data) throws -> PromptDockBackup {
        let library = try BackupService.decode(bytes)
        try LibraryBackupValidation.validate(library)
        try Task.checkCancellation()
        return library
    }
}
