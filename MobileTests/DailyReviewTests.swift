#if DEBUG && os(iOS)
import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class DailyReviewTests: XCTestCase {
    @MainActor private final class Cloud: LibraryTransport {
        var owner = "original"
        var reads: [String] = []
        func account() async throws -> String { owner }
        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
            reads.append(account)
            return (nil, nil)
        }
        func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
            XCTFail("Daily sync must not recreate the legacy library")
        }
    }

    @MainActor private final class Bridge: ReviewBridge {
        let store: SixStore
        var uploads: [Set<String>] = []
        var checks: [Set<String>] = []
        var offline = false
        var partial = false
        var beforeResult: (() throws -> Void)?
        var competing: SixStore.Rows = [:]
        var delayReceipt = false
        var partialReceipt = false

        init(_ store: SixStore) { self.store = store }

        func flush() async throws {
            try store.capture()
            if !competing.isEmpty {
                try store.receive(competing, fields: competing.mapValues { _ in Data(UUID().uuidString.utf8) })
                competing.removeAll()
            }
            let rows = store.sendable
            guard !rows.isEmpty else { return }
            uploads.append(Set(rows.keys))
            guard !delayReceipt else { return }
            let accepted = partialReceipt ? rows.filter { $0.key.hasPrefix("prompt:") } : rows
            if !accepted.isEmpty {
                try store.acknowledge(accepted, fields: accepted.mapValues { _ in Data(UUID().uuidString.utf8) })
            }
        }

        func verifyMissing(_ keys: Set<String>) async throws -> Set<String> {
            checks.append(keys)
            try beforeResult?()
            if offline { throw URLError(.notConnectedToInternet) }
            return partial ? Set(keys.dropFirst()) : keys
        }
    }

    private struct Checkpoint: Encodable {
        let owner: String
        let baseline: CloudLibrary
    }

    @MainActor private struct Device {
        let container: ModelContainer
        let directory: URL
        let cloud: Cloud
        let bridge: Bridge
        let sync: LibrarySync
        let keys: Set<String>
        var context: ModelContext { container.mainContext }

        func copyURL() throws -> URL {
            let files = try FileManager.default.contentsOfDirectory(
                at: directory.appendingPathComponent("Backups"), includingPropertiesForKeys: nil)
            return try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("Before iCloud ") })
        }

        func assertSynced(file: StaticString = #filePath, line: UInt = #line) async throws {
            // A save notification may still be debouncing its capture.
            for _ in 0..<50 {
                guard sync.phase == .pending else { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(sync.phase, .synced, file: file, line: line)
        }

        func assertHeld() {
            XCTAssertNotEqual(sync.phase, .synced)
            XCTAssertTrue(sync.differences.isEmpty)
            XCTAssertTrue(bridge.uploads.isEmpty)
            XCTAssertTrue(bridge.store.sendable.isEmpty)
            XCTAssertEqual(Set(bridge.store.pending.keys), keys)
        }
    }

    private func preparedDevice() throws -> Device {
        let suite = "DailyReviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        let container = try MobileLibraryStore.open(storeURL: directory.appendingPathComponent("daily.store"))
        let context = container.mainContext
        context.insert(PromptCategory(name: "Travel", sortOrder: 0))
        context.insert(Prompt(title: "Route", category: "Travel", content: "Plan a trip"))
        context.insert(Prompt(title: "Packing", category: "Travel", content: "Pack light"))
        try context.save()

        let cloud = Cloud()
        let baseline = CloudLibrary(library: try BackupService.makeBackup(in: context))
        let checkpoint = Checkpoint(owner: cloud.owner, baseline: baseline)
        try JSONEncoder().encode(checkpoint).write(to: directory.appendingPathComponent("PrivateSync-v1.json"))
        defaults.set(cloud.owner, forKey: "cloudSync.boundOwner")
        defaults.set(true, forKey: "cloudSync.optIn.v1")
        let sync = LibrarySync(daily: true, defaults: defaults, directory: directory) { cloud }
        let session = try DailyRows(context: context, account: cloud.owner, baseline: baseline,
                                    pending: nil, candidate: nil, legacyRead: .missing)
        let bridge = Bridge(session.store)
        sync.installReviewSession(session, bridge: bridge)
        let keys = Set(try LegacyProjection.project(baseline).keys)
        XCTAssertEqual(keys.count, 3)
        return Device(container: container, directory: directory, cloud: cloud,
                      bridge: bridge, sync: sync, keys: keys)
    }

    func testAutomaticUpgradeSavesCopyAndUploadsLinkedRowsOnlyOnce() async throws {
        let device = try preparedDevice()
        await device.sync.run(device.context)
        let copy = try LocalSafetyCopy.read(device.copyURL())
        XCTAssertEqual(copy.prompts.map(\.content).sorted(), ["Pack light", "Plan a trip"])
        XCTAssertEqual(copy.categories.map(\.name), ["Travel"])
        XCTAssertEqual(Set(try LegacyProjection.project(CloudLibrary(library: copy)).keys), device.keys)
        XCTAssertEqual(device.bridge.checks, [device.keys])
        XCTAssertEqual(device.bridge.uploads, [device.keys])
        XCTAssertTrue(device.bridge.store.pending.isEmpty)
        try await device.assertSynced()
        await device.sync.run(device.context)
        XCTAssertEqual(device.bridge.uploads, [device.keys])
    }

    func testSavedEditDuringProofInvalidatesRelease() async throws {
        let device = try preparedDevice()
        let context = device.context
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        device.bridge.beforeResult = {
            prompt.content = "Changed during proof"
            try context.save()
        }
        await device.sync.run(context)
        XCTAssertEqual(prompt.content, "Changed during proof")
        device.assertHeld()
        device.bridge.beforeResult = nil
        await device.sync.run(context)
        XCTAssertEqual(device.bridge.uploads, [device.keys])
        try await device.assertSynced()
    }

    func testAccountSwitchStopsBeforeAnotherRead() async throws {
        let device = try preparedDevice()
        device.cloud.owner = "other"
        await device.sync.run(device.context)
        XCTAssertTrue(device.cloud.reads.isEmpty)
        device.assertHeld()
    }

    func testAccountSwitchDuringIndividualChecksCannotAuthorizeRelease() async throws {
        let device = try preparedDevice()
        let cloud = device.cloud
        device.bridge.beforeResult = { cloud.owner = "other" }
        await device.sync.run(device.context)
        XCTAssertEqual(device.bridge.checks, [device.keys])
        device.assertHeld()
    }

    func testOfflineVerificationRetriesFromScratch() async throws {
        let device = try preparedDevice()
        device.bridge.offline = true
        await device.sync.run(device.context)
        XCTAssertEqual(device.sync.phase, .offline)
        device.assertHeld()
        device.bridge.offline = false
        await device.sync.run(device.context)
        XCTAssertEqual(device.bridge.checks, [device.keys, device.keys])
        XCTAssertEqual(device.bridge.uploads, [device.keys])
        try await device.assertSynced()
    }

    func testPartialVerificationReleasesNothing() async throws {
        let device = try preparedDevice()
        device.bridge.partial = true
        await device.sync.run(device.context)
        XCTAssertEqual(device.bridge.checks, [device.keys])
        device.assertHeld()
    }

    func testPartialReceiptCannotReportSuccessAndRetrySendsOnlyRemainingRow() async throws {
        let device = try preparedDevice()
        device.bridge.partialReceipt = true
        await device.sync.run(device.context)
        XCTAssertNotEqual(device.sync.phase, .synced)
        let remaining = Set(device.bridge.store.pending.keys)
        XCTAssertEqual(remaining, Set(device.keys.filter { $0.hasPrefix("category:") }))
        device.bridge.partialReceipt = false
        await device.sync.run(device.context)
        XCTAssertEqual(device.bridge.uploads.last, remaining)
        XCTAssertTrue(device.bridge.store.pending.isEmpty)
        try await device.assertSynced()
    }

    func testNoReceiptIsNotSuccess() async throws {
        let device = try preparedDevice()
        device.bridge.delayReceipt = true
        await device.sync.run(device.context)
        XCTAssertNotEqual(device.sync.phase, .synced)
        XCTAssertEqual(device.bridge.uploads.first, device.keys)
        XCTAssertEqual(Set(device.bridge.store.pending.keys), device.keys)
    }

    func testCannotWriteSafetyCopyBlocksUpload() async throws {
        let device = try preparedDevice()
        try Data().write(to: device.directory.appendingPathComponent("Backups"))
        await device.sync.run(device.context)
        device.assertHeld()
    }

    func testCorruptSafetyCopyDuringVerificationBlocksReleaseUntilRecreated() async throws {
        let device = try preparedDevice()
        device.bridge.beforeResult = { try Data("corrupt".utf8).write(to: device.copyURL()) }
        await device.sync.run(device.context)
        device.bridge.beforeResult = nil
        XCTAssertEqual(device.bridge.checks, [device.keys])
        device.assertHeld()
        await device.sync.run(device.context)
        XCTAssertEqual(device.bridge.uploads, [device.keys])
        try await device.assertSynced()
    }

    func testDisabledDoesNotStartVerification() async throws {
        let device = try preparedDevice()
        device.sync.disable()
        await device.sync.run(device.context)
        XCTAssertTrue(device.cloud.reads.isEmpty)
        XCTAssertTrue(device.bridge.checks.isEmpty)
        XCTAssertEqual(device.sync.phase, .off)
        device.assertHeld()
    }

    func testBodyConflictCanWaitThenChooseAndRecoverWithoutDuplicating() async throws {
        let device = try preparedDevice()
        let context = device.context
        await device.sync.run(context)
        let prompt = try XCTUnwrap(context.fetch(FetchDescriptor<Prompt>()).first)
        let id = prompt.id
        var remote = try XCTUnwrap(BackupService.makeBackup(in: context).prompts.first { $0.id == id })
        remote.content = "Rail itinerary"
        device.bridge.competing = try LegacyProjection.projectPending([id: remote])
        prompt.content = "Bicycle itinerary"
        try context.save()
        await device.sync.run(context)
        XCTAssertEqual(device.sync.phase, .differences)
        XCTAssertEqual(device.bridge.uploads, [device.keys])
        await device.sync.run(context)
        let difference = try XCTUnwrap(device.sync.differences.first)
        XCTAssertEqual(difference.id, id)
        let first = try XCTUnwrap(difference.first)
        let second = try XCTUnwrap(difference.second)
        XCTAssertEqual(Set([first.content, second.content]), ["Rail itinerary", "Bicycle itinerary"])
        try await device.sync.choose(difference, .first)
        await device.sync.run(context)
        try await device.assertSynced()
        XCTAssertTrue(device.sync.differences.isEmpty)
        let draft = try XCTUnwrap(device.sync.savedDrafts.first { $0.prompt.id == id && $0.prompt.content == second.content })
        try await device.sync.recover(draft)
        await device.sync.run(context)
        let prompts = try context.fetch(FetchDescriptor<Prompt>())
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts.first { $0.id == id }?.content, second.content)
        try await device.assertSynced()
    }
}
#endif
