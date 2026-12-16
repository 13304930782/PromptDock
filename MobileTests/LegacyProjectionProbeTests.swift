#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation
import SwiftData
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

    @MainActor private func dailyFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    @MainActor private func dailyDisk(_ folder: URL) throws -> ModelContainer {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
        let configuration = ModelConfiguration(schema: schema, url: folder.appendingPathComponent("daily.store"),
                                               cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    @MainActor func testDailyMigrationHoldsUnverifiedLegacyRowsWithoutBlockingIndependentEdits() throws {
        let original = CloudLibrary(library: fixture)
        var changed = fixture
        changed.prompts[0].content = "Late legacy write"
        for evidence in [SixStore.LegacyRead.missing, .found(CloudLibrary(library: changed))] {
            let disk = try dailyDisk(dailyFolder())
            let context = disk.mainContext
            try SixApply.stage(LegacyProjection.project(original), in: context)
            let new = Prompt(title: "New entry", category: "Travel", content: "Independent change")
            context.insert(new)
            try context.save()
            let store = try SixStore(context, scope: "daily")
            try store.bootstrapDaily(baseline: original, pending: nil, candidate: nil, legacyRead: evidence)
            let blocked = "prompt:" + id.uuidString
            XCTAssertNil(store.sendable[blocked])
            XCTAssertNotNil(store.conflicts[blocked])
            XCTAssertNotNil(store.sendable["prompt:" + new.id.uuidString])
            let saved = try context.fetch(FetchDescriptor<Prompt>())
            XCTAssertEqual(saved.count, 2)
            XCTAssertEqual(saved.first { $0.id == id }?.content, fixture.prompts[0].content)
            let before = store.pending
            try store.bootstrapDaily(baseline: original, pending: nil, candidate: nil, legacyRead: .found(original))
            XCTAssertEqual(store.pending, before)
            XCTAssertNil(store.sendable[blocked])
        }
    }

    @MainActor private func held(_ disk: ModelContainer, scope: String = "daily") throws -> SixStore {
        let original = CloudLibrary(library: fixture)
        try SixApply.stage(LegacyProjection.project(original), in: disk.mainContext)
        try disk.mainContext.save()
        let store = try SixStore(disk.mainContext, scope: scope)
        try store.bootstrapDaily(baseline: original, pending: nil, candidate: nil, legacyRead: .missing)
        return store
    }

    @MainActor func testMissingReviewIsRevisionBoundAndCanReleaseLinkedRowsOnce() throws {
        let disk = try dailyDisk(dailyFolder())
        let store = try held(disk)
        let base = CloudLibrary(library: fixture)
        let key = "prompt:" + id.uuidString
        let first = try store.reviewLegacy(baseline: base, evidence: .missing)
        XCTAssertEqual(first.count, 6)
        XCTAssertEqual(first.keys, Set(try LegacyProjection.project(base).keys))
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing), first)
        XCTAssertTrue(store.sendable.isEmpty)
        let prompt = try XCTUnwrap(disk.mainContext.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "Edited before approval"
        try disk.mainContext.save()
        XCTAssertThrowsError(try store.reviewLegacy(baseline: base, evidence: .missing, confirming: first))
        XCTAssertTrue(store.sendable.isEmpty)
        let updated = try store.reviewLegacy(baseline: base, evidence: .missing)
        XCTAssertNotEqual(updated, first)
        store.failBeforeCommit = true
        XCTAssertThrowsError(try store.reviewLegacy(baseline: base, evidence: .missing, confirming: updated))
        XCTAssertTrue(store.sendable.isEmpty)
        store.failBeforeCommit = false
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing, confirming: updated).count, 0)
        XCTAssertEqual(Set(store.sendable.keys), updated.keys)
        XCTAssertThrowsError(try store.reviewLegacy(baseline: base, evidence: .missing, confirming: updated))
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing).count, 0)
        prompt.content = "Changed again before upload"
        try disk.mainContext.save()
        try store.capture()
        XCTAssertNil(store.sendable[key])
        let changed = try store.reviewLegacy(baseline: base, evidence: .missing)
        XCTAssertEqual(changed.keys, [key])
        _ = try store.reviewLegacy(baseline: base, evidence: .missing, confirming: changed)
        let sent = store.sendable
        XCTAssertFalse(store.acknowledged(sent))
        try store.acknowledge(sent)
        XCTAssertTrue(store.acknowledged(sent))
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing).count, 0)
    }

    @MainActor func testLegacyApprovalCannotCrossAccountRestartOrChangedEvidence() throws {
        let folder = try dailyFolder()
        let base = CloudLibrary(library: fixture)
        let first: SixStore.Review
        do {
            let disk = try dailyDisk(folder)
            let store = try held(disk)
            first = try store.reviewLegacy(baseline: base, evidence: .missing)
        }
        let disk = try dailyDisk(folder)
        XCTAssertThrowsError(try SixStore(disk.mainContext, scope: "other"))
        let store = try SixStore(disk.mainContext, scope: "daily")
        XCTAssertThrowsError(try store.reviewLegacy(baseline: base, evidence: .missing, confirming: first))
        let preview = try store.reviewLegacy(baseline: base, evidence: .missing)
        let separate = try dailyDisk(dailyFolder())
        let other = try held(separate, scope: "other")
        XCTAssertThrowsError(try other.reviewLegacy(baseline: base, evidence: .missing, confirming: preview))
        XCTAssertThrowsError(try store.reviewLegacy(baseline: base, evidence: .found(base), confirming: preview))
        XCTAssertTrue(store.sendable.isEmpty)
        XCTAssertTrue(other.sendable.isEmpty)
        let prompt = try XCTUnwrap(disk.mainContext.fetch(FetchDescriptor<Prompt>()).first)
        prompt.title = "Only local changed"
        try disk.mainContext.save()
        let result = try store.reviewLegacy(baseline: base, evidence: .found(base))
        XCTAssertEqual(result.conflicts, 0)
        XCTAssertEqual(store.sendable.count, 6)
        XCTAssertNotEqual(store.sendable, try LegacyProjection.project(base))
    }

    @MainActor func testDailyEvidenceIsIndependentOfLegacyGates() throws {
        let disk = try dailyDisk(dailyFolder())
        let store = try held(disk)
        let base = CloudLibrary(library: fixture)
        let preview = try store.reviewLegacy(baseline: base, evidence: .missing)
        let key = "prompt:" + id.uuidString
        let matched = try LegacyProjection.project(base).filter { $0.key != key }
        try store.receive(matched)
        XCTAssertThrowsError(try store.reviewLegacy(baseline: base, evidence: .missing, confirming: preview))
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing).keys, [key])
        XCTAssertTrue(store.acknowledged(matched))
        try store.receive([key: .tombstone])
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing).count, 0)
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .found(base)).deleted, 1)
        XCTAssertEqual(store.conflicts[key], [.tombstone])
        XCTAssertNil(store.sendable[key])
        XCTAssertEqual(try BackupService.makeBackup(in: disk.mainContext).prompts, fixture.prompts)
    }

    @MainActor func testLateLegacyEditOmissionAndDeletionCannotResurrectOrOverwrite() throws {
        let disk = try dailyDisk(dailyFolder())
        let store = try held(disk)
        let base = CloudLibrary(library: fixture)
        let key = "prompt:" + id.uuidString
        _ = try store.reviewLegacy(baseline: base, evidence: .found(base))
        var late = fixture
        late.prompts[0].title = "Late edit"
        var added = fixture.prompts[0]
        added.id = UUID()
        late.prompts.append(added)
        let remote = CloudLibrary(library: late)
        let report = try store.reviewLegacy(baseline: base, evidence: .found(remote))
        XCTAssertEqual(report.conflicts, 2)
        XCTAssertNil(store.sendable[key])
        XCTAssertEqual(store.conflicts[key], [try XCTUnwrap(LegacyProjection.project(remote)[key])])
        XCTAssertEqual(try BackupService.makeBackup(in: disk.mainContext).prompts, fixture.prompts)
        let empty = Backup(formatVersion: 2, createdAt: fixture.createdAt, appVersion: "probe",
                           prompts: [], categories: [])
        _ = try store.reviewLegacy(baseline: base, evidence: .found(CloudLibrary(library: empty)))
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing).count, 0)
        let deleted = try CloudLibrary.merge(base: base, local: empty, remote: base)
        let deletion = try store.reviewLegacy(baseline: base, evidence: .found(deleted))
        XCTAssertGreaterThan(deletion.deleted, 0)
        _ = try store.reviewLegacy(baseline: base, evidence: .found(base))
        XCTAssertTrue(store.conflicts[key]?.contains(.tombstone) == true)
        XCTAssertTrue(store.sendable.isEmpty)
        XCTAssertEqual(try store.reviewLegacy(baseline: base, evidence: .missing).count, 0)
    }

    @MainActor func testLegacyEditAgainstLocalDeleteRemainsHeldAfterRestart() throws {
        let folder = try dailyFolder()
        let base = CloudLibrary(library: fixture)
        let key = "version:" + id.uuidString
        var late = fixture
        late.versions[0].title = "Late version edit"
        let changed = CloudLibrary(library: late)
        do {
            let disk = try dailyDisk(folder)
            let store = try held(disk)
            let version = try XCTUnwrap(disk.mainContext.fetch(FetchDescriptor<PromptVersion>()).first)
            disk.mainContext.delete(version)
            try disk.mainContext.save()
            try store.capture()
            XCTAssertNil(store.sendable[key])
            _ = try store.reviewLegacy(baseline: base, evidence: .found(changed))
            XCTAssertEqual(store.pending[key], .tombstone)
            XCTAssertNil(store.sendable[key])
        }
        let disk = try dailyDisk(folder)
        let store = try SixStore(disk.mainContext, scope: "daily")
        let report = try store.reviewLegacy(baseline: base, evidence: .missing)
        XCTAssertFalse(report.keys.contains(key))
        XCTAssertTrue(store.conflicts[key]?.contains(try XCTUnwrap(LegacyProjection.project(changed)[key])) == true)
        XCTAssertTrue(store.isDeleted(key))
        XCTAssertNil(store.sendable[key])
    }

    @MainActor func testDailyBootstrapUsesLocalRowsAndCapturesCommittedDeleteAcrossRestart() throws {
        let folder = try dailyFolder()
        let original = CloudLibrary(library: fixture)
        let rows = try LegacyProjection.project(original)
        let key = "version:" + id.uuidString
        do {
            let disk = try dailyDisk(folder)
            let context = disk.mainContext
            try SixApply.stage(rows, in: context)
            try SixApply.restoreDefaults([id: "device-only"], in: context)
            try context.save()
            let store = try SixStore(context, scope: "daily")
            store.failBeforeCommit = true
            XCTAssertThrowsError(try store.bootstrapDaily(baseline: original, pending: nil, candidate: nil))
            XCTAssertTrue(store.pending.isEmpty)
            store.failBeforeCommit = false
            try store.bootstrapDaily(baseline: original, pending: nil, candidate: nil)
            XCTAssertEqual(store.sendable, rows)
            XCTAssertEqual(try BackupService.makeBackup(in: context).variableDefinitions.first?.defaultValue, "device-only")
            try store.acknowledge(rows)
            let version = try XCTUnwrap(context.fetch(FetchDescriptor<PromptVersion>()).first)
            context.delete(version)
            XCTAssertThrowsError(try store.capture())
            XCTAssertTrue(store.pending.isEmpty)
            try context.save()
        }
        let disk = try dailyDisk(folder)
        let store = try SixStore(disk.mainContext, scope: "daily")
        try store.bootstrapDaily(baseline: original, pending: nil, candidate: original)
        XCTAssertEqual(store.sendable, [key: .tombstone])
        XCTAssertEqual(store.archived[key], [try XCTUnwrap(rows[key])])
        try store.acknowledge(store.sendable)
        try store.bootstrapDaily(baseline: original, pending: nil, candidate: original)
        XCTAssertTrue(store.pending.isEmpty)
        try store.receive([key: try XCTUnwrap(rows[key])])
        XCTAssertTrue(store.isDeleted(key))
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<PromptVersion>()), 0)
    }

    @MainActor func testAcknowledgedAEchoDoesNotConflictWithPendingB() throws {
        let folder = try dailyFolder()
        let key = "prompt:" + id.uuidString
        let fields = Data("version-A".utf8)
        let a = try LegacyProjection.project(CloudLibrary(library: fixture))
        let b: LegacyProjection.Records
        do {
            let disk = try dailyDisk(folder)
            let context = disk.mainContext
            try SixApply.stage(a, in: context)
            try context.save()
            let store = try SixStore(context, scope: "daily")
            XCTAssertFalse(store.isBootstrapped)
            try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            XCTAssertEqual(store.sendable, a)
            let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
            prompt.content = "B"
            try context.save()
            try store.capture()
            store.failBeforeCommit = true
            XCTAssertThrowsError(try store.acknowledge(a, fields: [key: fields]))
            XCTAssertNil(store.systemFields(key))
            store.failBeforeCommit = false
            try store.acknowledge(a, fields: [key: fields])
            b = store.sendable
            XCTAssertEqual(Array(b.keys), [key])
            XCTAssertNotEqual(a[key], b[key])
        }
        let disk = try dailyDisk(folder)
        let store = try SixStore(disk.mainContext, scope: "daily")
        XCTAssertTrue(store.isBootstrapped)
        XCTAssertEqual(store.systemFields(key), fields)
        try store.receive(a, fields: [key: fields])
        XCTAssertTrue(store.conflicts.isEmpty)
        XCTAssertEqual(store.sendable, b)
        XCTAssertEqual(try BackupService.makeBackup(in: disk.mainContext).prompts.first?.content, "B")
    }

    @MainActor func testDeferredOrphanDoesNotBlockIndependentPromptEditAndFieldsCommitTogether() throws {
        let folder = try dailyFolder()
        let key = "prompt:" + id.uuidString
        var orphan = fixture.versions[0]
        orphan.id = UUID()
        orphan.promptID = UUID()
        let orphanKey = "version:" + orphan.id.uuidString
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let held: LegacyProjection.Records = [orphanKey: .live(try encoder.encode(orphan))]
        var edited = fixture.prompts[0]
        edited.content = "New body"
        edited.isFavorite.toggle()
        let update = try LegacyProjection.projectPending([id: edited])
        let fields = Data("prompt-fields".utf8)
        let orphanFields = Data("orphan-fields".utf8)
        do {
            let disk = try dailyDisk(folder)
            let context = disk.mainContext
            let store = try SixStore(context, scope: "daily")
            try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
            try store.receive(LegacyProjection.project(CloudLibrary(library: fixture)))
            try store.receive(held, fields: [orphanKey: orphanFields])
            XCTAssertEqual(store.deferred, held)
            store.failBeforeCommit = true
            XCTAssertThrowsError(try store.receive(update, fields: [key: fields]))
            XCTAssertNil(store.systemFields(key))
            XCTAssertEqual(try BackupService.makeBackup(in: context).prompts, fixture.prompts)
            store.failBeforeCommit = false
            try store.receive(update, fields: [key: fields])
        }
        let disk = try dailyDisk(folder)
        let store = try SixStore(disk.mainContext, scope: "daily")
        XCTAssertEqual(store.systemFields(orphanKey), orphanFields)
        XCTAssertEqual(store.systemFields(key), fields)
        XCTAssertEqual(store.deferred, held)
        XCTAssertEqual(try BackupService.makeBackup(in: disk.mainContext).prompts, [edited])
        try store.capture()
        XCTAssertTrue(store.pending.isEmpty)
    }

    @MainActor func testDailyEmptyStoreDoesNotDeleteOrReinstallLegacyRows() throws {
        let disk = try dailyDisk(dailyFolder())
        let store = try SixStore(disk.mainContext, scope: "daily")
        let original = CloudLibrary(library: fixture)
        var pending = fixture.prompts[0]
        pending.title = "Unconfirmed"
        XCTAssertThrowsError(try store.bootstrapDaily(baseline: original, pending: [UUID(): pending], candidate: nil))
        try store.bootstrapDaily(baseline: original, pending: [id: pending], candidate: original)
        XCTAssertTrue(store.pending.isEmpty)
        XCTAssertEqual(store.conflicts["prompt:" + id.uuidString]?.count, 2)
        try store.receive(LegacyProjection.project(original))
        XCTAssertEqual(try disk.mainContext.fetchCount(FetchDescriptor<Prompt>()), 0)
        XCTAssertTrue(store.pending.isEmpty)
    }

    @MainActor func testDailyExplicitTombstonesBlockStaleLivesWithoutDeletingLocalData() throws {
        let original = CloudLibrary(library: fixture)
        let empty = Backup(formatVersion: 2, createdAt: fixture.createdAt, appVersion: "probe",
                           prompts: [], categories: [])
        let deleted = try CloudLibrary.merge(base: original, local: empty, remote: original)
        let disk = try dailyDisk(dailyFolder())
        let context = disk.mainContext
        try SixApply.stage(LegacyProjection.project(original), in: context)
        try context.save()
        let store = try SixStore(context, scope: "daily")
        try store.bootstrapDaily(baseline: deleted, pending: [id: fixture.prompts[0]], candidate: original)
        try store.capture()
        XCTAssertTrue(store.sendable.isEmpty)
        XCTAssertEqual(store.conflicts.count, 6)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 1)

        let other = try dailyDisk(dailyFolder())
        let clean = try SixStore(other.mainContext, scope: "daily")
        try clean.bootstrapDaily(baseline: original, pending: nil, candidate: deleted)
        XCTAssertEqual(clean.sendable, try LegacyProjection.project(deleted))
    }

    @MainActor func testDailyRejectsMassRemovalAndCopiedJournal() throws {
        let disk = try dailyDisk(dailyFolder())
        let context = disk.mainContext
        let rows = try LegacyProjection.project(CloudLibrary(library: fixture))
        try SixApply.stage(rows, in: context)
        try context.save()
        let store = try SixStore(context, scope: "daily")
        try store.bootstrapDaily(baseline: nil, pending: nil, candidate: nil)
        try store.acknowledge(rows)
        // A failed full projection (dangling links) cannot manufacture deletions.
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        context.delete(prompt)
        try context.save()
        XCTAssertThrowsError(try store.capture())
        XCTAssertTrue(store.pending.isEmpty)
        try SixApply.stage(rows.mapValues { _ in .tombstone }, in: context)
        try context.save()
        XCTAssertThrowsError(try store.capture())
        XCTAssertTrue(store.pending.isEmpty)

        let other = try dailyDisk(dailyFolder())
        let payload = try XCTUnwrap(context.fetch(FetchDescriptor<ProbeJournal>()).first?.payload)
        other.mainContext.insert(ProbeJournal(payload: payload))
        try other.mainContext.save()
        XCTAssertThrowsError(try SixStore(other.mainContext, scope: "daily").capture())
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
