#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Foundation
import CryptoKit
import CloudKit
import SwiftData

/// One account-scoped journal in the same transaction as the six model tables.
/// Only daily bootstrap enables absence detection. Disposable labs require explicit deletes.
@MainActor final class SixStore {
    typealias Rows = LegacyProjection.Records
    typealias Row = LegacyProjection.Row
    enum Problem: Error { case invalidScope, stale, inconsistent, wrongCopy, interrupted, missing }
    // A v1 hold is not a daily conflict, even when the payloads coincide.
    // Keep provenance separate so rechecking v1 cannot resolve a daily dispute.
    struct Legacy: Codable, Equatable {
        var holds: [String:Set<Row>] = [:]
        var seen: Rows = [:]
        var disputed: Set<String> = []
        var approved: Rows = [:]
        var accepted: Rows?
        var batch: Rows?
    }
    // The common ancestor stays in remote until a verified comparison is
    // resolved. Never choose a winner from the unordered v5 quarantine.
    struct Rival: Codable, Equatable {
        var row: Row
        var fields: Data?
        var revision = UUID()
    }
    // Local-only; a replacement is not an edit to any of the six tables.
    struct RestoreFence: Codable {
        let original: Data
        // Missing on older fences: never infer a baseline from the present library.
        let restored: Data?
        let temporary: Bool
    }
    struct Ledger: Codable {
        var restoreFence: RestoreFence?

        var privateGeneration: Data?
        var rivals: [String:Rival]?
        var drafts: [SavedDraft]?
        var removedLinks: [String:Rows]?
        var ancestors: Rows?
        var retiredFields: [String:Set<Data>]?
        var verifiedRestores: Set<String>?
        var legacy: Legacy?
        let scope: String
        // Optional so old disposable probe ledgers decode without gaining daily privileges.
        var dailyJournal: PersistentIdentifier?
        var importing: Data?
        var offset = 0
        var completed: Set<Data> = []
        var known: Rows = [:]
        var queue: Rows = [:]
        var remote: Rows = [:]
        var deferred: Rows = [:]
        var conflicts: [String:Set<Row>] = [:]
        var archived: [String:Set<Row>] = [:]
        var fields: [String:Data] = [:]
        var cursor: CKSyncEngine.State.Serialization?
    }
    let context: ModelContext
    private let journal: ProbeJournal
    private var original: Data
    var state: Ledger
    var revision = UUID()
    var onPending: (() -> Void)?
    var onReceipt: (() -> Void)?
    private(set) var savingLedger = false
    var onChange: (() -> Void)?
    var scope: String { state.scope }
    var isBootstrapped: Bool { state.dailyJournal != nil }
    var pending: Rows { state.importing == nil ? state.queue : [:] }
    var sendable: Rows {
        var held = Set<String>()
        for (parent, links) in state.removedLinks ?? [:] where state.conflicts[parent] != nil {
            held.formUnion(links.keys)
        }
        return pending.filter {
            state.conflicts[$0.key] == nil && state.legacy?.holds[$0.key] == nil &&
                state.deferred[$0.key] == nil && !held.contains($0.key)
        }
    }
    var conflicts: [String:Set<Row>] {
        state.conflicts.merging(state.legacy?.holds ?? [:]) { $0.union($1) }
    }
    var deferred: Rows { state.deferred }
    var cursor: CKSyncEngine.State.Serialization? { state.cursor }
    #if DEBUG
    var failBeforeCommit = false
    #endif
    static func restoreJournal(_ context: ModelContext) throws -> (ProbeJournal, Ledger)? {
        let reader = ModelContext(context.container)
        let disk = try reader.fetch(FetchDescriptor<ProbeJournal>())
        let editor = try context.fetch(FetchDescriptor<ProbeJournal>())
        guard disk.count <= 1, editor.count == disk.count,
              editor.first?.persistentModelID == disk.first?.persistentModelID,
              editor.first?.payload == disk.first?.payload else { throw Problem.stale }
        guard let entry = editor.first else { return nil }
        let ledger = try JSONDecoder().decode(Ledger.self,from:entry.payload)
        if let id = ledger.dailyJournal, id != entry.persistentModelID { throw Problem.wrongCopy }
        return (entry,ledger)
    }

