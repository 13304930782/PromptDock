import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var runtime: AppRuntime

    var body: some View {
        #if REVIEW_LIVE
        LiveEntry().frame(width:940,height:615).onAppear { runtime.start() }
        #else
        TabView {
            GeneralSettingsView(runtime: runtime)
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            ShortcutSettingsView(runtime: runtime)
                .tabItem {
                    Label("Shortcuts", systemImage: "command")
                }

            AISettingsView()
                .tabItem {
                    Label("AI", systemImage: "sparkles")
                }

            ProfessionalSettingsView()
                .tabItem {
                    Label("Collections", systemImage: "square.stack.3d.up")
                }

            PrivacySettingsView()
                .tabItem {
                    Label("Privacy", systemImage: "hand.raised")
                }
        }
        .frame(width: 680, height: 550)
        .onAppear { runtime.start() }
        #endif
    }
}

private struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form { content() }
            .formStyle(.grouped)
            .environment(\.defaultMinListRowHeight, 42)
            .scrollContentBackground(.hidden)
            .controlSize(.regular)
            .toggleStyle(.switch)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SettingsFieldRow<Content: View>: View {
    let title: Text
    @ViewBuilder let content: () -> Content

    var body: some View {
        LabeledContent {
            content()
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
        } label: {
            title
        }
    }
}

