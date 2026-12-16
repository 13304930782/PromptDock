#if DEBUG
import CloudKit
import Combine
import CryptoKit
import Foundation

// Only an initial, same-owner sign-in before startup completes may proceed.
// Never carry a queue over an account boundary, including A -> B -> A.
struct ProbeAccountGate {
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

@MainActor
final class ProbeEngine: NSObject, ObservableObject {
    @Published private(set) var status = "尚未启动"
    @Published private(set) var value: String?
    @Published private(set) var pending = false
    @Published private(set) var deleted = false

    // The probe has one writer per step. A deletion is terminal for this run.
    private enum Step: Int, Codable {
        case empty, created, edited, removed
        var value: String? {
            switch self {
            case .created: return "A"
            case .edited: return "B"
            default: return nil
            }
        }
    }

    private struct Snapshot: Codable {
        let zoneName: String
        var zoneReady = false
        var step = Step.empty
        var pending = false
        var systemFields: Data?
        var serialization: CKSyncEngine.State.Serialization?

        var zoneID: CKRecordZone.ID { CKRecordZone.ID(zoneName: zoneName) }
        var recordID: CKRecord.ID { CKRecord.ID(recordName: "sample", zoneID: zoneID) }
        var change: CKSyncEngine.PendingRecordZoneChange {
            step == .removed ? .deleteRecord(recordID) : .saveRecord(recordID)
        }
    }

    private enum Failure: Error { case unavailable }
    private let recordType = "PDLiveProbe"
    private var snapshot = Snapshot(zoneName: "")
    private var file: URL?
    private var engine: CKSyncEngine?
    private var ready = false
    private var fetching = false
    private var accountGate: ProbeAccountGate?
    private(set) var accountEvent = "none"
    private(set) var operation = "open" {
        didSet { trace("进入阶段") }
    }
    private func trace(_ text: String) {
        #if PD_MAC_PAIR
        FileHandle.standardOutput.write(Data(("PAIR TRACE stage=" + operation + " " + text + "\n").utf8))
        #endif
    }
    private var boundContainer: CKContainer?
    private var ownerID: CKRecord.ID?
    private func requireOwner() async throws {
        guard let container = boundContainer, let ownerID,
              try await container.accountStatus() == .available,
              try await container.userRecordID() == ownerID, engine != nil else {
            stop("当前账号无法确认，已停止"); throw Failure.unavailable
        }
    }

    #if PD_MAC_PAIR
    private var received: Step?
    private var confirmed: Step?
    func completePhase(_ phase: Int) async throws -> String {
        guard let sync = engine, ready, !pending else { throw Failure.unavailable }
        let target: Step
        let proof: String
        switch phase {
        case 1 where snapshot.step == .empty && received == nil:
            target = .created; proof = "甲新增三种水果，云端确认"
        case 2 where snapshot.step == .created && received == .created:
            target = .edited; proof = "乙收到三种水果，改为五种并获云端确认"
        case 3 where snapshot.step == .edited && received == .edited:
            target = .removed; proof = "甲重开收到五种水果，删除并获云端确认"
        case 4 where snapshot.step == .removed && received == .removed && deleted && value == nil:
            return "乙重开收到明确删除事件，示例消失"
        default:
            status = "本轮未收到预期内容或删除事件"; throw Failure.unavailable
        }
        operation = "check-before-record"
        try await requireOwner()
        operation = "queue-record"
        enqueue(target)
        guard pending, engine === sync else { throw Failure.unavailable }
        trace("已入队：" + String(describing: target))
        operation = "send-record"
        try await sync.sendChanges(.init(scope: .zoneIDs([snapshot.zoneID])))
        guard engine === sync, confirmed == target, !pending, snapshot.step == target else {
            status = "缺少本条服务器成功回执：" + status; throw Failure.unavailable
        }
        return proof
    }
    #endif