    static func replacementPending(_ context:ModelContext) throws -> Bool {
        guard context.container.schema.entities.contains(where:{$0.name == "ProbeJournal"}) else { return false }
        return try restoreJournal(context)?.1.restoreFence != nil
    }

    // Compare every field of every backed-up row. Only export metadata and
    // nondeterministic fetch order are irrelevant. Preserve nested array order.
    static func libraryDigest(_ input:PromptDockBackup) throws -> Data {
        var b = input
        b.createdAt = Date(timeIntervalSince1970:0); b.appVersion = "local"
        b.prompts.sort { $0.id < $1.id }; b.categories.sort { $0.id < $1.id }
        b.versions.sort { $0.id < $1.id }; b.tags.sort { $0.id < $1.id }
        b.smartCollections.sort { $0.id < $1.id }; b.variableDefinitions.sort { $0.id < $1.id }
        return Data(SHA256.hash(data:try BackupService.encode(b)))
    }

    static func stageReplacement(_ context:ModelContext, original:PromptDockBackup, incoming:PromptDockBackup, undo:Bool) throws {
        guard context.container.schema.entities.contains(where:{$0.name == "ProbeJournal"}) else { return }
        let existing = try restoreJournal(context)
        if let (entry, saved) = existing, let fence = saved.restoreFence {
            guard undo, try libraryDigest(original) == fence.restored, try libraryDigest(incoming) == fence.original,
                  try libraryDigest(BackupService.makeBackup(in:context)) == fence.original else { throw Problem.stale }
            if fence.temporary {
                guard saved.scope == "unsynced-replacement", saved.dailyJournal == nil else { throw Problem.invalidScope }
                context.delete(entry)
            } else {
                var next = saved; next.restoreFence = nil
                entry.payload = try JSONEncoder().encode(next)
            }
        } else {
            var next = existing?.1 ?? Ledger(scope:"unsynced-replacement")
            next.restoreFence = RestoreFence(original:try libraryDigest(original),
                                             restored:try libraryDigest(BackupService.makeBackup(in:context)),
                                             temporary:existing == nil)
            let payload = try JSONEncoder().encode(next)
            if let entry = existing?.0 { entry.payload = payload }
            else { context.insert(ProbeJournal(payload:payload)) }
        }
    }

