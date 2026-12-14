#if DEBUG && PD_ROUND
import SwiftUI
import SwiftData
import CloudKit
import CryptoKit
import Network
#if os(macOS)
import AppKit
import Security
#else
import UIKit
#endif

@main @MainActor struct RoundApp: App {
    @StateObject private var test = RoundRun()
    @State private var code = ""

    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 18) {
                Label("PromptDock · 双端验证", systemImage: "icloud").font(.title2.bold())
                Text("本轮 \(test.label)").font(.body.monospaced())
                Text(test.message).font(.headline).fixedSize(horizontal: false, vertical: true)
                if !test.receipt.isEmpty { Text(test.receipt) }
                if test.step == .ticket || test.step == .pair {
                    TextField(test.step == .ticket ? "本机 8 位校验码" : "Mac 8 位配对码", text: $code)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                if let action = test.step.action {
                    Button(action) { test.perform(code); code = "" }
                        .buttonStyle(.borderedProminent)
                        .disabled((test.step == .ticket || test.step == .pair) && code.count != 8)
                }
                Divider()
                Text("仅限开发环境 · 只用虚构示例，不打开个人资料库。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding(24).frame(maxWidth: 450)
            #if os(macOS)
            .frame(width: 460, height: 350)
            #endif
        }
    }
}

@MainActor private final class RoundRun: ObservableObject {
    enum Step {
        case ticket, starting, pair, disconnect, create, quit, reconnect, waiting, edit, check, delete, deleting, stopped
        var action: String? {
            switch self {
            case .ticket: return "验证并开始"
            case .pair: return "核对本轮账号"
            case .create: return "离线新建「列出五种水果」"
            case .edit: return "手机已退到后台，改为「列出七种水果」"
            case .check: return "核对手机正文和历史版本"
            case .delete: return "删除手机示例和版本"
            default: return nil
            }
        }
    }
    private enum Issue: Error { case invalid }
    private struct Restart: Codable {
        let run: UUID, prompt: UUID, category: UUID
        let ownerHash: String
    }
    private static let cloudID = "iCloud.com.banghequ.PromptDock"
    private let raw = Bundle.main.object(forInfoDictionaryKey: "PDRun") as? String ?? ""
    var label: String { String(raw.prefix(8)) }
    @Published private(set) var step = Step.ticket
    @Published private(set) var message = "确认两端编号相同。输入开发签名核验通过后的本机校验码。"
    @Published private(set) var receipt = ""
    private let monitor = NWPathMonitor()
    private var root: URL!
    private var run: UUID!
    private var disk: ModelContainer!
    private var context: ModelContext { disk.mainContext }
    private var store: SixStore!
    private var bridge: SixBridge?
    private var ownerHash = ""
    private var pairCode: String { String(ownerHash.prefix(8)) }
    private var ready = false, linking = false, restored = false, didEdit = false
    private let title = "周末采购示例", original = "列出五种水果", reply = "列出七种水果"
    private var promptID: UUID?, categoryID: UUID?, versionID: UUID?
    private var marker: URL { root.appendingPathComponent("offline.json") }
    private var offline: Bool { monitor.currentPath.status == .unsatisfied }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func move(_ next: Step, _ text: String) {
        step = next; message = text
    }
    private func stop() {
        monitor.cancel()
        move(.stopped, "验证停止：签名、账号、网络或示例状态不符。请恢复网络，换新一轮。")
    }
    func perform(_ code: String) {
        do {
            switch step {
            case .ticket: try begin(code)
            #if os(iOS)
            case .pair:
                guard code.lowercased() == pairCode, monitor.currentPath.status == .satisfied else { throw Issue.invalid }
                move(.disconnect, "账号匹配。现在请关闭手机的无线局域网和蜂窝数据。")
            case .create: try create()
            case .check, .delete:
                let sample = try inspect()
                guard sample.prompts.first?.content == reply, sample.versions.count == 1,
                      store.pending.isEmpty, store.deferred.isEmpty, !receipt.isEmpty else { throw Issue.invalid }
                if step == .check {
                    move(.delete, "同一条示例：列出七种水果。原版本：列出五种水果。确认 Mac 已显示写入完成，再删除。")
                } else {
                    let keys = try deletionKeys()
                    try store.deleteMany(keys)
                    guard Set(store.pending.keys) == keys else { throw Issue.invalid }
                    move(.deleting, "已在手机删除。等待自动同步…")
                    try evaluate()
                }
            #else
            case .edit: try edit()
            #endif
            default: break
            }
        } catch { stop() }
    }

