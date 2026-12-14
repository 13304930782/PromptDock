#if DEBUG
import CloudKit
import Combine
import CryptoKit
import Foundation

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

    func start(container: CKContainer, run: String, folder: URL) async throws {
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
        guard persist() else { throw Failure.unavailable }
        do {
            var configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                stateSerialization: snapshot.serialization, delegate: self)
            configuration.subscriptionID = name
            configuration.automaticallySync = true
            let sync = CKSyncEngine(configuration)
            engine = sync

            // A crash may separate local persistence from the engine's stateUpdate.
            let stale = sync.state.pendingRecordZoneChanges.filter { !pending || $0 != snapshot.change }
            sync.state.remove(pendingRecordZoneChanges: stale)
            if pending { sync.state.add(pendingRecordZoneChanges: [snapshot.change]) }
            if !snapshot.zoneReady {
                let zone = CKRecordZone(zoneID: snapshot.zoneID)
                sync.state.add(pendingDatabaseChanges: [.saveZone(zone)])
                try await sync.sendChanges(.init(scope: .zoneIDs([zone.zoneID])))
                guard engine === sync, snapshot.zoneReady else { throw Failure.unavailable }
            }
            status = pending ? "本地待发送，等待自动同步" : "测试区已就绪"
            do {
                try await sync.fetchChanges(.init(scope: .zoneIDs([snapshot.zoneID])))
            } catch let error as CKError where engine === sync {
                failed(error)
            }
            guard engine === sync else { throw Failure.unavailable }
            ready = true
        } catch {
            if engine != nil { stop("启动失败，请检查网络、签名和本地状态") }
            throw Failure.unavailable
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
        case .accountChange:
            stop("iCloud 账号已变化，已停止同步")
        case .sentDatabaseChanges(let result):
            if result.savedZones.contains(where: { $0.zoneID == id.zoneID }) {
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
                if failure.error.code == .serverRecordChanged, let server = failure.error.serverRecord {
                    receive(server, sent: false)
                } else {
                    failed(failure.error)
                }
            } else if let error = result.failedRecordDeletes[id] {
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
        switch error.code {
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
             .requestRateLimited, .operationCancelled:
            status = pending ? "同步暂时失败，本地待发送，等待自动重试" : "同步暂时失败，等待重试"
        default:
            stop("同步失败（\(error.code.rawValue)），已停止同步")
        }
    }
}
#endif
