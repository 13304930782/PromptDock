import CloudKit
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor final class CloudArchiveTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    private func fixture() -> CloudLibrary {
        let id = UUID()
        return CloudLibrary(library: PromptDockBackup(
            formatVersion: 2, createdAt: now, appVersion: "test",
            prompts: [.init(id: id, title: "Trip", category: "Planning", content: "Visit {{city}}",
                            createdDate: now, updatedDate: now, isFavorite: false)],
            categories: [.init(id: UUID(), name: "Planning", systemImage: "map", sortOrder: 0,
                               createdDate: now, isBuiltIn: false, iconKind: .sfSymbol)],
            variableDefinitions: [.init(id: UUID(), promptID: id, name: "city", label: "City",
                                        defaultValue: "", order: 0, isRepeatable: false)]))
    }

    private func items(_ count: Int) -> [CloudSnapshot] {
        (0..<count).map { CloudSnapshot(id: String($0), date: now.addingTimeInterval(-Double($0 + 1)), count: 1) }
    }

    func testSevenStableSlotsPerAccountAndOnlyExplicitMissIsVacant() async throws {
        // The lazy CKContainer is never touched.
        let transport = CloudTransport()
        let slots = transport.archiveIDs(account: "a")
        XCTAssertEqual(slots.count, 7)
        XCTAssertEqual(Set(slots).count, 7)
        XCTAssertEqual(slots, transport.archiveIDs(account: "a"))
        XCTAssertTrue(Set(slots).isDisjoint(with: transport.archiveIDs(account: "b")))
        let id = slots[0]
        XCTAssertNil(try CloudTransport.archiveRecord(id, in: [id: .failure(CKError(.unknownItem))]))
        XCTAssertThrowsError(try CloudTransport.archiveRecord(id, in: [:]))
        XCTAssertThrowsError(try CloudTransport.archiveRecord(id, in: [id: .failure(CKError(.networkFailure))]))
        XCTAssertThrowsError(try CloudTransport.archiveRecord(id, in: [id: .failure(CKError(.partialFailure))]))
    }

    func testDuplicateSkipsWriteEvenAfterWindowAndIgnoresRedactedDefaults() async throws {
        let old = fixture(), list = items(3)
        var next = old
        next.library.createdAt = now.addingTimeInterval(90)
        next.library.variableDefinitions[0].defaultValue = "local-only"
        let result = try await CloudArchivePolicy.archive(next, items: list, now: next.library.createdAt) { item in
            XCTAssertEqual(item, list.first)
            return old
        } save: { _ in
            XCTFail("Unexpected replacement")
            throw CancellationError()
        }
        XCTAssertEqual(result, list)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(next), as: UTF8.self).contains("local-only"))
    }

    func testRapidEditCoalescesButDeletionWithSameRowCountRetainsLatest() async throws {
        let old = fixture(), list = items(3)
        let saved = CloudSnapshot(id: "new", date: now, count: 1)
        var next = old
        next.library.prompts[0].content = "Changed"
        let peer = try await CloudArchivePolicy.archive(next, items: list, now: now) { _ in old } save: { target in
            XCTAssertNil(target)
            return saved
        }
        XCTAssertEqual(peer, [saved] + list)
        let edited = try await CloudArchivePolicy.archive(next, items: list, now: now, ownPredecessor: list.first?.id) { _ in old } save: { target in
            XCTAssertEqual(target, list.first)
            return saved
        }
        XCTAssertEqual(edited, [saved] + Array(list.dropFirst()))
        next.library.prompts[0].id = UUID()
        next.library.variableDefinitions[0].promptID = next.library.prompts[0].id
        let deleted = try await CloudArchivePolicy.archive(next, items: list, now: now, ownPredecessor: list.first?.id) { _ in old } save: { target in
            XCTAssertNil(target)
            return saved
        }
        XCTAssertEqual(deleted, [saved] + list)
    }

    func testFullInventoryReplacesOnlyOldestAfterSuccess() async throws {
        let old = fixture(), list = items(7), date = now.addingTimeInterval(61)
        var next = old
        next.library.prompts[0].content = "Changed"
        let saved = CloudSnapshot(id: "new", date: date, count: 1)
        for fail in [true, false] {
            do {
                let result = try await CloudArchivePolicy.archive(next, items: list, now: date) { _ in old } save: { target in
                    XCTAssertEqual(target, list.last)
                    if fail { throw CKError(.serverRecordChanged) }
                    return saved
                }
                XCTAssertFalse(fail)
                XCTAssertEqual(result, [saved] + Array(list.dropLast()))
            } catch let error as CKError where error.code == .serverRecordChanged {
                XCTAssertTrue(fail)
            }
        }
    }

    func testFailedEighthAndRapidReplacementPreserveEveryConfirmedRevision() async throws {
        enum Fault: CaseIterable, Error { case reserve, write, staleRevision, corrupt, publish, none }
        let namespace = BackupNamespace(base: "account")
        let slots = Array(namespace.stagingSlots.prefix(7))
        let list = slots.enumerated().map { offset, slot in
            CloudSnapshot(id: slot.recordName + ":old", date: now.addingTimeInterval(-Double(offset)), count: 1)
        }
        let before = ArchiveIndex(confirmed: list.map(\.id))
        let originals = Dictionary(uniqueKeysWithValues: slots.map { ($0, fixture()) })
        let latest = try XCTUnwrap(originals[slots[0]])
        var next = latest
        next.library.prompts[0].content = "Eighth"
        for rapid in [true, false] {
            for fault in Fault.allCases {
                var index = before
                var storage = originals
                let spare = try namespace.spare(index)
                let date = rapid ? now : now.addingTimeInterval(61)
                let saved = CloudSnapshot(id: spare.recordName + ":new", date: date, count: 1)
                do {
                    let pending = try await CloudArchivePolicy.archive(next, items: list, now: date, ownPredecessor: list.first?.id) { _ in latest } save: { replacing in
                        XCTAssertEqual(replacing, rapid ? list.first : list.last)
                        let (item, token) = try await CloudArchivePolicy.stage(next, confirmed: index) { fence in
                            if fault == .reserve { throw Fault.reserve }
                            index = fence
                            return fence.nonce
                        } writeSpare: {
                            storage[spare] = fault == .corrupt ? latest : next
                            if fault == .write { throw Fault.write }
                            return saved
                        } load: { item in
                            XCTAssertEqual(item, saved)
                            if fault == .staleRevision { throw Fault.staleRevision }
                            return try XCTUnwrap(storage[spare])
                        }
                        XCTAssertEqual(index.nonce, token)
                        return item
                    }
                    XCTAssertEqual(index.confirmed, before.confirmed)
                    if fault == .publish { throw Fault.publish }
                    XCTAssertEqual(fault, .none)
                    XCTAssertEqual(pending.first, saved) // even on a server timestamp tie
                    index = ArchiveIndex(confirmed: pending.map(\.id))
                    XCTAssertEqual(try namespace.spare(index), rapid ? slots[0] : slots[6])
                } catch CloudTransport.Failure.invalidPayload {
                    XCTAssertEqual(fault, .corrupt)
                } catch let failure as Fault {
                    XCTAssertEqual(failure, fault)
                }
                if fault != .none {
                    XCTAssertEqual(index.confirmed, before.confirmed)
                    XCTAssertEqual(try namespace.confirmedSlots(index), slots)
                    for id in slots { XCTAssertEqual(storage[id], originals[id]) }
                }
            }
        }
    }

    func testOldClientRecyclesHistoryAndPublishesSharedHeadAfterV3Commit() async throws {
        let ids = BackupNamespace(base: "account")
        // Freeze 3027802's write addresses independently of the new namespace.
        let head = CKRecord.ID(recordName: "account-backupV2-current")
        let slot = CKRecord.ID(recordName: "account-backupV2-snapshot-0")
        let v1 = CKRecord.ID(recordName: "account-snapshot-0")
        let old = fixture(), candidate = fixture(), peer = fixture()
        var data: [CKRecord.ID: CloudLibrary] = [:]
        var metadata: [CKRecord.ID: CloudSnapshot] = [:]
        func put(_ id: CKRecord.ID, _ tag: String, _ value: CloudLibrary, _ date: Date) -> CloudSnapshot {
            let item = CloudSnapshot(id: id.recordName + ":" + tag, date: date, count: 1)
            metadata[id] = item
            data[id] = value
            return item
        }
        func history(_ confirmed: [CloudSnapshot]) -> [CloudSnapshot] {
            let older = ids.olderHistory(confirmedCount: confirmed.count) { metadata[$0] }
            return ids.visible(confirmed, legacy: older)
        }
        let legacy = put(v1, "v1", old, now)
        let selected = put(slot, "before", old, now)
        XCTAssertEqual(history([]), [selected, legacy])
        let empty = ArchiveIndex(confirmed: [])
        let spare = try ids.spare(empty)
        let (saved, _) = try await CloudArchivePolicy.stage(candidate, confirmed: empty) { fence in
            XCTAssertTrue(fence.confirmed.isEmpty)
            return fence.nonce
        } writeSpare: {
            put(spare, "v3", candidate, self.now)
        } load: { item in
            try item.checkRevision(XCTUnwrap(metadata[spare]))
            return try XCTUnwrap(data[spare])
        }
        let index = ArchiveIndex(confirmed: [saved.id])
        data[head] = candidate
        XCTAssertEqual(history([saved]), [saved, selected, legacy])

        // Same timestamp but a different change tag: never restore the wrong payload.
        let replacement = put(slot, "after", peer, now)
        data[head] = peer
        XCTAssertThrowsError(try selected.checkRevision(replacement)) { error in
            XCTAssertEqual((error as? CKError)?.code, .serverRecordChanged)
        }
        let current = try await ids.readHead { id in
            guard data[id] != nil else { throw CKError(.unknownItem) }
            return CKRecord(recordType: "PDLibrary", recordID: id)
        }
        XCTAssertEqual(data[try XCTUnwrap(current).recordID], peer)
        let confirmed = try ids.confirmedSlots(index).map { id in
            XCTAssertEqual(data[id], candidate)
            return try XCTUnwrap(metadata[id])
        }
        XCTAssertEqual(history(confirmed), [saved, replacement, legacy])
        XCTAssertEqual(data[slot], peer)
        XCTAssertEqual(data[v1], old)
        XCTAssertNotEqual(try ids.spare(index), spare)
    }

    func testInvalidCandidateAndFailedLatestReadNeverSave() async {
        let valid = fixture()
        for invalid in [true, false] {
            var candidate = valid
            if invalid { candidate.library.categories.removeAll() }
            do {
                _ = try await CloudArchivePolicy.archive(candidate, items: items(7), now: now) { _ in
                    XCTAssertFalse(invalid)
                    throw CKError(.networkUnavailable)
                } save: { _ in
                    XCTFail("Must not reuse a slot")
                    throw CancellationError()
                }
                XCTFail("Expected failure")
            } catch {
                if !invalid { XCTAssertEqual((error as? CKError)?.code, .networkUnavailable) }
            }
        }
    }
}

