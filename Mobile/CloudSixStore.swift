#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation
import CryptoKit
import CloudKit
import SwiftData

/// One journal per disposable, account-scoped store. An input copy is immutable:
/// never open or modify the original database, nor infer a deletion from absence.
@MainActor final class SixStore {
    typealias Rows = LegacyProjection.Records
    typealias Row = LegacyProjection.Row
    private enum Problem: Error { case invalidScope, stale, inconsistent, wrongCopy, interrupted, missing }
    private struct Ledger: Codable {
        let scope: String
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
    private let context: ModelContext
    private let journal: ProbeJournal
    private var original: Data
    private var state: Ledger
    var onPending: (() -> Void)?
    var scope: String { state.scope }
    var pending: Rows { state.importing == nil ? state.queue : [:] }
    var sendable: Rows { pending.filter { state.conflicts[$0.key] == nil } }
    var conflicts: [String:Set<Row>] { state.conflicts }
    var deferred: Rows { state.deferred }
    var cursor: CKSyncEngine.State.Serialization? { state.cursor }
    var failBeforeCommit = false
    init(_ context: ModelContext, scope: String) throws {
        guard !scope.isEmpty, !context.hasChanges else { throw Problem.invalidScope }
        self.context = context
        let journals = try context.fetch(FetchDescriptor<ProbeJournal>())
        guard journals.count <= 1 else { throw Problem.inconsistent }
        if let saved = journals.first {
            journal = saved; original = saved.payload
            state = try JSONDecoder().decode(Ledger.self,from:original)
            guard state.scope == scope else { throw Problem.invalidScope }
        } else {
            let fresh = Ledger(scope:scope)
            state = fresh; original = try JSONEncoder().encode(fresh)
            journal = ProbeJournal(payload:original)
            context.insert(journal)
            do { try context.save() } catch { context.rollback(); throw error }
        }
    }
    private func check(migrating: Bool = false) throws {
        guard journal.payload == original, !context.hasChanges else { throw Problem.stale }
        guard migrating || state.importing == nil else { throw Problem.interrupted }
    }
    private func commit(_ next: Ledger, stage: () throws -> Void = {}) throws {
        let before = sendable
        do {
            try stage()
            let data = try JSONEncoder().encode(next)
            journal.payload = data
            if failBeforeCommit { throw Problem.interrupted }
            try context.save()
            original = data; state = next
        } catch { context.rollback(); throw error }
        if sendable != before { onPending?() }
    }
    private func local() throws -> Rows {
        try LegacyProjection.project(CloudLibrary(library:BackupService.makeBackup(in:context)))
    }
    @discardableResult func migrate(copy: Data, limit: Int = 200) throws -> Bool {
        try check(migrating:true)
        let digest = Data(SHA256.hash(data:copy))
        guard limit > 0, state.importing == nil || state.importing == digest else { throw Problem.wrongCopy }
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
    /// Recover saved editor commits even when the process died before enqueue.
    func capture() throws {
        try check()
        let rows = try local()
        var next = state, changed = false
        for (key,row) in rows where row != state.known[key] {
            if state.known[key] == .tombstone { next.conflicts[key,default:[]].insert(row) }
            else { next.queue[key] = row; next.known[key] = row }
            changed = true
        }
        if changed { try commit(next) }
    }
    func delete(_ key:String) throws { try deleteMany([key]) }
    func isDeleted(_ key:String) -> Bool { state.known[key] == .tombstone }
    func deleteMany(_ keys: Set<String>) throws {
        try capture()
        let existing = try local()
        guard !keys.isEmpty, keys.allSatisfy({ existing[$0] != nil && state.conflicts[$0] == nil && state.deferred[$0] == nil })
        else { throw Problem.missing }
        let changes = Rows(uniqueKeysWithValues: keys.map { ($0, Row.tombstone) })
        var next = state
        next.queue.merge(changes) { _, new in new }
        next.known.merge(changes) { _, new in new }
        try commit(next) { try SixApply.stage(changes, in: context) }
    }
    func acknowledge(_ rows:Rows) throws {
        try capture()
        var next = state
        for (key,row) in rows where next.queue[key] == row {
            next.remote[key] = row; next.queue[key] = nil
        }
        try commit(next)
    }
    func receive(_ rows:Rows) throws {
        try capture()
        var next = state
        for (key,row) in rows {
            if next.remote[key] == row { continue }
            if let local = next.queue[key], local != row {
                next.conflicts[key,default:[]].insert(row); continue
            }
            if next.known[key] == .tombstone && row != .tombstone {
                next.conflicts[key,default:[]].insert(row); continue
            }
            if let previous = next.deferred[key], previous != row { next.conflicts[key,default:[]].insert(previous) }
            next.deferred[key] = row
        }
        for (key,row) in next.deferred {
            if let local = next.queue[key], local != row {
                next.conflicts[key,default:[]].insert(row)
                next.deferred[key] = nil
            }
        }
        let batch = next.deferred
        guard !batch.isEmpty else { try commit(next); return }
        // All references must resolve against the pre-existing rows + this batch.
        // On failure persist the batch, never advance its applied baseline.
        do { try SixApply.stage(batch,in:context) }
        catch {
            context.rollback()
            try commit(next)
            return
        }
        for (key,row) in batch {
            next.known[key] = row; next.remote[key] = row
            if next.queue[key] == row { next.queue[key] = nil }
        }
        next.deferred.removeAll()
        try commit(next)
    }
    func restore(_ row:Row, for key:String) throws {
        try capture()
        guard state.conflicts[key]?.contains(row) == true else { throw Problem.missing }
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
