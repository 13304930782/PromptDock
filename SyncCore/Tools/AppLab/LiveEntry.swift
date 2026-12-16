#if REVIEW_LIVE
import SwiftUI
import SwiftData
struct LiveEntry:View {
    @Environment(\.modelContext) var context
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model=ReviewModel()
    @State private var open=false
    @State private var authorized=false
    @State private var blocked=false
    var body:some View {
        Group {
        if !open {
            VStack(spacing:0){
                HStack {Text("设置 · 隐私").font(.title2.bold());Spacer();Button("完成"){dismiss()}}.padding()
                Form {
                    Section("模拟资料 · 未连接 iCloud") {
                        LabeledContent("持续同步",value:"已关闭")
                        LabeledContent("自动备份",value:LibraryBackups.shared.automatic ? "已开启":"已关闭")
                        Button("比较资料…") {
                            blocked=LibrarySync.shared.restoreBlocked || (try? SixStore.replacementPending(context)) != false
                            authorized=false;open=true;Lab.log("live.request.blocked=\(blocked)")
                        }.accessibilityIdentifier("compare")
                    }
                }.formStyle(.grouped)
            }
        }else{
            VStack(spacing:0){
                Label("模拟资料 · 未连接 iCloud",systemImage:"lock.shield").font(.footnote).padding(10)
                Divider()
                if !authorized {
                    VStack(alignment:.leading,spacing:20){
                        Text(blocked ? "恢复保护已开启":"比较本机和模拟云端的资料？").font(.title2.bold())
                        Text(blocked ? LibrarySync.shared.message ?? "整库恢复尚未核实，已暂停比较。":"只允许本次读取模拟云端。比较不会写入，也不会开启同步或更改自动备份。")
                        HStack {
                            Button("取消"){open=false}.accessibilityIdentifier("deny")
                            Spacer()
                            if !blocked {Button("比较资料"){model.context=context;Lab.log("live.approvedRead");model.compare();authorized=true}.buttonStyle(.borderedProminent).accessibilityIdentifier("allow")}
                        }
                    }.padding(24).frame(maxWidth:520,maxHeight:.infinity)
                } else if model.page == .list {ReviewList(model:model)}
                else if model.page == .gate {Text("已关闭").onAppear{open=false}}
                else {ReviewPages(model:model)}
            }
        }
        }.interactiveDismissDisabled(model.page == .progress)
        .onChange(of:model.page){_,p in Lab.log("live.page.\(p)");if p == .gate {open=false}}

    }
}
@MainActor enum LiveProof {
    static var n=0
    static func capture(_ pair:RPair,_ stage:String)throws {
        n+=1;let name="proof-\(Lab.pairStep)-\(n)-\(stage).json"
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        try encoder.encode(pair).write(to:LabRecord.root.appendingPathComponent(name),options:.withoutOverwriting)
        for row in RPlan.rows(pair) where row.kind != .unchanged { Lab.log("live.diff.\(row.title).\(row.kind).\(row.choices)") }
    }
    static func localProof(_ context:ModelContext,_ name:String)throws -> Data {
        let reader=ModelContext(context.container)
        let lib=try BackupService.makeBackup(in:reader)
        let rows=try LegacyProjection.project(CloudLibrary(library:lib))
        let journal=try reader.fetch(FetchDescriptor<ProbeJournal>())
        guard journal.count==1 else{throw Denial.origin}
        let q=try JSONDecoder().decode(SixStore.Ledger.self,from:journal[0].payload)
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let data=try encoder.encode(["rows":encoder.encode(rows),"journal":journal[0].payload,"rollback":Lab.rollbackBytes()])
        try data.write(to:LabRecord.root.appendingPathComponent("disk-\(Lab.pairStep)-\(name).json"),options:.atomic)
        Lab.log("live.disk.\(name).queue=\(q.queue.count).fence=\(q.restoreFence != nil)")
        return data
    }
    static func start(_ context:ModelContext) async throws {
        #if os(macOS)
        NSApp.setActivationPolicy(.regular);NSApp.activate(ignoringOtherApps:true)
        #endif
        let sync=LibrarySync.shared
        if Lab.pairStep=="liveFence" {try Lab.perform(.restore);guard try SixStore.replacementPending(context) else{throw Denial.origin}}
        let initial=try localProof(context,"entry")
        guard !sync.enabled,!LibraryBackups.shared.automatic else{throw Denial.origin}
        Lab.mergeAuthorized=true;sync.enable(context);Lab.mergeAuthorized=false
        sync.networkChanged(false);sync.networkChanged(true);sync.syncNow(context);await sync.observe(context)
        await LibraryBackups.shared.observe(context)
        guard !sync.enabled,!sync.busy,sync.labStore==nil,try localProof(context,"retry")==initial else{throw Denial.origin}
        Lab.log("live.noTransfer")
    }
}
#endif
