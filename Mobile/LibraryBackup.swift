import SwiftData
import SwiftUI
import UniformTypeIdentifiers

private enum LibraryBackupError: LocalizedError {
    case invalidReference, variableConflict, invalidOrder

    var errorDescription: String? {
        switch self {
        case .invalidReference:
            tr("备份含有缺失或重复的关联记录。", "The backup contains missing or duplicate references.")
        case .variableConflict:
            tr("同一提示词的变量名称或标识符冲突。", "Conflicting variable names or identifiers for a prompt.")
        case .invalidOrder:
            tr("备份中的分类顺序无效。", "The category order in this backup is invalid.")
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

private struct BackupPreview {
    let filename: String
    let backup: PromptDockBackup

    static func read(_ url: URL) throws -> Self {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try BoundedFileReader.read(url: url, maximumByteCount: BackupService.maximumBackupByteCount)
        let backup = try BackupService.decode(data)
        try LibraryBackupValidation.validate(backup)
        return Self(filename: url.lastPathComponent, backup: backup)
    }
}

@MainActor
struct LibraryBackupView: View {
    @Environment(\.modelContext) private var context
    @State private var openOnAppearance: Bool
    @State private var importing = false
    @State private var exporting = false
    @State private var document: PromptDockBackupDocument?
    @State private var reading = false
    @State private var preview: BackupPreview?
    @State private var confirming = false
    @State private var failure: String?
    @State private var status: String?
    @State private var safetyFiles: [URL] = []

    init(openImporter: Bool = false) {
        _openOnAppearance = State(initialValue: openImporter)
    }

    var body: some View {
        Form {
            Section {
                Button { export() } label: {
                    Label(tr("导出备份", "Export Backup"), systemImage: "square.and.arrow.up")
                }
                Button { importing = true } label: {
                    Label(tr("导入备份", "Import Backup"), systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text(tr("与 Mac 版兼容的 JSON 文件，包含提示词和历史版本。文件未加密，请妥善保存。",
                        "The Mac-compatible JSON file includes prompts and version history. It’s not encrypted. Store it somewhere safe."))
            }
            if reading {
                ProgressView(tr("正在检查备份…", "Checking Backup…"))
            } else if let preview {
                previewSection(preview)
            }
            if let status {
                Section {
                    Label(status, systemImage: "checkmark.circle").accessibilityAddTraits(.isStaticText)
                }
            }
            if !safetyFiles.isEmpty {
                Section(tr("本机安全备份", "On-Device Safety Backups")) {
                    ForEach(safetyFiles, id: \.self) { url in
                        Button { load(url) } label: {
                            Label(url.lastPathComponent, systemImage: "clock.arrow.circlepath")
                        }
                    }
                }
            }
        }
        .disabled(reading)
        .navigationTitle(tr("备份与恢复", "Backup & Restore"))
        .task {
            refreshSafetyFiles()
            if openOnAppearance {
                openOnAppearance = false
                importing = true
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do { load(try result.get()) } catch { report(error) }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "PromptDock-\(Date.now.ISO8601Format().prefix(10))") { result in
            document = nil
            do {
                let name = try result.get().lastPathComponent
                status = tr("已导出“\(name)”。", "Exported “\(name)”.")
            } catch { report(error) }
        }
        .alert(tr("替换本机资料库？", "Replace This Library?"), isPresented: $confirming,
               presenting: preview) { item in
            Button(tr("替换资料库", "Replace Library"), role: .destructive) { apply(item, mode: .replace) }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: { item in
            Text(tr("将用“\(item.filename)”替换本机所有提示词、历史版本、分类、标签、智能集合和变量。替换前会自动在本机创建安全备份。",
                    "“\(item.filename)” will replace all prompts, versions, categories, tags, smart collections and variables on this device. A safety backup will be saved on this device first."))
        }
        .alert(tr("备份操作失败", "Backup Action Failed"), isPresented: .constant(failure != nil)) {
            Button(tr("好", "OK")) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func previewSection(_ item: BackupPreview) -> some View {
        let backup = item.backup
        return Section {
            Text(item.filename).font(.headline)
            LabeledContent(tr("创建时间", "Created"), value: backup.createdAt.formatted())
            LabeledContent(tr("提示词", "Prompts"), value: backup.prompts.count.formatted())
            LabeledContent(tr("历史版本", "Versions"), value: backup.versions.count.formatted())
            LabeledContent(tr("分类", "Categories"), value: backup.categories.count.formatted())
            LabeledContent(tr("标签", "Tags"), value: backup.tags.count.formatted())
            LabeledContent(tr("智能集合", "Smart Collections"), value: backup.smartCollections.count.formatted())
            LabeledContent(tr("模板变量", "Template Variables"), value: backup.variableDefinitions.count.formatted())
            Group {
                Button(tr("合并到资料库", "Merge into Library")) { apply(item, mode: .merge) }
                Button(tr("替换资料库…", "Replace Library…"), role: .destructive) { confirming = true }
                Button(tr("取消", "Cancel"), role: .cancel) { preview = nil }
            }
        } header: {
            Text(tr("导入预览", "Import Preview"))
        } footer: {
            Text(tr("合并会更新匹配的记录并保留其他记录。", "Merging updates matching records and keeps the rest."))
        }
    }

    private func export() {
        do {
            let backup = try BackupService.makeBackup(in: context)
            try LibraryBackupValidation.validate(backup)
            document = PromptDockBackupDocument(backup: backup)
            status = nil
            exporting = true
        } catch { report(error) }
    }

    private func load(_ url: URL) {
        status = nil
        preview = nil
        reading = true
        Task {
            defer { reading = false }
            do {
                preview = try await Task.detached(priority: .userInitiated) { try BackupPreview.read(url) }.value
            } catch { report(error) }
        }
    }

    private func apply(_ item: BackupPreview, mode: BackupImportMode) {
        defer { refreshSafetyFiles() }
        do {
            let local = try BackupService.makeBackup(in: context)
            if mode == .merge {
                try LibraryBackupValidation.validate(item.backup, mergingWith: local)
            } else {
                // Refuse to overwrite a library if the recovery copy wouldn't be importable.
                try LibraryBackupValidation.validate(local)
                guard try BackupService.encode(local).count <= BackupService.maximumBackupByteCount else {
                    throw BackupError.fileTooLarge
                }
                try LibraryBackupValidation.validate(item.backup)
            }
            let result = try BackupService.importBackup(item.backup, mode: mode, in: context, createsSafetyBackup: true)
            preview = nil
            if let safety = result.safetyBackupURL {
                status = tr("资料库已替换。安全备份：\(safety.lastPathComponent)",
                            "Library replaced. Safety backup: \(safety.lastPathComponent)")
            } else {
                status = tr("已合并“\(item.filename)”。", "Merged “\(item.filename)”.")
            }
        } catch {
            context.rollback()
            report(error)
        }
    }

    private func refreshSafetyFiles() {
        let folder = URL.applicationSupportDirectory.appending(path: "PromptDock/Backups", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        safetyFiles = files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func report(_ error: Error) {
        guard (error as? CocoaError)?.code != .userCancelled else { return }
        failure = error.localizedDescription
    }
}
