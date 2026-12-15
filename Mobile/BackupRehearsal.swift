#if DEBUG && targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
import CloudKit
import Foundation
import SwiftData

@MainActor final class BackupRehearsal: BackupStore {
    static let instance = BackupRehearsal()
    var saved: CloudLibrary?
    var history: [(CloudSnapshot, CloudLibrary)] = []
    init() {
        if ReviewRehearsal.enabled { return }
        UserDefaults.standard.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.storageKey)
        // Keep the same simulated records across relaunches, just as an actual archive would.
        let stamp = "backupRehearsal.firstDate"
        let date = UserDefaults.standard.object(forKey: stamp) as? Date ?? Date().addingTimeInterval(-3600)
        UserDefaults.standard.set(date, forKey: stamp)
        let labels = ["周末骑行", "旅行清单"]
        let rows = labels.enumerated().map { index, title in PromptDockBackup.PromptRecord(id: UUID(uuidString: "0013847C-1C16-467C-B598-15881443000\(index)")!, title: title, category: "旅行", content: "请按天气和路程规划两天的行程。", createdDate: date, updatedDate: date, isFavorite: false) }
        var library = PromptDockBackup(formatVersion: 2, createdAt: date, appVersion: "test", prompts: rows, categories: [.init(id: UUID(uuidString: "0013847C-1C16-467C-B598-158814430002")!, name: "旅行", systemImage: "map", sortOrder: 0, createdDate: date, isBuiltIn: false, iconKind: .sfSymbol)])
        history = [(.init(id:"old", date:date,count:2),CloudLibrary(library:library))]
        library.prompts.removeLast(); saved = CloudLibrary(library:library)
        if ProcessInfo.processInfo.environment["PD_EMPTY"] == "1" { saved = nil }
    }
    // Only the manual backup rehearsal uses disk. Keep archive and publish separate:
    // a successful archive isn't evidence that the head was also published.
    private struct DiskStore: Codable {
        struct Entry: Codable {
            let id: String
            let date: Date
            let value: CloudLibrary
        }
        var head: CloudLibrary?
        var entries: [Entry]
    }
    private var file: URL?
    private var badReadbackID: String?
    func openBackupStore(at url: URL, verify: Bool) throws {
        let state: DiskStore
        if FileManager.default.fileExists(atPath: url.path) {
            state = try JSONDecoder().decode(DiskStore.self, from: Data(contentsOf: url))
        } else {
            state = DiskStore(head: nil, entries: [])
        }
        if verify {
            guard state.entries.count == 1, let entry = state.entries.first,
                  entry.value.library.prompts.count == 2, state.head?.sameContent(as: entry.value) == true
            else { throw CocoaError(.coderInvalidValue) }
        }
        saved = state.head
        history = state.entries.map { entry in
            (CloudSnapshot(id: entry.id, date: entry.date, count: entry.value.library.prompts.count), entry.value)
        }
        file = url
        if let latest = history.first { NSLog("Backup rehearsal loaded snapshot %@", latest.0.id) }
    }
    private func persist(head: CloudLibrary?, entries: [(CloudSnapshot, CloudLibrary)]) throws {
        guard let file else { return }
        if ProcessInfo.processInfo.environment["PD_REVIEW_FAIL"] == "write" { throw CKError(.quotaExceeded) }
        let state = DiskStore(head: head, entries: entries.map { item, value in
            DiskStore.Entry(id: item.id, date: item.date, value: value)
        })
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
    var offline = false
    func account() async throws -> String {
        if offline { throw URLError(.notConnectedToInternet) }
        return "simulator-only"
    }
    func read(account:String) async throws -> (CloudLibrary?,CKRecord?) { (nil,nil) }
    func write(_ library:CloudLibrary,replacing:CKRecord?,account:String) async throws { throw CKError(.notAuthenticated) }
    func current(account:String) async throws -> (CloudLibrary?,CKRecord?) { (saved,nil) }
    func publish(_ value:CloudLibrary,replacing:CKRecord?,account:String) async throws {
        try persist(head: value, entries: history)
        saved = value
    }
    func snapshots(account:String) async throws -> [CloudSnapshot] { history.map(\.0) }
    func snapshot(_ item:CloudSnapshot,account:String) async throws -> CloudLibrary {
        guard let row = history.first(where: { $0.0 == item }) else { throw CKError(.unknownItem) }
        if file != nil { NSLog("Backup rehearsal fetched snapshot %@", item.id) }
        if item.id == badReadbackID {
            badReadbackID = nil
            var mismatch = row.1.library
            if !mismatch.prompts.isEmpty { mismatch.prompts[0].content += " (readback mismatch)" }
            return CloudLibrary(library: mismatch)
        }
        return row.1
    }
    func archive(_ library:CloudLibrary,account:String) async throws -> [CloudSnapshot] {
        if history.first?.1.sameContent(as: library) != true {
            let item = CloudSnapshot(id: UUID().uuidString, date: .now, count: library.library.prompts.count)
            let next = [(item, library)] + history
            try persist(head: saved, entries: next)
            history = next
            if file != nil, ProcessInfo.processInfo.environment["PD_REVIEW_FAIL"] == "readback" {
                badReadbackID = item.id
            }
            if file != nil { NSLog("Backup rehearsal archived snapshot %@", item.id) }
        }
        return history.map(\.0)
    }
}

