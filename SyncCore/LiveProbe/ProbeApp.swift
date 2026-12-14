#if !DEBUG || !PD_DEVELOPMENT_PROBE || targetEnvironment(simulator)
#error("Physical development targets only")
#endif
import SwiftUI
import CloudKit
import CryptoKit
#if os(iOS)
import UIKit
#else
import AppKit
import Security
#endif

@main @MainActor struct ProbeApp: App {
    var body: some Scene {
        #if os(macOS)
        Window("PromptDock · 开发验证", id: "probe") { ProbeScreen().frame(minWidth: 440, minHeight: 510) }
        #else
        WindowGroup { ProbeScreen() }
        #endif
    }
}

@MainActor private struct ProbeScreen: View {
    @StateObject private var engine = ProbeEngine()
    @Environment(\.scenePhase) private var scene
    @State private var code = ""
    @State private var issue = ""
    @State private var active = false
    @State private var starting = false
    @State private var attempted = false
    private let run = Bundle.main.object(forInfoDictionaryKey: "PDRun") as? String ?? ""
    private let cloud = "iCloud.com.banghequ.PromptDock"
    private let identity = "com.banghequ.PromptDock"
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("PromptDock · 开发验证").font(.title2.bold())
                Label("仅用示例，不打开原资料库", systemImage: "lock.shield").foregroundStyle(.secondary)
                Text("本轮编号  \(run.prefix(8))").font(.body.monospaced())
                if active {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(engine.deleted ? "示例已删除" : engine.value == "A" ? "示例 A · 列出三种水果" : engine.value == "B" ? "示例 B · 列出五种水果" : "还没有示例").font(.headline)
                            Text(engine.status).font(.callout).textSelection(.enabled)
                            if engine.pending { Label("待同步", systemImage: "clock") }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    #if os(iOS)
                    if !engine.deleted && engine.value == nil {
                        Text("两端都已进入本页后，关闭手机的 Wi-Fi 和蜂窝网络，再新增。看到待同步后恢复联网。")
                        Button("新增示例 A") { engine.create() }.buttonStyle(.borderedProminent).disabled(engine.pending)
                    } else if !engine.deleted { Text("保持页面打开。等 Mac 收到 A 后改成 B，手机看到 B 再让 Mac 删除。") }
                    #else
                    if engine.value == "A" {
                        Button("改为示例 B") { engine.edit() }.buttonStyle(.borderedProminent).disabled(engine.pending)
                    } else if engine.value == "B" {
                        Text("请先确认手机也显示了示例 B，再删除本轮示例。")
                        Button("手机已收到 B，删除本轮示例",role: .destructive) { engine.remove() }.disabled(engine.pending)
                    } else if !engine.deleted { Text("等待手机离线新增，再恢复联网。") }
                    #endif
                } else {
                    Text("两端的本轮编号必须相同。请用签名检查通过后，本机对应的 8 位校验码。")
                    TextField("本机校验码",text:$code).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    Button(starting ? "正在检查…" : "进入开发环境验证") { Task { await unlock() } }
                        .buttonStyle(.borderedProminent).disabled(starting || attempted || code.count != 8)
                    if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
                }
            }.frame(maxWidth: 500, alignment: .leading).padding(24)
        }.onChange(of: scene) { _, phase in if active && phase == .active { engine.foreground() } }
    }
    private func unlock() async {
        guard !starting, !attempted else { return }
        starting = true
        defer { starting = false }
        issue = "签名或校验码不匹配，已停止。请核对是否为同一批已检查的开发包。"
        guard run.count == 32, run.allSatisfy({ $0.isHexDigit }),
              let executable = Bundle.main.executableURL,
              let bytes = try? Data(contentsOf: executable, options: .mappedIfSafe),
              SHA256.hash(data: bytes).prefix(4).map({ String(format: "%02x", $0) }).joined() == code.lowercased() else { return }
        #if os(macOS)
        guard Bundle.main.bundleIdentifier == identity + ".Direct", let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String == "Development" else { return }
        NSApplication.shared.registerForRemoteNotifications()
        #else
        guard Bundle.main.bundleIdentifier == identity,
              Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil else { return }
        UIApplication.shared.registerForRemoteNotifications()
        #endif
        attempted = true
        issue = ""
        do {
            let container = CKContainer(identifier: cloud)
            guard try await container.accountStatus() == .available else { issue = "请确认已登录 iCloud，再重新打开验证应用。"; return }
            let account = try await container.userRecordID()
            let digest = SHA256.hash(data: Data(account.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
            let fm = FileManager.default
            let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            var folder = base.appendingPathComponent("PDDevelopmentOnly/\(run)/\(digest)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var flags = URLResourceValues(); flags.isExcludedFromBackup = true; try folder.setResourceValues(flags)
            try await engine.start(container: container, run: run, folder: folder, owner: account)
            active = true
        } catch { issue = "开发环境启动未通过（\((error as NSError).code)）：\(engine.status)" }
    }
}