extension CloudArchiveTests {
    private enum EighthFault { case none, reserve, write, readback, corrupt, commit, lostAck }

    // Model the V3 record boundary, not an eagerly updated array of backups.
    // Only the index determines visibility; a spare can contain uncommitted bytes.
    @MainActor private final class Ring: BackupStore {
        let ids = BackupNamespace(base: "isolated")
        var index = ArchiveIndex(confirmed: [])
        var fault = EighthFault.none
        var injected = EighthFault.none
        var mutations = 0
        var archiveCalls = 0
        var reads: [String] = []
        var staged: CloudSnapshot?
        private var slots: [CKRecord.ID: (CloudSnapshot, Data)] = [:]
        private var pending: (item: CloudSnapshot, token: UUID, next: ArchiveIndex)?
        private var head: CloudLibrary?
        var stagedNewRevision: Bool? { pending != nil }

        func account() async throws -> String { "isolated" }
        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) { (nil, nil) }
        func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
            XCTFail("Backup must not write to sync")
        }
        func current(account: String) async throws -> (CloudLibrary?, CKRecord?) { (head, nil) }
        func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws {
            mutations += 1
            head = value
        }

        func snapshots(account: String) async throws -> [CloudSnapshot] {
            let occupied = try ids.confirmedSlots(index)
            return try zip(occupied, index.confirmed).map { slot, revision in
                let item = try XCTUnwrap(slots[slot]?.0)
                guard item.id == revision else { throw CKError(.serverRecordChanged) }
                return item
            }
        }

        func snapshot(_ item: CloudSnapshot, account: String) async throws -> CloudLibrary {
            reads.append(item.id)
            let slot = try XCTUnwrap(ids.stagingSlots.first { item.id.hasPrefix($0.recordName + ":") })
            let (current, bytes) = try XCTUnwrap(slots[slot])
            try item.checkRevision(current)
            return try JSONDecoder().decode(CloudLibrary.self, from: bytes)
        }

        func archive(_ library: CloudLibrary, account: String) async throws -> [CloudSnapshot] {
            archiveCalls += 1
            let before = index
            let list = try await snapshots(account: account)
            let date = (list.first?.date ?? Date(timeIntervalSince1970: 1_750_000_000)).addingTimeInterval(61)
            var reservation: UUID?
            let result = try await CloudArchivePolicy.archive(library, items: list, now: date) { item in
                try await self.snapshot(item, account: account)
            } save: { replacing in
                XCTAssertEqual(replacing, list.count == 7 ? list.last : nil)
                let spare = try self.ids.spare(before)
                let (item, token) = try await CloudArchivePolicy.stage(library, confirmed: before) { fence in
                    XCTAssertEqual(fence.confirmed, before.confirmed)
                    if self.fault == .reserve {
                        self.injected = .reserve
                        self.index = ArchiveIndex(confirmed: before.confirmed) // competing reservation
                    }
                    guard self.index == before else { throw CKError(.serverRecordChanged) }
                    self.mutations += 1
                    self.index = fence
                    return fence.nonce
                } writeSpare: {
                    if self.fault == .write {
                        self.injected = .write
                        throw CKError(.networkFailure)
                    }
                    self.mutations += 1
                    let item = CloudSnapshot(id: spare.recordName + ":" + UUID().uuidString, date: date, count: 1)
                    var payload = library
                    if self.fault == .corrupt {
                        self.injected = .corrupt
                        payload.library.prompts[0].content = "Wrong but decodable {{city}}"
                    }
                    self.slots[spare] = (item, try JSONEncoder().encode(payload))
                    self.staged = item
                    return item
                } load: { item in
                    if self.fault == .readback {
                        self.injected = .readback
                        throw CKError(.networkUnavailable)
                    }
                    return try await self.snapshot(item, account: account)
                }
                reservation = token
                return item
            }
            XCTAssertEqual(index.confirmed, before.confirmed)
            if let reservation {
                pending = (try XCTUnwrap(result.first), reservation, ArchiveIndex(confirmed: result.map(\.id)))
            }
            return result
        }

        func commitArchive(_ item: CloudSnapshot, account: String) async throws {
            guard let pending else {
                let visible = try await snapshots(account: account)
                try item.checkRevision(XCTUnwrap(visible.first))
                return
            }
            self.pending = nil
            XCTAssertEqual(item, pending.item)
            if fault == .commit {
                injected = .commit
                index = ArchiveIndex(confirmed: index.confirmed) // fence after readback
            }
            guard index.nonce == pending.token else { throw CKError(.serverRecordChanged) }
            mutations += 1
            index = pending.next
            if fault == .lostAck {
                injected = .lostAck
                throw CKError(.networkFailure)
            }
        }
    }

    private func isolatedStore() throws -> ModelContainer {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func assertRecoverable(_ ring: Ring, expected: [CloudSnapshot],
                                   originals: [String: PromptDockBackup]) async throws {
        let visible = try await ring.snapshots(account: "isolated")
        XCTAssertEqual(visible, expected)
        XCTAssertEqual(Set(visible.map(\.id)).count, 7)
        for item in expected {
            let original = try XCTUnwrap(originals[item.id])
            let recovered = try await ring.snapshot(item, account: "isolated")
            let db = try isolatedStore()
            let empty = try BackupService.makeBackup(in: db.mainContext)
            try CloudApply.apply(try recovered.materialized(over: empty), to: db.mainContext)
            let stored = try BackupService.makeBackup(in: ModelContext(db))
            XCTAssertEqual(stored.prompts, original.prompts)
            XCTAssertEqual(stored.categories, original.categories)
            XCTAssertEqual(stored.versions, original.versions)
            XCTAssertEqual(stored.tags, original.tags)
            XCTAssertEqual(stored.smartCollections, original.smartCollections)
            XCTAssertEqual(stored.variableDefinitions, original.variableDefinitions)
        }
    }

    private func exerciseEighth(_ fault: EighthFault) async throws {
        let suite = "CloudArchiveTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let ring = Ring(), db = try isolatedStore()
        let context = db.mainContext
        var value = fixture().library
        let prompt = value.prompts[0].id, tag = UUID()
        value.tags = [.init(id: tag, name: "Travel", color: .red, promptIDs: [prompt], createdAt: now)]
        value.smartCollections = [.init(id: UUID(), name: "Trips", query: "Visit", category: "Planning",
                                        tagIDs: [tag], favoriteOnly: false, updatedWithinDays: 3, matchAll: true, createdAt: now)]
        let driver = LibraryBackups(defaults: defaults, directory: directory) { ring }
        var originals: [String: PromptDockBackup] = [:]
        var seven: [CloudSnapshot] = []
        for number in 1...8 {
            value.prompts[0].content = "Visit {{city}} #\(number)"
            value.prompts[0].updatedDate = now.addingTimeInterval(Double(number))
            value.versions = [.init(id: UUID(), promptID: prompt, title: "Draft", category: "Planning",
                                    content: "Revision \(number)", createdAt: now)]
            try CloudApply.apply(value, to: context)
            if number == 8 { break }
            if number == 1 { driver.prepare(context) }
            await driver.run(context)
            XCTAssertNil(driver.error)
            let saved = try XCTUnwrap(ring.staged)
            originals[saved.id] = value
            seven.insert(saved, at: 0)
            XCTAssertEqual(driver.versions, seven)
            XCTAssertEqual(driver.verifiedAt, saved.date)
        }
        let writesBeforeEighth = ring.mutations
        ring.staged = nil
        ring.fault = fault
        await driver.run(context)
        XCTAssertEqual(ring.injected, fault)
        // Cumulative writes by this client: fence, spare, head, committed index.
        let writes: Int
        switch fault {
        case .reserve: writes = 0
        case .write: writes = 1
        case .readback, .corrupt: writes = 2
        case .commit: writes = 3
        case .none, .lostAck: writes = 4
        }
        XCTAssertEqual(ring.mutations - writesBeforeEighth, writes)
        XCTAssertEqual(driver.manualFailed, fault != .none)
        XCTAssertEqual(driver.unconfirmed, fault == .commit || fault == .lostAck)
        if fault != .none {
            XCTAssertEqual(driver.verifiedAt, seven.first?.date)
            XCTAssertEqual(driver.lastBackup, seven.first?.date)
        }
        let committed = fault == .none || fault == .lostAck
        var expected = seven
        if committed {
            let eighth = try XCTUnwrap(ring.staged)
            originals[eighth.id] = value
            expected = [eighth] + Array(seven.dropLast())
        }
        ring.fault = .none
        if fault == .lostAck || fault == .commit {
            // Same persisted preferences/receipt; no in-flight driver state or reservation.
            let restarted = LibraryBackups(defaults: defaults, directory: directory) { ring }
            let reopened = ModelContext(db)
            let before = ring.index, writes = ring.mutations, calls = ring.archiveCalls
            ring.reads = []
            restarted.prepare(reopened)
            await restarted.probeAccount(in: reopened)
            XCTAssertTrue(restarted.unconfirmed)
            await restarted.verifyPending(in: reopened)
            XCTAssertFalse(restarted.unconfirmed)
            XCTAssertEqual(restarted.manualFailed, !committed)
            XCTAssertEqual(restarted.verifiedAt, expected.first?.date)
            XCTAssertEqual(ring.index, before)
            XCTAssertEqual(ring.archiveCalls, calls)
            XCTAssertEqual(ring.mutations, writes)
            if committed {
                XCTAssertEqual(ring.reads, [try XCTUnwrap(expected.first).id])
                XCTAssertEqual(restarted.versions, expected)
                await restarted.run(reopened) // unchanged manual retry must not rotate again
                XCTAssertNil(restarted.error)
                XCTAssertEqual(ring.index, before)
                XCTAssertEqual(ring.mutations, writes)
            }
        } else if committed {
            XCTAssertEqual(driver.versions, expected)
            XCTAssertEqual(driver.verifiedAt, expected.first?.date)
        }
        try await assertRecoverable(ring, expected: expected, originals: originals)
    }

    func testEighthSuccessEvictsOnlyOldest() async throws { try await exerciseEighth(.none) }
    func testEighthReservationConflictProtectsSeven() async throws { try await exerciseEighth(.reserve) }
    func testEighthWriteFailureProtectsSeven() async throws { try await exerciseEighth(.write) }
    func testEighthReadbackFailureProtectsSeven() async throws { try await exerciseEighth(.readback) }
    func testEighthContentMismatchProtectsSeven() async throws { try await exerciseEighth(.corrupt) }
    func testEighthCommitConflictRechecksMissingRevision() async throws { try await exerciseEighth(.commit) }
    func testEighthLostAckRechecksCommittedRevisionWithoutSecondEviction() async throws { try await exerciseEighth(.lostAck) }
}
