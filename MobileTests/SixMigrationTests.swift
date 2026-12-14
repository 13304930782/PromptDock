#if DEBUG && os(iOS)
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class SixMigrationTests: XCTestCase {
    private typealias Records = LegacyProjection.Records
    private let scope = "test-account-A"
    private let id = UUID()
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private let secret = "device-only-default"

    private func key(_ table: String) -> String { "\(table):\(id.uuidString)" }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func open(_ folder: URL, legacy: Bool = false) throws -> ModelContainer {
        var models: [any PersistentModel.Type] = [Prompt.self, PromptCategory.self, PromptVersion.self,
                                                  PromptTag.self, SmartCollection.self, TemplateVariableDefinition.self]
        if !legacy { models.append(ProbeJournal.self) }
        let schema = Schema(models)
        let url = folder.appendingPathComponent(legacy ? "old.store" : "new.store")
        let config = ModelConfiguration("PromptDock", schema: schema, url: url, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    // Same UUID in every table: neither references nor deletes can be keyed by UUID alone.
    private func exportLegacy(in folder: URL) throws -> Data {
        do {
            let old = try open(folder, legacy: true)
            let c = old.mainContext
            c.insert(PromptCategory(id: id, name: "Travel", systemImage: "map", sortOrder: 0, createdDate: date))
            c.insert(Prompt(id: id, title: "Trip", category: "Travel", content: "Visit {{city}}",
                            createdDate: date, isFavorite: true))
            c.insert(PromptVersion(id: id, promptID: id, title: "Draft", category: "Travel", content: "Visit", createdAt: date))
            c.insert(PromptTag(id: id, name: "Holiday", color: .purple, promptIDs: [id], createdAt: date))
            c.insert(SmartCollection(id: id, name: "Trips", query: "Trip", category: "Travel", tagIDs: [id],
                                     favoriteOnly: true, updatedWithinDays: 7, createdAt: date))
            c.insert(TemplateVariableDefinition(id: id, promptID: id, name: "city", label: "City", defaultValue: secret))
            try c.save()
        }
        let source = try open(folder, legacy: true)
        let backup = try BackupService.makeBackup(in: source.mainContext)
        let url = folder.appendingPathComponent("backup.json")
        try BackupService.encode(backup).write(to: url, options: .atomic)
        return try Data(contentsOf: url)
    }

    private func assertLibrary(_ disk: ModelContainer, matches expected: PromptDockBackup,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        var actual = try BackupService.makeBackup(in: disk.mainContext)
        actual.createdAt = expected.createdAt // Export timestamp isn't a model field.
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    func testInterruptedBootstrapResumesFromDiskAndReplayDoesNotRequeue() throws {
        let folder = try directory()
        let copy = try exportLegacy(in: folder)
        let expected = try BackupService.decode(copy)
        XCTAssertEqual(expected.variableDefinitions.map(\.defaultValue), [secret])
        let rows = try LegacyProjection.project(CloudLibrary(library: expected))
        let tables = ["category", "prompt", "version", "tag", "collection", "variable"]
        XCTAssertEqual(Set(rows.keys), Set(tables.map { key($0) }))
        do {
            let disk = try open(folder)
            let store = try SixStore(disk.mainContext, scope: scope)
            XCTAssertFalse(try store.migrate(copy: copy, limit: 2))
        }
        do {
            let disk = try open(folder)
            let partial = try BackupService.makeBackup(in: disk.mainContext)
            let counts = [partial.categories.count, partial.prompts.count, partial.versions.count,
                          partial.tags.count, partial.smartCollections.count, partial.variableDefinitions.count]
            XCTAssertEqual(counts.reduce(0, +), 2)
            let store = try SixStore(disk.mainContext, scope: scope)
            XCTAssertTrue(try store.migrate(copy: copy))
            XCTAssertTrue(try store.migrate(copy: copy))
            try assertLibrary(disk, matches: expected)
            XCTAssertEqual(store.pending, rows)
            for row in store.pending.values {
                guard case let .live(payload) = row else { return XCTFail("Unexpected deletion during import") }
                XCTAssertNil(payload.range(of: Data(secret.utf8)))
            }
            try store.acknowledge(rows)
        }
        let disk = try open(folder)
        XCTAssertThrowsError(try SixStore(disk.mainContext, scope: "stale-account-B"))
        let store = try SixStore(disk.mainContext, scope: scope)
        XCTAssertTrue(try store.migrate(copy: copy))
        try store.capture()
        XCTAssertTrue(store.pending.isEmpty)
        XCTAssertTrue(store.conflicts.isEmpty)
        try assertLibrary(disk, matches: expected)
        try assertLibrary(open(folder, legacy: true), matches: expected)
    }

    func testOutOfOrderDependenciesSurviveReopenAndVariableEditsKeepDefaultsLocal() throws {
        let a = try directory(), b = try directory()
        let copy = try exportLegacy(in: a)
        let source = try open(a)
        let sender = try SixStore(source.mainContext, scope: scope)
        XCTAssertTrue(try sender.migrate(copy: copy))
        let rows = sender.pending
        let version: Records = [key("version"): try XCTUnwrap(rows[key("version")])]
        do {
            let disk = try open(b)
            let peer = try SixStore(disk.mainContext, scope: scope)
            try peer.receive(version)
            XCTAssertEqual(peer.deferred, version)
            XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<PromptVersion>()), 0)
        }
        let disk = try open(b)
        let peer = try SixStore(disk.mainContext, scope: scope)
        XCTAssertEqual(peer.deferred, version)
        try peer.receive(rows.filter { version[$0.key] == nil })
        XCTAssertTrue(peer.deferred.isEmpty)
        var expected = try BackupService.decode(copy)
        expected.variableDefinitions[0].defaultValue = ""
        try assertLibrary(disk, matches: expected)
        try peer.receive(rows)
        try sender.acknowledge(rows)
        let variable = try XCTUnwrap(disk.mainContext.fetch(FetchDescriptor<TemplateVariableDefinition>()).first)
        variable.defaultValue = "private-on-peer"
        try disk.mainContext.save()
        try peer.capture()
        XCTAssertTrue(peer.pending.isEmpty)
        variable.label = "Destination"
        try disk.mainContext.save()
        try peer.capture()
        XCTAssertEqual(Array(peer.pending.keys), [key("variable")])
        try sender.receive(peer.pending)
        expected.variableDefinitions[0].label = "Destination"
        expected.variableDefinitions[0].defaultValue = secret
        try assertLibrary(source, matches: expected)
        expected.variableDefinitions[0].defaultValue = "private-on-peer"
        try assertLibrary(disk, matches: expected)
        try sender.capture()
        XCTAssertTrue(sender.pending.isEmpty)
    }

    func testConcurrentSavedEditsKeepLocalAndRecordRemoteOnlyOnceAcrossReplay() throws {
        let a = try directory(), b = try directory()
        let copy = try exportLegacy(in: a)
        let local: Records, remote: Records
        do {
            let left = try open(a), right = try open(b)
            let sender = try SixStore(left.mainContext, scope: scope)
            let peer = try SixStore(right.mainContext, scope: scope)
            XCTAssertTrue(try sender.migrate(copy: copy))
            let rows = sender.pending
            try peer.receive(rows)
            try sender.acknowledge(rows)
            for (disk, title) in [(left, "Offline"), (right, "Concurrent")] {
                let prompt = try XCTUnwrap(disk.mainContext.fetch(FetchDescriptor<Prompt>()).first)
                prompt.title = title
                try disk.mainContext.save()
            }
            try sender.capture()
            try peer.capture()
            local = sender.pending
            remote = peer.pending
            XCTAssertEqual(Array(local.keys), [key("prompt")])
            XCTAssertEqual(Array(remote.keys), [key("prompt")])
            XCTAssertNotEqual(local, remote)
            try sender.receive(remote)
        }
        let disk = try open(a)
        let store = try SixStore(disk.mainContext, scope: scope)
        let conflict = [key("prompt"): Set(remote.values)]
        XCTAssertEqual(store.conflicts, conflict)
        try store.receive(remote)
        XCTAssertEqual(store.conflicts, conflict)
        XCTAssertEqual(store.pending, local)
        var expected = try BackupService.decode(copy)
        expected.prompts[0].title = "Offline"
        try assertLibrary(disk, matches: expected)
        XCTAssertTrue(store.sendable.isEmpty)
        try store.restore(XCTUnwrap(remote.values.first), for: key("prompt"))
        XCTAssertEqual(store.archived[key("prompt")], Set(local.values))
        XCTAssertTrue(store.conflicts.isEmpty)
        expected.prompts[0].title = "Concurrent"
        try assertLibrary(disk, matches: expected)
    }

    func testFailedWriteRollsBackRowsAndProgressAndRejectsDifferentSource() throws {
        let folder = try directory(), copy = try exportLegacy(in: folder)
        let disk = try open(folder)
        let store = try SixStore(disk.mainContext, scope: scope)
        store.failBeforeCommit = true
        XCTAssertThrowsError(try store.migrate(copy: copy, limit: 2))
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<Prompt>()), 0)
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<PromptCategory>()), 0)
        store.failBeforeCommit = false
        XCTAssertFalse(try store.migrate(copy: copy, limit: 2))
        XCTAssertTrue(store.sendable.isEmpty)
        XCTAssertThrowsError(try store.migrate(copy: copy + Data([32])))
        XCTAssertTrue(try store.migrate(copy: copy))
        try assertLibrary(disk, matches: BackupService.decode(copy))
    }

    func testLinkedDeleteRequiresAllReferencesAndOnlyExplicitEventsRemoveRows() throws {
        let a = try directory(), b = try directory()
        let left = try open(a), right = try open(b)
        let sender = try SixStore(left.mainContext, scope: scope)
        let reader = try SixStore(right.mainContext, scope: scope)
        try sender.migrate(copy: exportLegacy(in: a))
        try reader.receive(sender.pending)
        try sender.acknowledge(sender.pending)
        XCTAssertThrowsError(try sender.delete(key("prompt")))
        XCTAssertFalse(sender.isDeleted(key("prompt")))
        XCTAssertTrue(sender.pending.isEmpty)
        let names = Set(["prompt", "version", "tag", "variable", "collection"].map { key($0) })
        try sender.deleteMany(names)
        XCTAssertEqual(Set(sender.pending.keys), names)
        try reader.receive([key("prompt"): .tombstone])
        XCTAssertFalse(reader.isDeleted(key("prompt")))
        try reader.receive(sender.pending.filter { $0.key != key("prompt") })
        XCTAssertTrue(reader.deferred.isEmpty)
        XCTAssertTrue(names.allSatisfy { reader.isDeleted($0) })
        XCTAssertEqual(try right.mainContext.fetchCount(FetchDescriptor<Prompt>()), 0)
        XCTAssertEqual(try right.mainContext.fetchCount(FetchDescriptor<PromptCategory>()), 1)
    }

    func testExplicitLeafTombstoneSurvivesReopenAndDoesNotCascadeOrRefill() throws {
        let a = try directory(), b = try directory()
        let copy = try exportLegacy(in: a)
        let right = try open(b)
        let peer = try SixStore(right.mainContext, scope: scope)
        let deletion: Records = [key("version"): .tombstone]
        do {
            let left = try open(a)
            let sender = try SixStore(left.mainContext, scope: scope)
            XCTAssertTrue(try sender.migrate(copy: copy))
            let rows = sender.pending
            try peer.receive(rows)
            try sender.acknowledge(rows)
            try sender.delete(key("version"))
            XCTAssertEqual(sender.pending, deletion)
        }
        let left = try open(a)
        let sender = try SixStore(left.mainContext, scope: scope)
        XCTAssertEqual(sender.pending, deletion)
        try peer.receive(sender.pending)
        try peer.receive(deletion)
        try sender.acknowledge(deletion)
        XCTAssertTrue(try sender.migrate(copy: copy))
        try sender.capture()
        try peer.capture()
        XCTAssertTrue(sender.pending.isEmpty)
        XCTAssertTrue(peer.pending.isEmpty)
        var expected = try BackupService.decode(copy)
        expected.versions = []
        try assertLibrary(left, matches: expected)
        expected.variableDefinitions[0].defaultValue = ""
        try assertLibrary(right, matches: expected)
    }

    func testCaptureFindsSavedAdditionAfterRestartButAbsenceIsNotADelete() throws {
        let folder = try directory()
        let copy = try exportLegacy(in: folder)
        let extra = UUID()
        do {
            let disk = try open(folder)
            let store = try SixStore(disk.mainContext, scope: scope)
            XCTAssertTrue(try store.migrate(copy: copy))
            try store.acknowledge(store.pending)
            disk.mainContext.insert(PromptVersion(id: extra, promptID: id, title: "Later", category: "Travel",
                                                  content: "New version", createdAt: date))
            try disk.mainContext.save()
        }
        let disk = try open(folder)
        let store = try SixStore(disk.mainContext, scope: scope)
        try store.capture()
        XCTAssertEqual(Array(store.pending.keys), ["version:\(extra.uuidString)"])
        try store.acknowledge(store.pending)
        let versions = try disk.mainContext.fetch(FetchDescriptor<PromptVersion>())
        disk.mainContext.delete(try XCTUnwrap(versions.first { $0.id == extra }))
        try disk.mainContext.save()
        try store.capture()
        XCTAssertTrue(store.pending.isEmpty)
    }
}
#endif