private struct ProfessionalSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PromptTag.createdAt) private var tags: [PromptTag]
    @Query(sort: \SmartCollection.createdAt) private var collections: [SmartCollection]
    @Query private var prompts: [Prompt]

    @State private var newTagName = ""
    @State private var newCollectionName = ""
    @State private var newCollectionQuery = ""
    @State private var notice: String?

    var body: some View {
        SettingsForm {
            Section("Tags") {
                if tags.isEmpty {
                    Text("Use tags to organize prompts across categories.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(tags) { tag in
                        HStack(spacing: 8) {
                            Label(tag.name, systemImage: "tag.fill")
                                .lineLimit(1)
                                .help(tag.name)
                            Spacer(minLength: 0)
                            Text("\(tag.promptIDs.count) prompts")
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Button(role: .destructive) {
                                notice = tag.deleteIfUnused(in: modelContext)
                            } label: {
                                Image(systemName: "trash")
                                    .frame(minWidth: 32, minHeight: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete tag \(tag.name)")
                        }
                    }
                }

                SettingsFieldRow(title: Text("New tag")) {
                    HStack(spacing: 8) {
                        TextField("New tag", text: $newTagName, prompt: Text(verbatim: ""))
                        Button("Add") { addTag() }
                            .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }

            Section("Smart Collections") {
                if collections.isEmpty {
                    Text("Save a search or filter as a collection.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(collections) { collection in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading) {
                                Text(collection.name)
                                    .lineLimit(1)
                                    .help(collection.name)
                                if !collection.query.isEmpty {
                                    Text(collection.query)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .help(collection.query)
                                }
                            }
                            Spacer(minLength: 0)
                            Text("\(prompts.filter { Phase1Service.matches($0, collection: collection, tags: tags) }.count)")
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Button(role: .destructive) {
                                modelContext.delete(collection)
                                try? modelContext.save()
                            } label: {
                                Image(systemName: "trash")
                                    .frame(minWidth: 32, minHeight: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete collection \(collection.name)")
                        }
                    }
                }

                SettingsFieldRow(title: Text("Collection name")) {
                    TextField("Collection name", text: $newCollectionName, prompt: Text(verbatim: ""))
                }
                SettingsFieldRow(title: Text("Search text (optional)")) {
                    TextField("Search text (optional)", text: $newCollectionQuery, prompt: Text(verbatim: ""))
                }
                HStack {
                    Spacer()
                    Button("Save Smart Collection") { addCollection() }
                        .disabled(newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("Version History") {
                Text("PromptDock keeps up to 50 previous versions per prompt. Open a prompt and choose History to preview or restore one.")
                    .foregroundStyle(.secondary)
            }
        }
        .alert("Unable to Save", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func addTag() {
        let name = newTagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !tags.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            notice = "A tag with this name already exists."
            return
        }
        modelContext.insert(PromptTag(name: name))
        do {
            try modelContext.save()
            newTagName = ""
        } catch {
            notice = error.localizedDescription
        }
    }

    private func addCollection() {
        let name = newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        modelContext.insert(SmartCollection(
            name: name,
            query: newCollectionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        do {
            try modelContext.save()
            newCollectionName = ""
            newCollectionQuery = ""
        } catch {
            notice = error.localizedDescription
        }
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject var runtime: AppRuntime

    @AppStorage(AppLanguage.storageKey)
    private var languageRawValue = AppLanguage.system.rawValue
    @AppStorage(AppPreferences.showMenuBar)
    private var showMenuBar = true
    @AppStorage(AppPreferences.launchAtLogin)
    private var launchAtLogin = false

    @State private var loginItemError: String?
    @State private var isSynchronizingLoginState = false

    var body: some View {
        SettingsForm {
            Section("App Language") {
                Picker("Language", selection: $languageRawValue) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.title).tag(language.rawValue)
                    }
                }
                .accessibilityIdentifier("settings.general.language")
            }

            #if !PD_SIX_DEMO && !PD_MAIN_LAB
            FeedbackSection()
            #endif

            Section("Startup & Access") {
                Toggle("Show PromptDock in the menu bar", isOn: $showMenuBar)
                    .accessibilityIdentifier("settings.general.menuBar")
                    .onChange(of: showMenuBar) { _, isVisible in
                        runtime.setMenuBarVisible(isVisible)
                    }
                Toggle("Open at Login", isOn: $launchAtLogin)
                    .accessibilityIdentifier("settings.general.login")
                    .onChange(of: launchAtLogin) { oldValue, newValue in
                        guard !isSynchronizingLoginState else { return }
                        do {
                            try LoginItemService.setEnabled(newValue)
                        } catch {
                            isSynchronizingLoginState = true
                            launchAtLogin = oldValue
                            isSynchronizingLoginState = false
                            loginItemError = error.localizedDescription
                        }
                    }
            }
        }
        .onAppear {
            isSynchronizingLoginState = true
            launchAtLogin = LoginItemService.isEnabled
            isSynchronizingLoginState = false
        }
        .alert("Unable to Change Login Setting", isPresented: errorIsPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(loginItemError ?? "An unknown error occurred.")
        }
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(
            get: { loginItemError != nil },
            set: { if !$0 { loginItemError = nil } }
        )
    }
}

private struct ShortcutSettingsView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject private var hotKeyService: GlobalHotKeyService

    @AppStorage(AppPreferences.globalQuickSearchEnabled)
    private var globalQuickSearchEnabled = true
    @AppStorage(AppPreferences.showMenuBar)
    private var showMenuBar = true

    init(runtime: AppRuntime) {
        self.runtime = runtime
        hotKeyService = runtime.hotKeyService
    }

    var body: some View {
        SettingsForm {
            Section("Global Quick Search") {
                Toggle(
                    "Enable global quick search",
                    isOn: $globalQuickSearchEnabled
                )
                .onChange(of: globalQuickSearchEnabled) { _, enabled in
                    runtime.setGlobalQuickSearchEnabled(enabled)
                }

                LabeledContent("Shortcut") {
                    ShortcutRecorderField(
                        displayText: hotKeyService.combination.displayText,
                        isEnabled: globalQuickSearchEnabled,
                        onBegin: hotKeyService.suspendForRecording,
                        onRecord: { combination in
                            _ = hotKeyService.apply(combination)
                        },
                        onCancel: hotKeyService.resumeAfterRecording,
                        onClear: {
                            globalQuickSearchEnabled = false
                        }
                    )
                    .frame(width: 150, height: 28)
                }

                LabeledContent("Status") {
                    Label(
                        hotKeyService.conflictStatus.localizedDescription,
                        systemImage: statusSymbol
                    )
                    .foregroundStyle(statusColor)
                }

                if hotKeyService.isSavedFindSuspended {
                    Text("Your saved ⌘F shortcut is paused because it’s reserved for Find. Choose another shortcut or restore the default to resume global quick search.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Spacer()
                    Button("Restore Default ⇧⌘P") {
                        hotKeyService.resetToDefault()
                    }
                }
            }

            Section {
                Text(
                    "PromptDock checks macOS shortcuts and registration conflicts, but other apps may use shortcuts that macOS does not expose."
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if !showMenuBar && !globalQuickSearchEnabled {
                    Label(
                        "Both quick-access methods are off. Open PromptDock normally to return to Settings.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.orange)
                }
            }
        }
        .onAppear { runtime.start() }
    }

    private var statusSymbol: String {
        switch hotKeyService.conflictStatus {
        case .available: "checkmark.circle.fill"
        case .disabled: "pause.circle"
        default: "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch hotKeyService.conflictStatus {
        case .available: .green
        case .disabled: .secondary
        default: .orange
        }
    }
}

private struct PrivacySettingsView: View {
    var body: some View {
        SettingsForm {
            #if PROMPTDOCK_CLOUD_DIRECT
            CloudControls()
            #endif

            Section("Stored on This Mac") {
                Label("Prompts and categories", systemImage: "internaldrive")
                Label("Category emoji and images", systemImage: "photo")
                Label("AI credentials in Keychain", systemImage: "key")

                #if !PROMPTDOCK_CLOUD_DIRECT
                Text(
                    "Prompts, categories, local images, and backups stay on this Mac."
                )
                .foregroundStyle(.secondary)
                #endif
            }

            Section("No Tracking") {
                #if PROMPTDOCK_CLOUD_DIRECT
                Label(cloudText("无需 PromptDock 账户", "No PromptDock account required"), systemImage: "person.crop.circle.badge.xmark")
                #else
                Label("No account", systemImage: "person.crop.circle.badge.xmark")
                #endif
                Label("No analytics or advertising", systemImage: "chart.bar.xaxis")
                #if !PROMPTDOCK_CLOUD_DIRECT
                Label("No cloud sync", systemImage: "icloud.slash")
                #endif
            }

            Section("Optional AI Template Assistant") {
                Text(
                    "Only after you confirm online generation does PromptDock send the current requirement and template syntax guide to the selected provider. Saved prompts, categories, and local images are not included. The provider’s privacy terms apply."
                )
                .foregroundStyle(.secondary)
            }

            Section("System Backups") {
                Text(
                    "Time Machine, disk synchronization, and other macOS backups are controlled by your system settings."
                )
                .foregroundStyle(.secondary)
            }

            #if !OFFLINE_APP
            BackupFilesSection()
            #endif
        }
    }
}

private struct AISettingsView: View {
    @Environment(\.locale) private var locale

    @AppStorage(AppPreferences.aiTemplateAssistantEnabled)
    private var isEnabled = false
    @AppStorage(AppPreferences.aiProvider)
    private var providerRawValue = AIProviderKind.deepSeek.rawValue
    @AppStorage(AppPreferences.aiDeepSeekModel)
    private var deepSeekModel =
        AIProviderConfiguration.defaultDeepSeekModel
    @AppStorage(AppPreferences.aiCustomBaseURL)
    private var customBaseURL = ""
    @AppStorage(AppPreferences.aiCustomModel)
    private var customModel = ""

    @State private var apiKey = ""
    @State private var hasStoredAPIKey = false
    @State private var status: AISettingsStatus?
    @State private var isTesting = false
    @State private var testTask: Task<Void, Never>?

    private var usesChinese: Bool {
        locale.language.languageCode?.identifier == "zh"
    }

    private var provider: AIProviderKind {
        AIProviderKind(rawValue: providerRawValue) ?? .deepSeek
    }

    private var configuration: AIProviderConfiguration {
        switch provider {
        case .deepSeek:
            AIProviderConfiguration(
                provider: .deepSeek,
                baseURL: AIProviderConfiguration.deepSeekBaseURL,
                model: deepSeekModel
            )
        case .custom:
            AIProviderConfiguration(
                provider: .custom,
                baseURL: customBaseURL,
                model: customModel
            )
        }
    }

    private var apiKeyTitle: String {
        if provider == .deepSeek { return "DeepSeek API Key" }
        return usesChinese ? "API Key 或访问令牌（可选）" : "API Key or access token (optional)"
    }

    var body: some View {
        SettingsForm {
            Section(
                usesChinese ? "AI 模板助手" : "AI Template Assistant"
            ) {
                Toggle(
                    usesChinese
                        ? "启用在线 AI 生成"
                        : "Enable online AI generation",
                    isOn: $isEnabled
                )

                Picker(
                    usesChinese ? "服务提供方" : "Provider",
                    selection: $providerRawValue
                ) {
                    ForEach(AIProviderKind.allCases) { kind in
                        Text(
                            kind.displayName(
                                usesChinese: usesChinese
                            )
                        )
                        .tag(kind.rawValue)
                    }
                }
                .accessibilityIdentifier("settings.ai.provider")
                .onChange(of: providerRawValue) { _, _ in
                    loadAPIKey()
                    status = nil
                }
            }

            Section("Connection") {
                if provider == .deepSeek {
                    LabeledContent(
                        usesChinese ? "API 地址" : "API Address",
                        value: AIProviderConfiguration.deepSeekBaseURL
                    )
                    SettingsFieldRow(title: Text(usesChinese ? "模型" : "Model")) {
                        TextField(
                            usesChinese ? "模型" : "Model",
                            text: $deepSeekModel,
                            prompt: Text(verbatim: "")
                        )
                    }
                } else {
                    SettingsFieldRow(title: Text(usesChinese ? "API 地址" : "API Address")) {
                        TextField(
                            usesChinese ? "API 地址" : "API Address",
                            text: $customBaseURL,
                            prompt: Text("https://api.example.com/v1")
                        )
                    }
                    SettingsFieldRow(title: Text(usesChinese ? "模型" : "Model")) {
                        TextField(
                            usesChinese ? "模型" : "Model",
                            text: $customModel,
                            prompt: Text("model-name")
                        )
                    }
                }

                SettingsFieldRow(title: Text(apiKeyTitle)) {
                    SecureField(apiKeyTitle, text: $apiKey, prompt: Text(verbatim: ""))
                        .textContentType(.password)
                        .accessibilityIdentifier("settings.ai.apiKey")
                }

                HStack(spacing: 8) {
                    Label(
                        hasStoredAPIKey
                            ? (usesChinese
                                ? "凭证已存入 macOS 钥匙串"
                                : "Credential is stored in macOS Keychain")
                            : (usesChinese
                                ? "尚未保存凭证"
                                : "No stored credential"),
                        systemImage: hasStoredAPIKey
                            ? "checkmark.shield"
                            : "key"
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)

                    HStack(spacing: 8) {
                        if hasStoredAPIKey {
                            Button(
                                usesChinese ? "删除凭证" : "Delete Credential",
                                role: .destructive
                            ) {
                                deleteAPIKey()
                            }
                        }

                        Button(
                            usesChinese ? "存入钥匙串" : "Save to Keychain"
                        ) {
                            saveAPIKey()
                        }
                    }
                    .fixedSize()
                }

                HStack(spacing: 8) {
                    if let status {
                        Label(
                            status.message,
                            systemImage: status.systemImage
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(status.color)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)

                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button(
                        usesChinese ? "测试连接" : "Test Connection"
                    ) {
                        testConnection()
                    }
                    .fixedSize()
                    .disabled(isTesting)
                    .accessibilityIdentifier("settings.ai.testConnection")
                }

                Text(
                    usesChinese
                        ? "DeepSeek Key 仅保存在此 Mac 的钥匙串。自定义服务必须兼容 OpenAI 的 /chat/completions 响应格式；仅 localhost 可使用 HTTP。测试连接会发送一条很短的请求。"
                        : "The DeepSeek key stays in this Mac’s Keychain. A custom service must support the OpenAI-compatible /chat/completions format; HTTP is allowed only for localhost. Testing sends one short request."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            loadAPIKey()
        }
        .onDisappear {
            testTask?.cancel()
        }
    }

    private func loadAPIKey() {
        do {
            let stored = try AIKeychainStore.load(for: provider)
            apiKey = stored ?? ""
            hasStoredAPIKey = stored?.isEmpty == false
        } catch {
            apiKey = ""
            hasStoredAPIKey = false
            status = .failure(error.localizedDescription)
        }
    }

    private func saveAPIKey() {
        do {
            if provider == .deepSeek,
               apiKey.trimmingCharacters(
                   in: .whitespacesAndNewlines
               ).isEmpty {
                throw AIServiceError.missingAPIKey
            }
            try AIKeychainStore.save(apiKey, for: provider)
            hasStoredAPIKey = !apiKey.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
            status = .success(
                usesChinese
                    ? "连接设置已保存"
                    : "Connection settings saved"
            )
        } catch {
            status = .failure(error.localizedDescription)
        }
    }

    private func deleteAPIKey() {
        do {
            try AIKeychainStore.remove(for: provider)
            apiKey = ""
            hasStoredAPIKey = false
            status = .success(
                usesChinese ? "凭证已删除" : "Credential deleted"
            )
        } catch {
            status = .failure(error.localizedDescription)
        }
    }

    private func testConnection() {
        testTask?.cancel()
        isTesting = true
        status = nil
        let configuration = configuration
        let key = apiKey

        testTask = Task { @MainActor in
            defer { isTesting = false }
            do {
                try await AITemplateService().testConnection(
                    configuration: configuration,
                    apiKey: key
                )
                guard !Task.isCancelled else { return }
                status = .success(
                    usesChinese ? "连接成功" : "Connection succeeded"
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                status = .failure(error.localizedDescription)
            }
        }
    }
}

private enum AISettingsStatus {
    case success(String)
    case failure(String)

    var message: String {
        switch self {
        case .success(let message), .failure(let message):
            message
        }
    }

    var systemImage: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .failure: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: .green
        case .failure: .orange
        }
    }
}

private struct ShortcutRecorderField: NSViewRepresentable {
    let displayText: String
    let isEnabled: Bool
    let onBegin: () -> Void
    let onRecord: (HotKeyCombination) -> Void
    let onCancel: () -> Void
    let onClear: () -> Void

    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton()
        button.bezelStyle = .rounded
        button.setButtonType(.momentaryPushIn)
        return button
    }

    func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.displayText = displayText
        button.isEnabled = isEnabled
        button.onBegin = onBegin
        button.onRecord = onRecord
        button.onCancel = onCancel
        button.onClear = onClear
        button.updateTitle()
    }
}

private final class ShortcutRecorderButton: NSButton {
    var displayText = ""
    var onBegin: (() -> Void)?
    var onRecord: ((HotKeyCombination) -> Void)?
    var onCancel: (() -> Void)?
    var onClear: (() -> Void)?
    private var isRecording = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isRecording = true
        title = String(localized: "Type shortcut…")
        window?.makeFirstResponder(self)
        onBegin?()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        if event.keyCode == 53 {
            finishRecording(cancelled: true)
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            isRecording = false
            onClear?()
            updateTitle()
            return
        }

        let combination = HotKeyCombination.from(event: event)
        isRecording = false
        onRecord?(combination)
        updateTitle()
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if isRecording {
            finishRecording(cancelled: true)
        }
        return result
    }

    func updateTitle() {
        guard !isRecording else { return }
        title = displayText
    }

    private func finishRecording(cancelled: Bool) {
        isRecording = false
        if cancelled { onCancel?() }
        updateTitle()
        window?.makeFirstResponder(nil)
    }
}
