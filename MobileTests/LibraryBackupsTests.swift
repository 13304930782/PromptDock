import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import PromptDockMobile

@MainActor
final class LibraryBackupsTests: XCTestCase {
    @MainActor private final class Cloud: IncrementalBackupStore {
        var owner = "original"
        var head: CloudLibrary? {
            didSet {
                headRoot = nil
                record = head == nil ? nil : CKRecord(recordType: "BackupHead")
            }
        }
        private var record: CKRecord?
        var sync: CloudLibrary?
        var pauseCurrent: (() async -> Void)?
        var failCurrent = false
        var failSync = false
        var failPublish = false
        var failNextArchiveCommit = false
        var ignorePublish = false
        var failReadback = false
        var afterPublish: (() throws -> Void)?
        var afterCurrent: (() throws -> Void)?
        var afterArchive: (() throws -> Void)?
        var snapshotOverride: CloudLibrary?
        var afterSnapshot: (() throws -> Void)?
        var reads: [String] = []
        var syncReads = 0
        var legacyWrites = 0
        var headBytes = 0
        var archiveCandidateBytes = 0
        var historyBytes = 0
        var publishes = 0
        var archiveCalls = 0
        var fullBytes = 0
        var blockBytes = 0
        var blockPathBytes = 0
        var rootPathBytes = 0
        var historyRootBytes = 0
        var headRootBytes = 0
        var uploadBytes: Int { historyBytes + headBytes }
        private var blocks: [String: Data] = [:]
        private var headRoot: Data?
        private var entries: [(item: CloudSnapshot, value: CloudLibrary, root: Data?)] = []
        private var items: [CloudSnapshot] { entries.map { $0.item } }
        var history: [CloudLibrary] {
            get { entries.map { $0.value } }
            set {
                entries = newValue.map {
                    (CloudSnapshot(id: UUID().uuidString, date: $0.library.createdAt, count: -1), $0, nil)
                }
            }
        }

        private func upload(_ value: CloudLibrary, history: Bool) throws -> (Data, Int) {
            let plan = try BackupTree.plan(value)
            // Record names, not CK transport framing. All seven slot suffixes have equal length.
            let prefix = "PDLibrary-" + owner
            let name = prefix + (history ? "-backupV2-snapshot-0" : "-backupV2-current")
            rootPathBytes += name.utf8.count
            var bytes = plan.root.count + name.utf8.count
            for (path, data) in plan.blocks {
                if let saved = blocks[path] {
                    XCTAssertEqual(saved, data)
                    continue
                }
                blocks[path] = data
                blockBytes += data.count
                let pathBytes = (prefix + "-blockV1-" + path).utf8.count
                blockPathBytes += pathBytes
                bytes += pathBytes + data.count
            }
            if history { historyRootBytes += plan.root.count } else { headRootBytes += plan.root.count }
            return (plan.root, bytes)
        }

        private func load(_ root: Data) async throws -> CloudLibrary {
            let available = blocks
            return try await BackupTree.load(root) { paths in
                var result: [String: Data] = [:]
                for path in paths { result[path] = try XCTUnwrap(available[path]) }
                return result
            }
        }

        // Test-only reachability sweep: no assumption that production removes unused blocks.
        func pruneUnreferencedBlocks() async throws -> Int {
            let available = blocks
            var live = [String: Data]()
            for root in (entries.compactMap { $0.root } + [headRoot].compactMap { $0 }) {
                _ = try await BackupTree.load(root) { paths in
                    var result: [String: Data] = [:]
                    for path in paths { result[path] = try XCTUnwrap(available[path]) }
                    live.merge(result) { prior, _ in prior }
                    return result
                }
            }
            blocks = live
            return available.count - live.count
        }

        func account() async throws -> String { owner }

        func current(account: String) async throws -> (CloudLibrary?, CKRecord?) {
            reads.append(account)
            await pauseCurrent?()
            if failCurrent { throw URLError(.notConnectedToInternet) }
            let result: CloudLibrary?
            if let headRoot { result = try await load(headRoot) } else { result = head }
            let version = record
            try afterCurrent?()
            afterCurrent = nil
            return (result, version)
        }

        func read(account: String) async throws -> (CloudLibrary?, CKRecord?) {
            syncReads += 1
            if failSync { throw URLError(.notConnectedToInternet) }
            return (sync, sync == nil ? nil : CKRecord(recordType: "PDLibrary"))
        }

        func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
            legacyWrites += 1
            XCTFail("Standalone backup must never write to sync")
        }

        func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws {
            let bytes = try JSONEncoder().encode(value).count
            fullBytes += bytes
            headBytes += bytes
            try finishPublish(value, replacing: replacing, root: nil)
        }

        func publishIncrementally(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws {
            let (root, bytes) = try upload(value, history: false)
            headBytes += bytes
            try finishPublish(value, replacing: replacing, root: root)
        }

        private func finishPublish(_ value: CloudLibrary, replacing: CKRecord?, root: Data?) throws {
            publishes += 1
            XCTAssertTrue(replacing === record)
            if failPublish { throw CKError(.serverRecordChanged) }
            if !ignorePublish { head = value; headRoot = root }
            if failReadback { failCurrent = true }
            try afterPublish?()
        }

        func archive(_ library: CloudLibrary, account: String) async throws -> [CloudSnapshot] {
            try await archive(library, account: account, incremental: false)
        }

        func archiveIncrementally(_ value: CloudLibrary, account: String) async throws -> [CloudSnapshot] {
            try await archive(value, account: account, incremental: true)
        }

        private func archive(_ library: CloudLibrary, account: String, incremental: Bool) async throws -> [CloudSnapshot] {
            archiveCalls += 1
            XCTAssertFalse(library.library.prompts.isEmpty)
            let bytes = try JSONEncoder().encode(library).count
            archiveCandidateBytes += bytes
            // Each pass is a distinct recovery point, beyond the 60-second coalescing window.
            let now = (items.first?.date ?? Date()).addingTimeInterval(61)
            let list = try await CloudArchivePolicy.archive(library, items: items, now: now) { item in
                try await self.snapshot(item, account: account)
            } save: { replacing in
                let root: Data?
                if incremental {
                    let (payload, count) = try self.upload(library, history: true)
                    self.historyBytes += count
                    root = payload
                } else {
                    self.historyBytes += bytes
                    self.fullBytes += bytes
                    root = nil
                }
                let item = CloudSnapshot(id: UUID().uuidString, date: now, count: -1)
                self.entries.removeAll { $0.item.id == replacing?.id }
                self.entries.insert((item, library, root), at: 0)
                return item
            }
            try afterArchive?()
            afterArchive = nil
            return list
        }

        func commitArchive(_ item: CloudSnapshot, account: String) async throws {
            guard failNextArchiveCommit else { return }
            failNextArchiveCommit = false
            // The fake eagerly inserts staged versions. A failed index commit leaves this one invisible.
            entries.removeAll { $0.item.id == item.id }
            throw CKError(.serverRecordChanged)
        }

        func snapshots(account: String) async throws -> [CloudSnapshot] { items }

        func snapshot(_ item: CloudSnapshot, account: String) async throws -> CloudLibrary {
            let entry = try XCTUnwrap(entries.first { $0.item.id == item.id })
            try afterSnapshot?()
            afterSnapshot = nil
            if let snapshotOverride { return snapshotOverride }
            if let root = entry.root { return try await load(root) }
            return entry.value
        }
    }

    @MainActor private struct Device {
        let container: ModelContainer
        let defaults: UserDefaults
        let directory: URL
        let cloud: Cloud
        var context: ModelContext { container.mainContext }

        func launch(existingOptIn: Bool = false) -> LibraryBackups {
            if existingOptIn {
                defaults.set(true, forKey: "PromptDock.backup.on")
                if (try? saved().isUntouchedSeed) == true {
                    defaults.set(true, forKey: "PromptDock.backup.download")
                }
            }
            let backups = LibraryBackups(defaults: defaults, directory: directory) { cloud }
            backups.prepare(context)
            return backups
        }

        @discardableResult func seed() throws -> Prompt {
            let prompt = Prompt(title: "Trip", category: "Travel", content: "Plan a trip")
            context.insert(PromptCategory(name: prompt.category, sortOrder: 0))
            context.insert(prompt)
            try context.save()
            return prompt
        }

        func saved() throws -> CloudLibrary {
            CloudLibrary(library: try BackupService.makeBackup(in: ModelContext(container)))
        }
    }

    private func location() throws -> (UserDefaults, URL) {
        let suite = "LibraryBackupsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        return (defaults, directory)
    }

    private func device(_ cloud: Cloud) throws -> Device {
        let (defaults, directory) = try location()
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return Device(container: container, defaults: defaults, directory: directory, cloud: cloud)
    }

