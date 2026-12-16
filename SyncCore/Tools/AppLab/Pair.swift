#if PAIR_LAB
import SwiftData
import Foundation

extension Lab {
    static var pairStep: String {
        let args = ProcessInfo.processInfo.arguments
        return args[args.firstIndex(of:"-step")!+1]
    }
    enum PairError: Error { case mismatch(String) }
    static func pair(_ context: ModelContext) throws {
        let step = pairStep, sync = LibrarySync.shared
        let cloud = try PairCloud()
        let base = ["A":"a0","B":"b0","C":"c0","D":"d0"]
        let normal = ["A":"peer-edit","B":"b0","C":"c0","D":"actor-edit"]
        let changed = ["A":"peer-edit","C":"peer-update","D":"actor-edit","E":"peer-new"]
        let final = ["A":"receipt-lost","C":"peer-update","D":"actor-edit","E":"peer-new"]
        let separate = ["A":"receipt-lost","C":"peer-update","D":"peer-latest","F":"peer-extra"]
        func require(_ ok:Bool,_ label:String) throws { if !ok { throw PairError.mismatch(label) } }
        func rows() throws -> [Prompt] { try context.fetch(FetchDescriptor<Prompt>()) }
        func row(_ name:String) throws -> Prompt {
            guard let p = try rows().first(where:{$0.title == name}) else { throw PairError.mismatch(name) }; return p
        }
        func add(_ title:String,_ value:String) throws {
            guard let category = try context.fetch(FetchDescriptor<PromptCategory>()).sorted(by:{$0.name<$1.name}).first else { throw PairError.mismatch("category") }
            context.insert(Prompt(title:title,category:category.name,content:value,createdDate:Date(timeIntervalSince1970:1700000000)))
        }
        func edit(_ name:String,_ value:String) throws {
            let prompt = try row(name); prompt.content = value; prompt.updatedDate = prompt.updatedDate.addingTimeInterval(60)
        }
        func check(_ expected:[String:String]) throws {
            let reader = ModelContext(context.container)
            let live = try reader.fetch(FetchDescriptor<Prompt>()).sorted { $0.title<$1.title }
            log("disk."+live.map { "\($0.title):\($0.content):\($0.id)" }.joined(separator:";"))
            try require(live.count == expected.count && Set(live.map(\.title)) == Set(expected.keys) && live.allSatisfy{ expected[$0.title] == $0.content },"disk")
        }
        func ledger() throws -> Data {
            let journals = try ModelContext(context.container).fetch(FetchDescriptor<ProbeJournal>())
            try require(journals.count == 1,"ledger count");return journals[0].payload
        }
        func disabled() throws {
            try require(!sync.enabled,"not disabled")
            let before = try ledger()
            if step == "offRestore" {
                try perform(.restore); log("local.replaced.while-off")
                try check(["A":"a0","B":"b0","C":"c0"])
            } else {
                try check(["A":"a0","B":"b0","C":"c0"])
                try perform(.undo); log("local.undone.while-off"); try check(final)
            }
            sync.enable(context)
            try require(!sync.enabled && !prefs.bool(forKey:"cloudSync.optIn.v1") && before == (try ledger()),"enable guard")
            log("reenable.blocked.OFFLINE_APP.ledger-unchanged.no-transfer")
        }
        if step == "seed" {
            try require(!sync.enabled,"seed")
            for n in ["A","B","C"] { try add(n,base[n]!) }
            try context.save(); try perform(.save)
            try add("D","d0"); try context.save()
            try perform(.restore); try check(["A":"a0","B":"b0","C":"c0"])
            try perform(.undo); try check(base)
            log("preflight.authenticated-restore-and-undo")
            try cloud.persist(); return
        }
        if ["offRestore","offUndo"].contains(step) { try disabled(); try cloud.persist(); return }
        try require(sync.enabled,"fixture not enabled")
        if step == "join" {
            try check([:]); for c in try context.fetch(FetchDescriptor<PromptCategory>()) { context.delete(c) }; try context.save()
        }
        let daily = try DailyRows(context:context,account:"offline-pair",baseline:nil,pending:nil,candidate:nil,legacyRead:.missing)
        defer { daily.shutdown() }
        let store = daily.store
        func inspect(_ name:String) {
            let q = store.state
            log("\(name).enabled=\(sync.enabled).pending=\(q.queue.count).sendable=\(store.sendable.count).conflicts=\(q.conflicts.count).rivals=\(q.rivals?.count ?? 0).deferred=\(q.deferred.count).batch=\(store.outstandingBatch != nil)")
            log("deleted=" + q.known.filter{$0.value == .tombstone}.keys.sorted().joined(separator:","))
        }
        defer { inspect("end") }
        func compare(_ expected:[String:String], tombstones:Int = 0, pending:Int = 0) throws {
            try check(expected)
            let projected = try LegacyProjection.project(store.committedLibrary())
            let known = store.state.known, cloudLive = cloud.rows.filter{$0.value != .tombstone}
            try require(known == cloud.rows && projected == cloudLive && cloud.rows.count - cloudLive.count == tombstones,"cloud comparison")
            try require(store.state.queue.count == pending && store.sendable.count == pending && store.state.conflicts.isEmpty && store.state.rivals?.isEmpty != false && store.state.deferred.isEmpty && store.outstandingBatch == nil && store.state.legacy?.holds.isEmpty != false,"outbox")
            if pending == 0 { try require(store.state.remote == cloud.rows,"unverified remote") }
            log("matched.live=\(projected.count).deleted=\(tombstones).pending=\(pending)")
        }
        func barred(_ action:LocalCommand) throws {
            let before = try ledger(), count = Audit.events.count
            try require(sync.enabled && shared.localStarted && !shared.started && !LibraryBackups.shared.automatic,"wrong gate")
            do { try perform(action); throw PairError.mismatch("unexpected restore") }
            catch Denial.revoked { log("blocked.\(action).sync-enabled") }
            try require(try ledger() == before && Audit.events.count == count && !context.hasChanges,"side effect")
        }
        func save() throws { try context.save(); try daily.captureNow(); inspect("captured") }
        inspect("start")
        switch step {
        case "first": try cloud.send(store); try compare(base)
        case "join":
            try cloud.pull(store); try compare(base); try edit("A","peer-edit"); try save(); try cloud.send(store)
        case "respond":
            try cloud.pull(store); try require(try row("A").content == "peer-edit","first direction")
            try edit("D","actor-edit"); try save(); try cloud.send(store); try compare(normal)
        case "confirm": try cloud.pull(store); try compare(normal); log("bidirectional.control")
        case "offlineRestore", "offlineUndo":
            sync.networkChanged(false); try require(sync.phase == .offline,"network")
            try barred(step == "offlineRestore" ? .restore : .undo); try check(normal)
        case "changes":
            try edit("C","peer-update"); context.delete(try row("B")); try add("E","peer-new"); try save()
            try cloud.send(store); try compare(changed,tombstones:1)
        case "reconnect":
            sync.networkChanged(false); sync.networkChanged(true)
            try cloud.pull(store); try compare(changed,tombstones:1); try barred(.undo); try compare(changed,tombstones:1)
        case "lost":
            try edit("A","receipt-lost"); try save(); try cloud.send(store,loseReceipt:true); try compare(final,tombstones:1,pending:1)
        case "readLost": try cloud.pull(store); try compare(final,tombstones:1)
        case "retry":
            try compare(final,tombstones:1,pending:1); try cloud.send(store); try compare(final,tombstones:1)
        case "finalActor","finalPeer": try compare(final,tombstones:1)
        case "disable":
            try compare(final,tombstones:1); daily.shutdown(); sync.disable(); prefs.synchronize(); try require(!sync.enabled,"disable"); log("user.disabled")
        case "whileOff":
            try edit("D","peer-latest"); context.delete(try row("E")); try add("F","peer-extra"); try save(); try cloud.send(store); try compare(separate,tombstones:2)
        case "finalIndependent": try compare(separate,tombstones:2)
        default: throw PairError.mismatch("step")
        }
        try cloud.persist()
    }
}
#endif
