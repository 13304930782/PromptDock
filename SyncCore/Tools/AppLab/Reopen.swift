#if OFFLINE_APP && REOPEN_LAB
import Foundation
import SwiftData

extension Lab {
    static var injectUndoFailure = false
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
        log("confirmed.mock-only.3043")
        LibrarySync.shared.enable(context)
    }
    static func failedUndo() throws {
        let bytes = try rollbackBytes()
        injectUndoFailure = true; defer { injectUndoFailure = false }
        do { try perform(.undo); throw Denial.origin }
        catch OfflineLibrary.Injected.save { log("undo.injected-save-failure") }
        guard try rollbackBytes() == bytes else { throw Denial.archive }
        log("fence.rollback-intact")
    }
    static func reopen(_ context:ModelContext) async throws {
        let sync = LibrarySync.shared, cloud = try PairCloud(), step = pairStep
        try record("disk",context,cloud)
        func requireBlocked() throws {
            guard !sync.enabled, sync.restoreBlocked, sync.failed, sync.message != nil,
                  !prefs.bool(forKey:"cloudSync.optIn.v1"), sync.labStore == nil,
                  try SixStore.replacementPending(context), Audit.count("safety.write") == 0 else { throw Denial.revoked }
        }
        if step == "finalReEdits" || step == "finalReCheck" {
            guard !sync.enabled else { throw Denial.revoked }
            let copy = LabRecord.root.appendingPathComponent("expected-rollback")
            if step == "finalReEdits" {
                try perform(.restore); try record("restored",context,cloud)
                try rollbackBytes().write(to:copy,options:.atomic)
                let rows = try context.fetch(FetchDescriptor<Prompt>())
                guard let a = rows.first(where:{$0.title == "A"}), let c = rows.first(where:{$0.title == "C"}) else { throw Denial.origin }
                context.insert(Prompt(title:"G",category:c.category,content:"new-local",createdDate:Date()))
                c.content = "edited-local"; c.updatedDate = Date(); context.delete(a)
                try context.save(); try record("edited",context,cloud)
            }
            let start = Audit.events.count
            do { try perform(.undo); throw Denial.origin }
            catch BackupError.undoChanged { log("undo.blocked-edits") }
            try requireBlocked()
            guard !Audit.events.dropFirst(start).contains(where: { $0 == "write" || $0 == "backup.write" || $0.hasPrefix("import.") }) else { throw Denial.archive }
            try record("afterUndo",context,cloud)
            let notice = sync.message
            log("undo.reason=" + (notice ?? "-"))
            mergeAuthorized = true; defer { mergeAuthorized = false }
            sync.enable(context); await sync.waitForMerge(); try requireBlocked()
            guard notice == sync.message, notice == BackupError.undoChanged.localizedDescription else { throw Denial.origin }
            log("sync.same-reason"); try record("retrySync",context,cloud)
            guard try rollbackBytes() == Data(contentsOf:copy) else { throw Denial.archive }
            log("rollback.identical"); return
        }
        if step.hasPrefix("merge") {
            guard !sync.enabled, !prefs.bool(forKey:"cloudSync.optIn.v1") else { throw Denial.revoked }
            let mode = String(step.dropFirst(5))
            guard ["Control","Restore","Undo"].contains(mode) else { throw Denial.origin }
            if mode != "Control" { try perform(.restore); try record("restored",context,cloud) }
            if mode == "Undo" {
                try failedUndo(); try record("failedUndo",context,cloud)
                guard try SixStore.replacementPending(context) else { throw Denial.revoked }
                try perform(.undo); try record("undone",context,cloud)
                guard try !SixStore.replacementPending(context), proof.first?.local == proof.last?.local else { throw Denial.archive }
            }
            try record("request",context,cloud)
            shared.showMerge = true
            let file = LabRecord.root.appendingPathComponent("approve-mock")
            for _ in 0..<600 {
                if (try? String(contentsOf:file,encoding:.utf8)) == "approved3043-\(device)-\(mode)" { break }
                try await Task.sleep(for:.milliseconds(50))
            }
            guard try String(contentsOf:file,encoding:.utf8) == "approved3043-\(device)-\(mode)" else { throw Denial.revoked }
            guard shared.showMerge else { throw Denial.revoked }
            shared.confirmSignal = true
            try await wait("confirmed") { approved }
            await sync.waitForMerge()
            mergeAuthorized = false
            prefs.synchronize()
            try record("outcome",context,PairCloud(),sync.labStore)
            log("result.failed=\(sync.failed).message=\(sync.message ?? "-")")
            if !sync.differences.isEmpty { log("decisions.unresolved") }
            if mode == "Restore" {
                try requireBlocked(); log("fence.blocked")
                try rollbackBytes().write(to:LabRecord.root.appendingPathComponent("expected-rollback"),options:.atomic)
                return
            }
            guard !sync.failed, sync.enabled, sync.labStore != nil, proof.contains(where:{$0.stage == "afterSend"}) else { throw Denial.revoked }
        } else if step == "finalReActor", try SixStore.replacementPending(context) {
            let original = try Data(contentsOf:LabRecord.root.appendingPathComponent("expected-rollback"))
            guard try rollbackBytes() == original else { throw Denial.archive }
            mergeAuthorized = true; defer { mergeAuthorized = false }
            sync.enable(context); await sync.waitForMerge(); try requireBlocked(); try record("retry",context,cloud)
            try failedUndo(); try record("failedUndo",context,cloud)
            sync.enable(context); await sync.waitForMerge(); try requireBlocked(); try record("retryAgain",context,cloud)
            guard try rollbackBytes() == original else { throw Denial.archive }
            log("fence.reopen-blocked")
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
