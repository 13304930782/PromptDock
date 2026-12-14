#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import CloudKit
import Foundation
#if os(macOS)
import Security
#endif

struct SixWire {
    enum Failure: Error { case invalidRow, invalidVersion }
    let zone: CKRecordZone.ID
    private let type = "PDSixRowV1"

    private func validate(_ key: String, row: LegacyProjection.Row) throws {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])),
              id.uuidString == parts[1],
              ["prompt", "category", "version", "tag", "collection", "variable"].contains(String(parts[0]))
        else { throw Failure.invalidRow }
        guard case let .live(data) = row else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        typealias Backup = PromptDockBackup
        let payloadID: UUID
        switch parts[0] {
        case "prompt": payloadID = try decoder.decode(Backup.PromptRecord.self, from: data).id
        case "category": payloadID = try decoder.decode(Backup.CategoryRecord.self, from: data).id
        case "version": payloadID = try decoder.decode(Backup.VersionRecord.self, from: data).id
        case "tag": payloadID = try decoder.decode(Backup.TagRecord.self, from: data).id
        case "collection": payloadID = try decoder.decode(Backup.SmartCollectionRecord.self, from: data).id
        case "variable":
            let variable = try decoder.decode(Backup.VariableDefinitionRecord.self, from: data)
            guard variable.defaultValue.isEmpty else { throw Failure.invalidRow }
            payloadID = variable.id
        default: throw Failure.invalidRow
        }
        guard payloadID == id else { throw Failure.invalidRow }
    }

    func encode(_ key: String, row: LegacyProjection.Row, fields: Data? = nil) throws -> CKRecord {
        try validate(key, row: row)
        let id = CKRecord.ID(recordName: key, zoneID: zone)
        let record: CKRecord
        if let fields {
            let decoder = try NSKeyedUnarchiver(forReadingFrom: fields)
            defer { decoder.finishDecoding() }
            guard let restored = CKRecord(coder: decoder), restored.recordID == id,
                  restored.recordType == type, restored.recordChangeTag != nil else { throw Failure.invalidVersion }
            record = restored
        } else {
            record = CKRecord(recordType: type, recordID: id)
        }
        switch row {
        case .live(let data):
            record["kind"] = "live"
            record["payload"] = data
        case .tombstone:
            record["kind"] = "tombstone"
            record["payload"] = nil
        }
        return record
    }

    func decode(_ record: CKRecord) throws -> (String, LegacyProjection.Row) {
        guard record.recordType == type, record.recordID.zoneID == zone else { throw Failure.invalidRow }
        let key = record.recordID.recordName
        let row: LegacyProjection.Row
        switch record["kind"] as? String {
        case "live":
            guard let data = record["payload"] as? Data else { throw Failure.invalidRow }
            row = .live(data)
        case "tombstone" where record["payload"] == nil: row = .tombstone
        default: throw Failure.invalidRow
        }
        try validate(key, row: row)
        return (key, row)
    }
}

// Explicitly retained by an isolated, development-signed host only. The host
// supplies its verified signing environment, fresh run UUID and pinned owner.
@MainActor final class SixBridge: NSObject, CKSyncEngineDelegate {
    enum Failure: Error { case invalidScope, accountChanged, unexpectedChange, conflict }
    private static let containerID = "iCloud.com.banghequ.PromptDock"
    static func scope(owner: CKRecord.ID, run: UUID) -> String {
        "Development/\(containerID)/PDSix-\(run.uuidString)/\(owner.recordName)"
    }

    private let store: SixStore
    private let container: CKContainer
    private let owner: CKRecord.ID
    private let wire: SixWire
    private let expectedScope: String
    private var engine: CKSyncEngine?
    private var started = false
    private var permitsInitialSignIn = false
    private var inFlight: LegacyProjection.Records = [:]
    private var zoneSaved = false
    private var ready = false
    var onReady: (() -> Void)?
    var onApplied: (() -> Void)?
    private func markReady() {
        guard !ready, zoneSaved, store.cursor != nil else { return }
        ready = true
        onReady?()
    }
    var onStop: ((Error) -> Void)?

    init(store: SixStore, container: CKContainer, owner: CKRecord.ID, run: UUID) {
        self.store = store
        self.container = container
        self.owner = owner
        expectedScope = Self.scope(owner: owner, run: run)
        wire = SixWire(zone: CKRecordZone.ID(zoneName: "PDSix-" + run.uuidString))
        super.init()
    }

