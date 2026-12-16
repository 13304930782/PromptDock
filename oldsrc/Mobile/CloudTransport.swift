import CloudKit
import Combine
import CryptoKit
import Foundation
import os

#if PD_MAIN_LAB
enum MainLabScope {
    #if PD_BACKUP_PAIR
    // Rerun first-launch verification on an untouched phone store without
    // deleting the previous store or changing the paired Mac's cloud scope.
    #if os(iOS) && PD_FRESH_PHONE_V7
    static let directoryName = "PDBackupPhoneV7"
    static let syncOwnerKey = "PDBackupPhoneV7.boundOwner"
    #else
    static let directoryName = "PDBackupPairV5"
    static let syncOwnerKey = "PDBackupPairV5.boundOwner"
    #endif
    static let cloudPrefix = "PDBackupPairV5"
    #else
    static let directoryName = "PDMainLabV4"
    static let cloudPrefix = directoryName
    static let syncOwnerKey = "cloudSync.boundOwner"
    #endif
    static func validate() throws {
        guard Bundle.main.bundleIdentifier == "com.banghequ.PromptDock.SyncLab",
              Bundle.main.object(forInfoDictionaryKey: "PDMainLab") as? String == directoryName else {
            throw CocoaError(.fileReadNoPermission)
        }
    }
}
#endif

/// Call only after opt-in. Use the same transport for a read and its conditional write.
@MainActor
final class CloudTransport {
    enum Failure: Error {
        case invalidPayload, invalidRecord, staleAccount, unavailableAccount
        case invalidCandidate, localStaging, archiveRead(Error)
    }

    static let maximumBytes = 32 * 1024 * 1024
    private static let recordType = "PDLibrary"
        #if OFFLINE_APP
        private(set) lazy var container: CKContainer = LabRecord.forbidden("cloud")
        #else
    private(set) lazy var container = CKContainer(identifier: "iCloud.com.banghequ.PromptDock")
        #endif
    private let invalidated = OSAllocatedUnfairLock(initialState: false)
    private let observer: AnyCancellable
    private var pendingArchive: (account: String, item: CloudSnapshot, index: CKRecord, next: ArchiveIndex)?
    private var archiveCounts: [String: Int] = [:]
    private var lastRead: (account: String, changeTag: String?)?

    init() {
        // Invalidate synchronously on the posting thread, even for A → B → A.
        observer = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { @Sendable [invalidated] _ in invalidated.withLock { $0 = true } }
    }

    func check() throws {
        #if PD_MAIN_LAB
        try MainLabScope.validate()
        #endif
        try Task.checkCancellation()
        guard !invalidated.withLock({ $0 }) else { throw Failure.unavailableAccount }
    }

    func account() async throws -> String {
        #if targetEnvironment(simulator)
        throw Failure.unavailableAccount
        #else
        try check()
        let status = try await container.accountStatus()
        try check()
        guard status == .available else { throw Failure.unavailableAccount }
        let name = try await container.userRecordID().recordName
        try check()
        guard !name.isEmpty, name != CKCurrentUserDefaultName else { throw Failure.unavailableAccount }
        return SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        #endif
    }

    func verify(_ expected: String) async throws {
        try check()
        let current = try await account()
        try check()
        guard current == expected else { throw Failure.staleAccount }
    }

    private func recordID(_ account: String) -> CKRecord.ID {
        #if PD_MAIN_LAB
        CKRecord.ID(recordName: MainLabScope.cloudPrefix + "-" + account)
        #else
        CKRecord.ID(recordName: "PDLibrary-" + account)
        #endif
    }

    func legacyTag(account: String) async throws -> String? {
        try await verify(account)
        let tag = try await metadataTag(recordID(account))
        try await verify(account)
        return tag
    }

    private func metadataTag(_ id: CKRecord.ID) async throws -> String? {
        try check()
        let results = try await container.privateCloudDatabase.records(for: [id], desiredKeys: [])
        try check()
        return try Self.metadataTag(id, in: results)
    }

