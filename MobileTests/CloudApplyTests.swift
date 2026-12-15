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
