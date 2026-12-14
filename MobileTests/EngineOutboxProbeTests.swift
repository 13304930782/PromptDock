#if DEBUG && os(iOS)
import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

// Test target only. CKRecord.ID and PendingRecordZoneChange are local values;
// this probe deliberately never constructs a CKContainer, database or live engine.
@MainActor
final class EngineOutboxProbeTests: XCTestCase {
    private typealias Row = PromptDockBackup.PromptRecord
    private typealias Change = CKSyncEngine.PendingRecordZoneChange
    private typealias Probe = PromptOutbox
    private let scope = PromptOutbox.Scope(owner: "A", environment: "local-probe", storeID: UUID())

    private func store(_ directory: URL) throws -> ModelContainer {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self])
        let config = ModelConfiguration("PromptDock", schema: schema,
            url: directory.appendingPathComponent("test.store"), cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }
    private func temporary() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
    private func seed(_ context: ModelContext) throws -> Row {
        context.insert(Prompt(title: "Sample", category: "Test", content: "Offline", createdDate: Date(timeIntervalSince1970: 1_700_000_000)))
        context.insert(PromptCategory(name: "Test", sortOrder: 0))
        try context.save()
        return try XCTUnwrap(BackupService.makeBackup(in: context).prompts.first)
    }

    func testReopenAfterCommitBeforeEngineEnqueueAndLateAcknowledgment() throws {
        let folder = try temporary()
        let row: Row
        do {
            _ = try Probe(folder, scope: scope)
            let disk = try store(folder)
            row = try seed(disk.mainContext) // stop here, no enqueue or callback
        }
        let disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(folder, scope: scope)
        let expected: Set<Change> = [.saveRecord(p.id(row.id))]
        XCTAssertEqual(try p.pending(context), expected)
        XCTAssertEqual(try p.pending(context), expected)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.isFavorite = true
        try context.save()
        try p.acknowledge(row, session: p.generation)
        XCTAssertEqual(try p.pending(context), expected)
        let edit = try XCTUnwrap(BackupService.makeBackup(in: context).prompts.first)
        try p.acknowledge(edit, session: p.generation)
        XCTAssertTrue(try Probe(folder, scope: scope).pending(context).isEmpty)
    }

    func testOnlyCommittedExplicitDeletionGeneratesDelete() throws {
        let folder = try temporary(), disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(folder, scope: scope)
        let row = try seed(context)
        try p.acknowledge(row, session: p.generation)
        let empty = try store(temporary())
        XCTAssertTrue(try p.pending(empty.mainContext).isEmpty)
        let old = try XCTUnwrap(p.batch([row], session: p.generation).recordsToSave.first)
        try p.prepareDelete(row.id)
        XCTAssertTrue(try p.pending(context).isEmpty)
        context.delete(try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first))
        try context.save()
        let restarted = try Probe(folder, scope: scope)
        XCTAssertEqual(try restarted.pending(context), [.deleteRecord(p.id(row.id))])
        try restarted.acknowledgeDelete(row.id, session: restarted.generation)
        let after = try Probe(folder, scope: scope)
        XCTAssertThrowsError(try after.accept(old, in: context, session: after.generation))
        XCTAssertThrowsError(try after.acknowledge(row, session: after.generation))
        XCTAssertTrue(try after.pending(context).isEmpty)
    }

    func testAccountSwitchAndReturnRejectsLateCallbacksAndCorruptLedger() throws {
        let folder = try temporary(), disk = try store(folder)
        let p = try Probe(folder, scope: scope), first = p.generation
        let row = try seed(disk.mainContext)
        XCTAssertThrowsError(try p.select("B"))
        XCTAssertThrowsError(try p.pending(disk.mainContext))
        XCTAssertThrowsError(try Probe(folder, scope: .init(owner: "B", environment: scope.environment, storeID: scope.storeID)))
        try p.select("A")
        XCTAssertThrowsError(try p.acknowledge(row, session: first))
        XCTAssertEqual(try p.pending(disk.mainContext), [.saveRecord(p.id(row.id))])
        try Data([0xff]).write(to: p.url, options: .atomic)
        XCTAssertThrowsError(try Probe(folder, scope: scope))
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<Prompt>()), 1)
    }

    func testPartialAcknowledgmentKeepsOnlyFailedSiblingAndScopesCannotMix() throws {
        let folder = try temporary(), disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(folder, scope: scope)
        let good = try seed(context)
        let other = Prompt(title: "Other", category: "Test", content: "Stay queued")
        context.insert(other)
        try context.save()
        XCTAssertEqual(try p.pending(context).count, 2)
        try p.acknowledge(good, session: p.generation)
        let restarted = try Probe(folder, scope: scope)
        XCTAssertEqual(try restarted.pending(context), [.saveRecord(p.id(other.id))])
        var wrong = scope
        wrong.environment = "different"
        XCTAssertThrowsError(try Probe(folder, scope: wrong))
        wrong = scope; wrong.storeID = UUID()
        XCTAssertThrowsError(try Probe(folder, scope: wrong))
        wrong = scope; wrong.protocolVersion += 1
        XCTAssertThrowsError(try Probe(folder, scope: wrong))
    }

    func testOneFavoriteInThousandProducesOneNativeChangeAndRoundTrips() throws {
        let folder = try temporary(), disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(folder, scope: scope)
        let sample = Date(timeIntervalSince1970: 1_700_000_000)
        context.insert(PromptCategory(name: "Test", sortOrder: 0))
        let prompts = (0..<1000).map { index in
            Prompt(title: "Example \(index)", category: "Test", content: "Draft", createdDate: sample)
        }
        for item in prompts { context.insert(item) }
        try context.save()
        let before = prompts.map { Probe.project($0) }
        try p.acknowledge(before, session: p.generation)
        prompts[22].isFavorite = true
        try context.save()
        let changed = Probe.project(prompts[22])
        XCTAssertEqual(try p.pending(context), [.saveRecord(p.id(changed.id))])
        let batch = try p.batch([changed], session: p.generation)
        XCTAssertEqual(batch.recordsToSave.count, 1)
        XCTAssertTrue(batch.recordIDsToDelete.isEmpty)
        let wire = try XCTUnwrap(batch.recordsToSave.first)
        XCTAssertEqual(wire.recordID, p.id(changed.id))
        let payload = try XCTUnwrap(wire["body"] as? Data)
        XCTAssertLessThan(payload.count, 1024) // application payload, not CK wire overhead
        var received = PromptDelta(before)
        received.apply([try .decode(id: changed.id, payload: payload)])
        XCTAssertEqual(received.live.count, 1000)
        XCTAssertEqual(received.live[changed.id], changed)
        XCTAssertTrue(received.recovery.isEmpty)
    }
    func testTwoDisksRecoverAfterOfflineSaveAndSkipCorruptSibling() throws {
        let a = try temporary(), b = try temporary()
        let phone = try store(a), mac = try store(b)
        let left = try Probe(a, scope: scope)
        var peer = scope
        peer.storeID = UUID()
        let right = try Probe(b, scope: peer)
        let row = try seed(phone.mainContext)
        let batch = try left.batch([row], session: left.generation)
        let wire = try XCTUnwrap(batch.recordsToSave.first)
        // Reference not delivered yet: defer rather than inventing a category.
        XCTAssertThrowsError(try right.accept(wire, in: mac.mainContext, session: right.generation))
        mac.mainContext.insert(PromptCategory(name: "Test", sortOrder: 0))
        try mac.mainContext.save()
        let bad = CKRecord(recordType: "ProbePrompt", recordID: right.id(UUID()))
        bad["body"] = Data([0xff]) as NSData
        XCTAssertThrowsError(try right.accept(bad, in: mac.mainContext, session: right.generation))
        for _ in 0..<2 { try right.accept(wire, in: mac.mainContext, session: right.generation) }
        try left.acknowledge(row, session: left.generation)
        let received = try mac.mainContext.fetch(FetchDescriptor<Prompt>())
        XCTAssertEqual(received.map(\.id), [row.id])
        let item = try XCTUnwrap(received.first)
        item.content = "Return edit"
        try mac.mainContext.save()
        let edit = Probe.project(item)
        let reply = try right.batch([edit], session: right.generation)
        try left.accept(XCTUnwrap(reply.recordsToSave.first), in: phone.mainContext, session: left.generation)
        let finalRows = try phone.mainContext.fetch(FetchDescriptor<Prompt>())
        XCTAssertEqual(finalRows.map(\.content), ["Return edit"])
        XCTAssertTrue(try left.pending(phone.mainContext).isEmpty)
    }
}
#endif
