#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
#if DEBUG
import CloudKit
#endif
import Foundation
import SwiftData

// Local metadata lives alongside the library, outside the six exported models.
@Model final class ProbeJournal {
    @Attribute(.unique) var slot: String
    var payload: Data
    init(payload: Data) { self.slot = "local-probe"; self.payload = payload }
}

#if DEBUG
// Isolated research path. No global store, engine, subscriptions or server writes.
@MainActor final class PromptOutbox {
    typealias Row = PromptDockBackup.PromptRecord
    typealias Change = CKSyncEngine.PendingRecordZoneChange
    struct Scope: Codable, Equatable {
        var container: String = "OfflineFixture"
        var owner: String
        var environment: String
        var storeID: UUID
        var protocolVersion: Int = 1
    }
    private enum Problem: Error { case stale, unsafe, invalidStore }

    // Local save is authoritative. A transaction with a delete marker distinguishes
    // an explicit delete from a missing row, empty store or partial fetch.
    private struct Ledger: Codable {
        var scope: Scope
        var acknowledged: [UUID: Row] = [:]
        var deleting: Set<UUID> = []
        var deleted: Set<UUID> = []
        var recovery: [UUID: [Row]] = [:]
        var removed: [UUID: Row] = [:]
        var engineState: CKSyncEngine.State.Serialization?
    }


