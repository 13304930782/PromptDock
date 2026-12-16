#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Foundation
import SwiftData

extension SixStore {
    var differences: [PromptDifference] {
        guard let rivals = state.rivals, !rivals.isEmpty else { return [] }
        let categories = Set(state.known.compactMap { key, row -> String? in
            guard key.hasPrefix("category:"), let category = try? Self.decode(PromptDockBackup.CategoryRecord.self, from: row) else { return nil }
            return CategoryNameIdentity.normalized(category.name)
        })
        return rivals.compactMap { key, rival -> PromptDifference? in
            guard let local = state.known[key], state.conflicts[key] == [rival.row],
                  state.fields[key] == rival.fields, state.deferred[key] == nil,
                  state.legacy?.holds[key] == nil else { return nil }
            do {
                let first = try Self.prompt(local, key: key)
                let second = try Self.prompt(rival.row, key: key)
                guard let id = (first ?? second)?.id else { return nil }
                if let second, !categories.contains(CategoryNameIdentity.normalized(second.category)) { return nil }
                let ancestor = try (state.remote[key] ?? state.ancestors?[key]).flatMap { try Self.prompt($0, key: key) }
                return PromptDifference(id: id, first: first, second: second,
                                        token: Data(rival.revision.uuidString.utf8), ancestor: ancestor)
            } catch { return nil }
        }.sorted { $0.title == $1.title ? $0.id.uuidString < $1.id.uuidString : $0.title < $1.title }
    }

    // A full local history entry also survives deletion of the prompt. A
    // PromptVersion alone could not represent a deleted parent or favorite.
    var savedDrafts: [SavedDraft] { state.drafts ?? [] }

    private static func saveDraft(_ value: PromptRow, in next: inout Ledger) {
        var drafts = next.drafts ?? []
        drafts.removeAll { $0.prompt == value }
        drafts.insert(SavedDraft(id: UUID(), prompt: value, date: Date()), at: 0)
        next.drafts = drafts
    }

    func choose(_ difference: PromptDifference, _ choice: PromptChoice) throws {
        try capture()
        let id = difference.id, key = "prompt:" + id.uuidString
        guard isBootstrapped, differences.contains(difference), let local = state.known[key],
              let rival = state.rivals?[key] else { throw Problem.stale }
        let chosen: Row
        var next = state, changes = Rows(), defaults = [UUID:String]()
        switch (difference.first, difference.second, choice) {
        case (.some, let second?, .first):
            chosen = local
            Self.saveDraft(second, in: &next)
        case (let first?, .some, .second):
            chosen = rival.row
            Self.saveDraft(first, in: &next)
        case (let first?, .some, .both):
            // Leave the published ID on its current server revision. Only
            // this explicit command allocates another prompt identity.
            chosen = rival.row
            try copyPrompt(first, into: &changes, defaults: &defaults)
        case (_, _, .keepDeleted) where difference.isDeletion:
            chosen = .tombstone
            if let survivor = difference.first ?? difference.second { Self.saveDraft(survivor, in: &next) }
        case (_, _, .keepChanges) where difference.isDeletion:
            chosen = local == .tombstone ? rival.row : local
        default: throw Problem.stale
        }
        if difference.isDeletion {
            try resolveLinks(id, deleting: chosen == .tombstone, changes: &changes, next: &next)
        }
        next.remote[key] = rival.row
        next.ancestors?[key] = nil
        next.rivals?[key] = nil
        next.conflicts[key] = nil
        next.legacy?.approved[key] = nil
        changes[key] = chosen
        try applyChoice(changes, defaults: defaults, to: next)
    }

    func recover(_ draft: SavedDraft) throws {
        try capture()
        let id = draft.prompt.id, key = "prompt:" + id.uuidString
        guard isBootstrapped, savedDrafts.contains(draft), let current = state.known[key],
              state.conflicts[key] == nil, state.legacy?.holds[key] == nil,
              state.deferred[key] == nil, state.rivals?[key] == nil else { throw Problem.stale }
        var next = state, changes = Rows()
        next.drafts?.removeAll { $0.id == draft.id }
        if let existing = try Self.prompt(current, key: key) {
            guard existing != draft.prompt else { throw Problem.stale }
            Self.saveDraft(existing, in: &next)
        } else {
            try resolveLinks(id, deleting: false, changes: &changes, next: &next)
        }
        changes[key] = try Self.encoded(draft.prompt)
        try applyChoice(changes, defaults: [:], to: next)
    }

