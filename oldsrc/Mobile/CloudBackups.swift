import CloudKit
import OSLog
import Foundation
import Combine
import SwiftData

/// Head is independent of sync. Empty means an intentional clear, never a
/// fallback to the archive. Historical versions require explicit selection.
@MainActor protocol BackupStore: CloudArchiveTransport {
    func current(account: String) async throws -> (CloudLibrary?, CKRecord?)
    func publish(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws
}

@MainActor protocol IncrementalBackupStore: BackupStore {
    func archiveIncrementally(_ value: CloudLibrary, account: String) async throws -> [CloudSnapshot]
    func publishIncrementally(_ value: CloudLibrary, replacing: CKRecord?, account: String) async throws
}

@MainActor final class LibraryBackups: ObservableObject {
    #if OFFLINE_APP
    static let shared = LibraryBackups(defaults: Lab.prefs, directory: LabRecord.root, factory: { FakeBackup.shared })
    #elseif targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
    static let shared = ReviewRehearsal.enabled ? LibraryBackups(defaults: ReviewRehearsal.defaults, directory: ReviewRehearsal.directory, factory: { BackupRehearsal.instance }) : LibraryBackups(factory: { BackupRehearsal.instance })
    #else
    static let shared = LibraryBackups()
    #endif
    @Published private(set) var automatic: Bool
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var versions: [CloudSnapshot] = []
    @Published private(set) var lastBackup: Date?
    @Published private(set) var verifiedAt: Date?
    @Published private(set) var manualResult: String?
    @Published private(set) var manualFailed = false
    @Published private(set) var accountReady = false
    @Published private(set) var accountIssue: String?
    @Published private var dismissed = false
    private var presenting = false
    @Published private(set) var unconfirmed = false
    // Only fixed labels and aggregate numbers cross this boundary. The random
    // operation ID is not a model, account, record or snapshot identifier.
    var diagnosticSink: ((String) -> Void)?
    private final class Trace {
        private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PromptDock", category: "PromptDockBackup")
        let op = UUID().uuidString
        let trigger: String
        let sink: ((String) -> Void)?
        let start = Date()
        var rows = 0, bytes = 0, code = 0
        var commit = "no", receipt = false, retry = "none", validation = "pending"
        var result = "skipped"
        var stage = "begin" { didSet { emit("running") } }
        init(_ trigger: String, _ sink: ((String) -> Void)?) {
            self.trigger = trigger; self.sink = sink; emit("start")
        }
        func fault(_ error: Error) {
            if case CloudTransport.Failure.archiveRead(let cause) = error { fault(cause); return }
            if let ck = error as? CKError {
                code = ck.code.rawValue
                switch ck.code {
                case .serviceUnavailable, .requestRateLimited, .zoneBusy, .networkFailure, .networkUnavailable: retry = "later"
                case .quotaExceeded, .notAuthenticated: retry = "action"
                default: retry = "check"
                }
            } else if error is URLError { retry = "later" }
            if error is CancellationError { result = "cancelled" }
        }
        func emit(_ outcome: String) {
            let line = "op=\(op) trigger=\(trigger) stage=\(stage) result=\(outcome) start=\(Int(start.timeIntervalSince1970)) time=\(Int(Date().timeIntervalSince1970)) ms=\(Int(Date().timeIntervalSince(start)*1000)) rows=\(rows) bytes=\(bytes) check=\(validation) cancel=\(Task.isCancelled || result == "cancelled") ck=\(code) retry=\(retry) commit=\(commit) receipt=\(receipt)"
            Self.log.notice("\(line, privacy: .public)")
            sink?(line)
        }
    }
    private var manualInFlight = false
    private var checkingID: String? {
        get { defaults.string(forKey: key + "verificationID") }
        set { defaults.set(newValue, forKey: key + "verificationID") }
    }
    // Only a status code is retained. Localized messages are reconstructed
    // after validating the original account, never from another account’s data.
    private enum Outcome: String { case saved, reused, history, failed, quota }
    private func rememberOutcome(_ outcome: Outcome) {
        defaults.set(outcome.rawValue, forKey: key + "result")
    }
    private func restoreOutcome() {
        guard let code = defaults.string(forKey: key + "result"), let result = Outcome(rawValue: code) else { return }
        manualFailed = result == .failed || result == .quota
        switch result {
        case .failed: manualResult = cloudText("上次备份失败，请重试。", "The last backup failed. Try again.")
        case .quota: manualResult = cloudText("上次备份失败。iCloud 空间不足，请腾出空间后重试。", "The last backup failed. Free up iCloud storage and try again.")
        case .saved: manualResult = cloudText("上次已备份到 iCloud。", "Last backup saved to iCloud.")
        case .reused: manualResult = cloudText("上次内容没有变化，已沿用之前的备份。", "No changes on the last attempt. Kept the previous backup.")
        case .history: manualResult = cloudText("上次已在备份记录中核实。", "Last backup verified in backup history.")
        }
    }
    private var uncertainMessage: String { cloudText("暂时无法确认本次备份是否成功。", "Couldn’t verify whether this backup was saved.") }
    private func pendingVerification() {
        unconfirmed = true; manualFailed = true; manualResult = uncertainMessage
    }
    private func finishVerification() {
        unconfirmed = false; checkingID = nil
        manualFailed = false; manualResult = nil
    }
    // Read-only retry. Never copy the phone over the head or rotate history
    // merely because an acknowledgement was lost. Bind evidence to the exact
    // prior revision and compare with the current committed local projection.
    func verifyPending(in context: ModelContext) async {
        guard !busy else { return }
        let trace = Trace("verify", diagnosticSink)
        trace.commit = "unknown"; trace.result = "unconfirmed"; trace.stage = "reconcile"
        defer { trace.emit(trace.result) }
        let token = UUID(); generation = token
        busy = true; error = nil; message = cloudText("正在验证备份…", "Verifying backup…")
        defer { if generation == token { busy = false; message = nil } }
        do {
            let cloud = factory(), account = try await owner(cloud, token, context: context)
            let local = try BackupService.makeBackup(in: context)
            let list = try await cloud.snapshots(account: account)
            guard try await owner(cloud, token) == account else { throw Problem.wrongOwner }
            guard let id = checkingID, let item = list.first(where: { $0.id == id }) else {
                trace.result = "notVisible"; trace.retry = "check"
                finishVerification(); rememberOutcome(.failed); manualFailed = true
                manualResult = cloudText("未找到本次备份。请重试备份。", "Backup not found. Retry Backup.")
                error = manualResult; return
            }
            let saved = try await cloud.snapshot(item, account: account)
            try check(token)
            _ = try saved.materialized(over: local)
            guard try await cloud.snapshots(account: account).contains(where: { $0.id == id && $0.date == item.date }),
                  try await owner(cloud, token) == account else { throw Problem.notConfirmed }
            trace.commit = "visible"
            guard saved.sameContent(as: CloudLibrary(library: local)), try unchanged(local, in: context), try committed(local, in: context) else {
                finishVerification(); rememberOutcome(.failed); manualFailed = true
                manualResult = cloudText("备份与本机内容不同，请重试备份。", "Backup differs from local content. Retry Backup.")
                error = manualResult; return
            }
            trace.receipt = true; trace.result = "verifiedHistory"; trace.validation = "valid"
            finishVerification(); rememberOutcome(.history); update(list)
            verifiedAt = item.date; defaults.set(item.date, forKey: key + "verifiedAt")
            manualResult = cloudText("已核实备份，可从备份记录恢复。", "Verified in backup history.")
        } catch {
            trace.fault(error)
            fail(classified(error, fallback: .notConfirmed), token: token)
        }
    }
    private var probing = false
    var offerAutomatic: Bool {
        accountReady && !automatic && !busy && !initial && error == nil && !manualFailed && !dismissed &&
        defaults.bool(forKey: key + "offerEligible") && defaults.object(forKey: key + "userChoice") == nil &&
        (presenting || !defaults.bool(forKey: key + "offered"))
    }
    func noteUserCreatedPrompt() {
        guard !defaults.bool(forKey: key + "offerEligible") else { return }
        objectWillChange.send()
        defaults.set(true, forKey: key + "offerEligible")
    }
    func noteOfferDisplayed() {
        guard offerAutomatic else { return }
        presenting = true
        defaults.set(true, forKey: key + "offered")
    }
    func dismissOffer() {
        presenting = false; dismissed = true
        defaults.set(true, forKey: key + "offered")
    }
    private let defaults: UserDefaults
    private let folder: URL
    private let factory: @MainActor () -> any BackupStore
    private var generation = UUID()
    private var observer: AnyCancellable?
    private struct Preview {
        let item: CloudSnapshot
        let snapshot: CloudLibrary
        let local: PromptDockBackup
        let excluded: Set<UUID>
        let evidence: DailyRecoveryEvidence
        let reusable: Set<String>
        let standalone: Bool
        let account: String
        let context: ModelContext
    }
    private var previewed: Preview?
    private enum Problem: Error { case quota, changed, wrongOwner, unavailable, readFailed, cloudSave, localSave, validation, notConfirmed }
    #if PD_MAIN_LAB
    private let syncOptInKey = MainLabScope.directoryName + ".optIn"
    private let syncOwnerKey = MainLabScope.syncOwnerKey
    private let key = MainLabScope.directoryName + ".backup."
    #else
    private let syncOptInKey = "cloudSync.optIn.v1"
    private let syncOwnerKey = "cloudSync.boundOwner"
    private let key = "PromptDock.backup."
    #endif
    private var receipt: URL { folder.appendingPathComponent("confirmed.json") }
    var checkingInitial: Bool { initial && error == nil }
    private var pending: URL { folder.appendingPathComponent("first-download.json") }
    // A nonempty receipt alone cannot distinguish a deliberate deletion from
    // opening a replacement (empty) store under the same preferences.
    private struct Anchor: Codable {
        let id: UUID
        let model: PersistentIdentifier
        @MainActor init?(_ context: ModelContext) throws {
            var query = FetchDescriptor<PromptCategory>()
            query.fetchLimit = 1
            guard let category = try context.fetch(query).first else { return nil }
            id = category.id
            model = category.persistentModelID
        }
        @MainActor func survives(in context: ModelContext) throws -> Bool {
            try context.fetch(FetchDescriptor<PromptCategory>()).contains { $0.id == id && $0.persistentModelID == model }
        }
    }
    private struct Bootstrap: Codable {
        let originalHead: CloudLibrary?
        let downloaded: Bool
        let downloadedIDs: Set<UUID>?
        let anchor: Anchor?
        let account: String?
    }
    private struct Receipt: Codable {
        let value: CloudLibrary
        let account: String
        let anchor: Anchor?
        let confirmed: Date?
    }
    private func previous(account: String) throws -> Receipt? {
        guard FileManager.default.fileExists(atPath: receipt.path) else { return nil }
        let data = try Data(contentsOf: receipt)
        if let saved = try? JSONDecoder().decode(Receipt.self, from: data) {
            guard saved.account == account else { throw Problem.wrongOwner }
            return saved
        }
        // Legacy receipts remain useful for comparisons, not as evidence of
        // a deletion or a new confirmation.
        return Receipt(value: try JSONDecoder().decode(CloudLibrary.self, from: data),
                       account: account, anchor: nil, confirmed: nil)
    }
    private var initial: Bool { defaults.bool(forKey: key + "download") }
    init(defaults: UserDefaults = .standard, directory: URL = .applicationSupportDirectory,
         factory: @escaping @MainActor () -> any BackupStore = { CloudTransport() }) {
        #if OFFLINE_APP
        Lab.log("backup.init")
        #endif
        self.defaults = defaults
        self.folder = directory.appendingPathComponent(key + "private", isDirectory: true)
        #if OFFLINE_APP
        Lab.log("factory.bound")
        #endif
        self.factory = factory
        automatic = defaults.bool(forKey: key + "on")
        lastBackup = defaults.object(forKey: key + "date") as? Date
        verifiedAt = defaults.object(forKey: key + "verifiedAt") as? Date
        observer = NotificationCenter.default.publisher(for: .CKAccountChanged).sink { [weak self] _ in
            Task { @MainActor in await self?.recheckAccount() }
        }
    }