    private func begin(_ ticket: String) throws {
        move(.starting, "正在核对开发包和独立测试库…")
        // The external signing preflight issues a ticket for this exact executable.
        guard raw.utf8.count == 32, raw.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ticket.utf8.count == 8, ticket.allSatisfy({ $0.isHexDigit }),
              let executable = Bundle.main.executableURL,
              digest(try Data(contentsOf: executable, options: .mappedIfSafe)).prefix(8) == ticket.lowercased()
        else { throw Issue.invalid }
        var formatted = raw
        for offset in [20, 16, 12, 8] { formatted.insert("-", at: formatted.index(formatted.startIndex, offsetBy: offset)) }
        guard let id = UUID(uuidString: formatted) else { throw Issue.invalid }
        run = id
        #if os(macOS)
        guard Bundle.main.bundleIdentifier == "com.banghequ.PromptDock.Direct",
              let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String == "Development",
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String] == [Self.cloudID],
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.aps-environment" as CFString, nil) as? String == "development"
        else { throw Issue.invalid }
        NSApplication.shared.registerForRemoteNotifications()
        #else
        guard Bundle.main.bundleIdentifier == "com.banghequ.PromptDock.SyncLab",
              Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil else { throw Issue.invalid }
        UIApplication.shared.registerForRemoteNotifications()
        #endif
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var folder = base.appendingPathComponent("PD-Round-" + raw, isDirectory: true)
        let restoring = fm.fileExists(atPath: folder.path)
        if restoring {
            #if os(macOS)
            throw Issue.invalid
            #else
            guard folder.resolvingSymlinksInPath().path == base.resolvingSymlinksInPath().appendingPathComponent(folder.lastPathComponent).path,
                  try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw Issue.invalid }
            #endif
        } else { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        root = folder
        let url = folder.appendingPathComponent("sample.store")
        guard fm.fileExists(atPath: url.path) == restoring else { throw Issue.invalid }
        if restoring {
            for file in [url, marker] {
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Issue.invalid }
            }
            let saved = try JSONDecoder().decode(Restart.self, from: Data(contentsOf: marker))
            guard saved.run == id, saved.ownerHash.count == 64, saved.ownerHash.allSatisfy({ $0.isHexDigit }) else { throw Issue.invalid }
            ownerHash = saved.ownerHash; promptID = saved.prompt; categoryID = saved.category
        }
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
        let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        disk = try ModelContainer(for: schema, configurations: [config])
        context.autosaveEnabled = false
        let journals = try context.fetch(FetchDescriptor<ProbeJournal>())
        guard journals.count == (restoring ? 1 : 0) else { throw Issue.invalid }
        if let journal = journals.first {
            // Reopen only the original journal while offline. Recompute the full scope
            // from the live account before connecting any engine to this store.
            struct Header: Decodable { let scope: String }
            let header = try JSONDecoder().decode(Header.self, from: journal.payload)
            guard journal.slot == "local-probe", digest(Data(header.scope.utf8)) == ownerHash else { throw Issue.invalid }
            store = try SixStore(context, scope: header.scope)
            guard store.cursor != nil else { throw Issue.invalid }
            restored = true
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { @MainActor in self?.changed(status) }
        }
        monitor.start(queue: DispatchQueue(label: "PDRound.path"))
    }

    private func changed(_ status: NWPath.Status) {
        do {
            switch step {
            case .starting where !linking:
                if restored {
                    guard status == .unsatisfied, offline else { throw Issue.invalid }
                    try store.capture()
                    try verifyOffline()
                    try Data().write(to: root.appendingPathComponent("reopened"), options: .withoutOverwriting)
                    move(.reconnect, "离线重开通过：磁盘中仅一条，标识和正文相同。现在恢复手机网络。")
                    return
                }
                guard status == .satisfied else { throw Issue.invalid }
                connect()
            case .disconnect, .create:
                if status == .unsatisfied && offline { move(.create, "已确认断网。只保存一次。") }
                else { move(.disconnect, "请彻底断开手机网络。") }
            case .quit:
                guard status == .unsatisfied else { throw Issue.invalid }
            case .reconnect where status == .satisfied: connect()
            default: break
            }
        } catch { stop() }
    }

    private func connect() {
        linking = true
        move(.starting, "核对 iCloud 账号，等待开发测试区就绪…")
        Task {
            do {
                let cloud = CKContainer(identifier: Self.cloudID)
                guard cloud.privateCloudDatabase.databaseScope == .private,
                      try await cloud.accountStatus() == .available else { throw Issue.invalid }
                let owner = try await cloud.userRecordID()
                let scope = SixBridge.scope(owner: owner, run: run)
                let hash = digest(Data(scope.utf8))
                guard !owner.recordName.isEmpty, owner.recordName != CKCurrentUserDefaultName,
                      step == .starting, monitor.currentPath.status == .satisfied,
                      ownerHash.isEmpty || ownerHash == hash else { throw Issue.invalid }
                ownerHash = hash
                if restored {
                    guard store.scope == scope else { throw Issue.invalid }
                } else { store = try SixStore(context, scope: scope) }
                try store.capture()
                if restored { try verifyOffline() }
                else { try requireEmpty() }
                let transport = SixBridge(store: store, container: cloud, owner: owner, run: run)
                bridge = transport
                transport.onStop = { [weak self] _ in self?.stop() }
                transport.onReady = { [weak self] in self?.applied(ready: true) }
                transport.onApplied = { [weak self] in self?.applied(ready: false) }
                try await transport.start(environment: "Development")
            } catch { stop() }
        }
    }

    private func applied(ready: Bool) {
        guard step != .stopped else { return }
        self.ready = self.ready || ready
        do { try evaluate() } catch { stop() }
    }

    // Read committed rows through a fresh context; never count editor objects as a receipt.
    private func inspect() throws -> PromptDockBackup {
        let sample = try BackupService.makeBackup(in: ModelContext(disk))
        guard sample.tags.isEmpty, sample.smartCollections.isEmpty, sample.variableDefinitions.isEmpty,
              sample.prompts.count <= 1, sample.categories.count <= 1, sample.versions.count <= 1,
              store.conflicts.isEmpty else { throw Issue.invalid }
        if let category = sample.categories.first {
            guard category.name == "Uncategorized", categoryID == nil || category.id == categoryID else { throw Issue.invalid }
            categoryID = category.id
        } else if categoryID != nil { throw Issue.invalid }
        if let row = sample.prompts.first {
            guard row.title == title, row.category == "Uncategorized", !row.isFavorite,
                  row.content == original || row.content == reply, promptID == nil || row.id == promptID else { throw Issue.invalid }
            promptID = row.id
        }
        if let version = sample.versions.first {
            guard version.promptID == promptID, version.title == title, version.content == original,
                  version.category == "Uncategorized", versionID == nil || version.id == versionID else { throw Issue.invalid }
            versionID = version.id
        }
        return sample
    }
    private func requireEmpty() throws {
        let sample = try inspect()
        guard sample.prompts.isEmpty, sample.categories.isEmpty, sample.versions.isEmpty,
              store.pending.isEmpty, store.deferred.isEmpty else { throw Issue.invalid }
    }
    private func verifyOffline() throws {
        let sample = try inspect()
        guard sample.prompts.first?.content == original, sample.categories.count == 1,
              sample.versions.isEmpty else { throw Issue.invalid }
        guard store.deferred.isEmpty, store.pending == (try LegacyProjection.project(CloudLibrary(library: sample)))
        else { throw Issue.invalid }
    }
    private func deletionKeys() throws -> Set<String> {
        guard let promptID, let versionID else { throw Issue.invalid }
        return ["prompt:" + promptID.uuidString, "version:" + versionID.uuidString]
    }

    #if os(iOS)
    private func create() throws {
        try requireEmpty()
        guard offline else { throw Issue.invalid }
        // Only the restarted engine may schedule this saved pair.
        store.onPending = nil
        let row = try CloudEditorCommit.save(existing: nil, title: title, body: original, in: context)
        promptID = row.id
        try store.capture()
        try verifyOffline()
        guard offline, let categoryID else { throw Issue.invalid }
        let saved = Restart(run: run, prompt: row.id, category: categoryID, ownerHash: ownerHash)
        try JSONEncoder().encode(saved).write(to: marker, options: .withoutOverwriting)
        move(.quit, "已离线保存。保持断网，从多任务界面划掉本应用，再打开并重新输入手机校验码。")
    }
    private func observeReply() throws {
        guard receipt.isEmpty else { return }
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "foreground · 前台"
        case .background: state = "background · 后台"
        case .inactive: state = "inactive · 非活跃（不算后台）"
        @unknown default: throw Issue.invalid
        }
        try Data(state.utf8).write(to: root.appendingPathComponent("first-receipt"), options: .withoutOverwriting)
        receipt = "首次收到修改：" + state
    }
    #else
    private func edit() throws {
        let sample = try inspect()
        guard sample.prompts.first?.content == original, sample.versions.isEmpty, store.pending.isEmpty,
              store.deferred.isEmpty, let item = try context.fetch(FetchDescriptor<Prompt>()).first,
              item.id == promptID else { throw Issue.invalid }
        try CloudEditorCommit.save(existing: item, title: title, body: reply, in: context)
        try store.capture()
        let edited = try inspect()
        guard edited.prompts.first?.content == reply, edited.versions.count == 1,
              Set(store.pending.keys) == (try deletionKeys()) else { throw Issue.invalid }
        didEdit = true
        move(.waiting, "已核对七种水果和原版本。请让手机留在后台，等待自动写入。")
    }
    #endif

    private func evaluate() throws {
        let sample = try inspect()
        let body = sample.prompts.first?.content
        #if os(iOS)
        if step == .quit { try verifyOffline(); return }
        if !restored {
            try requireEmpty()
            if ready && step == .starting { move(.pair, "两端保持联网。输入同轮 Mac 窗口显示的配对码。") }
            return
        }
        if body == reply { try observeReply() }
        #endif
        guard ready else { return }
        if !store.deferred.isEmpty {
            move(.waiting, "有记录等待关联数据，暂不能通过。")
            return
        }
        #if os(iOS)
        if step == .deleting {
            guard body == nil, sample.versions.isEmpty, try deletionKeys().allSatisfy({ store.isDeleted($0) })
            else { throw Issue.invalid }
            if store.pending.isEmpty { move(.stopped, "手机删除已同步。请在 Mac 核对两条删除标记。") }
            return
        }
        guard body != nil else { throw Issue.invalid }
        if !store.pending.isEmpty { move(.waiting, "已恢复待发记录，等待自动写入…") }
        else if body == original { move(.waiting, "创建已同步。请回到手机主屏幕，不要划掉应用，再在 Mac 修改。") }
        else if sample.versions.isEmpty { move(.waiting, "已收到修改，等待原版本…") }
        else if step != .delete { move(.check, "已收到 Mac 修改。请在手机核对后再删除。") }
        #else
        if !didEdit {
            guard versionID == nil, store.pending.isEmpty, body == nil || body == original else { throw Issue.invalid }
            if body == original && categoryID != nil {
                move(.edit, "已收到一条「列出五种水果」。等手机显示创建已同步，先让手机退到后台，再修改。")
            } else { move(.waiting, "开发区就绪。手机配对码：\(pairCode)。保持联网，等待手机创建示例。") }
            return
        }
        guard body == nil || body == reply else { throw Issue.invalid }
        if body == nil && sample.versions.isEmpty {
            guard store.pending.isEmpty, try deletionKeys().allSatisfy({ store.isDeleted($0) }) else { throw Issue.invalid }
            move(.stopped, "通过：Mac 已收到示例和版本的删除标记，两表均为空。")
        } else if store.pending.isEmpty {
            move(.waiting, "修改写入完成。让手机在后台停留两分钟，再打开核对首次接收状态。在手机删除，Mac 等待自动接收。")
        }
        #endif
    }
}
#endif
