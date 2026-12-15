#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import CloudKit
import Foundation
import XCTest
@testable import PromptDockMobile

// Offline: CKRecord values only, no account, container or engine.
final class SixWireTests: XCTestCase {
    private let wire = SixWire(zone: CKRecordZone.ID(zoneName: "OfflineSix"))
    private let id = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private var key: String { "prompt:\(id.uuidString)" }

    @MainActor func testDailyMissingRequiresAnExplicitResultForEveryRequestedKey() throws {
        let a = CKRecord.ID(recordName: key, zoneID: wire.zone)
        let b = CKRecord.ID(recordName: "other", zoneID: wire.zone)
        let missing = Result<CKRecord,Error>.failure(CKError(.unknownItem))
        let present = CKRecord(recordType: "PDDailyRowV1", recordID: b)
        XCTAssertTrue(try SixBridge.existing(in: [a:missing], requested:[a]).isEmpty)
        XCTAssertEqual(try SixBridge.existing(in: [a:missing, b:.success(present)], requested:[a,b]).map(\.recordID), [b])
        XCTAssertThrowsError(try SixBridge.existing(in: [a:missing], requested:[a,b]))
        XCTAssertThrowsError(try SixBridge.existing(in: [a:.success(present)], requested:[a]))
        for code in [CKError.Code.zoneNotFound, .networkUnavailable, .permissionFailure, .partialFailure] {
            XCTAssertThrowsError(try SixBridge.existing(in: [a:.failure(CKError(code))], requested:[a]))
        }
    }

    private func rows() throws -> LegacyProjection.Records {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let backup = PromptDockBackup(
            formatVersion: 2, createdAt: date, appVersion: "test",
            prompts: [.init(id: id, title: "Trip", category: "Travel", content: "Visit {{city}}",
                            createdDate: date, updatedDate: date, isFavorite: true)],
            categories: [.init(id: id, name: "Travel", systemImage: "map", sortOrder: 0,
                               createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)],
            versions: [.init(id: id, promptID: id, title: "First", category: "Travel", content: "Visit", createdAt: date)],
            tags: [.init(id: id, name: "Holiday", color: .purple, promptIDs: [id], createdAt: date)],
            smartCollections: [.init(id: id, name: "Trips", query: "Trip", tagIDs: [id], favoriteOnly: true, matchAll: true, createdAt: date)],
            variableDefinitions: [.init(id: id, promptID: id, name: "city", label: "City",
                                        defaultValue: "private", order: 0, isRepeatable: false)])
        return try LegacyProjection.project(CloudLibrary(library: backup))
    }

    func testSixTablesShareUUIDButNotIdentityAndTombstonesReuseIdentity() throws {
        let source = try rows()
        XCTAssertEqual(source.count, 6)
        var ids = Set<CKRecord.ID>()
        for (name, row) in source {
            let live = try wire.encode(name, row: row)
            XCTAssertTrue(ids.insert(live.recordID).inserted)
            let (decodedKey, decodedRow) = try wire.decode(live)
            XCTAssertEqual(decodedKey, name)
            XCTAssertEqual(decodedRow, row)
            let deleted = try wire.encode(name, row: .tombstone)
            XCTAssertEqual(deleted.recordID, live.recordID)
            XCTAssertNil(deleted["payload"])
            XCTAssertEqual(try wire.decode(deleted).1, .tombstone)
        }
    }

    func testRejectsForeignOrMalformedRecords() throws {
        let live = try wire.encode(key, row: XCTUnwrap(rows()[key]))
        let foreign = SixWire(zone: CKRecordZone.ID(zoneName: "OtherRun"))
        XCTAssertThrowsError(try foreign.decode(live))
        XCTAssertThrowsError(try wire.decode(CKRecord(recordType: "OtherType", recordID: live.recordID)))
        let wrongID = try wire.encode("prompt:\(UUID().uuidString)", row: .tombstone)
        wrongID["payload"] = live["payload"]
        XCTAssertThrowsError(try wire.decode(wrongID)) // Tombstone with live bytes.
        wrongID["kind"] = "live"
        XCTAssertThrowsError(try wire.decode(wrongID)) // Embedded UUID differs.
        live["payload"] = nil
        XCTAssertThrowsError(try wire.decode(live)) // Missing payload is not a delete.
        live["kind"] = "future"
        XCTAssertThrowsError(try wire.decode(live))
    }

    func testRejectsInvalidKeysPayloadsAndLocalDefaults() throws {
        for invalid in [key.lowercased(), "prompt:bad", "unknown:\(id)", "\(key):extra"] {
            XCTAssertThrowsError(try wire.encode(invalid, row: .tombstone))
        }
        XCTAssertThrowsError(try wire.encode(key, row: .live(Data())))
        let variable = PromptDockBackup.VariableDefinitionRecord(id: id, promptID: id, name: "city", label: "City",
                                                                  defaultValue: "private", order: 0, isRepeatable: false)
        let bytes = try JSONEncoder().encode(variable)
        XCTAssertThrowsError(try wire.encode("variable:\(id)", row: .live(bytes)))
    }

    func testInvalidOrUnversionedSystemFieldsCannotFallBackToCreate() throws {
        let record = try wire.encode(key, row: .tombstone)
        let encoder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: encoder)
        encoder.finishEncoding()
        XCTAssertThrowsError(try wire.encode(key, row: .tombstone, fields: encoder.encodedData))
        XCTAssertThrowsError(try wire.encode(key, row: .tombstone, fields: Data([1, 2])))
    }
}
#endif
