import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

final class CloudMergeTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_750_000_000)

    private func fixture() -> PromptDockBackup {
        let prompt = UUID(), tag = UUID()
        return PromptDockBackup(
            formatVersion: 2, createdAt: date, appVersion: "Mac",
            prompts: [.init(id: prompt, title: "Trip", category: "Planning", content: "Visit {{city[]}}",
                            createdDate: date, updatedDate: date, isFavorite: false)],
            categories: [
                .init(id: UUID(), name: "Planning", systemImage: "map", sortOrder: 0, createdDate: date,
                      isBuiltIn: false, iconKind: .emoji, iconEmoji: "🧭"),
                .init(id: UUID(), name: "Writing", systemImage: "pencil.line", sortOrder: 1, createdDate: date,
                      isBuiltIn: true, iconKind: .sfSymbol)
            ],
            versions: [.init(id: UUID(), promptID: prompt, title: "Draft", category: "Previous category",
                             content: "Travel itinerary", createdAt: date)],
            tags: [.init(id: tag, name: "Holiday", color: .blue, promptIDs: [prompt], createdAt: date)],
            smartCollections: [.init(id: UUID(), name: "Weekend", query: "Trip", category: "Planning", tagIDs: [tag],
                                     favoriteOnly: false, updatedWithinDays: 7, matchAll: true, createdAt: date)],
            variableDefinitions: [.init(id: UUID(), promptID: prompt, name: "city", label: "Cities",
                                        defaultValue: "private-city", order: 0, isRepeatable: true)]
        )
    }

    private func roundTrip(_ cloud: CloudLibrary) throws -> CloudLibrary {
        let data = try JSONEncoder().encode(cloud)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-city"))
        return try JSONDecoder().decode(CloudLibrary.self, from: data)
    }

    private func removingPrompt(_ value: PromptDockBackup) -> PromptDockBackup {
        var result = value
        result.prompts = []
        result.versions = []
        result.tags[0].promptIDs = []
        result.variableDefinitions = []
        return result
    }

    func testOfflineInsertionsAndSharedTagSurviveMetadataAndOrderChanges() throws {
        let original = fixture()
        let base = try CloudLibrary.merge(base: nil, local: original, remote: nil)
        func inserting(_ title: String) -> PromptDockBackup {
            var library = original
            var row = original.prompts[0]
            row.id = UUID()
            row.title = title
            library.prompts.append(row)
            library.tags[0].promptIDs.append(row.id)
            return library
        }
        var local = inserting("Phone")
        local.tags[0].color = .purple
        local.smartCollections[0].favoriteOnly = true
        local.prompts[0].isFavorite = true
        var mac = inserting("Mac")
        mac.tags[0].name = "Vacation"
        mac.smartCollections[0].query = "Visit"
        mac.prompts[0].content += " soon"
        let remote = try CloudLibrary.merge(base: base, local: mac, remote: base)
        let cloud = try CloudLibrary.merge(base: base, local: local, remote: remote)
        let result = cloud.library
        XCTAssertEqual(Set(result.prompts.map(\.title)), ["Trip", "Phone", "Mac"])
        XCTAssertEqual(Set(result.tags[0].promptIDs), Set(result.prompts.map(\.id)))
        XCTAssertEqual(result.tags[0].color, .purple)
        XCTAssertEqual(result.tags[0].name, "Vacation")
        XCTAssertTrue(result.smartCollections[0].favoriteOnly)
        XCTAssertEqual(result.smartCollections[0].query, "Visit")
        XCTAssertEqual(result.prompts.first(where: \.isFavorite)?.content, "Visit {{city[]}} soon")
        var reordered = try roundTrip(cloud)
        reordered.library.prompts.reverse()
        reordered.library.categories.reverse()
        reordered.library.tags[0].promptIDs.reverse()
        reordered.library.createdAt = .now
        reordered.library.appVersion = "iOS"
        XCTAssertTrue(cloud.sameContent(as: reordered))
        reordered.library.tags[0].name = "Work"
        XCTAssertFalse(cloud.sameContent(as: reordered))
    }

    func testCategoryRenameWithConcurrentImageReorderAndPromptEdit() throws {
        let original = fixture(), image = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let base = CloudLibrary(library: original)
        var remote = base
        remote.library.categories[0].name = "Routes"
        remote.library.prompts[0].category = "Routes"
        remote.library.prompts[0].updatedDate = date.addingTimeInterval(8)
        remote.library.smartCollections[0].category = "Routes"
        var local = original
        local.categories[0].iconKind = .localImage
        local.categories[0].iconEmoji = nil
        local.categories[0].iconImageData = image
        local.categories[0].sortOrder = 1
        local.categories[1].sortOrder = 0
        local.prompts[0].title = "Summer"
        let cloud = try CloudLibrary.merge(base: base, local: local, remote: remote)
        let result = try roundTrip(cloud).library
        XCTAssertEqual(result.categories.map(\.name), ["Writing", "Routes"])
        XCTAssertEqual(result.categories.last?.iconImageData, image)
        XCTAssertEqual(result.prompts.map(\.category), ["Routes"])
        XCTAssertEqual(result.prompts.first?.title, "Summer")
        XCTAssertEqual(result.smartCollections.first?.category, "Routes")
        XCTAssertEqual(result.versions.first?.category, "Previous category")
    }

    func testFirstSyncDeduplicatesBuiltInsAndVariableNamesButNeverTransfersDefaults() throws {
        let original = fixture()
        var local = original
        local.categories[1].name = "writing"
        local.categories[1].id = UUID()
        local.variableDefinitions[0].id = UUID()
        local.variableDefinitions[0].defaultValue = "other-private-city"
        var remote = CloudLibrary(library: original)
        remote.library.variableDefinitions[0].label = "Destinations"
        remote.library.variableDefinitions[0].defaultValue = "private-city"
        let merged = try CloudLibrary.merge(base: nil, local: local, remote: remote)
        XCTAssertEqual(merged.library.categories, original.categories)
        XCTAssertEqual(merged.library.variableDefinitions.map(\.defaultValue), [""])
        let decoded = try roundTrip(merged)
        let applied = try decoded.materialized(over: local)
        XCTAssertEqual(applied.variableDefinitions.map(\.label), ["Destinations"])
        XCTAssertEqual(applied.variableDefinitions.map(\.defaultValue), ["other-private-city"])
        XCTAssertTrue(applied.variableDefinitions[0].isRepeatable)
        XCTAssertEqual(try decoded.materialized(over: removingPrompt(original)).variableDefinitions[0].defaultValue, "")
        let retry = try CloudLibrary.merge(base: nil, local: local, remote: decoded)
        XCTAssertTrue(merged.sameContent(as: retry))
    }

    func testDeleteAllAndReplayStaleSnapshotWithoutBaseline() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        let empty = PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "Mac", prompts: [], categories: [])
        let erased = try CloudLibrary.merge(base: base, local: empty, remote: base)
        XCTAssertEqual(erased.library, empty)
        XCTAssertFalse(erased.sameContent(as: CloudLibrary(library: empty)))
        for baseline in [nil, base, erased] as [CloudLibrary?] {
            let retry = try CloudLibrary.merge(base: baseline, local: original, remote: roundTrip(erased))
            XCTAssertTrue(retry.sameContent(as: erased))
        }
    }

    @MainActor
    func testManualRestoreSurvivesTombstonesAndRetryAfterEdit() throws {
        let original = fixture(), snapshot = CloudLibrary(library: original)
        let empty = PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "Phone", prompts: [], categories: [])
        let deleted = try roundTrip(CloudLibrary.merge(base: snapshot, local: empty, remote: snapshot))
        var source = snapshot
        source.library.variableDefinitions[0].defaultValue = "not trusted"
        let restored = try source.restoringMissing(over: empty)
        XCTAssertEqual(restored.variableDefinitions.first?.defaultValue, "")
        XCTAssertEqual(try roundTrip(snapshot).restoringMissing(over: empty), restored)
        let published = try CloudLibrary.merge(base: deleted, local: restored, remote: deleted)
        let result = published.library
        let copy = try XCTUnwrap(result.prompts.first)
        XCTAssertNotEqual(copy.id, original.prompts[0].id)
        XCTAssertEqual(result.prompts, restored.prompts)
        XCTAssertEqual(result.categories.map(\.name), ["Planning"])
        XCTAssertEqual(result.categories.first?.iconEmoji, "🧭")
        XCTAssertEqual(result.versions.map(\.promptID), [copy.id])
        XCTAssertEqual(result.versions.first?.content, original.versions.first?.content)
        XCTAssertEqual(result.tags.map(\.promptIDs), [[copy.id]])
        XCTAssertEqual(result.variableDefinitions.map(\.promptID), [copy.id])
        XCTAssertEqual(result.variableDefinitions.first?.label, "Cities")
        XCTAssertTrue(result.smartCollections.isEmpty)
        let replay = try CloudLibrary.merge(base: deleted, local: restored, remote: roundTrip(published))
        XCTAssertTrue(replay.sameContent(as: published))
        var edited = result
        edited.prompts[0].content = "Updated {{city[]}}"
        edited.variableDefinitions[0].defaultValue = "local only"
        edited.tags[0].promptIDs = []
        XCTAssertEqual(try snapshot.restoringMissing(over: edited), edited)
    }

    @MainActor
    func testManualRestoreAfterDeletingRecoveredCopiesConvergesAcrossSnapshots() throws {
        let original = CloudLibrary(library: fixture())
        let empty = PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "Phone", prompts: [], categories: [])
        var snapshots = [original]
        var checkpoint = original
        for _ in 0..<3 {
            let erased = try roundTrip(CloudLibrary.merge(base: checkpoint, local: empty, remote: checkpoint))
            let deleted = erased.tombstonedPromptIDs
            XCTAssertEqual(deleted, Set(snapshots.flatMap { $0.library.prompts.map(\.id) }))
            let restored = try original.restoringMissing(over: empty, excluding: deleted)
            let id = try XCTUnwrap(restored.prompts.first?.id)
            XCTAssertFalse(deleted.contains(id))
            checkpoint = try CloudLibrary.merge(base: erased, local: restored, remote: erased)
            var edited = checkpoint.library
            XCTAssertEqual(edited.prompts.map(\.id), [id])
            XCTAssertEqual(edited.versions.map(\.promptID), [id])
            XCTAssertEqual(edited.variableDefinitions.map(\.promptID), [id])
            XCTAssertEqual(edited.tags.map(\.promptIDs), [[id]])
            XCTAssertEqual(edited.categories.map(\.name), ["Planning"])
            edited.prompts[0].title = "New title"
            for snapshot in snapshots {
                let preview = try snapshot.restoringMissing(over: empty, excluding: deleted)
                XCTAssertEqual(preview.prompts.map(\.id), [id])
                XCTAssertEqual(try snapshot.restoringMissing(over: edited, excluding: deleted), edited)
            }
            snapshots.append(checkpoint)
        }
    }

    @MainActor
    func testManualRestoreLeavesLivePromptAndReusesRenamedLinks() throws {
        let original = fixture()
        var older = original, local = original
        var missing = original.prompts[0]
        missing.id = UUID()
        older.prompts.append(missing)
        older.tags[0].promptIDs.append(missing.id)
        local.prompts[0].title = "Live"
        local.categories[0].name = "Routes"
        local.prompts[0].category = "Routes"
        local.smartCollections[0].category = "Routes"
        local.tags[0].name = "Vacation"
        let restored = try CloudLibrary(library: older).restoringMissing(over: local)
        XCTAssertEqual(restored.prompts.count, 2)
        XCTAssertEqual(restored.prompts.first, local.prompts.first)
        let copy = try XCTUnwrap(restored.prompts.last)
        XCTAssertEqual(copy.category, "Routes")
        XCTAssertEqual(restored.categories, local.categories)
        XCTAssertEqual(restored.tags.map(\.name), ["Vacation"])
        XCTAssertEqual(restored.tags[0].promptIDs, [local.prompts[0].id, copy.id])
        XCTAssertEqual(restored.versions, local.versions)
        XCTAssertEqual(restored.variableDefinitions, local.variableDefinitions)
        XCTAssertEqual(restored.smartCollections, local.smartCollections)
    }

    func testRestoredDeviceWithoutBaselineRecoversOnlyAnEditedRevision() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        let removed = removingPrompt(original)
        let deleted = try roundTrip(CloudLibrary.merge(base: base, local: removed, remote: base))
        let stale = try CloudLibrary.merge(base: nil, local: original, remote: deleted)
        XCTAssertTrue(stale.sameContent(as: deleted))

        var edited = original
        edited.prompts[0].content = "New route through {{city[]}}"
        let recovered = try CloudLibrary.merge(base: nil, local: edited, remote: deleted)
        let copy = try XCTUnwrap(recovered.library.prompts.first)
        XCTAssertNotEqual(copy.id, original.prompts[0].id)
        XCTAssertEqual(recovered.library.prompts.map(\.content), [edited.prompts[0].content])
        XCTAssertEqual(recovered.library.tags.first?.promptIDs, [copy.id])
        XCTAssertEqual(recovered.library.versions.map(\.promptID), [copy.id])
        XCTAssertEqual(recovered.library.variableDefinitions.map(\.promptID), [copy.id])
        XCTAssertEqual(try recovered.materialized(over: edited).variableDefinitions.first?.defaultValue, "private-city")
        let retry = try CloudLibrary.merge(base: nil, local: edited, remote: roundTrip(recovered))
        XCTAssertTrue(retry.sameContent(as: recovered))
        let discarded = try CloudLibrary.merge(base: recovered, local: removed, remote: recovered)
        let replay = try CloudLibrary.merge(base: nil, local: edited, remote: discarded)
        XCTAssertTrue(discarded.sameContent(as: replay))
    }

    func testFreshBuiltInAliasesRequireNoCloudWrite() throws {
        let remote = CloudLibrary(library: fixture())
        var fresh = PromptDockBackup(formatVersion: 2, createdAt: .now, appVersion: "iPhone",
                                     prompts: [], categories: remote.library.categories.filter(\.isBuiltIn))
        fresh.categories[0].id = UUID()
        fresh.categories[0].createdDate = .now
        fresh.categories[0].sortOrder = 0
        let merged = try CloudLibrary.merge(base: nil, local: fresh, remote: remote)
        XCTAssertTrue(remote.sameContent(as: merged))
        XCTAssertEqual(merged.library.categories, remote.library.categories)
    }

    func testLegacyMacOrphansArePrunedOnlyOnLocalInput() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        var orphaned = original
        orphaned.prompts = []
        orphaned.categories.removeFirst()
        orphaned.smartCollections[0].tagIDs.append(UUID())
        let merged = try CloudLibrary.merge(base: base, local: orphaned, remote: base)
        XCTAssertTrue(merged.library.prompts.isEmpty)
        XCTAssertTrue(merged.library.variableDefinitions.isEmpty)
        XCTAssertTrue(merged.library.versions.isEmpty)
        XCTAssertEqual(merged.library.tags.first?.promptIDs, [])
        XCTAssertEqual(merged.library.smartCollections.first?.tagIDs, [original.tags[0].id])
        XCTAssertNil(merged.library.smartCollections.first?.category)
        let invalid = CloudLibrary(library: orphaned)
        XCTAssertThrowsError(try CloudLibrary.merge(base: base, local: original, remote: invalid))
        XCTAssertThrowsError(try CloudLibrary.merge(base: invalid, local: original, remote: base))
    }

    func testInterruptedUploadOnlyUsesPendingAncestorForConfirmedInsert() throws {
        let initial = fixture(), remote = CloudLibrary(library: initial)
        let pending = [initial.prompts[0].id: initial.prompts[0]]
        var edited = initial
        edited.prompts[0].content += " by train"
        let continued = try CloudLibrary.merge(base: nil, local: edited, remote: remote, pending: pending)
        XCTAssertEqual(continued.library.prompts, edited.prompts)
        let removed = removingPrompt(initial)
        let deleted = try CloudLibrary.merge(base: nil, local: removed, remote: remote, pending: pending)
        XCTAssertTrue(deleted.library.prompts.isEmpty)
        let unsent = try CloudLibrary.merge(base: nil, local: edited, remote: CloudLibrary(library: removed), pending: pending)
        XCTAssertEqual(unsent.library.prompts, edited.prompts)
        var other = remote
        other.library.prompts[0].content = "Mac draft"
        let conflict = try CloudLibrary.merge(base: remote, local: edited, remote: other,
                                              pending: [initial.prompts[0].id: edited.prompts[0]])
        XCTAssertEqual(conflict.library.prompts, other.library.prompts)
        XCTAssertTrue(conflict.library.versions.contains { $0.content == edited.prompts[0].content })
    }

    func testConcurrentIndependentFieldsMergeInEitherDirectionWithoutHistory() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        var a = original, b = original
        a.prompts[0].title = "Summer"
        a.prompts[0].category = "Writing"
        b.prompts[0].content = "Plan a route"
        b.prompts[0].isFavorite = true
        var expected = b.prompts[0]
        expected.title = "Summer"
        expected.category = "Writing"
        for (local, remote) in [(a, b), (b, a)] {
            let merged = try CloudLibrary.merge(base: base, local: local, remote: CloudLibrary(library: remote))
            XCTAssertEqual(merged.library.prompts, [expected])
            XCTAssertEqual(merged.library.versions, original.versions)
        }
    }

    func testIdenticalEditsWithDifferentClocksRequireNoCloudWrite() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        var local = original
        local.prompts[0].title = "Summer"
        let remote = CloudLibrary(library: local)
        local.prompts[0].updatedDate = date.addingTimeInterval(86400)
        let merged = try CloudLibrary.merge(base: base, local: local, remote: remote)
        XCTAssertTrue(merged.sameContent(as: remote))
    }

    func testAcceptedTextWinsDespiteClockSkewAndReplayKeepsOneSnapshot() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        var local = original, remote = base
        local.prompts[0].title = "Phone"
        local.prompts[0].content = "Phone draft"
        local.prompts[0].updatedDate = date.addingTimeInterval(86400)
        remote.library.prompts[0].title = "Mac"
        remote.library.prompts[0].content = "Mac draft"
        let merged = try CloudLibrary.merge(base: base, local: local, remote: remote)
        XCTAssertEqual(merged.library.prompts, remote.library.prompts)
        XCTAssertEqual(merged.library.versions.count, 2)
        let saved = try XCTUnwrap(merged.library.versions.first { $0.title == "Phone" })
        XCTAssertEqual(saved.promptID, original.prompts[0].id)
        XCTAssertEqual(saved.content, "Phone draft")
        XCTAssertEqual(saved.createdAt, local.prompts[0].updatedDate)
        let retry = try CloudLibrary.merge(base: base, local: local, remote: roundTrip(merged))
        XCTAssertTrue(merged.sameContent(as: retry))
        var trimmed = merged.library
        trimmed.versions.removeAll { $0.id == saved.id }
        let deleted = try CloudLibrary.merge(base: merged, local: trimmed, remote: merged)
        let stale = try CloudLibrary.merge(base: base, local: local, remote: deleted)
        XCTAssertTrue(deleted.sameContent(as: stale))
    }

    func testDeletedPromptVersusOfflineEditKeepsOnlyLinkedCopyInEitherDirection() throws {
        let original = fixture(), base = CloudLibrary(library: original)
        let removed = removingPrompt(original)
        let deleted = try CloudLibrary.merge(base: base, local: removed, remote: base)
        var edited = original
        edited.prompts[0].content = "Edited on train: {{city[]}}"
        let localEdit = try CloudLibrary.merge(base: base, local: edited, remote: deleted)
        let remoteEdit = try CloudLibrary.merge(base: base, local: removed, remote: CloudLibrary(library: edited))
        XCTAssertTrue(localEdit.sameContent(as: remoteEdit))
        let result = localEdit.library
        let copy = try XCTUnwrap(result.prompts.first)
        XCTAssertNotEqual(copy.id, original.prompts[0].id)
        XCTAssertEqual(result.prompts.map(\.content), [edited.prompts[0].content])
        XCTAssertEqual(result.versions.map(\.promptID), [copy.id])
        XCTAssertEqual(result.variableDefinitions.map(\.promptID), [copy.id])
        XCTAssertEqual(result.tags.first?.promptIDs, [copy.id])
        let retry = try CloudLibrary.merge(base: base, local: edited, remote: roundTrip(localEdit))
        XCTAssertTrue(localEdit.sameContent(as: retry))
        let discarded = try CloudLibrary.merge(base: localEdit, local: removed, remote: localEdit)
        let stale = try CloudLibrary.merge(base: base, local: edited, remote: discarded)
        XCTAssertTrue(stale.library.prompts.isEmpty)
    }

    @MainActor
    func testConflictReplayAndInvalidRecordRollbackThroughSwiftData() throws {
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let original = fixture(), base = CloudLibrary(library: original)
        var local = original, remote = base
        local.prompts[0].content = "Phone {{city[]}}"
        local.variableDefinitions[0].label = "Phone label"
        local.versions[0].content = "Phone history"
        remote.library.prompts[0].content = "Mac {{city[]}}"
        remote.library.tags[0].promptIDs = []
        try CloudApply.apply(local, to: context)
        let merged = try CloudLibrary.merge(base: base, local: local, remote: remote)
        let retry = try CloudLibrary.merge(base: base, local: local, remote: roundTrip(merged))
        XCTAssertTrue(merged.sameContent(as: retry))
        try CloudApply.apply(retry.materialized(over: local), to: context)
        let stored = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertEqual(stored.prompts, remote.library.prompts)
        let id = original.prompts[0].id
        XCTAssertEqual(stored.tags.first?.promptIDs, [])
        XCTAssertEqual(stored.versions.map(\.promptID), [id, id])
        XCTAssertEqual(Set(stored.versions.map(\.content)), ["Phone history", "Phone {{city[]}}"])
        XCTAssertEqual(stored.variableDefinitions.map(\.promptID), [id])
        XCTAssertEqual(stored.variableDefinitions.first?.label, "Phone label")
        XCTAssertEqual(stored.variableDefinitions.first?.defaultValue, "private-city")
        var corrupt = retry
        corrupt.library.prompts[0].content = "Do not apply"
        corrupt.library.smartCollections[0].tagIDs = [UUID()]
        XCTAssertThrowsError(try CloudLibrary.merge(base: retry, local: stored, remote: corrupt))
        XCTAssertThrowsError(try corrupt.materialized(over: stored))
        XCTAssertFalse(context.hasChanges)
        let after = try BackupService.makeBackup(in: ModelContext(container))
        XCTAssertTrue(CloudLibrary(library: after).sameContent(as: CloudLibrary(library: stored)))
        let replay = try CloudLibrary.merge(base: retry, local: after, remote: retry)
        XCTAssertTrue(replay.sameContent(as: retry))
    }
}