    init(_ context: ModelContext, scope: String) throws {
        guard !scope.isEmpty, !context.hasChanges else { throw Problem.invalidScope }
        self.context = context
        let journals = try context.fetch(FetchDescriptor<ProbeJournal>())
        guard journals.count <= 1 else { throw Problem.inconsistent }
        if let saved = journals.first {
            journal = saved; original = saved.payload
            state = try JSONDecoder().decode(Ledger.self,from:original)
            guard state.restoreFence == nil else { throw Problem.interrupted }
            guard state.scope == scope else { throw Problem.invalidScope }
            if let id = state.dailyJournal, id != saved.persistentModelID { throw Problem.wrongCopy }
        } else {
            let fresh = Ledger(scope:scope)
            state = fresh; original = try JSONEncoder().encode(fresh)
            journal = ProbeJournal(payload:original)
            context.insert(journal)
            do { try context.save() } catch { context.rollback(); throw error }
        }
    }
    func check(migrating: Bool = false) throws {
        guard state.restoreFence == nil, journal.payload == original, !context.hasChanges else { throw Problem.stale }
        if let id = state.dailyJournal, id != journal.persistentModelID { throw Problem.wrongCopy }
        guard migrating || state.importing == nil else { throw Problem.interrupted }
    }
    func commit(_ proposed: Ledger, defaultsOnly: Bool = false, stage: () throws -> Void = {}) throws {
        var next = proposed
        // A history preview cannot authorize overwriting a later edit. Rotate
        // only affected draft handles; keep stable identities across receipts.
        if let drafts = proposed.drafts, !drafts.isEmpty {
            next.drafts = drafts.map { draft in
                let key = "prompt:" + draft.prompt.id.uuidString
                guard state.known[key] != proposed.known[key] else { return draft }
                return SavedDraft(id: UUID(), prompt: draft.prompt, date: draft.date)
            }
        }
        let beforeRevision = revision
        let before = sendable
        let receiptsChanged = state.remote != next.remote
        do {
            try stage()
            if next.dailyJournal != nil, defaultsOnly || next.known != state.known || next.removedLinks != state.removedLinks {
                try checkpointDefaults(in: &next)
            }
            if defaultsOnly, next.privateGeneration == state.privateGeneration { return }
            let data = try JSONEncoder().encode(next)
            journal.payload = data
            #if DEBUG
            if failBeforeCommit { throw Problem.interrupted }
            #endif
            savingLedger = true
            defer { savingLedger = false }
            try context.save()
            // Cursor-only engine callbacks do not invalidate a preview. Any row,
            // hold, or server identity change does, even if later reversed.
            if next.known != state.known || next.remote != state.remote || next.queue != state.queue ||
                next.legacy != state.legacy || next.conflicts != state.conflicts ||
                next.fields != state.fields || next.rivals != state.rivals || next.drafts != state.drafts ||
                next.deferred != state.deferred { revision = UUID() }
            let oldGeneration = state.privateGeneration
            original = data; state = next
            if oldGeneration != next.privateGeneration { Self.discardVault(oldGeneration) }
        } catch {
            if next.privateGeneration != state.privateGeneration { Self.discardVault(next.privateGeneration) }
            context.rollback(); throw error
        }
        if sendable != before { onPending?() }
        if receiptsChanged { onReceipt?() }
        if beforeRevision != revision { onChange?() }
    }
    func local() throws -> Rows {
        try LegacyProjection.project(CloudLibrary(library:BackupService.makeBackup(in:context)))
    }
    /// Read an independent, committed view. A stale editor context, a detached journal,
    /// or a failed/invalid fetch must not be mistaken for a saved removal.
    func committedLibrary() throws -> CloudLibrary {
        let reader = ModelContext(context.container)
        let journals = try reader.fetch(FetchDescriptor<ProbeJournal>())
        guard journals.count == 1, journals.first?.persistentModelID == journal.persistentModelID,
              journals.first?.payload == original else { throw Problem.stale }
        let snapshot = try BackupService.makeBackup(in: reader)
        return CloudLibrary(library: snapshot)
    }

    enum LegacyRead { case notApplicable, missing, found(CloudLibrary) }
    /// The caller verifies the checkpoint owner and makes a safety copy first.
    /// Never install legacy live rows over the editor database. In particular, a
    /// timed-out candidate or pending insert isn't proof that the server saved it.
    func bootstrapDaily(baseline: CloudLibrary?, pending: [UUID: PromptDockBackup.PromptRecord]?,
                        candidate: CloudLibrary?, legacyRead: LegacyRead = .notApplicable) throws {
        try check()
        if state.dailyJournal != nil { try capture(); return }
        guard state.completed.isEmpty, state.known.isEmpty, state.queue.isEmpty,
              state.remote.isEmpty, state.conflicts.isEmpty, state.deferred.isEmpty,
              state.fields.isEmpty, state.cursor == nil else { throw Problem.inconsistent }
        let local = try LegacyProjection.project(committedLibrary())
        let base = try baseline.map(LegacyProjection.project) ?? [:]
        let proposed = try candidate.map(LegacyProjection.project) ?? [:]
        let inserts = try LegacyProjection.projectPending(pending ?? [:])
        var next = state
        next.dailyJournal = journal.persistentModelID
        next.ancestors = base.filter { $0.key.hasPrefix("prompt:") }
        next.known = local
        next.queue = local

        // Explicit tombstones outrank stale copies. Keep any colliding local row
        // intact for review, but never let capture re-upload it as a live record.
        for source in [base, proposed] {
            for (key, row) in source where row == .tombstone {
                if let current = local[key] { next.conflicts[key, default: []].insert(current) }
                next.known[key] = .tombstone
                next.queue[key] = .tombstone
            }
        }
        // Missing legacy IDs are ambiguous (e.g. a replacement store). Preserve
        // the evidence without inventing either a delete or a new live upload.
        for (key, row) in base where row != .tombstone && local[key] == nil && next.known[key] == nil {
            next.conflicts[key, default: []].insert(row)
        }
        for source in [proposed, inserts] {
            for (key, row) in source where row != .tombstone && row != next.known[key] {
                next.conflicts[key, default: []].insert(row)
            }
        }
        try reconcile(&next, base: base, evidence: legacyRead)
        try commit(next)
    }