    func start(container: CKContainer, run: String, folder: URL, owner: CKRecord.ID, phase: Int = 0) async throws {
        guard file == nil, !run.isEmpty else { throw Failure.unavailable }
        status = "正在准备独立测试区"
        let key = SHA256.hash(data: Data(run.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = "PDLiveProbe-" + key
        let url = folder.appendingPathComponent("probe.json")
        file = url
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
                guard snapshot.zoneName == name else { throw Failure.unavailable }
            } else {
                snapshot = Snapshot(zoneName: name)
            }
        } catch {
            status = "本地状态读取失败，已停止同步"
            throw Failure.unavailable
        }
        boundContainer = container
        ownerID = owner
        accountGate = ProbeAccountGate(owner: owner, fresh: snapshot.serialization == nil && !snapshot.zoneReady && snapshot.step == .empty && !snapshot.pending)
        guard persist() else { throw Failure.unavailable }
        do {
            var configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                stateSerialization: snapshot.serialization, delegate: self)
            #if PD_MAC_PAIR
            let expected: Step = phase == 3 ? .created : (phase == 4 ? .edited : .empty)
            guard snapshot.step == expected, !pending,
                  phase < 3 || (snapshot.serialization != nil && snapshot.zoneReady) else {
                status = "重开进度不匹配或缺少同步游标"; throw Failure.unavailable
            }
            configuration.automaticallySync = false
            #else
            configuration.subscriptionID = name
            configuration.automaticallySync = true
            #endif
            let sync = CKSyncEngine(configuration)
            engine = sync

            #if PD_MAC_PAIR
            guard sync.state.pendingDatabaseChanges.isEmpty else {
                status = "有未完成的区域操作，已停止"; throw Failure.unavailable
            }
            #endif
            // A crash may separate local persistence from the engine's stateUpdate.
            let stale = sync.state.pendingRecordZoneChanges.filter { !pending || $0 != snapshot.change }
            sync.state.remove(pendingRecordZoneChanges: stale)
            if pending { sync.state.add(pendingRecordZoneChanges: [snapshot.change]) }
            #if PD_MAC_PAIR
            if phase == 2 { snapshot.zoneReady = true } // join only; never recreate a missing zone
            #endif
            operation = "check-before-zone"
            try await requireOwner()
            if !snapshot.zoneReady {
                operation = "save-zone"
                let zone = CKRecordZone(zoneID: snapshot.zoneID)
                sync.state.add(pendingDatabaseChanges: [.saveZone(zone)])
                try await sync.sendChanges(.init(scope: .zoneIDs([zone.zoneID])))
                guard engine === sync, snapshot.zoneReady else { throw Failure.unavailable }
            }
            operation = "fetch-zone"
            status = pending ? "本地待发送，等待自动同步" : "测试区已就绪"
            do {
                try await sync.fetchChanges(.init(scope: .zoneIDs([snapshot.zoneID])))
            } catch let error as CKError where engine === sync {
                failed(error)
                #if PD_MAC_PAIR
                throw error
                #endif
            }
            guard engine === sync else { throw Failure.unavailable }
            accountGate?.finishStartup()
            trace("账号检查通过 event=" + accountEvent)
            ready = true
        } catch {
            if engine != nil { stop("启动失败：" + status) }
            throw error
        }
    }

    func create() {
        #if os(iOS)
        if snapshot.step == .empty { enqueue(.created) }
        #endif
    }

    func edit() {
        #if os(macOS)
        if snapshot.step == .created { enqueue(.edited) }
        #endif
    }

    func remove() {
        #if os(macOS)
        if snapshot.step == .edited { enqueue(.removed) }
        #endif
    }

    private func enqueue(_ step: Step) {
        guard ready, let engine, !pending else { return }
        snapshot.step = step
        snapshot.pending = true
        guard persist() else { return }
        status = "本地已保存，待发送：\(value ?? "删除")"
        engine.state.add(pendingRecordZoneChanges: [snapshot.change])
    }

    func foreground() {
        guard ready, let engine, !fetching else { return }
        fetching = true
        Task {
            defer { fetching = false }
            do {
                try await engine.fetchChanges(.init(scope: .zoneIDs([snapshot.zoneID])))
            } catch {
                if self.engine === engine { status = pending ? "补拉失败，本地仍待发送" : "前台补拉失败" }
            }
        }
    }

    private func stop(_ message: String) {
        ready = false
        let old = engine
        engine = nil
        status = message
        Task { await old?.cancelOperations() }
    }

    @discardableResult
    private func persist() -> Bool {
        guard let file else { return false }
        do {
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            value = snapshot.step.value
            pending = snapshot.pending
            deleted = snapshot.step == .removed
            return true
        } catch {
            stop("本地状态保存失败，已停止同步")
            return false
        }
    }
}