@MainActor enum ReviewRehearsal {
    private enum Mode: String { case auto, partial, conflict, delete, merge, offline, backup }
    private static let mode = Mode(rawValue: ProcessInfo.processInfo.environment["PD_REVIEW_PREVIEW"] ?? "")
    static let enabled = mode != nil
    private static let owner = "simulator-only"
    private static let sender = "ReviewRehearsal." + (UUID(uuidString: ProcessInfo.processInfo.environment["PD_REVIEW_RUN"] ?? "") ?? UUID()).uuidString
    private static let receiver = mode == .backup && ProcessInfo.processInfo.environment["PD_REVIEW_RECEIVER"] == "1"
    private static let backupSync = mode == .backup && ProcessInfo.processInfo.environment["PD_REVIEW_SYNC"] == "1"
    private static let suite = sender + (receiver ? ".receiver" : "")
    private static let sample = "device-only-3f763f"
    private static func checkPayload(_ rows: SixStore.Rows, context: ModelContext) throws {
        let marker = Data(sample.utf8)
        for row in rows.values {
            if case .live(let data) = row, data.range(of: marker) != nil { throw CocoaError(.coderInvalidValue) }
        }
        let snapshot = CloudLibrary(library: try BackupService.makeBackup(in: context))
        let plan = try BackupTree.plan(snapshot)
        guard snapshot.library.variableDefinitions.allSatisfy({ $0.defaultValue.isEmpty }),
              plan.blocks.values.allSatisfy({ $0.range(of: marker) == nil }) else { throw CocoaError(.coderInvalidValue) }
    }
    static let directory = (mode == .backup ? URL.applicationSupportDirectory : FileManager.default.temporaryDirectory)
        .appendingPathComponent(suite, isDirectory: true)
    static let defaults: UserDefaults = {
        let preferences = UserDefaults(suiteName: suite)!
        if mode == .backup {
            preferences.set(false, forKey: "cloudSync.optIn.v1")
            if preferences.object(forKey: "PromptDock.backup.on") == nil {
                preferences.set(false, forKey: "PromptDock.backup.on")
            }
            if !backupSync { return preferences }
        }
        preferences.set(owner, forKey: "cloudSync.boundOwner")
        preferences.set(true, forKey: "cloudSync.optIn.v1")
        return preferences
    }()

    private struct Checkpoint: Codable {
        let owner: String
        let baseline: CloudLibrary
    }

    @MainActor private final class Bridge: ReviewBridge {
        let store: SixStore
        let withheld: String?
        var competing: SixStore.Rows = [:]
        private var server: SixStore.Rows = [:]

        init(store: SixStore, withheld: String?) {
            self.store = store
            self.withheld = withheld
        }

        // Opaque, per-revision simulator tokens. Never passed to CloudKit.
        private func fields(_ rows: SixStore.Rows) -> [String: Data] {
            rows.mapValues { _ in Data(UUID().uuidString.utf8) }
        }

