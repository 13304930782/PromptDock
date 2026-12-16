import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class ShippingSyncGuardTests: XCTestCase {
    @MainActor private final class Offline: PromptDockMobile.LibraryTransport {
        var owner = "original"
        var factories = 0
        var calls: [String] = []

        func account() async throws -> String {
            calls.append("account")
            return owner
        }

        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
            calls.append("read:\(account)")
            // Stop before migration, safety copy or CKSyncEngine startup.
            throw URLError(.notConnectedToInternet)
        }

        func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
            calls.append("write:\(account)")
            XCTFail("Shipping sync must not write a legacy snapshot")
            throw URLError(.notConnectedToInternet)
        }
    }

    private struct Checkpoint: Encodable {
        let owner: String
        let baseline: CloudLibrary
        let pending: [UUID: PromptDockBackup.PromptRecord]
    }

    @MainActor private struct Fixture {
        let defaults: UserDefaults
        let directory: URL
        let context: ModelContext
        let saved: PromptDockBackup
        let checkpoint: Data
        let cloud = Offline()

        func launch(daily: Bool) -> PromptDockMobile.LibrarySync {
            PromptDockMobile.LibrarySync(daily: daily, defaults: defaults, directory: directory) { [cloud] in
                cloud.factories += 1
                return cloud
            }
        }

        func assertPreserved() throws {
            XCTAssertEqual(defaults.string(forKey: "cloudSync.boundOwner"), "original")
            XCTAssertFalse(defaults.bool(forKey: "cloudSync.optIn.v1.autoMigration.original"))
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("PrivateSync-v1.json")), checkpoint)
            let fresh = ModelContext(context.container)
            XCTAssertEqual(try fresh.fetchCount(FetchDescriptor<ProbeJournal>()), 0)
            var current = try BackupService.makeBackup(in: fresh)
            current.createdAt = saved.createdAt
            XCTAssertEqual(current, saved)
        }
    }

    private func fixture() throws -> Fixture {
        let suite = "ShippingSyncGuardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        context.autosaveEnabled = false
        context.insert(PromptCategory(name: "Travel", sortOrder: 0))
        context.insert(Prompt(title: "Trip", category: "Travel", content: "Pending local edit"))
        try context.save()
        let saved = try BackupService.makeBackup(in: context)
        let prompt = try XCTUnwrap(saved.prompts.first)
        var baseline = saved
        baseline.prompts[0].content = "Previous revision"
        let state = Checkpoint(owner: "original", baseline: CloudLibrary(library: baseline), pending: [prompt.id: prompt])
        let bytes = try JSONEncoder().encode(state)
        try bytes.write(to: directory.appendingPathComponent("PrivateSync-v1.json"))
        defaults.set("original", forKey: "cloudSync.boundOwner")
        defaults.set(true, forKey: "cloudSync.optIn.v1")
        return Fixture(defaults: defaults, directory: directory, context: context, saved: saved, checkpoint: bytes)
    }

    func testShippingSingletonUsesDailySync() {
        let mirror = Mirror(reflecting: PromptDockMobile.LibrarySync.shared)
        XCTAssertEqual(mirror.descendant("daily") as? Bool, true)
    }

    func testOfflineReadPreservesPendingEditAcrossCoordinatorRelaunch() async throws {
        let device = try fixture()
        for _ in 0..<2 {
            device.cloud.calls.removeAll()
            let sync = device.launch(daily: true)
            XCTAssertTrue(sync.enabled)
            await sync.run(device.context)
            XCTAssertEqual(device.cloud.calls, ["account", "read:original"])
            XCTAssertEqual(sync.phase, .offline)
            XCTAssertTrue(sync.enabled)
            XCTAssertTrue(sync.failed)
            XCTAssertFalse(sync.busy)
            XCTAssertNil(sync.lastSuccess)
            XCTAssertFalse(device.context.hasChanges)
            try device.assertPreserved()
        }
    }

    func testDirtyContextStaysPendingThenAccountChangeRevokesConsentBeforeRead() async throws {
        let device = try fixture()
        let sync = device.launch(daily: true)
        let prompt = try XCTUnwrap(device.context.fetch(FetchDescriptor<Prompt>()).first)
        prompt.content = "Unsaved draft"
        await sync.run(device.context)
        XCTAssertEqual(sync.phase, .pending)
        XCTAssertTrue(sync.enabled)
        XCTAssertEqual(device.cloud.calls, ["account"])
        device.cloud.owner = "other"
        await sync.run(device.context)
        XCTAssertEqual(device.cloud.calls, ["account", "account"])
        XCTAssertEqual(sync.phase, .account)
        XCTAssertTrue(sync.confirmedOwnerMismatch)
        XCTAssertFalse(sync.enabled)
        XCTAssertFalse(device.launch(daily: true).enabled)
        XCTAssertTrue(device.context.hasChanges)
        XCTAssertEqual(prompt.content, "Unsaved draft")
        try device.assertPreserved()
    }

    #if !DEBUG
    func testReleaseRefusesNonDailySyncWithoutCreatingTransport() async throws {
        let device = try fixture()
        let sync = device.launch(daily: false)
        XCTAssertTrue(sync.enabled)
        await sync.run(device.context)
        XCTAssertTrue(sync.failed)
        XCTAssertNotNil(sync.message)
        XCTAssertFalse(sync.busy)
        XCTAssertNil(sync.lastSuccess)
        XCTAssertEqual(device.cloud.factories, 0)
        XCTAssertTrue(device.cloud.calls.isEmpty)
        XCTAssertFalse(device.context.hasChanges)
        XCTAssertTrue(device.defaults.bool(forKey: "cloudSync.optIn.v1"))
        try device.assertPreserved()
    }
    #endif
}