    static func metadataTag(_ id: CKRecord.ID, in results: [CKRecord.ID: Result<CKRecord, Error>]) throws -> String? {
        guard results.count == 1 else { throw Failure.invalidRecord }
        guard let record = try Self.archiveRecord(id, in: results) else { return nil }
        guard record.recordID == id, record.recordType == Self.recordType,
              let tag = record.recordChangeTag, !tag.isEmpty else { throw Failure.invalidRecord }
        return tag
    }

    func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
        lastRead = nil
        try await verify(account)
        try check()
        let id = recordID(account)
        let record: CKRecord?
        do {
            record = try await container.privateCloudDatabase.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            record = nil
        }
        try check()
        let library = try record.map { try decode($0, id: id) }
        try await verify(account)
        try check()
        lastRead = (account, record?.recordChangeTag)
        return (library, record)
    }

    private func decode(_ record: CKRecord, id: CKRecord.ID) throws -> CloudLibrary {
        try JSONDecoder().decode(CloudLibrary.self, from: payload(record, id: id))
    }

    private func decodeBackup(_ record: CKRecord, id: CKRecord.ID, account: String) async throws -> CloudLibrary {
        let bytes = try payload(record, id: id)
        guard BackupTree.recognizes(bytes) else { return try JSONDecoder().decode(CloudLibrary.self, from: bytes) }
        return try await BackupTree.load(bytes) { ids in
            try await self.fetchBlocks(ids, account: account)
        }
    }

    private func payload(_ record: CKRecord, id: CKRecord.ID) throws -> Data {
        guard record.recordID == id, record.recordType == Self.recordType,
              record.recordChangeTag != nil,
              let asset = record["payload"] as? CKAsset,
              let url = asset.fileURL, url.isFileURL else { throw Failure.invalidRecord }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize,
              (1...Self.maximumBytes).contains(size) else { throw Failure.invalidPayload }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: size + 1), data.count == size else { throw Failure.invalidPayload }
        return data
    }

    #if DEBUG
    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
        // Even initial creation requires a confirmed miss, never a failed fetch.
        guard let read = lastRead, read.account == account, read.changeTag == record?.recordChangeTag
        else { throw Failure.invalidRecord }
        lastRead = nil
        try check()
        let id = recordID(account)
        let target = record ?? CKRecord(recordType: Self.recordType, recordID: id)
        guard target.recordID == id, target.recordType == Self.recordType,
              target.changedKeys().isEmpty,
              record == nil || target.recordChangeTag != nil else { throw Failure.invalidRecord }

        _ = try await save(library, to: target, account: account)
    }

    #endif

    // Shared bounded asset writer. A snapshot is one conditional replacement,
    // never a delete followed by a create, and never consumes lastRead.
    private var confirmedBlocks: (account: String, root: Data)?
    private func save(_ library: CloudLibrary, to target: CKRecord, account: String, incremental: Bool = false,
                      beforeCommit: () async throws -> Void = {}) async throws -> CKRecord {
        try check()
        let data: Data
        if incremental {
            let plan = try BackupTree.plan(library)
            if confirmedBlocks?.account != account || confirmedBlocks?.root != plan.root {
                try await ensureBlocks(plan.blocks, account: account)
                confirmedBlocks = (account, plan.root)
            }
            data = plan.root
        } else { data = try JSONEncoder().encode(library) }
        return try await saveAsset(data, to: target, account: account, beforeCommit: beforeCommit)
    }

    private func saveAsset(_ data: Data, to target: CKRecord, account: String,
                           beforeCommit: () async throws -> Void = {}) async throws -> CKRecord {
        try check()
        let id = target.recordID
        guard (1...Self.maximumBytes).contains(data.count) else { throw Failure.invalidCandidate }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        do { try data.write(to: url, options: .atomic) }
        catch { throw Failure.localStaging }
        target["payload"] = CKAsset(fileURL: url)
        let operation = CKModifyRecordsOperation(recordsToSave: [target], recordIDsToDelete: nil)
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = false // Default zone; surface the single record's error below.
        let cancellation = NotificationCenter.default.publisher(for: .CKAccountChanged)
            .sink { @Sendable _ in operation.cancel() }
        defer { cancellation.cancel() }

        try await verify(account)
        try await beforeCommit()
        let saved: CKRecord = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CKRecord, Error>) in
                let item = OSAllocatedUnfairLock<Result<CKRecord, Error>?>(initialState: nil)
                operation.perRecordSaveBlock = { key, result in
                    if key == id { item.withLock { $0 = result } }
                }
                operation.modifyRecordsResultBlock = { result in
                    if case .failure(let error as CKError) = result,
                       let itemError = error.partialErrorsByItemID?[id] {
                        continuation.resume(throwing: itemError)
                    } else if case .failure(let error) = result {
                        continuation.resume(throwing: error)
                    } else if let saved = item.withLock({ $0 }) {
                        continuation.resume(with: saved)
                    } else {
                        continuation.resume(throwing: Failure.invalidRecord)
                    }
                }
                do {
                    try check()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                container.privateCloudDatabase.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
        try await verify(account)
        try check()
        return saved
    }
}

