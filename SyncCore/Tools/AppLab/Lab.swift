#if !OFFLINE_APP || (os(iOS) && !targetEnvironment(simulator))
#error("Disposable macOS or iOS Simulator only")
#endif
import Foundation
import SwiftData
import SwiftUI
import CloudKit

// This is a test-only diagnostics directory, not a library or an app-group URL.
enum LabRecord {
    static let scenario: String = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-scenario"), args.indices.contains(i+1),
              ["pair","badContainer","badGroup","badOwner","fresh","auto","late","live","local","failUndo","undo","reopen"].contains(args[i+1]),
              Bundle.main.bundleIdentifier == "invalid.offline." + device else { fatalError("Unrecognised lab") }
        return args[i+1]
    }()
    static let root = URL.applicationSupportDirectory.appendingPathComponent("OfflineRun/" + (["failUndo","undo","reopen"].contains(scenario) ? "local" : scenario), isDirectory:true)
    private static let lock = NSLock()
    static func write(_ event: String) {
        lock.lock(); defer { lock.unlock() }
        let url = root.appendingPathComponent("events.txt")
        let line = Data((event + "\n").utf8)
        if !FileManager.default.fileExists(atPath:url.path) { try! line.write(to:url,options:.withoutOverwriting); return }
        let file = try! FileHandle(forWritingTo:url); defer { try? file.close() }
        _ = try! file.seekToEnd(); try! file.write(contentsOf:line)
    }
    static func forbidden<T>(_ name: String) -> T { write("FAIL forbidden." + name); fatalError("Offline violation") }
}

@MainActor func openActualStore(_ url: URL) throws -> ModelContainer {
    guard url.lastPathComponent == "default.store", url.deletingLastPathComponent().lastPathComponent == "PromptDock Trial" else { throw Denial.path }
    #if os(macOS)
    return try DataService.makeModelContainer(libraryLocation:.privateTrial(applicationSupport:url.deletingLastPathComponent().deletingLastPathComponent()))
    #else
    return try MobileLibraryStore.open(storeURL:url)
    #endif
}