        func flush() async throws {
            try store.capture()
            guard !BackupRehearsal.instance.offline else { throw URLError(.notConnectedToInternet) }
            if !competing.isEmpty {
                server.merge(competing) { _, new in new }
                try store.receive(competing, fields: fields(competing))
                competing.removeAll()
            }
            var rows = store.sendable
            if let withheld { rows.removeValue(forKey: withheld) }
            guard !rows.isEmpty else { return }
            if mode == .delete { try checkPayload(rows, context: store.context) }
            server.merge(rows) { _, new in new }
            try store.acknowledge(rows, fields: fields(rows))
            if mode == .delete, rows.contains(where: { key, row in key.hasPrefix("variable:") && row != .tombstone }) {
                defaults.set(defaults.integer(forKey: "confirmedVariables") + 1, forKey: "confirmedVariables")
            }
        }

        func verifyMissing(_ keys: Set<String>) async throws -> Set<String> {
            guard !BackupRehearsal.instance.offline else { throw URLError(.notConnectedToInternet) }
            let present = server.filter { keys.contains($0.key) }
            if !present.isEmpty { try store.receive(present, fields: fields(present)) }
            return keys.subtracting(present.keys)
        }
    }

    private static func startBackupSync(_ context: ModelContext) async throws {
        guard backupSync else { return }
        let url = directory.appendingPathComponent("PrivateSync-v1.json")
        let checkpoint: Checkpoint
        if FileManager.default.fileExists(atPath: url.path) {
            checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: url))
            guard checkpoint.owner == owner else { throw CocoaError(.coderInvalidValue) }
        } else {
            checkpoint = Checkpoint(owner: owner, baseline: CloudLibrary(library: try BackupService.makeBackup(in: context)))
            try JSONEncoder().encode(checkpoint).write(to: url, options: .atomic)
        }
        let session = try DailyRows(context: context, account: owner, baseline: checkpoint.baseline, pending: nil,
                                    candidate: nil, legacyRead: .missing)
        let sync = LibrarySync.shared
        sync.installReviewSession(session, bridge: Bridge(store: session.store, withheld: nil))
        await sync.run(context)
    }

    static func open() async throws -> ModelContainer {
        guard let mode else { throw CocoaError(.fileReadNoPermission) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("daily.store")
        let firstLaunch = !FileManager.default.fileExists(atPath: storeURL.path)
        let container = try MobileLibraryStore.open(storeURL: storeURL)
        let context = container.mainContext
        if mode == .backup {
            let env = ProcessInfo.processInfo.environment
            let cloud = BackupRehearsal.instance
            let shared = URL.applicationSupportDirectory.appendingPathComponent(sender, isDirectory: true)
            try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
            let restored = env["PD_REVIEW_VERIFY"] == "restored"
            try cloud.openBackupStore(at: shared.appendingPathComponent("fake-backup.json"),
                                      verify: restored || env["PD_REVIEW_VERIFY"] == "backup")
            if restored {
                let local = try BackupService.makeBackup(in: context).prompts
                guard receiver, !firstLaunch, let expected = cloud.saved?.library.prompts,
                      local.count == expected.count, expected.allSatisfy({ prompt in
                          local.contains { $0.title == prompt.title && $0.content == prompt.content }
                      }) else { throw CocoaError(.coderInvalidValue) }
                NSLog("Backup rehearsal verified restored prompt titles and contents")
            }
            if let seconds = Int(env["PD_REVIEW_ACCOUNT_AFTER"] ?? ""), (1...600).contains(seconds) {
                Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    NSLog("Backup rehearsal posting same-owner CKAccountChanged")
                    NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
                }
            }
            if !receiver && !firstLaunch && env["PD_REVIEW_EDIT"] == "1",
               let prompt = try context.fetch(FetchDescriptor<Prompt>()).first {
                prompt.content += "（示例更新）"
                try context.save()
            }
            if receiver || !firstLaunch {
                try await startBackupSync(context)
                return container
            }
        }
        let checkpointURL = directory.appendingPathComponent("PrivateSync-v1.json")
        if mode == .delete, FileManager.default.fileExists(atPath: checkpointURL.path) {
            struct Stored: Decodable { let owner: String; let baseline: CloudLibrary }
            let saved = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: checkpointURL))
            guard saved.owner == owner else { throw CocoaError(.coderInvalidValue) }
            let session = try DailyRows(context: context, account: owner, baseline: saved.baseline, pending: nil,
                                        candidate: nil, legacyRead: .missing)
            let bridge = Bridge(store: session.store, withheld: nil)
            let sync = LibrarySync.shared
            sync.installReviewSession(session, bridge: bridge)
            await sync.run(context)
            let current = try BackupService.makeBackup(in: context)
            try checkPayload(session.store.sendable, context: context)
            if let step = ProcessInfo.processInfo.environment["PD_REVIEW_VERIFY"] {
                guard let field = saved.baseline.library.variableDefinitions.first else { throw CocoaError(.coderInvalidValue) }
                let prompts = current.prompts.filter { $0.id == field.promptID }
                if step == "deleted" {
                    guard prompts.isEmpty, current.variableDefinitions.isEmpty, sync.savedDrafts.contains(where: { $0.prompt.id == field.promptID }) else { throw CocoaError(.coderInvalidValue) }
                } else if step == "restored" {
                    guard prompts.count == 1, prompts.first?.content == "请规划一次两天的山地骑行。",
                          current.variableDefinitions.count == 1, let local = current.variableDefinitions.first,
                          local.id == field.id, local.promptID == field.promptID, local.defaultValue == sample,
                          defaults.integer(forKey: "confirmedVariables") >= 2,
                          session.store.pending.isEmpty, sync.differences.isEmpty else { throw CocoaError(.coderInvalidValue) }
                }
            }
            return container
        }
        let title = mode == .backup ? "周末骑行 · \(UUID().uuidString.prefix(8))" : "周末骑行"
        let route = Prompt(title: title, category: "旅行", content: "请规划一次周末骑行。")
        let packing = Prompt(title: "旅行清单", category: "旅行", content: "整理周末徒步要带的物品。")
        context.insert(PromptCategory(name: "旅行", sortOrder: 0))
        let variableID = UUID()
        if mode == .delete {
            context.insert(TemplateVariableDefinition(id: variableID, promptID: route.id, name: "city", label: "城市", defaultValue: sample))
        }
        context.insert(route)
        context.insert(packing)
        try context.save()
        if mode == .backup {
            LibraryBackups.shared.noteUserCreatedPrompt()
            try await startBackupSync(context)
            return container
        }
        let baseline = CloudLibrary(library: try BackupService.makeBackup(in: context))
        let checkpoint = Checkpoint(owner: owner, baseline: baseline)
        try JSONEncoder().encode(checkpoint).write(to: directory.appendingPathComponent("PrivateSync-v1.json"), options: .atomic)
        let session = try DailyRows(context: context, account: owner, baseline: baseline, pending: nil,
                                    candidate: nil, legacyRead: .missing)
        let bridge = Bridge(store: session.store, withheld: mode == .partial ? "prompt:" + packing.id.uuidString : nil)
        let sync = LibrarySync.shared
        sync.installReviewSession(session, bridge: bridge)
        await sync.run(context)

        switch mode {
        case .auto, .partial, .backup:
            break
        case .offline:
            BackupRehearsal.instance.offline = true
            packing.content = "按晴天和雨天分别整理周末徒步要带的物品。"
            packing.updatedDate = .now
            try context.save()
            try session.store.capture()
            await sync.run(context)
            Task { @MainActor in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                BackupRehearsal.instance.offline = false
                await sync.run(context)
            }
        case .conflict, .delete, .merge:
            // Fork only after the initial receipts established a shared base.
            guard session.store.pending.isEmpty,
                  var remote = baseline.library.prompts.first(where: { $0.id == route.id })
            else { throw CocoaError(.coderInvalidValue) }
            route.content = "请规划一次两天的山地骑行。"
            route.updatedDate = .now
            try context.save()
            if mode == .delete {
                bridge.competing = ["prompt:" + route.id.uuidString: .tombstone, "variable:" + variableID.uuidString: .tombstone]
            } else {
                if mode == .merge { remote.title = "环湖骑行计划" }
                else { remote.content = "请规划一次半天的亲子骑行。" }
                remote.updatedDate = .now
                bridge.competing = try LegacyProjection.projectPending([remote.id: remote])
            }
            await sync.run(context)
        }
        return container
    }
}
#endif