struct CloudSnapshot: Identifiable, Equatable {
    let id: String  // Slot plus server change tag: a recycled slot is a different selection.
    let date: Date
    let count: Int  // -1 when not known: the existing schema has only an asset.

    func checkRevision(_ current: CloudSnapshot) throws {
        // A peer recycling a selected slot is a conflict, not a corrupt backup.
        guard current.id == id else { throw CKError(.serverRecordChanged) }
        guard current.date == date else { throw CloudTransport.Failure.invalidRecord }
    }
}

@MainActor protocol CloudArchiveTransport: LibraryTransport {
    var stagedNewRevision: Bool? { get }
    func snapshots(account: String) async throws -> [CloudSnapshot]
    func archive(_ library: CloudLibrary, account: String) async throws -> [CloudSnapshot]
    func snapshot(_ item: CloudSnapshot, account: String) async throws -> CloudLibrary
    // After verifying the head (or deciding on a history-only save), publish
    // the exact staged revision. Only then should snapshots() include it.
    func commitArchive(_ item: CloudSnapshot, account: String) async throws
}

extension CloudArchiveTransport {
    var stagedNewRevision: Bool? { nil }
    // In-memory stores that already publish on archive().
    func commitArchive(_ item: CloudSnapshot, account: String) async throws {}
}

@MainActor enum CloudArchivePolicy {
    static let capacity = 7

    static func newestFirst(_ a: CloudSnapshot, _ b: CloudSnapshot) -> Bool {
        a.date == b.date ? a.id > b.id : a.date > b.date
    }

    /// The replacement is a logical eviction, never a physical write target.
    /// A server timestamp tie must not select a different item for verification.
    static func archive(_ library: CloudLibrary, items: [CloudSnapshot], now: Date, ownPredecessor: String? = nil,
                        load: (CloudSnapshot) async throws -> CloudLibrary,
                        save: (CloudSnapshot?) async throws -> CloudSnapshot) async throws -> [CloudSnapshot] {
        do { _ = try library.materialized(over: library.library) } // validates references and tombstones
        catch { throw CloudTransport.Failure.invalidCandidate }
        var replacing = items.count == capacity ? items.last : nil
        if let latest = items.first {
            let previous = try await load(latest)
            if previous.sameContent(as: library) { return items }
            let age = now.timeIntervalSince(latest.date)
            if latest.id == ownPredecessor, (0..<60).contains(age), !removedRows(from: previous.library, to: library.library) {
                replacing = latest
            }
        }
        let saved = try await save(replacing)
        return [saved] + items.filter { $0.id != replacing?.id }
    }