@MainActor final class Lab: ObservableObject {
    static let shared = Lab()
    static let scenario = LabRecord.scenario
    static let prefs = UserDefaults(suiteName:"invalid.offline." + device + "." + scenario)!
    #if REOPEN_LAB
    @Published var showMerge = false
    @Published var confirmSignal = false
    #endif
    @Published private(set) var started = false
    @Published private(set) var localStarted = false
    static private(set) var undoRequested = false
    static func rollbackBytes() throws -> Data {
        guard let session else { throw Denial.origin }; return try session.readArchive(safety:true)
    }
    static private(set) var isRestoring = false
    private static var events: [String] = []
    private static var installed = false
    private static var session: OfflineLibrary?
    private static var input = Policy()
    static func log(_ event: String) { events.append(event); LabRecord.write(event) }
    static func begin() {
        #if PAIR_LAB
        if scenario == "pair" {
            if ["finalReEdits","finalReCheck"].contains(pairStep) {
                UserDefaults.standard.set(AppLanguage.simplifiedChinese.rawValue,forKey:AppLanguage.storageKey)
            }
            #if REVIEW_LIVE
            UserDefaults.standard.set(AppLanguage.simplifiedChinese.rawValue,forKey:AppLanguage.storageKey)
            #endif
            log("pair.init." + pairStep)
            // Pre-existing consent fixture at the start of the paired test only.
            // Never reset this bit during a reconnect or after a user disable.
            if ["first","join"].contains(pairStep) {
                #if REOPEN_LAB
                // This pre-existing account must have its own matching checkpoint.
                let marker = LabRecord.root.appendingPathComponent("PrivateSync-v1.json")
                try! Data(#"{"owner":"offline-pair"}"#.utf8).write(to:marker,options:.withoutOverwriting)
                #endif
                prefs.set(true,forKey:"cloudSync.optIn.v1")
                prefs.set("offline-pair",forKey:"cloudSync.boundOwner")
                prefs.synchronize(); log("fixture.previously-enabled")
            }
            return
        }
        #endif
        if !["failUndo","undo","reopen"].contains(scenario) {
            try! FileManager.default.createDirectory(at:LabRecord.root,withIntermediateDirectories:false)
        }
        log("app.init." + scenario)
        switch scenario {
        case "badContainer": input.containers = ["daily"]
        case "badGroup": input.groups = ["shared"]
        case "badOwner": input.owner = "synthetic-B"
        default: break
        }
    }
    static func open() throws -> ModelContainer {
        log("profile.check")
        do {
            let app = try OfflineLibrary.launch(input,scratch:LabRecord.root)
            session = app; log("store.ready")
            return app.appContainer
        } catch { log("blocked.\(error)"); throw error }
    }
    static func gate(_ name: String) -> Bool {
        let permitted = session != nil && input == Policy() && shared.started
        log((permitted ? "pass." : "deny.") + name)
        return permitted
    }
    static func authorize(_ name: String) throws {
        guard shared.started && session != nil && input == Policy() else { log("refused." + name); throw Denial.revoked }
        log(name)
    }
    static func blockedScreen() {
        guard !installed else { return }; installed = true
        Task {
            log("blocked.ui")
            log("inject.account-notification")
            NotificationCenter.default.post(name:.CKAccountChanged,object:nil)
            try? await Task.sleep(for:.milliseconds(450))
            let clean = Audit.events.isEmpty && events.contains("blocked.profile") && !events.contains("backup.init") && !events.contains { $0.hasPrefix("mock.") }
            log(clean ? "DONE" : "FAIL invalid-profile")
        }
    }
    static func enter(_ context: ModelContext) {
        guard !installed else { return }; installed = true
        log("library.ui")
        Task { do { try await exercise(context); log("DONE") } catch { log("FAIL \(error)") } }
    }
    static func wait(_ name: String, _ ready: () -> Bool) async throws {
        for _ in 0..<180 {
            if ready() { return }; try await Task.sleep(for:.milliseconds(50))
        }
        log("timeout." + name); throw Denial.origin
    }
    static func exercise(_ context: ModelContext) async throws {
        #if PAIR_LAB
        if scenario == "pair" {
            try await Task.sleep(for:.milliseconds(400))
            shared.localStarted = true
            #if REVIEW_LIVE
            if pairStep.hasPrefix("live") {try await LiveProof.start(context);return}
            #endif
            #if REOPEN_LAB
            if pairStep.hasPrefix("merge") || pairStep.hasPrefix("finalRe") { try await reopen(context); return }
            #endif
            try pair(context); return
        }
        #endif
        if ["local","failUndo","undo","reopen"].contains(scenario) {
            try await localChecks(context); return
        }
        let b = LibraryBackups.shared
        try await Task.sleep(for:.milliseconds(650))
        guard Audit.count("actual.open") == 1, !b.automatic, b.checkingInitial, try context.fetchCount(FetchDescriptor<Prompt>()) == 0 else { throw Denial.origin }
        log("empty.automatic-off")
        // Deliberately bypass the view and call the real callback and scheduler methods.
        log("inject.prestart")
        NotificationCenter.default.post(name:.CKAccountChanged,object:nil)
        try await wait("deny-wake") { events.contains("deny.wake") }
        await b.discover(in:context); await b.observe(context)
        b.setAutomatic(true,in:context)
        guard !b.automatic, !events.contains(where:{ $0.contains("mock.") }), !b.busy else { throw Denial.profile }
        if scenario == "fresh" {
            log("WAIT_CYCLE")
            #if os(macOS)
            NSApp.hide(nil)
            try await Task.sleep(for:.milliseconds(650))
            NSApp.unhide(nil); NSApp.activate(ignoringOtherApps:true)
            #endif
            try await wait("cycle") {
                let phases = events.drop(while:{ $0 != "WAIT_CYCLE" })
                return (phases.contains("scene.background") || phases.contains("scene.inactive")) && phases.last == "scene.active"
            }
            log("cycle.finished")
        }
        if ["live","late"].contains(scenario) {
            var sample = try BackupService.makeBackup(in: context)
            let date = Date(timeIntervalSince1970:1700000000)
            sample.prompts = [.init(id:UUID(),title:"Mock delivery",category:sample.categories[0].name,content:"Synthetic",createdDate:date,updatedDate:date,isFavorite:false)]
            FakeBackup.shared.seed(CloudLibrary(library:sample))
        }
        log("WAIT_START")
        try await wait("operator") { FileManager.default.fileExists(atPath:LabRecord.root.appendingPathComponent("start").path) }
        guard !events.contains(where:{ $0.contains("mock.") }), !b.automatic else { throw Denial.profile }
        if scenario == "auto" {
            let category = try context.fetch(FetchDescriptor<PromptCategory>()).first!.name
            context.insert(Prompt(title:"Synthetic",category:category,content:"offline only")); try context.save(); log("sample.saved")
        }
        log("operator.start"); shared.started = true
        if scenario == "auto" {
            b.setAutomatic(true,in:context)
            try await wait("schedule") { events.contains("pass.schedule") && events.contains("mock.commitArchive") && !b.busy }
            guard b.error == nil, b.verifiedAt != nil, b.versions.first?.count == 1, events.contains("mock.publish"), b.matchesVerifiedLibrary(context) else { throw Denial.archive }
            log("receipt.verified")
        } else if scenario == "live" {
            try await wait("active delivery") { events.contains("consumer.accepted") && !b.busy }
            guard try context.fetch(FetchDescriptor<Prompt>()).map(\.title) == ["Mock delivery"], !b.automatic, b.error == nil, Audit.count("keychain.mock") == 2 else { throw Denial.archive }
            log("live.applied")
        } else if scenario == "late" {
            try await wait("held") { events.contains("held") }
            log("invalidate"); shared.started = false; session?.invalidate(); session = nil
            await b.recheckAccount(); FakeBackup.shared.release()
            try await wait("late") { events.contains("consumer.rejected") }
            try await Task.sleep(for:.milliseconds(250))
            guard !b.busy, Audit.count("keychain.mock") == 0, b.versions.isEmpty, b.verifiedAt == nil, try context.fetchCount(FetchDescriptor<Prompt>()) == 0,
                  !events.drop(while: { $0 != "invalidate" }).contains(where:{ $0.hasPrefix("mock.") }) else { throw Denial.revoked }
            log("late.no-commit")
        } else {
            try await wait("discovery") { events.contains("mock.snapshots") && !b.busy }
            guard !b.automatic, !b.checkingInitial, b.error == nil, events.contains("pass.lookup"), events.contains("mock.legacy"), !events.contains("mock.archive"), !events.contains("mock.publish") else { throw Denial.archive }
            log("lookup.read-only")
            let previous = events.filter { $0 == "mock.account" }.count
            log("inject.account-notification")
            NotificationCenter.default.post(name:.CKAccountChanged,object:nil)
            try await wait("account") { events.drop(while: { $0 != "inject.account-notification" }).contains("pass.wake") && events.filter { $0 == "mock.account" }.count > previous }
            log("callback.confirmed")
        }
    }
}

struct BlockedLabView: View {
    var body: some View {
        ContentUnavailableView("测试已停止", systemImage:"lock.shield", description:Text("隔离配置不匹配，未打开资料库。"))
    }
}

// Only these commands are exposed. The caller cannot supply data, a path, or a library.
extension Lab {
    enum LocalCommand { case save, restore, undo }
    static func owns(_ library: OfflineLibrary) -> Bool { library === session && input == Policy() }
    static func perform(_ action: LocalCommand) throws {
        guard let library = session, owns(library), shared.localStarted,
              !shared.started, !LibrarySync.shared.enabled, !LibraryBackups.shared.automatic else { throw Denial.revoked }
        switch action {
        case .save: try library.backup()
        case .restore, .undo:
            guard !isRestoring else { throw Denial.revoked }
            undoRequested = action == .undo
            isRestoring = true; defer { isRestoring = false; undoRequested = false }
            do { try library.restoreSlot(undo: action == .undo) }
            catch let error as BackupError {
                switch error {
                case .undoChanged, .undoUnverified: LibrarySync.shared.showUndoBlock(error)
                default: break
                }
                throw error
            }
        }
    }
    private static func localChecks(_ context: ModelContext) async throws {
        try await Task.sleep(for:.milliseconds(650))
        guard let library = session, Audit.count("actual.open") == 1 else { throw Denial.profile }
        func verify(_ titles: [String]) throws {
            let fresh = ModelContext(context.container)
            let prompts = try fresh.fetch(FetchDescriptor<Prompt>())
            let journal = try fresh.fetch(FetchDescriptor<ProbeJournal>())
            guard prompts.map(\.title).sorted() == titles, prompts.allSatisfy({$0.content == "Offline fixture " + $0.title}),
                  (journal.isEmpty || (journal.count == 1 && (try? SixStore.replacementPending(fresh)) == true)), !context.hasChanges, !LibrarySync.shared.enabled, !LibraryBackups.shared.automatic,
                  !events.contains(where:{$0.hasPrefix("mock.")}) else { throw Denial.origin }
            log("check.prompts=\(titles.count).journals=\(journal.count).sync=off.mock=0")
        }
        func blocked(_ name:String, _ attempt: () async throws -> Void) async throws {
            let start = Audit.events.count
            let snapshot = try BackupService.makeBackup(in:ModelContext(context.container))
            var rejected = false
            let expected: Denial = name.hasPrefix("revoked") || name == "before-start" ? .revoked : .archive
            do { try await attempt() } catch let error as Denial where error == expected {
                rejected = true; log("reject.\(name).\(error)")
            }
            let after = try BackupService.makeBackup(in:ModelContext(context.container))
            guard rejected, snapshot.prompts == after.prompts, snapshot.categories == after.categories,
                  !Audit.events.dropFirst(start).contains(where: {$0 == "write" || $0 == "backup.write" || $0.hasPrefix("import.") || $0 == "file.read" || $0 == "safety.write" }) else { throw Denial.archive }
            try verify(snapshot.prompts.map(\.title).sorted())
            log("unchanged.\(name).writes=0.externalAccess=0")
        }
        try await blocked("before-start") { try perform(.restore) }
        log("WAIT_START")
        try await wait("operator") { FileManager.default.fileExists(atPath:LabRecord.root.appendingPathComponent("start").path) }
        log("operator.local-only"); shared.localStarted = true
        if scenario == "local" {
            try verify([])
            let category = try context.fetch(FetchDescriptor<PromptCategory>()).first!.name
            func insert(_ title:String) throws {
                context.insert(Prompt(title:title,category:category,content:"Offline fixture " + title)); try context.save()
            }
            try insert("A"); try perform(.save); try insert("B"); try verify(["A","B"])
            let own = try library.readArchive()
            let other = LabRecord.root.appendingPathComponent("other",isDirectory:true)
            try FileManager.default.createDirectory(at:other,withIntermediateDirectories:false)
            let foreign = try OfflineLibrary.launch(Policy(),scratch:other)
            try foreign.add("Foreign"); try foreign.backup()
            let payload = try foreign.snapshot()
            let url = other.appendingPathComponent(input.directory + "/current")
            let slot = LabRecord.root.appendingPathComponent(input.directory + "/current")
            guard url.lastPathComponent == slot.lastPathComponent else { throw Denial.origin }
            let external = other.appendingPathComponent("test.json")
            let plain = try BackupService.encode(payload)
            try plain.write(to:external)
            try BackupService.validate(BackupService.decode(plain))
            log("fixtures.ready")
            try await blocked("picker-url") { _ = try await BackupInput.read(external) }
            try await blocked("safety-url") { _ = try LocalSafetyCopy.read(external) }
            try await blocked("raw-url") { _ = try BoundedFileReader.read(url:external,maximumByteCount:1024) }
            let handle = try FileHandle(forReadingFrom:external)
            try await blocked("open-handle") { _ = try BoundedFileReader.read(fileHandle:handle,maximumByteCount:1024) }
            guard try handle.offset() == 0 else { throw Denial.path }; try handle.close()
            try await blocked("unlock") { _ = try await BackupInput.unlock(plain,password:"mock") }
            guard LocalSafetyCopy.entries(in:other).isEmpty, await LocalSafetyCopy.Inspector.shared.protection(of:external) == .unknown,
                  !Audit.events.contains(where: { $0.hasPrefix("import.") || $0 == "file.read" }) else { throw Denial.path }
            log("no.external.metadata.scope.open.read")
            try await blocked("decoded") { _ = try BackupService.importBackup(payload,mode:.replace,in:context,createsSafetyBackup:false,save:{ _ in fatalError("unexpected save") }) }
            try await blocked("merge") { _ = try BackupService.importBackup(payload,mode:.merge,in:context) }
            try foreign.readArchive().write(to:slot,options:.atomic)
            try await blocked("foreign-same-name") { try perform(.restore) }
            var corrupted = own; corrupted[corrupted.count-1] ^= 1
            try corrupted.write(to:slot,options:.atomic)
            try await blocked("tamper") { try perform(.restore) }
            try own.write(to:slot,options:.atomic)
            try perform(.restore); try verify(["A"]); log("restored.A")
        } else if scenario == "failUndo" {
            try verify(["A"])
            let original = try library.readArchive(safety:true)
            do { try perform(.undo); throw Denial.origin } catch OfflineLibrary.Injected.save { log("undo.injected-save-failure") }
            guard try library.readArchive(safety:true) == original else { throw Denial.archive }
            try verify(["A"]); log("undo.preserved")
            NotificationCenter.default.post(name:Notification.Name("local.panel"),object:nil)
            try await wait("panel") { events.contains("panel.mounted") }
            try await Task.sleep(for:.milliseconds(650))
        } else if scenario == "undo" {
            try verify(["A"]); log("reopened.A")
            try perform(.undo); try verify(["A","B"]); log("undo.AB")
        } else {
            try verify(["A","B"]); log("reopened.AB")
            let previous = try library.readArchive()
            library.invalidate(); session = nil; shared.localStarted = false
            try await blocked("revoked-slot") { try perform(.restore) }
            try await blocked("revoked-callback") { try library.restore(previous) }
        }
    }
}

struct LabPanel: View {
    @ObservedObject private var lab = Lab.shared
    @State private var message = ""
    @State private var action: Lab.LocalCommand?
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Label("本机测试备份",systemImage:"lock.shield").font(.headline)
            Text("仅限当前测试库，不读取外部文件。")
            Group {
                Button("备份当前测试库") { run(.save) }
                Button("恢复测试备份") { action = .restore }
                Button("撤回上次恢复") { action = .undo }
            }.disabled(!lab.localStarted)
            if !message.isEmpty { Text(message) }
        }.padding(18).background(.regularMaterial,in:RoundedRectangle(cornerRadius:20))
        .onAppear { Lab.log("panel.mounted") }
        .confirmationDialog("替换当前测试库？", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } })) {
            if let action { Button("替换", role:.destructive) { run(action) } }
        }
    }
    private func run(_ action:Lab.LocalCommand) {
        do { try Lab.perform(action); message = "操作完成" } catch let error as BackupError { message = error.localizedDescription } catch { message = "未找到可验证的本库备份，操作已停止。" }
    }
}
