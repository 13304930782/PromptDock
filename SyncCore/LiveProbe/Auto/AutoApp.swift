#if !DEBUG || !PD_AUTO_PROBE
#error("Isolated Debug host only")
#endif
import SwiftUI
import SwiftData
import CloudKit
import Network
import CryptoKit
#if os(macOS)
import AppKit
import Security
#else
import UIKit
#endif

@main @MainActor struct OfflineEditorApp: App {
    @StateObject var test = OfflineEditorRun()
    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 20) {
                Label("PromptDock · 离线保存验证", systemImage: "icloud").font(.title2.bold())
                Text(test.message).font(.headline).fixedSize(horizontal: false, vertical: true)
                Divider()
                Text("仅使用虚构示例。不会打开你的资料库。")
                Text("若中途退出，请先恢复网络。不要重新运行。")
            }.padding(28).frame(maxWidth: 460).task { await test.begin() }
            #if os(macOS)
            .frame(width: 480, height: 285)
            #endif
        }
    }
}

@MainActor final class OfflineEditorRun: ObservableObject {
    @Published var message = "准备独立测试库，请保持联网…"
    private let monitor = NWPathMonitor()
    private var path: NWPath.Status?
    private var started = false, done = false, resumed = false, linked = false, waiting = false
    private var store: ModelContainer!
    private var transport: AutoTransport?
    private var root: URL!
    private var run = ""
    private let title = "周末采购示例"
    private let body = "列出五种水果"
    private enum Issue: Error { case invalid }
    private func record(_ s: String) { FileHandle.standardOutput.write(Data(("AUTO " + s + "\n").utf8)) }
    private func end(_ success: Bool, _ text: String) {
        guard !done else { return }; done = true; monitor.cancel()
        record((success ? "PASS " : "STOP ") + text)
        message = text + "。请确保网络已恢复。"
        #if os(macOS)
        Task { try? await Task.sleep(for: .seconds(4)); exit(success ? 0 : 2) }
        #endif
    }
    func begin() async {
        guard !started else { return }; started = true
        do {
            guard let value = Bundle.main.object(forInfoDictionaryKey: "PDRun") as? String,
                  value.count == 32, value.allSatisfy({$0.isHexDigit}) else { throw Issue.invalid }
            run = value
            #if os(macOS)
            NSApplication.shared.activate(ignoringOtherApps: true)
            guard Bundle.main.bundleIdentifier == "com.banghequ.PromptDock.Direct",
                  let task = SecTaskCreateFromSelf(nil),
                  SecTaskCopyValueForEntitlement(task,"com.apple.developer.icloud-container-environment" as CFString,nil) as? String == "Development",
                  SecTaskCopyValueForEntitlement(task,"com.apple.developer.icloud-container-identifiers" as CFString,nil) as? [String] == ["iCloud.com.banghequ.PromptDock"],
                  let executable = Bundle.main.executableURL, let ticket = readLine(), ticket.count == 8,
                  SHA256.hash(data: try Data(contentsOf: executable)).prefix(4).map({String(format:"%02x",$0)}).joined() == ticket else { throw Issue.invalid }
            resumed = CommandLine.arguments.contains("--restore")
            NSApplication.shared.registerForRemoteNotifications()
            #else
            // Only compile-check the phone host until a separate development identity is approved.
            end(false,"手机尚未开放联网验证"); return
            #endif
            let fm = FileManager.default
            var folder = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("PDOfflineOnly/"+run,isDirectory:true)
            guard fm.fileExists(atPath:folder.path) == resumed else { throw Issue.invalid }
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            var flags=URLResourceValues(); flags.isExcludedFromBackup=true; try folder.setResourceValues(flags)
            root = folder
            let schema = Schema([Prompt.self, PromptVersion.self, PromptTag.self, PromptCategory.self, SmartCollection.self, TemplateVariableDefinition.self])
            let config = ModelConfiguration(schema:schema,url:folder.appendingPathComponent("sample.store"),cloudKitDatabase:.none)
            store = try ModelContainer(for:schema,configurations:[config]); store.mainContext.autosaveEnabled=false
            monitor.pathUpdateHandler = { [weak self] p in
                let state = p.status
                Task { @MainActor in self?.changed(state) }
            }
            monitor.start(queue: DispatchQueue(label:"PDOffline.path"))
        } catch { end(false,"启动保护或独立库检查失败：\((error as NSError).code)") }
    }
    private func changed(_ state: NWPath.Status) {
        guard !done else { return }; path = state
        do {
            if resumed && !waiting {
                guard state == .unsatisfied else { end(false,"重开时未确认断网"); return }
                _ = try row(); waiting=true
                record("离线重开：已从磁盘核对修改后的标题、正文、原始版本和标识")
                message="离线重开成功。现在请恢复网络，保持窗口打开，无需点刷新。"; return
            }
            if state == .satisfied && !linked {
                linked = true; message="正在核对账号，等待系统自动同步…"
                Task { await link() }; return
            }
            if !resumed && waiting && state == .unsatisfied {
                waiting=false
                guard monitor.currentPath.status == .unsatisfied else { throw Issue.invalid }
                try editOffline()
                guard monitor.currentPath.status == .unsatisfied else { throw Issue.invalid }
                record("SAVED 断网时创建并修改示例，已提交本地保存。保持断网，自动重开。")
                done=true; monitor.cancel(); message="已离线保存。保持断网，测试窗口会自动重开。"
                #if os(macOS)
                Task { try? await Task.sleep(for:.seconds(2)); exit(0) }
                #endif
            }
        } catch { end(false,"本地保存或离线重开核对失败：\((error as NSError).code)") }
    }
    private func row() throws -> Prompt {
        let rows = try store.mainContext.fetch(FetchDescriptor<Prompt>())
        let versions = try store.mainContext.fetch(FetchDescriptor<PromptVersion>())
        guard rows.count == 1, let item = rows.first, item.title == title, item.content == body,
              versions.count == 1, versions.first?.promptID == item.id, versions.first?.content == "列出三种水果" else { throw Issue.invalid }
        return item
    }
    private func editOffline() throws {
        let context = store.mainContext
        guard try context.fetchCount(FetchDescriptor<Prompt>()) == 0 else { throw Issue.invalid }
        let created = try CloudEditorCommit.save(existing:nil,title:title,body:"列出三种水果",in:context)
        try CloudEditorCommit.save(existing:created,title:title,body:body,in:context)
        _ = try row()
    }
    private func link() async {
        do {
            let cloud = CKContainer(identifier:"iCloud.com.banghequ.PromptDock")
            guard try await cloud.accountStatus() == .available else { throw Issue.invalid }
            let user = try await cloud.userRecordID()
            let signature = Data(SHA256.hash(data:Data(user.recordName.utf8)))
            let file = root.appendingPathComponent("owner")
            if resumed { guard try Data(contentsOf:file) == signature else { throw Issue.invalid } }
            else { try signature.write(to:file,options:.withoutOverwriting) }
            guard !done, path == .satisfied else { throw Issue.invalid }
            record(resumed ? "联网后核对同一账号通过" : "已绑定本轮账号")
            let cursor = root.appendingPathComponent("engine.json")
            guard FileManager.default.fileExists(atPath:cursor.path) == resumed else { throw Issue.invalid }
            let t = AutoTransport(container:cloud,owner:user,run:run,role:"writer",stateURL:cursor,log:{ [weak self] line in self?.record(line) })
            transport=t
            t.onStop = { [weak self] reason in self?.end(false,reason) }
            t.onReady = { [weak self] in self?.ready() }
            t.onConfirm = { [weak self] id,title,body in
                guard let self, self.resumed, let saved = try? self.row(), saved.id == id, saved.title == title, saved.content == body else { self?.end(false,"云端回执与离线内容不一致"); return }
                self.end(true,"已收到同一条提示词修改后内容的云端写入回执")
            }
            try t.start()
        } catch { end(false,"账号或同步初始化失败：\((error as NSError).code)") }
    }
    private func ready() {
        guard !done, let transport else { return }
        if !resumed {
            waiting=true; record("开发测试区已就绪，等待用户自行断网")
            message="现在请手动断开这台 Mac 的网络。保存后窗口将自动重开，看到提示再恢复网络。"
        } else {
            do {
                let item = try row()
                try transport.enqueue(id:item.id,title:item.title,body:item.content)
                record("待发内容已从本地库恢复，等待系统调度")
                message="联网后已恢复待发送内容，正在等 iCloud 自动确认…"
            } catch { end(false,"恢复待发内容失败") }
        }
    }
}