    struct Review: Equatable {
        let keys: Set<String>
        var count: Int { keys.count }
        let conflicts: Int
        let deleted: Int
        fileprivate let revision: UUID
        fileprivate let scope: String
        fileprivate let baseline: Rows
    }

    /// Compare snapshots without applying v1 to SwiftData. A missing record and
    /// an omitted ID in a *present* record are different kinds of evidence.
    private func reconcile(_ next: inout Ledger, base: Rows, evidence: LegacyRead) throws {
        var legacy = next.legacy ?? Legacy()
        let incoming: Rows?
        switch evidence {
        case .notApplicable: return
        case .missing: incoming = nil
        case .found(let snapshot): incoming = try LegacyProjection.project(snapshot)
        }
        let keys = Set(base.keys).union(legacy.seen.keys).union((incoming ?? [:]).keys)
        for key in keys {
            let current = next.known[key]
            let old = legacy.seen[key] ?? base[key]
            let row = incoming?[key]
            if let row { legacy.seen[key] = row }
            if let row, legacy.accepted?[key] == row { continue }
            if row != nil { legacy.accepted?[key] = nil }
            // Deletion evidence must survive disappearance of the old record,
            // and even a later stale client that writes a live copy over it.
            if row == .tombstone || old == .tombstone || base[key] == .tombstone ||
                legacy.holds[key]?.contains(.tombstone) == true {
                legacy.approved[key] = nil
                if current != .tombstone || (row != nil && row != .tombstone) {
                    legacy.holds[key, default: []].insert(.tombstone)
                    if let row { legacy.holds[key, default: []].insert(row) }
                    legacy.disputed.insert(key)
                } else if row == .tombstone {
                    if let previous = legacy.holds.removeValue(forKey: key) {
                        next.archived[key, default: []].formUnion(previous)
                    }
                    legacy.disputed.remove(key)
                }
                continue
            }
            if let row {
                legacy.approved[key] = nil
                if current != nil && (current == row || row == base[key]) {
                    // A true concurrent revision may not be lost just because
                    // another client later rolled the old snapshot back.
                    if let previous = legacy.holds.removeValue(forKey: key) {
                        next.archived[key, default: []].formUnion(previous)
                    }
                    legacy.disputed.remove(key)
                } else {
                    legacy.holds[key, default: []].insert(row)
                    legacy.disputed.insert(key)
                }
            } else if let old {
                if incoming != nil {
                    legacy.disputed.insert(key)
                } else if !legacy.disputed.contains(key), current != nil,
                          next.remote[key] != nil || next.rivals?[key] != nil || next.deferred[key] != nil ||
                          legacy.approved[key] == current ||
                          (current == .tombstone && legacy.holds[key] == nil) {
                    legacy.holds[key] = nil
                    continue
                }
                legacy.holds[key, default: []].insert(old)
            }
        }
        next.legacy = legacy
    }