    // Read-only display check: an earlier success does not cover unsaved edits.
    func matchesVerifiedLibrary(_ context: ModelContext) -> Bool {
        guard let verifiedAt, !context.hasChanges,
              let account = defaults.string(forKey: key + "owner"),
              let saved = try? previous(account: account), saved.confirmed == verifiedAt,
              let local = try? BackupService.makeBackup(in: context), !local.prompts.isEmpty else { return false }
        return saved.value.sameContent(as: CloudLibrary(library: local))
    }

    // Compare the actual local data, including device-only variable defaults.
    // A cloud projection alone would hide edits to those fields.
    private func unchanged(_ local: PromptDockBackup, in context: ModelContext) throws -> Bool {
        guard !context.hasChanges else { return false }
        var current = try BackupService.makeBackup(in: context)
        current.createdAt = local.createdAt
        return current == local
    }

    // A different context may have saved while this one still holds cached
    // models. Before any whole-library apply, also check a fresh disk view.
    private func committed(_ local: PromptDockBackup, in context: ModelContext) throws -> Bool {
        let saved = try BackupService.makeBackup(in: ModelContext(context.container))
        guard CloudLibrary(library: saved).sameContent(as: CloudLibrary(library: local)) else { return false }
        return saved.variableDefinitions.sorted { $0.id.uuidString < $1.id.uuidString }
            == local.variableDefinitions.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func exclusions(_ context: ModelContext, account: String) throws -> Set<UUID> {
        var ids = defaults === UserDefaults.standard ? try LibrarySync.shared.recoveryExclusions(for: account) : []
        if supportsJournal(context) {
            ids.formUnion(try SixStore.dailyExclusions(in: context, account: account))
        }
        return ids
    }

    private func supportsJournal(_ context: ModelContext) -> Bool {
        context.container.schema.entities.contains { $0.name == String(describing: ProbeJournal.self) }
    }

    // Sync marks itself enabled before account verification persists consent. A
    // journal remains authoritative even after sync is disabled or defaults reset.
    private func allowsInitialDownload(_ context: ModelContext) throws -> Bool {
        guard defaults.object(forKey: syncOwnerKey) == nil, !defaults.bool(forKey: syncOptInKey) else { return false }
        if defaults === UserDefaults.standard, LibrarySync.shared.enabled || LibrarySync.shared.busy { return false }
        guard supportsJournal(context) else { return true }
        return try context.fetchCount(FetchDescriptor<ProbeJournal>()) == 0
    }

    func prepare(_ context: ModelContext) {
        #if OFFLINE_APP
        Lab.log("prepare")
        #endif
        // Only an upgrade can infer eligibility from existing committed prompts.
        // Persist false before discovery or sync can populate a fresh library.
        if defaults.object(forKey: key + "offerEligible") == nil {
            let committed = ModelContext(context.container)
            let count = (try? committed.fetchCount(FetchDescriptor<Prompt>())) ?? 0
            defaults.set(count > 0, forKey: key + "offerEligible")
        }
        guard defaults.object(forKey: key + "on") == nil, !context.hasChanges,
              let local = try? BackupService.makeBackup(in: context) else { return }
        let fresh = CloudLibrary(library: local).isUntouchedSeed && defaults.object(forKey: syncOwnerKey) == nil && !FileManager.default.fileExists(atPath: receipt.path)
        defaults.set(fresh && (try? allowsInitialDownload(context)) == true, forKey: key + "download")
        defaults.set(false, forKey: key + "on")
        automatic = false
    }

    func setAutomatic(_ value: Bool, in context: ModelContext) {
        #if OFFLINE_APP
        guard Lab.gate("toggle") else { return }
        #endif
        guard !busy || !value else { return }
        if !manualInFlight { generation = UUID(); busy = false; previewed = nil }
        dismissOffer()
        defaults.set(value, forKey: key + "on")
        defaults.set(value, forKey: key + "userChoice")
        defaults.set(false, forKey: key + "download")
        automatic = value; message = nil; error = nil
        if value { Task { if automatic { await run(context, automaticPass: true) } } }
    }

    // Discovery is independent of consent. Read an existing backup only into a
    // still-untouched seed, never publish a replacement or a history entry.
    func discover(in context: ModelContext) async {
        #if OFFLINE_APP
        guard Lab.gate("discovery") else { return }
        #endif
        prepare(context)
        guard initial, !automatic else { return }
        await run(context, automaticPass: true, discoveryOnly: true)
    }
    func probeAccount(in context: ModelContext) async {
        #if OFFLINE_APP
        guard Lab.gate("probe") else { return }
        #endif
        guard !busy, !probing else { return }
        probing = true; defer { probing = false }
        let token = generation
        do { _ = try await owner(factory(), token, context: context, bind: false) }
        catch {
            guard generation == token, !busy, !Task.isCancelled else { return }
            fail(classified(error, fallback: .unavailable), token: token)
        }
    }
    func observeAvailability(_ context: ModelContext) async {
        #if OFFLINE_APP
        guard Lab.gate("availability") else { return }
        #endif
        while !Task.isCancelled {
            if !automatic && initial { await discover(in: context) }
            else if !accountReady || !automatic { await probeAccount(in: context) }
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
        }
    }
    // A notification invalidates every in-flight result, even A → B → A. It is
    // not proof of a different owner. Only a new transport may reestablish trust.
    func recheckAccount() async {
        #if OFFLINE_APP
        guard Lab.gate("wake") else { accountChanged(); return }
        #endif
        let interrupted = manualInFlight
        let token = UUID(); generation = token
        busy = false; manualInFlight = false; versions = []; previewed = nil
        message = nil; manualResult = nil; manualFailed = false
        if error == accountIssue { error = nil }
        accountReady = false; accountIssue = nil
        do {
            _ = try await owner(factory(), token, bind: false)
            guard generation == token else { return }
            if interrupted && checkingID == nil { interruptedBackup() }
        } catch {
            guard generation == token else { return }
            fail(classified(error, fallback: .unavailable), token: token)
            if interrupted { manualFailed = true; manualResult = self.error }
        }
    }
    private func interruptedBackup() {
        manualFailed = true
        manualResult = cloudText("本次备份中断，未能确认。请重试备份。", "Backup interrupted. Retry to verify it.")
        error = manualResult
    }
    private func accountChanged() {
        generation = UUID(); busy = false; versions = []; lastBackup = nil; previewed = nil
        verifiedAt = nil; manualResult = nil; manualFailed = false; manualInFlight = false
        unconfirmed = false; message = nil; accountReady = false
    }

    private func check(_ token: UUID) throws {
        try Task.checkCancellation()
        #if OFFLINE_APP
        guard Lab.shared.started else { throw CancellationError() }
        #endif
        guard token == generation else { throw CancellationError() }
    }
    private func owner(_ cloud: any BackupStore, _ token: UUID, context: ModelContext? = nil, bind: Bool = true) async throws -> String {
        let name: String
        do { name = try await cloud.account() } catch { throw classified(error, fallback: .unavailable) }
        try check(token)
        guard !name.isEmpty else { throw Problem.unavailable }
        for k in [key + "owner", syncOwnerKey] {
            if let bound = defaults.string(forKey: k), bound != name { throw Problem.wrongOwner }
        }
        if let context, defaults.string(forKey: syncOwnerKey) == nil {
            // Preferences may have been reset while a private journal survived.
            do { _ = try exclusions(context, account: name) }
            catch { throw Problem.validation }
        }
        if bind { defaults.set(name, forKey: key + "owner") }
        if !accountReady {
            if error == accountIssue { error = nil }
            if manualResult == accountIssue { manualResult = nil; manualFailed = false }
            accountReady = true; accountIssue = nil
            if checkingID != nil { pendingVerification() }
            if defaults.string(forKey: key + "owner") == name {
                verifiedAt = defaults.object(forKey: key + "verifiedAt") as? Date
                lastBackup = defaults.object(forKey: key + "date") as? Date
                if checkingID == nil { restoreOutcome() }
            }
        }
        return name
    }
    private func update(_ items: [CloudSnapshot]) {
        versions = items
        if let date = items.first?.date { lastBackup = date; defaults.set(date, forKey: key + "date") }
    }
    private func classified(_ issue: Error, fallback: Problem) -> Error {
        if issue is Problem || issue is CancellationError { return issue }
        let code = (issue as? CKError)?.code
        if code == .quotaExceeded { return Problem.quota }
        if code == .operationCancelled || (issue as? URLError)?.code == .cancelled { return CancellationError() }
        if code == .notAuthenticated || code == .accountTemporarilyUnavailable { return Problem.unavailable }
        if let failure = issue as? CloudTransport.Failure {
            switch failure {
            case .archiveRead(let cause): return classified(cause, fallback: .readFailed)
            case .staleAccount: return Problem.wrongOwner
            case .unavailableAccount: return Problem.unavailable
            case .invalidCandidate: return Problem.validation
            case .localStaging: return Problem.localSave
            default: break
            }
        }
        return fallback
    }
    private func fail(_ issue: Error, token: UUID) {
        guard generation == token else { return }
        message = nil
        guard !Task.isCancelled, !(issue is CancellationError) else { return }
        switch issue as? Problem {
        case .quota:
            error = cloudText("本次备份失败。iCloud 空间不足，请腾出空间后重试。", "Backup failed. Free up iCloud storage and try again.")
        case .wrongOwner:
            accountChanged()
            error = cloudText("请切回原 Apple 账号。", "Switch back to your original Apple Account.")
            accountIssue = error; manualResult = error; manualFailed = true
        case .unavailable:
            accountReady = false; versions = []; previewed = nil
            error = cloudText("暂时无法确认 iCloud 账户。", "Can’t verify the iCloud account right now.")
            accountIssue = error
        case .changed:
            error = cloudText("数据已更改，请重试。", "The data changed. Please retry.")
        case .readFailed:
            error = cloudText("无法读取 iCloud 备份，请重试。", "Couldn’t read the iCloud backup. Please retry.")
        case .cloudSave:
            error = cloudText("无法将备份写入 iCloud，请重试。", "Couldn’t save the backup to iCloud. Please retry.")
        case .notConfirmed:
            pendingVerification(); error = uncertainMessage
        case .localSave:
            error = cloudText("无法在本机保存备份数据，请重试。", "Couldn’t save backup data on this device. Please retry.")
        case .validation:
            error = cloudText("无法读取或验证本机备份数据。", "Couldn’t read or validate backup data on this device.")
        case nil:
            error = cloudText("本次操作未完成，请重试。", "Couldn’t finish. Please retry.")
        }
    }
    func observe(_ context: ModelContext) async {
        #if OFFLINE_APP
        guard Lab.gate("schedule") else { return }
        #endif
        while automatic && !Task.isCancelled {
            await run(context, automaticPass: true)
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
        }
    }
    func run(_ context: ModelContext, automaticPass: Bool = false, discoveryOnly: Bool = false) async {
        #if OFFLINE_APP
        guard Lab.gate(discoveryOnly ? "lookup" : automaticPass ? "automatic" : "manual") else { return }
        #endif
        let trace = Trace(discoveryOnly ? "discovery" : automaticPass ? "automatic" : "manual", diagnosticSink)
        defer { trace.emit(Task.isCancelled ? "cancelled" : trace.result) }
        guard !automaticPass || automatic || discoveryOnly else { trace.result = "off"; return }
        if automaticPass && !discoveryOnly && checkingID != nil {
            await verifyPending(in: context)
            if checkingID != nil || busy || !automatic || Task.isCancelled { return }
        }
        guard !busy, !Task.isCancelled else { trace.result = "busy"; return }
        if !automaticPass { manualResult = nil; manualFailed = false }
        trace.stage = "local"
        guard !context.hasChanges else {
            trace.result = "unsaved"; trace.retry = "later"
            if !automaticPass {
                message = nil
                if accountReady { rememberOutcome(.failed) }
                error = cloudText("本机更改尚未保存，请稍后重试。", "Local changes haven’t saved yet. Try again shortly.")
                manualResult = error; manualFailed = true
            }
            return
        }
        generation = UUID()
        let token = generation
        busy = true; error = nil
        message = cloudText("正在检查 iCloud 备份…", "Checking for iCloud backups…")
        manualInFlight = !automaticPass
        defer {
            if generation == token {
                busy = false; manualInFlight = false
                if !automaticPass {
                    manualFailed = error != nil || message == nil
                    manualResult = error ?? message ?? uncertainMessage
                    if manualFailed && checkingID != nil && error == nil { pendingVerification() }
                }
            }
        }
        do {
            var local = try BackupService.makeBackup(in: context)
            // A pre-fix library can still have orphaned references. Do not stage,
            // rotate, or silently repair the original while checking it.
            trace.rows = local.prompts.count + local.versions.count + local.categories.count + local.tags.count + local.smartCollections.count + local.variableDefinitions.count
            trace.stage = "validate"
            do { try LibraryBackupValidation.validate(local); trace.validation = "valid" }
            catch {
                trace.validation = "invalid"; trace.result = "invalidLibrary"; trace.retry = "action"
                for (kind, count) in LibraryBackupValidation.issues(in: local).sorted(by: { $0.key < $1.key }) {
                    trace.emit("issue_\(kind)_\(count)")
                }
                if accountReady { rememberOutcome(.failed) }
                fail(Problem.validation, token: token)
                self.error = cloudText("本机资料未通过完整性检查，已停止备份。本机资料和已有备份未改动。",
                                  "This library failed its integrity check. Backup stopped without changing your library or backups.")
                return
            }
            if initial {
                // A delayed first pass isn't permission to merge into an edited
                // library. Only the untouched seed is safe to replace.
                let eligible = try allowsInitialDownload(context) && CloudLibrary(library: local).isUntouchedSeed
                    && !FileManager.default.fileExists(atPath: receipt.path)
                if !eligible { defaults.set(false, forKey: key + "download") }
            }
            trace.stage = "account"
            let cloud = factory(), account = try await owner(cloud, token, context: context)
            if discoveryOnly && !initial { message = nil; return }
            do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            catch { trace.fault(error); throw classified(error, fallback: .localSave) }
            trace.stage = "localReceipt"
            let saved = try previous(account: account)
            let prior = saved?.value
            if automaticPass, !initial, !FileManager.default.fileExists(atPath: pending.path), let prior, (saved?.confirmed != nil || prior.library.prompts.isEmpty), prior.sameContent(as: CloudLibrary(library: local)) {
                message = nil; return
            }
            trace.stage = "readHead"
            let head: CloudLibrary?, record: CKRecord?
            do {
                (head, record) = try await cloud.current(account: account)
                #if OFFLINE_APP
                guard Lab.shared.started, generation == token else {
                    Lab.log("consumer.rejected"); throw CancellationError()
                }
                Lab.log("consumer.accepted")
                #endif
            }
            catch { trace.fault(error); throw classified(error, fallback: .readFailed) }
            guard try await owner(cloud, token) == account, try unchanged(local, in: context) else { throw Problem.changed }
            var bootstrap = FileManager.default.fileExists(atPath: pending.path) ? try JSONDecoder().decode(Bootstrap.self, from: Data(contentsOf: pending)) : nil
            if let bound = bootstrap?.account, bound != account { throw Problem.wrongOwner }
            if initial && bootstrap == nil {
                message = cloudText("正在从 iCloud 下载提示词…", "Downloading prompts from iCloud…")
                // A pre-backup installation may have only the current sync record.
                trace.stage = "initialRead"
                var source = head
                do {
                    if source == nil {
                        let legacy = try await cloud.read(account: account).0
                        try check(token)
                        source = legacy
                        if legacy == nil, let latest = try await cloud.snapshots(account: account).first {
                            let archived = try await cloud.snapshot(latest, account: account)
                            guard !archived.library.prompts.isEmpty,
                                  try await cloud.snapshots(account: account).first?.id == latest.id else { throw Problem.changed }
                            source = archived
                        }
                        guard try await cloud.read(account: account).0 == legacy else { throw Problem.changed }
                    }
                    // Recheck even a miss: a new head (including an intentional
                    // clear) takes precedence over legacy/history downloads.
                    guard try await cloud.current(account: account).0 == head else { throw Problem.changed }
                } catch { trace.fault(error); throw classified(error, fallback: .readFailed) }
                guard try await owner(cloud, token) == account, try unchanged(local, in: context) else { throw Problem.changed }
                // A daily session may have started during any of the cloud reads.
                guard try allowsInitialDownload(context) else {
                    defaults.set(false, forKey: key + "download")
                    message = nil
                    return
                }
                if let source, !source.library.prompts.isEmpty {
                    guard try committed(local, in: context),
                          try exclusions(context, account: account).isDisjoint(with: source.library.prompts.map(\.id)) else { throw Problem.changed }
                    let result = try source.materialized(over: local)
                    do {
                        try safety(local)
                        try CloudApply.apply(result, to: context)
                        local = try BackupService.makeBackup(in: context)
                        guard !local.prompts.isEmpty, Set(local.prompts.map(\.id)) == Set(result.prompts.map(\.id)) else { throw Problem.localSave }
                    } catch { trace.fault(error); throw classified(error, fallback: .localSave) }
                }
                if discoveryOnly {
                    defaults.set(false, forKey: key + "download")
                    message = nil; return
                }
                bootstrap = Bootstrap(originalHead: head, downloaded: source?.library.prompts.isEmpty == false,
                                      downloadedIDs: Set(local.prompts.map(\.id)), anchor: try Anchor(context), account: account)
                do { try JSONEncoder().encode(bootstrap).write(to: pending, options: .atomic) }
                catch { trace.fault(error); throw classified(error, fallback: .localSave) }
                defaults.set(false, forKey: key + "download")
            }
            try check(token)
            if discoveryOnly { defaults.set(false, forKey: key + "download"); message = nil; return }
            guard !context.hasChanges else { throw Problem.changed }
            trace.stage = "compare"
            let value = CloudLibrary(library: local)
            trace.bytes = (try? JSONEncoder().encode(value).count) ?? 0
            let baseline = bootstrap?.originalHead ?? prior
            // An empty first pass records a local receipt but deliberately creates no
            // cloud head. The first edit must be allowed to create it. A real head
            // (including an intentional clear) still requires an exact baseline.
            let matchesBaseline: Bool
            if let head {
                matchesBaseline = baseline.map { head.sameContent(as: $0) } ?? false
            } else {
                matchesBaseline = baseline?.library.prompts.isEmpty ?? true
            }
            let matchesHead = head?.sameContent(as: value) == true
            let pendingClear = bootstrap?.downloaded == true || prior?.library.prompts.isEmpty == false
            let canPublish = !matchesHead && matchesBaseline && (!local.prompts.isEmpty || pendingClear)
            // Never advance another device’s newer head from a stale local copy.
            // Preserve local edits as manual-only history until current agrees.
            let diverged = !matchesHead && !matchesBaseline && !(local.prompts.isEmpty && head?.library.prompts.isEmpty == true)

            // History-only confirmations cannot advance the download baseline.
            // Recheck that exact entry instead of letting two divergent peers
            // push each other out of the seven recovery slots on every timer.
            if automaticPass, diverged, !local.prompts.isEmpty,
               let id = defaults.string(forKey: key + "historyOnlyID") {
                do {
                    let visible = try await cloud.snapshots(account: account)
                    if let item = visible.first(where: { $0.id == id }),
                       try await cloud.snapshot(item, account: account).sameContent(as: value) {
                        guard try await owner(cloud, token) == account, try unchanged(local, in: context),
                              try committed(local, in: context) else { throw Problem.changed }
                        message = nil; return
                    }
                } catch { trace.fault(error); throw classified(error, fallback: .readFailed) }
            }
            let incremental = automaticPass ? cloud as? any IncrementalBackupStore : nil
            let list: [CloudSnapshot]
            if local.prompts.isEmpty {
                do { list = try await cloud.snapshots(account: account) }
                catch { trace.fault(error); throw classified(error, fallback: .readFailed) }
            } else {
                message = cloudText("正在备份到 iCloud…", "Backing up to iCloud…")
                do {
                    trace.stage = "archive"
                    if let incremental { list = try await incremental.archiveIncrementally(value, account: account) }
                    else { list = try await cloud.archive(value, account: account) }
                }
                catch { trace.fault(error); throw classified(error, fallback: .cloudSave) }
                try check(token)
                guard let item = list.first else { throw Problem.cloudSave }
                checkingID = item.id
                if !automaticPass {
                    // Verify the same revision the recovery list will actually open.
                    // A save acknowledgement or matching download head alone is not enough.
                    message = cloudText("正在验证备份…", "Verifying backup…")
                    do {
                        guard try await owner(cloud, token) == account else { throw Problem.wrongOwner }
                        trace.stage = "readback"
                        let recovered = try await cloud.snapshot(item, account: account)
                        try check(token)
                        guard recovered.sameContent(as: value) else { throw Problem.notConfirmed }
                        _ = try recovered.materialized(over: local)
                    } catch { trace.fault(error); throw classified(error, fallback: .notConfirmed) }
                }
            }
            guard try await owner(cloud, token) == account else { throw Problem.wrongOwner }
            // A tagged replace is already conditional on that exact revision.
            // Without CAS evidence (including a miss), re-read after archiving.
            if matchesHead || (canPublish && record?.recordChangeTag == nil) {
                let checked: CloudLibrary?, revision: CKRecord?
                do { (checked, revision) = try await cloud.current(account: account) }
                catch { trace.fault(error); throw classified(error, fallback: .readFailed) }
                guard try await owner(cloud, token) == account, checked == head,
                      revision?.recordChangeTag == record?.recordChangeTag else { throw Problem.changed }
            }
            guard try unchanged(local, in: context), try committed(local, in: context) else { throw Problem.changed }
            // Never publish an empty first install. A confirmed deletion only
            // clears the current download; it cannot evict a recovery version.
            if canPublish {
                if local.prompts.isEmpty {
                    let downloaded = bootstrap?.downloaded == true
                    let anchor = downloaded ? bootstrap?.anchor : saved?.anchor
                    let ids = downloaded ? bootstrap?.downloadedIDs : prior.map { Set($0.library.prompts.map(\.id)) }
                    guard let ids, !ids.isEmpty, try anchor?.survives(in: context) == true else { throw Problem.changed }
                    // Never reinterpret a wholesale wipe, or bypass sync's
                    // deletion checks, just because categories survived.
                    let standalone = try allowsInitialDownload(context)
                    if !standalone || ids.count > 1 {
                        guard try ids.isSubset(of: exclusions(context, account: account)) else { throw Problem.changed }
                    }
                }
                message = cloudText("正在更新 iCloud 备份…", "Updating iCloud backup…")
                do {
                    trace.stage = "headWrite"
                    if let incremental { try await incremental.publishIncrementally(value, replacing: record, account: account) }
                    else { try await cloud.publish(value, replacing: record, account: account) }
                }
                catch { trace.fault(error); throw classified(error, fallback: .cloudSave) }
                guard try await owner(cloud, token) == account else { throw Problem.wrongOwner }
                message = cloudText("正在验证备份…", "Verifying backup…")
                do {
                    trace.stage = "headCheck"
                    let (verified, _) = try await cloud.current(account: account)
                    guard try await owner(cloud, token) == account, verified?.sameContent(as: value) == true else { throw Problem.notConfirmed }
                } catch { trace.fault(error); throw classified(error, fallback: .notConfirmed) }
            }
            // Head and history are separate records in the default zone. Remember
            // our verified head even if another writer wins the history race.
            // nil confirmation is not a receipt of success: retry on the next pass.
            if canPublish && !local.prompts.isEmpty {
                do {
                    trace.stage = "baseline"
                    let published = Receipt(value: value, account: account, anchor: try Anchor(context), confirmed: nil)
                    try JSONEncoder().encode(published).write(to: receipt, options: .atomic)
                    if bootstrap != nil { try FileManager.default.removeItem(at: pending); bootstrap = nil }
                } catch { trace.fault(error); throw classified(error, fallback: .localSave) }
            }
            let stillCurrent = try unchanged(local, in: context) && committed(local, in: context)
            let createdRevision = cloud.stagedNewRevision ?? canPublish
            if stillCurrent, !local.prompts.isEmpty, let item = list.first {
                message = cloudText("正在验证备份…", "Verifying backup…")
                do {
                    trace.commit = "unknown"; trace.stage = "indexCommit"
                    try await cloud.commitArchive(item, account: account)
                    try check(token)
                    trace.stage = "indexRead"
                    let visible = try await cloud.snapshots(account: account)
                    guard try await owner(cloud, token) == account,
                          visible.contains(where: { $0.id == item.id && $0.date == item.date }),
                          try unchanged(local, in: context), try committed(local, in: context) else { throw Problem.notConfirmed }
                } catch { trace.fault(error); throw classified(error, fallback: .notConfirmed) }
            }
            guard stillCurrent else { throw Problem.changed }
            if !local.prompts.isEmpty {
                trace.commit = "visible"; trace.receipt = true
                finishVerification()
            } else { trace.result = "empty" }

            if diverged {
                update(list)
                if !local.prompts.isEmpty {
                    trace.result = "historyOnly"
                    rememberOutcome(.history)
                    defaults.set(list.first?.id, forKey: key + "historyOnlyID")
                    // Do not advance the automatic-download baseline across devices.
                    verifiedAt = list.first?.date; defaults.set(verifiedAt, forKey: key + "verifiedAt")
                    message = cloudText("已核实本机备份，可从备份记录恢复。未覆盖其他设备的备份。", "Verified in backup history. The other device’s current backup was not replaced.")
                    if automaticPass { manualResult = message }
                } else {
                    message = automaticPass ? nil : cloudText("本机没有提示词，未创建备份。", "No local prompts. No backup was created.")
                }
                return
            }
            // A save may finish after another edit. Retain its exact CAS
            // baseline for the next pass, but don't report the new edit saved.
            let confirmed = stillCurrent && !local.prompts.isEmpty && (canPublish || matchesHead) ? list.first?.date : nil
            do {
                let baseline = head?.library.prompts.isEmpty == true && local.prompts.isEmpty ? head ?? value : value
                trace.stage = "receipt"
                let next = Receipt(value: baseline, account: account, anchor: try Anchor(context), confirmed: confirmed)
                try JSONEncoder().encode(next).write(to: receipt, options: .atomic)
            } catch { trace.fault(error); throw classified(error, fallback: .localSave) }
            if bootstrap != nil { try? FileManager.default.removeItem(at: pending) }
            update(list)
            defaults.set(false, forKey: key + "download")
            if let confirmed {
                trace.result = createdRevision ? "saved" : "reused"
                rememberOutcome(createdRevision ? .saved : .reused)
                defaults.removeObject(forKey: key + "historyOnlyID")
                verifiedAt = confirmed
                defaults.set(verifiedAt, forKey: key + "verifiedAt")
            }
            if local.prompts.isEmpty {
                message = automaticPass ? nil : cloudText("本机没有提示词，未创建备份。", "No local prompts. No backup was created.")
            } else if createdRevision {
                message = cloudText("已备份到 iCloud。", "Backed up to iCloud.")
            } else if matchesHead || canPublish {
                message = cloudText("内容没有变化，已沿用上次备份。", "No changes. Kept the previous backup.")
            } else { message = nil }
            if automaticPass, confirmed != nil { manualResult = message }
        } catch {
            trace.fault(error)
            let issue = classified(error, fallback: .validation)
            if let reason = issue as? Problem { trace.result = String(describing: reason) }
            if generation == token, checkingID != nil, trace.commit == "unknown", (issue as? Problem) != .wrongOwner {
                // A timeout, cancellation or lost reply after index submission
                // is not evidence of a rejected write. Preserve the restart key.
                trace.retry = "verify"; trace.result = "unconfirmed"
                if (issue as? Problem) == .unavailable { fail(issue, token: token) }
                message = nil; pendingVerification(); self.error = uncertainMessage
                return
            }
            if generation == token, let problem = issue as? Problem {
                switch problem {
                case .notConfirmed, .unavailable, .wrongOwner: break
                default:
                    checkingID = nil; unconfirmed = false
                    if accountReady && !discoveryOnly { rememberOutcome(problem == .quota ? .quota : .failed) }
                }
            }
            fail(issue, token: token)
        }
    }
    private func safety(_ value: PromptDockBackup) throws {
        // Keep the injected support root, but do not exclude the receipt folder from backups.
        let root = folder.deletingLastPathComponent().appendingPathComponent("PromptDock", isDirectory: true)
        #if PD_MAIN_LAB
        let library = root.appendingPathComponent(MainLabScope.directoryName, isDirectory: true)
        #else
        let library = root
        #endif
        do {
            _ = try LocalSafetyCopy.write(value, reason: .beforeRestore,
                                          in: library.appendingPathComponent("Backups", isDirectory: true))
        } catch { throw Problem.localSave }
    }
    func refresh() async {
        guard !busy else { return }
        let token = generation
        busy = true; error = nil
        defer { if generation == token { busy = false } }
        do {
            let cloud = factory(), account = try await owner(cloud, token)
            var items = try await cloud.snapshots(account: account)
            for i in items.indices where items[i].count < 0 {
                let item = items[i]
                do {
                    let library = try await cloud.snapshot(item, account: account)
                    try check(token)
                    items[i] = CloudSnapshot(id: item.id, date: item.date, count: library.library.prompts.count)
                } catch {
                    try check(token)
                    let issue = classified(error, fallback: .readFailed)
                    guard (issue as? Problem) == .readFailed else { throw issue }
                    // The descriptor is still selectable. Never replace an
                    // unreadable count with zero, or hide healthy siblings.
                }
            }
            guard try await owner(cloud, token) == account else { throw Problem.wrongOwner }
            update(items)
        } catch { fail(error, token: token) }
    }
    func preview(_ item: CloudSnapshot, in context: ModelContext) async -> Int? {
        await recover(item, in: context, commit: false)
    }
    func restore(_ item: CloudSnapshot, in context: ModelContext) async -> Int? {
        await recover(item, in: context, commit: true)
    }
    private func recover(_ item: CloudSnapshot, in context: ModelContext, commit: Bool) async -> Int? {
        #if OFFLINE_APP
        Lab.log("deny.history")
        return nil
        #else
        guard !busy else { return nil }
        let previous = previewed
        previewed = nil // A failed or superseded confirmation cannot be replayed.
        guard versions.contains(item) else { return nil }
        let token = generation
        busy = true; error = nil; message = nil
        defer { if generation == token { busy = false } }
        do {
            guard !context.hasChanges else { throw Problem.changed }
            let local = try BackupService.makeBackup(in: context)
            let standalone = try allowsInitialDownload(context)
            let cloud = factory(), account = try await owner(cloud, token, context: context)
            let snapshot = try await cloud.snapshot(item, account: account)
            try check(token)
            let excluded = try exclusions(context, account: account)
            let candidates = snapshot.dailyRecoveryCandidates(over: local, excluding: excluded)
            let keys = snapshot.recoveryKeys(for: candidates)
            var evidence = DailyRecoveryEvidence.unavailable
            if !keys.isEmpty, let reader = cloud as? any DailyRecoveryReader {
                do { evidence = try await reader.dailyRecovery(keys, account: account) }
                catch {
                    try check(token)
                    self.error = cloudText("无法核实 iCloud 同步状态。请重试。", "Couldn’t verify iCloud sync status. Please retry.")
                    return nil
                }
                try check(token)
            }
            guard try await cloud.snapshots(account: account).contains(where: { $0.id == item.id && $0.date == item.date }),
                  try await owner(cloud, token) == account, try unchanged(local, in: context) else { throw Problem.changed }
            guard try allowsInitialDownload(context) == standalone, try committed(local, in: context) else { throw Problem.changed }
            guard try exclusions(context, account: account) == excluded else { throw Problem.changed }
            // Do not let recovery silently normalize away invalid local links.
            _ = try CloudLibrary(library: local).materialized(over: local)
            var synced = Set<UUID>(), reusable = Set<String>()
            switch evidence {
            case .unavailable: break // No reader: keep copy-only recovery.
            case .zoneAbsent:
                // zoneNotFound alone could mean a previously synced zone was
                // removed. Only a device without prior sync evidence can seed it.
                var root = folder.deletingLastPathComponent().appendingPathComponent("PromptDock")
                #if PD_MAIN_LAB
                root = root.appendingPathComponent(MainLabScope.directoryName)
                #endif
                if standalone, excluded.isEmpty,
                   defaults.object(forKey: syncOptInKey + ".lastCheck") == nil,
                   defaults.object(forKey: syncOptInKey + ".autoMigration." + account) == nil,
                   !FileManager.default.fileExists(atPath: root.appendingPathComponent("PrivateSync-v1.json").path) {
                    reusable = keys
                }
            case .records(let answers):
                guard Set(answers.keys) == keys else { throw Problem.validation }
                synced = candidates.filter { answers["prompt:" + $0.uuidString] == .live }
                reusable = keys.filter { answers[$0] == .missing }
            }
            if !reusable.isEmpty { reusable.subtract(try SixStore.recoveryHistory(in: context)) }
            let next = try snapshot.restoringMissing(over: local, excluding: excluded, deferringToSync: synced,
                                                     confirmedMissing: reusable)
            let count = next.prompts.count - local.prompts.count
            if !commit {
                if !synced.isEmpty {
                    message = cloudText("有 \(synced.count) 条提示词已在 iCloud 同步中，不会从备份重复恢复。请开启同步并等待同步完成。",
                                        "Already in iCloud Sync: \(synced.count). These prompts won’t be restored from backup. Turn on sync and let it finish to download them.")
                }
                previewed = Preview(item: item, snapshot: snapshot, local: local, excluded: excluded, evidence: evidence,
                                    reusable: reusable, standalone: standalone, account: account, context: context)
                return count
            }
            guard let previous, previous.item == item, previous.account == account,
                  previous.context === context, previous.snapshot == snapshot,
                  previous.excluded == excluded, previous.evidence == evidence,
                  previous.reusable == reusable, previous.standalone == standalone,
                  try unchanged(previous.local, in: context) else { throw Problem.changed }
            if count > 0 {
                try safety(local)
                try CloudApply.apply(next, to: context)
                defaults.set(false, forKey: key + "download")
            }
            return count
        } catch { fail(error, token: token); return nil }
        #endif
    }
}