    /// Keep the confirmed IDs unchanged while fencing concurrent writers.
    /// A save callback can refer to a local CKAsset; always fetch the exact
    /// server revision afresh before returning a promotable reservation.
    static func stage<Token>(_ candidate: CloudLibrary, confirmed: ArchiveIndex,
                             reserve: @MainActor (ArchiveIndex) async throws -> Token,
                             writeSpare: () async throws -> CloudSnapshot,
                             load: (CloudSnapshot) async throws -> CloudLibrary) async throws -> (CloudSnapshot, Token) {
        let token = try await reserve(ArchiveIndex(confirmed: confirmed.confirmed))
        let saved = try await writeSpare()
        let recovered = try await load(saved)
        guard recovered.sameContent(as: candidate) else { throw CloudTransport.Failure.invalidPayload }
        _ = try recovered.materialized(over: candidate.library)
        return (saved, token)
    }

    // Counts alone miss an insertion and deletion in the same revision.
    private static func removedRows(from a: PromptDockBackup, to b: PromptDockBackup) -> Bool {
        func removed<T>(_ old: [T], _ new: [T], _ id: KeyPath<T, UUID>) -> Bool {
            !Set<UUID>(old.map { $0[keyPath: id] }).isSubset(of: Set<UUID>(new.map { $0[keyPath: id] }))
        }
        return removed(a.prompts, b.prompts, \.id) || removed(a.categories, b.categories, \.id)
            || removed(a.versions, b.versions, \.id) || removed(a.tags, b.tags, \.id)
            || removed(a.smartCollections, b.smartCollections, \.id)
            || removed(a.variableDefinitions, b.variableDefinitions, \.id)
    }
}

// Each revision names the slot AND its CloudKit change tag. A reservation
// changes only the nonce, never the confirmed list visible to readers.
struct ArchiveIndex: Codable, Equatable {
    var nonce = UUID()
    let confirmed: [String]
}

// Build 4 and V2 archive rings remain read-only. The download head stays V2.
@MainActor struct BackupNamespace {
    let head: CKRecord.ID
    let legacyHead: CKRecord.ID
    let slots: [CKRecord.ID]
    let legacySlots: [CKRecord.ID]
    let index: CKRecord.ID
    let stagingSlots: [CKRecord.ID]

    init(base: String) {
        let prefix = base + "-backupV2"
        index = CKRecord.ID(recordName: base + "-historyV3-index")
        stagingSlots = (0...CloudArchivePolicy.capacity).map { CKRecord.ID(recordName: base + "-historyV3-" + String($0)) }
        head = CKRecord.ID(recordName: prefix + "-current")
        legacyHead = CKRecord.ID(recordName: base + "-backup-current")
        slots = (0..<CloudArchivePolicy.capacity).map { CKRecord.ID(recordName: prefix + "-snapshot-" + String($0)) }
        legacySlots = (0..<7).map { CKRecord.ID(recordName: base + "-snapshot-" + String($0)) }
    }

    func readHead(fetch: (CKRecord.ID) async throws -> CKRecord) async throws -> CKRecord? {
        for id in [head, legacyHead] {
            do {
                let record = try await fetch(id)
                guard record.recordID == id else { throw CloudTransport.Failure.invalidRecord }
                return record
            } catch let error as CKError where error.code == .unknownItem { continue }
        }
        return nil
    }

    func headTarget(replacing record: CKRecord?) throws -> CKRecord {
        if let record {
            if record.recordID == head { return record } // preserve CloudKit CAS token
            guard record.recordID == legacyHead else { throw CloudTransport.Failure.invalidRecord }
        }
        return CKRecord(recordType: "PDLibrary", recordID: head)
    }

    func checkPromotion(expected: String?, actual: String?) throws {
        guard expected == actual else { throw CKError(.serverRecordChanged) }
    }

