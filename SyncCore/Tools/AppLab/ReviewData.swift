#if REVIEW_PANEL
import Foundation
#if os(iOS) && !targetEnvironment(simulator)
#error("Only the isolated simulator is allowed")
#endif
struct RItem: Codable,Equatable {
    var id:String; var title:String; var category:String; var text:String
    var version:String; var deleted:Bool; var payload:Data; var links:[String]
}
struct RSide: Codable,Equatable {
    var records:[String:RItem]; var history:Set<String>; var complete:Bool; var origin:Data; var revision:Int
}
struct RPair: Codable,Equatable {
    var local:RSide; var cloud:RSide; var base:[String:RItem]; var identity:String; var pending:Set<String>
    static func fixture(_ name:String) throws -> Self {
        #if os(iOS)
        let device = "phone"
        #else
        let device = "mac"
        #endif
        guard ["Control","Legacy","Edit"].contains(name), let url = Bundle.main.url(forResource:device+name,withExtension:"json") else { throw CocoaError(.fileNoSuchFile) }
        return try JSONDecoder().decode(Self.self,from:Data(contentsOf:url))
    }
    static func sample() -> Self {
        let blank = RSide(records:[:],history:[],complete:true,origin:Data("合成库 · 私有默认值及同步日志".utf8),revision:1)
        var pair = RPair(local:blank,cloud:blank,base:[:],identity:"offline/demo/3068",pending:["prompt:queued"])
        pair.cloud.origin = Data("合成云 · 完整版本记录".utf8)
        func row(_ id:String,_ title:String,_ group:String,_ base:String?,_ local:String?,_ cloud:String?,_ links:[String] = []) {
            func make(_ text:String?,_ version:String)->RItem? {
                guard let text else {return nil}
                return RItem(id:id,title:title,category:group,text:text,version:version,deleted:text.isEmpty,payload:Data((title+group+text).utf8),links:links)
            }
            pair.base[id]=make(base,"B1");pair.local.records[id]=make(local,"L2");pair.cloud.records[id]=make(cloud,"C3")
            if base != nil || local == "" { pair.local.history.insert(id) }
            if base != nil || cloud == "" { pair.cloud.history.insert(id) }
        }
        row("prompt:brief","会议纪要","工作","整理会议要点，列出后续行动。","按议题整理，注明负责人和截止日期。","先列结论，再列各项决定和待办。")
        row("prompt:email","邮件润色","工作","检查语气。","保留原意，改为简明的正式语气。","检查语气。")
        row("prompt:weekly","每周回顾","工作","列出本周成果。","补充下周计划。","列出本周成果。")
        row("prompt:story","故事大纲","写作","用三句话介绍主角。","用三句话介绍主角。","给主角设置一个两难选择。")
        row("prompt:remove","旧版开场白","写作","提出一个问题。","提出一个问题。","")
        row("prompt:lost","旅行清单","生活","按天整理行程。",nil,"按天整理行程。")
        row("prompt:local","书评提纲","写作",nil,"提取三个观点，逐一给出例证。",nil)
        row("prompt:cloud","晨间计划","生活",nil,nil,"列出今天最重要的三件事。")
        row("prompt:queued","阅读笔记","学习","概括章节。","保留引用和页码。","概括章节。")
        row("category:linked","课程资料","分类","教学","教学","",[])
        row("prompt:course","课堂小结","教学","选三个问题。","选三个问题。","选三个问题。",["category:linked"])
        for table in ["version","tag","collection","variable","attachment"] {
            row(table+":linked",table,"教学","原始资料","原始资料","原始资料",["prompt:course"])
        }
        pair.local.records["attachment:linked"]?.payload = Data((0...255).map(UInt8.init))
        pair.cloud.records["attachment:linked"] = pair.local.records["attachment:linked"]
        pair.base["attachment:linked"] = pair.local.records["attachment:linked"]
        return pair
    }
}
#endif
