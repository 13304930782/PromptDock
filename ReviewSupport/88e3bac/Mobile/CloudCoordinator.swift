import CloudKit
import Combine
import SwiftData
import Foundation

@MainActor protocol LibraryTransport: AnyObject {
    func account() async throws -> String
    func read(account: String) async throws -> (CloudLibrary?, CKRecord?)
    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws
}
extension CloudTransport: LibraryTransport {}

@MainActor final class LibrarySync: ObservableObject {
    #if targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
    static let shared = LibrarySync(factory: { BackupRehearsal.instance })
    #else
    static let shared = LibrarySync()
    #endif
    @Published private(set) var enabled: Bool
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var failed = false
    var lastSuccess: Date? { defaults.object(forKey: preference + ".lastCheck") as? Date }
    private let defaults: UserDefaults
    private let directory: URL
    private let factory: @MainActor () -> any LibraryTransport
    private var observer: NSObjectProtocol?
    private var generation = UUID()
    private var manual: Task<Void, Never>?
    #if PD_MAIN_LAB
    private let syncOwnerKey = MainLabScope.syncOwnerKey
    private let preference = MainLabScope.directoryName + ".optIn"
    #else
    private let syncOwnerKey = "cloudSync.boundOwner"
    private let preference = "cloudSync.optIn.v1"
    #endif
    private enum Failure: Error { case changedAccount, changedStore, backup, absentRecord, unconfirmedWrite }
    private struct State: Codable {
        var owner: String
        var baseline: CloudLibrary?
        var pending: [UUID: PromptDockBackup.PromptRecord]? = nil
        // A candidate is not a baseline. Use only after an exact subsequent read.
        var candidate: CloudLibrary? = nil
    }
    private var checkpoint: URL { directory.appendingPathComponent("PrivateSync-v1.json") }

