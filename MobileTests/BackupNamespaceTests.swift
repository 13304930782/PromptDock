import CloudKit
import XCTest
@testable import PromptDockMobile

@MainActor final class BackupNamespaceTests: XCTestCase {
    private let base = "PDLibrary-test"
    private func record(_ id: CKRecord.ID) -> CKRecord { CKRecord(recordType: "PDLibrary", recordID: id) }
    private func item(_ id: CKRecord.ID) -> CloudSnapshot {
        CloudSnapshot(id: id.recordName + ":tag", date: .distantPast, count: -1)
    }

    func testReadPrefersNewAndFallsBackOnlyOnExplicitMiss() async throws {
        let ids = BackupNamespace(base: base)
        XCTAssertEqual(ids.legacyHead.recordName, base + "-backup-current")
        var reads: [CKRecord.ID] = []
        let current = try await ids.readHead { id in
            reads.append(id)
            return self.record(id)
        }
        XCTAssertEqual(reads, [ids.head])
        XCTAssertEqual(current?.recordID, ids.head)
        reads.removeAll()
        let fallback = try await ids.readHead { id in
            reads.append(id)
            if id == ids.head { throw CKError(.unknownItem) }
            return self.record(id)
        }
        XCTAssertEqual(reads, [ids.head, ids.legacyHead])
        XCTAssertEqual(fallback?.recordID, ids.legacyHead)
        let absent = try await ids.readHead { _ in throw CKError(.unknownItem) }
        XCTAssertNil(absent)
        do {
            _ = try await ids.readHead { id in
                XCTAssertEqual(id, ids.head)
                throw CKError(.networkFailure)
            }
            XCTFail("A failed read must not fall back")
        } catch let error as CKError { XCTAssertEqual(error.code, .networkFailure) }
    }

    func testPromotionCreatesNewHeadButReplacementPreservesCASRecord() async throws {
        let ids = BackupNamespace(base: base)
        let sync = CKRecord.ID(recordName: base)
        let old = record(ids.legacyHead), current = record(ids.head)
        XCTAssertEqual(ids.head.recordName, base + "-backupV2-current")
        XCTAssertEqual(try ids.headTarget(replacing: nil).recordID, ids.head)
        let promoted = try ids.headTarget(replacing: old)
        XCTAssertEqual(promoted.recordID, ids.head)
        XCTAssertNil(promoted.recordChangeTag)
        XCTAssertTrue(try ids.headTarget(replacing: current) === current)
        for id in [sync, ids.index, BackupNamespace(base: "other").head] + ids.legacySlots + ids.slots + ids.stagingSlots {
            XCTAssertThrowsError(try ids.headTarget(replacing: record(id)))
        }
        try ids.checkPromotion(expected: nil, actual: nil)
        try ids.checkPromotion(expected: "a", actual: "a")
        XCTAssertThrowsError(try ids.checkPromotion(expected: "a", actual: "b"))
        XCTAssertThrowsError(try ids.checkPromotion(expected: "a", actual: nil))
        XCTAssertThrowsError(try ids.checkPromotion(expected: nil, actual: "b"))
    }

    func testOnlySpareCanBeRecycledAndBothOlderRingsAreReadOnly() async throws {
        let ids = BackupNamespace(base: base)
        XCTAssertEqual(ids.legacySlots.map(\.recordName), (0..<7).map { base + "-snapshot-\($0)" })
        XCTAssertEqual(ids.slots.map(\.recordName), (0..<7).map { base + "-backupV2-snapshot-\($0)" })
        XCTAssertFalse((ids.slots + ids.legacySlots + [ids.head, ids.legacyHead]).contains(ids.index))
        let legacy = ids.legacySlots.map(item)
        for count in 0...7 {
            let fresh = ids.slots.prefix(count).map(item)
            XCTAssertEqual(ids.visible(fresh, legacy: legacy), fresh + Array(legacy.prefix(7 - count)))
        }
        let readOnly = ids.slots + ids.legacySlots + [ids.head, ids.legacyHead, ids.index, CKRecord.ID(recordName: base)]
        XCTAssertEqual(Set(ids.stagingSlots).count, 8)
        XCTAssertTrue(Set(ids.stagingSlots).isDisjoint(with: readOnly))
        XCTAssertTrue(Set(ids.stagingSlots).isDisjoint(with: BackupNamespace(base: "other").stagingSlots))
        for spare in ids.stagingSlots {
            let confirmed = ids.stagingSlots.filter { $0 != spare }
            let index = ArchiveIndex(confirmed: confirmed.map { item($0).id })
            XCTAssertEqual(try ids.confirmedSlots(index), confirmed)
            XCTAssertEqual(try ids.spare(index), spare)
            XCTAssertEqual(try JSONDecoder().decode(ArchiveIndex.self, from: JSONEncoder().encode(index)), index)
        }
        for id in readOnly + BackupNamespace(base: "other").stagingSlots {
            XCTAssertThrowsError(try ids.spare(ArchiveIndex(confirmed: [item(id).id])))
        }
        let name = ids.stagingSlots[0].recordName
        for bad in [[name], [name + ":"], [name + ":1", name + ":2"], ids.stagingSlots.map({ item($0).id })] {
            XCTAssertThrowsError(try ids.spare(ArchiveIndex(confirmed: bad)))
        }
    }

    func testMetadataMissRequiresExplicitPerIDUnknownItem() async throws {
        let id = CKRecord.ID(recordName: base)
        XCTAssertNil(try CloudTransport.metadataTag(id, in: [id: .failure(CKError(.unknownItem))]))
        XCTAssertThrowsError(try CloudTransport.metadataTag(id, in: [:]))
        XCTAssertThrowsError(try CloudTransport.metadataTag(id, in: [id: .failure(CKError(.networkFailure))]))
        XCTAssertThrowsError(try CloudTransport.metadataTag(id, in: [id: .success(record(id))]))
    }
}
