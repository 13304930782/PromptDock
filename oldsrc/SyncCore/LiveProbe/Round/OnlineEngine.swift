#if DEBUG && PD_ROUND
import CloudKit
import CryptoKit
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor final class OnlineEngine: NSObject, ObservableObject, CKSyncEngineDelegate {
    #if os(iOS)
    let side = Lab.Side.phone
    #else
    let side = Lab.Side.mac
    #endif
    @Published private(set) var state: SingleStore?
    @Published private(set) var status = "核对开发签名和权限…"
    @Published private(set) var initial: Date?
    @Published private(set) var ready = false
    @Published private(set) var issue = ""
    private var container: CKContainer?
    private var owner: CKRecord.ID?
    private var engine: CKSyncEngine?
    private var started = false, stopped = false, zoneSaved = false, firstSignIn = false
    private var fetchFailed = false
    private var sending: [CKRecord.ID: PromptChange] = [:]
    private let zone = SingleWire.zone

    func start() {
        guard !started else { return }
        started = true
        do { try DevelopmentGate.check(side) } catch { stop(Lab.Failure.permission); return }
        status = "等待开发推送注册…"
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    func registered() async {
        guard started, !stopped, container == nil else { return }
        status = "核对系统 iCloud 账号和私有测试区…"
        do {
            let cloud = CKContainer(identifier: Lab.container)
            container = cloud
            guard cloud.containerIdentifier == Lab.container, cloud.privateCloudDatabase.databaseScope == .private,
                  zone.zoneName == Lab.zone, zone.ownerName == CKCurrentUserDefaultName else { throw Lab.Failure.scope }
            guard try await cloud.accountStatus() == .available else { throw Lab.Failure.account }
            let account = try await cloud.userRecordID()
            guard !account.recordName.isEmpty, account.recordName != CKCurrentUserDefaultName else { throw Lab.Failure.account }
            owner = account
            try await verifyOwner()
            let scope = SHA256.hash(data: Data("Development/\(Lab.container)/\(Lab.zone)/\(account.recordName)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            let url = try storage(scope)
            let disk = try SingleStore(url: url, scope: scope)
            state = disk
            let cursor = try disk.cursor.map { try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
            firstSignIn = cursor == nil
            var config = CKSyncEngine.Configuration(database: cloud.privateCloudDatabase, stateSerialization: cursor, delegate: self)
            config.subscriptionID = Lab.zone + "-" + side.rawValue
            config.automaticallySync = true
            let sync = CKSyncEngine(config)
            engine = sync
            // The private file is authoritative even after a crash between save and enqueue.
            sync.state.remove(pendingRecordZoneChanges: sync.state.pendingRecordZoneChanges)
            sync.state.remove(pendingDatabaseChanges: sync.state.pendingDatabaseChanges)
            sync.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zone))])
            status = "等待引擎确认专用区及初始拉取…"
        } catch { stop(error) }
    }

    private func storage(_ scope: String) throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var folder = base.appendingPathComponent(Lab.zone, isDirectory: true)
        if !fm.fileExists(atPath: folder.path) { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        guard folder.resolvingSymlinksInPath().path == base.resolvingSymlinksInPath().appendingPathComponent(Lab.zone).path,
              try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw Lab.Failure.storage }
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let file = folder.appendingPathComponent(side.rawValue + "-" + scope + ".store")
        for suffix in ["", "-shm", "-wal", "-journal"] {
            let path = file.path + suffix
            guard (try? fm.destinationOfSymbolicLink(atPath: path)) == nil else { throw Lab.Failure.storage }
        }
        return file
    }

    private func verifyOwner() async throws {
        guard !stopped, let container, let owner, try await container.accountStatus() == .available,
              try await container.userRecordID() == owner, !stopped else { throw Lab.Failure.account }
    }
    func stop(_ error: Error) {
        guard !stopped || error as? Lab.Failure == .account else { return }
        stopped = true
        ready = false
        let old = engine
        engine = nil
        Task { await old?.cancelOperations() }
        let reason = (error as? Lab.Failure)?.rawValue ?? Diagnostic.describe(error)
        status = "已暂停 · " + reason
        if error as? Lab.Failure == .account || (error as? CKError)?.code == .notAuthenticated {
            state = nil; issue = ""; owner = nil; sending.removeAll()
        }
    }
    func accountChanged() { if started { stop(Lab.Failure.account) } }

    func save(_ original: PromptValue?, _ title: String, _ body: String) throws {
        guard ready, !stopped, let state, let engine else { throw Lab.Failure.account }
        do {
            let change = try state.saveDraft(original, title: title, body: body)
            guard state.entry(change.id)?.pending == true else { return }
            engine.state.add(pendingRecordZoneChanges: [.saveRecord(SingleWire.id(change))])
            status = "独立资料库 · 本地已保存，等待同步"
        } catch let error as CloudEditorCommit.Failure { throw error }
        catch { stop(error); throw error }
    }

    // Use the server system fields (including change tag) saved by receive.
    // Only a newly accepted base can trigger another automatic send.
    private func accept(_ record: CKRecord, disk: SingleStore, sync: CKSyncEngine,
                        rejected: PromptChange? = nil, ancestor: PromptChange? = nil) throws {
        let id = record.recordID
        guard record.recordChangeTag != nil, let change = try? SingleWire.decode(record) else { return }
        if rejected == nil && sending[id] == change { return }
        let previous = disk.entry(change.id)
        let updated = try disk.receive(change, fields: SingleWire.fields(record), rejected: rejected, ancestor: ancestor)
        guard let current = disk.entry(change.id), updated || previous?.pending != current.pending else { return }
        if previous?.pending == true {
            sending.removeValue(forKey: id)
            sync.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
            if current.pending { sync.state.add(pendingRecordZoneChanges: [.saveRecord(id)]) }
        }
        status = current.pending ? "独立资料库 · 本地已保存，等待同步" : "独立资料库 · 已收到并保存"
    }

    // Some conflict responses lack the full server record. Request only that
    // ID once; never spin on a stale tag or block the remainder of the batch.
    private func recover(_ change: PromptChange, ancestor: PromptChange?, sync: CKSyncEngine) {
        Task { [weak self] in
            guard let self, self.engine === sync, let cloud = self.container else { return }
            do {
                try await self.verifyOwner()
                let record = try await cloud.privateCloudDatabase.record(for: SingleWire.id(change))
                try await self.verifyOwner()
                guard self.engine === sync, let disk = self.state else { return }
                try self.accept(record, disk: disk, sync: sync, rejected: change, ancestor: ancestor)
            } catch let error as Lab.Failure { self.stop(error) }
            catch { /* The durable outbox survives network loss; CKSyncEngine also delivers zone changes. */ }
        }
    }
    private func checkReady(_ sync: CKSyncEngine) {
        guard !ready, zoneSaved, initial != nil, let state, state.cursor != nil else { return }
        ready = true
        firstSignIn = false
        status = "独立资料库 · 已就绪"
        sync.state.add(pendingRecordZoneChanges: state.pending.map { .saveRecord(SingleWire.id($0)) })
    }
    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                 syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs(engine === syncEngine ? [zone] : [])
        return options
    }
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, ready else { return nil }
        do {
            try await verifyOwner()
            guard engine === syncEngine, let state else { return nil }
            var records: [CKRecord] = []
            for change in syncEngine.state.pendingRecordZoneChanges where context.options.scope.contains(change) {
                guard case let .saveRecord(id) = change, id.zoneID == zone else { throw Lab.Failure.scope }
                guard let change = state.pending.first(where: { SingleWire.id($0) == id }), let item = state.entry(change.id) else { continue }
                records.append(try SingleWire.record(item))
                sending[id] = change
                if records.count == 100 { break }
            }
            return records.isEmpty ? nil : .init(recordsToSave: records, recordIDsToDelete: [], atomicByZone: false)
        } catch { stop(error); return nil }
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        do {
            switch event {
            case .accountChange(let change):
                guard case let .signIn(user) = change.changeType, firstSignIn, user == owner else { throw Lab.Failure.account }
                firstSignIn = false
                if !zoneSaved && syncEngine.state.pendingDatabaseChanges.isEmpty {
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zone))])
                }
            case .stateUpdate(let update):
                guard let disk = state else { throw Lab.Failure.storage }
                try disk.setCursor(JSONEncoder().encode(update.stateSerialization))
            case .sentDatabaseChanges(let result):
                if let failure = result.failedZoneSaves.first(where: { $0.zone.zoneID == zone }) { throw failure.error }
                if result.savedZones.contains(where: { $0.zoneID == zone }) { zoneSaved = true }
            case .fetchedDatabaseChanges(let changes):
                if changes.deletions.contains(where: { $0.zoneID == zone }) { throw Lab.Failure.scope }
            case .willFetchChanges: fetchFailed = false
            case .didFetchRecordZoneChanges(let result):
                if result.zoneID == zone, let error = result.error {
                    fetchFailed = true
                    if error.code != .zoneNotFound || zoneSaved { throw error }
                }
            case .didFetchChanges:
                if initial == nil && !fetchFailed { initial = Date() }
            case .fetchedRecordZoneChanges(let changes):
                guard !changes.deletions.contains(where: { $0.recordID.zoneID == zone && $0.recordType == Lab.type })
                else { throw Lab.Failure.scope }
                try await verifyOwner()
                guard engine === syncEngine, let disk = state else { return }
                for record in changes.modifications.map(\.record) where record.recordID.zoneID == zone && record.recordType == Lab.type {
                    try accept(record, disk: disk, sync: syncEngine)
                }
            case .sentRecordZoneChanges(let result):
                try await verifyOwner()
                guard engine === syncEngine, let disk = state else { return }
                for record in result.savedRecords {
                    let change = try SingleWire.decode(record)
                    guard sending[record.recordID] == change else { continue }
                    try disk.acknowledge(change, sent: sending.removeValue(forKey: record.recordID), fields: SingleWire.fields(record))
                    if disk.entry(change.id)?.pending == true {
                        syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
                    } else if disk.pending.isEmpty {
                        status = "独立资料库 · 已确认写入"
                        issue = ""
                    }
                }
                var fatal: CKError?
                for failure in result.failedRecordSaves {
                    let id = failure.record.recordID
                    let reason = Diagnostic.describe(failure.error, item: id)
                    let change = try SingleWire.decode(failure.record)
                    guard sending[id] == change else { continue }
                    sending.removeValue(forKey: id)
                    if failure.error.code == .serverRecordChanged {
                        syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
                        let ancestor = failure.error.ancestorRecord.flatMap { try? SingleWire.decode($0) }
                        if let server = failure.error.serverRecord, server.recordID == id,
                           server.recordChangeTag != nil, let remote = try? SingleWire.decode(server),
                           remote.value.createdDate == change.value.createdDate {
                            try accept(server, disk: disk, sync: syncEngine, rejected: change, ancestor: ancestor)
                        } else {
                            recover(change, ancestor: ancestor, sync: syncEngine)
                        }
                        continue
                    }
                    issue = "单条写入失败 · " + reason
                    switch failure.error.code {
                    case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .requestRateLimited, .operationCancelled: break
                    default: fatal = failure.error
                    }
                }
                if let fatal { throw fatal }
            default: break
            }
            checkReady(syncEngine)
        } catch { stop(error) }
    }
}
#endif
