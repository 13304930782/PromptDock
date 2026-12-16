#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import CloudKit
import Combine
import CryptoKit
import Foundation
import os
#if os(macOS)
import Security
#endif

struct SixWire {
    enum Failure: Error { case invalidRow, invalidVersion }
    let zone: CKRecordZone.ID
    private let type: String

    init(dailyZone: CKRecordZone.ID) {
        zone = dailyZone
        type = "PDDailyRowV1"
    }

    #if DEBUG
    init(zone: CKRecordZone.ID) {
        self.zone = zone
        type = "PDSixRowV1"
    }
    #endif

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

// One instance per opted-in account and journal. Never retarget a live engine.
@MainActor final class SixBridge: NSObject, CKSyncEngineDelegate {
    enum Failure: Error { case invalidScope, accountChanged, unavailableAccount, ownerMismatch, unexpectedChange, conflict }
    private static let containerID = "iCloud.com.banghequ.PromptDock"
    static func dailyZone(account: String, environment: String) -> String {
        "PDDailyV1-\(environment)-\(account)"
    }

    // account is the lowercase hex SHA256 of the CloudKit user record name.
    static func dailyScope(account: String, environment: String) -> String {
        "\(environment)/\(containerID)/\(dailyZone(account: account, environment: environment))"
    }

    #if DEBUG
    static func scope(owner: CKRecord.ID, run: UUID) -> String {
        "Development/\(containerID)/PDSix-\(run.uuidString)/\(owner.recordName)"
    }
    #endif

    private let store: SixStore
    private let container: CKContainer
    private let owner: CKRecord.ID
    private let wire: SixWire
    private let expectedScope: String
    private let environment: String
    private let invalidated = OSAllocatedUnfairLock(initialState: false)
    private var observer: AnyCancellable?
    private var terminalError: Error?
    private var engine: CKSyncEngine?
    private var started = false
    private var inFlight: LegacyProjection.Records = [:]
    private var contention: [String:Int] = [:]
    private var interruptedFetch: CKError?
    private var awaitingFirstFetch = true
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

