#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Network
import SwiftData
import SwiftUI

func cloudText(_ chinese: String, _ english: String) -> String {
    let raw = UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? ""
    return (AppLanguage(rawValue: raw) ?? .system).text(english: english, chinese: chinese)
}

@MainActor
struct LibrarySyncObserver: ViewModifier {
    let paused: Bool
    #if os(macOS)
    // Also pause for nested sheets (such as version history) that take key focus.
    @Environment(\.controlActiveState) private var windowState
    #endif
    @Environment(\.scenePhase) private var phase
    @Environment(\.modelContext) private var context
    @ObservedObject private var sync = LibrarySync.shared

    func body(content: Content) -> some View {
        #if os(macOS)
        let active = phase == .active && windowState == .key && !paused && sync.enabled
        #else
        let active = phase == .active && !paused && sync.enabled
        #endif
        content.task(id: active) {
            guard active else { return }
            await sync.observe(context)
        }
    }
}

@MainActor
private final class SetupNetwork: ObservableObject {
    @Published private(set) var available: Bool?
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.available = available }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }
}

@MainActor
struct CloudControls: View {
    @StateObject private var network = SetupNetwork()
    @Environment(\.modelContext) private var context
    @ObservedObject private var sync = LibrarySync.shared
    @State private var showHelp = false
    @State private var confirmEnable = false
    @State private var confirmDisable = false

    private var explanation: String {
        cloudText(
            "使用私人 iCloud 在登录同一 Apple 账户的设备间同步提示词库。首次合并前会先在本机备份。变量默认值、最近复制记录和 API 密钥不参与同步。",
            "Sync your prompt library through private iCloud storage across devices using the same Apple Account. A local backup is created before the first merge. Variable defaults, recent copy history and API keys stay on this device."
        )
    }

    private var status: String {
        if !sync.enabled && network.available == false {
            return cloudText("请联网后开启同步。", "Connect to the internet to turn on sync.")
        }
        if let message = sync.message { return message }
        if sync.busy { return cloudText("正在同步…", "Syncing…") }
        return sync.enabled ? cloudText("同步已开启", "Sync is on") : cloudText("同步已关闭", "Sync is off")
    }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                if sync.busy { ProgressView().controlSize(.small) }
                else { Image(systemName: sync.enabled ? "icloud" : "icloud.slash").foregroundStyle(.secondary).accessibilityHidden(true) }
                Text(status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                if sync.enabled {
                    Button(sync.failed ? cloudText("重试", "Retry") : cloudText("立即同步", "Sync Now")) { sync.syncNow(context) }
                        .buttonStyle(.borderless).disabled(sync.busy).fixedSize()
                } else {
                    Button(sync.failed ? cloudText("重试", "Retry") : cloudText("开启同步", "Turn On Sync")) { confirmEnable = true }
                        .buttonStyle(.borderless).disabled(sync.busy || network.available != true).fixedSize()
                }
            }
            if sync.enabled {
                Button(cloudText("关闭同步", "Turn Off Sync")) { confirmDisable = true }
            }
        } header: {
            HStack(spacing: 0) {
                Text(cloudText("iCloud 提示词同步", "iCloud Prompt Sync")).textCase(nil)
                Button { showHelp = true } label: {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 17, weight: .regular))
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        #else
                        .frame(width: 30, height: 24)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cloudText("查看同步说明", "About iCloud Sync"))
            }
        }
        .alert(cloudText("同步说明", "About iCloud Sync"), isPresented: $showHelp) {
            Button(cloudText("知道了", "OK"), role: .cancel) {}
        } message: { Text(explanation) }
        .alert(cloudText("开启 iCloud 同步？", "Turn On iCloud Sync?"), isPresented: $confirmEnable) {
            Button(cloudText("开启并合并", "Turn On and Merge")) {
                guard network.available == true, !sync.busy else { return }
                sync.enable(context)
            }
            Button(cloudText("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(cloudText("先在本机备份，再将整个资料库与 iCloud 合并。", "Back up on this device, then merge your entire library with iCloud."))
        }
        .alert(cloudText("在此设备上关闭同步？", "Turn Off Sync on This Device?"), isPresented: $confirmDisable) {
            Button(cloudText("关闭同步", "Turn Off Sync")) { sync.disable() }
            Button(cloudText("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(cloudText("本机提示词库将保留。此设备上的更改将不再同步到 iCloud。", "Your local prompt library will be kept. Changes on this device will no longer sync to iCloud."))
        }
    }
}
#endif
