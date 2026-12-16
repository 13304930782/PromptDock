#if DEBUG && (os(iOS) || PROMPTDOCK_CLOUD_DIRECT)
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class LegacyIntakeTests: XCTestCase {
    private let id = UUID()
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private var key: String { "prompt:" + id.uuidString }
    private var original: PromptDockBackup {
        PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "test",
            prompts: [.init(id: id, title: "Trip", category: "Travel", content: "Base",
                            createdDate: date, updatedDate: date, isFavorite: false)],
            categories: [.init(id: id, name: "Travel", systemImage: "map", sortOrder: 0,
                               createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)])
    }

    private func start(_ base: CloudLibrary?, _ evidence: SixStore.LegacyRead) throws -> SixStore {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        if let base {
            try SixApply.stage(LegacyProjection.project(base), in: context)
            try context.save()
        }
        let store = try SixStore(context, scope: "daily")
        try store.bootstrapDaily(baseline: base, pending: nil, candidate: nil, legacyRead: evidence)
        return store
    }

    func testCloudOnlyGraphRequiresEveryAbsenceAndSurvivesReopenWithoutReplay() throws {
        var added = original
        added.versions = [.init(id: id, promptID: id, title: "Draft", category: "Travel", content: "Draft", createdAt: date)]
        added.tags = [.init(id: id, name: "Holiday", color: .purple, promptIDs: [id], createdAt: date)]
        added.smartCollections = [.init(id: id, name: "Trips", query: "Trip", category: "Travel", tagIDs: [id],
                                        favoriteOnly: true, updatedWithinDays: 7, matchAll: true, createdAt: date)]
        added.variableDefinitions = [.init(id: id, promptID: id, name: "city", label: "City",
                                           defaultValue: "private", order: 0, isRepeatable: false)]
        let remote = CloudLibrary(library: added)
        let store = try start(nil, .found(remote))
        let plan = try store.legacyIntake(baseline: nil, evidence: .found(remote))
        XCTAssertEqual(plan.keys.count, 6)
        XCTAssertThrowsError(try store.legacyIntake(baseline: nil, evidence: .found(remote), confirming: plan,
                                                   missing: plan.keys.subtracting([key])))
        store.failBeforeCommit = true
        XCTAssertThrowsError(try store.legacyIntake(baseline: nil, evidence: .found(remote), confirming: plan, missing: plan.keys))
        XCTAssertTrue(try store.local().isEmpty)
        XCTAssertTrue(store.pending.isEmpty)
        store.failBeforeCommit = false
        try store.legacyIntake(baseline: nil, evidence: .found(remote), confirming: plan, missing: plan.keys)
        XCTAssertEqual(store.sendable, try LegacyProjection.project(remote))
        XCTAssertEqual(try BackupService.makeBackup(in: store.context).variableDefinitions.first?.defaultValue, "")
        XCTAssertThrowsError(try store.legacyIntake(baseline: nil, evidence: .found(remote), confirming: plan, missing: plan.keys))

        let reopened = try SixStore(ModelContext(store.context.container), scope: store.scope)
        let prompt = try XCTUnwrap(reopened.context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "Edited here"
        try reopened.context.save()
        _ = try reopened.reviewLegacy(baseline: nil, evidence: .found(remote))
        XCTAssertTrue(try reopened.legacyIntake(baseline: nil, evidence: .found(remote)).keys.isEmpty)
        XCTAssertEqual(prompt.content, "Edited here")
        XCTAssertNotNil(reopened.sendable[key])
        XCTAssertTrue(reopened.conflicts.isEmpty)
    }

    func testSeedCategoryCollisionDoesNotBlockAnIndependentPrompt() throws {
        var seed = original
        seed.prompts = []
        seed.categories[0].id = UUID()
        let base = CloudLibrary(library: seed)
        let evidence = SixStore.LegacyRead.found(CloudLibrary(library: original))
        let store = try start(base, evidence)
        let plan = try store.legacyIntake(baseline: base, evidence: evidence)
        XCTAssertEqual(plan.keys, [key])
        try store.legacyIntake(baseline: base, evidence: evidence, confirming: plan, missing: plan.keys)
        let saved = try BackupService.makeBackup(in: store.context)
        XCTAssertEqual(saved.prompts, original.prompts)
        XCTAssertEqual(saved.categories, seed.categories)
    }

    func testCleanEditOrExplicitDeletionButNotAnOmission() throws {
        let base = CloudLibrary(library: original)
        var edited = original
        edited.prompts[0].content = "Late"
        var removed = original
        removed.prompts = []
        let deleted = try CloudLibrary.merge(base: base, local: removed, remote: base)
        for remote in [CloudLibrary(library: edited), deleted] {
            let store = try start(base, .missing)
            _ = try store.reviewLegacy(baseline: base, evidence: .found(remote))
            let plan = try store.legacyIntake(baseline: base, evidence: .found(remote))
            XCTAssertEqual(plan.keys, [key])
            XCTAssertNil(store.sendable[key])
            try store.legacyIntake(baseline: base, evidence: .found(remote), confirming: plan, missing: plan.keys)
            XCTAssertEqual(store.sendable[key], try LegacyProjection.project(remote)[key])
            XCTAssertEqual(try BackupService.makeBackup(in: store.context).prompts, remote.library.prompts)
            XCTAssertEqual(store.archived[key], [try XCTUnwrap(LegacyProjection.project(base)[key])])
            _ = try store.reviewLegacy(baseline: base, evidence: .found(remote))
            XCTAssertTrue(try store.legacyIntake(baseline: base, evidence: .found(remote)).keys.isEmpty)
        }
        let omitted = SixStore.LegacyRead.found(CloudLibrary(library: removed))
        let store = try start(base, omitted)
        XCTAssertTrue(try store.legacyIntake(baseline: base, evidence: omitted).keys.isEmpty)
        XCTAssertEqual(try BackupService.makeBackup(in: store.context).prompts, original.prompts)
    }

    func testPendingReceiptNewEvidenceOrLocalEditCannotBeOverwritten() throws {
        let base = CloudLibrary(library: original)
        var edited = original
        edited.prompts[0].content = "Late"
        let evidence = SixStore.LegacyRead.found(CloudLibrary(library: edited))
        let store = try start(base, evidence)
        let plan = try store.legacyIntake(baseline: base, evidence: evidence)
        XCTAssertEqual(plan.keys, [key])
        XCTAssertTrue(try store.legacyIntake(baseline: base, evidence: evidence,
                                             pending: [id: original.prompts[0]]).keys.isEmpty)
        edited.prompts[0].content = "Another edit"
        XCTAssertThrowsError(try store.legacyIntake(baseline: base, evidence: .found(CloudLibrary(library: edited)),
                                                   confirming: plan, missing: plan.keys))
        let received = try start(base, evidence)
        try received.acknowledge(received.pending)
        XCTAssertTrue(try received.legacyIntake(baseline: base, evidence: evidence).keys.isEmpty)
        let prompt = try XCTUnwrap(store.context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "Local edit"
        try store.context.save()
        XCTAssertThrowsError(try store.legacyIntake(baseline: base, evidence: evidence, confirming: plan, missing: plan.keys))
        XCTAssertTrue(try store.legacyIntake(baseline: base, evidence: evidence).keys.isEmpty)
        XCTAssertEqual(prompt.content, "Local edit")
        XCTAssertNil(store.sendable[key])
    }
}
#endif
