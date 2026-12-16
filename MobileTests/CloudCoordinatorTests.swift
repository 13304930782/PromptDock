import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

// The historical contract runs against the same source in both configurations.
// Always qualify production-path tests with PromptDockMobile.LibrarySync.
private typealias LegacyCoordinator = LibrarySync
#if DEBUG
private typealias FixtureTransport = PromptDockMobile.LibraryTransport
#endif

@MainActor
final class CloudCoordinatorTests: XCTestCase {
    @MainActor
    private final class Cloud: FixtureTransport {
        var owner = "original"
        var reads: [String] = []
        var writes: [String] = []
        var offline = false
        var hideRecord = false
        var acknowledgeWithoutSaving = false
        var beforeWrite: (() throws -> Void)?
        var duringRead: (() -> Void)?
        func acceptConcurrentEdit() throws {
            library?.library.prompts[0].title = "Accepted title"
            record = CKRecord(recordType: "PDLibrary")
            throw CKError(.serverRecordChanged)
        }
        private var library: CloudLibrary?
        var promptIDs: Set<UUID> { Set(library?.library.prompts.map(\.id) ?? []) }
        private var record: CKRecord?

        var accountError: Error?
        func account() async throws -> String {
            if let accountError { throw accountError }
            return owner
        }

        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
            reads.append(account)
            if offline { throw URLError(.notConnectedToInternet) }
            if hideRecord { return (nil, nil) }
            let result = (library, record)
            if let duringRead {
                duringRead()
                // Deliver the captured result even if the caller cancelled while waiting.
                await Task.yield()
            }
            return result
        }

