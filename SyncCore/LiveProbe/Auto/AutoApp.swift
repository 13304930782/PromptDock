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
    #if PD_SYNC_LAB && os(iOS)
    @State private var ticket = ""
    #endif
    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 20) {
                #if PD_SYNC_LAB
                Label("PromptDock · 双端验证", systemImage: "icloud").font(.title2.bold())
                Text("本轮编号  \(test.runLabel)").font(.body.monospaced())
                #if os(iOS)
                if !test.attempted {
                    TextField("本机 8 位校验码", text: $ticket)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("开始接收") { Task { await test.begin(ticket: ticket) } }
                        .buttonStyle(.borderedProminent).disabled(ticket.count != 8)
                }
                if !test.receipt.isEmpty { Text(test.receipt) }
                if test.editable {
                    Button("改为「列出七种水果」") { test.editPhone() }.buttonStyle(.borderedProminent)
                }
                #endif
                #else
                Label("PromptDock · 离线保存验证", systemImage: "icloud").font(.title2.bold())
                #endif
                Text(test.message).font(.headline).fixedSize(horizontal: false, vertical: true)
                Divider()
                Text("仅使用虚构示例。不会打开你的资料库。")
                Text("若中途退出，请先恢复网络。不要重新运行。")
            }.padding(28).frame(maxWidth: 460)
            #if !PD_SYNC_LAB || os(macOS)
            .task { await test.begin() }
            #endif
            #if os(macOS) && PD_SYNC_LAB
            .frame(width: 480, height: 365)
            #elseif os(macOS)
            .frame(width: 480, height: 285)
            #endif
        }
    }
}