    private let context: ModelContext
    private let journal: ProbeJournal
    private var original: Data
    private var ledger: Ledger
    private(set) var generation = UUID()
    private var active = false
    private let zone = CKRecordZone.ID(zoneName: "LocalProbe", ownerName: CKCurrentUserDefaultName)
    init(_ context: ModelContext, scope: Scope) throws {
        guard !context.hasChanges, !scope.owner.isEmpty else { throw Problem.unsafe }
        self.context = context
        let found = try context.fetch(FetchDescriptor<ProbeJournal>())
        guard found.count <= 1 else { throw Problem.invalidStore }
        if let existing = found.first {
            journal = existing
            original = existing.payload
            ledger = try JSONDecoder().decode(Ledger.self, from: existing.payload)
        } else {
            let initial = Ledger(scope: scope)
            let bytes = try JSONEncoder().encode(initial)
            let entry = ProbeJournal(payload: bytes)
            journal = entry
            original = bytes
            ledger = initial
            context.insert(entry)
            do { try context.save() } catch { context.rollback(); throw error }
        }
        guard ledger.scope == scope else { throw Problem.stale }
        try select(scope.owner)
    }
    func select(_ account: String?) throws {
        generation = UUID()
        active = false
        guard let account, !account.isEmpty, account == ledger.scope.owner else { throw Problem.stale }
        active = true
    }
    // The prompt and journal share one store and one synchronous commit.
    // An injected failure here exercises rollback without killing the host.
    var interruptBeforeCommit = false
    private func save(_ next: Ledger) throws {
        do {
            guard journal.payload == original else { throw Problem.stale }
            let bytes = try JSONEncoder().encode(next)
            journal.payload = bytes
            if interruptBeforeCommit { throw Problem.unsafe }
            try context.save()
            original = bytes
            ledger = next
        } catch {
            context.rollback()
            throw error
        }
    }
    func delete(_ key: UUID) throws {
        guard active, !context.hasChanges, !ledger.deleted.contains(key),
              !ledger.deleting.contains(key) else { throw Problem.unsafe }
        let items = try context.fetch(FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == key }))
        guard items.count == 1, let item = items.first else { throw Problem.invalidStore }
        var next = ledger
        next.removed[key] = Self.project(item)
        next.deleting.insert(key) // even an unconfirmed create may already be in flight
        context.delete(item)
        try save(next)
    }
    func recovery(_ key: UUID) throws -> [Row] {
        guard active, journal.payload == original else { throw Problem.stale }
        return ledger.recovery[key] ?? []
    }
    private func preserve(_ incoming: Row) throws {
        let key = incoming.id
        guard incoming != ledger.acknowledged[key], incoming != ledger.removed[key],
              ledger.recovery[key]?.contains(incoming) != true else { return }
        var next = ledger
        next.recovery[key, default: []].append(incoming)
        try save(next)
    }
    func acknowledge(_ sent: Row, session: UUID) throws {
        try acknowledge([sent], session: session)
    }
    func acknowledge(_ sent: [Row], session: UUID) throws {
        guard active, !context.hasChanges, session == generation else { throw Problem.stale }
        var next = ledger
        for row in sent {
            guard !next.deleted.contains(row.id), !next.deleting.contains(row.id) else { throw Problem.stale }
            next.acknowledged[row.id] = row
        } // never use a newer unsent edit
        try save(next)
    }
    func id(_ key: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: "prompt:" + key.uuidString, zoneID: zone)
    }
    func pending(_ context: ModelContext) throws -> Set<Change> {
        guard active, context === self.context, journal.payload == original, !context.hasChanges else { throw Problem.unsafe }
        // Crash repair scan on launch only; no encoding of other tables or assets.
        let rows = try context.fetch(FetchDescriptor<Prompt>()).map(Self.project)
        let present = Set(rows.map(\.id))
        guard present.count == rows.count else { throw Problem.invalidStore }
        var result = Set<Change>()
        for row in rows where ledger.acknowledged[row.id] != row && !ledger.deleted.contains(row.id) {
            result.insert(.saveRecord(id(row.id)))
        }
        for key in ledger.deleting.subtracting(present) {
            result.insert(.deleteRecord(id(key)))
        }
        return result
    }

    static func project(_ item: Prompt) -> Row {
        Row(id: item.id, title: item.title, category: item.category, content: item.content,
            createdDate: item.createdDate, updatedDate: item.updatedDate, isFavorite: item.isFavorite)
    }

    // A single successful per-record callback cannot acknowledge a failed sibling.
    func acknowledgeDelete(_ id: UUID, session: UUID) throws {
        guard active, !context.hasChanges, session == generation, ledger.deleting.contains(id) else { throw Problem.stale }
        var next = ledger
        next.acknowledged.removeValue(forKey: id)
        next.deleting.remove(id)
        next.deleted.insert(id)
        try save(next)
    }

    // Assemble only requested rows. Leave siblings independent on partial failure.
    func batch(_ rows: [Row], deletes: Set<UUID> = [], session: UUID) throws -> CKSyncEngine.RecordZoneChangeBatch {
        guard active, journal.payload == original, session == generation, deletes.isSubset(of: ledger.deleting),
              Set(rows.map(\.id)).isDisjoint(with: ledger.deleting.union(ledger.deleted)),
              Set(rows.map(\.id)).count == rows.count else { throw Problem.unsafe }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: try rows.map { try record($0) },
            recordIDsToDelete: deletes.map { id($0) }, atomicByZone: false)
    }

    // Isolated upsert path for the first vertical slice. Missing dependencies
    // and concurrent edits stay pending; no whole-library reconciliation.
    func accept(_ incoming: CKRecord, in context: ModelContext, session: UUID) throws {
        guard active, context === self.context, journal.payload == original, generation == session, !context.hasChanges,
              incoming.recordType == "ProbePrompt", incoming.recordID.zoneID == zone,
              let key = UUID(uuidString: String(incoming.recordID.recordName.dropFirst(7))),
              incoming.recordID == id(key),
              let data = incoming["body"] as? Data,
              case .save(let row) = try PromptDelta.Change.decode(id: key, payload: data)
        else { throw Problem.unsafe }
        if ledger.deleting.contains(key) || ledger.deleted.contains(key) {
            try preserve(row)
            throw Problem.unsafe
        }
        if ledger.recovery[key]?.contains(row) == true { return }
        let name = row.category
        let categories = FetchDescriptor<PromptCategory>(predicate: #Predicate { $0.name == name })
        guard try context.fetchCount(categories) == 1 else { throw Problem.unsafe }
        let query = FetchDescriptor<Prompt>(predicate: #Predicate { $0.id == key })
        let matches = try context.fetch(query)
        guard matches.count <= 1 else { throw Problem.invalidStore }
        if let local = matches.first {
            let current = Self.project(local)
            if current != row, current != ledger.acknowledged[key] {
                // Keep the local edit pending. Persist the incoming variant before returning.
                try preserve(row)
                return
            }
            if current != row {
                local.title = row.title
                local.category = row.category
                local.content = row.content
                local.createdDate = row.createdDate
                local.updatedDate = row.updatedDate
                local.isFavorite = row.isFavorite
            }
        } else {
            guard ledger.acknowledged[key] == nil else { throw Problem.unsafe }
            context.insert(Prompt(id: key, title: row.title, category: row.category, content: row.content,
                                  createdDate: row.createdDate, updatedDate: row.updatedDate, isFavorite: row.isFavorite))
        }
        var next = ledger
        next.acknowledged[key] = row
        try save(next)
    }

    private func record(_ row: Row) throws -> CKRecord {
        guard active else { throw Problem.stale }
        let record = CKRecord(recordType: "ProbePrompt", recordID: id(row.id))
        record["body"] = try PromptDelta.encode(row) as NSData
        return record
    }
}
#endif
#endif
