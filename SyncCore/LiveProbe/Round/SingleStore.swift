#if DEBUG && PD_ROUND
import Foundation

import SwiftData
enum Lab {
    static let container = "iCloud.com.banghequ.PromptDock"
    static let zone = "PDNativePromptV1"
    static let type = "PDNativePromptV1"
    enum Side: String, Codable { case phone, mac }
    enum Failure: String, Error {
        case permission = "开发签名、容器或推送权限不符"
        case account = "iCloud 账号不可用或已变化，已隔离本地待发内容"
        case scope = "私有测试区或记录范围不符"
        case storage = "独立文件校验失败"
        case receipt = "写入回执与待发提示词不符"
        case stale = "提示词已变化，请重新打开"
    }
    static func validate(_ ent: [String: Any], bundle: String?, side: Side) throws {
        let mac = side == .mac
        let identifier = "com.banghequ.PromptDock." + (mac ? "Direct" : "SyncLab")
        let team = "DRTX2F64JT"
        guard bundle == identifier,
              ent["com.apple.developer.team-identifier"] as? String == team,
              ent[mac ? "com.apple.application-identifier" : "application-identifier"] as? String == team + "." + identifier,
              ent["com.apple.developer.icloud-container-environment"] as? String == "Development",
              ent["com.apple.developer.icloud-container-identifiers"] as? [String] == [container],
              ent["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"],
              ent[mac ? "com.apple.developer.aps-environment" : "aps-environment"] as? String == "development",
              !mac || (ent["com.apple.security.app-sandbox"] as? Bool == true && ent["com.apple.security.network.client"] as? Bool == true)
        else { throw Failure.permission }
    }
}

struct PromptValue: Codable, Equatable, Identifiable {
    let id: UUID
    let title: String
    let content: String
    let category: String
    let isFavorite: Bool
    let createdDate: Date
    let updatedDate: Date

    init(_ row: Prompt) {
        id = row.id; title = row.title; content = row.content; category = row.category
        isFavorite = row.isFavorite; createdDate = row.createdDate; updatedDate = row.updatedDate
    }
}

struct PromptChange: Codable, Equatable {
    let value: PromptValue
    let revision: Int
    var id: UUID { value.id }
    var name: String { "prompt-" + id.uuidString }
}

@Model final class NativeSyncJournal {
    @Attribute(.unique) var slot: String
    var scope: String
    var payload: Data
    init(scope: String, payload: Data) {
        self.slot = Lab.zone
        self.scope = scope
        self.payload = payload
    }
}

// Store server fields, the outbox and engine cursor in the same sandboxed
// SwiftData file as Prompt. A received edit and its base commit together.
@MainActor final class SingleStore {
    struct Entry: Codable {
        var change: PromptChange
        var fields: Data?
        var pending: Bool
        var minimumReceipt: Int?
        var baseRevision: Int?
        // Optional for journals written before three-way merge. Never infer a
        // common base from a device clock or the local draft's revision.
        var base: PromptValue?
    }
    private struct Journal: Codable {
        var entries: [UUID: Entry] = [:]
        var cursor: Data?
    }
    let library: ModelContainer
    private var context: ModelContext { library.mainContext }
    private let journal: NativeSyncJournal
    private var data: Journal
    var cursor: Data? { data.cursor }
    var pending: [PromptChange] { data.entries.values.filter(\.pending).map(\.change) }
    func entry(_ id: UUID) -> Entry? { data.entries[id] }

