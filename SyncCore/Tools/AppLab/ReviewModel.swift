#if REVIEW_PANEL
import SwiftUI
#if REVIEW_LIVE
import SwiftData
#endif
#if os(iOS)
let thisDevice = "这台 iPhone"
#else
let thisDevice = "这台 Mac"
#endif
func batchLabel(_ choice:RChoice) -> String {
    switch choice {
    case .keepLocal: "用\(thisDevice)的版本替换模拟云端的版本"
    case .keepCloud: "用模拟云端的版本替换\(thisDevice)的版本"
    case .deleteLocal: "从\(thisDevice)删除"
    case .deleteCloud: "从模拟云端删除"
    }
}
func actionLabel(_ choice:RChoice,_ row:RDiff) -> String {
    if choice == .deleteLocal || choice == .deleteCloud { return batchLabel(choice)+"“\(row.title)”" }
    let toLocal = choice == .keepCloud
    let target = toLocal ? row.local : row.cloud
    let end = toLocal ? thisDevice : "模拟云端", source = toLocal ? "模拟云端" : thisDevice
    if target == nil { return "从\(source)添加到\(end)" }
    if target?.deleted == true { return "将\(source)的版本恢复到\(end)" }
    return batchLabel(choice)
}
struct RLine:Identifiable {
    let id:String,title:String,action:String,deleting:Bool
}
@MainActor final class ReviewModel:ObservableObject {
    enum Page { case gate, list, summary, progress, result, restore, failure }
    @Published var page:Page = .gate
    @Published var example = "Demo"
    @Published var focus:String?
    @Published var category = "全部分类" { didSet { checked=[]; approved=[]
        #if os(macOS)
        focus=displayRows.first?.id
        #else
        focus=nil
        #endif
     } }
    @Published var checked:Set<String>=[]; @Published var excluded:Set<String>=[]; @Published var approved:Set<String>=[]; @Published var restoring:Set<String>=[]
    @Published var choices:[String:RChoice]=[:]
    @Published var notice=""; @Published var lines=[RLine](); @Published var done=[String](); @Published var left=[String](); @Published var uncertain=false; @Published var stopping=false
    #if REVIEW_LIVE
    var vault:LiveVault?, context:ModelContext?, resuming=false
    var canResumeRestore:Bool {vault?.isRestore == true && vault?.active == true && !left.isEmpty}
    func resumeRestore(){
        guard canResumeRestore else{return}
        resuming=true;lines=lines.filter{left.contains($0.id)};restoring=Set(left);approved=[];original=snapshot;page = .summary
    }
    #else
    var vault:RVault?
    #endif
    var snapshot:RPair?, original:RPair?, rows=[RDiff](), requested=0
    let root = URL.applicationSupportDirectory.appendingPathComponent("Review3068")
    var location:URL { root.appendingPathComponent(example) }
    var categories:[String] { Array(Set(rows.flatMap(groups))).sorted() }
    private func groups(_ r:RDiff) -> [String] { Array(Set([r.local,r.base,r.cloud].compactMap{$0}.filter{!$0.deleted}.map(\.category)+[r.category])) }
    var visible:[RDiff] { rows.filter{category=="全部分类" || groups($0).contains(category)} }
    let sectionOrder:[RKind] = [.conflict,.deletion,.overwrite,.unknown,.addition,.unchanged]
    var displayRows:[RDiff] {
        let groups=Dictionary(grouping: visible, by: \.kind)
        return sectionOrder.flatMap { kind in
            (groups[kind] ?? []).sorted { a,b in a.title == b.title ? a.id < b.id : a.title < b.title }
        }
    }
    var checkedVisible:[RDiff] { visible.filter{checked.contains($0.id)} }
    var common:[RChoice] {
        guard let first=checkedVisible.first,checkedVisible.allSatisfy({compatible($0,first)}) else{return []}
        return first.choices
    }
    func compatible(_ a:RDiff,_ b:RDiff)->Bool {
        a.kind==b.kind && a.id.split(separator:":").first==b.id.split(separator:":").first && a.choices==b.choices && a.choices.allSatisfy{actionLabel($0,a)==actionLabel($0,b) || $0 == .deleteCloud || $0 == .deleteLocal}
    }
    func toggle(_ id:String){
        guard let row=visible.first(where:{$0.id==id}), row.automatic==nil, !row.choices.isEmpty else{return}
        if checked.remove(id) != nil { choices[id]=nil;return }
        if let first=checkedVisible.first,!compatible(first,row){ checked=[] }
        checked.insert(id)
    }
    func toggleVisible(){
        if !checked.isEmpty {checked=[];return}
        let eligible=visible.filter{$0.automatic==nil && !$0.choices.isEmpty}
        guard let first=eligible.first(where:{$0.id==focus}) ?? eligible.first else{return}
        checked=Set(eligible.filter{compatible(first,$0)}.map(\.id))
    }
    func choose(_ choice:RChoice,ids:[String]) {
        guard common.contains(choice),Set(ids).isSubset(of:Set(checkedVisible.map(\.id))) else{return}
        for id in ids {choices[id]=choice}
    }
    func skip(_ id:String){checked.remove(id);choices[id]=nil}
    func exclude(_ id:String){if !excluded.insert(id).inserted {excluded.remove(id)}}
    var plan:[String:RChoice] { var result=[String:RChoice]();for r in visible where !excluded.contains(r.id) {result[r.id]=r.automatic ?? choices[r.id]};return result }
    var count:Int {plan.count}
    var deletes:Set<String> {Set(lines.filter(\.deleting).map(\.id))}
    var allowed:Bool { !lines.isEmpty && deletes.isSubset(of:approved) }
    func clear(){category="全部分类"; choices=[:];excluded=[];lines=[];original=nil;restoring=[];done=[];left=[];stopping=false;uncertain=false;notice=""}
    func cancelPreview(){clear();snapshot=nil;vault=nil;rows=[];page = .gate;notice="已取消，未更改资料。"}
    func compare(){
        clear();requested+=1
        do {
            #if REVIEW_LIVE
            guard let context, !(try SixStore.replacementPending(context)), !LibrarySync.shared.restoreBlocked else{throw RVault.Failure.stale}
            resuming=false;let v=try LiveVault(store:LiveStore(context:context));vault=v
            let current=try v.read();snapshot=current;try LiveProof.capture(current,"compared")
            if v.active {try reconcile();return}
            #else
            let seed = try example == "Demo" ? RPair.sample() : RPair.fixture(example)
            if FileManager.default.fileExists(atPath:location.appendingPathComponent("review-state.json").path){
                let v=try RVault(root:location,seed:seed);vault=v;let current=try v.read()
                guard current.identity==seed.identity else{throw RVault.Failure.stale}
                if v.active {try reconcile();return};snapshot=current
            }else{vault=nil;snapshot=seed}
            #endif
            rows=RPlan.rows(snapshot!);page = .list
            #if os(macOS)
            focus=displayRows.first?.id
            #endif
        }catch{fail(error)}
    }
    var skipped:[RDiff] {let ids=Set(lines.map(\.id));return rows.filter{!ids.contains($0.id) && $0.kind != .unchanged}}
    func previous(){do{try reconcile()}catch{fail(error)}}
    func summary(){
        approved=[];let selected=plan
        lines=visible.compactMap{r in guard let c=selected[r.id] else{return nil};return RLine(id:r.id,title:r.title,action:(r.automatic == nil ? "":"自动新增 · ")+actionLabel(c,r),deleting:c == .deleteLocal || c == .deleteCloud)}
        page = .summary
    }
    func back(){
        approved=[]
        #if REVIEW_LIVE
        if resuming {resuming=false;original=nil;previous();return}
        #endif
        if original != nil {restorePreview()} else {page = .list}
    }
    func close(){cancelPreview();notice=""}
    func start() throws {
        guard allowed,let snapshot,page == .summary else{throw RVault.Failure.invalidSelection}
        #if REVIEW_LIVE
        guard let v=vault else{throw RVault.Failure.stale}
        if resuming {try v.reauthorizeRestore(snapshot:snapshot,keys:restoring,confirmDeletes:allowed);resuming=false;done=v.completed;left=v.remaining;page = .progress;return}
        #else
        let v=try vault ?? RVault(root:location,seed:snapshot);vault=v
        #endif
        if let original {try v.beginRestore(snapshot:snapshot,original:original,keys:restoring,confirmDeletes:allowed)}
        else {try v.begin(snapshot:snapshot,confirmed:plan,confirmDeletes:allowed)}
        done=[];left=v.remaining;page = .progress
    }
    func execute(){
        guard allowed,page == .summary else{return}
        do {try start()} catch {fail(error);return}
        Task {do {
            while let v=vault,v.active {
                try await Task.sleep(for:.milliseconds(550))
                if stopping {try v.cancel();break}
                _ = try v.step();done=v.completed;left=v.remaining
            }
            try reconcile()
        }catch{fail(error)}}
    }
    func reconcile() throws {
        guard let v=vault else{throw RVault.Failure.unverified}
        #if REVIEW_LIVE
        try v.reconcile();let current=try v.read();try LiveProof.capture(current,"reconciled")
        #else
        let current=try v.read(); guard current.identity == (try example == "Demo" ? RPair.sample() : RPair.fixture(example)).identity else {throw RVault.Failure.stale};try v.reconcile()
        #endif
        snapshot=current
        done=v.completed;left=v.remaining;uncertain=false
        if let old=try? v.backup(){
            rows=RPlan.rows(old); let actions=v.operations
            lines=(done+left).map{key in
                if let c=actions[key],let r=rows.first(where:{$0.id==key}) {return RLine(id:key,title:r.title,action:actionLabel(c,r),deleting:c == .deleteCloud || c == .deleteLocal)}
                let id=String(key.split(separator:"|").last ?? "")
                let local=key.hasPrefix("local|"),side=local ? thisDevice:"模拟云端"
                let before=(local ? old.local:old.cloud).records[id], after=(local ? current.local:current.cloud).records[id]
                let removed=v.restoreDeletes.contains(key)
                let title=before?.title ?? after?.title ?? id
                let action = removed ? "从\(side)删除“\(title)”" : (done.contains(key) ? "已还原到":"待还原到")+side
                return RLine(id:key,title:title,action:action,deleting:removed)
            }
        }
        page = .result
    }
    func finishRun() throws {if let v=vault,v.active {try v.cancel()}}
    func reviewAgain(){do{try finishRun();cancelPreview();notice="请重新比较剩余改动。"}catch{fail(error)}}
    func restorePreview(){
        do{
            guard let v=vault else{throw RVault.Failure.unverified};try v.reconcile();try finishRun()
            let current=try v.read(), old=try v.backup();original=old;snapshot=current;restoring=[];approved=[];lines=[]
            for isLocal in [true,false]{
                let a=isLocal ? current.local:current.cloud,b=isLocal ? old.local:old.cloud
                for id in Set(a.records.keys).union(b.records.keys).sorted() where a.records[id] != b.records[id]{
                    let from=a.records[id],to=b.records[id],remove=to?.deleted != false && from?.deleted == false
                    let side=isLocal ? thisDevice:"模拟云端"
                    let text=remove ? "从\(side)删除“\(from?.title ?? id)”" : "用合并前的副本还原到\(side)\n\(from?.text ?? "未找到") → \(to?.text ?? "未找到")"
                    lines.append(RLine(id:(isLocal ? "local|":"cloud|")+id,title:from?.title ?? to?.title ?? id,action:text,deleting:remove))
                }
            }
            page = .restore
        }catch{fail(error)}
    }
    func restoreSummary(){lines=lines.filter{restoring.contains($0.id)};approved=[];page = .summary}
    func fail(_ error:Error){
        approved=[];uncertain=vault?.active==true
        notice = "无法核实操作结果，已停止。"
        #if REVIEW_LIVE
        Lab.log("live.error.\(error)")
        #endif
        if let e=error as? RVault.Failure {
            switch e {
            case .interrupted: notice="上次操作中断，结果待核实"
            case .stale, .expired: notice="资料或授权已变化，请重新比较。"
            case .invalidSelection: notice="请重新核对所选项目。"
            case .unverified: notice="无法核实操作记录，已停止。"
            case .backupInvalid: notice="无法核验完整副本，已停止。"
            }
        }
        page = .failure
    }
}
#endif
