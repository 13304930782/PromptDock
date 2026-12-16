import CryptoKit
import Foundation

/// One CAS revision. IDs are scoped by table; deletions survive the loss of a
/// device's baseline. No SwiftData objects or template fill state cross this boundary.
struct CloudLibrary: Codable, Equatable {
    var library: PromptDockBackup
    private var deleted: Set<Tombstone> = []
    // Optional on disk for earlier tombstones without a fingerprint.
    private var deletedPromptHashes: [UUID: UUID]?
    private var copySources: [UUID: UUID] = [:]

    private typealias Backup = PromptDockBackup
    private typealias PromptRow = Backup.PromptRecord
    private enum Table: String, Codable { case prompt, category, version, tag, collection, variable }
    private struct Tombstone: Codable, Hashable {
        let table: Table
        let id: UUID
        init(_ table: Table, _ id: UUID) { self.table = table; self.id = id }
    }
    private struct Field: Hashable {
        let prompt: UUID
        let name: String
    }
    private enum MergeError: Error { case invalidReference, inconsistentDeletion }

    init(library: PromptDockBackup) {
        self.library = Self.redacted(library)
    }

    // Redact again at serialization, even if the caller modified the value.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.redacted(library), forKey: .library)
        try container.encode(deleted, forKey: .deleted)
        try container.encodeIfPresent(deletedPromptHashes, forKey: .deletedPromptHashes)
        try container.encode(copySources, forKey: .copySources)
    }

    private static func redacted(_ value: Backup) -> Backup {
        var result = value
        for i in result.variableDefinitions.indices { result.variableDefinitions[i].defaultValue = "" }
        return result
    }

    // Build 2 could checkpoint an untouched installation. A library that was
    // emptied by deleting user content is NOT a fresh install.
    @MainActor var isUntouchedSeed: Bool {
        guard deleted.isEmpty, deletedPromptHashes == nil, copySources.isEmpty,
              library.formatVersion == PromptDockBackup.currentFormatVersion,
              library.prompts.isEmpty, library.versions.isEmpty, library.tags.isEmpty,
              library.smartCollections.isEmpty, library.variableDefinitions.isEmpty else { return false }
        if library.categories.isEmpty { return true }
        let defaults = CategoryService.defaultCategories
        guard library.categories.count == defaults.count,
              Set(library.categories.map(\.id)).count == defaults.count else { return false }
        let ordered = library.categories.sorted { $0.sortOrder < $1.sortOrder }
        return ordered.enumerated().allSatisfy { index, category in
            let seed = defaults[index]
            return category.isBuiltIn && category.name == seed.name && category.sortOrder == index &&
                category.systemImage == seed.systemImage && category.iconKind == .sfSymbol &&
                category.iconEmoji == nil && category.iconImageData == nil
        }
    }

    func sameContent(as other: CloudLibrary) -> Bool {
        guard deleted == other.deleted, deletedPromptHashes == other.deletedPromptHashes,
              copySources == other.copySources else { return false }
        var a = Self.ordered(Self.redacted(library))
        let b = Self.ordered(Self.redacted(other.library))
        a.createdAt = b.createdAt
        a.appVersion = b.appVersion
        a.formatVersion = b.formatVersion
        return a == b
    }

    func materialized(over local: PromptDockBackup) throws -> PromptDockBackup {
        try validate()
        var defaults: [Field: String] = [:]
        for variable in local.variableDefinitions {
            defaults[Field(prompt: variable.promptID, name: variable.name)] = variable.defaultValue
        }
        var result = library
        for (i, row) in library.variableDefinitions.enumerated() {
            let key = Field(prompt: row.promptID, name: row.name)
            let source = copySources[row.promptID] ?? row.promptID
            result.variableDefinitions[i].defaultValue = defaults[key] ?? defaults[Field(prompt: source, name: row.name)] ?? ""
        }
        return result
    }

    var tombstonedPromptIDs: Set<UUID> {
        Set(deleted.compactMap { $0.table == .prompt ? $0.id : nil })
    }

    // Only a missing source can be deferred to daily sync. Local deletions
    // still need a recovery copy even if the delete has not reached iCloud.
    func dailyRecoveryCandidates(over local: PromptDockBackup, excluding tombstones: Set<UUID>) -> Set<UUID> {
        let live = Set(local.prompts.map(\.id))
        return Set(library.prompts.map(\.id)).subtracting(live).subtracting(tombstones).filter {
            !live.contains(Self.stableID("restore:prompt:\($0)"))
        }
    }

    func recoveryKeys(for prompts: Set<UUID>) -> Set<String> {
        var keys = Set(prompts.map { "prompt:" + $0.uuidString })
        let normalize = CategoryNameIdentity.normalized
        let names = Set(library.prompts.filter { prompts.contains($0.id) }.map { normalize($0.category) })
        for row in library.categories where names.contains(normalize(row.name)) { keys.insert("category:" + row.id.uuidString) }
        for row in library.tags where !prompts.isDisjoint(with: row.promptIDs) { keys.insert("tag:" + row.id.uuidString) }
        for row in library.versions where prompts.contains(row.promptID) { keys.insert("version:" + row.id.uuidString) }
        for row in library.variableDefinitions where prompts.contains(row.promptID) { keys.insert("variable:" + row.id.uuidString) }
        return keys
    }

    /// Only verified absence allows identity reuse. Unknown or deleted rows
    /// retain deterministic copy identities so retries recognize edited copies.
    @MainActor
    func restoringMissing(over local: PromptDockBackup, excluding tombstones: Set<UUID> = [],
                          deferringToSync synced: Set<UUID> = [], confirmedMissing missing: Set<String> = []) throws -> PromptDockBackup {
        try validate()
        var result = Self.normalizedLocal(local)
        try Self.validateReferences(result)
        var live = Set(result.prompts.map(\.id))
        let excluded = tombstones.union(tombstonedPromptIDs)
        var copies: [UUID: UUID] = [:]
        var generations: [UUID: Int] = [:]
        // A full deletion can also tombstone previously restored metadata.
        func metadataID(_ table: Table, _ source: UUID, generation: Int, liveIDs: Set<UUID>) -> UUID {
            var id = source
            if generation == 0, missing.contains(table.rawValue + ":" + source.uuidString) { return source }
            for _ in 0..<max(1, generation) {
                if liveIDs.contains(id) { break }
                id = Self.stableID("restore:\(table.rawValue):\(id)")
            }
            return id
        }
        let categoryIDs = Set(result.categories.map(\.id))
        let tagIDs = Set(result.tags.map(\.id))
        var categoryGenerations: [String: Int] = [:]
        var categories = [String: String]()
        var nextOrder = result.categories.map(\.sortOrder).max() ?? -1
        let normalize = CategoryNameIdentity.normalized
        for prompt in library.prompts where !live.contains(prompt.id) && !synced.contains(prompt.id) {
            // Chain from each deleted copy, not a counter: a snapshot taken
            // after any previous restore must arrive at the same live ID.
            var copy = Self.stableID("restore:prompt:\(prompt.id)")
            guard !live.contains(copy) else { continue }
            let reuse = !excluded.contains(prompt.id) && !excluded.contains(copy) && missing.contains("prompt:" + prompt.id.uuidString)
            if reuse { copy = prompt.id }
            var generation = reuse ? 0 : 1
            while excluded.contains(copy), !live.contains(copy) {
                generation += 1
                copy = Self.stableID("restore:prompt:\(copy)")
            }
            guard live.insert(copy).inserted else { continue }
            copies[prompt.id] = copy
            generations[prompt.id] = generation
            let key = normalize(prompt.category)
            categoryGenerations[key] = max(categoryGenerations[key] ?? 0, generation)
        }
        guard !copies.isEmpty else { return local }
        for var prompt in library.prompts {
            guard let copy = copies[prompt.id] else { continue }
            let key = normalize(prompt.category)
            if categories[key] == nil {
                guard var category = library.categories.first(where: { normalize($0.name) == key }) else {
                    throw MergeError.invalidReference
                }
                let id = metadataID(.category, category.id, generation: categoryGenerations[key] ?? 1, liveIDs: categoryIDs)
                if let existing = result.categories.first(where: { $0.id == id })
                    ?? result.categories.first(where: { normalize($0.name) == key }) {
                    categories[key] = existing.name
                } else {
                    if id != category.id {
                        category.id = id
                        nextOrder += 1
                        category.sortOrder = nextOrder
                    } else { nextOrder = max(nextOrder, category.sortOrder) }
                    result.categories.append(category)
                    categories[key] = category.name
                }
            }
            prompt.category = categories[key] ?? prompt.category
            prompt.id = copy
            result.prompts.append(prompt)
        }
        Self.appendDetails(from: Self.redacted(library), copies: copies, to: &result, confirmedMissing: missing)
        for var tag in library.tags {
            let links = tag.promptIDs.compactMap { copies[$0] }
            guard !links.isEmpty else { continue }
            let generation = tag.promptIDs.compactMap { generations[$0] }.max() ?? 1
            let id = metadataID(.tag, tag.id, generation: generation, liveIDs: tagIDs)
            if let i = result.tags.firstIndex(where: { $0.id == id })
                ?? result.tags.firstIndex(where: { normalize($0.name) == normalize(tag.name) }) {
                result.tags[i].promptIDs += links
            } else {
                tag.id = id
                tag.promptIDs = links
                result.tags.append(tag)
            }
        }
        try Self.validateReferences(result)
        return result
    }

    static func merge(base: CloudLibrary?, local: PromptDockBackup, remote: CloudLibrary?,
                      pending: [UUID: PromptDockBackup.PromptRecord] = [:]) throws -> CloudLibrary {
        try base?.validate()
        try remote?.validate()
        let local = normalizedLocal(local)
        try validateReferences(local)
        var result = CloudLibrary(library: local)
        result.deleted = (base?.deleted ?? []).union(remote?.deleted ?? [])
        var hashes = (base?.deletedPromptHashes ?? [:]).merging(remote?.deletedPromptHashes ?? [:]) { _, live in live }
        result.copySources = (base?.copySources ?? [:]).merging(remote?.copySources ?? [:]) { _, live in live }

        // A missing asset isn't evidence that the user removed every row.
        let empty = Backup(formatVersion: Backup.currentFormatVersion, createdAt: local.createdAt,
                           appVersion: local.appVersion, prompts: [], categories: [])
        let originalBase = base?.library ?? empty
        let originalRemote = remote?.library ?? originalBase
        var ancestor = redacted(originalBase)
        let originalLeft = result.library, originalRight = redacted(originalRemote)
        var left = originalLeft
        var right = originalRight
        var merged = empty
        merged.categories = result.categories(ancestor, left, right)
        // Resolve name-based foreign keys through each snapshot's IDs *before*
        // comparing edits. Renaming a category isn't editing every prompt in it.
        rebind(&ancestor, to: merged.categories)
        rebind(&left, to: merged.categories)
        rebind(&right, to: merged.categories)

        var forks: [Fork] = []
        var conflicts: [PromptRow] = []
        merged.prompts = result.prompts(ancestor, left, right, pending: pending, forks: &forks, conflicts: &conflicts)
        // Compare the original snapshots, not category names rewritten by rebind.
        // A restored device may have lost its checkpoint. Never restore the old
        // UUID; preserve an unrecognized revision as a separate recovery copy.
        let confirmed = originalRemote.prompts.compactMap { pending[$0.id] }
        for row in originalBase.prompts + confirmed where result.deleted.contains(Tombstone(.prompt, row.id)) && hashes[row.id] == nil {
            hashes[row.id] = try fingerprint(row)
        }
        result.deletedPromptHashes = hashes.isEmpty ? nil : hashes
        let known = Set(originalBase.prompts.map(\.id))
        for (i, row) in local.prompts.enumerated() where !known.contains(row.id) && result.deleted.contains(Tombstone(.prompt, row.id)) {
            if try fingerprint(row) != hashes[row.id] {
                forks.append(Fork(prompt: left.prompts[i], fromLocal: true))
            }
        }
        // If the last category was deleted concurrently with an insert, keep
        // the insert, not the deleted category. Never seed an empty library.
        if merged.categories.isEmpty, !merged.prompts.isEmpty || !forks.isEmpty {
            let keys = result.deleted.filter { $0.table == .category }.map { $0.id.uuidString }.sorted()
            let id = stableID("fallback:" + keys.joined())
            let first = (merged.prompts + forks.map(\.prompt)).map(\.createdDate).min() ?? local.createdAt
            merged.categories = [.init(id: id, name: "Uncategorized", systemImage: "folder", sortOrder: 0,
                                       createdDate: first, isBuiltIn: false, iconKind: .sfSymbol)]
            for i in merged.prompts.indices { merged.prompts[i].category = "Uncategorized" }
        }
        // Only delete-versus-edit recovery needs a separate prompt and links.
        let split = Set(forks.map { $0.prompt.id })
        if !split.isEmpty {
            left.versions.removeAll { split.contains($0.promptID) }
            left.versions += ancestor.versions.filter { split.contains($0.promptID) }
            left.variableDefinitions.removeAll { split.contains($0.promptID) }
            left.variableDefinitions += ancestor.variableDefinitions.filter { split.contains($0.promptID) }
        }
        merged.versions = result.rows(.version, ancestor.versions, left.versions, right.versions, id: \.id)
        // A retry may already have published (or subsequently deleted) this
        // snapshot. Key it by prompt and text, not timestamps or favorite state.
        if !conflicts.isEmpty {
            var seen = Set(merged.versions.map(\.id))
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            for row in conflicts {
                let text = try encoder.encode([row.title, row.category, row.content])
                let id = stableID("history:\(row.id):" + text.base64EncodedString())
                guard !result.deleted.contains(Tombstone(.version, id)), seen.insert(id).inserted else { continue }
                merged.versions.append(.init(id: id, promptID: row.id, title: row.title, category: row.category,
                                             content: row.content, createdAt: row.updatedDate))
            }
        }
        merged.variableDefinitions = result.rows(.variable, ancestor.variableDefinitions, left.variableDefinitions,
                                                 right.variableDefinitions, id: \.id)
        merged.tags = result.rows(.tag, ancestor.tags, left.tags, right.tags, id: \.id) { old, l, r in
            var tag = r
            tag.name = pick(old?.name, l.name, r.name)
            tag.color = pick(old?.color, l.color, r.color)
            tag.promptIDs = links(old?.promptIDs, l.promptIDs, r.promptIDs)
            return tag
        }
        if !split.isEmpty {
            let byID = index(right.tags, \.id)
            for i in merged.tags.indices {
                let id = merged.tags[i].id
                merged.tags[i].promptIDs.removeAll { split.contains($0) }
                if let tag = byID[id] {
                    merged.tags[i].promptIDs += tag.promptIDs.filter { split.contains($0) }
                }
            }
        }
        merged.smartCollections = result.rows(.collection, ancestor.smartCollections, left.smartCollections,
                                              right.smartCollections, id: \.id) { old, l, r in
            var rule = r
            rule.name = pick(old?.name, l.name, r.name)
            rule.query = pick(old?.query, l.query, r.query)
            rule.category = pick(old.map { $0.category }, l.category, r.category)
            rule.tagIDs = links(old?.tagIDs, l.tagIDs, r.tagIDs)
            rule.favoriteOnly = pick(old?.favoriteOnly, l.favoriteOnly, r.favoriteOnly)
            rule.updatedWithinDays = pick(old.map { $0.updatedWithinDays }, l.updatedWithinDays, r.updatedWithinDays)
            rule.matchAll = pick(old?.matchAll, l.matchAll, r.matchAll)
            return rule
        }
        try result.append(forks, from: originalLeft, remote: originalRight, to: &merged)
        let finalCategories = merged.categories
        rebind(&merged, to: finalCategories)
        result.cleanLinks(&merged, preferred: right)
        result.library = ordered(merged)
        try result.validate()
        return result
    }

    private static func pick<T: Equatable>(_ old: T?, _ local: T, _ remote: T) -> T {
        remote == old ? local : remote
    }

    private static func links(_ old: [UUID]?, _ local: [UUID], _ remote: [UUID]) -> [UUID] {
        let previous = Set(old ?? [])
        let l = Set(local), r = Set(remote)
        return Array(l.intersection(r).union(l.union(r).subtracting(previous)))
    }

    /// Absence only means deletion for an ID present in the common ancestor.
    private mutating func rows<T: Equatable>(_ table: Table, _ old: [T], _ l: [T], _ r: [T],
                                          id: KeyPath<T, UUID>, resolve: ((T?, T, T) -> T)? = nil) -> [T] {
        let base = Self.index(old, id), left = Self.index(l, id), right = Self.index(r, id)
        for key in base.keys where left[key] == nil || right[key] == nil { deleted.insert(Tombstone(table, key)) }
        var output: [T] = []
        for key in Set(left.keys).union(right.keys) where !deleted.contains(Tombstone(table, key)) {
            if let a = left[key], let b = right[key] {
                output.append(resolve?(base[key], a, b) ?? Self.pick(base[key], a, b))
            } else if let row = left[key] ?? right[key] {
                output.append(row)
            }
        }
        return output
    }

    private static func index<T>(_ values: [T], _ id: KeyPath<T, UUID>) -> [UUID: T] {
        Dictionary(values.map { ($0[keyPath: id], $0) }, uniquingKeysWith: { first, _ in first })
    }

    private mutating func categories(_ base: Backup, _ local: Backup, _ remote: Backup) -> [Backup.CategoryRecord] {
        let candidates = rows(.category, base.categories, local.categories, remote.categories, id: \.id) { old, l, r in
            // The icon payload is atomic: never combine image bytes with an emoji kind.
            var row = r
            if let old, old.iconKind == r.iconKind, old.systemImage == r.systemImage,
               old.iconEmoji == r.iconEmoji, old.iconImageData == r.iconImageData {
                row = l
            }
            row.name = Self.pick(old?.name, l.name, r.name)
            row.sortOrder = Self.pick(old?.sortOrder, l.sortOrder, r.sortOrder)
            return row
        }
        let live = Set(remote.categories.map(\.id))
        let synced = live.union(base.categories.map(\.id))
        var names = Set<String>()
        var unique: [Backup.CategoryRecord] = []
        for row in candidates.sorted(by: { a, b in
            if a.isBuiltIn != b.isBuiltIn { return a.isBuiltIn }
            if live.contains(a.id) != live.contains(b.id) { return live.contains(a.id) }
            return a.id.uuidString < b.id.uuidString
        }) {
            if names.insert(CategoryNameIdentity.normalized(row.name)).inserted { unique.append(row) }
            // Each new install seeds built-ins with fresh IDs. Discard a local
            // alias without changing the cloud record just to tombstone it.
            else if !row.isBuiltIn || synced.contains(row.id) { deleted.insert(Tombstone(.category, row.id)) }
        }
        unique.sort(by: Self.categoryOrder)
        if Set(unique.map(\.sortOrder)).count < unique.count {
            for i in unique.indices { unique[i].sortOrder = i }
        }
        return unique
    }

    private static func rebind(_ snapshot: inout Backup, to categories: [Backup.CategoryRecord]) {
        let byID = index(categories, \.id)
        let byName = Dictionary(uniqueKeysWithValues: categories.map { (CategoryNameIdentity.normalized($0.name), $0.name) })
        var targets: [String: String] = [:]
        for category in snapshot.categories {
            let name = CategoryNameIdentity.normalized(category.name)
            targets[name] = byID[category.id]?.name ?? byName[name]
        }
        for i in snapshot.prompts.indices {
            let key = CategoryNameIdentity.normalized(snapshot.prompts[i].category)
            if let name = targets[key] ?? categories.first?.name { snapshot.prompts[i].category = name }
        }
        for i in snapshot.smartCollections.indices {
            let key = snapshot.smartCollections[i].category.map(CategoryNameIdentity.normalized)
            snapshot.smartCollections[i].category = key.flatMap { targets[$0] }
        }
    }

    private struct Fork {
        let prompt: PromptRow
        let fromLocal: Bool
    }

    private static func changed(_ a: PromptRow, _ b: PromptRow) -> Bool {
        a.title != b.title || a.content != b.content || a.category != b.category
    }

    private mutating func prompts(_ base: Backup, _ local: Backup, _ remote: Backup,
                                  pending: [UUID: PromptRow], forks: inout [Fork], conflicts: inout [PromptRow]) -> [PromptRow] {
        var old = Self.index(base.prompts, \.id)
        let l = Self.index(local.prompts, \.id), r = Self.index(remote.prompts, \.id)
        // Only a live server row confirms an interrupted initial insert. An
        // unconfirmed upload must not turn the missing row into a deletion.
        for (id, row) in pending where old[id] == nil && r[id] != nil { old[id] = row }
        var output: [PromptRow] = []
        for id in Set(old.keys).union(l.keys).union(r.keys) {
            let key = Tombstone(.prompt, id)
            if let before = old[id], l[id] == nil || r[id] == nil {
                deleted.insert(key)
                if let survivor = l[id] ?? r[id], Self.changed(survivor, before) || survivor.isFavorite != before.isFavorite {
                    forks.append(Fork(prompt: survivor, fromLocal: l[id] != nil))
                }
            } else if !deleted.contains(key) {
                if let a = l[id], let b = r[id] {
                    let before = old[id]
                    var row = b
                    row.title = Self.pick(before?.title, a.title, b.title)
                    row.content = Self.pick(before?.content, a.content, b.content)
                    row.category = Self.pick(before?.category, a.category, b.category)
                    row.isFavorite = Self.pick(before?.isFavorite, a.isFavorite, b.isFavorite)
                    // Save one snapshot only if an actual local text edit lost.
                    if (a.title != row.title && a.title != before?.title) ||
                        (a.content != row.content && a.content != before?.content) ||
                        (a.category != row.category && a.category != before?.category) {
                        conflicts.append(a)
                    }
                    if Self.changed(row, b) || row.isFavorite != b.isFavorite {
                        row.updatedDate = max(a.updatedDate, b.updatedDate)
                    }
                    output.append(row)
                } else if let row = l[id] ?? r[id] { output.append(row) }
            }
        }
        return output
    }

    // A content-addressed ID makes a timed-out successful write safe to repeat.
    private static func stableID(_ key: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        b[6] = (b[6] & 0x0f) | 0x80
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    private static func fingerprint(_ row: PromptRow) throws -> UUID {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return stableID("conflict:" + (try encoder.encode(row)).base64EncodedString())
    }

    private mutating func append(_ forks: [Fork], from local: Backup, remote: Backup, to merged: inout Backup) throws {
        guard !forks.isEmpty else { return }
        var seen = Set(merged.prompts.map(\.id))
        var localIDs: [UUID: UUID] = [:], remoteIDs: [UUID: UUID] = [:]
        let originals = Self.index(local.prompts, \.id), live = Self.index(remote.prompts, \.id)
        for fork in forks {
            var row = fork.prompt
            let source = row.id
            row.id = try Self.fingerprint((fork.fromLocal ? originals[source] : live[source]) ?? row)
            guard !deleted.contains(Tombstone(.prompt, row.id)), seen.insert(row.id).inserted else { continue }
            copySources[row.id] = source
            if fork.fromLocal { localIDs[source] = row.id } else { remoteIDs[source] = row.id }
            row.title += " (Conflict copy)"
            merged.prompts.append(row)
        }
        let indices = Dictionary(uniqueKeysWithValues: merged.tags.enumerated().map { ($0.element.id, $0.offset) })
        for (snapshot, ids) in [(local, localIDs), (remote, remoteIDs)] where !ids.isEmpty {
            Self.appendDetails(from: snapshot, copies: ids, to: &merged)
            for tag in snapshot.tags {
                guard let i = indices[tag.id] else { continue }
                merged.tags[i].promptIDs += tag.promptIDs.compactMap { ids[$0] }
            }
        }
    }

    private static func appendDetails(from snapshot: Backup, copies: [UUID: UUID], to merged: inout Backup,
                                      confirmedMissing missing: Set<String> = []) {
        let versions = Set(merged.versions.map(\.id))
        let variables = Set(merged.variableDefinitions.map(\.id))
        for var row in snapshot.versions {
            guard let copy = copies[row.promptID] else { continue }
            if copy != row.promptID || !missing.contains("version:" + row.id.uuidString) || versions.contains(row.id) {
                row.id = Self.stableID("version:\(copy):\(row.id)")
            }
            row.promptID = copy
            merged.versions.append(row)
        }
        for var row in snapshot.variableDefinitions {
            guard let copy = copies[row.promptID] else { continue }
            if copy != row.promptID || !missing.contains("variable:" + row.id.uuidString) || variables.contains(row.id) {
                row.id = Self.stableID("variable:\(copy):\(row.id)")
            }
            row.promptID = copy
            merged.variableDefinitions.append(row)
        }
    }

    private mutating func cleanLinks(_ merged: inout Backup, preferred: Backup) {
        let prompts = Set(merged.prompts.map(\.id)), tags = Set(merged.tags.map(\.id))
        copySources = copySources.filter { prompts.contains($0.key) }
        for i in merged.tags.indices { merged.tags[i].promptIDs.removeAll { !prompts.contains($0) } }
        for i in merged.smartCollections.indices { merged.smartCollections[i].tagIDs.removeAll { !tags.contains($0) } }
        merged.versions.removeAll {
            guard !prompts.contains($0.promptID) else { return false }
            deleted.insert(Tombstone(.version, $0.id))
            return true
        }
        // Two offline devices can independently initialize the same template field.
        let live = Set(preferred.variableDefinitions.map(\.id))
        var fields = Set<Field>()
        merged.variableDefinitions.sort {
            if live.contains($0.id) != live.contains($1.id) { return live.contains($0.id) }
            return $0.id.uuidString < $1.id.uuidString
        }
        merged.variableDefinitions.removeAll {
            guard prompts.contains($0.promptID), fields.insert(Field(prompt: $0.promptID, name: $0.name)).inserted else {
                deleted.insert(Tombstone(.variable, $0.id))
                return true
            }
            return false
        }
    }

    private static func categoryOrder(_ a: Backup.CategoryRecord, _ b: Backup.CategoryRecord) -> Bool {
        if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
        if a.createdDate != b.createdDate { return a.createdDate < b.createdDate }
        return a.id.uuidString < b.id.uuidString
    }

    private static func ordered(_ value: Backup) -> Backup {
        var result = value
        result.prompts.sort { $0.id.uuidString < $1.id.uuidString }
        result.categories.sort(by: categoryOrder)
        result.versions.sort { $0.id.uuidString < $1.id.uuidString }
        result.tags.sort { $0.id.uuidString < $1.id.uuidString }
        result.smartCollections.sort { $0.id.uuidString < $1.id.uuidString }
        result.variableDefinitions.sort { $0.id.uuidString < $1.id.uuidString }
        for i in result.tags.indices { result.tags[i].promptIDs.sort { $0.uuidString < $1.uuidString } }
        for i in result.smartCollections.indices { result.smartCollections[i].tagIDs.sort { $0.uuidString < $1.uuidString } }
        return result
    }

    private func validate() throws {
        try Self.validateReferences(library)
        guard library.prompts.allSatisfy({ !deleted.contains(Tombstone(.prompt, $0.id)) }),
              library.categories.allSatisfy({ !deleted.contains(Tombstone(.category, $0.id)) }),
              library.tags.allSatisfy({ !deleted.contains(Tombstone(.tag, $0.id)) }),
              library.smartCollections.allSatisfy({ !deleted.contains(Tombstone(.collection, $0.id)) }),
              library.versions.allSatisfy({ !deleted.contains(Tombstone(.version, $0.id)) }),
              library.variableDefinitions.allSatisfy({ !deleted.contains(Tombstone(.variable, $0.id)) })
        else { throw MergeError.inconsistentDeletion }
    }

    // Legacy Mac deletes did not cascade through the UUID arrays or the
    // auxiliary tables. Only repair those dangling links on the device. A bad
    // remote snapshot must fail validation rather than silently prune data.
    private static func normalizedLocal(_ value: Backup) -> Backup {
        var result = value
        let prompts = Set(value.prompts.map(\.id)), tags = Set(value.tags.map(\.id))
        let names = Set(value.categories.map { CategoryNameIdentity.normalized($0.name) })
        result.versions.removeAll { !prompts.contains($0.promptID) }
        result.variableDefinitions.removeAll { !prompts.contains($0.promptID) }
        for i in result.tags.indices { result.tags[i].promptIDs.removeAll { !prompts.contains($0) } }
        for i in result.smartCollections.indices {
            result.smartCollections[i].tagIDs.removeAll { !tags.contains($0) }
            if let name = result.smartCollections[i].category, !names.contains(CategoryNameIdentity.normalized(name)) {
                result.smartCollections[i].category = nil
            }
        }
        return result
    }

    private static func validateReferences(_ value: Backup) throws {
        try BackupService.validate(value)
        let prompts = Set(value.prompts.map(\.id)), tags = Set(value.tags.map(\.id))
        let categories = Set(value.categories.map { CategoryNameIdentity.normalized($0.name) })
        var fields = Set<Field>()
        guard value.categories.allSatisfy({ $0.sortOrder <= Int.max / 2 }),
              value.prompts.allSatisfy({ categories.contains(CategoryNameIdentity.normalized($0.category)) }),
              value.versions.allSatisfy({ prompts.contains($0.promptID) }) else { throw MergeError.invalidReference }
        for tag in value.tags {
            let ids = Set(tag.promptIDs)
            guard ids.count == tag.promptIDs.count, ids.isSubset(of: prompts) else { throw MergeError.invalidReference }
        }
        for rule in value.smartCollections {
            let ids = Set(rule.tagIDs)
            guard ids.count == rule.tagIDs.count, ids.isSubset(of: tags) else { throw MergeError.invalidReference }
            if let name = rule.category, !name.isEmpty, !categories.contains(CategoryNameIdentity.normalized(name)) {
                throw MergeError.invalidReference
            }
        }
        for field in value.variableDefinitions {
            guard prompts.contains(field.promptID), !CategoryNameIdentity.trimmed(field.name).isEmpty,
                  fields.insert(Field(prompt: field.promptID, name: field.name)).inserted else { throw MergeError.invalidReference }
        }
    }
}
