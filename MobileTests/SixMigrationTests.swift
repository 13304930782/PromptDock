#if DEBUG && os(iOS)
import CloudKit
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

    #if !PD_MAIN_LAB
    @MainActor private final class History: BackupStore, DailyRecoveryReader {
        lazy var item = CloudSnapshot(id: "legacy", date: Date(), count: value.library.prompts.count)
        var daily: LegacyProjection.Records = [:]
        var lookupError: Error?
        var zoneExists = true
        func dailyRecovery(_ names: Set<String>, account: String) async throws -> DailyRecoveryEvidence {
            XCTAssertEqual(account, "original")
            if let lookupError { throw lookupError }
            guard zoneExists else { return .zoneAbsent }
            var answers = [String: DailyRecoveryEvidence.Status]()
            for key in names {
                switch daily[key] {
                case .live?: answers[key] = .live
                case .tombstone?: answers[key] = .tombstone
                case nil: answers[key] = .missing
                }
            }
            return .records(answers)
        }
        let value: CloudLibrary
        var onRead: (() throws -> Void)?
        init(_ value: CloudLibrary) { self.value = value }
        func account() async throws -> String { "original" }
        func current(account: String) async throws -> (CloudLibrary?, CKRecord?) { (nil, nil) }
        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) { (nil, nil) }
        func snapshots(account: String) async throws -> [CloudSnapshot] { [item] }
        func snapshot(_ item: CloudSnapshot, account: String) async throws -> CloudLibrary {
            try onRead?()
            onRead = nil
            return value
        }
        func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws { XCTFail() }
        func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws { XCTFail() }
        func archive(_ library: CloudLibrary, account: String) async throws -> [CloudSnapshot] { XCTFail(); return [] }
    }

    func testStandaloneRestoreBeforeFirstPublicationConvergesAfterReopeningBothStores() async throws {
        try await checkFirstPublication(zoneExists: true)
    }

    func testStandaloneRestoreBeforeZoneCreationConvergesAfterReopeningBothStores() async throws {
        try await checkFirstPublication(zoneExists: false)
    }

    private func checkFirstPublication(zoneExists: Bool) async throws {
        let sender = try directory(), receiver = try directory(), suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dailyScope = SixBridge.dailyScope(account: "original", environment: DailyRows.environment)
        var source = try BackupService.decode(exportLegacy(in: sender))
        var twin = try XCTUnwrap(source.prompts.first)
        twin.id = UUID()
        source.prompts.append(twin)
        let history = History(CloudLibrary(library: source))
        let expected = try LegacyProjection.project(history.value)
        do {
            let disk = try open(sender)
            try CloudApply.apply(source, to: disk.mainContext)
        }
        do {
            let disk = try open(receiver), context = disk.mainContext
            let backups = LibraryBackups(defaults: defaults, directory: receiver) { history }
            await backups.refresh()
            if zoneExists {
                // No opt-in or journal on this device. A live original must still
                // be left to sync, even if its content differs from this snapshot.
                var newer = source
                newer.prompts[0].content = "Newer than backup"
                history.daily = try LegacyProjection.project(CloudLibrary(library: newer))
                let live = await backups.preview(history.item, in: context)
                XCTAssertEqual(live, 0)
                XCTAssertEqual(try context.fetchCount(FetchDescriptor<ProbeJournal>()), 0)
                history.daily = [:]
                let absent = await backups.preview(history.item, in: context)
                XCTAssertEqual(absent, 2)
                // The same count and reusable IDs do not imply the same proof.
                history.zoneExists = false
                let stale = await backups.restore(history.item, in: context)
                XCTAssertNil(stale)
            }
            history.zoneExists = zoneExists
            let ready = await backups.preview(history.item, in: context)
            XCTAssertEqual(ready, 2)
            let restored = await backups.restore(history.item, in: context)
            XCTAssertEqual(restored, 2)
            let local = try BackupService.makeBackup(in: context)
            XCTAssertEqual(Set(local.prompts.map(\.id)), [id, twin.id])
            XCTAssertEqual(local.variableDefinitions.first?.defaultValue, "")
            XCTAssertEqual(try LegacyProjection.project(CloudLibrary(library: local)),
                           expected.filter { !$0.key.hasPrefix("collection:") })
        }
        do {
            let a = try open(sender), b = try open(receiver)
            let publisher = try SixStore(a.mainContext, scope: dailyScope)
            let restored = try SixStore(b.mainContext, scope: dailyScope)
            try restored.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            try publisher.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            history.zoneExists = true
            history.daily = publisher.sendable
            XCTAssertEqual(history.daily, expected)
            try publisher.acknowledge(history.daily)
            try restored.receive(history.daily)
            try publisher.receive(restored.sendable)
        }
        for folder in [sender, receiver] {
            let disk = try open(folder)
            let store = try SixStore(disk.mainContext, scope: dailyScope)
            try store.capture()
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.conflicts.isEmpty)
            XCTAssertTrue(store.deferred.isEmpty)
            let local = try BackupService.makeBackup(in: disk.mainContext)
            XCTAssertEqual(try LegacyProjection.project(CloudLibrary(library: local)), expected)
            XCTAssertEqual(local.variableDefinitions.first?.defaultValue, folder == sender ? secret : "")
        }
    }

    func testMissingZoneWithPersistedJournalDoesNotResurrectDeletedPrompt() async throws {
        let folder = try directory(), suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dailyScope = SixBridge.dailyScope(account: "original", environment: DailyRows.environment)
        var backup = try BackupService.decode(exportLegacy(in: folder))
        var twin = try XCTUnwrap(backup.prompts.first)
        twin.id = UUID()
        backup.prompts.append(twin)
        let history = History(CloudLibrary(library: backup))
        history.zoneExists = false
        do {
            let disk = try open(folder)
            let store = try SixStore(disk.mainContext, scope: dailyScope)
            try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            try store.receive([key("prompt"): .tombstone])
        }
        do {
            let disk = try open(folder), context = disk.mainContext
            let backups = LibraryBackups(defaults: defaults, directory: folder) { history }
            await backups.refresh()
            let count = await backups.preview(history.item, in: context)
            XCTAssertEqual(count, 2)
            let restored = await backups.restore(history.item, in: context)
            XCTAssertEqual(restored, 2)
        }
        let disk = try open(folder)
        let store = try SixStore(disk.mainContext, scope: dailyScope)
        try store.capture()
        XCTAssertTrue(store.isDeleted(key("prompt")))
        let local = try BackupService.makeBackup(in: disk.mainContext)
        let ids = Set(local.prompts.map(\.id))
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(ids.isDisjoint(with: [id, twin.id]))
        XCTAssertTrue(ids.contains(try XCTUnwrap(local.versions.first?.promptID)))
        XCTAssertTrue(store.conflicts.isEmpty)
    }

    func testPausedDailyRestoreDefersLiveIDsAndRestoresOnlyDeletedPrompt() async throws {
        let folder = try directory(), suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let disk = try open(folder), context = disk.mainContext
        let store = try SixStore(context, scope: SixBridge.dailyScope(account: "original", environment: DailyRows.environment))
        try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
        let first = UUID(), second = UUID(), deleted = UUID()
        let backup = PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "test",
            prompts: [first, second, deleted].map {
                .init(id: $0, title: "Trip", category: "Travel", content: "Plan",
                      createdDate: date, updatedDate: date, isFavorite: false)
            }, categories: [.init(id: id, name: "Travel", systemImage: "map", sortOrder: 0,
                                  createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)])
        let history = History(CloudLibrary(library: backup))
        try store.receive(LegacyProjection.project(history.value).filter { $0.key.hasPrefix("category:") })
        let backups = LibraryBackups(defaults: defaults, directory: folder) { history }
        await backups.refresh()
        history.lookupError = CKError(.networkUnavailable)
        let failed = await backups.preview(history.item, in: context)
        XCTAssertNil(failed)
        XCTAssertNotNil(backups.error)
        history.lookupError = nil
        let before = await backups.preview(history.item, in: context)
        XCTAssertEqual(before, 3)

        // A peer published two independent prompts with identical text while
        // this device was paused. The earlier approval must not add copies.
        history.daily = try LegacyProjection.project(history.value)
        history.daily["prompt:" + deleted.uuidString] = .tombstone
        let stale = await backups.restore(history.item, in: context)
        XCTAssertNil(stale)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 0)
        history.daily = try LegacyProjection.project(history.value)
        let liveOnly = await backups.preview(history.item, in: context)
        XCTAssertEqual(liveOnly, 0)
        XCTAssertNotNil(backups.message)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 0)
        history.daily["prompt:" + deleted.uuidString] = .tombstone
        let preview = await backups.preview(history.item, in: context)
        XCTAssertEqual(preview, 1)
        XCTAssertNotNil(backups.message)
        let restored = await backups.restore(history.item, in: context)
        XCTAssertEqual(restored, 1)
        let copy = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        XCTAssertFalse([first, second, deleted].contains(copy.id))
        copy.content = "Edited while paused"
        try context.save()
        try store.capture()
        try store.receive(history.daily)
        let prompts = try context.fetch(FetchDescriptor<Prompt>())
        XCTAssertEqual(Set(prompts.map(\.id)), [first, second, copy.id])
        XCTAssertEqual(prompts.filter { $0.title == "Trip" && $0.content == "Plan" }.count, 2)
        XCTAssertEqual(copy.content, "Edited while paused")
        XCTAssertTrue(store.isDeleted("prompt:" + deleted.uuidString))
        XCTAssertEqual(Set(store.sendable.keys), ["prompt:" + copy.id.uuidString])
    }

    func testHistoryCannotRepopulateMigratedStoreWhenDailyStartsDuringRead() async throws {
        let folder = try directory()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        print("RECOVERY_CASE create old file")
        let history = try autoreleasepool {
            let previous = try open(folder, legacy: true)
            defer { withExtendedLifetime(previous) {} }
            let old = previous.mainContext
            old.insert(PromptCategory(name: "Travel", sortOrder: 0))
            old.insert(Prompt(title: "Trip", category: "Travel", content: "Plan"))
            try old.save()
            let value = CloudLibrary(library: try BackupService.makeBackup(in: old))
            for row in try old.fetch(FetchDescriptor<Prompt>()) { old.delete(row) }
            for row in try old.fetch(FetchDescriptor<PromptCategory>()) { old.delete(row) }
            try old.save()
            return History(value)
        }
        print("RECOVERY_CASE migrate empty")
        let disk = try MobileLibraryStore.open(storeURL: folder.appendingPathComponent("old.store"))
        let context = disk.mainContext
        defaults.set(true, forKey: "cloudSync.optIn.v1")
        let optedIn = LibraryBackups(defaults: defaults, directory: folder) { history }
        optedIn.prepare(context)
        XCTAssertFalse(optedIn.checkingInitial)
        defaults.removePersistentDomain(forName: suite)
        let backups = LibraryBackups(defaults: defaults, directory: folder) { history }
        backups.prepare(context)
        XCTAssertTrue(backups.checkingInitial)
        var daily: SixStore?
        print("RECOVERY_CASE gate")
        history.onRead = {
            let store = try SixStore(context, scope: SixBridge.dailyScope(account: "original", environment: DailyRows.environment))
            try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            daily = store
        }
        await backups.discover(in: context)
        print("RECOVERY_CASE validate")
        let store = try XCTUnwrap(daily)
        XCTAssertNil(backups.error)
        XCTAssertFalse(backups.checkingInitial)
        XCTAssertFalse(backups.automatic)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 0)

        // A stale download flag after restart must not bypass the saved journal.
        defaults.set(true, forKey: "PromptDock.backup.download")
        await backups.discover(in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 0)
        await backups.refresh()
        var previous: UUID?
        for _ in 0..<2 {
            print("RECOVERY_CASE explicit")
            let preview = await backups.preview(history.item, in: context)
            XCTAssertEqual(preview, 1)
            let restored = await backups.restore(history.item, in: context)
            XCTAssertEqual(restored, 1)
            let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
            XCTAssertNotEqual(previous, prompt.id)
            previous = prompt.id
            try store.capture()
            context.delete(prompt)
            try context.save()
            try store.capture()
        }
    }

    func testAppReopensSixModelStoreInPlaceAndPersistsJournal() throws {
        let folder = try directory()
        let url = folder.appendingPathComponent("old.store")
        let expected = try autoreleasepool {
            try BackupService.decode(exportLegacy(in: folder))
        }
        XCTAssertEqual(expected.variableDefinitions.map(\.defaultValue), [secret])
        let payload = Data("local journal".utf8)
        try autoreleasepool {
            let upgraded = try MobileLibraryStore.open(storeURL: url)
            try assertLibrary(upgraded, matches: expected)
            XCTAssertEqual(try upgraded.mainContext.fetchCount(FetchDescriptor<ProbeJournal>()), 0)
            upgraded.mainContext.insert(ProbeJournal(payload: payload))
            try upgraded.mainContext.save()
        }
        let reopened = try MobileLibraryStore.open(storeURL: url)
        try assertLibrary(reopened, matches: expected)
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<ProbeJournal>()).map(\.payload), [payload])
    }
    #endif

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

    // Exercise the production daily merge, not the non-daily migration receiver.
    // Only transport is synthetic: each saved revision gets an opaque receipt.
    func testDailyTwoStoresSplitLinksRenameDeleteAndReplayIntoBackup() async throws {
        let a = try directory(), b = try directory()
        let daily = SixBridge.dailyScope(account: "test", environment: DailyRows.environment)
        let twin = UUID(), survivor = UUID()
        let twinKey = "prompt:" + twin.uuidString
        let survivorKey = "prompt:" + survivor.uuidString
        var source = try BackupService.decode(exportLegacy(in: a))
        var remaining = try XCTUnwrap(source.prompts.first)
        remaining.id = survivor
        remaining.title = "Keep"
        source.prompts.append(remaining)
        source.tags[0].promptIDs.append(survivor)

        @MainActor func start(_ disk: ModelContainer) throws -> SixStore {
            let store = try SixStore(disk.mainContext, scope: daily)
            try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            return store
        }
        @MainActor func deliver(_ rows: Records, _ revision: String, to peer: SixStore) throws {
            let fields = rows.mapValues { _ in Data(revision.utf8) }
            try peer.receive(rows, fields: fields)
            try peer.receive(rows, fields: fields)
        }
        @MainActor func publish(_ store: SixStore, _ revision: String) throws -> Records {
            try store.capture()
            let rows = store.sendable
            XCTAssertFalse(rows.isEmpty)
            try store.acknowledge(rows, fields: rows.mapValues { _ in Data(revision.utf8) })
            XCTAssertTrue(store.acknowledged(rows))
            return rows
        }
        @MainActor func backup(_ store: SixStore) async throws -> CloudLibrary {
            let snapshot = try store.committedLibrary()
            let plan = try BackupTree.plan(snapshot)
            let loaded = try await BackupTree.load(plan.root) { paths in
                var blocks = [String: Data]()
                for path in paths { blocks[path] = try XCTUnwrap(plan.blocks[path]) }
                return blocks
            }
            XCTAssertEqual(loaded, snapshot)
            return loaded
        }

        let left = try open(a)
        try CloudApply.apply(source, to: left.mainContext)
        let first = try start(left)
        let seed = try publish(first, "seed")
        let children = seed.filter { [key("version"), key("variable"), key("tag")].contains($0.key) }
        XCTAssertEqual(children.count, 3)
        do {
            let disk = try open(b)
            let peer = try start(disk)
            try deliver(children, "seed", to: peer)
            XCTAssertEqual(peer.deferred, children)
            XCTAssertTrue(try peer.local().isEmpty)
        }
        let right = try open(b)
        let second = try start(right)
        XCTAssertEqual(second.deferred, children)
        try deliver(seed.filter { children[$0.key] == nil }, "seed", to: second)
        XCTAssertEqual(try second.local(), seed)
        XCTAssertTrue(second.deferred.isEmpty)

        // Reverse direction: identical user-visible prompt, independent identity.
        right.mainContext.insert(Prompt(id: twin, title: "Trip", category: "Travel", content: "Visit {{city}}",
                                        createdDate: date, isFavorite: true))
        try right.mainContext.save()
        let added = try publish(second, "twin")
        XCTAssertEqual(Array(added.keys), [twinKey])
        try deliver(added, "twin", to: first)
        let category = try XCTUnwrap(left.mainContext.fetch(FetchDescriptor<PromptCategory>()).first)
        _ = try CategoryService.renameCategory(category, to: "Journeys", in: left.mainContext)
        let rename = try publish(first, "rename")
        XCTAssertEqual(Set(rename.keys), [key("category"), key("collection"), key("prompt"), twinKey, survivorKey])
        try deliver(rename.filter { $0.key == key("category") }, "rename", to: second)
        XCTAssertNotNil(second.deferred[key("category")])
        try deliver(rename.filter { $0.key != key("category") }, "rename", to: second)
        let before = try await backup(second)
        XCTAssertEqual(Set(before.library.prompts.map(\.id)), [id, twin, survivor])
        XCTAssertTrue(before.library.prompts.allSatisfy { $0.category == "Journeys" })
        XCTAssertEqual(before.library.smartCollections.first?.category, "Journeys")
        XCTAssertEqual(before.library.smartCollections.first?.tagIDs, [id])
        XCTAssertEqual(before.library.versions.first?.category, "Travel")
        XCTAssertEqual(before.library.variableDefinitions.map(\.defaultValue), [""])
        XCTAssertEqual(try first.local(), try second.local())

        // Offline deletes of different IDs. Parent tombstone alone is not a valid transaction.
        let original = try XCTUnwrap(right.mainContext.fetch(FetchDescriptor<Prompt>()).first { $0.id == id })
        try Phase1Service.deletePrompt(original, in: right.mainContext)
        let removed = try publish(second, "remove-linked")
        XCTAssertEqual(Set(removed.keys), [key("prompt"), key("version"), key("variable"), key("tag")])
        let copy = try XCTUnwrap(left.mainContext.fetch(FetchDescriptor<Prompt>()).first { $0.id == twin })
        try Phase1Service.deletePrompt(copy, in: left.mainContext)
        let other = try publish(first, "remove-twin")
        XCTAssertEqual(other, [twinKey: .tombstone])
        try deliver(removed.filter { $0.key == key("prompt") }, "remove-linked", to: first)
        XCTAssertEqual(first.deferred[key("prompt")], .tombstone)
        XCTAssertFalse(first.isDeleted(key("prompt")))
        try deliver(other, "remove-twin", to: second)
        try deliver(removed.filter { $0.key != key("prompt") }, "remove-linked", to: first)

        for store in [first, second] {
            // Previously seen revisions, not a new server-authorized restore.
            try deliver(seed, "seed", to: store)
            try deliver(added, "twin", to: store)
            try deliver(rename, "rename", to: store)
            try store.capture()
            XCTAssertTrue(store.pending.isEmpty)
            XCTAssertTrue(store.conflicts.isEmpty)
            XCTAssertTrue(store.deferred.isEmpty)
            for name in [key("prompt"), twinKey, key("version"), key("variable")] {
                XCTAssertTrue(store.isDeleted(name))
            }
            let after = try await backup(store)
            XCTAssertEqual(after.library.prompts.map(\.id), [survivor])
            XCTAssertEqual(after.library.tags.first?.promptIDs, [survivor])
            XCTAssertEqual(after.library.smartCollections, before.library.smartCollections)
            XCTAssertEqual(after.library.categories, before.library.categories)
            XCTAssertTrue(after.library.versions.isEmpty)
            XCTAssertTrue(after.library.variableDefinitions.isEmpty)
        }
        XCTAssertEqual(try first.local(), try second.local())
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
