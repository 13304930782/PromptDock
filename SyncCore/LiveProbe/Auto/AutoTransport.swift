#if DEBUG && PD_AUTO_PROBE
import Foundation
import CloudKit

// Only an initial, same-owner sign-in before startup completes may proceed.
// Never carry a queue over an account boundary, including A -> B -> A.
private struct AutoAccountGate {
    enum Decision: String { case initial, signedOut, switched, mismatch, ambiguous, stopped }
    private let owner: CKRecord.ID
    private var permitsInitial: Bool
    private(set) var stopped = false
    init(owner: CKRecord.ID, fresh: Bool) {
        self.owner = owner
        self.permitsInitial = fresh
    }
    mutating func finishStartup() { permitsInitial = false }
    mutating func inspect(_ change: CKSyncEngine.Event.AccountChange.ChangeType) -> Decision {
        guard !stopped else { return .stopped }
        stopped = true
        switch change {
        case .signIn(let user):
            guard user == owner else { return .mismatch }
            guard permitsInitial else { return .ambiguous }
            permitsInitial = false
            stopped = false
            return .initial
        case .signOut: return .signedOut
        case .switchAccounts: return .switched
        @unknown default: return .ambiguous
        }
    }
}

// The development-signed host verifies the account before starting. SwiftData
// owns unsent content; this file contains only routing, cursors and system fields.
@MainActor
final class AutoTransport: NSObject, CKSyncEngineDelegate {
    var onReceive: ((UUID, String, String) -> Void)?
    var onConfirm: ((UUID, String, String) -> Void)?
    var onStop: ((String) -> Void)?
    var onReady: (() -> Void)?

    private struct Snapshot: Codable {
        let zoneName: String
        let role: String
        let owner: String
        var zoneReady = false
        var id: UUID?
        var systemFields: Data?
        var serialization: CKSyncEngine.State.Serialization?
    }

    private struct Row: Equatable {
        let id: UUID
        let title: String
        let body: String
    }

    private enum Failure: Error { case invalidState, unavailable }
    private let container: CKContainer
    private let owner: CKRecord.ID
    private let stateURL: URL
    private let log: (String) -> Void
    private let recordType = "PDLiveProbe"
    private var snapshot: Snapshot
    private var zoneID: CKRecordZone.ID { CKRecordZone.ID(zoneName: snapshot.zoneName) }
    private var gate: AutoAccountGate?
    private var engine: CKSyncEngine?
    private var ready = false
    private var pending: Row?

    init(container: CKContainer, owner: CKRecord.ID, run: String, role: String,
         stateURL: URL, log: @escaping (String) -> Void) {
        self.container = container
        self.owner = owner
        self.stateURL = stateURL
        self.log = log
        let key = UUID(uuidString: run)?.uuidString.replacingOccurrences(of: "-", with: "") ?? run
        let valid = key.count == 32 && key.allSatisfy { $0.isHexDigit }
        snapshot = Snapshot(zoneName: valid ? "PDAutoProbe-" + key.lowercased() : "", role: role, owner: owner.recordName)
        super.init()
    }

