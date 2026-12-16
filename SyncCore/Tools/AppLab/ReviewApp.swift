#if REVIEW_PANEL
import SwiftUI
@main struct ReviewApp:App {
    var body: some Scene {
        #if os(macOS)
        Window("PromptDock · 资料比较", id:"review"){ReviewScreen().frame(minWidth:860,minHeight:580)}.defaultSize(width:1050,height:710)
        #else
        WindowGroup{ReviewScreen()}
        #endif
    }
}
struct ReviewScreen:View {
    @StateObject var model=ReviewModel()
    @State var ask=false
    @State var started=false
    var body: some View {
        VStack(spacing:0) {
            Label("模拟资料 · 未连接 iCloud",systemImage:"lock.shield").font(.footnote.weight(.medium)).foregroundStyle(.secondary).padding(10)
            Divider()
            switch model.page {
            case .gate:
                ScrollView {
                    VStack(alignment:.leading,spacing:20){
                        Label("比较资料",systemImage:"rectangle.split.2x1").font(.title.bold())
                        Text("持续同步已关闭。比较不会开启同步，也不会改变自动备份设置。")
                        Picker("模拟资料库",selection:$model.example){Text("日常示例").tag("Demo");Text("普通旧库").tag("Control");Text("已恢复的旧库").tag("Legacy");Text("离线编辑的旧库").tag("Edit")}.pickerStyle(.menu)
                        Button("比较资料…"){ask=true}.buttonStyle(.borderedProminent).controlSize(.large)
                        if !model.notice.isEmpty {Label(model.notice,systemImage:"checkmark.circle").foregroundStyle(.secondary)}
                    }.frame(maxWidth:450,alignment:.leading).padding(24).padding(.top,45)
                }.frame(maxWidth:.infinity)
            case .list:ReviewList(model:model)
            default:ReviewPages(model:model)
            }
        }.alert("比较本机和模拟云端的资料？",isPresented:$ask){
            Button("取消",role:.cancel){};Button("比较资料"){model.compare()}
        }message:{Text("只允许本次读取模拟云端。比较不会修改资料，取消后不再读取。")}
        .task {
            guard !started else{return};started=true
            #if os(macOS)
            NSApp.setActivationPolicy(.regular);NSApp.activate(ignoringOtherApps:true)
            try? await Task.sleep(for:.milliseconds(450))
            if let w=NSApp.windows.first(where:{$0.isVisible && $0.canBecomeKey}) { w.setFrame(NSRect(x:35,y:35,width:1050,height:740),display:true);w.center();w.makeKeyAndOrderFront(nil) }
            #endif
            await model.exercise()
        }
    }
}
extension ReviewModel {
    func exercise() async {
        let args=CommandLine.arguments
        guard let i=args.firstIndex(of:"-exercise"),i+1<args.count,FileManager.default.fileExists(atPath:root.appendingPathComponent("events.txt").path) else{return}
        var log=""
        func emit(_ event:String){log+=event+"\n";try? Data(log.utf8).write(to:root.appendingPathComponent("events.txt"),options:.atomic)}
        func verify(_ ok:Bool,_ name:String)throws{guard ok else{emit("FAIL "+name);throw RVault.Failure.unverified};emit("PASS "+name)}
        func shot(_ name:String)async throws{
            try await Task.sleep(for:.milliseconds(400));emit("shot."+name)
            for _ in 0..<160 {if FileManager.default.fileExists(atPath:root.appendingPathComponent(name+".ok").path){return};try await Task.sleep(for:.milliseconds(100))};throw RVault.Failure.expired
        }
        do {
            try verify(vault==nil && requested==0,"gate-no-read")
            let seed=RPair.sample()
            if args[i+1]=="first" {
                compare();category="工作";toggle("prompt:weekly");toggle("prompt:email")
                try verify(count==0 && checkedVisible.count==2,"checks-only-filtered-no-actions")
                choose(.keepLocal,ids:checkedVisible.map(\.id));try verify(count==2,"explicit-batch")
                category="生活";try verify(checked.isEmpty && count==1 && plan["prompt:cloud"] == .keepCloud,"no-hidden-actions")
                cancelPreview();try verify(requested==1 && !FileManager.default.fileExists(atPath:location.path),"cancel-zero-files");try await shot("cancel")
                compare();try await shot("list");focus="prompt:brief";try await shot("detail")
                toggle("prompt:brief");choose(.keepCloud,ids:["prompt:brief"]);focus=nil
                toggle("prompt:email");toggle("prompt:weekly");choose(.keepLocal,ids:checkedVisible.map(\.id));toggle("prompt:remove");choose(.deleteLocal,ids:["prompt:remove"])
                summary();try verify(count==6 && !allowed,"six-actions-delete-not-yet-approved");approved=deletes;back();summary();try verify(!allowed,"back-revokes-delete");try await shot("summary")
                approved=deletes;try start();guard let v=vault else{throw RVault.Failure.invalidSelection};try verify(try v.backup()==seed,"verified-full-pair")
                for _ in 0..<3 {_ = try v.step()};done=v.completed;left=v.remaining;try verify(done.count==3 && left.count==3,"interrupted-at-three");try await shot("partial")
            }else{
                compare();try verify(page == .result && done==["prompt:brief","prompt:cloud","prompt:email"] && left.count==3,"reconciled-after-process-exit")
                guard let current=snapshot else{throw RVault.Failure.stale}
                for id in seed.local.records.keys where !done.contains(id){try verify(current.local.records[id]==seed.local.records[id] && current.cloud.records[id]==seed.cloud.records[id] && current.base[id]==seed.base[id],"untouched-"+id)}
                try await shot("reopened");restorePreview();restoring=Set(lines.map(\.id));try await shot("restore");restoreSummary();try verify(!allowed && deletes.count==1 && restoring.count==3,"restore-delete-gated");approved=deletes;try start()
                guard let v=vault else{throw RVault.Failure.invalidSelection};while v.active {_ = try v.step()};try reconcile()
                try verify(try v.backup()==current,"restore-protected-by-new-backups")
                let final=try v.read()
                for (a,b) in [(seed.local,final.local),(seed.cloud,final.cloud)]{var rows=b.records;for id in a.records.keys {rows[id]?.version=a.records[id]!.version};try verify(a.records==rows && a.origin==b.origin,"restored-content-and-origin")}
                try verify(lines.filter(\.deleting).map(\.id)==["local|prompt:cloud"],"restore-removal-described");try await shot("result");try ReviewChecks.run(root.appendingPathComponent("checks"));emit("PASS matrix")
            }
            emit("DONE")
        }catch{emit("FAIL \(error)")}
    }
}
#endif
