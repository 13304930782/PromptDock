#if DEBUG && os(iOS)
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class DailyDecisionTests: XCTestCase {
    private typealias Rows = LegacyProjection.Records
    private let id = UUID(), other = UUID(), category = UUID()
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private var key: String { "prompt:" + id.uuidString }
    private var otherKey: String { "prompt:" + other.uuidString }

    // Same title, different IDs. The second prompt also makes a single deletion
    // distinguishable from loss of the entire local library.
    private var original: PromptDockBackup {
        PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "test",
            prompts: [id, other].map {
                .init(id: $0, title: "Trip", category: "Travel", content: $0 == id ? "Base" : "Other",
                      createdDate: date, updatedDate: date, isFavorite: false)
            }, categories: [.init(id: category, name: "Travel", systemImage: "map", sortOrder: 0,
                                  createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)])
    }

    private func remote(_ text: String) throws -> Rows {
        var record = original.prompts[0]
        record.content = text
        record.updatedDate = date.addingTimeInterval(20)
        return try LegacyProjection.projectPending([id: record])
    }

    private func receive(_ rows: Rows, _ revision: String, in store: SixStore) throws {
        try store.receive(rows, fields: rows.mapValues { _ in Data(revision.utf8) })
    }

    private func confirm(_ store: SixStore, revision: String) throws {
        let sent = store.sendable
        XCTAssertFalse(sent.isEmpty)
        let fields = sent.mapValues { _ in Data(revision.utf8) }
        try store.acknowledge(sent, fields: fields)
        try store.acknowledge(sent, fields: fields)
        try store.receive(sent, fields: fields)
        try store.capture()
        XCTAssertTrue(store.acknowledged(sent))
    }

    private func disk() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("daily.store")
        try open(url) { _, store in
            try receive(LegacyProjection.project(CloudLibrary(library: original)), "base", in: store)
            XCTAssertTrue(store.pending.isEmpty)
        }
        return url
    }

    private func open(_ url: URL, _ body: (ModelContext, SixStore) throws -> Void) throws {
        try autoreleasepool {
            let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                                 SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
            let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config])
            let context = container.mainContext
            let store = try SixStore(context, scope: SixBridge.dailyScope(account: "test", environment: DailyRows.environment))
            try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            try body(context, store)
        }
    }

    private func prompt(_ id: UUID, in context: ModelContext) throws -> Prompt {
        try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first { $0.id == id })
    }

    private func edit(_ text: String, in context: ModelContext) throws {
        let item = try prompt(id, in: context)
        item.content = text
        item.updatedDate = date.addingTimeInterval(10)
        try context.save()
    }

    private func comparison(_ store: SixStore, local: String, remote: String) throws -> PromptDifference {
        XCTAssertEqual(store.differences.map(\.id), [id])
        let difference = try XCTUnwrap(store.differences.first)
        XCTAssertFalse(difference.isDeletion)
        XCTAssertEqual(Set([difference.first?.content, difference.second?.content].compactMap { $0 }), [local, remote])
        XCTAssertNil(store.sendable[key])
        return difference
    }

    func testDisjointOfflineEditsMergeAndOnlyMergedPromptIsSent() throws {
        let url = try disk()
        let incoming = try remote("New body")
        let peer = try disk()
        try open(peer) { context, store in
            let item = try prompt(id, in: context)
            item.content = "New body"
            item.updatedDate = date.addingTimeInterval(20)
            try context.save()
            try store.capture()
            XCTAssertEqual(store.sendable, incoming)
            try confirm(store, revision: "remote")
        }
        try open(url) { context, _ in
            let item = try prompt(id, in: context)
            item.title = "New title"
            item.updatedDate = date.addingTimeInterval(10)
            try context.save() // Quit before the next capture.
        }
        try open(url) { context, store in
            try receive(incoming, "remote", in: store)
            try receive(incoming, "remote", in: store)
            XCTAssertTrue(store.differences.isEmpty)
            let item = try prompt(id, in: context)
            XCTAssertEqual(item.title, "New title")
            XCTAssertEqual(item.content, "New body")
            let projected = try LegacyProjection.project(CloudLibrary(library: BackupService.makeBackup(in: context)))
            XCTAssertEqual(store.sendable, projected.filter { $0.key == key })
            XCTAssertEqual(store.systemFields(key), Data("remote".utf8))
            let merged = store.sendable
            try confirm(store, revision: "merged")
            try open(peer) { _, receiver in
                try receive(merged, "merged", in: receiver)
            }
        }
        for device in [url, peer] {
            try open(device) { context, store in
                try receive(incoming, "remote", in: store) // Late echo of the pre-merge revision.
                XCTAssertTrue(store.pending.isEmpty)
                XCTAssertTrue(store.differences.isEmpty)
                XCTAssertEqual(try prompt(id, in: context).title, "New title")
                XCTAssertEqual(try prompt(id, in: context).content, "New body")
            }
        }
    }

    func testSameValueAtDifferentTimesDoesNotRequireChoice() throws {
        try open(disk()) { context, store in
            try edit("Agreed", in: context)
            try receive(remote("Agreed"), "agreed", in: store)
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertTrue(store.conflicts.isEmpty)
            XCTAssertTrue(store.deferred.isEmpty)
            XCTAssertTrue(store.savedDrafts.isEmpty)
            XCTAssertEqual(try prompt(id, in: context).content, "Agreed")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
            if !store.sendable.isEmpty { try confirm(store, revision: "agreed-final") }
            XCTAssertTrue(store.pending.isEmpty)
        }
    }

    func testPostponedChoiceSurvivesRestartDoesNotBlockFavoriteAndLosingDraftIsRecoverable() throws {
        let url = try disk()
        let incoming = try remote("Remote")
        try open(url) { context, store in
            try edit("Local", in: context)
            try receive(incoming, "remote", in: store)
            _ = try comparison(store, local: "Local", remote: "Remote")
            try DailyFavorite.toggle(prompt(other, in: context), in: context)
            try store.capture()
            XCTAssertEqual(Array(store.sendable.keys), [otherKey])
            try confirm(store, revision: "favorite")
            XCTAssertEqual(try prompt(id, in: context).content, "Local")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
        }
        try open(url) { context, store in
            try receive(incoming, "remote", in: store)
            let difference = try comparison(store, local: "Local", remote: "Remote")
            try store.choose(difference, difference.first?.content == "Local" ? .first : .second)
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertEqual(Array(store.sendable.keys), [key])
            try receive(incoming, "remote", in: store)
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertEqual(try prompt(id, in: context).content, "Local")
            try confirm(store, revision: "chosen")
        }
        try open(url) { context, store in
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.differences.isEmpty)
            try receive(incoming, "remote", in: store)
            XCTAssertEqual(try prompt(id, in: context).content, "Local")
            XCTAssertTrue(store.differences.isEmpty)
            let draft = try XCTUnwrap(store.savedDrafts.first { $0.prompt.id == id && $0.prompt.content == "Remote" })
            try store.recover(draft)
            XCTAssertEqual(try prompt(id, in: context).content, "Remote")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
            XCTAssertTrue(try prompt(other, in: context).isFavorite)
            XCTAssertEqual(Array(store.sendable.keys), [key])
            try confirm(store, revision: "recovered")
        }
        try open(url) { context, store in
            XCTAssertEqual(try prompt(id, in: context).content, "Remote")
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.differences.isEmpty)
        }
    }

    func testKeepBothCreatesExactlyOneCopyEvenAfterRepeatedDecisionAndReceipts() throws {
        let url = try disk()
        try open(url) { context, store in
            try edit("Local", in: context)
            try receive(remote("Remote"), "remote", in: store)
            let difference = try comparison(store, local: "Local", remote: "Remote")
            store.failBeforeCommit = true
            XCTAssertThrowsError(try store.choose(difference, .both))
            store.failBeforeCommit = false
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
            XCTAssertEqual(store.differences, [difference])
            try store.choose(difference, .both)
            XCTAssertThrowsError(try store.choose(difference, .both))
            let copy = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first { $0.id != id && $0.id != other })
            XCTAssertNotNil(store.sendable["prompt:" + copy.id.uuidString])
            try confirm(store, revision: "both")
        }
        try open(url) { context, store in
            let prompts = try context.fetch(FetchDescriptor<Prompt>())
            XCTAssertEqual(prompts.map(\.content).sorted(), ["Local", "Other", "Remote"])
            XCTAssertTrue(prompts.contains { $0.id == id })
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.differences.isEmpty)
        }
    }

    func testChoiceIsInvalidatedByFurtherLocalOrIncomingEdit() throws {
        try open(disk()) { context, store in
            try edit("Local", in: context)
            try receive(remote("Remote"), "remote", in: store)
            let initial = try comparison(store, local: "Local", remote: "Remote")
            try edit("Local again", in: context)
            XCTAssertThrowsError(try store.choose(initial, .both))
            let changed = try comparison(store, local: "Local again", remote: "Remote")
            try receive(remote("Remote again"), "remote-2", in: store)
            XCTAssertThrowsError(try store.choose(changed, .first))
            let latest = try comparison(store, local: "Local again", remote: "Remote again")
            try store.choose(latest, latest.first?.content == "Remote again" ? .first : .second)
            try receive(remote("Remote again"), "remote-2", in: store)
            XCTAssertEqual(try prompt(id, in: context).content, "Remote again")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertTrue(store.savedDrafts.contains { $0.prompt.content == "Local again" })
        }
    }

    func testRemoteDeletionAgainstLocalEditKeepChangesReusesOriginalID() throws {
        let url = try disk()
        let base = CloudLibrary(library: original)
        var removed = original
        removed.prompts.removeFirst()
        let deletion = try LegacyProjection.project(CloudLibrary.merge(base: base, local: removed, remote: base))
            .filter { $0.key == key }
        XCTAssertEqual(deletion, [key: .tombstone])
        try open(url) { context, store in
            try edit("Local", in: context)
            try receive(deletion, "deleted", in: store)
            let difference = try XCTUnwrap(store.differences.first)
            XCTAssertTrue(difference.isDeletion)
            XCTAssertEqual((difference.first ?? difference.second)?.content, "Local")
            XCTAssertNil(store.sendable[key])
            try store.choose(difference, .keepChanges)
            XCTAssertEqual(Array(store.sendable.keys), [key])
            try confirm(store, revision: "kept")
        }
        try open(url) { context, store in
            XCTAssertFalse(store.isDeleted(key))
            XCTAssertEqual(try prompt(id, in: context).content, "Local")
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertTrue(store.pending.isEmpty)
        }
    }

    func testRecoverLocalEditAfterRemoteLinkedDeletionRestoresPrivateDefaultOnlyOnDevice() throws {
        try exerciseLinkedRecovery(localDeletion: false)
    }

    func testRecoverRemoteEditAfterLocalLinkedDeletionRestoresPrivateDefaultOnlyOnDevice() throws {
        try exerciseLinkedRecovery(localDeletion: true)
    }

    func testVariableDeletionArrivingBeforeParentRetainsLocalDefault() throws {
        try exerciseLinkedRecovery(localDeletion: false, splitDelivery: true)
    }

    private func exerciseLinkedRecovery(localDeletion: Bool, splitDelivery: Bool = false) throws {
        let url = try disk()
        let variable = UUID(), version = UUID()
        let privateValue = "device-only-" + UUID().uuidString
        let secret = Data(privateValue.utf8)
        let text = localDeletion ? "Remote {{city}}" : "Local {{city}}"
        let deleted: Rows = [key: .tombstone, "variable:" + variable.uuidString: .tombstone,
                             "version:" + version.uuidString: .tombstone]

        @MainActor func publicRows(_ context: ModelContext, _ store: SixStore) throws -> Rows {
            let local = try BackupService.makeBackup(in: context)
            XCTAssertEqual(local.variableDefinitions.map(\.defaultValue), [privateValue])
            let cloud = CloudLibrary(library: local)
            XCTAssertEqual(cloud.library.variableDefinitions.map(\.defaultValue), [""])
            let rows = try LegacyProjection.project(cloud)
            for row in Array(rows.values) + Array(store.sendable.values) {
                if case let .live(data) = row { XCTAssertNil(data.range(of: secret)) }
            }
            let plan = try BackupTree.plan(cloud)
            XCTAssertNil(plan.root.range(of: secret))
            for block in plan.blocks.values { XCTAssertNil(block.range(of: secret)) }
            return rows.filter { deleted[$0.key] != nil }
        }

        try open(url) { context, store in
            context.insert(TemplateVariableDefinition(id: variable, promptID: id, name: "city",
                                                       label: "City", defaultValue: privateValue))
            context.insert(PromptVersion(id: version, promptID: id, title: "Draft", category: "Travel",
                                         content: "First draft", createdAt: date))
            try edit("Base {{city}}", in: context)
            try store.capture()
            XCTAssertEqual(store.sendable, try publicRows(context, store))
            try confirm(store, revision: "linked")
        }
        try open(url) { context, store in
            if localDeletion {
                // Mirror the editor: all three deletions commit before capture.
                context.delete(try XCTUnwrap(context.fetch(FetchDescriptor<TemplateVariableDefinition>()).first))
                context.delete(try XCTUnwrap(context.fetch(FetchDescriptor<PromptVersion>()).first))
                context.delete(try prompt(id, in: context))
                try context.save()
                try receive(remote(text), "remote-edit", in: store)
            } else {
                try edit(text, in: context)
                try store.capture()
                let edited = try publicRows(context, store)
                XCTAssertEqual(store.sendable, edited.filter { $0.key == key })
                if splitDelivery {
                    try receive(deleted.filter { $0.key.hasPrefix("variable:") }, "deleted", in: store)
                    try receive(deleted.filter { !$0.key.hasPrefix("variable:") }, "deleted", in: store)
                } else { try receive(deleted, "deleted", in: store) }
            }
            XCTAssertTrue(store.sendable.isEmpty)
            let difference = try XCTUnwrap(store.differences.first)
            XCTAssertTrue(difference.isDeletion)
            XCTAssertEqual((difference.first ?? difference.second)?.content, text)
            try store.choose(difference, .keepDeleted)
            if localDeletion {
                XCTAssertEqual(store.sendable, deleted)
                try confirm(store, revision: "deleted")
            } else {
                // The incoming tombstones already carry the server receipts.
                XCTAssertTrue(store.sendable.isEmpty)
                try store.acknowledge(deleted, fields: deleted.mapValues { _ in Data("deleted".utf8) })
            }
            XCTAssertTrue(store.acknowledged(deleted))
        }
        try open(url) { context, store in
            try receive(deleted, "deleted", in: store)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Prompt>()).map(\.id), [other])
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<TemplateVariableDefinition>()), 0)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<PromptVersion>()), 0)
            let draft = try XCTUnwrap(store.savedDrafts.first { $0.prompt.id == id && $0.prompt.content == text })
            try store.recover(draft)
            XCTAssertThrowsError(try store.recover(draft))
            XCTAssertEqual(Set(store.sendable.keys), Set(deleted.keys))
            XCTAssertEqual(store.sendable, try publicRows(context, store))
            try confirm(store, revision: "recovered")
        }
        try open(url) { context, store in
            try receive(deleted, "deleted", in: store)
            let restored = try publicRows(context, store)
            try receive(restored, "recovered", in: store)
            let library = try BackupService.makeBackup(in: context)
            XCTAssertEqual(library.prompts.count, 2)
            XCTAssertEqual(library.prompts.first { $0.id == id }?.content, text)
            XCTAssertEqual(library.variableDefinitions.map(\.id), [variable])
            XCTAssertEqual(library.variableDefinitions.map(\.promptID), [id])
            XCTAssertEqual(library.variableDefinitions.map(\.defaultValue), [privateValue])
            XCTAssertEqual(library.versions.map(\.id), [version])
            XCTAssertEqual(library.versions.map(\.promptID), [id])
            XCTAssertTrue(store.acknowledged(restored))
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertFalse(store.savedDrafts.contains { $0.prompt.id == id })
        }
    }

    func testLocalDeletionAgainstRemoteEditKeepDeletedArchivesEditWithoutResurrection() throws {
        let url = try disk()
        try open(url) { context, store in
            context.delete(try prompt(id, in: context))
            try context.save()
            try receive(remote("Remote"), "remote", in: store)
            XCTAssertNil(store.sendable[key])
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 1)
        }
        try open(url) { _, store in
            let difference = try XCTUnwrap(store.differences.first)
            XCTAssertTrue(difference.isDeletion)
            XCTAssertEqual((difference.first ?? difference.second)?.content, "Remote")
            try store.choose(difference, .keepDeleted)
            XCTAssertEqual(store.sendable, [key: .tombstone])
            try confirm(store, revision: "deleted")
        }
        try open(url) { context, store in
            XCTAssertEqual(try context.fetch(FetchDescriptor<Prompt>()).map(\.id), [other])
            XCTAssertTrue(store.isDeleted(key))
            XCTAssertTrue(store.differences.isEmpty)
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.savedDrafts.contains { $0.prompt.id == id && $0.prompt.content == "Remote" })
        }
    }
}
#endif