    /// The caller must verify the account and individually check every preview
    /// key in the daily zone before passing the preview back for confirmation.
    func reviewLegacy(baseline: CloudLibrary?, evidence: LegacyRead, confirming: Review? = nil) throws -> Review {
        guard isBootstrapped else { throw Problem.invalidScope }
        try check()
        let snapshot = try committedLibrary()
        try capture(rows: LegacyProjection.project(snapshot))
        let base = try baseline.map(LegacyProjection.project) ?? [:]
        var next = state
        if next.ancestors == nil, baseline != nil {
            next.ancestors = base.filter { $0.key.hasPrefix("prompt:") && next.remote[$0.key] == nil }
        }
        try reconcile(&next, base: base, evidence: evidence)
        if confirming != nil {
            guard case .missing = evidence, next.legacy == state.legacy else {
                // Never release an old hold on a failed confirmation. Still
                // remember any new competing revision (especially a delete).
                if var updated = next.legacy, let previous = state.legacy {
                    updated.holds.merge(previous.holds) { $0.union($1) }
                    updated.disputed.formUnion(previous.disputed)
                    next.legacy = updated
                    if updated != previous { try commit(next) }
                }
                revision = UUID()
                throw Problem.stale
            }
        } else if next.legacy != state.legacy || next.archived != state.archived || next.ancestors != state.ancestors {
            try commit(next)
        }
        var legacy = next.legacy ?? Legacy()
        var keys = Set<String>()
        if case .missing = evidence {
            let eligible = Set(legacy.holds.keys.filter { key in
                guard case .live? = base[key], case .live? = next.known[key] else { return false }
                return !legacy.disputed.contains(key) && next.queue[key] == next.known[key] &&
                    next.remote[key] == nil && next.fields[key] == nil &&
                    next.deferred[key] == nil && next.conflicts[key] == nil
            })
            let blocked = Set(legacy.holds.keys).union(next.conflicts.keys).union(next.deferred.keys).subtracting(eligible)
            let confirmed = Set(next.remote.keys.filter { next.remote[$0] == next.known[$0] && next.queue[$0] == nil })
            keys = linkedKeys(in: snapshot.library, eligible: eligible, blocked: blocked, confirmed: confirmed)
        }
        func review() -> Review {
            let held = Set(legacy.holds.keys).union(next.conflicts.keys).subtracting(keys)
            let deleted = held.filter { key in
                next.known[key] == .tombstone || next.conflicts[key]?.contains(.tombstone) == true ||
                    legacy.holds[key]?.contains(.tombstone) == true
            }.count
            return Review(keys: keys, conflicts: held.count, deleted: deleted,
                          revision: revision, scope: scope, baseline: base)
        }
        if let confirming {
            guard confirming.count > 0, confirming == review() else { throw Problem.stale }
            var batch = (legacy.batch ?? [:]).filter { next.queue[$0.key] == $0.value && legacy.approved[$0.key] == $0.value }
            batch.merge(next.queue.filter { keys.contains($0.key) }) { _, current in current }
            legacy.batch = batch
            for key in keys {
                legacy.approved[key] = next.known[key]
                legacy.holds[key] = nil
            }
            next.legacy = legacy
            try commit(next)
            keys.removeAll()
        }
        return review()
    }

    // Only include records belonging to these prompts. In particular, don't
    // publish a shared tag referencing a second, unresolved prompt.
    private func linkedKeys(in backup: PromptDockBackup, eligible: Set<String>, blocked: Set<String>, confirmed: Set<String>) -> Set<String> {
        let unavailable = Set(backup.categories.filter { blocked.contains("category:" + $0.id.uuidString) }
            .map { CategoryNameIdentity.normalized($0.name) })
        let prompts = backup.prompts.filter {
            let key = "prompt:" + $0.id.uuidString
            return (eligible.contains(key) || confirmed.contains(key)) && !blocked.contains(key) && !unavailable.contains(CategoryNameIdentity.normalized($0.category))
        }
        let ids = Set(prompts.map(\.id))
        let names = Set(prompts.map { CategoryNameIdentity.normalized($0.category) })
        var keys = Set(ids.map { "prompt:" + $0.uuidString })
        for row in backup.categories where names.contains(CategoryNameIdentity.normalized(row.name)) {
            keys.insert("category:" + row.id.uuidString)
        }
        for row in backup.versions where ids.contains(row.promptID) { keys.insert("version:" + row.id.uuidString) }
        for row in backup.variableDefinitions where ids.contains(row.promptID) { keys.insert("variable:" + row.id.uuidString) }
        for row in backup.tags where !row.promptIDs.isEmpty && Set(row.promptIDs).isSubset(of: ids) &&
            !blocked.contains("tag:" + row.id.uuidString) {
            keys.insert("tag:" + row.id.uuidString)
        }
        for row in backup.smartCollections where !row.tagIDs.isEmpty &&
            row.tagIDs.allSatisfy({ keys.contains("tag:" + $0.uuidString) }) &&
            (row.category.map { names.contains(CategoryNameIdentity.normalized($0)) } ?? true) {
            keys.insert("collection:" + row.id.uuidString)
        }
        return keys.intersection(eligible)
    }