    init(store: SixStore, container: CKContainer, owner: CKRecord.ID, environment: String) {
        self.store = store
        self.container = container
        self.owner = owner
        self.environment = environment
        let account = SHA256.hash(data: Data(owner.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
        expectedScope = Self.dailyScope(account: account, environment: environment)
        wire = SixWire(dailyZone: CKRecordZone.ID(zoneName: Self.dailyZone(account: account, environment: environment)))
        super.init()
        observeAccount()
    }

    #if DEBUG
    init(store: SixStore, container: CKContainer, owner: CKRecord.ID, run: UUID) {
        self.store = store
        self.container = container
        self.owner = owner
        environment = "Development"
        awaitingFirstFetch = false // Lab hosts rely on automatic sends immediately.
        expectedScope = Self.scope(owner: owner, run: run)
        wire = SixWire(zone: CKRecordZone.ID(zoneName: "PDSix-" + run.uuidString))
        super.init()
        observeAccount()
    }
    #endif

    private func observeAccount() {
        // Invalidate on the posting thread, including an A → B → A transition.
        observer = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { @Sendable [weak self, invalidated] _ in
                invalidated.withLock { $0 = true }
                Task { @MainActor [weak self] in self?.stop(Failure.accountChanged) }
            }
    }

    // iOS has no public SecTask entitlement accessor. Pin to the daily build's
    // signing contract there; macOS also checks the actual signed entitlement.
    private func validateEnvironment() throws {
        #if DEBUG
        guard environment == "Development" else { throw Failure.invalidScope }
        #else
        guard environment == "Production" else { throw Failure.invalidScope }
        #endif
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil)
                as? String == environment else { throw Failure.invalidScope }
        #endif
    }

    func start(environment: String) async throws {
        try checkActive()
        try validateEnvironment()
        guard !started, self.environment == environment,
              container.containerIdentifier == Self.containerID, container.privateCloudDatabase.databaseScope == .private,
              !owner.recordName.isEmpty, owner.recordName != CKCurrentUserDefaultName,
              store.scope == expectedScope, store.onPending == nil else { throw Failure.invalidScope }
        try await verifyAccount()
        guard !started, store.onPending == nil else { throw Failure.invalidScope }
        try store.capture()
        started = true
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
        // Never replay an unexpected zone operation or recreate a previously
        // established zone after deletion. The journal owns row intentions.
        let databaseChanges = sync.state.pendingDatabaseChanges
        for change in databaseChanges {
            guard case let .saveZone(zone) = change, zone.zoneID == wire.zone else {
                shutdown()
                throw Failure.invalidScope
            }
        }
        let needsZone = store.cursor == nil || !databaseChanges.isEmpty
        sync.state.remove(pendingRecordZoneChanges: sync.state.pendingRecordZoneChanges)
        if needsZone { queueZone(sync) }
        store.onPending = { [weak self] in self?.reconcile() }
        reconcile()
        if !needsZone { zoneSaved = true; markReady() }
    }

    // Startup, reconnect and manual refresh all use the same scoped pass.
    // Bootstrap the zone alone before fetching; automatic sends remain enabled.
    func flush() async throws {
        try checkActive()
        if !started { try await start(environment: environment) }
        try checkActive()
        guard let sync = engine else { throw Failure.invalidScope }
        try await verifyAccount()
        if !zoneSaved {
            try await sync.sendChanges(.init(scope: .zoneIDs([wire.zone])))
            try checkActive()
            guard zoneSaved else { throw Failure.unexpectedChange }
        }
        try store.capture()
        interruptedFetch = nil
        try await sync.fetchChanges(.init(scope: .zoneIDs([wire.zone])))
        try await verifyAccount()
        if let interruptedFetch { throw interruptedFetch }
        contention.removeAll()
        awaitingFirstFetch = false
        reconcile()
        try await sync.sendChanges(.init(scope: .zoneIDs([wire.zone])))
        try await verifyAccount()
    }

    // Absence is an affirmative, per-ID server answer. A successful fetch of
    // changes, a missing zone or a partial response cannot establish it.
    static func existing(in results: [CKRecord.ID:Result<CKRecord,Error>], requested: [CKRecord.ID]) throws -> [CKRecord] {
        guard Set(requested) == Set(results.keys), requested.count == results.count else { throw Failure.unexpectedChange }
        return try requested.compactMap { id in
            guard let answer = results[id] else { throw Failure.unexpectedChange }
            switch answer {
            case .failure(let error) where (error as? CKError)?.code == .unknownItem: return nil
            case .failure(let error): throw error
            case .success(let record):
                guard record.recordID == id else { throw Failure.unexpectedChange }
                return record
            }
        }
    }

    func verifyMissing(_ keys: Set<String>) async throws -> Set<String> {
        guard zoneSaved, !awaitingFirstFetch, engine != nil else { throw Failure.invalidScope }
        try await verifyAccount()
        let ids = keys.sorted().map { CKRecord.ID(recordName: $0, zoneID: wire.zone) }
        var found = [CKRecord]()
        for start in stride(from: 0, to: ids.count, by: 100) {
            try Task.checkCancellation()
            try checkActive()
            let batch = Array(ids[start...].prefix(100))
            let results = try await container.privateCloudDatabase.records(for: batch)
            found += try Self.existing(in: results, requested: batch)
        }
        try await verifyAccount()
        try Task.checkCancellation()
        if !found.isEmpty { try accept(found, sent: false); reconcile() }
        return keys.subtracting(found.map { $0.recordID.recordName })
    }

    private func checkActive() throws {
        if let terminalError { throw terminalError }
        guard !invalidated.withLock({ $0 }) else { throw Failure.accountChanged }
    }

    static func currentOwner(in container: CKContainer) async throws -> CKRecord.ID {
        guard try await container.accountStatus() == .available else { throw Failure.unavailableAccount }
        let current = try await container.userRecordID()
        guard !current.recordName.isEmpty, current.recordName != CKCurrentUserDefaultName else {
            throw Failure.unavailableAccount
        }
        return current
    }

    private func verifyAccount() async throws {
        try checkActive()
        let current = try await Self.currentOwner(in: container)
        try checkActive()
        guard current == owner else {
            stop(Failure.ownerMismatch)
            throw Failure.ownerMismatch
        }
        guard store.scope == expectedScope else { throw Failure.invalidScope }
    }

    func shutdown() {
        observer = nil
        if terminalError == nil { terminalError = CancellationError() }
        guard let old = engine else { return }
        engine = nil
        store.onPending = nil
        inFlight.removeAll()
        Task { await old.cancelOperations() }
    }

    private func stop(_ error: Error) {
        guard terminalError == nil else { return }
        terminalError = error
        shutdown()
        onStop?(error)
    }

    private func queueZone(_ sync: CKSyncEngine) {
        if sync.state.pendingDatabaseChanges.isEmpty {
            sync.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: wire.zone))])
        }
    }

    private func reconcile() {
        guard let sync = engine, !awaitingFirstFetch, !invalidated.withLock({ $0 }) else { return }
        let wanted = Set(store.sendable.keys.filter { contention[$0, default: 0] < 3 })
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
        options.scope = .zoneIDs(engine === syncEngine && !invalidated.withLock({ $0 }) ? [wire.zone] : [])
        return options
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, zoneSaved, !awaitingFirstFetch else { return nil }
        do {
            try await verifyAccount()
            guard engine === syncEngine else { return nil }
            let pending = store.sendable
            var records: [CKRecord] = []
            for change in syncEngine.state.pendingRecordZoneChanges where context.options.scope.contains(change) {
                guard case let .saveRecord(id) = change, id.zoneID == wire.zone,
                       contention[id.recordName, default: 0] < 3, let row = pending[id.recordName] else { continue }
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
            try checkActive()
            switch event {
            case .accountChange(let change):
                // Sign-in can arrive after zone creation, on resume, or more
                // than once. Neither timing nor a stale event proves identity.
                guard case let .signIn(user) = change.changeType, user == owner else { throw Failure.accountChanged }
                try await verifyAccount()
                guard engine === syncEngine else { return }
                if !zoneSaved { queueZone(syncEngine) }
                reconcile()
            case .stateUpdate(let update):
                try store.setCursor(update.stateSerialization)
                markReady()
            case .sentDatabaseChanges(let result):
                if result.savedZones.contains(where: { $0.zoneID == wire.zone }) { zoneSaved = true; markReady() }
                for failure in result.failedZoneSaves where failure.zone.zoneID == wire.zone {
                    try check(failure.error)
                }
            case .fetchedDatabaseChanges(let changes):
                if changes.deletions.contains(where: { $0.zoneID == wire.zone }) { throw Failure.unexpectedChange }
            case .didFetchRecordZoneChanges(let result):
                if result.zoneID == wire.zone, let error = result.error {
                    if error.code == .zoneNotFound && !zoneSaved && !syncEngine.state.pendingDatabaseChanges.isEmpty { return }
                    interruptedFetch = error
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
                for record in result.savedRecords { contention[record.recordID.recordName] = nil }
                var conflicts: [CKRecord] = []
                for failure in result.failedRecordSaves {
                    guard failure.record.recordID.zoneID == wire.zone else { throw Failure.unexpectedChange }
                    inFlight.removeValue(forKey: failure.record.recordID.recordName)
                    if failure.error.code == .serverRecordChanged,
                       let remote = failure.error.serverRecord, remote.recordID == failure.record.recordID {
                        conflicts.append(remote)
                    } else {
                        try check(failure.error)
                    }
                }
                if !conflicts.isEmpty {
                    try accept(conflicts, sent: false)
                    // Only this ID cools down. A merged row is an update of
                    // the verified server tag, never a retry of the stale CAS.
                    for record in conflicts where store.sendable[record.recordID.recordName] != nil {
                        contention[record.recordID.recordName, default: 0] += 1
                    }
                }
                reconcile()
            case .didSendChanges:
                // A newer edit of the same ID can arrive while the older row
                // is in flight. Recheck after the engine removes saved IDs.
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
        try store.capture()
        for record in records {
            let (key, row) = try wire.decode(record)
            guard record.recordChangeTag != nil, rows[key] == nil else { throw Failure.unexpectedChange }
            if sent {
                guard inFlight.removeValue(forKey: key) == row else { throw Failure.unexpectedChange }
            }
            rows[key] = row
            // The store retains a competing tag *with* its rival. It promotes
            // that tag only on a validated merge or explicit content choice.
            let encoder = NSKeyedArchiver(requiringSecureCoding: true)
            record.encodeSystemFields(with: encoder)
            encoder.finishEncoding()
            fields[key] = encoder.encodedData
        }
        if sent { try store.acknowledge(rows, fields: fields) }
        else { try store.receive(rows, fields: fields) }
        onApplied?()
    }
}
#endif
