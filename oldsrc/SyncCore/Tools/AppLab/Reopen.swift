#if OFFLINE_APP && REOPEN_LAB
import Foundation
import SwiftData

extension Lab {
    static var mergeAuthorized = false
    static var approved = false
    static var proof = [Frame]()
    struct Frame: Encodable {
        var stage:String
        var local,cloud:SixStore.Rows
        var ledger:SixStore.Ledger
        var enabled:Bool
        var phase:String
        var decisions:Int
        var ready:SixStore.Rows?
    }
    static func record(_ stage:String,_ context:ModelContext,_ cloud:PairCloud,_ store:SixStore? = nil) throws {
        let reader = ModelContext(context.container)
        let journals = try reader.fetch(FetchDescriptor<ProbeJournal>())
        guard journals.count == 1 else { throw Denial.origin }
        let q = try JSONDecoder().decode(SixStore.Ledger.self,from:journals[0].payload)
        let local = try LegacyProjection.project(CloudLibrary(library:BackupService.makeBackup(in:reader)))
        let sync = LibrarySync.shared
        let prompts = try reader.fetch(FetchDescriptor<Prompt>()).map { $0.title+":"+$0.content }.sorted()
        log("trace.\(stage) \(prompts) enabled=\(sync.enabled) phase=\(sync.phase) queued=\(q.queue.count) conflicts=\(q.conflicts.count) choices=\(sync.differences.count) drafts=\(q.drafts?.count ?? 0)")
        proof.append(Frame(stage:stage,local:local,cloud:cloud.rows,ledger:q,enabled:sync.enabled,phase:String(describing:sync.phase),decisions:sync.differences.count,ready:store?.sendable))
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        try enc.encode(proof).write(to:LabRecord.root.appendingPathComponent("trace.json"),options:.atomic)
    }
    static func approveMerge(_ context:ModelContext) {
        guard !approved, shared.confirmSignal, pairStep.hasPrefix("merge"), !shared.started, shared.localStarted else { log("FAIL invalid approval");return }
        approved = true; mergeAuthorized = true
        log("confirmed.mock-only.3034")
        LibrarySync.shared.enable(context)
    }
    static func reopen(_ context:ModelContext) async throws {
        let sync = LibrarySync.shared, cloud = try PairCloud(), step = pairStep
        try record("disk",context,cloud)
        if step.hasPrefix("merge") {
            guard !sync.enabled, !prefs.bool(forKey:"cloudSync.optIn.v1") else { throw Denial.revoked }
            let mode = String(step.dropFirst(5))
            guard ["Control","Restore","Undo"].contains(mode) else { throw Denial.origin }
            if mode != "Control" { try perform(.restore); try record("restored",context,cloud) }
            if mode == "Undo" { try perform(.undo); try record("undone",context,cloud) }
            try record("request",context,cloud)
            shared.showMerge = true
            let file = LabRecord.root.appendingPathComponent("approve-mock")
            try await wait("approval") { (try? String(contentsOf:file,encoding:.utf8)) == "approved3034-\(device)-\(mode)" }
            guard shared.showMerge else { throw Denial.revoked }
            shared.confirmSignal = true
            try await wait("confirmed") { approved }
            await sync.waitForMerge()
            mergeAuthorized = false
            prefs.synchronize()
            try record("outcome",context,PairCloud(),sync.labStore)
            log("result.failed=\(sync.failed).message=\(sync.message ?? "-")")
            if !sync.differences.isEmpty { log("decisions.unresolved") }
            guard !sync.failed, sync.enabled, sync.labStore != nil, proof.contains(where:{$0.stage == "afterSend"}) else { throw Denial.revoked }
        } else if step == "finalRePeer" {
            guard sync.enabled else { throw Denial.revoked }
            let daily = try DailyRows(context:context,account:"offline-pair",baseline:nil,pending:nil,candidate:nil,legacyRead:.missing)
            defer { daily.shutdown() }
            try cloud.pull(daily.store); try record("received",context,cloud,daily.store)
        } else {
            guard sync.enabled else { throw Denial.revoked }
            log("reopened.no-automatic-choice")
        }
    }
}
#endif