    func confirmedSlots(_ index: ArchiveIndex) throws -> [CKRecord.ID] {
        guard index.confirmed.count <= CloudArchivePolicy.capacity else { throw CloudTransport.Failure.invalidRecord }
        var seen = Set<CKRecord.ID>()
        return try index.confirmed.map { revision in
            guard let id = stagingSlots.first(where: { revision.hasPrefix($0.recordName + ":") }),
                  revision != id.recordName + ":", seen.insert(id).inserted else { throw CloudTransport.Failure.invalidRecord }
            return id
        }
    }

    func spare(_ index: ArchiveIndex) throws -> CKRecord.ID {
        let occupied = try confirmedSlots(index)
        guard let spare = stagingSlots.first(where: { !occupied.contains($0) }) else { throw CloudTransport.Failure.invalidRecord }
        return spare
    }

    // The older rings fill unused display space only, never the V3 index.
    func olderHistory(confirmedCount: Int, lookup: (CKRecord.ID) throws -> CloudSnapshot?) rethrows -> [CloudSnapshot] {
        var older: [CloudSnapshot] = []
        for ring in [slots, legacySlots] where confirmedCount + older.count < CloudArchivePolicy.capacity {
            older += try ring.compactMap(lookup).sorted(by: CloudArchivePolicy.newestFirst)
        }
        return older
    }

    func visible(_ items: [CloudSnapshot], legacy: [CloudSnapshot]) -> [CloudSnapshot] {
        Array((items + legacy).prefix(CloudArchivePolicy.capacity))
    }
}

extension CloudTransport: CloudArchiveTransport {
    var stagedNewRevision: Bool? { pendingArchive != nil }
    func backupNamespace(account: String) -> BackupNamespace {
        BackupNamespace(base: recordID(account).recordName)
    }

    func archiveIDs(account: String) -> [CKRecord.ID] {
        backupNamespace(account: account).slots
    }

    private func descriptor(_ record: CKRecord, expected: CKRecord.ID) throws -> CloudSnapshot {
        guard record.recordID == expected, record.recordType == Self.recordType,
              let tag = record.recordChangeTag, !tag.isEmpty,
              let date = record.modificationDate, date.timeIntervalSince1970.isFinite
        else { throw Failure.invalidRecord }
        let id = expected.recordName + ":" + tag
        return CloudSnapshot(id: id, date: date, count: archiveCounts[id] ?? -1)
    }

    private struct Inventory {
        let index: CKRecord?
        let confirmed: ArchiveIndex
        var items: [CloudSnapshot] = []
        var legacy: [CloudSnapshot] = []
    }

    // Only an explicit per-ID unknownItem is a free slot. Missing callbacks,
    // aggregate errors and other per-item failures invalidate the whole scan.
    static func archiveRecord(_ id: CKRecord.ID, in results: [CKRecord.ID: Result<CKRecord, Error>]) throws -> CKRecord? {
        guard let result = results[id] else { throw Failure.invalidRecord }
        do { return try result.get() }
        catch let error as CKError where error.code == .unknownItem { return nil }
    }

    private func readIndex(_ namespace: BackupNamespace) async throws -> (CKRecord?, ArchiveIndex) {
        try check()
        let record: CKRecord
        do { record = try await container.privateCloudDatabase.record(for: namespace.index) }
        catch let error as CKError where error.code == .unknownItem { return (nil, ArchiveIndex(confirmed: [])) }
        try check()
        _ = try descriptor(record, expected: namespace.index)
        let index = try JSONDecoder().decode(ArchiveIndex.self, from: payload(record, id: namespace.index))
        _ = try namespace.confirmedSlots(index)
        return (record, index)
    }