@MainActor final class OfflineEditorRun: ObservableObject {
    #if PD_SYNC_LAB
    let runLabel = String((Bundle.main.object(forInfoDictionaryKey: "PDRun") as? String ?? "").prefix(8))
    private let reply = "列出七种水果"
    #endif
    #if PD_SYNC_LAB && os(iOS)
    @Published var message = "确认 Mac 本轮编号相同且测试区就绪，再输入开发签名检查通过后的手机校验码。"
    @Published private(set) var attempted = false
    @Published private(set) var receipt = ""
    @Published private(set) var editable = false
    private var readerReady = false, edited = false
    private var receivedID: UUID?
    #else
    @Published var message = "准备独立测试库，请保持联网…"
    #if PD_SYNC_LAB
    private var writerConfirmed = false
    #endif
    #endif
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
        #if PD_SYNC_LAB && os(iOS)
        editable = false
        #endif
        record((success ? "PASS " : "STOP ") + text)
        message = text + "。请确保网络已恢复。"
        #if os(macOS)
        Task { try? await Task.sleep(for: .seconds(4)); exit(success ? 0 : 2) }
        #endif
    }
    func begin(ticket: String = "") async {
        guard !started else { return }; started = true
        #if PD_SYNC_LAB && os(iOS)
        attempted = true
        message = "核对开发包和本轮编号…"
        #endif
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
            #if PD_SYNC_LAB
            // The separate signing preflight issues the ticket for this exact executable.
            guard Bundle.main.bundleIdentifier == "com.banghequ.PromptDock.SyncLab",
                  Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil,
                  ticket.utf8.count == 8, ticket.allSatisfy({ $0.isHexDigit }),
                  let executable = Bundle.main.executableURL,
                  SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe))
                    .prefix(4).map({ String(format: "%02x", $0) }).joined() == ticket.lowercased()
            else { throw Issue.invalid }
            UIApplication.shared.registerForRemoteNotifications()
            #else
            // Only compile-check the phone host until a separate development identity is approved.
            end(false,"手机尚未开放联网验证"); return
            #endif
            #endif
            let fm = FileManager.default
            #if PD_SYNC_LAB
            let directory = "PDSyncLabOnly/"
            #else
            let directory = "PDOfflineOnly/"
            #endif
            var folder = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent(directory+run,isDirectory:true)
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
        #if PD_SYNC_LAB && os(iOS)
        guard state == .satisfied else { end(false,"手机未保持联网"); return }
        guard !linked else { return }
        linked = true
        message = "正在核对账号，等待测试区就绪…"
        Task { await link() }
        #else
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
        #endif
    }
    #if !PD_SYNC_LAB || os(macOS)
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
    #endif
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
            #if PD_SYNC_LAB && os(iOS)
            let role = "reader"
            #else
            let role = "writer"
            #endif
            let t = AutoTransport(container:cloud,owner:user,run:run,role:role,stateURL:cursor,log:{ [weak self] line in
                guard let self, !self.done else { return }
                self.record(line)
            })
            transport=t
            t.onStop = { [weak self] reason in self?.end(false,reason) }
            t.onReady = { [weak self] in self?.ready() }
            #if PD_SYNC_LAB
            t.onReceive = { [weak self] id,title,body in self?.receive(id, title, body) }
            #endif
            #if PD_SYNC_LAB && os(iOS)
            t.onConfirm = { [weak self] id,title,body in self?.phoneACK(id, title, body) }
            #else
            t.onConfirm = { [weak self] id,title,body in
                guard let self, self.resumed, let saved = try? self.row(), saved.id == id, saved.title == title, saved.content == body else { self?.end(false,"云端回执与离线内容不一致"); return }
                #if PD_SYNC_LAB
                guard !self.done else { return }
                self.writerConfirmed = true
                self.record("WRITER_ACK 已核对离线修改的写入回执")
                self.message = "Mac 写入已确认。等手机收到后，在手机上改为七种水果。保持窗口打开，等待自动回传。"
                #else
                self.end(true,"已收到同一条提示词修改后内容的云端写入回执")
                #endif
            }
            #endif
            try t.start()
        } catch { end(false,"账号或同步初始化失败：\((error as NSError).code)") }
    }
    private func ready() {
        #if PD_SYNC_LAB && os(iOS)
        guard !done else { return }
        readerReady = true
        editable = receivedID != nil && !edited
        message = editable ? "已保存 Mac 示例，可修改一次。" : "手机已就绪。现在可断开 Mac 网络，手机保持联网，等待自动接收。"
        #else
        guard !done, let transport else { return }
        if !resumed {
            waiting=true; record("开发测试区已就绪，等待用户自行断网")
            #if PD_SYNC_LAB
            message="测试区已就绪。请先启动同轮手机验证，等手机显示已就绪后，再手动断开 Mac 网络。自动重开后按提示恢复网络。"
            #else
            message="现在请手动断开这台 Mac 的网络。保存后窗口将自动重开，看到提示再恢复网络。"
            #endif
        } else {
            do {
                let item = try row()
                try transport.enqueue(id:item.id,title:item.title,body:item.content)
                record("待发内容已从本地库恢复，等待系统调度")
                message="联网后已恢复待发送内容，正在等 iCloud 自动确认…"
            } catch { end(false,"恢复待发内容失败") }
        }
        #endif
    }

    #if PD_SYNC_LAB && os(macOS)
    private func receive(_ id: UUID, _ name: String, _ text: String) {
        guard !done else { return }
        guard resumed, writerConfirmed, let saved = try? row(), saved.id == id, name == title else {
            end(false,"回传顺序、标识或标题不符"); return
        }
        if text == body { return } // Echo of the writer's own change.
        guard text == reply else { end(false,"手机回传正文不符"); return }
        saved.content = text
        saved.updatedDate = .now
        do {
            try store.mainContext.save()
            let verification = ModelContext(store)
            let rows = try verification.fetch(FetchDescriptor<Prompt>())
            guard rows.count == 1, let item = rows.first, item.id == id,
                  item.title == name, item.content == reply else { throw Issue.invalid }
            record("BACK_RECEIVED 同一标识、标题及七种水果正文已落盘核对")
            end(true,"Mac 已自动收到并保存手机修改")
        } catch { end(false,"手机回传保存核对失败") }
    }
    #elseif PD_SYNC_LAB && os(iOS)
    private func checkPhoneRow(_ id: UUID, _ content: String) throws {
        let verification = ModelContext(store)
        let rows = try verification.fetch(FetchDescriptor<Prompt>())
        guard rows.count == 1, let item = rows.first, item.id == id,
              item.title == title, item.content == content else { throw Issue.invalid }
    }
    private func receive(_ id: UUID, _ name: String, _ text: String) {
        guard !done else { return }
        guard name == title, text == (edited ? reply : body) else {
            end(false,"收到非预期示例"); return
        }
        if let receivedID {
            if id != receivedID { end(false,"示例标识变化") }
            return // Preserve first receipt even if redelivered in the foreground.
        }
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "foreground · 前台"
        case .background: state = "background · 后台"
        case .inactive: state = "inactive · 非活跃，不能判为后台"
        @unknown default: end(false,"无法判断接收状态"); return
        }
        do {
            let context = store.mainContext
            guard try context.fetchCount(FetchDescriptor<Prompt>()) == 0 else { throw Issue.invalid }
            context.insert(Prompt(id:id, title:name, category:"Uncategorized", content:text))
            try context.save()
            try checkPhoneRow(id, text)
            try Data(state.utf8).write(to:root.appendingPathComponent("first-receipt"), options:.withoutOverwriting)
            receivedID = id
            receipt = "\(name) · \(text)\n首次接收：\(state)"
            record("PHONE_RECEIVED " + state)
            editable = readerReady
            message = readerReady ? "已保存 Mac 示例，可修改一次。" : "已保存 Mac 示例，等待测试区就绪。"
        } catch { end(false,"示例或接收状态保存失败") }
    }
    func editPhone() {
        guard !done, editable, !edited, let id = receivedID, let transport else { return }
        editable = false
        edited = true
        do {
            let context = store.mainContext
            let rows = try context.fetch(FetchDescriptor<Prompt>())
            guard rows.count == 1, let item = rows.first, item.id == id,
                  item.title == title, item.content == body else { throw Issue.invalid }
            let saved = try CloudEditorCommit.save(existing:item, title:title, body:reply, in:context)
            try checkPhoneRow(id, reply)
            try transport.enqueue(id:saved.id, title:saved.title, body:saved.content)
            if !done { message = "已保存「列出七种水果」，等待系统自动确认…" }
        } catch { end(false,"手机修改保存或入队失败") }
    }
    private func phoneACK(_ id: UUID, _ name: String, _ text: String) {
        guard !done else { return }
        do {
            guard edited, id == receivedID, name == title, text == reply else { throw Issue.invalid }
            try checkPhoneRow(id, text)
            try Data("PHONE_ACK".utf8).write(to:root.appendingPathComponent("phone-ack"), options:.withoutOverwriting)
            record("PHONE_ACK 已核对同一示例的七种水果回执")
            end(true,"手机收到「列出七种水果」写入回执，请另核对 Mac 自动回传结果")
        } catch { end(false,"手机回执核对或记录失败") }
    }
    #endif
}
