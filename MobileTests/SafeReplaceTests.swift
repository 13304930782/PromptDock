import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class SafeReplaceTests: XCTestCase {
    private func seededStore() throws -> ModelContainer {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let prompt = Prompt(title: "Old", category: "Work", content: "Hello {{name}}")
        let tag = PromptTag(name: "Greeting", promptIDs: [prompt.id])
        context.insert(prompt)
        context.insert(PromptCategory(name: prompt.category, sortOrder: 0))
        context.insert(tag)
        context.insert(SmartCollection(name: "Saved", tagIDs: [tag.id]))
        context.insert(PromptVersion(promptID: prompt.id, title: "Draft", category: prompt.category, content: "Hi"))
        context.insert(TemplateVariableDefinition(promptID: prompt.id, name: "name", defaultValue: "Private"))
        try context.save()
        return container
    }

    private var incoming: PromptDockBackup {
        PromptDockBackup(formatVersion: 2, createdAt: .now, appVersion: "test",
            prompts: [.init(id: UUID(), title: "New", category: "Travel", content: "Plan a trip",
                            createdDate: .now, updatedDate: .now, isFavorite: false)],
            categories: [.init(id: UUID(), name: "Travel", systemImage: "map", sortOrder: 0,
                               createdDate: .now, isBuiltIn: false, iconKind: .sfSymbol)])
    }

    private func assertLibrary(_ expected: PromptDockBackup, in context: ModelContext) throws {
        var actual = try BackupService.makeBackup(in: context)
        actual.createdAt = expected.createdAt
        XCTAssertEqual(actual, expected)
    }

    // Pinned independently of today's encoder: the 1.0 JSON shape has no linked tables.
    private let historicalJSON = Data("""
    {
      "formatVersion": 1, "createdAt": 1700000100, "appVersion": "1.0",
      "categories": [{"id":"00000000-0000-4000-8000-000000000001","name":"Travel",
        "systemImage":"map","sortOrder":0,"createdDate":1700000000,"isBuiltIn":false,"iconKind":"sfSymbol"}],
      "prompts": [{"id":"00000000-0000-4000-8000-000000000002","category":"Travel",
        "title":"Trip","content":"Plan a trip","createdDate":1700000010,"updatedDate":1700000020,"isFavorite":true}]
    }
    """.utf8)

    func testHistoricalFileWithoutLinkedKeysRestores() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try historicalJSON.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        guard case .verified(let backup) = try await BackupInput.read(url) else {
            return XCTFail("Historical JSON must not require a password")
        }
        XCTAssertEqual(backup.formatVersion, 1)
        XCTAssertEqual(backup.prompts.first?.content, "Plan a trip")
        XCTAssertTrue(backup.versions.isEmpty && backup.tags.isEmpty && backup.smartCollections.isEmpty
                      && backup.variableDefinitions.isEmpty)
        let container = try seededStore()
        let context = container.mainContext
        let original = try BackupService.makeBackup(in: context)
        let result = try BackupService.importBackup(backup, mode: .replace, in: context, expectedLocal: original)
        let copy = try XCTUnwrap(result.safetyBackupURL)
        defer { LocalSafetyCopy.discard(copy) }
        let restored = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertEqual(restored.prompts, backup.prompts)
        XCTAssertEqual(restored.categories, backup.categories)
        XCTAssertTrue(restored.versions.isEmpty && restored.tags.isEmpty && restored.smartCollections.isEmpty
                      && restored.variableDefinitions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), historicalJSON)
    }

    func testMalformedTableShapesRejectedBeforePreviewForPlainAndSealedFiles() async throws {
        let container = try seededStore()
        let context = container.mainContext
        context.autosaveEnabled = false
        let daily = try DailyRows(context: context, account: String(repeating: "b", count: 64),
                                  baseline: nil, pending: nil, candidate: nil)
        defer { daily.shutdown() }
        daily.onEdit = { XCTFail("Invalid file notified sync") }
        let pending = daily.store.pending
        let journal = try context.fetch(FetchDescriptor<ProbeJournal>()).map(\.payload)
        XCTAssertFalse(pending.isEmpty)
        XCTAssertFalse(journal.isEmpty)
        let original = try BackupService.makeBackup(in: context)
        let previous = try LocalSafetyCopy.write(original)
        defer { LocalSafetyCopy.discard(previous) }
        let protectedBytes = try Data(contentsOf: previous)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "Unsaved draft"
        let draft = try BackupService.makeBackup(in: context)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = folder.appendingPathComponent("previous.json")
        try historicalJSON.write(to: legacy)
        let v1 = try XCTUnwrap(JSONSerialization.jsonObject(with: historicalJSON) as? [String: Any])
        let keys = ["versions", "tags", "smartCollections", "variableDefinitions"]
        var v2 = v1
        v2["formatVersion"] = 2
        for key in keys { v2[key] = [Any]() }
        // All arrays are empty so a failure cannot be due to dangling relationships.
        _ = try BackupService.decode(JSONSerialization.data(withJSONObject: v2))

        @MainActor func reject(_ object: [String: Any], _ label: String) async throws {
            let json = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try BackupService.decode(json), label)
            let password = "fixture password"
            for sealed in [false, true] {
                let bytes = sealed ? try await PortableBackup.seal(json, password: password) : json
                let url = folder.appendingPathComponent(label + (sealed ? ".pdbackup" : ".json"))
                try bytes.write(to: url, options: .withoutOverwriting)
                if sealed {
                    guard case .locked(let data) = try await BackupInput.read(url) else {
                        return XCTFail("Unexpected unsealed preview for \(label)")
                    }
                    do {
                        _ = try await BackupInput.unlock(data, password: password)
                        XCTFail("Malformed sealed preview accepted: \(label)")
                    } catch {
                        XCTAssertTrue(error is DecodingError || (error as? PortableBackup.Failure) == .invalidFile,
                                      "Expected a shape error after authentication: \(label)")
                    }
                } else {
                    do {
                        _ = try await BackupInput.read(url)
                        XCTFail("Malformed plain preview accepted: \(label)")
                    } catch {
                        XCTAssertTrue(error is DecodingError || (error as? PortableBackup.Failure) == .invalidFile,
                                      "Expected a shape error after reading the file: \(label)")
                    }
                }
                XCTAssertTrue(context.hasChanges)
                try assertLibrary(draft, in: context)
                let reader = ModelContext(container)
                try assertLibrary(original, in: reader)
                XCTAssertEqual(try reader.fetch(FetchDescriptor<ProbeJournal>()).map(\.payload), journal)
                XCTAssertEqual(daily.store.pending, pending)
                XCTAssertEqual(try Data(contentsOf: previous), protectedBytes)
                XCTAssertEqual(try Data(contentsOf: legacy), historicalJSON)
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            }
        }

        for key in keys {
            var partial = v2
            partial.removeValue(forKey: key)
            try await reject(partial, "v2-missing-" + key)
            partial[key] = NSNull()
            try await reject(partial, "v2-null-" + key)
            var mixed = v1
            mixed[key] = [Any]()
            try await reject(mixed, "v1-array-" + key)
            mixed[key] = NSNull()
            try await reject(mixed, "v1-null-" + key)
        }
        var mislabeled = v2
        mislabeled["formatVersion"] = 1
        try await reject(mislabeled, "v1-all-linked-keys")
    }

    func testDirtyEditorIsNeitherSavedNorRolledBack() throws {
        let container = try seededStore()
        let context = container.mainContext
        let saved = try BackupService.makeBackup(in: context)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "Still typing"
        context.insert(Prompt(title: "Draft", category: "Work", content: "Not saved"))
        let dirty = try BackupService.makeBackup(in: context)
        for mode in [BackupImportMode.replace, .merge] {
            XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: mode, in: context, expectedLocal: dirty)) {
                guard case BackupError.stalePreview = $0 else { return XCTFail("Expected dirty editor rejection") }
            }
            XCTAssertTrue(context.hasChanges)
            try assertLibrary(dirty, in: context)
            try assertLibrary(saved, in: ModelContext(container))
        }
    }

    func testPreviewExpiresOnPrivateDefaultChange() throws {
        let container = try seededStore()
        let context = container.mainContext
        let preview = try BackupService.makeBackup(in: context)
        let field = try XCTUnwrap(context.fetch(FetchDescriptor<TemplateVariableDefinition>()).first)
        field.defaultValue = "Edited"
        try context.save()
        let edited = try BackupService.makeBackup(in: context)
        for mode in [BackupImportMode.merge, .replace] {
            XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: mode, in: context, expectedLocal: preview)) {
                guard case BackupError.stalePreview = $0 else { return XCTFail("Expected stale preview") }
            }
            try assertLibrary(edited, in: ModelContext(container))
        }
    }

    func testInvalidLinksAndDiskFullAbortBeforeLiveChanges() throws {
        let container = try seededStore()
        let context = container.mainContext
        let original = try BackupService.makeBackup(in: context)
        var broken = incoming
        broken.tags = original.tags // would point to a deleted prompt
        XCTAssertThrowsError(try BackupService.importBackup(broken, mode: .replace, in: context, writeSafetyCopy: { _ in
            XCTFail("Invalid replacement reached the copy writer")
            throw CocoaError(.fileWriteUnknown)
        }))
        XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: .replace, in: context, writeSafetyCopy: { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace) }
        XCTAssertFalse(context.hasChanges)
        try assertLibrary(original, in: context)
        try assertLibrary(original, in: ModelContext(container))
    }

    func testEditWhileWritingSafetyCopySurvivesAndCopyIsDiscarded() throws {
        let container = try seededStore()
        let context = container.mainContext
        let original = try BackupService.makeBackup(in: context)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        var created: URL?
        XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: .replace, in: context,
            expectedLocal: original, writeSafetyCopy: { snapshot in
                let url = try LocalSafetyCopy.write(snapshot)
                created = url
                prompt.title = "Changed while writing"
                return url
            })) { error in
                guard case BackupError.stalePreview = error else { return XCTFail("Expected stale preview") }
            }
        let url = try XCTUnwrap(created)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(context.hasChanges)
        XCTAssertEqual(prompt.title, "Changed while writing")
        try assertLibrary(original, in: ModelContext(container))
    }

    func testCommittedEditInAnotherContextDuringCopyWins() throws {
        let container = try seededStore()
        let context = container.mainContext
        let original = try BackupService.makeBackup(in: context)
        var created: URL?
        XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: .replace, in: context,
            expectedLocal: original, writeSafetyCopy: { snapshot in
                let editor = ModelContext(container)
                let prompt = try XCTUnwrap(editor.fetch(FetchDescriptor<Prompt>()).first)
                prompt.isFavorite.toggle()
                try editor.save()
                let url = try LocalSafetyCopy.write(snapshot)
                created = url
                return url
            })) { error in
                guard case BackupError.stalePreview = error else { return XCTFail("Expected stale preview") }
            }
        let url = try XCTUnwrap(created)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        var edited = original
        edited.prompts[0].isFavorite.toggle()
        try assertLibrary(edited, in: ModelContext(container))
    }

    func testUnrecoverableOriginalAbortsReplacementBeforeWriting() throws {
        let container = try seededStore()
        let context = container.mainContext
        context.insert(PromptTag(name: "Orphan", promptIDs: [UUID()]))
        try context.save()
        let original = try BackupService.makeBackup(in: context)
        XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: .replace, in: context, writeSafetyCopy: { _ in
            XCTFail("Unrecoverable original reached writer")
            throw CocoaError(.fileWriteUnknown)
        }))
        XCTAssertFalse(context.hasChanges)
        let saved = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertEqual(saved.prompts, original.prompts)
        XCTAssertEqual(Set(saved.tags.map(\.id)), Set(original.tags.map(\.id)))
    }

    func testSuccessfulReplacementRetainsRestorableOriginal() throws {
        let container = try seededStore()
        let context = container.mainContext
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "  Keep indentation\n"
        try context.save()
        let original = try BackupService.makeBackup(in: context)
        let replacement = incoming
        let result = try BackupService.importBackup(replacement, mode: .replace, in: context, expectedLocal: original)
        let url = try XCTUnwrap(result.safetyBackupURL)
        defer { LocalSafetyCopy.discard(url) }
        let bytes = try Data(contentsOf: url)
        XCTAssertTrue(LocalSafetyCopy.recognizes(bytes))
        XCTAssertEqual(try BackupService.makeBackup(in: ModelContext(container)).prompts, replacement.prompts)
        let recovered = try BackupService.decode(LocalSafetyCopy.open(bytes))
        try LibraryBackupValidation.validate(recovered)
        _ = try BackupService.importBackup(recovered, mode: .replace, in: context, createsSafetyBackup: false)
        let restored = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertEqual(restored.prompts, recovered.prompts)
        XCTAssertEqual(restored.prompts.first?.content, original.prompts.first?.content)
        XCTAssertEqual(restored.variableDefinitions, original.variableDefinitions)
    }

    func testFailedSavePreservesLibraryJournalAndPreviousSafetyCopy() throws {
        let container = try seededStore()
        let context = container.mainContext
        let daily = try DailyRows(context: context, account: String(repeating: "a", count: 64),
                                  baseline: nil, pending: nil, candidate: nil)
        defer { daily.shutdown() }
        daily.onEdit = { XCTFail("Uncommitted import notified sync") }
        let pending = daily.store.pending
        XCTAssertFalse(pending.isEmpty)
        let journal = try context.fetch(FetchDescriptor<ProbeJournal>()).map(\.payload)
        XCTAssertFalse(journal.isEmpty)
        let original = try BackupService.makeBackup(in: context)
        let previous = try LocalSafetyCopy.write(original)
        defer { LocalSafetyCopy.discard(previous) }
        let bytes = try Data(contentsOf: previous)
        for mode in [BackupImportMode.replace, .merge] {
            var copy: URL?
            XCTAssertThrowsError(try BackupService.importBackup(incoming, mode: mode, in: context,
                expectedLocal: original, writeSafetyCopy: { snapshot in
                    let url = try LocalSafetyCopy.write(snapshot)
                    copy = url
                    return url
                }, save: { transaction in
                    XCTAssertTrue(transaction.hasChanges)
                    throw CocoaError(.fileWriteOutOfSpace)
                })) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace) }
            if mode == .replace {
                let url = try XCTUnwrap(copy)
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            } else { XCTAssertNil(copy) }
            XCTAssertEqual(try Data(contentsOf: previous), bytes)
            XCTAssertFalse(context.hasChanges)
            let reader = ModelContext(container)
            try assertLibrary(original, in: context)
            try assertLibrary(original, in: reader)
            XCTAssertEqual(try reader.fetch(FetchDescriptor<ProbeJournal>()).map(\.payload), journal)
            XCTAssertEqual(daily.store.pending, pending)
        }
    }
}
