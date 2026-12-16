// Release XCTest needs the historical algorithm, not a writable app transport.
// Compile this file again only there; Debug tests already use the app implementation.
#if !PD_COORDINATOR_TESTS || !DEBUG
import CloudKit
import Combine
import SwiftData
import Foundation

#if PD_COORDINATOR_TESTS
@testable import PromptDockMobile
// Only injected fakes may implement this extra operation. No live conformance.
@MainActor protocol FixtureTransport: PromptDockMobile.LibraryTransport {
    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws
}
#else
@MainActor protocol LibraryTransport: AnyObject {
    func account() async throws -> String
    func read(account: String) async throws -> (CloudLibrary?, CKRecord?)
    #if DEBUG
    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws
    #endif
}
extension CloudTransport: LibraryTransport {}

@MainActor protocol ReviewBridge: AnyObject {
    func flush() async throws
    func verifyMissing(_ keys: Set<String>) async throws -> Set<String>
}
extension SixBridge: ReviewBridge {}
#endif

#if REOPEN_LAB && OFFLINE_APP
@MainActor private final class PairLibraryTransport: LibraryTransport {
    func account() async throws -> String { "offline-pair" }
    func read(account: String) async throws -> (CloudLibrary?, CKRecord?) { (nil, nil) }
    #if DEBUG
    func write(_ library: CloudLibrary, replacing record: CKRecord?, account: String) async throws {
        throw Denial.origin
    }
    #endif
}
#endif

@MainActor final class LibrarySync: ObservableObject {
    #if PD_COORDINATOR_TESTS
    // Reject accidental use of the fixture as a daily coordinator.
    typealias LibraryTransport = FixtureTransport
    #elseif REOPEN_LAB && OFFLINE_APP
    static let shared = LibrarySync(daily: true, defaults: Lab.prefs, directory: LabRecord.root, factory: { PairLibraryTransport() })
    #elseif OFFLINE_APP
    static let shared = LibrarySync(daily:true, defaults:Lab.prefs, directory:LabRecord.root, factory:{ FakeBackup.shared })
    #elseif targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
    static let shared: LibrarySync = {
        if ReviewRehearsal.enabled {
            return LibrarySync(daily: true, defaults: ReviewRehearsal.defaults, directory: ReviewRehearsal.directory, factory: { BackupRehearsal.instance })
        }
        return LibrarySync(factory: { BackupRehearsal.instance })
    }()
    #else
    static let shared = LibrarySync(daily: true)
    #endif
    @Published private(set) var enabled: Bool
    @Published private(set) var confirmedOwnerMismatch = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var failed = false
    var lastSuccess: Date? { defaults.object(forKey: preference + ".lastCheck") as? Date }
    private let defaults: UserDefaults
    private let directory: URL
    private let factory: @MainActor () -> any LibraryTransport
    private let daily: Bool
    private var rows: DailyRows?
    @Published private(set) var phase: SyncPhase = .off
    @Published private(set) var differences: [PromptDifference] = []
    @Published private(set) var savedDrafts: [SavedDraft] = []
    private var verified = false
    private var reachable: Bool?
    private var protectedCopy: URL?
    #if DEBUG
    private var testBridge: (any ReviewBridge)?
    func installReviewSession(_ session: DailyRows, bridge: any ReviewBridge) {
        rows = session; testBridge = bridge; bind(session)
    }
    #endif
    #if REOPEN_LAB && OFFLINE_APP
    func waitForMerge() async { await manual?.value }
    var labStore: SixStore? { rows?.store }
    private var reviewBridge: (any ReviewBridge)? { rows.map { PairReviewBridge(session: $0) } }
    #else
    private var reviewBridge: (any ReviewBridge)? {
        #if DEBUG
        if let testBridge { return testBridge }
        #endif
        return rows?.transport
    }
    #endif
    private var legacyCache: (account: String, tag: String?, evidence: SixStore.LegacyRead)?
    private weak var activeContext: ModelContext?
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

    #if !PD_COORDINATOR_TESTS
    convenience init(daily: Bool = false, defaults: UserDefaults = .standard,
                     directory: URL = URL.applicationSupportDirectory.appendingPathComponent("PromptDock")) {
        self.init(daily: daily, defaults: defaults, directory: directory, factory: { CloudTransport() })
    }
    #endif

