import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

final class LibraryCompatibilityTests: XCTestCase {
    // Pin the Mac wire format independently of the current encoder, including Unix dates.
    private let macV2 = Data("""
    {
      "formatVersion": 2, "createdAt": 1700000300, "appVersion": "1.0",
      "categories": [{
        "id": "00000000-0000-4000-8000-000000000001", "name": "旅行写作",
        "systemImage": "map", "sortOrder": 0, "createdDate": 1700000000,
        "isBuiltIn": false, "iconKind": "emoji", "iconEmoji": "👩🏽‍💻"
      }],
      "prompts": [{
        "id": "00000000-0000-4000-8000-000000000002", "title": "行程",
        "category": "旅行写作", "content": "为{{姓名}}规划：{{城市[]}}。请提醒{{姓名}}。",
        "createdDate": 1700000010, "updatedDate": 1700000200, "isFavorite": true
      }, {
        "id": "00000000-0000-4000-8000-000000000003", "title": "清单",
        "category": "旅行写作", "content": "根据行程整理行李",
        "createdDate": 1700000020, "updatedDate": 1700000020, "isFavorite": false
      }],
      "versions": [{
        "id": "00000000-0000-4000-8000-000000000004",
        "promptID": "00000000-0000-4000-8000-000000000002",
        "title": "行程草稿", "category": "旅行写作", "content": "规划路线", "createdAt": 1700000100
      }],
      "tags": [{
        "id": "00000000-0000-4000-8000-000000000005", "name": "假期", "color": "purple",
        "promptIDs": ["00000000-0000-4000-8000-000000000002", "00000000-0000-4000-8000-000000000003"],
        "createdAt": 1700000030
      }],
      "smartCollections": [{
        "id": "00000000-0000-4000-8000-000000000006", "name": "最近行程",
        "query": "行程", "category": "旅行写作", "tagIDs": ["00000000-0000-4000-8000-000000000005"],
        "favoriteOnly": true, "updatedWithinDays": 7, "matchAll": true, "createdAt": 1700000040
      }],
      "variableDefinitions": [{
        "id": "00000000-0000-4000-8000-000000000007", "promptID": "00000000-0000-4000-8000-000000000002",
        "name": "姓名", "label": "旅客姓名", "defaultValue": "李明", "order": 0, "isRepeatable": false
      }, {
        "id": "00000000-0000-4000-8000-000000000008", "promptID": "00000000-0000-4000-8000-000000000002",
        "name": "城市", "label": "途经城市", "defaultValue": "杭州", "order": 1, "isRepeatable": true
      }]
    }
    """.utf8)

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
            SmartCollection.self, TemplateVariableDefinition.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    @MainActor
    func testMacV2RoundTripThroughSwiftData() throws {
        let original: PromptDockBackup = try BackupService.decode(macV2)
        XCTAssertEqual(original.createdAt, Date(timeIntervalSince1970: 1_700_000_300))
        let container = try makeContainer()
        let result = try BackupService.importBackup(
            original, mode: .replace, in: container.mainContext, createsSafetyBackup: false
        )
        XCTAssertNil(result.safetyBackupURL)
        XCTAssertEqual(result.promptCount, 2)
        XCTAssertEqual(result.categoryCount, 1)

        // Use a fresh context so unsaved changes cannot satisfy the round trip.
        let context = ModelContext(container)
        let exported = try BackupService.makeBackup(in: context)
        let restored = try BackupService.decode(BackupService.encode(exported))
        XCTAssertEqual(restored.formatVersion, 2)
        XCTAssertEqual(restored.categories, original.categories)
        XCTAssertEqual(restored.prompts, original.prompts)
        XCTAssertEqual(restored.versions, original.versions)
        XCTAssertEqual(restored.tags, original.tags)
        XCTAssertEqual(restored.smartCollections, original.smartCollections)
        XCTAssertEqual(restored.variableDefinitions, original.variableDefinitions)

        let collection = try XCTUnwrap(context.fetch(FetchDescriptor<SmartCollection>()).first)
        let tags = try context.fetch(FetchDescriptor<PromptTag>())
        let prompts = try context.fetch(FetchDescriptor<Prompt>())
        let matches = prompts.filter {
            Phase1Service.matches($0, collection: collection, tags: tags, now: original.createdAt)
        }
        XCTAssertEqual(matches.map(\.id), original.prompts.filter(\.isFavorite).map(\.id))
    }

    @MainActor
    func testInvalidReplacementsLeaveExistingLibraryIntact() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let existing = Prompt(title: "保留", category: "个人", content: "不要替换")
        context.insert(existing)
        try context.save()
        let before = try BackupService.makeBackup(in: context)
        let original = try BackupService.decode(macV2)
        var future = original
        future.formatVersion = 999
        XCTAssertThrowsError(try BackupService.importBackup(
            future, mode: .replace, in: context, createsSafetyBackup: false
        )) { error in
            guard case BackupError.unsupportedVersion(999) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        var invalid = original
        invalid.categories[0].iconEmoji = "📚📝"
        XCTAssertThrowsError(try BackupService.importBackup(
            invalid, mode: .replace, in: context, createsSafetyBackup: false
        )) { error in
            guard case BackupError.invalidEmoji("旅行写作") = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertFalse(context.hasChanges)
        let after = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertEqual(after.prompts, before.prompts)
        XCTAssertTrue(after.categories.isEmpty)
    }

    func testTemplateResolvesRepeatedNameAndCityList() throws {
        let backup = try BackupService.decode(macV2)
        let template = PromptTemplate(try XCTUnwrap(backup.prompts.first).content)
        XCTAssertEqual(template.variables, ["姓名", "城市"])
        XCTAssertEqual(template.repeatableVariables, ["城市"])
        let values = ["姓名": "李明"]
        let missing = template.unresolvedFields(values: values, repeatableValues: ["城市": ["杭州", " "]])
        XCTAssertEqual(missing.map(\.name), ["城市"])
        XCTAssertEqual(
            template.render(values: values, repeatableValues: ["城市": ["杭州", "上海"]]),
            "为李明规划：杭州、上海。请提醒李明。"
        )
    }

    @MainActor
    func testSearchRanksTitleBeforeFavoriteContentAndHonorsLimit() {
        let title = Prompt(title: "行程", category: "旅行写作", content: "安排路线")
        let body = Prompt(title: "清单", category: "旅行写作", content: "根据行程整理", isFavorite: true)
        let prompts = [body, title]
        let results = PromptSearchService.results(in: prompts, query: " 行程\n")
        XCTAssertEqual(results.map(\.id), [title.id, body.id])
        XCTAssertEqual(PromptSearchService.results(in: prompts, query: "行程", limit: 1).map(\.id), [title.id])
        let category = CategoryNameIdentity.trimmed(" 旅行写作 ")
        XCTAssertEqual(BuiltInCategoryPresentation.displayName(for: category), "旅行写作")
        XCTAssertEqual(PromptSearchService.results(in: prompts, query: category).map(\.id), [body.id, title.id])
    }
}
