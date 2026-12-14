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
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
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

    func testRealEditorOfflineCreateEditReopenAndAcknowledge() throws {
        let folder = try temporary()
        let key: UUID
        do {
            let disk = try store(folder)
            let c = disk.mainContext
            _ = try Probe(c, scope: scope)
            let first = try CloudEditorCommit.save(existing:nil, title:"Example", body:"Three", in:c)
            key = first.id
            try CloudEditorCommit.save(existing:first, title:"Edited", body:"Five", in:c)
        }
        let disk = try store(folder)
        let c = disk.mainContext
        let restored = try Probe(c, scope: scope)
        let row = try XCTUnwrap(BackupService.makeBackup(in:c).prompts.first)
        XCTAssertEqual(row.id, key)
        XCTAssertEqual(row.content, "Five")
        XCTAssertEqual(row.title, "Edited")
        XCTAssertEqual(try c.fetch(FetchDescriptor<PromptVersion>()).map(\.content), ["Three"])
        XCTAssertEqual(try restored.pending(c), [.saveRecord(restored.id(key))])
        try restored.acknowledge(row, session:restored.generation)
        XCTAssertTrue(try Probe(c, scope:scope).pending(c).isEmpty)
    }

    func testEditorRejectsDeletedTargetWithoutRecreatingIt() throws {
        let disk = try store(temporary())
        let c = disk.mainContext
        let p = try CloudEditorCommit.save(existing:nil, title:"Sample", body:"A", in:c)
        let id = p.id
        c.delete(p); try c.save()
        XCTAssertThrowsError(try CloudEditorCommit.save(promptID:id, title:"Draft", body:"B", category:"", selectedTags:[], categories:[], tags:[], in:c))
        XCTAssertEqual(try c.fetchCount(FetchDescriptor<Prompt>()), 0)
    }

    func testReopenAfterCommitBeforeEngineEnqueueAndLateAcknowledgment() throws {
        let folder = try temporary()
        let row: Row
        do {
            let disk = try store(folder)
            _ = try Probe(disk.mainContext, scope: scope)
            row = try seed(disk.mainContext) // stop here, no enqueue or callback
        }
        let disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(disk.mainContext, scope: scope)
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
        XCTAssertTrue(try Probe(disk.mainContext, scope: scope).pending(context).isEmpty)
    }

    func testOnlyCommittedExplicitDeletionGeneratesDelete() throws {
        let folder = try temporary(), disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(disk.mainContext, scope: scope)
        let row = try seed(context)
        try p.acknowledge(row, session: p.generation)
        let empty = try store(temporary())
        XCTAssertThrowsError(try p.pending(empty.mainContext))
        let old = try XCTUnwrap(p.batch([row], session: p.generation).recordsToSave.first)
        p.interruptBeforeCommit = true
        XCTAssertThrowsError(try p.delete(row.id))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 1)
        XCTAssertTrue(try Probe(context, scope: scope).pending(context).isEmpty)
        p.interruptBeforeCommit = false
        try p.delete(row.id)
        let restarted = try Probe(disk.mainContext, scope: scope)
        XCTAssertEqual(try restarted.pending(context), [.deleteRecord(p.id(row.id))])
        try restarted.acknowledgeDelete(row.id, session: restarted.generation)
        let after = try Probe(disk.mainContext, scope: scope)
        XCTAssertThrowsError(try after.accept(old, in: context, session: after.generation))
        XCTAssertThrowsError(try after.acknowledge(row, session: after.generation))
        XCTAssertTrue(try after.pending(context).isEmpty)
    }

    func testAccountSwitchAndReturnRejectsLateCallbacksAndCorruptLedger() throws {
        let folder = try temporary(), disk = try store(folder)
        let p = try Probe(disk.mainContext, scope: scope), first = p.generation
        let row = try seed(disk.mainContext)
        XCTAssertThrowsError(try p.select("B"))
        XCTAssertThrowsError(try p.pending(disk.mainContext))
        XCTAssertThrowsError(try Probe(disk.mainContext, scope: .init(owner: "B", environment: scope.environment, storeID: scope.storeID)))
        try p.select("A")
        XCTAssertThrowsError(try p.acknowledge(row, session: first))
        XCTAssertEqual(try p.pending(disk.mainContext), [.saveRecord(p.id(row.id))])
        let journal = try XCTUnwrap(disk.mainContext.fetch(FetchDescriptor<ProbeJournal>()).first)
        journal.payload = Data([0xff])
        try disk.mainContext.save()
        XCTAssertThrowsError(try Probe(disk.mainContext, scope: scope))
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<Prompt>()), 1)
    }

    func testPartialAcknowledgmentKeepsOnlyFailedSiblingAndScopesCannotMix() throws {
        let folder = try temporary(), disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(disk.mainContext, scope: scope)
        let good = try seed(context)
        let other = Prompt(title: "Other", category: "Test", content: "Stay queued")
        context.insert(other)
        try context.save()
        XCTAssertEqual(try p.pending(context).count, 2)
        try p.acknowledge(good, session: p.generation)
        let restarted = try Probe(disk.mainContext, scope: scope)
        XCTAssertEqual(try restarted.pending(context), [.saveRecord(p.id(other.id))])
        var wrong = scope
        wrong.environment = "different"
        XCTAssertThrowsError(try Probe(disk.mainContext, scope: wrong))
        wrong = scope; wrong.storeID = UUID()
        XCTAssertThrowsError(try Probe(disk.mainContext, scope: wrong))
        wrong = scope; wrong.protocolVersion += 1
        XCTAssertThrowsError(try Probe(disk.mainContext, scope: wrong))
    }

    func testOneFavoriteInThousandProducesOneNativeChangeAndRoundTrips() throws {
        let folder = try temporary(), disk = try store(folder)
        let context = disk.mainContext
        let p = try Probe(disk.mainContext, scope: scope)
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
        let left = try Probe(phone.mainContext, scope: scope)
        var peer = scope
        peer.storeID = UUID()
        let right = try Probe(mac.mainContext, scope: peer)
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

    func testOfflineDeleteBeforeFirstAcknowledgmentRejectsLateSaveAndReplay() throws {
        let folder = try temporary()
        let row: Row, wire: CKRecord, oldGeneration: UUID
        do {
            let disk = try store(folder)
            let p = try Probe(disk.mainContext, scope: scope)
            row = try seed(disk.mainContext)
            oldGeneration = p.generation
            wire = try XCTUnwrap(p.batch([row], session: oldGeneration).recordsToSave.first)
            try p.delete(row.id)
        }
        do {
            let disk = try store(folder)
            let context = disk.mainContext
            let p = try Probe(context, scope: scope)
            let expected: Set<Change> = [.deleteRecord(p.id(row.id))]
            XCTAssertEqual(try p.pending(context), expected)
            XCTAssertThrowsError(try p.acknowledgeDelete(row.id, session: oldGeneration))
            XCTAssertThrowsError(try p.acknowledge(row, session: oldGeneration))
            XCTAssertThrowsError(try p.acknowledge(row, session: p.generation))
            XCTAssertThrowsError(try p.accept(wire, in: context, session: p.generation))
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 0)
            XCTAssertEqual(try p.pending(context), expected)
            try p.acknowledgeDelete(row.id, session: p.generation)
            XCTAssertTrue(try p.pending(context).isEmpty)
        }
        let disk = try store(folder)
        let p = try Probe(disk.mainContext, scope: scope)
        XCTAssertThrowsError(try p.accept(wire, in: disk.mainContext, session: p.generation))
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<Prompt>()), 0)
        XCTAssertTrue(try p.pending(disk.mainContext).isEmpty)
    }

    func testConcurrentBodyEditsKeepUnsentLocalAndRecoverIncomingOnceAcrossReopens() throws {
        let folder = try temporary()
        let local: Row, incoming: Row, wire: CKRecord
        do {
            let disk = try store(folder)
            let context = disk.mainContext
            let p = try Probe(context, scope: scope)
            let row = try seed(context)
            try p.acknowledge(row, session: p.generation)
            let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
            prompt.content = "Unsent local edit"
            prompt.updatedDate = Date(timeIntervalSince1970: 1_700_000_010)
            try context.save()
            local = Probe.project(prompt)
            var remote = row
            remote.content = "Concurrent remote edit"
            remote.updatedDate = Date(timeIntervalSince1970: 1_700_000_020)
            incoming = remote
            wire = try XCTUnwrap(p.batch([incoming], session: p.generation).recordsToSave.first)
            try p.accept(wire, in: context, session: p.generation)
        }
        for reopen in 1...2 {
            let disk = try store(folder)
            let context = disk.mainContext
            let p = try Probe(context, scope: scope)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Prompt>()).map { Probe.project($0) }, [local])
            XCTAssertEqual(try p.recovery(local.id), [incoming])
            XCTAssertEqual(try p.pending(context), [.saveRecord(p.id(local.id))])
            if reopen == 1 {
                try p.accept(wire, in: context, session: p.generation)
                XCTAssertEqual(try p.recovery(local.id), [incoming])
            }
        }
    }
}
#endif