    init(daily: Bool = false, defaults: UserDefaults = .standard,
         directory: URL = URL.applicationSupportDirectory.appendingPathComponent("PromptDock"),
         factory: @escaping @MainActor () -> any LibraryTransport) {
        #if PD_COORDINATOR_TESTS
        precondition(!daily, "Use PromptDockMobile.LibrarySync for shipping-path tests")
        #endif
        self.daily = daily
        self.defaults = defaults
        #if PD_MAIN_LAB
        self.directory = directory.appendingPathComponent(MainLabScope.directoryName)
        #else
        self.directory = directory
        #endif
        self.factory = factory
        #if OFFLINE_APP && REOPEN_LAB && REVIEW_LAB
        enabled = SwitchGuard.read().enabled
        #else
        enabled = defaults.bool(forKey: preference)
        #endif
        phase = enabled ? .checking : .off
        observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            // Revoke before the notification returns, not in the next task.
            MainActor.assumeIsolated { self?.accountNotification() }
        }
    }

    @Published private(set) var restoreBlocked = false
    func showUndoBlock(_ error: BackupError) {
        guard !enabled else { return }
        failed = true; restoreBlocked = true; message = error.localizedDescription
    }
    private func canResume(_ context: ModelContext) -> Bool {
        guard (try? SixStore.replacementPending(context)) == false else {
            disable()
            // Compare both the editor and a fresh committed view, just as undo does.
            // Publish only the applicable notice, never an intermediate undo instruction.
            guard let fence = try? SixStore.restoreJournal(context)?.1.restoreFence,
                  let baseline = fence.restored else {
                showUndoBlock(.undoUnverified); return false
            }
            guard (try? SixStore.libraryDigest(BackupService.makeBackup(in:context))) == baseline,
                  (try? SixStore.libraryDigest(BackupService.makeBackup(in:ModelContext(context.container)))) == baseline else {
                showUndoBlock(.undoChanged); return false
            }
            failed = true; restoreBlocked = true
            message = cloudText("同步未开启。本机资料已保留。请先完整撤回整库恢复，再开启同步。", "Sync is off. Your local library is safe. Undo the full library restore before turning on sync.")
            return false
        }
        restoreBlocked = false
        return true
    }

    func enable(_ context: ModelContext) {
        #if OFFLINE_APP && REOPEN_LAB && REVIEW_LAB
        // Reconciliation preview never starts an enabled session.
        return
        #elseif REOPEN_LAB && OFFLINE_APP
        guard Lab.mergeAuthorized else { return }
        #elseif OFFLINE_APP
        return
        #endif
        guard !enabled, !busy, canResume(context) else { return }
        confirmedOwnerMismatch = false
        failed = false; message = nil; phase = .off
        do {
            guard !context.hasChanges else { throw Failure.changedStore }
            try backup(BackupService.makeBackup(in: context), initial: true)
        } catch {
            failed = true
            message = cloudText("无法完成本机备份，未开启同步。请保存更改并检查可用空间。", "Could not back up. Save changes and check free space. Sync remains off.")
            return
        }
        enabled = true; phase = .checking
        // Never restore consent on relaunch until we know which Apple account it belongs to.
        syncNow(context)
    }

    private func revokeSession() {
        generation = UUID()
        manual?.cancel(); manual = nil
        rows?.shutdown(); rows = nil
        #if DEBUG
        testBridge = nil
        #endif
        differences = []; savedDrafts = []; legacyCache = nil; verified = false; protectedCopy = nil
        busy = false
    }

    func disable() {
        revokeSession()
        activeContext = nil
        confirmedOwnerMismatch = false
        phase = .off
        #if OFFLINE_APP && REOPEN_LAB && REVIEW_LAB
        enabled = false
        do {
            try SwitchGuard.disable()
            failed = false; message = nil
        } catch {
            failed = true; message = error.localizedDescription
        }
        #else
        defaults.set(false, forKey: preference)
        enabled = false
        failed = false
        message = nil
        #endif
    }

    private func accountNotification() {
        guard enabled else { return }
        let context = rows?.context ?? activeContext
        revokeSession()
        phase = .checking; failed = false; message = nil
        // A notification is not proof of a switch. Never transfer an as-yet
        // unbound first opt-in across an account transition.
        guard let bound = defaults.string(forKey: syncOwnerKey), !bound.isEmpty else {
            if !defaults.bool(forKey: preference) { disable() }
            failed = true; phase = .account
            message = cloudText("无法确认原 iCloud 账户。", "Couldn’t verify the original iCloud account.")
            return
        }
        let token = generation
        manual = Task { [weak self] in
            guard let self, self.generation == token, !self.busy else { return }
            if let context { await self.run(context); return }
            // A notification can precede the first foreground pass.
            self.busy = true
            defer { if token == self.generation { self.busy = false } }
            do { _ = try await self.checkedAccount(token, expected: bound) }
            catch { if token == self.generation { self.report(error) } }
        }
    }

    private func ownerMismatch() {
        defaults.removeObject(forKey: preference + ".lastCheck")
        disable()
        confirmedOwnerMismatch = true
        phase = .account
        failed = true
        message = cloudText("Apple 账户已更改。为防止混合资料，请切回原账户后重新开启。", "Apple Account changed. Switch back to the original account before enabling sync again.")
    }

    func syncNow(_ context: ModelContext) {
        guard enabled, !busy else { return }
        activeContext = context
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

    @discardableResult private func backup(_ local: PromptDockBackup, initial: Bool) throws -> URL {
        try LocalSafetyCopy.write(local, reason: initial ? .beforeSync : .beforeMerge,
                                  in: directory.appendingPathComponent("Backups", isDirectory: true))
    }

    private func verify(_ token: UUID) throws {
        guard generation == token, enabled, !Task.isCancelled else { throw CancellationError() }
    }

    private func checkedAccount(_ token: UUID, expected: String? = nil) async throws -> String {
        try verify(token)
        let owner = try await factory().account()
        try verify(token)
        guard !owner.isEmpty else { throw CloudTransport.Failure.unavailableAccount }
        if let expected, owner != expected { throw Failure.changedAccount }
        if let bound = defaults.string(forKey: syncOwnerKey), owner != bound { throw Failure.changedAccount }
        return owner
    }

    func recoveryExclusions(for owner: String) throws -> Set<UUID> {
        guard FileManager.default.fileExists(atPath: checkpoint.path) else { return [] }
        return try state(for: owner).baseline?.tombstonedPromptIDs ?? []
    }

    private func state(for owner: String) throws -> State {
        guard !owner.isEmpty else { throw CloudTransport.Failure.unavailableAccount }
        if let bound = defaults.string(forKey: syncOwnerKey), bound != owner { throw Failure.changedAccount }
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
        // Never silently create a new binding for an existing opt-in if
        // the owner metadata and checkpoint have both gone missing.
        guard defaults.string(forKey: syncOwnerKey) == nil, !defaults.bool(forKey: preference) else { throw Failure.changedStore }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fresh = State(owner: owner, baseline: nil)
        try JSONEncoder().encode(fresh).write(to: checkpoint, options: .atomic)
        defaults.set(owner, forKey: syncOwnerKey)
        return fresh
    }

    private func identical(_ a: PromptDockBackup, _ b: PromptDockBackup) -> Bool {
        // Date uses the reference epoch in memory but backup JSON stores Unix
        // seconds. Compare both through the same codec (one ULP can differ).
        guard let left = try? BackupService.decode(BackupService.encode(a)),
              let right = try? BackupService.decode(BackupService.encode(b)) else { return false }
        var lhs = left
        lhs.createdAt = right.createdAt
        lhs.appVersion = b.appVersion
        lhs.prompts.sort { $0.id < $1.id }; lhs.categories.sort { $0.id < $1.id }
        lhs.tags.sort { $0.id < $1.id }; lhs.versions.sort { $0.id < $1.id }
        lhs.smartCollections.sort { $0.id < $1.id }; lhs.variableDefinitions.sort { $0.id < $1.id }
        var rhs = right
        rhs.prompts.sort { $0.id < $1.id }; rhs.categories.sort { $0.id < $1.id }
        rhs.tags.sort { $0.id < $1.id }; rhs.versions.sort { $0.id < $1.id }
        rhs.smartCollections.sort { $0.id < $1.id }; rhs.variableDefinitions.sort { $0.id < $1.id }
        return lhs == rhs
    }

    func run(_ context: ModelContext) async {
        guard enabled, !busy, !Task.isCancelled, canResume(context) else { return }
        activeContext = context
        let token = generation
        busy = true
        failed = false
        message = nil
        defer { if token == generation { busy = false } }
        do {
            if daily {
                verified = false; phase = .checking
                try await runDaily(context, token: token)
                return
            }
            #if DEBUG || PD_COORDINATOR_TESTS
            // Legacy tests alone can inject the old transport. The shipping
            // application never links its snapshot writer for day-to-day sync.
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
            #else
            throw Failure.changedStore
            #endif
        } catch {
            guard generation == token else { return }
            if handleAccountError(error) { return }
            if daily {
                if error is CancellationError || Task.isCancelled {
                    if phase == .checking { phase = reachable == false ? .offline : .pending }
                    return
                }
                report(error)
                return
            }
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

    // Compare v1 metadata while the library is active. Reading its asset on
    // every timer tick would bring whole-library transfers back to daily use.
    private func legacyEvidence(account: String, token: UUID, force: Bool) async throws -> SixStore.LegacyRead {
        let cloud = factory()
        #if !PD_COORDINATOR_TESTS
        if !force, let cached = legacyCache, cached.account == account, let transport = cloud as? CloudTransport {
            let tag = try await transport.legacyTag(account: account)
            try verify(token)
            if cached.tag == tag { return cached.evidence }
        }
        #endif
        let (snapshot, record) = try await cloud.read(account: account)
        try verify(token)
        guard (snapshot == nil) == (record == nil), record == nil || record?.recordChangeTag != nil else { throw Failure.absentRecord }
        let evidence = snapshot.map(SixStore.LegacyRead.found) ?? .missing
        legacyCache = (account, record?.recordChangeTag, evidence)
        return evidence
    }

    private func bind(_ session: DailyRows) {
        session.store.onChange = { [weak self, weak session] in
            guard let self, let session, self.rows === session else { return }
            self.refresh(session)
        }
        session.onEdit = { [weak self, weak session] in
            guard let self, let session, self.rows === session, self.enabled else { return }
            if self.phase == .synced { self.phase = .pending }
        }
        session.onCaptured = { [weak self, weak session] in
            guard let self, let session, self.rows === session else { return }
            self.refresh(session)
        }
        session.onFailure = { [weak self, weak session] issue in
            guard let self, let session, self.rows === session else { return }
            session.shutdown(); self.rows = nil
            self.report(issue)
        }
    }

    func networkChanged(_ available: Bool?) {
        reachable = available
        guard enabled else { return }
        if available == false { phase = .offline; verified = false }
        else if phase == .offline { phase = .checking }
    }

    private func refresh(_ session: DailyRows) {
        guard enabled, rows === session else { return }
        let store = session.store
        if differences != store.differences { differences = store.differences }
        if savedDrafts != store.savedDrafts { savedDrafts = store.savedDrafts }
        if reachable == false { phase = .offline; return }
        if !verified { return }
        if !differences.isEmpty { phase = .differences }
        else if !store.conflicts.isEmpty || !store.deferred.isEmpty { phase = .paused }
        else if !store.pending.isEmpty || store.outstandingBatch != nil || session.context.hasChanges || session.capturing { phase = .pending }
        else {
            if phase != .synced { defaults.set(Date(), forKey: preference + ".lastCheck") }
            phase = .synced
        }
    }

    private func handleAccountError(_ error: Error) -> Bool {
        switch error {
        case Failure.changedAccount, SixBridge.Failure.ownerMismatch, CloudTransport.Failure.staleAccount:
            ownerMismatch(); return true
        case SixBridge.Failure.accountChanged:
            accountNotification(); return true
        case CloudTransport.Failure.unavailableAccount, SixBridge.Failure.unavailableAccount:
            break
        default:
            let code = (error as? CKError)?.code
            guard code == .notAuthenticated || code == .permissionFailure || code == .accountTemporarilyUnavailable else { return false }
        }
        revokeSession()
        phase = .account; failed = true
        message = cloudText("暂时无法确认 iCloud 账户，请稍后重试。", "Couldn’t verify your iCloud account. Try again later.")
        return true
    }

    private func report(_ error: Error) {
        if handleAccountError(error) { return }
        verified = false
        failed = true
        let code = (error as? CKError)?.code
        if code == .quotaExceeded || (error as? CocoaError)?.code == .fileWriteOutOfSpace { phase = .storage }
        else if reachable == false || code == .networkUnavailable || code == .networkFailure || error is URLError { phase = .offline }
        else if case Failure.changedStore = error { phase = .pending }
        else { phase = .paused }
    }

    func choose(_ difference: PromptDifference, _ choice: PromptChoice) async throws {
        try await decide { store in try store.choose(difference, choice) }
    }

    func recover(_ draft: SavedDraft) async throws {
        try await decide { store in try store.recover(draft) }
    }

    func recover(_ draft: SavedDraft, replacing original: PromptDockBackup.PromptRecord?) async throws {
        try await decide { store in
            let key = "prompt:" + draft.prompt.id.uuidString
            guard let current = store.state.known[key], try SixStore.prompt(current, key: key) == original else { throw Failure.changedStore }
            try store.recover(draft)
        }
    }

    private func decide(_ apply: (SixStore) throws -> Void) async throws {
        guard enabled, !busy, let session = rows, let bridge = reviewBridge, reachable != false else { throw Failure.changedStore }
        let token = generation
        busy = true; verified = false; phase = .checking
        defer { if generation == token { busy = false } }
        do {
            let account = try await checkedAccount(token)
            try validate(session, account, token)
            // Incorporate any late edit before consulting the exact token the
            // comparison sheet captured. Never replay a choice on a new rival.
            try await advance(session, bridge, account, token)
            try validate(session, account, token)
            try session.store.capture()
            try protect(session.context)
            try apply(session.store)
            refresh(session)
            // The decision and the unselected draft are already committed. A
            // delayed acknowledgement is not a reason to repeat the choice.
            do {
                try await bridge.flush()
                try validate(session, account, token)
                verified = true; failed = false; refresh(session)
            } catch { if token == generation { report(error) } }
        } catch {
            if token == generation { refresh(session); report(error) }
            throw error
        }
    }

    private func validate(_ session: DailyRows, _ account: String, _ token: UUID) throws {
        try verify(token)
        guard rows === session, !session.context.hasChanges else { throw Failure.changedStore }
        guard !account.isEmpty else { throw CloudTransport.Failure.unavailableAccount }
        guard let bound = defaults.string(forKey: syncOwnerKey) else { throw Failure.changedStore }
        guard bound == account else { throw Failure.changedAccount }
        guard session.store.scope == SixBridge.dailyScope(account: account, environment: DailyRows.environment) else { throw Failure.changedStore }
    }

    // Never release a previously quarantined row on a stale observation. Keep
    // an authenticated local safety copy, and reuse it across retries.
    private func protect(_ context: ModelContext) throws {
        let local = try BackupService.makeBackup(in: context)
        if let file = protectedCopy, let decoded = try? LocalSafetyCopy.read(file),
           identical(decoded, local) { return }
        protectedCopy = try backup(local, initial: true)
    }

    private func advance(_ session: DailyRows, _ bridge: any ReviewBridge, _ account: String, _ token: UUID) async throws {
        let store = session.store
        let prior = try state(for: account)
        let baseline = prior.baseline
        let evidence = try await legacyEvidence(account: account, token: token, force: false)
        try validate(session, account, token)
        _ = try store.reviewLegacy(baseline: baseline, evidence: evidence)
        try await bridge.flush()
        try validate(session, account, token)
        // A v5 quarantine may predate the retained server tag. Replay only
        // eligible per-record reads, not another full download of the zone.
        let unverified = Set(store.state.conflicts.keys.filter {
            $0.hasPrefix("prompt:") && store.state.rivals?[$0] == nil && store.state.legacy?.holds[$0] == nil &&
            store.state.remote[$0] != nil && store.state.queue[$0] != nil
        })
        if !unverified.isEmpty {
            _ = try await bridge.verifyMissing(unverified)
            try validate(session, account, token)
        }
        let first = try store.reviewLegacy(baseline: baseline, evidence: evidence)
        if first.count > 0, store.outstandingBatch == nil {
            try protect(session.context)
            let missing = try await bridge.verifyMissing(first.keys)
            try validate(session, account, token)
            let latest = try await legacyEvidence(account: account, token: token, force: false)
            _ = try await checkedAccount(token, expected: account)
            try validate(session, account, token)
            let current = try store.reviewLegacy(baseline: baseline, evidence: latest)
            guard current == first, current.keys == missing else { throw Failure.changedStore }
            guard let file = protectedCopy, let saved = try? LocalSafetyCopy.read(file),
                  identical(saved, try BackupService.makeBackup(in: session.context)) else { throw Failure.backup }
            _ = try store.reviewLegacy(baseline: baseline, evidence: latest, confirming: current)
            try await bridge.flush()
            try validate(session, account, token)
        }
        if case .found = evidence {
            let intake = try store.legacyIntake(baseline: baseline, evidence: evidence, pending: prior.pending)
            if !intake.keys.isEmpty {
                try protect(session.context)
                let absent = try await bridge.verifyMissing(intake.keys)
                try validate(session, account, token)
                let latest = try await legacyEvidence(account: account, token: token, force: false)
                _ = try await checkedAccount(token, expected: account)
                try validate(session, account, token)
                guard let file = protectedCopy, let saved = try? LocalSafetyCopy.read(file),
                      identical(saved, try BackupService.makeBackup(in: session.context)) else { throw Failure.backup }
                try store.legacyIntake(baseline: baseline, evidence: latest, pending: prior.pending, confirming: intake, missing: absent)
                try await bridge.flush()
                try validate(session, account, token)
            }
        }
        try session.captureNow()
    }

    private func runDaily(_ context: ModelContext, token: UUID) async throws {
        let account = try await checkedAccount(token)
        guard !context.hasChanges else { throw Failure.changedStore }
        if rows == nil {
            #if targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
            throw Failure.changedStore
            #else
            let prior = try state(for: account)
            let legacy = try await legacyEvidence(account: account, token: token, force: true)
            try verify(token)
            guard !context.hasChanges else { throw Failure.changedStore }
            let scope = SixBridge.dailyScope(account: account, environment: DailyRows.environment)
            let hasJournal = try context.fetchCount(FetchDescriptor<ProbeJournal>()) > 0
            let upgradeKey = preference + ".autoMigration." + account
            if try !hasJournal || !defaults.bool(forKey: upgradeKey) || !SixStore(context, scope: scope).isBootstrapped {
                try protect(context)
                defaults.set(true, forKey: upgradeKey)
            }
            let session = try DailyRows(context: context, account: account, baseline: prior.baseline, pending: prior.pending, candidate: prior.candidate, legacyRead: legacy)
            rows = session
            defaults.set(account, forKey: syncOwnerKey)
            defaults.set(true, forKey: preference)
            bind(session)
            do {
                _ = try session.store.reviewLegacy(baseline: prior.baseline, evidence: legacy)
                refresh(session)
                #if !(REOPEN_LAB && OFFLINE_APP)
                try await session.start(account: account)
                #endif
            } catch {
                if rows === session { session.shutdown(); rows = nil }
                throw error
            }
            #endif
        }
        guard let session = rows, session.context === context, let bridge = reviewBridge else { throw Failure.changedStore }
        try validate(session, account, token)
        try await advance(session, bridge, account, token)
        try validate(session, account, token)
        verified = true
        refresh(session)
    }

    #if DEBUG || PD_COORDINATOR_TESTS
    private func reconcile(_ context: ModelContext, token: UUID) async throws {
        let cloud = factory()
        let owner = try await cloud.account()
        try verify(token)
        var previous = try state(for: owner)
        defaults.set(owner, forKey: syncOwnerKey)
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
        guard !current.isEmpty else { throw CloudTransport.Failure.unavailableAccount }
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
    #endif
}
#endif