    func start() throws {
        guard gate == nil, !snapshot.zoneName.isEmpty, ["writer", "reader"].contains(snapshot.role) else {
            throw Failure.invalidState
        }
        let fm = FileManager.default
        try fm.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: stateURL.path) {
            let saved = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: stateURL))
            guard saved.zoneName == snapshot.zoneName, saved.role == snapshot.role,
                  saved.owner == snapshot.owner, saved.systemFields == nil || saved.id != nil else {
                throw Failure.invalidState
            }
            snapshot = saved
        }
        gate = AutoAccountGate(owner: owner, fresh: snapshot.serialization == nil && !snapshot.zoneReady && snapshot.id == nil)
        guard persist() else { throw Failure.unavailable }
        var config = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                 stateSerialization: snapshot.serialization, delegate: self)
        config.subscriptionID = snapshot.zoneName + "-" + snapshot.role
        config.automaticallySync = true
        let sync = CKSyncEngine(config)
        engine = sync
        // A state update can lag a successful save. Never replay serialized
        // intentions: rebuild the zone here and let the host supply the row.
        sync.state.remove(pendingRecordZoneChanges: sync.state.pendingRecordZoneChanges)
        sync.state.remove(pendingDatabaseChanges: sync.state.pendingDatabaseChanges)
        queueZoneIfNeeded(sync)
        becomeReadyIfPossible()
    }

    private func queueZoneIfNeeded(_ sync: CKSyncEngine) {
        guard snapshot.role == "writer", !snapshot.zoneReady, sync.state.pendingDatabaseChanges.isEmpty else { return }
        sync.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        log("zone-queued")
    }

    private func becomeReadyIfPossible() {
        guard engine != nil, !ready, snapshot.zoneReady, snapshot.serialization != nil else { return }
        gate?.finishStartup()
        ready = true
        log("ready")
        onReady?()
    }

    func enqueue(id: UUID, title: String, body: String) throws {
        guard ready, let engine, pending == nil,
              snapshot.id == nil || snapshot.id == id,
              snapshot.role == "writer" || snapshot.systemFields != nil else { throw Failure.unavailable }
        snapshot.id = id
        guard persist() else { throw Failure.unavailable }
        pending = Row(id: id, title: title, body: body)
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID(id))])
        log("record-queued")
    }

    private func recordID(_ id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                 syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs(engine === syncEngine ? [zoneID] : [])
        return options
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, ready, let row = pending else { return nil }
        let id = recordID(row.id)
        let change = CKSyncEngine.PendingRecordZoneChange.saveRecord(id)
        guard context.options.scope.contains(change), syncEngine.state.pendingRecordZoneChanges.contains(change) else { return nil }
        do {
            guard try await container.accountStatus() == .available, try await container.userRecordID() == owner else {
                stop("account-mismatch")
                return nil
            }
        } catch {
            stop("account-unverified")
            return nil
        }
        guard engine === syncEngine, pending == row else { return nil }
        let record: CKRecord
        if let data = snapshot.systemFields {
            guard let decoder = try? NSKeyedUnarchiver(forReadingFrom: data),
                  let restored = CKRecord(coder: decoder), restored.recordID == id,
                  restored.recordType == recordType, restored.recordChangeTag != nil else {
                stop("invalid-version")
                return nil
            }
            decoder.finishDecoding()
            record = restored
        } else {
            record = CKRecord(recordType: recordType, recordID: id)
        }
        record["marker"] = row.title
        record["sampleBody"] = row.body
        log("record-batch")
        return .init(recordsToSave: [record])
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        switch event {
        case .stateUpdate(let update):
            snapshot.serialization = update.stateSerialization
            if persist() { becomeReadyIfPossible() }
        case .accountChange(let event):
            let decision = gate?.inspect(event.changeType) ?? .ambiguous
            guard decision == .initial else { stop("account-" + decision.rawValue); return }
            log("account-initial")
            queueZoneIfNeeded(syncEngine)
        case .sentDatabaseChanges(let result):
            if result.savedZones.contains(where: { $0.zoneID == zoneID }) {
                log("zone-saved")
                markZoneReady()
            } else if let failure = result.failedZoneSaves.first(where: { $0.zone.zoneID == zoneID }) {
                failed(failure.error)
            }
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) { stop("zone-deleted") }
        case .didFetchRecordZoneChanges(let result):
            guard result.zoneID == zoneID else { return }
            if let error = result.error {
                if !snapshot.zoneReady && error.code == .zoneNotFound { return }
                failed(error)
            } else if snapshot.role == "reader" { markZoneReady() }
        case .fetchedRecordZoneChanges(let changes):
            if changes.deletions.contains(where: { $0.recordID.zoneID == zoneID }) {
                stop("record-deleted")
                return
            }
            for change in changes.modifications where change.record.recordID.zoneID == zoneID {
                guard engine === syncEngine else { return }
                accept(change.record, sent: false)
            }
        case .sentRecordZoneChanges(let result):
            if let record = result.savedRecords.first(where: { $0.recordID.zoneID == zoneID }) {
                accept(record, sent: true)
            } else if let failure = result.failedRecordSaves.first(where: { $0.record.recordID.zoneID == zoneID }) {
                failed(failure.error)
            }
        default: break
        }
    }

    private func markZoneReady() {
        guard !snapshot.zoneReady else { return }
        snapshot.zoneReady = true
        if persist() { becomeReadyIfPossible() }
    }

    private func accept(_ record: CKRecord, sent: Bool) {
        guard record.recordType == recordType, record.recordChangeTag != nil,
              let id = UUID(uuidString: record.recordID.recordName), record.recordID == recordID(id),
              snapshot.id == id || (snapshot.id == nil && snapshot.role == "reader"),
              let title = record["marker"] as? String, let body = record["sampleBody"] as? String else {
            stop("invalid-record")
            return
        }
        if sent {
            guard pending == Row(id: id, title: title, body: body) else { stop("unexpected-receipt"); return }
            pending = nil
        } else if pending != nil {
            // Never overwrite the local edit or advance its base version with
            // a concurrent fetch. Only a matching save receipt clears it.
            return
        }
        let encoder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: encoder)
        encoder.finishEncoding()
        snapshot.systemFields = encoder.encodedData
        snapshot.id = id
        guard persist() else { return }
        if sent {
            log("record-confirmed")
            onConfirm?(id, title, body)
        } else {
            log("record-received")
            onReceive?(id, title, body)
        }
    }

    private func failed(_ error: CKError) {
        switch error.code {
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
             .requestRateLimited, .operationCancelled: log("automatic-retry")
        default: stop("cloud-error-\(error.code.rawValue)")
        }
    }

    private func persist() -> Bool {
        do {
            try JSONEncoder().encode(snapshot).write(to: stateURL, options: .atomic)
            return true
        } catch {
            stop("state-write-failed")
            return false
        }
    }

    private func stop(_ reason: String) {
        let old = engine
        engine = nil
        ready = false
        pending = nil
        Task { await old?.cancelOperations() }
        log(reason)
        onStop?(reason)
    }
}
#endif