    init(url: URL, scope: String) throws {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptTag.self, PromptVersion.self,
                             TemplateVariableDefinition.self, SmartCollection.self, NativeSyncJournal.self])
        let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        library = try ModelContainer(for: schema, configurations: [config])
        let context = library.mainContext
        context.autosaveEnabled = false
        let journals = try context.fetch(FetchDescriptor<NativeSyncJournal>())
        if let existing = journals.first {
            guard journals.count == 1, existing.slot == Lab.zone, existing.scope == scope else { throw Lab.Failure.account }
            journal = existing
            data = try JSONDecoder().decode(Journal.self, from: existing.payload)
        } else {
            guard try context.fetchCount(FetchDescriptor<Prompt>()) == 0 else { throw Lab.Failure.storage }
            data = Journal()
            journal = NativeSyncJournal(scope: scope, payload: try JSONEncoder().encode(data))
            context.insert(journal)
        }
        // CloudEditorCommit saves first. Recover edits interrupted before enqueue.
        for row in try context.fetch(FetchDescriptor<Prompt>()) {
            if data.entries[row.id]?.change.value != PromptValue(row) { try stage(row) }
        }
        try commit()
    }
    private func commit() throws {
        do {
            journal.payload = try JSONEncoder().encode(data)
            try context.save()
        } catch { context.rollback(); throw error }
    }
    func setCursor(_ cursor: Data) throws {
        data.cursor = cursor
        try commit()
    }
    func find(_ id: UUID) throws -> Prompt? {
        try context.fetch(FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == id })).first
    }
    @discardableResult private func stage(_ row: Prompt) throws -> PromptChange {
        let old = data.entries[row.id]
        let revision = old?.change.revision ?? 0
        guard revision < Int.max else { throw Lab.Failure.stale }
        let change = PromptChange(value: PromptValue(row), revision: revision + 1)
        data.entries[row.id] = Entry(change: change, fields: old?.fields, pending: true,
                                      minimumReceipt: old?.pending == true ? old?.minimumReceipt : change.revision,
                                      baseRevision: old?.pending == true ? old?.baseRevision : old?.change.revision,
                                      base: old?.pending == true ? old?.base : old?.change.value)
        return change
    }
    func save(_ id: UUID?, title: String, body: String) throws -> PromptChange {
        let existing = try id.map { id -> Prompt in
            guard let row = try find(id) else { throw CloudEditorCommit.Failure.deleted }
            return row
        }
        let row = try CloudEditorCommit.save(existing: existing, title: title, body: body, in: context)
        guard id == nil || row.id == id else { throw Lab.Failure.stale }
        let change = try stage(row)
        try commit()
        return change
    }
    // A second edit may have been saved while CloudKit wrote the earlier one.
    // Carry the returned change tag forward without acknowledging the new body.
    func acknowledge(_ change: PromptChange, sent: PromptChange?, fields: Data) throws {
        guard change == sent, !fields.isEmpty, var item = data.entries[change.id], item.pending,
              change.revision >= (item.minimumReceipt ?? 1),
              change.revision > (item.baseRevision ?? 0),
              item.change == change || item.change.revision > change.revision else { return }
        item.fields = fields
        item.baseRevision = change.revision
        item.base = change.value
        item.pending = item.change != change
        data.entries[change.id] = item
        try commit()
    }

    // One rule for stale sheets and for CloudKit pushes/rejections. A field
    // unchanged on the accepted version inherits the local edit; ties keep
    // the accepted value. Timestamps are display metadata only.
    private func merge(base: PromptValue?, local: PromptValue, accepted: PromptValue) throws -> PromptValue {
        func pick<T: Equatable>(_ field: KeyPath<PromptValue,T>) -> T {
            if let base, accepted[keyPath: field] == base[keyPath: field] { return local[keyPath: field] }
            return accepted[keyPath: field]
        }
        let title = pick(\.title), content = pick(\.content), category = pick(\.category), favorite = pick(\.isFavorite)
        func lost<T: Equatable>(_ field: KeyPath<PromptValue,T>) -> Bool {
            local[keyPath: field] != pick(field) && base?[keyPath: field] != local[keyPath: field]
        }
        if lost(\.title) || lost(\.content) || lost(\.category) {
            let snapshot = Prompt(id: local.id, title: local.title, category: local.category, content: local.content)
            try Phase1Service.captureVersionIfChanged(for: snapshot, title: title, category: category,
                                                       content: content, in: context)
        }
        if title == accepted.title && content == accepted.content && category == accepted.category && favorite == accepted.isFavorite {
            return accepted
        }
        return PromptValue(Prompt(id: accepted.id, title: title, category: category, content: content,
                                  createdDate: accepted.createdDate, updatedDate: max(local.updatedDate, accepted.updatedDate),
                                  isFavorite: favorite))
    }

    func saveDraft(_ original: PromptValue?, title: String, body: String) throws -> PromptChange {
        guard let original else { return try save(nil, title: title, body: body) }
        guard let row = try find(original.id), let entry = data.entries[original.id] else { throw CloudEditorCommit.Failure.deleted }
        let current = PromptValue(row)
        guard current != original else { return try save(original.id, title: title, body: body) }
        let clean = CategoryNameIdentity.trimmed(title)
        guard !clean.isEmpty, !CategoryNameIdentity.trimmed(body).isEmpty else { throw CloudEditorCommit.Failure.invalidDraft }
        let draft = PromptValue(Prompt(id: original.id, title: clean, category: original.category, content: body,
                                       createdDate: original.createdDate, updatedDate: .now, isFavorite: original.isFavorite))
        let merged = try merge(base: original, local: draft, accepted: current)
        if merged == current { try commit(); return entry.change }
        return try save(original.id, title: merged.title, body: merged.content)
    }

    @discardableResult func receive(_ change: PromptChange, fields: Data, rejected: PromptChange? = nil,
                                    ancestor: PromptChange? = nil) throws -> Bool {
        guard !fields.isEmpty, change.revision > 0, rejected == nil || rejected?.id == change.id else { throw Lab.Failure.scope }
        let remote = change.value
        var resolved = change
        if let old = data.entries[remote.id] {
            guard old.change.value.createdDate == remote.createdDate else { return false }
            if old.change == change {
                if old.pending && rejected != nil { try acknowledge(change, sent: change, fields: fields) }
                return false
            }
            // Legacy outboxes lack the ancestor payload. A replay of their
            // original base must not consume a pending edit; let the tagged
            // write return its authoritative record and ancestor instead.
            if old.pending && old.base == nil && rejected == nil && old.fields != nil { return false }
            let floor = old.pending ? (old.baseRevision ?? 0) : old.change.revision
            guard change.revision > floor else { return false }
            if old.pending {
                let validAncestor = ancestor.flatMap { candidate in
                    candidate.id == remote.id && candidate.value.createdDate == remote.createdDate &&
                    candidate.revision < change.revision ? candidate.value : nil
                }
                let merged = try merge(base: old.base ?? validAncestor, local: old.change.value, accepted: remote)
                if merged != remote {
                    let latest = max(change.revision, old.change.revision)
                    guard latest < Int.max else { return false }
                    resolved = PromptChange(value: merged, revision: latest + 1)
                }
            }
        }
        let value = resolved.value
        if let row = try find(value.id) {
            guard row.createdDate == value.createdDate else { throw Lab.Failure.stale }
            row.title = value.title; row.content = value.content; row.category = value.category
            row.isFavorite = value.isFavorite; row.updatedDate = value.updatedDate
        } else {
            guard data.entries[value.id] == nil else { throw Lab.Failure.stale }
            context.insert(Prompt(id: value.id, title: value.title, category: value.category, content: value.content,
                                  createdDate: value.createdDate, updatedDate: value.updatedDate, isFavorite: value.isFavorite))
        }
        data.entries[value.id] = Entry(change: resolved, fields: fields, pending: resolved != change,
                                       minimumReceipt: resolved.revision, baseRevision: change.revision, base: remote)
        try commit()
        return true
    }
}
#endif