    #if os(iOS) && !PD_MAIN_LAB
    private func openDaily(_ location: (UserDefaults, URL), cloud: Cloud) throws -> Device {
        let (defaults, directory) = location
        let container = try MobileLibraryStore.open(storeURL: directory.appendingPathComponent("daily.store"))
        container.mainContext.autosaveEnabled = false
        return Device(container: container, defaults: defaults, directory: directory, cloud: cloud)
    }

    private func dailyRows(_ device: Device) throws -> DailyRows {
        try DailyRows(context: device.context, account: device.cloud.owner,
                      baseline: nil, pending: nil, candidate: nil)
    }

    private func automaticPass(_ device: Device, enabled: Bool) async {
        let backups = device.launch()
        XCTAssertEqual(backups.automatic, enabled)
        // Match LibraryBackups.observe: run itself also supports manual backups while off.
        if backups.automatic { await backups.run(device.context, automaticPass: true) }
        XCTAssertNil(backups.error)
    }

    private func warmDaily(_ device: Device, ids: [UUID], enabled: Bool) async throws {
        let context = device.context
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        let id = ids[0]
        context.insert(PromptCategory(id: id, name: "Travel", sortOrder: 0, createdDate: old))
        context.insert(Prompt(id: id, title: "Trip", category: "Travel", content: "Visit {{city}}", createdDate: old))
        context.insert(PromptVersion(id: id, promptID: id, title: "Draft", category: "Travel", content: "Visit", createdAt: old))
        context.insert(PromptTag(id: id, name: "Holiday", color: .purple, promptIDs: [id], createdAt: old))
        context.insert(SmartCollection(id: id, name: "Trips", query: "Trip", category: "Travel", tagIDs: [id],
                                       favoriteOnly: true, updatedWithinDays: 7, createdAt: old))
        context.insert(TemplateVariableDefinition(id: id, promptID: id, name: "city", label: "City", defaultValue: ""))
        for (index, other) in ids.dropFirst().enumerated() {
            context.insert(Prompt(id: other, title: "Unrelated \(index)", category: "Travel",
                                  content: String(repeating: "Synthetic text. ", count: 128), createdDate: old))
        }
        try context.save()
        let daily = try dailyRows(device)
        defer { daily.shutdown() }
        let store = daily.store
        XCTAssertEqual(store.sendable.count, ids.count + 5)
        try store.acknowledge(store.sendable)
        try store.capture()
        XCTAssertTrue(store.pending.isEmpty && store.conflicts.isEmpty)
        device.defaults.set(enabled, forKey: "PromptDock.backup.on")
        await automaticPass(device, enabled: enabled)
        let calls = device.cloud.archiveCalls + device.cloud.publishes
        await automaticPass(device, enabled: enabled)
        XCTAssertEqual(device.cloud.archiveCalls + device.cloud.publishes, calls)
    }

    private func measureBackup(_ device: Device, role: String, enabled: Bool, restart: Bool) async throws -> Int {
        let cloud = device.cloud
        let before = (cloud.archiveCandidateBytes, cloud.historyBytes, cloud.headBytes)
        let roots = (cloud.historyRootBytes, cloud.headRootBytes, cloud.rootPathBytes)
        let blocks = (cloud.blockBytes, cloud.blockPathBytes, cloud.fullBytes)
        await automaticPass(device, enabled: enabled)
        let candidate = cloud.archiveCandidateBytes - before.0
        let history = cloud.historyBytes - before.1
        let head = cloud.headBytes - before.2
        let historyRoot = cloud.historyRootBytes - roots.0
        let headRoot = cloud.headRootBytes - roots.1
        let rootPaths = cloud.rootPathBytes - roots.2
        let data = cloud.blockBytes - blocks.0
        let paths = cloud.blockPathBytes - blocks.1
        let full = cloud.fullBytes - blocks.2
        print("DAILY_METRIC automatic=\(enabled) restart=\(restart) device=\(role) archiveCandidateBytes=\(candidate) historyUploadBytes=\(history) headUploadBytes=\(head) historyRootBytes=\(historyRoot) headRootBytes=\(headRoot) rootPathBytes=\(rootPaths) blockBytes=\(data) blockPathBytes=\(paths) fullUploadBytes=\(full)")
        XCTAssertEqual(full, 0)
        XCTAssertEqual(history + head, historyRoot + headRoot + rootPaths + data + paths)
        if enabled && role == "sender" {
            XCTAssertGreaterThan(candidate, 100_000)
            XCTAssertGreaterThan(historyRoot, 0)
            XCTAssertGreaterThan(headRoot, 0)
            XCTAssertGreaterThan(data, 0)
            XCTAssertGreaterThan(paths, 0)
        } else {
            XCTAssertEqual(history + head, 0)
        }
        return history + head
    }

