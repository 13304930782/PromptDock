import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

final class CloudApplyTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
            SmartCollection.self, TemplateVariableDefinition.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func library() -> PromptDockBackup {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let prompt = UUID(), tag = UUID()
        return PromptDockBackup(
            formatVersion: 2, createdAt: date, appVersion: "test",
            prompts: [.init(id: prompt, title: "Title", category: "Work", content: "Draft {{name}}",
                            createdDate: date, updatedDate: date, isFavorite: false)],
            categories: [.init(id: UUID(), name: "Work", systemImage: "folder", sortOrder: 0, createdDate: date,
                               isBuiltIn: false, iconKind: .emoji, iconEmoji: "📁", iconImageData: nil)],
            versions: [.init(id: UUID(), promptID: prompt, title: "Old", category: "Removed", content: "First", createdAt: date)],
            tags: [.init(id: tag, name: "Home", color: .red, promptIDs: [prompt], createdAt: date)],
            smartCollections: [.init(id: UUID(), name: "Recent", query: "Draft", category: "Work", tagIDs: [tag],
                                     favoriteOnly: false, updatedWithinDays: 3, matchAll: true, createdAt: date)],
            variableDefinitions: [.init(id: UUID(), promptID: prompt, name: "name", label: "Name",
                                        defaultValue: "A", order: 0, isRepeatable: false)]
        )
    }

    @MainActor
    private func assertStored(_ expected: PromptDockBackup, in container: ModelContainer) throws {
        let stored = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertEqual(stored.prompts, expected.prompts)
        XCTAssertEqual(stored.categories, expected.categories)
        XCTAssertEqual(stored.versions, expected.versions)
        XCTAssertEqual(stored.tags, expected.tags)
        XCTAssertEqual(stored.smartCollections, expected.smartCollections)
        XCTAssertEqual(stored.variableDefinitions, expected.variableDefinitions)
    }

    @MainActor
    func testOrdinaryActionsKeepSharedRowsAndRoundTripAfterReopening() async throws {
        for action in ["remove", "rename", "deleteCategory"] {
            let db = try makeContainer()
            let context = db.mainContext
            var original = library()
            var other = original.prompts[0]
            other.id = UUID()
            other.isFavorite = true
            original.prompts.append(other)
            original.tags[0].promptIDs.append(other.id)
            var history = original.versions[0]
            history.id = UUID()
            history.promptID = other.id
            original.versions.append(history)
            try CloudApply.apply(original, to: context)
            let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first { $0.id != other.id })
            let category = try XCTUnwrap(context.fetch(FetchDescriptor<PromptCategory>()).first)
            switch action {
            case "remove":
                try Phase1Service.deletePrompt(prompt, in: context)
            case "rename":
                _ = try CategoryService.renameCategory(category, to: "Class", prompts: [], in: context)
            default:
                XCTAssertThrowsError(try CategoryService.deleteCategory(category, in: context)) { error in
                    guard case CategoryValidationError.usedByCollection(let name) = error else {
                        return XCTFail("Expected collection protection")
                    }
                    XCTAssertEqual(name, "Recent")
                }
                XCTAssertFalse(context.hasChanges)
                let destination = try CategoryService.createCategory(named: "Notes", in: context)
                let rule = try XCTUnwrap(context.fetch(FetchDescriptor<SmartCollection>()).first)
                rule.category = destination.name
                try context.save()
                _ = try CategoryService.deleteCategory(category, categories: [category], prompts: [], in: context)
            }
            let saved = try BackupService.makeBackup(in: ModelContext(db))
            XCTAssertEqual(saved.tags.map(\.id), original.tags.map(\.id))
            XCTAssertTrue(saved.prompts.contains { $0.id == other.id && $0.isFavorite })
            XCTAssertTrue(saved.versions.contains(history))
            if action == "remove" {
                XCTAssertEqual(saved.prompts, [other])
                XCTAssertEqual(saved.tags[0].promptIDs, [other.id])
                XCTAssertEqual(saved.versions, [history])
                XCTAssertTrue(saved.variableDefinitions.isEmpty)
            } else {
                XCTAssertEqual(saved.prompts.count, 2)
                XCTAssertEqual(saved.smartCollections.count, 1)
                var expectedRule = original.smartCollections[0]
                expectedRule.category = action == "rename" ? "Class" : "Notes"
                XCTAssertEqual(saved.smartCollections, [expectedRule])
                XCTAssertTrue(saved.prompts.allSatisfy { $0.category == saved.categories.first?.name })
                XCTAssertEqual(saved.variableDefinitions, original.variableDefinitions)
            }
            let cloud = CloudLibrary(library: saved)
            let plan = try BackupTree.plan(cloud)
            let rebuilt = try await BackupTree.load(plan.root) { keys in
                Dictionary(uniqueKeysWithValues: keys.map { ($0, plan.blocks[$0]!) })
            }
            let full = try JSONDecoder().decode(CloudLibrary.self, from: JSONEncoder().encode(cloud))
            XCTAssertEqual(rebuilt, full)
            let target = try makeContainer()
            try CloudApply.apply(try full.materialized(over: saved), to: target.mainContext)
            let reread = try BackupService.makeBackup(in: ModelContext(target))
            XCTAssertTrue(cloud.sameContent(as: CloudLibrary(library: reread)))
            XCTAssertEqual(saved.variableDefinitions, reread.variableDefinitions)
        }
    }

    @MainActor
    func testSharedTagGuardKeepsRulesAndAllowsExplicitReassignment() throws {
        let db = try makeContainer(), context = db.mainContext
        let source = library()
        try CloudApply.apply(source, to: context)
        let tag = try XCTUnwrap(context.fetch(FetchDescriptor<PromptTag>()).first)
        let rule = try XCTUnwrap(context.fetch(FetchDescriptor<SmartCollection>()).first)
        XCTAssertTrue(try XCTUnwrap(tag.deleteIfUnused(in: context)).contains(rule.name))
        XCTAssertEqual(try BackupService.makeBackup(in: ModelContext(db)).smartCollections, source.smartCollections)
        rule.tagIDs = []
        XCTAssertNotNil(tag.deleteIfUnused(in: context))
        XCTAssertTrue(context.hasChanges)
        try context.save()
        XCTAssertNil(tag.deleteIfUnused(in: context))
        let result = try BackupService.makeBackup(in: ModelContext(db))
        XCTAssertTrue(result.tags.isEmpty)
        XCTAssertEqual(result.prompts, source.prompts)
        XCTAssertNoThrow(try BackupTree.plan(CloudLibrary(library: result)))
    }

    @MainActor
    func testSequentialDeletesRemoveAllChildrenAndMembershipsOnlyOnce() throws {
        let db = try makeContainer(), context = db.mainContext
        try CloudApply.apply(library(), to: context)
        let first = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        let second = Prompt(title: "Other", category: "Work", content: "Other")
        let standalone = Prompt(title: "Empty", category: "Work", content: "Empty")
        context.insert(second)
        context.insert(standalone)
        let secondID = second.id
        for index in 1...2 {
            context.insert(PromptVersion(promptID: first.id, title: "Old", category: "Work", content: "Draft \(index)"))
            context.insert(TemplateVariableDefinition(promptID: first.id, name: "field\(index)", order: index))
            context.insert(PromptTag(name: "Extra \(index)", promptIDs: [first.id, secondID, first.id]))
        }
        try context.save()
        try Phase1Service.deletePrompt(first, in: context)
        XCTAssertThrowsError(try Phase1Service.deletePrompt(first, in: context))
        let after = ModelContext(db)
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<PromptVersion>()), 0)
        XCTAssertEqual(try after.fetchCount(FetchDescriptor<TemplateVariableDefinition>()), 0)
        let tags = try after.fetch(FetchDescriptor<PromptTag>())
        XCTAssertEqual(tags.count, 3)
        XCTAssertEqual(tags.filter { $0.promptIDs == [secondID] }.count, 2)
        XCTAssertEqual(tags.filter { $0.promptIDs.isEmpty }.count, 1)
        try Phase1Service.deletePrompt(standalone, in: context)
        try Phase1Service.deletePrompt(second, in: context)
        let saved = try BackupService.makeBackup(in: ModelContext(db))
        XCTAssertTrue(saved.prompts.isEmpty)
        XCTAssertEqual(saved.tags.count, 3)
        XCTAssertTrue(saved.tags.allSatisfy { $0.promptIDs.isEmpty })
        XCTAssertEqual(saved.categories.count, 1)
    }

    @MainActor
    func testRenameBackDeleteAndRecreateDoesNotRetargetHistoryOrRules() throws {
        let db = try makeContainer(), context = db.mainContext
        var original = library()
        original.versions[0].category = "Work"
        original.smartCollections[0].category = " wÓrk "
        try CloudApply.apply(original, to: context)
        let category = try XCTUnwrap(context.fetch(FetchDescriptor<PromptCategory>()).first)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        let version = try XCTUnwrap(context.fetch(FetchDescriptor<PromptVersion>()).first)
        let rule = try XCTUnwrap(context.fetch(FetchDescriptor<SmartCollection>()).first)
        for name in ["First", "Second", "Work"] {
            try CategoryService.renameCategory(category, to: name, in: context)
            XCTAssertEqual(prompt.category, name)
            XCTAssertEqual(rule.category, name)
            XCTAssertEqual(version.category, "Work")
        }
        XCTAssertThrowsError(try CategoryService.deleteCategory(category, in: context))
        let next = try CategoryService.createCategory(named: "Next", in: context)
        rule.category = next.name
        try context.save()
        try CategoryService.deleteCategory(category, in: context)
        try Phase1Service.restore(version, to: prompt, in: context)
        XCTAssertEqual(prompt.category, "Next")
        XCTAssertEqual(prompt.content, version.content)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PromptCategory>()), 1)
        let replacement = try CategoryService.createCategory(named: "Work", in: context)
        XCTAssertNotEqual(replacement.id, original.categories[0].id)
        XCTAssertThrowsError(try CategoryService.deleteCategory(category, in: context))
        try Phase1Service.restore(version, to: prompt, in: context)
        let saved = try BackupService.makeBackup(in: ModelContext(db))
        XCTAssertEqual(saved.prompts.first?.category, "Next")
        XCTAssertEqual(saved.smartCollections.first?.category, "Next")
        XCTAssertTrue(saved.versions.contains(original.versions[0]))
        XCTAssertEqual(saved.categories.count, 2)
    }

    @MainActor
    func testRestoreDoesNotSeedAnEmptyCatalogOrRewriteADanglingCurrentLink() throws {
        let db = try makeContainer(), context = db.mainContext
        let prompt = Prompt(title: "Now", category: "Coding", content: "Current")
        let version = PromptVersion(promptID: prompt.id, title: "Before", category: "Old", content: "Previous")
        context.insert(prompt)
        context.insert(version)
        try context.save()
        XCTAssertThrowsError(try Phase1Service.restore(version, to: prompt, in: context))
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(prompt.content, "Current")
        XCTAssertEqual(try ModelContext(db).fetchCount(FetchDescriptor<PromptCategory>()), 0)
        XCTAssertEqual(try ModelContext(db).fetchCount(FetchDescriptor<PromptVersion>()), 1)
    }

    @MainActor
    func testAmbiguousNamesAndTiedDestinationFailBeforeMutation() throws {
        let db = try makeContainer(), context = db.mainContext
        var initial = library()
        initial.smartCollections = []
        try CloudApply.apply(initial, to: context)
        let category = try XCTUnwrap(context.fetch(FetchDescriptor<PromptCategory>()).first)
        let duplicate = PromptCategory(name: " wÓrk ", sortOrder: 1)
        context.insert(duplicate)
        try context.save()
        XCTAssertThrowsError(try CategoryService.renameCategory(category, to: "New", in: context))
        XCTAssertThrowsError(try CategoryService.deleteCategory(category, in: context))
        XCTAssertFalse(context.hasChanges)
        duplicate.name = "One"
        context.insert(PromptCategory(name: "Two", sortOrder: 1, createdDate: duplicate.createdDate))
        try context.save()
        XCTAssertThrowsError(try CategoryService.renameCategory(category, to: " ONE ", in: context))
        XCTAssertThrowsError(try CategoryService.deleteCategory(category, in: context))
        XCTAssertFalse(context.hasChanges)
        let saved = try BackupService.makeBackup(in: ModelContext(db))
        XCTAssertEqual(saved.prompts, initial.prompts)
        XCTAssertEqual(saved.categories.count, 3)
    }

    @MainActor
    func testDirtyAndStaleContextsCannotPublishOrDiscardChanges() throws {
        let db = try makeContainer(), context = db.mainContext
        var initial = library()
        initial.smartCollections = []
        try CloudApply.apply(initial, to: context)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        let category = try XCTUnwrap(context.fetch(FetchDescriptor<PromptCategory>()).first)
        let version = try XCTUnwrap(context.fetch(FetchDescriptor<PromptVersion>()).first)
        let tag = try XCTUnwrap(context.fetch(FetchDescriptor<PromptTag>()).first)
        tag.name = "Draft"
        XCTAssertThrowsError(try Phase1Service.deletePrompt(prompt, in: context))
        XCTAssertThrowsError(try Phase1Service.restore(version, to: prompt, in: context))
        XCTAssertThrowsError(try CategoryService.renameCategory(category, to: "Other", in: context))
        XCTAssertThrowsError(try CategoryService.deleteCategory(category, in: context))
        XCTAssertTrue(context.hasChanges)
        XCTAssertEqual(tag.name, "Draft")
        try assertStored(initial, in: db)
        context.rollback()
        let writer = ModelContext(db)
        let live = try XCTUnwrap(writer.fetch(FetchDescriptor<Prompt>()).first)
        try Phase1Service.deletePrompt(live, in: writer)
        XCTAssertThrowsError(try Phase1Service.deletePrompt(prompt, in: context))
        XCTAssertThrowsError(try Phase1Service.restore(version, to: prompt, in: context))
        XCTAssertEqual(try ModelContext(db).fetchCount(FetchDescriptor<Prompt>()), 0)
    }

    @MainActor
    func testDeletionRejectsForeignObjectAndLeavesBothStoresIntact() throws {
        let a = try makeContainer(), b = try makeContainer(), initial = library()
        try CloudApply.apply(initial, to: a.mainContext)
        try CloudApply.apply(initial, to: b.mainContext)
        let wrong = try XCTUnwrap(a.mainContext.fetch(FetchDescriptor<Prompt>()).first)
        XCTAssertThrowsError(try Phase1Service.deletePrompt(wrong, in: b.mainContext))
        try assertStored(initial, in: a)
        try assertStored(initial, in: b)
    }

    @MainActor
    func testReconcilesAllTablesInPlaceAndDeletesMissingRows() throws {
        let container = try makeContainer()
        let context = container.mainContext
        var desired = library()
        try CloudApply.apply(desired, to: context)
        try assertStored(desired, in: container)

        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        let category = try XCTUnwrap(context.fetch(FetchDescriptor<PromptCategory>()).first)
        let version = try XCTUnwrap(context.fetch(FetchDescriptor<PromptVersion>()).first)
        let tag = try XCTUnwrap(context.fetch(FetchDescriptor<PromptTag>()).first)
        let collection = try XCTUnwrap(context.fetch(FetchDescriptor<SmartCollection>()).first)
        let variable = try XCTUnwrap(context.fetch(FetchDescriptor<TemplateVariableDefinition>()).first)
        let date = desired.createdAt.addingTimeInterval(60)
        desired.categories[0] = .init(id: category.id, name: "Writing", systemImage: "pencil", sortOrder: 4,
                                      createdDate: date, isBuiltIn: true, iconKind: .sfSymbol, iconEmoji: nil, iconImageData: nil)
        desired.prompts[0] = .init(id: prompt.id, title: "New", category: "Writing", content: "Updated",
                                   createdDate: date, updatedDate: date, isFavorite: true)
        let second = UUID()
        desired.prompts.append(.init(id: second, title: "Other", category: "Writing", content: "{{city[]}}",
                                     createdDate: date.addingTimeInterval(1), updatedDate: date.addingTimeInterval(1), isFavorite: false))
        desired.versions[0] = .init(id: version.id, promptID: second, title: "Earlier", category: "Past", content: "Before", createdAt: date)
        desired.tags[0] = .init(id: tag.id, name: "Travel", color: .blue, promptIDs: [second, prompt.id], createdAt: date)
        desired.smartCollections[0] = .init(id: collection.id, name: "Stars", query: "", category: nil, tagIDs: [],
                                            favoriteOnly: true, updatedWithinDays: nil, matchAll: false, createdAt: date)
        desired.variableDefinitions[0] = .init(id: variable.id, promptID: second, name: "city", label: "City",
                                               defaultValue: "Paris", order: 5, isRepeatable: true)
        try CloudApply.apply(desired, to: context)
        try assertStored(desired, in: container)
        try CloudApply.apply(desired, to: context)
        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Prompt>()).contains { $0 === prompt })
        XCTAssertTrue(try context.fetch(FetchDescriptor<PromptCategory>()).first === category)
        XCTAssertTrue(try context.fetch(FetchDescriptor<PromptVersion>()).first === version)
        XCTAssertTrue(try context.fetch(FetchDescriptor<PromptTag>()).first === tag)
        XCTAssertTrue(try context.fetch(FetchDescriptor<SmartCollection>()).first === collection)
        XCTAssertTrue(try context.fetch(FetchDescriptor<TemplateVariableDefinition>()).first === variable)

        let empty = PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "test", prompts: [], categories: [])
        try CloudApply.apply(empty, to: context)
        try assertStored(empty, in: container)
    }

    @MainActor
    func testInvalidSnapshotsCannotPartiallyReplaceStoredLibrary() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let original = library()
        try CloudApply.apply(original, to: context)
        let corruptions: [(inout PromptDockBackup) -> Void] = [
            { $0.formatVersion = 999 },
            { $0.prompts.append(original.prompts[0]) },
            { $0.prompts[0].category = "Missing" },
            { $0.versions[0].promptID = UUID() },
            { $0.tags[0].promptIDs.append(UUID()) },
            { $0.tags[0].promptIDs.append(original.prompts[0].id) },
            { $0.smartCollections[0].tagIDs.append(UUID()) },
            { $0.smartCollections[0].tagIDs.append(original.tags[0].id) },
            { $0.smartCollections[0].category = "Missing" },
            { $0.variableDefinitions[0].promptID = UUID() },
            { $0.variableDefinitions[0].name = " " },
            { $0.variableDefinitions.append(original.variableDefinitions[0]); $0.variableDefinitions[1].id = UUID() }
        ]
        for corrupt in corruptions {
            var invalid = original
            invalid.prompts[0].title = "Not committed"
            corrupt(&invalid)
            XCTAssertThrowsError(try CloudApply.apply(invalid, to: context))
            XCTAssertFalse(context.hasChanges)
            try assertStored(original, in: container)
        }
    }
}