    #if DEBUG
    @discardableResult func migrate(copy: Data, limit: Int = 200) throws -> Bool {
        try check(migrating:true)
        let digest = Data(SHA256.hash(data:copy))
        guard state.dailyJournal == nil, limit > 0, state.importing == nil || state.importing == digest else { throw Problem.wrongCopy }
        if state.completed.contains(digest) { return true }
        let source = try BackupService.decode(copy)
        let incoming = try LegacyProjection.project(CloudLibrary(library:source))
        let order = ["category:","prompt:","version:","variable:","tag:","collection:"]
        let keys = order.flatMap { prefix in incoming.keys.filter { $0.hasPrefix(prefix) }.sorted() }
        let existing = try local()
        guard keys.count == incoming.count, state.offset <= keys.count else { throw Problem.inconsistent }
        var next = state
        next.importing = digest
        let end = state.offset + min(limit, keys.count-state.offset)
        var stage = Rows()
        for key in keys[state.offset..<end] {
            guard let row = incoming[key] else { throw Problem.inconsistent }
            if let current = existing[key] ?? state.known[key] {
                if current != row { next.conflicts[key,default:[]].insert(row) }
                continue
            }
            stage[key] = row; next.known[key] = row; next.queue[key] = row
        }
        let defaults = Dictionary(uniqueKeysWithValues:source.variableDefinitions.compactMap { item -> (UUID,String)? in
            stage["variable:"+item.id.uuidString] == nil ? nil : (item.id,item.defaultValue)
        })
        let complete = end == keys.count
        next.offset = complete ? 0 : end
        if complete { next.completed.insert(digest); next.importing = nil }
        try commit(next) {
            try SixApply.stage(stage,in:context)
            try SixApply.restoreDefaults(defaults,in:context)
        }
        return complete
    }
    #endif

