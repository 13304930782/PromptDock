import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class CloudCoordinatorTests: XCTestCase {
    @MainActor
    private final class Cloud: LibraryTransport {
        var owner = "original"
        var reads: [String] = []
        var writes: [String] = []
        var offline = false
        var beforeWrite: (() throws -> Void)?
        var duringRead: (() -> Void)?
        private var library: CloudLibrary?
        var promptIDs: Set<UUID> { Set(library?.library.prompts.map(\.id) ?? []) }
        private var record: CKRecord?

        func account() async throws -> String { owner }

        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
            reads.append(account)
            if offline { throw URLError(.notConnectedToInternet) }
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
            self.library = try JSONDecoder().decode(CloudLibrary.self, from: JSONEncoder().encode(library))
            self.record = CKRecord(recordType: "PDLibrary")
        }
    }

    @MainActor
    private struct Device {
        let container: ModelContainer
        let sync: LibrarySync
        let directory: URL
        let defaults: UserDefaults
        var context: ModelContext { container.mainContext }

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

    private func device(_ cloud: Cloud) throws -> Device {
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
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let sync = LibrarySync(defaults: defaults, directory: directory) { cloud }
        return Device(container: container, sync: sync, directory: directory, defaults: defaults)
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
            let backup = try BackupService.decode(Data(contentsOf: initial))
            XCTAssertEqual(backup.prompts.map(\.id), [id])
            XCTAssertEqual(backup.prompts.first?.content, "Plan a trip")
        }
        try await phone.optIn()
        cloud.beforeWrite = nil
        XCTAssertEqual(cloud.writes, [cloud.owner])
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
        let prior = try BackupService.decode(Data(contentsOf: backups.appendingPathComponent("Before latest iCloud merge.json")))
        XCTAssertEqual(prior.prompts.first?.content, "Plan a trip")
        XCTAssertEqual(prior.prompts.first?.isFavorite, false)

        let reads = cloud.reads
        phone.sync.disable()
        await phone.sync.run(phone.context)
        XCTAssertEqual(cloud.reads, reads)
        XCTAssertTrue(mac.sync.enabled)
        XCTAssertEqual(try phone.savedPrompt().content, "Plan a rail trip")
        XCTAssertFalse(LibrarySync(defaults: phone.defaults, directory: phone.directory) { cloud }.enabled)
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
            ? LibrarySync(defaults: phone.defaults, directory: phone.directory) { cloud }
            : phone.sync
        XCTAssertTrue(sync.enabled)
        await sync.run(phone.context)
        XCTAssertEqual(try phone.savedPrompt().id, remoteID)
        XCTAssertEqual(cloud.promptIDs, [remoteID])
    }

    func testSwitchedAccountCannotReadOrUploadBoundLibraryAfterRestart() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let prompt = try phone.seed()
        try await phone.optIn()
        prompt.content = "Private edit"
        try phone.context.save()
        cloud.owner = "other"
        let restarted = LibrarySync(defaults: phone.defaults, directory: phone.directory) { cloud }
        XCTAssertTrue(restarted.enabled)
        await restarted.run(phone.context)
        XCTAssertFalse(restarted.enabled)
        XCTAssertNotNil(restarted.message)
        XCTAssertEqual(cloud.reads, ["original"])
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
