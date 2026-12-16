import CloudKit
import Foundation
import SwiftData
import CryptoKit

#if !DEBUG && (PD_MAIN_LAB || PD_SIX_DEMO || PD_BACKUP_REHEARSAL || PD_BACKUP_PAIR)
#error("Test-only storage or example data is forbidden in a daily build")
#endif

// Raw evidence is part of the preview. A zone disappearing between reads
// is not interchangeable with unknownItem answers from an existing zone.
enum DailyRecoveryEvidence: Equatable {
    enum Status: Equatable { case live, tombstone, missing }
    case unavailable
    case zoneAbsent
    case records([String: Status])
}

extension SixStore {
    /// Even a known live row absent from disk can be an uncaptured local
    /// delete. Do not turn a restore into a new revision of such a row.
    static func recoveryHistory(in context: ModelContext) throws -> Set<String> {
        guard context.container.schema.entities.contains(where: { $0.name == "ProbeJournal" }) else { return [] }
        // dailyExclusions checks the account, journal identity and scope.
        // Reject a stale cached journal even if another context saved no UI rows.
        let cached = try context.fetch(FetchDescriptor<ProbeJournal>()).first
        let reader = ModelContext(context.container)
        let entries = try reader.fetch(FetchDescriptor<ProbeJournal>())
        guard entries.count <= 1, entries.first?.persistentModelID == cached?.persistentModelID,
              entries.first?.payload == cached?.payload else { throw Problem.stale }
        guard let journal = entries.first else { return [] }
        let saved = try JSONDecoder().decode(Ledger.self, from: journal.payload)
        var keys = Set(saved.known.keys)
        keys.formUnion(saved.queue.keys)
        keys.formUnion(saved.remote.keys)
        keys.formUnion(saved.deferred.keys)
        keys.formUnion(saved.conflicts.keys)
        keys.formUnion(saved.archived.keys)
        if let legacy = saved.legacy {
            keys.formUnion(legacy.holds.keys)
            keys.formUnion(legacy.seen.keys.filter { legacy.seen[$0] == .tombstone })
        }
        return keys
    }
}

/// Recovery may read an existing private zone, but must not start sync,
/// create a zone, advance a cursor, or acknowledge any pending changes.
@MainActor protocol DailyRecoveryReader {
    func dailyRecovery(_ names: Set<String>, account: String) async throws -> DailyRecoveryEvidence
}

extension CloudTransport: DailyRecoveryReader {
    func dailyRecovery(_ names: Set<String>, account: String) async throws -> DailyRecoveryEvidence {
        try await verify(account)
        let zone = SixBridge.dailyZone(account: account, environment: DailyRows.environment)
        let wire = SixWire(dailyZone: CKRecordZone.ID(zoneName: zone))
        let keys = names.map { CKRecord.ID(recordName: $0, zoneID: wire.zone) }
        var answers = [String: DailyRecoveryEvidence.Status]()
        for start in stride(from: 0, to: keys.count, by: 100) {
            try check()
            let batch = Array(keys[start...].prefix(100))
            let results: [CKRecord.ID: Result<CKRecord, Error>]
            do { results = try await container.privateCloudDatabase.records(for: batch) }
            catch let error as CKError where error.code == .zoneNotFound && start == 0 {
                try await verify(account)
                return .zoneAbsent
            }
            if start == 0, Set(results.keys) == Set(batch), results.values.allSatisfy({ result in
                guard case let .failure(error) = result else { return false }
                return (error as? CKError)?.code == .zoneNotFound
            }) {
                try await verify(account)
                return .zoneAbsent
            }
            // existing validates every answer; only explicit unknownItem is absent.
            let found = try SixBridge.existing(in: results, requested: batch)
            for id in batch { answers[id.recordName] = .missing }
            for record in found {
                let (key, row) = try wire.decode(record)
                answers[key] = row == .tombstone ? .tombstone : .live
            }
        }
        try await verify(account)
        return .records(answers)
    }
}

@MainActor enum DailyFavorite {
    static func toggle(_ prompt: Prompt, in context: ModelContext) throws {
        guard prompt.modelContext === context, !prompt.isDeleted else { throw CocoaError(.fileNoSuchFile) }
        prompt.isFavorite.toggle()
        do { try context.save() }
        catch { context.rollback(); throw error }
    }
}

/// The UI's original context owns the ledger. It travels with the same private
/// store; offline saves are rediscovered from committed rows after a relaunch.
@MainActor final class DailyRows {
    private(set) var transport: SixBridge?
    private var captureTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    let store: SixStore
    let context: ModelContext
    var onEdit: (() -> Void)?
    var onCaptured: (() -> Void)?
    private(set) var capturing = false
    var onFailure: ((Error) -> Void)?
    static let environment: String = {
        #if DEBUG
        return "Development"
        #else
        return "Production"
        #endif
    }()
    init(context: ModelContext, account: String, baseline: CloudLibrary?, pending: [UUID: PromptDockBackup.PromptRecord]?, candidate: CloudLibrary?, legacyRead: SixStore.LegacyRead = .notApplicable) throws {
        self.context = context
        store = try SixStore(context, scope: SixBridge.dailyScope(account: account, environment: Self.environment))
        try store.bootstrapDaily(baseline: baseline, pending: pending, candidate: candidate, legacyRead: legacyRead)
        try store.capture()
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: .main) { [weak self] _ in
            // This context is main-actor isolated. Check while the save is on
            // the stack so remote applies and cursor commits never look local.
            MainActor.assumeIsolated {
                guard let self, self.observer != nil, !self.store.savingLedger else { return }
                self.capturing = true
                self.onEdit?()
                self.captureTask?.cancel()
                self.captureTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    guard let self, self.observer != nil, !self.context.hasChanges else { return }
                    self.capturing = false
                    do { try self.store.capture(); self.onCaptured?() } catch { self.onFailure?(error) }
                }
            }
        }
    }
    func captureNow() throws {
        try store.capture()
        captureTask?.cancel(); captureTask = nil
        capturing = false
    }
    func start(account: String) async throws {
        #if OFFLINE_APP
        let container: CKContainer = LabRecord.forbidden("daily")
        #else
        let container = CKContainer(identifier: "iCloud.com.banghequ.PromptDock")
        #endif
        let owner = try await SixBridge.currentOwner(in: container)
        let digest = SHA256.hash(data: Data(owner.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
        try Task.checkCancellation()
        guard observer != nil else { throw CancellationError() }
        guard digest == account else { throw SixBridge.Failure.ownerMismatch }
        let bridge = SixBridge(store: store, container: container, owner: owner, environment: Self.environment)
        transport = bridge
        bridge.onStop = { [weak self] error in self?.onFailure?(error) }
        try await bridge.start(environment: Self.environment)
    }
    func shutdown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        captureTask?.cancel(); captureTask = nil
        observer = nil; store.onChange = nil; onCaptured = nil; onEdit = nil; onFailure = nil
        transport?.shutdown(); transport = nil
    }
}