    private func exerciseDailyFavorite(enabled: Bool, restart: Bool) async throws {
        let cloud = Cloud(), source = try location(), destination = try location()
        cloud.owner = String(repeating: "a", count: 64)
        let ids = (0...64).map { _ in UUID() }
        let key = "prompt:" + ids[0].uuidString
        let wire = SixWire(dailyZone: CKRecordZone.ID(zoneName: "OfflineDaily"))
        var sender: Device? = try openDaily(source, cloud: cloud)
        var active: DailyRows?
        defer { active?.shutdown() }
        do {
            let phone = try XCTUnwrap(sender)
            try await warmDaily(phone, ids: ids, enabled: enabled)
            try await warmDaily(openDaily(destination, cloud: cloud), ids: ids, enabled: enabled)
            if !restart { active = try dailyRows(phone) }
            let prompt = try XCTUnwrap(phone.context.fetch(FetchDescriptor<Prompt>()).first { $0.id == ids[0] })
            try DailyFavorite.toggle(prompt, in: phone.context)
            XCTAssertTrue(prompt.isFavorite)
            XCTAssertFalse(phone.context.hasChanges)
        }
        if restart {
            // No capture, backup or transport between the offline save and reopening the store.
            sender = nil
            sender = try openDaily(source, cloud: cloud)
        }
        let phone = try XCTUnwrap(sender)
        if restart { active = try dailyRows(phone) }
        let outgoing = try XCTUnwrap(active).store
        try outgoing.capture()
        let rows = outgoing.sendable
        XCTAssertEqual(Array(rows.keys), [key])
        let records = try rows.map { try wire.encode($0.key, row: $0.value) }
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.recordType, "PDDailyRowV1")
        let payload = try XCTUnwrap(record["payload"] as? Data)
        let bytes = payload.count
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertLessThan(bytes, 1024)
        let expected = try LegacyProjection.project(phone.saved())
        XCTAssertEqual(expected[key], .live(payload))
        let decoded = try Dictionary(uniqueKeysWithValues: records.map { try wire.decode($0) })
        XCTAssertEqual(decoded, rows)
        try outgoing.acknowledge(decoded)
        try outgoing.capture()
        XCTAssertTrue(outgoing.pending.isEmpty)
        let sent = try await measureBackup(phone, role: "sender", enabled: enabled, restart: restart)
        let received: Int
        do {
            let tablet = try openDaily(destination, cloud: cloud)
            let receiver = try dailyRows(tablet)
            defer { receiver.shutdown() }
            let incoming = receiver.store
            XCTAssertTrue(incoming.pending.isEmpty)
            try incoming.receive(decoded)
            XCTAssertTrue(incoming.deferred.isEmpty && incoming.conflicts.isEmpty)
            received = try await measureBackup(tablet, role: "receiver", enabled: enabled, restart: restart)
        }
        let reopened = try openDaily(destination, cloud: cloud)
        let saved = try reopened.saved()
        XCTAssertEqual(saved.library.prompts.filter(\.isFavorite).map(\.id), [ids[0]])
        XCTAssertEqual(try LegacyProjection.project(saved), expected)
        let reloaded = try dailyRows(reopened)
        defer { reloaded.shutdown() }
        XCTAssertTrue(reloaded.store.pending.isEmpty)
        let beforeRepeat = cloud.uploadBytes
        await automaticPass(phone, enabled: enabled)
        await automaticPass(reopened, enabled: enabled)
        XCTAssertEqual(cloud.uploadBytes, beforeRepeat)
        let rowPathBytes = record.recordID.recordName.utf8.count
        XCTAssertLessThan(bytes + rowPathBytes + sent + received, 10_000)
        XCTAssertEqual(cloud.fullBytes, 0)
        XCTAssertEqual(cloud.legacyWrites, 0)
        print("DAILY_METRIC automatic=\(enabled) restart=\(restart) prompts=\(ids.count) records=\(records.count) payloadBytes=\(bytes) rowPathBytes=\(rowPathBytes) legacyWrites=\(cloud.legacyWrites) totalUploadPayloadBytes=\(bytes + rowPathBytes + sent + received)")
    }

    func testDailyFavoriteWithAutomaticBackupOffAndOn() async throws {
        for enabled in [false, true] { try await exerciseDailyFavorite(enabled: enabled, restart: false) }
    }

    func testDailyOfflineFavoriteRestartsBeforeCaptureWithAutomaticBackupOffAndOn() async throws {
        for enabled in [false, true] { try await exerciseDailyFavorite(enabled: enabled, restart: true) }
    }

    func testDailyRestoreRejectsChangedScopeAndQueuesCopyWithoutRevivingTombstone() async throws {
        let cloud = Cloud(), phone = try openDaily(location(), cloud: cloud)
        let row = try phone.seed()
        let original = row.id
        cloud.history = [try phone.saved()]
        let daily = try dailyRows(phone)
        defer { daily.shutdown() }
        try daily.store.acknowledge(daily.store.sendable)
        phone.context.delete(row)
        try phone.context.save()
        try daily.store.capture()
        let key = "prompt:" + original.uuidString
        XCTAssertEqual(daily.store.pending[key], .tombstone)
        let backups = phone.launch()
        await backups.refresh()
        let item = try XCTUnwrap(backups.versions.first)
        let preview = await backups.preview(item, in: phone.context)
        XCTAssertEqual(preview, 1)
        let restored = await backups.restore(item, in: phone.context)
        XCTAssertEqual(restored, 1)
        try daily.store.capture()
        let copy = try XCTUnwrap(phone.saved().library.prompts.first)
        XCTAssertNotEqual(original, copy.id)
        XCTAssertEqual(daily.store.pending[key], .tombstone)
        XCTAssertNotNil(daily.store.pending["prompt:" + copy.id.uuidString])
        XCTAssertEqual(cloud.legacyWrites, 0)
        phone.defaults.removeObject(forKey: "PromptDock.backup.owner")
        cloud.owner = "other"
        let switched = phone.launch()
        await switched.run(phone.context)
        XCTAssertNotNil(switched.error)
        XCTAssertEqual(cloud.archiveCalls, 0)
    }

    func testDailyNineAutomaticPointsRestoreEveryRetainedRootAndManualUsesFullUploads() async throws {
        let cloud = Cloud()
        let source = try openDaily(location(), cloud: cloud)
        source.defaults.set(true, forKey: "PromptDock.backup.on")
        let trip = try source.seed()
        let removed = Prompt(title: "Removed", category: "Travel", content: "Historical text", isFavorite: true)
        let shared = Prompt(title: "Shared", category: "Travel", content: String(repeating: "Stable. ", count: 256))
        source.context.insert(removed)
        source.context.insert(shared)
        try source.context.save()
        var points = [(id: String, saved: CloudLibrary)]()
        for revision in 1...9 {
            trip.content = "Body \(revision)"
            if revision == 5 { source.context.delete(removed) }
            if revision == 3 || revision == 6 { try DailyFavorite.toggle(trip, in: source.context) }
            try source.context.save()
            await automaticPass(source, enabled: true)
            let saved = try source.saved()
            let (current, _) = try await cloud.current(account: cloud.owner)
            XCTAssertTrue(try XCTUnwrap(current).sameContent(as: saved))
            let list = try await cloud.snapshots(account: cloud.owner)
            XCTAssertEqual(list.count, min(7, revision))
            points.append((try XCTUnwrap(list.first).id, saved))
            if revision == 1 {
                let plan = try BackupTree.plan(XCTUnwrap(cloud.head))
                XCTAssertFalse(plan.blocks.isEmpty)
                XCTAssertEqual(cloud.blockBytes, plan.blocks.values.reduce(0) { $0 + $1.count })
                let nameBytes = ("PDLibrary-" + cloud.owner + "-blockV1-").utf8.count
                let paths = plan.blocks.keys.reduce(0) { $0 + nameBytes + $1.utf8.count }
                XCTAssertEqual(cloud.blockPathBytes, paths)
                XCTAssertEqual(cloud.uploadBytes, 2 * plan.root.count + cloud.rootPathBytes + cloud.blockBytes + cloud.blockPathBytes)
            }
        }
        XCTAssertEqual(cloud.fullBytes, 0)
        let retained = try await cloud.snapshots(account: cloud.owner)
        XCTAssertEqual(retained.map(\.id), points.suffix(7).reversed().map { $0.id })
        let pruned = try await cloud.pruneUnreferencedBlocks()
        XCTAssertGreaterThan(pruned, 0)
        print("DAILY_METRIC automaticPoints=\(points.count) retained=\(retained.count) testOnlyPrunedBlocks=\(pruned)")
        for (item, point) in zip(retained, points.suffix(7).reversed()) {
            let restored = try await cloud.snapshot(item, account: cloud.owner)
            XCTAssertTrue(restored.sameContent(as: point.saved))
            let blank = try openDaily(location(), cloud: cloud)
            let backups = blank.launch()
            await backups.refresh()
            let choice = try XCTUnwrap(backups.versions.first { $0.id == item.id })
            let preview = await backups.preview(choice, in: blank.context)
            XCTAssertEqual(preview, point.saved.library.prompts.count)
            XCTAssertTrue(try blank.saved().library.prompts.isEmpty)
            let added = await backups.restore(choice, in: blank.context)
            XCTAssertEqual(added, preview)
            XCTAssertNil(backups.error)
            // Recovery gives copies new IDs; compare the actual text and flags, including absence.
            let rows = try blank.saved().library.prompts.sorted { $0.title < $1.title }
            let expected = point.saved.library.prompts.sorted { $0.title < $1.title }
            XCTAssertEqual(rows.map(\.title), expected.map(\.title))
            XCTAssertEqual(rows.map(\.content), expected.map(\.content))
            XCTAssertEqual(rows.map(\.isFavorite), expected.map(\.isFavorite))
        }

        let backups = source.launch()
        await backups.refresh()
        let older = try XCTUnwrap(backups.versions.last)
        let preview = await backups.preview(older, in: source.context)
        XCTAssertEqual(preview, 1)
        let added = await backups.restore(older, in: source.context)
        XCTAssertEqual(added, 1)
        let recovered = try source.saved().library.prompts
        XCTAssertEqual(recovered.first { $0.title == "Removed" }?.content, "Historical text")
        XCTAssertEqual(recovered.first { $0.title == "Removed" }?.isFavorite, true)
        XCTAssertEqual(recovered.first { $0.id == trip.id }?.content, "Body 9")
        XCTAssertEqual(recovered.first { $0.id == trip.id }?.isFavorite, false)

        trip.content = "Manual revision"
        try source.context.save()
        let before = (cloud.historyBytes, cloud.headBytes)
        await backups.run(source.context)
        XCTAssertNil(backups.error)
        let value = try XCTUnwrap(cloud.head)
        XCTAssertTrue(try value.sameContent(as: source.saved()))
        let bytes = try JSONEncoder().encode(value).count
        XCTAssertEqual(cloud.historyBytes - before.0, bytes)
        XCTAssertEqual(cloud.headBytes - before.1, bytes)
        XCTAssertEqual(cloud.fullBytes, 2 * bytes)
        XCTAssertEqual(cloud.history.count, 7)
        XCTAssertEqual(cloud.legacyWrites, 0)
        print("DAILY_METRIC manual=true historyUploadBytes=\(bytes) headUploadBytes=\(bytes) fullUploadBytes=\(cloud.fullBytes)")
    }
    #endif

    func testAutomaticBackupSeparatesReadWriteConfirmationAndReceiptFailure() async throws {
        enum Fault: CaseIterable { case read, write, confirmation, receipt }
        var errors = Set<String>()
        for fault in Fault.allCases {
            let cloud = Cloud(), phone = try device(cloud)
            let row = try phone.seed()
            // An upgraded, previously bound library is not a new-device download.
            phone.defaults.set(cloud.owner, forKey: "cloudSync.boundOwner")
            phone.defaults.set(true, forKey: "PromptDock.backup.on")
            let backups = phone.launch()
            await backups.run(phone.context, automaticPass: true)
            let last = try XCTUnwrap(backups.lastBackup)
            let verified = try XCTUnwrap(backups.verifiedAt)
            row.content = "Unsynced local edit"
            row.updatedDate = .now
            try phone.context.save()
            let receipt = phone.directory.appendingPathComponent("PromptDock.backup.private/confirmed.json")
            switch fault {
            case .read: cloud.failCurrent = true
            case .write: cloud.failPublish = true
            case .confirmation: cloud.failReadback = true
            case .receipt:
                cloud.afterPublish = {
                    // Simulate an unwritable receipt only after the cloud write.
                    try FileManager.default.moveItem(at: receipt, to: receipt.appendingPathExtension("old"))
                    try FileManager.default.createDirectory(at: receipt, withIntermediateDirectories: false)
                }
            }
            await backups.run(phone.context, automaticPass: true)
            let failure = try XCTUnwrap(backups.error)
            XCTAssertTrue(errors.insert(failure).inserted, "Unexpected repeated stage: \(fault)")
            switch fault {
            case .read: XCTAssertTrue(failure.contains(cloudText("读取 iCloud", "read the iCloud")))
            case .write: XCTAssertTrue(failure.contains(cloudText("写入 iCloud", "save the backup to iCloud")))
            case .confirmation: XCTAssertTrue(failure.contains(cloudText("暂时无法确认", "Couldn’t verify")))
            case .receipt: XCTAssertTrue(failure.contains(cloudText("本机", "on this device")))
            }
            XCTAssertFalse(failure.contains(row.content))
            XCTAssertNil(backups.message)
            XCTAssertEqual(backups.lastBackup, last)
            XCTAssertEqual(backups.verifiedAt, verified)
            XCTAssertEqual(phone.launch().verifiedAt, verified)
            XCTAssertEqual(phone.launch().lastBackup, last)
            XCTAssertEqual(try phone.saved().library.prompts.first?.content, row.content)
            XCTAssertEqual(cloud.syncReads, 0)
            XCTAssertEqual(cloud.publishes, fault == .read ? 1 : 2)
            if fault == .receipt {
                XCTAssertEqual(cloud.head?.library.prompts.first?.content, row.content)
                XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.appendingPathExtension("old").path))
            }
        }
        XCTAssertEqual(errors.count, 4)
    }

    func testFreshInstallDiscoversExistingBackupWithoutOptingInOrWriting() async throws {
        let cloud = Cloud(), source = try device(cloud), phone = try device(cloud)
        let prompt = try source.seed()
        cloud.head = try source.saved()
        let backups = phone.launch()
        XCTAssertFalse(backups.automatic)
        XCTAssertTrue(backups.checkingInitial)
        await backups.discover(in: phone.context)
        XCTAssertNil(backups.error)
        XCTAssertFalse(backups.checkingInitial)
        XCTAssertEqual(try phone.saved().library.prompts.map(\.id), [prompt.id])
        XCTAssertFalse(phone.launch().automatic)
        XCTAssertEqual(cloud.archiveCalls, 0)
        XCTAssertEqual(cloud.publishes, 0)
        XCTAssertEqual(cloud.legacyWrites, 0)
    }

    func testFirstPromptDoesNotUploadWithoutExplicitOptIn() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let backups = phone.launch()
        await backups.discover(in: phone.context)
        let prompt = try phone.seed()
        await backups.run(phone.context, automaticPass: true)
        let reopened = phone.launch()
        XCTAssertFalse(reopened.automatic)
        await reopened.run(phone.context, automaticPass: true)
        XCTAssertEqual(cloud.archiveCalls, 0)
        XCTAssertEqual(cloud.publishes, 0)
        XCTAssertNil(reopened.verifiedAt)

        reopened.setAutomatic(true, in: phone.context)
        await reopened.run(phone.context, automaticPass: true)
        XCTAssertTrue(phone.launch().automatic)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.head?.library.prompts.map(\.id), [prompt.id])
    }

    func testAutomaticOfferWaitsForPersonalCreationAfterInboundDataOrFactorySeed() async throws {
        enum Start: CaseIterable { case restored, discovered, synced, factorySeed }
        for start in Start.allCases {
            let cloud = Cloud(), source = try device(cloud), phone = try device(cloud)
            try source.seed()
            let remote = try source.saved()
            try CategoryService.ensureCategories(for: [], in: phone.context)
            try phone.context.save()
            XCTAssertTrue(try phone.saved().isUntouchedSeed)
            let backups = phone.launch()
            if start == .discovered { cloud.head = remote }
            await backups.discover(in: phone.context)
            switch start {
            case .restored:
                cloud.history = [remote]
                await backups.refresh()
                let item = try XCTUnwrap(backups.versions.first)
                let preview = await backups.preview(item, in: phone.context)
                XCTAssertEqual(preview, 1)
                let added = await backups.restore(item, in: phone.context)
                XCTAssertEqual(added, 1)
            case .synced:
                try CloudApply.apply(remote.library, to: phone.context)
            case .factorySeed, .discovered: break
            }
            XCTAssertNil(backups.error)
            XCTAssertEqual(try phone.saved().library.prompts.count, start == .factorySeed ? 0 : 1)
            XCTAssertFalse(backups.offerAutomatic)
            let restarted = phone.launch()
            await restarted.probeAccount(in: phone.context)
            XCTAssertTrue(restarted.accountReady)
            XCTAssertFalse(restarted.checkingInitial)
            XCTAssertFalse(restarted.offerAutomatic)

            try CloudEditorCommit.save(existing: nil, title: "Mine", body: "My first prompt", in: phone.context)
            restarted.noteUserCreatedPrompt()
            XCTAssertTrue(restarted.offerAutomatic)
            let reopened = phone.launch()
            await reopened.probeAccount(in: phone.context)
            XCTAssertTrue(reopened.offerAutomatic)
            XCTAssertFalse(reopened.automatic)
            XCTAssertEqual(cloud.publishes, 0)
        }
    }

    func testExplicitRefusalSuppressesAutomaticOfferAfterFirstCreation() async throws {
        let phone = try device(Cloud())
        let backups = phone.launch()
        backups.setAutomatic(false, in: phone.context)
        try phone.seed()
        backups.noteUserCreatedPrompt()
        let restarted = phone.launch()
        await restarted.probeAccount(in: phone.context)
        XCTAssertTrue(restarted.accountReady)
        XCTAssertFalse(restarted.offerAutomatic)
    }

    func testAutomaticOfferRequiresAvailableAccountAndAppearsOnlyOnce() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        try phone.seed()
        // Existing library from before eligibility tracking, already prepared by an older build.
        phone.defaults.set(false, forKey: "PromptDock.backup.on")
        let backups = phone.launch()
        XCTAssertFalse(backups.offerAutomatic)
        cloud.owner = ""
        await backups.probeAccount(in: phone.context)
        XCTAssertFalse(backups.accountReady)
        XCTAssertFalse(backups.offerAutomatic)
        cloud.owner = "original"
        await backups.probeAccount(in: phone.context)
        XCTAssertTrue(backups.accountReady)
        XCTAssertTrue(backups.offerAutomatic)
        backups.noteOfferDisplayed()
        XCTAssertTrue(backups.offerAutomatic)
        let restarted = phone.launch()
        await restarted.probeAccount(in: phone.context)
        XCTAssertTrue(restarted.accountReady)
        XCTAssertFalse(restarted.offerAutomatic)
        backups.dismissOffer()
        XCTAssertFalse(backups.offerAutomatic)
        XCTAssertFalse(backups.automatic)
        XCTAssertEqual(cloud.archiveCalls, 0)
        XCTAssertEqual(cloud.publishes, 0)
    }

    func testInvalidLegacyLinksStopBeforeStagingAndNeverRepairInPlace() async throws {
        for orphan in ["history", "membership", "variable", "filter"] {
            let cloud = Cloud(), phone = try device(cloud)
            _ = try phone.seed()
            let backups = phone.launch()
            await backups.run(phone.context)
            XCTAssertFalse(backups.manualFailed)
            let history = cloud.history, head = cloud.head, calls = cloud.archiveCalls, writes = cloud.publishes
            let missing = UUID()
            switch orphan {
            case "history": phone.context.insert(PromptVersion(promptID: missing, title: "T", category: "Travel", content: "old"))
            case "membership": phone.context.insert(PromptTag(name: "Tag", promptIDs: [missing]))
            case "variable": phone.context.insert(TemplateVariableDefinition(promptID: missing, name: "city"))
            default: phone.context.insert(SmartCollection(name: "Trips", category: "Missing"))
            }
            try phone.context.save()
            let before = try phone.saved()
            await backups.run(phone.context)
            XCTAssertTrue(backups.manualFailed)
            XCTAssertNotNil(backups.error)
            let automatic = phone.launch(existingOptIn: true)
            await automatic.run(phone.context, automaticPass: true)
            XCTAssertNotNil(automatic.error)
            XCTAssertTrue(automatic.automatic)
            XCTAssertEqual(cloud.archiveCalls, calls)
            XCTAssertEqual(cloud.publishes, writes)
            XCTAssertEqual(cloud.history, history)
            XCTAssertEqual(cloud.head, head)
            XCTAssertTrue(try phone.saved().sameContent(as: before))
        }
    }

    func testManualBackupAcrossIndependentPreferencesAndUnsavedEdits() async throws {
        for auto in [true, false] {
            for sync in [true, false] {
                let cloud = Cloud(), phone = try device(cloud)
                let prompt = try phone.seed()
                phone.defaults.set(sync, forKey: "cloudSync.optIn.v1")
                let service = phone.launch(existingOptIn: auto)
                var lines = [String]()
                service.diagnosticSink = { lines.append($0) }
                await service.run(phone.context)
                let stamp = try XCTUnwrap(service.verifiedAt)
                XCTAssertTrue(lines.last?.contains("result=saved") == true)
                XCTAssertTrue(lines.last?.contains("receipt=true") == true)
                XCTAssertFalse(lines.joined().contains(prompt.content))
                XCTAssertFalse(lines.joined().contains(cloud.owner))
                XCTAssertFalse(lines.joined().contains(prompt.id.uuidString))
                prompt.content += " pending"
                await service.run(phone.context)
                XCTAssertTrue(service.manualFailed)
                XCTAssertEqual(service.manualResult, cloudText("本机更改尚未保存，请稍后重试。", "Local changes haven’t saved yet. Try again shortly."))
                XCTAssertEqual(automaticBackupStatus(service.automatic), auto ? cloudText("自动备份已开启", "Automatic Backup Is On") : cloudText("自动备份已关闭", "Automatic Backup Is Off"))
                XCTAssertTrue(lines.last?.contains("result=unsaved") == true)
                XCTAssertEqual(service.verifiedAt, stamp)
                XCTAssertFalse(service.matchesVerifiedLibrary(phone.context))
                XCTAssertTrue(phone.context.hasChanges)
                XCTAssertEqual(cloud.archiveCalls, 1)
                XCTAssertEqual(cloud.legacyWrites, 0)
                let again = phone.launch()
                await again.recheckAccount()
                XCTAssertTrue(again.manualFailed)
                XCTAssertEqual(again.verifiedAt, stamp)
                XCTAssertEqual(again.automatic, auto)
                XCTAssertEqual(phone.defaults.bool(forKey: "cloudSync.optIn.v1"), sync)
            }
        }
    }

    func testHistoryOneFailedCountDoesNotHideOtherVersions() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let row = try phone.seed()
        let first = try phone.saved()
        row.content += " changed"
        try phone.context.save()
        cloud.history = [try phone.saved(), first]
        let service = phone.launch()
        cloud.afterSnapshot = { cloud.afterSnapshot = nil; throw CocoaError(.fileReadCorruptFile) }
        await service.refresh()
        XCTAssertEqual(service.versions.map(\.count), [-1, 1])
        let last = try XCTUnwrap(service.versions.last)
        let restored = try await cloud.snapshot(last, account: cloud.owner)
        XCTAssertTrue(restored.sameContent(as: first))
        XCTAssertEqual(cloud.publishes, 0)
        XCTAssertEqual(cloud.archiveCalls, 0)
    }

    func testRateLimitQuotaAndAccountErrorsDoNotChangePreferencesOrDates() async throws {
        for fault in [CKError.Code.requestRateLimited, .quotaExceeded, .accountTemporarilyUnavailable, .networkUnavailable, .operationCancelled] {
            let cloud = Cloud(), phone = try device(cloud)
            let row = try phone.seed()
            let service = phone.launch(existingOptIn: true)
            await service.run(phone.context)
            let date = try XCTUnwrap(service.verifiedAt)
            row.content += " edited"; try phone.context.save()
            var lines = [String]()
            service.diagnosticSink = { lines.append($0) }
            cloud.afterCurrent = { throw CKError(fault) }
            await service.run(phone.context)
            XCTAssertTrue(service.manualFailed)
            XCTAssertTrue(service.automatic)
            XCTAssertEqual(cloud.archiveCalls, 1)
            XCTAssertEqual(service.verifiedAt, date)
            XCTAssertEqual(phone.launch().verifiedAt, date)
            XCTAssertTrue(lines.last?.contains("ck=\(fault.rawValue) ") == true)
            XCTAssertFalse(lines.joined().contains(row.content))
            if fault == .operationCancelled { XCTAssertTrue(lines.last?.contains("cancel=true") == true) }
        }
    }

    func testConcurrentManualAndAutomaticRequestsOnlyStageOnce() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        try phone.seed()
        let service = phone.launch(existingOptIn: true)
        var lines = [String]()
        service.diagnosticSink = { lines.append($0) }
        var gate: CheckedContinuation<Void, Never>?
        cloud.pauseCurrent = { await withCheckedContinuation { gate = $0 } }
        let first = Task { await service.run(phone.context) }
        for _ in 0..<1000 where gate == nil { await Task.yield() }
        let release = try XCTUnwrap(gate)
        cloud.pauseCurrent = nil
        await service.run(phone.context)
        await service.run(phone.context, automaticPass: true)
        release.resume(); await first.value
        XCTAssertEqual(lines.filter { $0.contains("result=busy") }.count, 2)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)
        XCTAssertNotNil(service.verifiedAt)
    }

    func testManualBackupWhileOffVerifiesSnapshotAndReopensForRecoveryPreview() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let prompt = try phone.seed()
        let backups = phone.launch()
        XCTAssertFalse(backups.automatic)
        var readBack = false
        cloud.afterArchive = { cloud.afterSnapshot = { readBack = true } }
        await backups.run(phone.context)
        XCTAssertTrue(readBack)
        XCTAssertFalse(backups.manualFailed)
        XCTAssertNotNil(backups.manualResult)
        let verified = try XCTUnwrap(backups.verifiedAt)
        let version = try XCTUnwrap(backups.versions.first)
        phone.context.delete(prompt)
        try phone.context.save()

        let restarted = phone.launch()
        XCTAssertFalse(restarted.automatic)
        await restarted.refresh()
        XCTAssertEqual(restarted.verifiedAt, verified)
        let recovered = try XCTUnwrap(restarted.versions.first)
        XCTAssertEqual(recovered.id, version.id)
        let count = await restarted.preview(recovered, in: phone.context)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(try phone.saved().library.prompts.isEmpty)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testWrongSnapshotReadbackFailsManualBackupWithoutAdvancingDates() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let prompt = try phone.seed()
        let backups = phone.launch()
        await backups.run(phone.context)
        let verified = try XCTUnwrap(backups.verifiedAt)
        let historyDate = try XCTUnwrap(backups.lastBackup)
        let original = try XCTUnwrap(cloud.head)
        prompt.content = "Private change"
        try phone.context.save()
        // Inject only after the archive policy has finished checking for duplicates.
        cloud.afterArchive = { cloud.snapshotOverride = original }
        await backups.run(phone.context)
        XCTAssertTrue(backups.manualFailed)
        XCTAssertEqual(backups.manualResult, backups.error)
        XCTAssertTrue(try XCTUnwrap(backups.error).contains(cloudText("暂时无法确认", "Couldn’t verify")))
        XCTAssertNil(backups.message)
        XCTAssertEqual(backups.verifiedAt, verified)
        XCTAssertEqual(backups.lastBackup, historyDate)
        XCTAssertEqual(phone.launch().verifiedAt, verified)
        XCTAssertEqual(cloud.head, original)
        XCTAssertEqual(cloud.publishes, 1)
        let attempts = cloud.archiveCalls
        cloud.snapshotOverride = nil
        let restarted = phone.launch()
        await restarted.verifyPending(in: phone.context)
        XCTAssertFalse(restarted.unconfirmed)
        XCTAssertFalse(restarted.manualFailed)
        XCTAssertNil(restarted.error)
        let visible = try await cloud.snapshots(account: "owner")
        XCTAssertEqual(restarted.verifiedAt, visible.first?.date)
        XCTAssertEqual(cloud.archiveCalls, attempts)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testFailedArchiveCommitRetainsPublishedHeadForNextEditOrUnchangedRetry() async throws {
        for editAgain in [false, true] {
            let cloud = Cloud(), phone = try device(cloud)
            let backups = phone.launch(existingOptIn: true)
            let prompt = try phone.seed()
            await backups.run(phone.context)
            let verified = try XCTUnwrap(backups.verifiedAt)
            let historyDate = try XCTUnwrap(backups.lastBackup)
            let history = cloud.history

            prompt.content = "Published before index failure"
            try phone.context.save()
            cloud.afterPublish = {
                cloud.afterPublish = nil
                cloud.failNextArchiveCommit = true
            }
            await backups.run(phone.context)
            XCTAssertTrue(backups.manualFailed)
            XCTAssertFalse(cloud.failNextArchiveCommit)
            XCTAssertEqual(cloud.head?.library.prompts.first?.content, prompt.content)
            XCTAssertEqual(cloud.history, history)
            XCTAssertEqual(backups.lastBackup, historyDate)
            XCTAssertEqual(backups.verifiedAt, verified)
            XCTAssertFalse(backups.matchesVerifiedLibrary(phone.context))

            let restarted = phone.launch()
            XCTAssertEqual(restarted.verifiedAt, verified)
            XCTAssertEqual(restarted.lastBackup, historyDate)
            if editAgain {
                prompt.content = "Second edit on the same device"
                try phone.context.save()
            }
            // An unconfirmed head is our CAS baseline, not a reason to skip an unchanged retry.
            await restarted.run(phone.context, automaticPass: true)
            XCTAssertNil(restarted.error)
            XCTAssertEqual(cloud.publishes, editAgain ? 3 : 2)
            XCTAssertEqual(cloud.head?.library.prompts.first?.content, prompt.content)
            XCTAssertEqual(cloud.history.count, 2)
            XCTAssertEqual(cloud.history.first?.library.prompts.first?.content, prompt.content)
            XCTAssertGreaterThan(try XCTUnwrap(restarted.lastBackup), historyDate)
            XCTAssertGreaterThan(try XCTUnwrap(restarted.verifiedAt), verified)
            XCTAssertTrue(restarted.matchesVerifiedLibrary(phone.context))
        }
    }

    func testManualReverificationOfUnchangedStaleLibraryUpdatesHistoryOnly() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let prompt = try phone.seed()
        let backups = phone.launch()
        await backups.run(phone.context)
        let verified = try XCTUnwrap(backups.verifiedAt)
        let receipt = phone.directory.appendingPathComponent("PromptDock.backup.private/confirmed.json")
        let baseline = try Data(contentsOf: receipt)
        var newer = try XCTUnwrap(cloud.head)
        newer.library.prompts[0].content = "Newer on another device"
        cloud.head = newer
        newer.library.createdAt = verified.addingTimeInterval(90)
        cloud.head = newer
        cloud.history.insert(newer, at: 0)

        var readBack = false
        cloud.afterArchive = { cloud.afterSnapshot = { readBack = true } }
        await backups.run(phone.context)
        XCTAssertTrue(readBack)
        XCTAssertFalse(backups.manualFailed)
        XCTAssertTrue(try XCTUnwrap(backups.manualResult).contains(cloudText("备份记录", "backup history")))
        let reverified = try XCTUnwrap(backups.verifiedAt)
        XCTAssertGreaterThan(reverified, verified)
        XCTAssertEqual(phone.launch().verifiedAt, reverified)
        XCTAssertEqual(cloud.history.first?.library.prompts.first?.content, prompt.content)
        XCTAssertEqual(try Data(contentsOf: receipt), baseline)
        XCTAssertEqual(cloud.head, newer)
        XCTAssertEqual(cloud.publishes, 1)

        prompt.content = "Later offline edit"
        try phone.context.save()
        await phone.launch().run(phone.context)
        XCTAssertEqual(cloud.head, newer)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testHistoryOnlyConfirmationDoesNotRotateOnEveryAutomaticPass() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let prompt = try phone.seed()
        let backups = phone.launch(existingOptIn: true)
        await backups.run(phone.context)
        var peer = try XCTUnwrap(cloud.head)
        peer.library.prompts[0].content = "Other device"
        cloud.head = peer
        prompt.content = "Local only"
        try phone.context.save()
        await backups.run(phone.context, automaticPass: true)
        XCTAssertNil(backups.error)
        // A remote insertion must not rewrite the older revision IDs.
        _ = try await cloud.archive(peer, account: cloud.owner)
        let calls = cloud.archiveCalls
        let restart = phone.launch()
        await restart.run(phone.context, automaticPass: true)
        XCTAssertNil(restart.error)
        XCTAssertEqual(cloud.archiveCalls, calls)
        XCTAssertEqual(cloud.head, peer)
    }

    func testSameOwnerRecheckPreservesAutomaticAndBackupDates() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let backups = phone.launch(existingOptIn: true)
        try phone.seed()
        await backups.run(phone.context)
        let verified = try XCTUnwrap(backups.verifiedAt)
        let historyDate = try XCTUnwrap(backups.lastBackup)
        await backups.recheckAccount()
        XCTAssertTrue(backups.accountReady)
        XCTAssertTrue(backups.automatic)
        XCTAssertEqual(backups.verifiedAt, verified)
        XCTAssertEqual(backups.lastBackup, historyDate)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testUnavailableAndMismatchedAccountBlockWritesUntilOriginalReturns() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let backups = phone.launch(existingOptIn: true)
        let prompt = try phone.seed()
        await backups.run(phone.context)
        let verified = try XCTUnwrap(backups.verifiedAt)
        let reads = cloud.reads
        prompt.content = "Private edit"
        try phone.context.save()

        cloud.owner = ""
        await backups.recheckAccount()
        XCTAssertFalse(backups.accountReady)
        XCTAssertTrue(backups.automatic)
        await backups.run(phone.context)
        let unavailable = try XCTUnwrap(backups.error)
        XCTAssertTrue(backups.manualFailed)
        cloud.owner = "different"
        await backups.probeAccount(in: phone.context)
        XCTAssertFalse(backups.accountReady)
        XCTAssertNil(backups.verifiedAt)
        await backups.run(phone.context)
        XCTAssertTrue(backups.manualFailed)
        XCTAssertNotEqual(try XCTUnwrap(backups.error), unavailable)
        XCTAssertTrue(backups.automatic)
        XCTAssertEqual(cloud.reads, reads)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)

        cloud.owner = "original"
        await backups.probeAccount(in: phone.context)
        XCTAssertTrue(backups.accountReady)
        XCTAssertEqual(backups.verifiedAt, verified)
        let restarted = phone.launch()
        await restarted.probeAccount(in: phone.context)
        XCTAssertTrue(restarted.accountReady)
        XCTAssertTrue(restarted.automatic)
        XCTAssertEqual(restarted.verifiedAt, verified)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testEmptyStartupThenFirstPromptIsPublishedForNewDevice() async throws {
        let cloud = Cloud(), mac = try device(cloud), phone = try device(cloud)
        let first = mac.launch(existingOptIn: true)
        await first.run(mac.context, automaticPass: true)
        XCTAssertNil(cloud.head)
        let item = try mac.seed()
        await first.run(mac.context, automaticPass: true)
        XCTAssertNotNil(first.lastBackup)
        XCTAssertEqual(cloud.history.count, 1)
        XCTAssertEqual(cloud.head?.library.prompts.first?.id, item.id)
        await phone.launch(existingOptIn: true).run(phone.context, automaticPass: true)
        XCTAssertEqual(try phone.saved().library.prompts.first?.content, item.content)
    }

    func testFirstPromptAfterRelaunchDoesNotReplaceAnotherDevicesBackup() async throws {
        let cloud = Cloud(), mac = try device(cloud), other = try device(cloud)
        await mac.launch(existingOptIn: true).run(mac.context, automaticPass: true)
        let remote = try other.seed()
        cloud.head = try other.saved()
        try mac.seed()
        await mac.launch().run(mac.context, automaticPass: true)
        XCTAssertEqual(cloud.publishes, 0)
        XCTAssertEqual(cloud.head?.library.prompts.first?.id, remote.id)
        XCTAssertEqual(cloud.history.count, 1)
    }

    func testFreshInstallPrefersHeadAndFallsBackToLegacySyncOnlyWhenAbsent() async throws {
        for hasHead in [true, false] {
            let cloud = Cloud()
            let source = try device(cloud)
            let prompt = try source.seed()
            cloud.sync = try source.saved()
            if hasHead {
                prompt.content = "Newer backup"
                try source.context.save()
                cloud.head = try source.saved()
            }
            let phone = try device(cloud)
            try CategoryService.ensureCategories(for: [], in: phone.context)
            try phone.context.save()
            let backups = phone.launch(existingOptIn: true)
            XCTAssertTrue(backups.automatic)
            await backups.run(phone.context)
            XCTAssertNil(backups.error)
            XCTAssertEqual(cloud.syncReads, hasHead ? 0 : 2) // verify the legacy source before applying it
            XCTAssertEqual(try phone.saved().library.prompts.map(\.content), [prompt.content])
            XCTAssertEqual(cloud.head?.library.prompts.map(\.id), [prompt.id])
            XCTAssertEqual(cloud.history.first?.library.prompts.map(\.id), [prompt.id])
            XCTAssertNil(phone.defaults.object(forKey: "cloudSync.boundOwner"))
        }
    }

    func testManualDisableSurvivesReopeningEvenWhileStillFresh() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let backups = phone.launch(existingOptIn: true)
        XCTAssertTrue(backups.automatic)
        backups.setAutomatic(false, in: phone.context)
        let restarted = phone.launch()
        await restarted.discover(in: phone.context)
        await restarted.probeAccount(in: phone.context)
        XCTAssertTrue(restarted.accountReady)
        XCTAssertFalse(restarted.automatic)
        XCTAssertFalse(restarted.offerAutomatic)
        XCTAssertTrue(cloud.reads.isEmpty)
    }

    func testOfflineEditSurvivesFailedReadAndUploadsOnceOnRelaunch() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let backups = phone.launch(existingOptIn: true)
        let prompt = try phone.seed()
        await backups.run(phone.context)
        XCTAssertNil(backups.error)
        prompt.content = "Offline edit"
        try phone.context.save()
        cloud.failCurrent = true
        await backups.run(phone.context)
        XCTAssertNotNil(backups.error)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)
        XCTAssertEqual(cloud.head?.library.prompts.first?.content, "Plan a trip")
        XCTAssertEqual(try phone.saved().library.prompts.first?.content, "Offline edit")

        cloud.failCurrent = false
        let restarted = phone.launch()
        XCTAssertTrue(restarted.automatic)
        await restarted.run(phone.context, automaticPass: true)
        XCTAssertNil(restarted.error)
        XCTAssertEqual(cloud.head?.library.prompts.first?.content, "Offline edit")
        XCTAssertEqual(cloud.history.first?.library.prompts.first?.content, "Offline edit")
        let unchanged = phone.launch()
        await unchanged.run(phone.context, automaticPass: true)
        XCTAssertEqual(cloud.archiveCalls, 2)
        XCTAssertEqual(cloud.publishes, 2)
    }

    func testFailedLegacyReadCannotMergeIntoEditedLibraryOnRetry() async throws {
        let cloud = Cloud()
        let source = try device(cloud)
        let remote = try source.seed().id
        cloud.sync = try source.saved()
        let phone = try device(cloud)
        let backups = phone.launch(existingOptIn: true)
        cloud.failSync = true
        await backups.run(phone.context)
        XCTAssertNotNil(backups.error)
        XCTAssertEqual(cloud.archiveCalls, 0)
        XCTAssertEqual(cloud.publishes, 0)
        let local = try phone.seed().id
        cloud.failSync = false
        await backups.run(phone.context)
        XCTAssertNil(backups.error)
        XCTAssertEqual(try phone.saved().library.prompts.map(\.id), [local])
        XCTAssertEqual(cloud.head?.library.prompts.map(\.id), [local])
        XCTAssertEqual(cloud.sync?.library.prompts.map(\.id), [remote])
        XCTAssertEqual(cloud.legacyWrites, 0)
    }

    func testSwitchedAccountCannotReadOrUploadPrivateEdit() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let backups = phone.launch(existingOptIn: true)
        let prompt = try phone.seed()
        await backups.run(phone.context)
        prompt.content = "Private edit"
        try phone.context.save()
        cloud.owner = "other"
        let restarted = phone.launch()
        await restarted.run(phone.context, automaticPass: true)
        XCTAssertNotNil(restarted.error)
        XCTAssertTrue(restarted.automatic)
        XCTAssertTrue(phone.launch().automatic)
        XCTAssertFalse(restarted.accountReady)
        XCTAssertEqual(cloud.reads, ["original", "original", "original"])
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.publishes, 1)
        XCTAssertEqual(try phone.saved().library.prompts.first?.content, "Private edit")
    }

    func testEditedBodyAdvancesArchiveAndDownloadsIntoFreshStoreThenReadbackFails() async throws {
        let cloud = Cloud(), mac = try device(cloud), phone = try device(cloud)
        let service = mac.launch()
        await service.run(mac.context)
        let row = try mac.seed()
        await service.run(mac.context)
        let original = try XCTUnwrap(service.lastBackup)
        row.content = "周日早上八点出发"
        row.updatedDate = .now
        try mac.context.save()
        await service.run(mac.context)
        XCTAssertEqual(service.message, cloudText("已备份到 iCloud。", "Backed up to iCloud."))
        let changed = try XCTUnwrap(service.lastBackup)
        XCTAssertGreaterThan(changed, original)
        XCTAssertEqual(cloud.history.first?.library.prompts.first?.content, row.content)
        await phone.launch(existingOptIn: true).run(phone.context, automaticPass: true)
        XCTAssertEqual(try phone.saved().library.prompts.map(\.content), [row.content])
        let verified = service.verifiedAt
        row.content = "第二次修改"
        try mac.context.save()
        cloud.failReadback = true
        await service.run(mac.context)
        XCTAssertNotNil(service.error)
        XCTAssertNil(service.message)
        XCTAssertEqual(service.lastBackup, changed)
        XCTAssertEqual(service.verifiedAt, verified)
    }

    func testUnverifiedWriteDoesNotShowSuccessAndRetryVerifies() async throws {
        let cloud = Cloud(), mac = try device(cloud)
        let driver = mac.launch()
        try mac.seed()
        cloud.ignorePublish = true
        await driver.run(mac.context)
        XCTAssertNotNil(driver.error)
        XCTAssertNil(driver.lastBackup)
        XCTAssertNil(driver.verifiedAt)
        XCTAssertNil(driver.message)
        cloud.ignorePublish = false
        await driver.run(mac.context)
        XCTAssertNil(driver.error)
        XCTAssertNotNil(driver.lastBackup)
        XCTAssertNotNil(driver.verifiedAt)
        let date = driver.lastBackup
        await driver.run(mac.context)
        XCTAssertEqual(driver.message, cloudText("内容没有变化，已沿用上次备份。", "No changes. Kept the previous backup."))
        XCTAssertEqual(driver.lastBackup, date)
        XCTAssertEqual(cloud.history.count, 1)
    }

    func testUpgradeManualBackupRepairsMissingHeadWithoutRotatingHistory() async throws {
        let cloud = Cloud(), mac = try device(cloud)
        await mac.launch(existingOptIn: true).run(mac.context, automaticPass: true)
        let item = try mac.seed()
        cloud.history = [try mac.saved()]
        let original = cloud.history
        await mac.launch().run(mac.context)
        XCTAssertEqual(cloud.history, original)
        XCTAssertEqual(cloud.head?.library.prompts.first?.id, item.id)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testPristinePhoneWithOnlyHistoryDownloadsLatestOnce() async throws {
        let cloud = Cloud(), mac = try device(cloud), phone = try device(cloud)
        let item = try mac.seed()
        let old = try mac.saved()
        item.content = "Saturday morning"
        try mac.context.save()
        cloud.history = [try mac.saved(), old]
        let driver = phone.launch(existingOptIn: true)
        await driver.run(phone.context, automaticPass: true)
        XCTAssertNotNil(driver.lastBackup)
        XCTAssertEqual(try phone.saved().library.prompts.map(\.content), ["Saturday morning"])
        XCTAssertEqual(cloud.history.count, 2)
        for row in try phone.context.fetch(FetchDescriptor<Prompt>()) { phone.context.delete(row) }
        try phone.context.save()
        await phone.launch().run(phone.context, automaticPass: true)
        XCTAssertTrue(try phone.saved().library.prompts.isEmpty)
    }

    func testExistingEmptyLibraryNeedsExplicitPreviewAndRestoreAndDoesNotDuplicate() async throws {
        let cloud = Cloud()
        let source = try device(cloud)
        try source.seed()
        let phone = try device(cloud)
        let backups = phone.launch()
        await backups.run(phone.context)
        cloud.history = [try source.saved()]
        XCTAssertNil(backups.error)
        XCTAssertTrue(try phone.saved().library.prompts.isEmpty)
        await backups.refresh()
        let item = try XCTUnwrap(backups.versions.first)
        XCTAssertEqual(item.count, 1)
        let unpreviewed = await backups.restore(item, in: phone.context)
        XCTAssertNil(unpreviewed)
        let preview = await backups.preview(item, in: phone.context)
        XCTAssertEqual(preview, 1)
        XCTAssertTrue(try phone.saved().library.prompts.isEmpty)
        let local = try phone.seed()
        local.content = "Keep my edit"
        try phone.context.save()
        let stale = await backups.restore(item, in: phone.context)
        XCTAssertNil(stale)
        XCTAssertEqual(try phone.saved().library.prompts.map(\.id), [local.id])
        for expected in [1, 0] {
            let count = await backups.preview(item, in: phone.context)
            XCTAssertEqual(count, expected)
            let restored = await backups.restore(item, in: phone.context)
            XCTAssertEqual(restored, expected)
            XCTAssertEqual(try phone.saved().library.prompts.map(\.content).sorted(), ["Keep my edit", "Plan a trip"])
        }
        let copies = LocalSafetyCopy.entries(in: phone.directory)
        XCTAssertEqual(copies.count, 1)
        let url = try XCTUnwrap(copies.first?.url)
        XCTAssertEqual(url.pathExtension, LocalSafetyCopy.fileExtension)
        XCTAssertEqual(try LocalSafetyCopy.read(url).prompts.map(\.content), ["Keep my edit"])
        XCTAssertEqual(cloud.publishes, 0)
        XCTAssertEqual(cloud.archiveCalls, 0)
    }

    func testPreviewIsSingleUseAndBoundToPrivateFieldsContextAndArchive() async throws {
        let cloud = Cloud(), source = try device(cloud), phone = try device(cloud)
        try source.seed()
        cloud.history = [try source.saved()]
        let backups = phone.launch()
        await backups.refresh()
        let item = try XCTUnwrap(backups.versions.first)
        let preview = await backups.preview(item, in: phone.context)
        XCTAssertEqual(preview, 1)
        let other = try device(cloud)
        let foreign = await backups.restore(item, in: other.context)
        XCTAssertNil(foreign)
        let replay = await backups.restore(item, in: phone.context)
        XCTAssertNil(replay)
        let local = try phone.seed()
        local.content = "Visit {{city}}"
        let field = TemplateVariableDefinition(id: UUID(), promptID: local.id, name: "city", label: "City", defaultValue: "private")
        phone.context.insert(field)
        try phone.context.save()
        for change in 0..<4 {
            let count = await backups.preview(item, in: phone.context)
            XCTAssertEqual(count, 1)
            switch change {
            case 0:
                field.defaultValue = "edited"
                try phone.context.save()
            case 1:
                cloud.snapshotOverride = cloud.history.first
                cloud.snapshotOverride?.library.prompts[0].content = "Different payload, same descriptor"
            case 2:
                cloud.afterSnapshot = {
                    local.content = "Edited while restoring {{city}}"
                    try phone.context.save()
                }
            default:
                cloud.afterSnapshot = { cloud.owner = "other" }
            }
            let result = await backups.restore(item, in: phone.context)
            XCTAssertNil(result)
            XCTAssertNotNil(backups.error)
            XCTAssertEqual(try phone.saved().library.prompts.map(\.id), [local.id])
            XCTAssertEqual(field.defaultValue, "edited")
            cloud.snapshotOverride = nil
        }
        XCTAssertTrue(backups.versions.isEmpty)
    }

    func testInitialDownloadRechecksHeadAndLocalAfterSuspension() async throws {
        for editLocal in [false, true] {
            let cloud = Cloud(), source = try device(cloud), phone = try device(cloud)
            try source.seed()
            cloud.head = try source.saved()
            let backups = phone.launch(existingOptIn: true)
            cloud.afterCurrent = {
                if editLocal {
                    let row = try phone.seed()
                    row.content = "Local only"
                    try phone.context.save()
                } else { cloud.head?.library.prompts = [] }
            }
            await backups.run(phone.context, automaticPass: true)
            XCTAssertNotNil(backups.error)
            XCTAssertEqual(try phone.saved().library.prompts.map(\.content), editLocal ? ["Local only"] : [])
            XCTAssertEqual(cloud.publishes, 0)
            XCTAssertEqual(cloud.archiveCalls, 0)
        }
    }

    func testArchiveRaceCannotPublishOrConfirmStaleValue() async throws {
        enum Change: CaseIterable { case local, remote, owner }
        for change in Change.allCases {
            let cloud = Cloud(), phone = try device(cloud)
            let row = try phone.seed()
            let backups = phone.launch(existingOptIn: true)
            cloud.afterArchive = {
                switch change {
                case .local: row.content = "New local"; try phone.context.save()
                case .remote: cloud.head = try phone.saved(); cloud.head?.library.prompts[0].content = "New cloud"
                case .owner: cloud.owner = "other"
                }
            }
            await backups.run(phone.context, automaticPass: true)
            XCTAssertNotNil(backups.error)
            XCTAssertNil(backups.verifiedAt)
            XCTAssertNil(backups.message)
            XCTAssertEqual(cloud.publishes, 0)
            XCTAssertFalse(backups.matchesVerifiedLibrary(phone.context))
        }
    }

    func testEditDuringPublishRetainsBaselineButNotSuccessAndRetries() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let row = try phone.seed()
        let backups = phone.launch(existingOptIn: true)
        await backups.run(phone.context)
        let old = try XCTUnwrap(backups.verifiedAt)
        row.content = "In flight"
        try phone.context.save()
        cloud.afterPublish = { row.content = "Newest"; try phone.context.save() }
        await backups.run(phone.context, automaticPass: true)
        XCTAssertNil(backups.message)
        XCTAssertEqual(backups.verifiedAt, old)
        XCTAssertEqual(cloud.head?.library.prompts.first?.content, "In flight")
        cloud.afterPublish = nil
        let restarted = phone.launch()
        XCTAssertFalse(restarted.matchesVerifiedLibrary(phone.context))
        await restarted.run(phone.context, automaticPass: true)
        XCTAssertEqual(cloud.head?.library.prompts.first?.content, "Newest")
        XCTAssertTrue(restarted.matchesVerifiedLibrary(phone.context))
    }

    func testReplacementStoreCannotClearHeadUsingOldReceipt() async throws {
        let cloud = Cloud(), phone = try device(cloud), replacement = try device(cloud)
        let row = try phone.seed()
        await phone.launch(existingOptIn: true).run(phone.context)
        let reopened = LibraryBackups(defaults: phone.defaults, directory: phone.directory) { cloud }
        await reopened.run(replacement.context, automaticPass: true)
        XCTAssertNotNil(reopened.error)
        XCTAssertFalse(reopened.matchesVerifiedLibrary(replacement.context))
        XCTAssertEqual(cloud.head?.library.prompts.map(\.id), [row.id])
        XCTAssertEqual(cloud.publishes, 1)
        XCTAssertEqual(cloud.history.count, 1)
    }

    func testWholesaleWipeCannotClearHeadJustBecauseCategorySurvives() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let first = try phone.seed()
        let second = Prompt(title: "Other", category: first.category, content: "Still useful")
        phone.context.insert(second)
        try phone.context.save()
        let backups = phone.launch(existingOptIn: true)
        await backups.run(phone.context)
        phone.context.delete(first)
        phone.context.delete(second)
        try phone.context.save()
        await backups.run(phone.context, automaticPass: true)
        XCTAssertNotNil(backups.error)
        XCTAssertEqual(cloud.head?.library.prompts.count, 2)
        XCTAssertEqual(cloud.publishes, 1)
        XCTAssertEqual(cloud.history.count, 1)
    }

    func testConfirmedEmptyDeletionNeverRotatesArchiveOrFallsBackToSync() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let backups = phone.launch()
        let prompt = try phone.seed()
        await backups.run(phone.context)
        let history = cloud.history
        XCTAssertEqual(history.count, 1)
        cloud.sync = cloud.head
        let syncReads = cloud.syncReads
        phone.context.delete(prompt)
        try phone.context.save()
        await backups.run(phone.context)
        XCTAssertNil(backups.error)
        XCTAssertTrue(try XCTUnwrap(cloud.head).library.prompts.isEmpty)
        let fresh = try device(cloud)
        let newInstall = fresh.launch(existingOptIn: true)
        await newInstall.run(fresh.context)
        XCTAssertNil(newInstall.error)
        XCTAssertTrue(try fresh.saved().library.prompts.isEmpty)
        XCTAssertEqual(cloud.syncReads, syncReads)
        XCTAssertEqual(cloud.archiveCalls, 1)
        XCTAssertEqual(cloud.history, history)
        XCTAssertEqual(cloud.publishes, 2)
    }

    func testFailedHeadPublishRetriesWithoutDuplicatingArchive() async throws {
        let cloud = Cloud()
        let phone = try device(cloud)
        let backups = phone.launch()
        let id = try phone.seed().id
        cloud.failPublish = true
        await backups.run(phone.context)
        XCTAssertNotNil(backups.error)
        XCTAssertNil(cloud.head)
        XCTAssertEqual(cloud.history.count, 1)
        cloud.failPublish = false
        await backups.run(phone.context)
        XCTAssertNil(backups.error)
        XCTAssertEqual(cloud.publishes, 2)
        XCTAssertEqual(cloud.head?.library.prompts.map(\.id), [id])
        XCTAssertEqual(cloud.history.count, 1)
    }

    func testStaleDeviceNeverReplacesNewerOrClearedHead() async throws {
        let cloud = Cloud(), phone = try device(cloud)
        let driver = phone.launch()
        let row = try phone.seed()
        await driver.run(phone.context)
        cloud.head?.library.prompts[0].content = "Latest on Mac"
        row.content = "Offline edit"
        try phone.context.save()
        await driver.run(phone.context)
        XCTAssertEqual(cloud.head?.library.prompts.first?.content, "Latest on Mac")
        cloud.head?.library.prompts = []
        await driver.run(phone.context)
        XCTAssertTrue(cloud.head?.library.prompts.isEmpty == true)
        XCTAssertEqual(cloud.publishes, 1)
    }

    func testFailedInitialPublishFollowedByClearCannotReviveLegacy() async throws {
        let cloud = Cloud(), phone = try device(cloud), old = try device(cloud)
        try old.seed(); cloud.sync = try old.saved(); cloud.failPublish = true
        await phone.launch(existingOptIn: true).run(phone.context)
        for row in try phone.context.fetch(FetchDescriptor<Prompt>()) { phone.context.delete(row) }
        try phone.context.save(); cloud.failPublish = false
        await phone.launch().run(phone.context)
        XCTAssertTrue(cloud.head?.library.prompts.isEmpty == true)
        let fresh = try device(cloud)
        await fresh.launch(existingOptIn: true).run(fresh.context)
        XCTAssertTrue(try fresh.saved().library.prompts.isEmpty)
        XCTAssertEqual(cloud.history.count, 1)
    }
}