    func start(environment: String) async throws {
        guard !started, environment == "Development", container.containerIdentifier == Self.containerID,
              !owner.recordName.isEmpty, owner.recordName != CKCurrentUserDefaultName,
              store.scope == expectedScope, store.onPending == nil else { throw Failure.invalidScope }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil)
                as? String == environment else { throw Failure.invalidScope }
        #endif
        started = true
        try await verifyAccount()
        guard store.onPending == nil else { throw Failure.invalidScope }
        permitsInitialSignIn = store.cursor == nil
        var config = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                 stateSerialization: store.cursor, delegate: self)
        #if os(macOS)
        config.subscriptionID = wire.zone.zoneName + "-mac"
        #else
        config.subscriptionID = wire.zone.zoneName + "-phone"
        #endif
        config.automaticallySync = true
        let sync = CKSyncEngine(config)
        engine = sync
        // A serialized intention can outlive a receipt. The store is authoritative.
        let needsZone = store.cursor == nil || !sync.state.pendingDatabaseChanges.isEmpty
        sync.state.remove(pendingRecordZoneChanges: sync.state.pendingRecordZoneChanges)
        sync.state.remove(pendingDatabaseChanges: sync.state.pendingDatabaseChanges)
        if needsZone { queueZone(sync) }
        store.onPending = { [weak self] in self?.reconcile() }
        reconcile()
        if !needsZone { zoneSaved = true; markReady() }
    }

    private func verifyAccount() async throws {
        guard try await container.accountStatus() == .available,
              try await container.userRecordID() == owner, store.scope == expectedScope
        else { throw Failure.accountChanged }
    }

    private func stop(_ error: Error) {
        guard let old = engine else { return }
        engine = nil
        store.onPending = nil
        Task { await old.cancelOperations() }
        onStop?(error)
    }

    private func queueZone(_ sync: CKSyncEngine) {
        if sync.state.pendingDatabaseChanges.isEmpty {
            sync.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: wire.zone))])
        }
    }

    private func reconcile() {
        guard let sync = engine else { return }
        let wanted = Set(store.sendable.keys)
        var queued = Set<String>()
        let stale = sync.state.pendingRecordZoneChanges.filter { change in
            guard case let .saveRecord(id) = change, id.zoneID == wire.zone,
                  wanted.contains(id.recordName) else { return true }
            queued.insert(id.recordName)
            return false
        }
        let missing = wanted.subtracting(queued).map {
            CKSyncEngine.PendingRecordZoneChange.saveRecord(CKRecord.ID(recordName: $0, zoneID: wire.zone))
        }
        if !stale.isEmpty { sync.state.remove(pendingRecordZoneChanges: stale) }
        if !missing.isEmpty { sync.state.add(pendingRecordZoneChanges: missing) }
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                 syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs(engine === syncEngine ? [wire.zone] : [])
        return options
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine else { return nil }
        do {
            try await verifyAccount()
            guard engine === syncEngine else { return nil }
            let pending = store.pending
            var records: [CKRecord] = []
            for change in syncEngine.state.pendingRecordZoneChanges where context.options.scope.contains(change) {
                guard case let .saveRecord(id) = change, id.zoneID == wire.zone,
                      let row = pending[id.recordName] else { continue }
                let key = id.recordName
                records.append(try wire.encode(key, row: row, fields: store.systemFields(key)))
                inFlight[key] = row
                if records.count == 100 { break }
            }
            guard !records.isEmpty else { return nil }
            return .init(recordsToSave: records, recordIDsToDelete: [], atomicByZone: false)
        } catch { stop(error); return nil }
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        do {
            switch event {
            case .accountChange(let change):
                guard case let .signIn(user) = change.changeType, permitsInitialSignIn, user == owner
                else { throw Failure.accountChanged }
                permitsInitialSignIn = false
                queueZone(syncEngine)
                reconcile()
            case .stateUpdate(let update):
                try store.setCursor(update.stateSerialization)
                markReady()
            case .sentDatabaseChanges(let result):
                if result.savedZones.contains(where: { $0.zoneID == wire.zone }) { zoneSaved = true; permitsInitialSignIn = false; markReady() }
                for failure in result.failedZoneSaves where failure.zone.zoneID == wire.zone {
                    try check(failure.error)
                }
            case .fetchedDatabaseChanges(let changes):
                if changes.deletions.contains(where: { $0.zoneID == wire.zone }) { throw Failure.unexpectedChange }
            case .didFetchRecordZoneChanges(let result):
                if result.zoneID == wire.zone, let error = result.error {
                    if error.code == .zoneNotFound && !syncEngine.state.pendingDatabaseChanges.isEmpty { return }
                    try check(error)
                }
            case .fetchedRecordZoneChanges(let changes):
                guard !changes.deletions.contains(where: { $0.recordID.zoneID == wire.zone })
                else { throw Failure.unexpectedChange }
                try await verifyAccount()
                guard engine === syncEngine else { return }
                try accept(changes.modifications.map(\.record).filter { $0.recordID.zoneID == wire.zone }, sent: false)
                reconcile()
            case .sentRecordZoneChanges(let result):
                try await verifyAccount()
                guard engine === syncEngine else { return }
                try accept(result.savedRecords, sent: true)
                var conflicts: [CKRecord] = []
                for failure in result.failedRecordSaves {
                    inFlight.removeValue(forKey: failure.record.recordID.recordName)
                    if failure.error.code == .serverRecordChanged,
                       let remote = failure.error.serverRecord, remote.recordID == failure.record.recordID {
                        conflicts.append(remote)
                    }
                }
                if !conflicts.isEmpty {
                    try accept(conflicts, sent: false)
                    throw Failure.conflict
                }
                for failure in result.failedRecordSaves {
                    try check(failure.error)
                }
                reconcile()
            default: break
            }
        } catch { stop(error) }
    }

    private func check(_ error: CKError) throws {
        switch error.code {
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
             .requestRateLimited, .operationCancelled: return // CKSyncEngine schedules retries.
        default: throw error
        }
    }

    private func accept(_ records: [CKRecord], sent: Bool) throws {
        guard !records.isEmpty else { return }
        var rows: LegacyProjection.Records = [:]
        var fields: [String: Data] = [:]
        let pending = store.pending
        for record in records {
            let (key, row) = try wire.decode(record)
            guard record.recordChangeTag != nil, rows[key] == nil else { throw Failure.unexpectedChange }
            if sent {
                guard inFlight.removeValue(forKey: key) == row else { throw Failure.unexpectedChange }
            }
            rows[key] = row
            // Never adopt a competing revision as the base for a pending edit.
            if sent || pending[key] == nil || pending[key] == row {
                let encoder = NSKeyedArchiver(requiringSecureCoding: true)
                record.encodeSystemFields(with: encoder)
                encoder.finishEncoding()
                fields[key] = encoder.encodedData
            }
        }
        if sent { try store.acknowledge(rows) } else { try store.receive(rows) }
        if !fields.isEmpty { try store.putSystemFields(fields) }
        onApplied?()
    }
}
#endif