    /// Recover saved editor commits even when the process died before enqueue.
    func capture() throws {
        try check()
        try capture(rows: state.dailyJournal == nil ? local() : LegacyProjection.project(committedLibrary()))
        if isBootstrapped, !state.deferred.isEmpty { try receiveDaily([:], fields: [:]) }
    }
    func capture(rows: Rows) throws {
        if state.dailyJournal != nil {
            guard try Self.restoreJournal(context)?.0.payload == original, state.restoreFence == nil else { throw Problem.stale }
        }
        var next = state, changed = false
        if state.dailyJournal != nil {
            let live = state.known.filter { $0.value != .tombstone }
            let removed = live.filter { rows[$0.key] == nil }
            if !removed.isEmpty {
                // Refuse a store reset, replacement, or a wholesale prompt wipe
                // disguised by a surviving set of seeded categories.
                let prompts = live.keys.filter { $0.hasPrefix("prompt:") }
                guard removed.count < live.count,
                      prompts.count < 2 || prompts.contains(where: { rows[$0] != nil })
                else { throw Problem.inconsistent }
                for key in removed.keys where key.hasPrefix("prompt:") {
                    try Self.rememberLinks(for: key, from: live, in: &next)
                }
                for (key, previous) in removed {
                    next.archived[key, default: []].insert(previous)
                    next.known[key] = .tombstone
                    next.queue[key] = .tombstone
                    // Leave deferred server evidence intact; receiveDaily can
                    // compare this newly saved delete with the verified row.
                }
                changed = true
            }
        }
        for (key,row) in rows where row != state.known[key] {
            if state.known[key] == .tombstone {
                guard next.conflicts[key,default:[]].insert(row).inserted else { continue }
            } else {
                if let previous = state.known[key], state.legacy?.holds[key] != nil || state.conflicts[key] != nil {
                    next.archived[key, default: []].insert(previous)
                }
                next.queue[key] = row; next.known[key] = row
            }
            changed = true
        }
        if changed {
            // Approval covers exactly one revision, not later edits or deletes.
            if var legacy = next.legacy {
                for (key, row) in legacy.approved where next.known[key] != row {
                    legacy.approved[key] = nil
                    if next.remote[key] == nil { legacy.holds[key, default: []].insert(row) }
                }
                next.legacy = legacy
            }
            // Re-evaluate an existing comparison against the new local value,
            // including the case where the editor just matched the server.
            for (key, rival) in next.rivals ?? [:] where next.known[key] != state.known[key] {
                next.rivals?[key]?.revision = UUID()
                if let current = next.known[key], next.legacy?.holds[key] == nil,
                   let merged = try Self.mergePrompt(key: key, base: next.remote[key] ?? next.ancestors?[key],
                                                     local: current, server: rival.row) {
                    if merged == current {
                        next.remote[key] = rival.row
                        next.queue[key] = current == rival.row ? nil : current
                    } else { next.deferred[key] = rival.row }
                    next.conflicts[key] = nil; next.rivals?[key] = nil
                }
            }
            try commit(next)
        } else if isBootstrapped, state.privateGeneration != nil || rows.keys.contains(where: { $0.hasPrefix("variable:") }) {
            // Editing only a default does not change any projected row.
            try commit(next, defaultsOnly: true)
        }
    }
    func delete(_ key:String) throws { try deleteMany([key]) }
    func isDeleted(_ key:String) -> Bool { state.known[key] == .tombstone }
    func deleteMany(_ keys: Set<String>) throws {
        try capture()
        let existing = try local()
        guard !keys.isEmpty, keys.allSatisfy({ existing[$0] != nil && state.conflicts[$0] == nil && state.legacy?.holds[$0] == nil && state.deferred[$0] == nil })
        else { throw Problem.missing }
        let changes = Rows(uniqueKeysWithValues: keys.map { ($0, Row.tombstone) })
        var next = state
        if isBootstrapped {
            for key in keys where key.hasPrefix("prompt:") {
                try Self.rememberLinks(for: key, from: existing, in: &next)
            }
        }
        next.queue.merge(changes) { _, new in new }
        next.known.merge(changes) { _, new in new }
        try commit(next) { try SixApply.stage(changes, in: context) }
    }
    var outstandingBatch: Rows? {
        guard let batch = state.legacy?.batch, !batch.isEmpty,
              batch.contains(where: { state.queue[$0.key] == $0.value && state.legacy?.approved[$0.key] == $0.value }) else { return nil }
        return batch
    }
    func receiptCount(_ rows: Rows) -> Int {
        rows.filter { state.remote[$0.key] == $0.value && state.queue[$0.key] == nil &&
            state.conflicts[$0.key] == nil && state.legacy?.holds[$0.key] == nil }.count
    }
    func acknowledged(_ rows: Rows) -> Bool {
        !rows.isEmpty && rows.allSatisfy {
            state.remote[$0.key] == $0.value && state.queue[$0.key] == nil &&
                state.conflicts[$0.key] == nil && state.legacy?.holds[$0.key] == nil
        }
    }
    func acknowledge(_ rows: Rows, fields: [String: Data] = [:]) throws {
        try capture()
        var next = state
        for (key,row) in rows {
            if isBootstrapped {
                guard !Self.retired(fields[key], for: key, in: next), next.rivals?[key] == nil,
                      next.deferred[key] == nil else { continue }
                if next.remote[key] != row || fields[key] != nil {
                    Self.rememberFields(fields[key], for: key, in: &next)
                }
                next.ancestors?[key] = nil
            }
            // A completed save is the new server base, even if a second local
            // edit arrived while this revision was in flight.
            next.remote[key] = row
            next.legacy?.approved[key] = nil
            if !isBootstrapped, let data = fields[key] { next.fields[key] = data }
            if next.queue[key] == row {
                next.queue[key] = nil
                if row != .tombstone { next.removedLinks?[key] = nil }
            }
        }
        try commit(next)
    }
    func receive(_ rows: Rows, fields: [String: Data] = [:]) throws {
        try capture()
        if isBootstrapped { return try receiveDaily(rows, fields: fields) }
        var next = state
        for (key,row) in rows {
            if next.remote[key] == row {
                if let data = fields[key], next.deferred[key] == nil { next.fields[key] = data }
                continue
            }
            if let local = next.queue[key], local != row {
                next.conflicts[key,default:[]].insert(row); continue
            }
            if next.known[key] == .tombstone && row != .tombstone {
                next.conflicts[key,default:[]].insert(row); continue
            }
            if let previous = next.deferred[key], previous != row { next.conflicts[key,default:[]].insert(previous) }
            next.deferred[key] = row
            if let data = fields[key] { next.fields[key] = data }
        }
        for (key,row) in next.deferred {
            if let local = next.queue[key], local != row {
                next.conflicts[key,default:[]].insert(row)
                next.deferred[key] = nil
            }
        }
        var batch = next.deferred.filter { next.legacy?.holds[$0.key] == nil }
        guard !batch.isEmpty else { try commit(next); return }
        do { try SixApply.stage(batch, in: context) }
        catch {
            context.rollback()
            // Keep linked changes together, but don't let an orphan indefinitely
            // block edits to existing prompts. Probe each independently without
            // saving, then validate and commit the accepted subset as one unit.
            batch.removeAll()
            for (key, row) in next.deferred where key.hasPrefix("prompt:") && next.legacy?.holds[key] == nil {
                guard case .live = row, case .live? = next.known[key], next.conflicts[key] == nil else { continue }
                let probe = ModelContext(context.container)
                defer { probe.rollback() }
                do { try SixApply.stage([key: row], in: probe) }
                catch { continue }
                batch[key] = row
            }
            guard !batch.isEmpty else { try commit(next); return }
            do { try SixApply.stage(batch, in: context) }
            catch {
                context.rollback()
                try commit(next)
                return
            }
        }
        for (key,row) in batch {
            next.known[key] = row; next.remote[key] = row
            next.deferred[key] = nil
            if next.queue[key] == row { next.queue[key] = nil }
        }
        try commit(next)
    }
    func restore(_ row:Row, for key:String) throws {
        try capture()
        guard !isBootstrapped, state.conflicts[key]?.contains(row) == true else { throw Problem.missing }
        var next = state
        next.conflicts[key]?.remove(row)
        if next.conflicts[key]?.isEmpty == true { next.conflicts[key] = nil }
        if let previous = state.known[key], previous != row { next.archived[key,default:[]].insert(previous) }
        next.known[key] = row; next.queue[key] = row; next.deferred[key] = nil
        try commit(next) { try SixApply.stage([key:row],in:context) }
    }
    var archived: [String:Set<Row>] { state.archived }
    func systemFields(_ key:String) -> Data? { state.fields[key] }
    func putSystemFields(_ fields:[String:Data]) throws {
        try check(); var next = state; next.fields.merge(fields) { _,new in new }; try commit(next)
    }
    func setCursor(_ value:CKSyncEngine.State.Serialization) throws {
        try check(); var next = state; next.cursor = value; try commit(next)
    }
}
#endif

#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
extension SixStore {
    static func dailyExclusions(in context: ModelContext, account: String) throws -> Set<UUID> {
        guard context.container.schema.entities.contains(where: { $0.name == "ProbeJournal" }) else { return [] }
        let entries = try context.fetch(FetchDescriptor<ProbeJournal>())
        guard let journal = entries.first else { return [] }
        let saved = try JSONDecoder().decode(Ledger.self, from: journal.payload)
        guard entries.count == 1, saved.dailyJournal == journal.persistentModelID,
              saved.scope == SixBridge.dailyScope(account: account, environment: DailyRows.environment) else { throw Problem.invalidScope }
        let deleted = Set(saved.known.filter { $0.value == .tombstone }.keys)
            .union(saved.conflicts.filter { $0.value.contains(.tombstone) }.keys)
            .union((saved.legacy?.holds ?? [:]).filter { $0.value.contains(.tombstone) }.keys)
        return Set(deleted.compactMap { key in
            guard key.hasPrefix("prompt:") else { return nil }
            return UUID(uuidString: String(key.dropFirst(7)))
        })
    }
}
#endif