    private func applyChoice(_ changes: Rows, defaults: [UUID:String], to ledger: Ledger) throws {
        var next = ledger
        for (key, row) in changes {
            guard next.legacy?.holds[key] == nil, next.conflicts[key] == nil,
                  next.deferred[key] == nil else { throw Problem.stale }
            if let prior = next.known[key], prior != row { next.archived[key, default: []].insert(prior) }
            next.known[key] = row
            next.queue[key] = row == next.remote[key] ? nil : row
        }
        try commit(next) {
            try SixApply.stage(changes, in: context)
            try restorePrivateDefaults(changes)
            if !defaults.isEmpty {
                for model in try context.fetch(FetchDescriptor<TemplateVariableDefinition>()) {
                    if let value = defaults[model.id] { model.defaultValue = value }
                }
            }
        }
    }

    private func copyPrompt(_ original: PromptRow, into changes: inout Rows, defaults: inout [UUID:String]) throws {
        var copy = original
        copy.id = UUID()
        changes["prompt:" + copy.id.uuidString] = try Self.encoded(copy)
        let library = try BackupService.makeBackup(in: context)
        for var version in library.versions where version.promptID == original.id {
            version.id = UUID(); version.promptID = copy.id
            changes["version:" + version.id.uuidString] = try Self.encoded(version)
        }
        for var variable in library.variableDefinitions where variable.promptID == original.id {
            variable.id = UUID(); variable.promptID = copy.id
            defaults[variable.id] = variable.defaultValue
            variable.defaultValue = ""
            changes["variable:" + variable.id.uuidString] = try Self.encoded(variable)
        }
        for var tag in library.tags where tag.promptIDs.contains(original.id) {
            tag.promptIDs.append(copy.id)
            changes["tag:" + tag.id.uuidString] = try Self.encoded(tag)
        }
    }

    // Save only the projected (redacted) relationships removed alongside
    // this deletion. Never guess which historical child to resurrect.
    static func rememberLinks(for key: String, from live: Rows, in next: inout Ledger) throws {
        guard let id = UUID(uuidString: String(key.dropFirst(7))) else { throw Problem.inconsistent }
        if next.removedLinks == nil { next.removedLinks = [:] }
        let prior = next.removedLinks?[key] ?? [:]
        var snapshot = try live.filter { try links($0.key, row: $0.value).contains(id) }
        if case .live? = next.queue[key] {
            for (child, row) in prior where child.hasPrefix("variable:") && next.known[child] == .tombstone {
                snapshot[child] = row
            }
        }
        next.removedLinks?[key] = snapshot
    }

    private func resolveLinks(_ id: UUID, deleting: Bool, changes: inout Rows, next: inout Ledger) throws {
        let parent = "prompt:" + id.uuidString
        if next.known[parent] != .tombstone {
            let live = next.known.filter { $0.value != .tombstone }
            try Self.rememberLinks(for: parent, from: live, in: &next)
        }
        let attached = next.removedLinks?[parent] ?? [:]
        for (key, original) in attached {
            guard let current = next.known[key] else { throw Problem.inconsistent }
            let incoming = next.deferred[key]
            if key.hasPrefix("tag:") {
                // Keep all other links, including those added remotely.
                guard current != .tombstone else { continue }
                if let incoming, incoming != current, next.queue[key] != nil { throw Problem.stale }
                var tag = try Self.decode(PromptDockBackup.TagRecord.self, from: incoming ?? current)
                if deleting { tag.promptIDs.removeAll { $0 == id } }
                else if !tag.promptIDs.contains(id) { tag.promptIDs.append(id) }
                changes[key] = try Self.encoded(tag)
            } else {
                if let incoming, incoming != .tombstone && incoming != original { throw Problem.stale }
                changes[key] = deleting ? .tombstone : original
            }
            if let incoming { next.remote[key] = incoming; next.deferred[key] = nil }
        }
        if !deleting { next.removedLinks?[parent] = nil }
    }
}
#endif