    init(defaults: UserDefaults = .standard,
         directory: URL = URL.applicationSupportDirectory.appendingPathComponent("PromptDock"),
         factory: @escaping @MainActor () -> any LibraryTransport = { CloudTransport() }) {
        self.defaults = defaults
        #if PD_MAIN_LAB
        self.directory = directory.appendingPathComponent(MainLabScope.directoryName)
        #else
        self.directory = directory
        #endif
        self.factory = factory
        enabled = defaults.bool(forKey: preference)
        observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.enabled else { return }
                self.accountChanged()
            }
        }
    }

    func enable(_ context: ModelContext) {
        guard !enabled, !busy else { return }
        do {
            guard !context.hasChanges else { throw Failure.changedStore }
            try backup(BackupService.makeBackup(in: context), initial: true)
        } catch {
            failed = true
            message = cloudText("无法完成本机备份，未开启同步。请保存更改并检查可用空间。", "Could not back up. Save changes and check free space. Sync remains off.")
            return
        }
        enabled = true
        // Never restore consent on relaunch until we know which Apple account it belongs to.
        syncNow(context)
    }

    func disable() {
        generation = UUID()
        manual?.cancel()
        manual = nil
        defaults.set(false, forKey: preference)
        enabled = false
        failed = false
        busy = false
        message = nil
    }

    private func accountChanged() {
        defaults.removeObject(forKey: preference + ".lastCheck")
        disable()
        failed = true
        message = cloudText("Apple 账户已更改。为防止混合资料，请切回原账户后重新开启。", "Apple Account changed. Switch back to the original account before enabling sync again.")
    }

    func syncNow(_ context: ModelContext) {
        guard enabled, !busy else { return }
        manual?.cancel()
        manual = Task { await run(context) }
    }

    // The SwiftUI task cancels this loop when the library is no longer active.
    func observe(_ context: ModelContext) async {
        while enabled && !Task.isCancelled {
            await run(context)
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
        }
    }

    private func backup(_ local: PromptDockBackup, initial: Bool) throws {
        let data = try BackupService.encode(local)
        guard data.count <= BackupService.maximumBackupByteCount else { throw Failure.backup }
        _ = try BackupService.decode(data)
        let folder = directory.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = initial ? "Before iCloud \(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json" : "Before latest iCloud merge.json"
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }

    private func verify(_ token: UUID) throws {
        guard generation == token, enabled, !Task.isCancelled else { throw CancellationError() }
    }

    func recoveryExclusions(for owner: String) throws -> Set<UUID> {
        guard FileManager.default.fileExists(atPath: checkpoint.path) else { return [] }
        return try state(for: owner).baseline?.tombstonedPromptIDs ?? []
    }

    private func state(for owner: String) throws -> State {
        guard !owner.isEmpty else { throw Failure.changedAccount }
        #if PD_MAIN_LAB
        let backupKey = MainLabScope.directoryName + ".backup.owner"
        #else
        let backupKey = "PromptDock.backup.owner"
        #endif
        if let bound = defaults.string(forKey: backupKey), bound != owner { throw Failure.changedAccount }
        if FileManager.default.fileExists(atPath: checkpoint.path) {
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: checkpoint))
            guard state.owner == owner else { throw Failure.changedAccount }
            return state
        }
        guard defaults.string(forKey: syncOwnerKey) == nil else { throw Failure.changedAccount }
        let fresh = State(owner: owner, baseline: nil)
        try JSONEncoder().encode(fresh).write(to: checkpoint, options: .atomic)
        defaults.set(owner, forKey: syncOwnerKey)
        return fresh
    }

    private func identical(_ a: PromptDockBackup, _ b: PromptDockBackup) -> Bool {
        var lhs = a
        lhs.createdAt = b.createdAt
        lhs.appVersion = b.appVersion
        lhs.prompts.sort { $0.id < $1.id }; lhs.categories.sort { $0.id < $1.id }
        lhs.tags.sort { $0.id < $1.id }; lhs.versions.sort { $0.id < $1.id }
        lhs.smartCollections.sort { $0.id < $1.id }; lhs.variableDefinitions.sort { $0.id < $1.id }
        var rhs = b
        rhs.prompts.sort { $0.id < $1.id }; rhs.categories.sort { $0.id < $1.id }
        rhs.tags.sort { $0.id < $1.id }; rhs.versions.sort { $0.id < $1.id }
        rhs.smartCollections.sort { $0.id < $1.id }; rhs.variableDefinitions.sort { $0.id < $1.id }
        return lhs == rhs
    }

    func run(_ context: ModelContext) async {
        guard enabled, !busy, !Task.isCancelled else { return }
        let token = generation
        busy = true
        failed = false
        message = nil
        defer { if token == generation { busy = false } }
        do {
            // CAS conflicts are normal. Re-read the latest change tag and the
            // current local store before each bounded attempt, never retry a
            // mutated CKRecord. Yield to the observer under sustained contention.
            for attempt in 0..<3 {
                try verify(token)
                do {
                    try await reconcile(context, token: token)
                    return
                } catch let error as CKError where error.code == .serverRecordChanged {
                    if attempt == 2 {
                        message = cloudText("等待下一次自动同步", "Waiting for the next automatic sync")
                        return
                    }
                    await Task.yield()
                }
            }
        } catch {
            guard generation == token else { return }
            if case Failure.changedAccount = error { accountChanged(); return }
            if !defaults.bool(forKey: preference) {
                disable()
                failed = true
                message = cloudText("无法确认 iCloud 账户，未开启同步。", "Couldn’t verify your iCloud account. Sync is off.")
                return
            }
            if error is CancellationError || Task.isCancelled { return }
            failed = true
            if case Failure.changedStore = error {
                message = cloudText("资料有新改动，将重新核对。", "New changes detected. Will check again.")
            } else if case Failure.unconfirmedWrite = error {
                message = cloudText("未确认上传，已保留本机内容。", "Upload not confirmed. Local content kept.")
            } else if case Failure.absentRecord = error {
                message = cloudText("未找到原有云端资料，已暂停写入。", "Original iCloud library missing. Writes paused.")
            } else {
                message = cloudText("未完成同步。请检查 iCloud 账户、网络和可用空间后重试。仍可在本机编辑。", "Sync incomplete. Check your iCloud account, connection and storage, then retry. You can still edit locally.")
            }
        }
    }

    private func reconcile(_ context: ModelContext, token: UUID) async throws {
        let cloud = factory()
        let owner = try await cloud.account()
        try verify(token)
        var previous = try state(for: owner)
        defaults.set(true, forKey: preference)
        let (remote, record) = try await cloud.read(account: owner)
        try verify(token)
        if let remote, let sent = previous.candidate, sent.sameContent(as: remote) {
            // Every row was already local when we submitted this revision.
            // Preserve edits/deletions made between an uncertain save and retry.
            previous.baseline = remote
        }
        if remote == nil, let history = previous.baseline {
            // Only an untouched Build 2 factory seed may start over. No reset
            // for deletions, pending edits, unknown history, or a failed read.
            // Always use create-if-absent, never overwrite a concurrent insert.
            guard record == nil, previous.pending == nil, previous.candidate == nil, history.isUntouchedSeed else {
                throw Failure.absentRecord
            }
            previous.baseline = nil
        }
        guard !context.hasChanges else { throw Failure.changedStore }
        let local = try BackupService.makeBackup(in: context)
        // A fresh install seeds built-in categories. These are not proof that a
        // cloud record exists. Never use this shortcut for an established library.
        if remote == nil, previous.baseline == nil, previous.pending?.isEmpty != false,
           CloudLibrary(library: local).isUntouchedSeed {
            message = cloudText("等待第一条提示词", "Waiting for your first prompt")
            return
        }
        let merged = try CloudLibrary.merge(base: previous.baseline, local: local, remote: remote, pending: previous.pending ?? [:])
        let desired = try merged.materialized(over: local)
        try BackupService.validate(desired)
        let apply = !identical(desired, local)
        if apply || remote == nil { try backup(local, initial: false) }
        if remote?.sameContent(as: merged) != true {
            // A cancelled or timed-out write can still have reached Apple. Journal only
            // new local IDs, not remote-only rows which have not been applied yet.
            let known = Set((previous.baseline?.library.prompts ?? []).map(\.id))
            let cloudIDs = Set((remote?.library.prompts ?? []).map(\.id))
            let localIDs = Set(local.prompts.map(\.id))
            var journal = previous
            var pending = (previous.pending ?? [:]).filter { cloudIDs.contains($0.key) }
            for row in merged.library.prompts where !known.contains(row.id) && !cloudIDs.contains(row.id) && localIDs.contains(row.id) {
                pending[row.id] = row
            }
            journal.pending = pending
            // A merge requiring local changes may contain unconsumed remote rows;
            // never infer deletions from their absence on this device.
            journal.candidate = apply ? nil : merged
            try JSONEncoder().encode(journal).write(to: checkpoint, options: .atomic)
            try verify(token)
            try await cloud.write(merged, replacing: record, account: owner)
            try verify(token)
            // Don't advance the checkpoint or touch local rows based only on
            // operation completion. Re-fetch the same account's exact record ID.
            let (confirmed, confirmation) = try await cloud.read(account: owner)
            try verify(token)
            guard confirmation != nil, let confirmed else { throw Failure.unconfirmedWrite }
            guard confirmed.sameContent(as: merged) else { throw CKError(.serverRecordChanged) }
        }
        try verify(token)
        let current = try await cloud.account()
        try verify(token)
        guard owner == current else { throw Failure.changedAccount }
        guard !context.hasChanges, try identical(BackupService.makeBackup(in: context), local) else { throw Failure.changedStore }
        if apply { try CloudApply.apply(desired, to: context) }
        if previous.baseline?.sameContent(as: merged) != true || previous.pending != nil || remote?.sameContent(as: merged) != true {
            let data = try JSONEncoder().encode(State(owner: owner, baseline: merged))
            try data.write(to: checkpoint, options: .atomic)
        }
        defaults.set(Date(), forKey: preference + ".lastCheck")
        let time = Date().formatted(date: .omitted, time: .shortened)
        message = cloudText("上次与 iCloud 核对：\(time)", "Last checked with iCloud: \(time)")
    }
}