    private func inventory(account: String) async throws -> Inventory {
        try await verify(account)
        let namespace = backupNamespace(account: account)
        let (record, index) = try await readIndex(namespace)
        let confirmed = try namespace.confirmedSlots(index)
        let ids = confirmed + (confirmed.count < CloudArchivePolicy.capacity ? namespace.slots + namespace.legacySlots : [])
        try check()
        let results = try await container.privateCloudDatabase.records(for: ids, desiredKeys: [])
        try check()
        guard results.count == ids.count else { throw Failure.invalidRecord }
        var list = Inventory(index: record, confirmed: index)
        for (id, revision) in zip(confirmed, index.confirmed) {
            guard let record = try Self.archiveRecord(id, in: results) else { throw Failure.invalidRecord }
            let item = try descriptor(record, expected: id)
            guard item.id == revision else { throw CKError(.serverRecordChanged) }
            list.items.append(item)
        }
        list.legacy = try namespace.olderHistory(confirmedCount: list.items.count) { id in
            guard let record = try Self.archiveRecord(id, in: results) else { return nil }
            return try descriptor(record, expected: id)
        }
        try await verify(account)
        let live = Set((list.items + list.legacy).map(\.id))
        archiveCounts = archiveCounts.filter { live.contains($0.key) }
        return list
    }

    func snapshots(account: String) async throws -> [CloudSnapshot] {
        let list = try await inventory(account: account)
        return backupNamespace(account: account).visible(list.items, legacy: list.legacy)
    }

    func snapshot(_ item: CloudSnapshot, account: String) async throws -> CloudLibrary {
        let namespace = backupNamespace(account: account)
        guard let id = (namespace.stagingSlots + namespace.slots + namespace.legacySlots).first(where: { item.id.hasPrefix($0.recordName + ":") })
        else { throw Failure.invalidRecord }
        try await verify(account)
        let record = try await container.privateCloudDatabase.record(for: id)
        try check()
        let current = try descriptor(record, expected: id)
        try item.checkRevision(current)
        let library = try await decodeBackup(record, id: id, account: account)
        guard library.library.variableDefinitions.allSatisfy({ $0.defaultValue.isEmpty }),
              item.count == -1 || item.count == library.library.prompts.count else { throw Failure.invalidPayload }
        _ = try library.materialized(over: library.library)
        try await verify(account)
        archiveCounts[item.id] = library.library.prompts.count
        return library
    }

    func archive(_ library: CloudLibrary, account: String) async throws -> [CloudSnapshot] {
        try await archive(library, account: account, incremental: false)
    }
    func archiveIncrementally(_ value: CloudLibrary, account: String) async throws -> [CloudSnapshot] {
        try await archive(value, account: account, incremental: true)
    }
    private func archive(_ library: CloudLibrary, account: String, incremental: Bool) async throws -> [CloudSnapshot] {
        let list: Inventory
        do { list = try await inventory(account: account) }
        catch { throw Failure.archiveRead(error) }
        let namespace = backupNamespace(account: account)
        // A V2 latest already materialized on this account also suppresses a
        // duplicate first V3 upload. Do not index that externally mutable slot.
        if list.items.isEmpty, let latest = list.legacy.first,
           namespace.slots.contains(where: { latest.id.hasPrefix($0.recordName + ":") }) {
            let previous: CloudLibrary
            do { previous = try await snapshot(latest, account: account) }
            catch { throw Failure.archiveRead(error) }
            if previous.sameContent(as: library) {
                _ = try library.materialized(over: library.library)
                return namespace.visible([], legacy: list.legacy)
            }
        }
        var reservation: CKRecord?
        let items = try await CloudArchivePolicy.archive(library, items: list.items, now: .now, ownPredecessor: UserDefaults.standard.string(forKey: namespace.index.recordName + ".lastWriterRevision")) { item in
            do { return try await self.snapshot(item, account: account) }
            catch { throw Failure.archiveRead(error) }
        } save: { _ in
            // Capture the spare's CAS token BEFORE reserving the index. A
            // concurrent stage either loses that slot CAS or fences our index
            // CAS. Never refetch a newer spare token under an old reservation.
            let spareID = try namespace.spare(list.confirmed)
            try await self.verify(account)
            let metadata = try await self.container.privateCloudDatabase.records(for: [spareID], desiredKeys: [])
            try self.check()
            _ = try Self.metadataTag(spareID, in: metadata)
            let spare = try Self.archiveRecord(spareID, in: metadata) ?? CKRecord(recordType: Self.recordType, recordID: spareID)
            let target = list.index ?? CKRecord(recordType: Self.recordType, recordID: namespace.index)
            let (item, token) = try await CloudArchivePolicy.stage(library, confirmed: list.confirmed) { fence in
                try await self.saveIndex(fence, to: target, account: account)
            } writeSpare: {
                let saved = try await self.save(library, to: spare, account: account, incremental: incremental)
                return try self.descriptor(saved, expected: spareID)
            } load: { try await self.snapshot($0, account: account) }
            reservation = token
            return item
        }
        try check()
        let visible = namespace.visible(items, legacy: list.legacy).map {
            CloudSnapshot(id: $0.id, date: $0.date, count: archiveCounts[$0.id] ?? $0.count)
        }
        if let reservation, let item = visible.first {
            pendingArchive = (account, item, reservation, ArchiveIndex(confirmed: items.map(\.id)))
        }
        return visible
    }

