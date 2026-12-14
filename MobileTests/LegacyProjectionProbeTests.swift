#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation
import XCTest
@testable import PromptDockMobile

final class LegacyProjectionProbeTests: XCTestCase {
    private typealias Backup = PromptDockBackup
    private typealias Migration = LegacyProjection.Migration

    // Deliberately reuse a UUID across tables to catch unscoped record names.
    private let id = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private var fixture: Backup {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return Backup(
            formatVersion: 2, createdAt: date, appVersion: "probe",
            prompts: [.init(id: id, title: "Trip", category: "Travel", content: "Visit {{city}}",
                            createdDate: date, updatedDate: date, isFavorite: true)],
            categories: [.init(id: id, name: "Travel", systemImage: "map", sortOrder: 0,
                               createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)],
            versions: [.init(id: id, promptID: id, title: "Draft", category: "Travel",
                             content: "Visit", createdAt: date)],
            tags: [.init(id: id, name: "Holiday", color: .purple, promptIDs: [id], createdAt: date)],
            smartCollections: [.init(id: id, name: "Trips", query: "Trip", category: "Travel", tagIDs: [id],
                                     favoriteOnly: true, updatedWithinDays: 7, matchAll: true, createdAt: date)],
            variableDefinitions: [.init(id: id, promptID: id, name: "city", label: "City",
                                        defaultValue: "device-only", order: 0, isRepeatable: false)]
        )
    }

    func testReplayIsStableAndPreservesCurrentEdit() throws {
        let data = try BackupService.encode(fixture)
        var state = Migration()
        try state.ingest(backup: data, revision: "one")
        let first = state.records
        let tables = ["category", "prompt", "version", "tag", "collection", "variable"]
        XCTAssertEqual(Set(first.keys), Set(tables.map { "\($0):\(id.uuidString)" }))
        XCTAssertEqual(try LegacyProjection.project(CloudLibrary(library: fixture)), first)
        let checkpoint = state
        try state.ingest(backup: data, revision: "one")
        XCTAssertEqual(state, checkpoint)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        func check<T: Codable & Equatable>(_ table: String, _ expected: T) throws {
            guard case let .live(payload)? = first["\(table):\(id.uuidString)"] else {
                return XCTFail("Missing live \(table)")
            }
            XCTAssertNil(payload.range(of: Data("device-only".utf8)))
            XCTAssertEqual(try decoder.decode(T.self, from: payload), expected)
        }
        try check("category", fixture.categories[0])
        try check("prompt", fixture.prompts[0])
        try check("version", fixture.versions[0])
        try check("tag", fixture.tags[0])
        try check("collection", fixture.smartCollections[0])
        var variable = fixture.variableDefinitions[0]
        variable.defaultValue = ""
        try check("variable", variable)

        var edited = fixture
        edited.prompts[0].title = "Current title"
        let current = try LegacyProjection.project(CloudLibrary(library: edited))
        XCTAssertNotEqual(current, first)
        state.records = current
        try state.ingest(backup: data, revision: "two")
        XCTAssertEqual(state.records, current)
        XCTAssertTrue(state.quarantined.isEmpty)
        XCTAssertEqual(state.seenRevisions, ["one", "two"])
    }

    func testReplayCannotRefillTombstonedKeys() throws {
        let original = CloudLibrary(library: fixture)
        let empty = Backup(formatVersion: 2, createdAt: fixture.createdAt, appVersion: "probe",
                           prompts: [], categories: [])
        let deleted = try CloudLibrary.merge(base: original, local: empty, remote: original)
        var state = Migration()
        try state.ingest(deleted, revision: "deleted")
        let current = state.records
        let data = try BackupService.encode(fixture)
        XCTAssertEqual(Set(current.keys), Set(try LegacyProjection.project(original).keys))
        XCTAssertTrue(current.values.allSatisfy { $0 == .tombstone })
        try state.ingest(backup: data, revision: "stale")
        XCTAssertEqual(state.records, current)
        XCTAssertEqual(state.quarantined["stale"], try LegacyProjection.project(original))
    }

    func testRejectsInvalidInputBeforeSeeding() throws {
        var state = Migration()
        XCTAssertThrowsError(try state.ingest(backup: Data("{}".utf8), revision: "invalid"))
        var invalid = fixture
        invalid.versions[0].promptID = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!
        let dangling = try BackupService.encode(invalid)
        XCTAssertThrowsError(try state.ingest(backup: dangling, revision: "invalid"))
        var duplicate = fixture
        duplicate.tags.append(fixture.tags[0])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let bytes = try encoder.encode(duplicate)
        XCTAssertThrowsError(try state.ingest(backup: bytes, revision: "invalid"))
        XCTAssertEqual(state, Migration())
    }

    func testLateClientAddsNewIDButCannotReplaceV2EditOrInferDeletion() throws {
        var state = Migration()
        try state.ingest(CloudLibrary(library: fixture), revision: "initial")
        var edited = fixture
        edited.prompts[0].title = "V2 edit"
        state.records = try LegacyProjection.project(CloudLibrary(library: edited))
        let current = state.records

        var late = fixture
        late.prompts[0].title = "Old client edit"
        late.versions = []
        var added = fixture.prompts[0]
        added.id = UUID(uuidString: "bbbbbbbb-0000-4000-8000-000000000002")!
        late.prompts.append(added)
        let snapshot = CloudLibrary(library: late)
        let incoming = try LegacyProjection.project(snapshot)
        try state.ingest(snapshot, revision: "late")
        let newKey = "prompt:BBBBBBBB-0000-4000-8000-000000000002"
        let editedKey = "prompt:\(id.uuidString)"
        var expected = current
        expected[newKey] = try XCTUnwrap(incoming[newKey])
        XCTAssertEqual(state.records, expected) // Includes the omitted version.
        let divergent = try XCTUnwrap(incoming[editedKey])
        XCTAssertEqual(state.quarantined, ["late": [editedKey: divergent]])
        XCTAssertEqual(state.seenVersions[editedKey]?.count, 2)

        let checkpoint = state
        try state.ingest(snapshot, revision: "late")
        XCTAssertEqual(state, checkpoint)
        try state.ingest(snapshot, revision: "same-content")
        XCTAssertEqual(state.records, checkpoint.records)
        XCTAssertEqual(state.quarantined, checkpoint.quarantined)
    }
}
#endif