        func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
            writes.append(account)
            XCTAssertTrue(record === self.record)
            try beforeWrite?()
            if acknowledgeWithoutSaving { return }
            self.library = try JSONDecoder().decode(CloudLibrary.self, from: JSONEncoder().encode(library))
            self.record = CKRecord(recordType: "PDLibrary")
        }
    }

    @MainActor
    private struct Device {
        let container: ModelContainer
        let sync: LegacyCoordinator
        let directory: URL
        let defaults: UserDefaults
        var context: ModelContext { container.mainContext }

        // PrivateSync-v1.json as written by 3bbeb0d, independent of LibrarySync.State.
        private struct Checkpoint: Codable {
            let owner: String
            let baseline: CloudLibrary?
            let pending: [UUID: PromptDockBackup.PromptRecord]?
            let candidate: CloudLibrary?
        }

        var checkpoint: URL { directory.appendingPathComponent("PrivateSync-v1.json") }

        func baseline() throws -> CloudLibrary? {
            try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: checkpoint)).baseline
        }

        func installLegacyCheckpoint(_ baseline: CloudLibrary,
                                     pending: [UUID: PromptDockBackup.PromptRecord]? = nil,
                                     candidate: CloudLibrary? = nil) throws {
            let state = Checkpoint(owner: "original", baseline: baseline, pending: pending, candidate: candidate)
            try JSONEncoder().encode(state).write(to: checkpoint)
            defaults.set("original", forKey: "cloudSync.boundOwner")
            defaults.set(true, forKey: "cloudSync.optIn.v1")
        }

        func optIn() async throws {
            XCTAssertFalse(sync.enabled)
            sync.enable(context)
            // enable schedules its own task. An idle coordinator alone doesn't mean it ran.
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while sync.message == nil || sync.busy {
                guard ContinuousClock.now < deadline else {
                    sync.disable()
                    XCTFail("Initial sync did not finish")
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(sync.enabled, sync.message ?? "")
        }

        @discardableResult
        func seed() throws -> Prompt {
            let category = PromptCategory(name: "Travel", sortOrder: 0)
            let prompt = Prompt(title: "Itinerary", category: category.name, content: "Plan a trip")
            context.insert(category)
            context.insert(prompt)
            try context.save()
            return prompt
        }

        func savedPrompt() throws -> PromptDockBackup.PromptRecord {
            let prompts = try BackupService.makeBackup(in: ModelContext(container)).prompts
            XCTAssertEqual(prompts.count, 1)
            return try XCTUnwrap(prompts.first)
        }
    }

    private func device(_ cloud: Cloud, disk: Bool = false) throws -> Device {
        let suite = "CloudCoordinatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        let schema = Schema([
            Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
            SmartCollection.self, TemplateVariableDefinition.self
        ])
        let config = disk ? ModelConfiguration(schema: schema, url: directory.appendingPathComponent("local.store"), cloudKitDatabase: .none) : ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let sync = LegacyCoordinator(defaults: defaults, directory: directory) { cloud }
        return Device(container: container, sync: sync, directory: directory, defaults: defaults)
    }

    func testStaleEditorMergesAgainstAppliedServerRowAndArchivesOnce() throws {
        let phone = try device(Cloud())
        let row = try phone.seed()
        let opening = CloudEditorCommit.Snapshot(row)
        let id = row.id
        row.title = "Accepted"
        row.isFavorite = true
        try phone.context.save()
        for _ in 0..<2 {
            try CloudEditorCommit.save(existing: row, title: "Stale title", body: "Edited body", opening: opening, in: phone.context)
        }
        let saved = try phone.savedPrompt()
        XCTAssertEqual(saved.id, id)
        XCTAssertTrue(saved.isFavorite)
        XCTAssertEqual(saved.title, "Accepted")
        XCTAssertEqual(saved.content, "Edited body")
        let versions = try phone.context.fetch(FetchDescriptor<PromptVersion>())
        XCTAssertEqual(versions.filter { $0.promptID == id && $0.title == "Stale title" && $0.content == "Edited body" }.count, 1)
    }

    func testAutomaticReconnectWithContentionAndRelaunch() async throws {
        let cloud = Cloud()
        var phone: Device? = try device(cloud, disk: true)
        let id = try phone!.seed().id
        try await phone!.optIn()
        let directory = phone!.directory, prefs = phone!.defaults
        cloud.offline = true
        do {
            let ctx = phone!.context
            let item = try XCTUnwrap(ctx.fetch(FetchDescriptor<Prompt>()).first)
            try CloudEditorCommit.save(existing: item, title: "Offline title", body: "Offline body", in: ctx)
            try CloudEditorCommit.save(existing: nil, title: "Another", body: "Independent", in: ctx)
            await phone!.sync.run(ctx)
            XCTAssertEqual(cloud.writes.count, 1)
        }
        phone = nil
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self])
        let config = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("local.store"), cloudKitDatabase: .none)
        let store = try ModelContainer(for: schema, configurations: [config])
        let coordinator = LegacyCoordinator(defaults: prefs, directory: directory) { cloud }
        XCTAssertTrue(coordinator.enabled)
        let context = store.mainContext
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Prompt>()), 2)
        cloud.offline = false
        cloud.beforeWrite = { [weak cloud] in
            cloud?.beforeWrite = nil
            try cloud?.acceptConcurrentEdit()
        }
        let active = Task { await coordinator.observe(context) }
        defer { active.cancel() }
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while (cloud.writes.count < 3 || coordinator.busy) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(coordinator.failed)
        XCTAssertEqual(cloud.writes.count, 3)
        XCTAssertEqual(cloud.promptIDs.count, 2)
        let result = try BackupService.makeBackup(in: ModelContext(store))
        let row = try XCTUnwrap(result.prompts.first { $0.id == id })
        XCTAssertEqual(row.title, "Accepted title")
        XCTAssertEqual(row.content, "Offline body")
        XCTAssertEqual(result.versions.filter { $0.title == "Offline title" }.count, 1)
        await coordinator.run(context)
        XCTAssertEqual(cloud.writes.count, 3)
    }

    func testPersistentContentionIsBoundedAndNextPassRecovers() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        try phone.seed()
        try await phone.optIn()
        let item = try XCTUnwrap(phone.context.fetch(FetchDescriptor<Prompt>()).first)
        item.content = "New draft"
        try phone.context.save()
        cloud.beforeWrite = { throw CKError(.serverRecordChanged) }
        await phone.sync.run(phone.context)
        XCTAssertTrue(phone.sync.enabled)
        XCTAssertFalse(phone.sync.failed)
        XCTAssertEqual(cloud.writes.count, 4)
        cloud.beforeWrite = nil
        await phone.sync.run(phone.context)
        await phone.sync.run(phone.context)
        XCTAssertEqual(cloud.writes.count, 5)
        XCTAssertEqual(try phone.baseline()?.library.prompts.first?.content, "New draft")
    }

    func testEmptyOptInWaitsForFirstPromptBeforePublishingToMac() async throws {
        for stockCategories in [false, true] {
            let cloud = Cloud()
            let phone = try device(cloud)
            if stockCategories { try CategoryService.ensureCategories(for: [], in: phone.context) }
            try await phone.optIn()
            XCTAssertFalse(phone.sync.failed)
            XCTAssertEqual(cloud.reads.count, 1)
            XCTAssertTrue(cloud.writes.isEmpty)
            XCTAssertNil(try phone.baseline())

            let id = try phone.seed().id
            await phone.sync.run(phone.context)
            XCTAssertFalse(phone.sync.failed)
            XCTAssertEqual(cloud.reads.count, 3)
            XCTAssertEqual(cloud.writes, [cloud.owner])
            XCTAssertEqual(try phone.baseline()?.library.prompts.map(\.id), [id])
            let mac = try device(cloud)
            try await mac.optIn()
            XCTAssertEqual(try mac.savedPrompt().id, id)
            XCTAssertEqual(cloud.writes, [cloud.owner])
        }
    }

    func testAcknowledgedButMissingUploadDoesNotEstablishBaseline() async throws {
        let cloud = Cloud()
        cloud.acknowledgeWithoutSaving = true
        try await checkFailedFirstWrite(cloud, expectedReads: 2)
    }

    func testThrownWriteDoesNotEstablishBaseline() async throws {
        let cloud = Cloud()
        cloud.beforeWrite = { throw URLError(.cannotConnectToHost) }
        try await checkFailedFirstWrite(cloud, expectedReads: 1)
    }

    private func checkFailedFirstWrite(_ cloud: Cloud, expectedReads: Int) async throws {
        let phone = try device(cloud)
        let id = try phone.seed().id
        try await phone.optIn()
        XCTAssertTrue(phone.sync.failed)
        XCTAssertEqual(cloud.reads.count, expectedReads)
        XCTAssertEqual(cloud.writes.count, 1)
        XCTAssertTrue(cloud.promptIDs.isEmpty)
        XCTAssertNil(try phone.baseline())
        XCTAssertEqual(try phone.savedPrompt().id, id)

        cloud.acknowledgeWithoutSaving = false
        cloud.beforeWrite = nil
        let restarted = LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }
        await restarted.run(phone.context)
        XCTAssertFalse(restarted.failed)
        XCTAssertEqual(cloud.reads.count, expectedReads + 2)
        XCTAssertEqual(cloud.writes.count, 2)
        XCTAssertEqual(cloud.promptIDs, [id])
        XCTAssertEqual(try phone.baseline()?.library.prompts.map(\.id), [id])
    }

    func testOfflineReadAfterConfirmationPreservesBaselineAndLocalEdit() async throws {
        try await checkInterruptedRead(offline: true)
    }

    func testMissingConfirmedRecordPausesWritesUntilItReturns() async throws {
        try await checkInterruptedRead(offline: false)
    }

    private func checkInterruptedRead(offline: Bool) async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let prompt = try phone.seed()
        try await phone.optIn()
        let confirmed = try XCTUnwrap(phone.baseline())
        prompt.content = "Local edit"
        prompt.updatedDate = prompt.updatedDate.addingTimeInterval(60)
        try phone.context.save()
        cloud.offline = offline
        cloud.hideRecord = !offline
        await phone.sync.run(phone.context)
        XCTAssertTrue(phone.sync.failed)
        XCTAssertTrue(phone.sync.enabled)
        XCTAssertEqual(cloud.reads.count, 3)
        XCTAssertEqual(cloud.writes.count, 1)
        XCTAssertEqual(try phone.baseline(), confirmed)
        XCTAssertEqual(try phone.savedPrompt().content, "Local edit")

        cloud.offline = false
        cloud.hideRecord = false
        await phone.sync.run(phone.context)
        XCTAssertFalse(phone.sync.failed)
        XCTAssertEqual(cloud.reads.count, 5)
        XCTAssertEqual(cloud.writes.count, 2)
        let mac = try device(cloud)
        try await mac.optIn()
        XCTAssertEqual(try mac.savedPrompt().id, prompt.id)
        XCTAssertEqual(try mac.savedPrompt().content, "Local edit")
    }

    func testUpgradeWithMissingRecordPreservesUnconfirmedJournalAcrossRestarts() async throws {
        let cloud = Cloud()
        let phone = try device(cloud, disk: true)
        let kept = try phone.seed()
        let removed = Prompt(title: "Deleted", category: "Travel", content: "Old route")
        let removedID = removed.id
        phone.context.insert(removed)
        try phone.context.save()
        let original = CloudLibrary(library: try BackupService.makeBackup(in: phone.context))
        phone.context.delete(removed)
        try phone.context.save()
        let baseline = try CloudLibrary.merge(base: original, local: BackupService.makeBackup(in: phone.context), remote: original)
        XCTAssertEqual(baseline.tombstonedPromptIDs, [removedID])

        kept.content = "Edited itinerary"
        kept.updatedDate = kept.updatedDate.addingTimeInterval(60)
        let draft = Prompt(title: "Draft", category: "Travel", content: "Pending upload")
        phone.context.insert(draft)
        try phone.context.save()
        let local = try BackupService.makeBackup(in: phone.context)
        let candidate = try CloudLibrary.merge(base: baseline, local: local, remote: baseline)
        let pending = try XCTUnwrap(candidate.library.prompts.first { $0.id == draft.id })
        try phone.installLegacyCheckpoint(baseline, pending: [draft.id: pending], candidate: candidate)
        let bytes = try Data(contentsOf: phone.checkpoint)

        // A newer edit must not be replaced by the unconfirmed candidate on relaunch.
        draft.content = "Offline edit after upload"
        draft.updatedDate = draft.updatedDate.addingTimeInterval(60)
        try phone.context.save()
        let expected = try BackupService.makeBackup(in: ModelContext(phone.container)).prompts.sorted { $0.id < $1.id }
        XCTAssertEqual(Set(expected.map(\.id)), [kept.id, draft.id])
        XCTAssertEqual(expected.first { $0.id == kept.id }?.content, "Edited itinerary")
        XCTAssertEqual(expected.first { $0.id == draft.id }?.content, "Offline edit after upload")
        for attempt in 1...2 {
            let sync = LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }
            let context = ModelContext(phone.container)
            await sync.run(context)
            XCTAssertTrue(sync.enabled)
            XCTAssertTrue(sync.failed)
            XCTAssertEqual(cloud.reads.count, attempt)
            XCTAssertTrue(cloud.writes.isEmpty)
            XCTAssertTrue(cloud.promptIDs.isEmpty)
            XCTAssertEqual(try Data(contentsOf: phone.checkpoint), bytes)
            XCTAssertEqual(try sync.recoveryExclusions(for: cloud.owner), [removedID])
            XCTAssertFalse(context.hasChanges)
            let saved = try BackupService.makeBackup(in: ModelContext(phone.container))
            XCTAssertEqual(saved.prompts.sorted { $0.id < $1.id }, expected)
        }
    }

    func testLegacyEmptyBaselineAllowsFirstUploadAcrossRestart() async throws {
        try await checkLegacyFirstUpload(stockCategories: false)
        try await checkLegacyFirstUpload(stockCategories: true)
    }

    private func checkLegacyFirstUpload(stockCategories: Bool) async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        if stockCategories { try CategoryService.ensureCategories(for: [], in: phone.context) }
        let oldBackup = try BackupService.makeBackup(in: phone.context)
        try phone.installLegacyCheckpoint(CloudLibrary(library: oldBackup))
        let id = try phone.seed().id
        for _ in 0..<2 {
            let restarted = LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }
            XCTAssertTrue(restarted.enabled)
            await restarted.run(phone.context)
            XCTAssertFalse(restarted.failed)
            XCTAssertEqual(cloud.writes.count, 1)
            XCTAssertEqual(cloud.promptIDs, [id])
            XCTAssertEqual(try phone.savedPrompt().id, id)
            XCTAssertEqual(try phone.baseline()?.library.prompts.map(\.id), [id])
        }
        let mac = try device(cloud)
        try await mac.optIn()
        XCTAssertEqual(try mac.savedPrompt().id, id)
    }

    func testLegacyNonemptyOrTombstonedBaselineCannotRecreateMissingRecord() async throws {
        let old = try device(Cloud())
        let empty = try BackupService.makeBackup(in: old.context)
        try old.seed()
        let populated = CloudLibrary(library: try BackupService.makeBackup(in: old.context))
        let deleted = try CloudLibrary.merge(base: populated, local: empty, remote: populated)
        XCTAssertTrue(deleted.library.prompts.isEmpty)
        XCTAssertTrue(deleted.library.categories.isEmpty)
        XCTAssertFalse(deleted.sameContent(as: CloudLibrary(library: empty)))
        for baseline in [populated, deleted] {
            let cloud = Cloud()
            let phone = try device(cloud)
            try phone.installLegacyCheckpoint(baseline)
            let id = try phone.seed().id
            let restarted = LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }
            await restarted.run(phone.context)
            XCTAssertTrue(restarted.failed)
            XCTAssertEqual(cloud.reads.count, 1)
            XCTAssertTrue(cloud.writes.isEmpty)
            XCTAssertEqual(try phone.baseline(), baseline)
            XCTAssertEqual(try phone.savedPrompt().id, id)
        }
    }

    func testOptInBacksUpBeforeUploadAndMacEditsReturnToPhone() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let mac = try device(cloud)
        let id = try phone.seed().id
        await phone.sync.run(phone.context)
        XCTAssertTrue(cloud.reads.isEmpty)
        let backups = phone.directory.appendingPathComponent("Backups")
        cloud.beforeWrite = {
            let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
            let initial = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("Before iCloud ") })
            XCTAssertEqual(initial.pathExtension, LocalSafetyCopy.fileExtension)
            let backup = try LocalSafetyCopy.read(initial)
            XCTAssertEqual(backup.prompts.map(\.id), [id])
            XCTAssertEqual(backup.prompts.first?.content, "Plan a trip")
        }
        try await phone.optIn()
        cloud.beforeWrite = nil
        XCTAssertEqual(cloud.writes, [cloud.owner])
        XCTAssertEqual(cloud.reads, [cloud.owner, cloud.owner])
        XCTAssertEqual(try phone.baseline()?.library.prompts.map(\.id), [id])
        XCTAssertFalse(mac.sync.enabled)
        try await mac.optIn()
        XCTAssertEqual(try mac.savedPrompt().id, id)
        let edited = try XCTUnwrap(mac.context.fetch(FetchDescriptor<Prompt>()).first)
        edited.content = "Plan a rail trip"
        edited.isFavorite = true
        edited.updatedDate = edited.updatedDate.addingTimeInterval(60)
        try mac.context.save()
        await mac.sync.run(mac.context)
        await phone.sync.run(phone.context)
        let received = try phone.savedPrompt()
        XCTAssertEqual(received.id, id)
        XCTAssertTrue(received.isFavorite)
        XCTAssertEqual(received.content, "Plan a rail trip")
        let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.contains { $0.pathExtension == "json" })
        let merge = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("Before latest iCloud merge ") })
        let prior = try LocalSafetyCopy.read(merge)
        XCTAssertEqual(prior.prompts.first?.content, "Plan a trip")
        XCTAssertEqual(prior.prompts.first?.isFavorite, false)

        let reads = cloud.reads
        phone.sync.disable()
        await phone.sync.run(phone.context)
        XCTAssertEqual(cloud.reads, reads)
        XCTAssertTrue(mac.sync.enabled)
        XCTAssertEqual(try phone.savedPrompt().content, "Plan a rail trip")
        XCTAssertFalse(LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }.enabled)
    }

    func testDeletionDuringFirstUploadPreservesRemoteOnlyPrompt() async throws {
        try await checkDeletionDuringFirstUpload(restart: false)
    }

    func testDeletionDuringFirstUploadSurvivesCoordinatorRestart() async throws {
        try await checkDeletionDuringFirstUpload(restart: true)
    }

    private func checkDeletionDuringFirstUpload(restart: Bool) async throws {
        let cloud = Cloud()
        let mac = try device(cloud)
        let remoteID = try mac.seed().id
        try await mac.optIn()
        XCTAssertEqual(cloud.promptIDs, [remoteID])

        let phone = try device(cloud)
        phone.context.insert(PromptCategory(name: "Notes", sortOrder: 0))
        let local = Prompt(title: "Draft", category: "Notes", content: "Temporary")
        let localID = local.id
        phone.context.insert(local)
        try phone.context.save()
        cloud.beforeWrite = {
            phone.context.delete(local)
            try phone.context.save()
        }
        try await phone.optIn()
        cloud.beforeWrite = nil
        // The server accepted the stale upload, but the phone never applied the remote row.
        XCTAssertEqual(cloud.promptIDs, [remoteID, localID])
        XCTAssertEqual(try ModelContext(phone.container).fetchCount(FetchDescriptor<Prompt>()), 0)

        let sync = restart
            ? LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }
            : phone.sync
        XCTAssertTrue(sync.enabled)
        await sync.run(phone.context)
        XCTAssertEqual(try phone.savedPrompt().id, remoteID)
        XCTAssertEqual(cloud.promptIDs, [remoteID])
    }

    private func waitForCheck(_ sync: LegacyCoordinator) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while sync.message == nil || sync.busy {
            guard ContinuousClock.now < deadline else {
                XCTFail("Account check did not finish")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testSameOwnerNotificationsRevokeLateReadAndResumeWithFreshTransport() async throws {
        let original = Cloud(), fresh = Cloud()
        let phone = try device(original)
        try phone.installLegacyCheckpoint(CloudLibrary(library: BackupService.makeBackup(in: phone.context)))
        let id = try phone.seed().id
        var transport = original
        let sync = LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { transport }
        original.duringRead = {
            transport = fresh
            fresh.accountError = CloudTransport.Failure.unavailableAccount
            NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
            XCTAssertFalse(sync.busy)
            XCTAssertTrue(sync.enabled)
            XCTAssertFalse(sync.confirmedOwnerMismatch)
        }
        await sync.run(phone.context)
        original.duringRead = nil
        try await waitForCheck(sync)
        XCTAssertEqual(sync.phase, .account)
        XCTAssertTrue(sync.enabled)
        XCTAssertTrue(phone.defaults.bool(forKey: "cloudSync.optIn.v1"))
        XCTAssertTrue(original.writes.isEmpty)
        XCTAssertTrue(fresh.reads.isEmpty)
        XCTAssertTrue(fresh.writes.isEmpty)
        fresh.accountError = nil
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        try await waitForCheck(sync)
        XCTAssertTrue(sync.enabled)
        XCTAssertFalse(sync.confirmedOwnerMismatch)
        XCTAssertFalse(sync.failed)
        XCTAssertEqual(fresh.reads, ["original", "original"])
        XCTAssertEqual(fresh.writes, ["original"])
        XCTAssertEqual(fresh.promptIDs, [id])
    }

    func testNotificationMismatchRequiresExplicitRetryWithOriginalOwner() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        try phone.seed()
        try await phone.optIn()
        let reads = cloud.reads, writes = cloud.writes
        cloud.owner = "other"
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        try await waitForCheck(phone.sync)
        XCTAssertTrue(phone.sync.confirmedOwnerMismatch)
        XCTAssertFalse(phone.sync.enabled)
        XCTAssertFalse(phone.defaults.bool(forKey: "cloudSync.optIn.v1"))
        XCTAssertEqual(phone.defaults.string(forKey: "cloudSync.boundOwner"), "original")
        phone.sync.enable(phone.context)
        try await waitForCheck(phone.sync)
        XCTAssertFalse(phone.sync.enabled)
        XCTAssertTrue(phone.sync.confirmedOwnerMismatch)
        XCTAssertEqual(cloud.reads, reads)
        XCTAssertEqual(cloud.writes, writes)
        cloud.owner = "original"
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        XCTAssertFalse(phone.sync.enabled)
        try await phone.optIn()
        XCTAssertFalse(phone.sync.confirmedOwnerMismatch)
        XCTAssertTrue(phone.defaults.bool(forKey: "cloudSync.optIn.v1"))
    }

    func testExplicitDisableCancelsQueuedNotificationRecheck() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        try phone.seed()
        try await phone.optIn()
        let reads = cloud.reads
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        phone.sync.disable()
        await Task.yield()
        XCTAssertFalse(phone.sync.enabled)
        XCTAssertFalse(phone.sync.confirmedOwnerMismatch)
        XCTAssertEqual(phone.sync.phase, .off)
        XCTAssertEqual(cloud.reads, reads)
    }

    func testDailyUnavailableAccountIsNotProofOfOwnerMismatch() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        try phone.installLegacyCheckpoint(CloudLibrary(library: BackupService.makeBackup(in: phone.context)))
        let sync = PromptDockMobile.LibrarySync(daily: true, defaults: phone.defaults, directory: phone.directory) { cloud }
        let issues: [Error] = [SixBridge.Failure.unavailableAccount, CKError(.notAuthenticated), CKError(.accountTemporarilyUnavailable)]
        for issue in issues {
            cloud.accountError = issue
            await sync.run(phone.context)
            XCTAssertTrue(sync.enabled)
            XCTAssertTrue(sync.failed)
            XCTAssertFalse(sync.confirmedOwnerMismatch)
            XCTAssertEqual(sync.phase, .account)
            XCTAssertTrue(phone.defaults.bool(forKey: "cloudSync.optIn.v1"))
        }
        cloud.accountError = nil
        cloud.owner = "other"
        await sync.run(phone.context)
        XCTAssertFalse(sync.enabled)
        XCTAssertTrue(sync.confirmedOwnerMismatch)
        XCTAssertTrue(cloud.reads.isEmpty)
        XCTAssertTrue(cloud.writes.isEmpty)
    }

    func testSwitchedAccountCannotReadOrUploadBoundLibraryAfterRestart() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let prompt = try phone.seed()
        try await phone.optIn()
        prompt.content = "Private edit"
        try phone.context.save()
        cloud.owner = "other"
        let restarted = LegacyCoordinator(defaults: phone.defaults, directory: phone.directory) { cloud }
        XCTAssertTrue(restarted.enabled)
        await restarted.run(phone.context)
        XCTAssertFalse(restarted.enabled)
        XCTAssertNotNil(restarted.message)
        XCTAssertEqual(cloud.reads, ["original", "original"])
        XCTAssertEqual(cloud.writes, ["original"])
        XCTAssertEqual(try phone.savedPrompt().content, "Private edit")
    }

    func testFailedReadIsNotAnEmptyCloudAndLocalEditsSurviveRetry() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let prompt = try phone.seed()
        cloud.offline = true
        try await phone.optIn()
        XCTAssertEqual(cloud.reads.count, 1)
        XCTAssertTrue(cloud.writes.isEmpty)
        XCTAssertEqual(try phone.savedPrompt().id, prompt.id)
        prompt.content = "Offline edit"
        try phone.context.save()
        cloud.offline = false
        await phone.sync.run(phone.context)
        XCTAssertEqual(cloud.writes, [cloud.owner])
        let mac = try device(cloud)
        try await mac.optIn()
        XCTAssertEqual(try mac.savedPrompt().content, "Offline edit")
    }

    func testDisableDiscardsLateReadWithoutApplyingOrUploading() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let mac = try device(cloud)
        try phone.seed()
        try await phone.optIn()
        try await mac.optIn()
        let remote = try XCTUnwrap(mac.context.fetch(FetchDescriptor<Prompt>()).first)
        remote.content = "Remote edit"
        remote.updatedDate = remote.updatedDate.addingTimeInterval(60)
        try mac.context.save()
        await mac.sync.run(mac.context)
        phone.context.insert(PromptCategory(name: "Local only", sortOrder: 1))
        try phone.context.save()
        let writes = cloud.writes
        cloud.duringRead = { phone.sync.disable() }
        await phone.sync.run(phone.context)
        cloud.duringRead = nil
        XCTAssertFalse(phone.sync.enabled)
        XCTAssertFalse(phone.sync.busy)
        XCTAssertNil(phone.sync.message)
        XCTAssertEqual(cloud.writes, writes)
        XCTAssertEqual(try phone.savedPrompt().content, "Plan a trip")
        XCTAssertEqual(try phone.context.fetchCount(FetchDescriptor<PromptCategory>()), 2)
    }
}