    private func saveIndex(_ index: ArchiveIndex, to target: CKRecord, account: String) async throws -> CKRecord {
        let namespace = backupNamespace(account: account)
        guard target.recordID == namespace.index else { throw Failure.invalidRecord }
        _ = try namespace.confirmedSlots(index)
        let saved = try await saveAsset(JSONEncoder().encode(index), to: target, account: account)
        let revision = try descriptor(saved, expected: namespace.index)
        let (fetched, actual) = try await readIndex(namespace)
        guard let fetched, actual == index, try descriptor(fetched, expected: namespace.index).id == revision.id
        else { throw CKError(.serverRecordChanged) }
        try await verify(account)
        return fetched
    }

    func commitArchive(_ item: CloudSnapshot, account: String) async throws {
        if let pending = pendingArchive, pending.account == account, pending.item == item {
            pendingArchive = nil
            _ = try await saveIndex(pending.next, to: pending.index, account: account)
            UserDefaults.standard.set(item.id, forKey: backupNamespace(account: account).index.recordName + ".lastWriterRevision")
        } else {
            // A duplicate has no pending write. Never silently accept a
            // superseded stage, even if the transport has been reused.
            let current = try await snapshots(account: account)
            guard current.first?.id == item.id, current.first?.date == item.date else { throw CKError(.serverRecordChanged) }
        }
    }
}

extension CloudTransport: IncrementalBackupStore {
    func current(account: String) async throws -> (CloudLibrary?, CKRecord?) {
        try await verify(account)
        let record = try await backupNamespace(account: account).readHead { id in
            try self.check()
            return try await self.container.privateCloudDatabase.record(for: id)
        }
        try check()
        var value: CloudLibrary?
        if let record {
            guard record.recordChangeTag?.isEmpty == false else { throw Failure.invalidRecord }
            let decoded = try await decodeBackup(record, id: record.recordID, account: account)
            _ = try decoded.materialized(over: decoded.library)
            value = decoded
        }
        try await verify(account)
        return (value, record)
    }
    func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws {
        try await publish(value, replacing: replacing, account: account, incremental: false)
    }
    func publishIncrementally(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws {
        try await publish(value, replacing: replacing, account: account, incremental: true)
    }
    private func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String, incremental: Bool) async throws {
        let namespace = backupNamespace(account: account)
        if let replacing {
            guard replacing.recordType == Self.recordType, replacing.changedKeys().isEmpty,
                  replacing.recordChangeTag?.isEmpty == false else { throw Failure.invalidRecord }
        }
        let target = try namespace.headTarget(replacing: replacing)
        let expected = replacing?.recordChangeTag
        _ = try await save(value, to: target, account: account, incremental: incremental) {
            guard replacing?.recordID != namespace.head else { return }
            // Default-zone CAS covers only the new head. Recheck the old one
            // after staging/uploads, including a previously confirmed miss.
            let tag = try await self.metadataTag(namespace.legacyHead)
            try namespace.checkPromotion(expected: expected, actual: tag)
        }
    }
}