extension ProbeEngine: CKSyncEngineDelegate {
    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                 syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs(engine === syncEngine ? [snapshot.zoneID] : [])
        return options
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, pending, context.options.scope.contains(snapshot.change),
              syncEngine.state.pendingRecordZoneChanges.contains(snapshot.change) else { return nil }
        if deleted { return .init(recordIDsToDelete: [snapshot.recordID]) }
        let record: CKRecord
        if snapshot.step == .created {
            record = CKRecord(recordType: recordType, recordID: snapshot.recordID)
        } else {
            guard snapshot.step == .edited, let data = snapshot.systemFields,
                  let decoder = try? NSKeyedUnarchiver(forReadingFrom: data),
                  let restored = CKRecord(coder: decoder), restored.recordID == snapshot.recordID,
                  restored.recordType == recordType, restored.recordChangeTag != nil else {
                stop("测试记录版本读取失败，已停止同步")
                return nil
            }
            decoder.finishDecoding()
            record = restored
        }
        record["marker"] = value
        record["sampleBody"] = value == "A" ? "列出三种水果" : "列出五种水果"
        return .init(recordsToSave: [record])
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        let id = snapshot.recordID
        switch event {
        case .stateUpdate(let update):
            snapshot.serialization = update.stateSerialization
            persist()
        case .accountChange(let event):
            let decision = accountGate?.inspect(event.changeType) ?? .ambiguous
            accountEvent = decision.rawValue
            trace("账号事件=" + accountEvent)
            guard decision == .initial else {
                stop("账号保护已停止同步：" + decision.rawValue)
                return
            }
            // CKSyncEngine resets its queue before this event. Restore only this
            // fresh run's zone intent, never a foreign user's pending record.
            if operation == "save-zone", !snapshot.zoneReady,
               syncEngine.state.pendingDatabaseChanges.isEmpty {
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: snapshot.zoneID))])
            }
        case .sentDatabaseChanges(let result):
            if result.savedZones.contains(where: { $0.zoneID == id.zoneID }) {
                trace("建区成功回执")
                snapshot.zoneReady = true
                persist()
            } else if let failure = result.failedZoneSaves.first(where: { $0.zone.zoneID == id.zoneID }) {
                failed(failure.error)
            }
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == id.zoneID }) {
                stop("测试区已删除，已停止同步")
            }
        case .didFetchRecordZoneChanges(let result):
            if result.zoneID == id.zoneID, let error = result.error {
                // An automatic fetch can race the very first zone save.
                if !snapshot.zoneReady && error.code == .zoneNotFound { return }
                failed(error)
            }
        case .fetchedRecordZoneChanges(let changes):
            #if PD_MAC_PAIR
            // Only this event proves actual receipt, not a local snapshot or save conflict.
            if changes.deletions.contains(where: { $0.recordID == id }) { received = .removed }
            else if let change = changes.modifications.first(where: { $0.record.recordID == id }) {
                received = (change.record["marker"] as? String) == "A" ? .created : .edited
            }
            #endif
            if changes.deletions.contains(where: { $0.recordID == id }) {
                accept(.removed, record: nil, sent: false)
            } else if let change = changes.modifications.first(where: { $0.record.recordID == id }) {
                receive(change.record, sent: false)
            }
        case .sentRecordZoneChanges(let result):
            if result.deletedRecordIDs.contains(id) {
                accept(.removed, record: nil, sent: true)
            } else if let record = result.savedRecords.first(where: { $0.recordID == id }) {
                receive(record, sent: true)
            } else if let failure = result.failedRecordSaves.first(where: { $0.record.recordID == id }) {
                trace("CloudKit:记录写入失败 " + String(failure.error.code.rawValue))
                if failure.error.code == .serverRecordChanged, let server = failure.error.serverRecord {
                    receive(server, sent: false)
                } else {
                    failed(failure.error)
                }
            } else if let error = result.failedRecordDeletes[id] {
                trace("CloudKit:删除失败 " + String(error.code.rawValue))
                if error.code == .unknownItem { accept(.removed, record: nil, sent: false) }
                else { failed(error) }
            }
        default: break
        }
    }

    private func receive(_ record: CKRecord, sent: Bool) {
        guard record.recordID == snapshot.recordID, record.recordType == recordType,
              let marker = record["marker"] as? String, marker == "A" || marker == "B",
              (record["sampleBody"] as? String) == (marker == "A" ? "列出三种水果" : "列出五种水果") else {
            stop("测试记录格式不符，已停止同步")
            return
        }
        accept(marker == "A" ? .created : .edited, record: record, sent: sent)
    }

    private func accept(_ step: Step, record: CKRecord?, sent: Bool) {
        guard step.rawValue > snapshot.step.rawValue || (step == snapshot.step && pending) else { return }
        #if PD_MAC_PAIR
        if sent { confirmed = step; trace("云端写入回执：" + String(describing: step)) }
        else if received == step { trace("收到变化：" + String(describing: step)) }
        #endif
        let previous = snapshot.change
        snapshot.step = step
        snapshot.pending = false
        snapshot.systemFields = record.map {
            let encoder = NSKeyedArchiver(requiringSecureCoding: true)
            $0.encodeSystemFields(with: encoder)
            encoder.finishEncoding()
            return encoder.encodedData
        }
        guard persist() else { return }
        engine?.state.remove(pendingRecordZoneChanges: [previous])
        status = (sent ? "服务器已确认：" : "已收到云端变化：") + (value ?? "删除")
    }

    private func failed(_ error: CKError) {
        #if PD_MAC_PAIR
        trace("CloudKit:" + String(error.code.rawValue))
        stop("CloudKit 操作失败，已停止")
        #else
        switch error.code {
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
             .requestRateLimited, .operationCancelled:
            status = pending ? "同步暂时失败，本地待发送，等待自动重试" : "同步暂时失败，等待重试"
        default:
            stop("同步失败（\(error.code.rawValue)），已停止同步")
        }
        #endif
    }
}
#endif
