import SwiftUI
import SwiftData
import UniformTypeIdentifiers

#if !OFFLINE_APP
private var backupInk: Color {
    #if os(macOS)
    Color(nsColor: .labelColor)
    #else
    Color(uiColor: .label)
    #endif
}

private func backupIssue(_ message: String) -> some View {
    Label { Text(message).foregroundStyle(backupInk) } icon: {
        Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
    }
}

private struct SafetyCopyLabel: View {
    let entry: LocalSafetyCopy.Entry
    @State private var protection: LocalSafetyCopy.Protection?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: protection == .encrypted ? "lock.doc" : "doc")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let date = entry.date {
                    Text(date, format: .dateTime.year().month().day().hour().minute().second())
                } else {
                    Text(entry.url.lastPathComponent)
                }
                Group {
                    switch protection {
                    case .encrypted: Text(backupText("已加密", "Encrypted"))
                    case .plaintext: Text(backupText("明文", "Unencrypted"))
                    case .unknown: Text(backupText("无法核实", "Could not verify"))
                    case nil: Text(backupText("正在检查…", "Checking…"))
                    }
                }.font(.subheadline).foregroundStyle(backupInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .task(id: entry) {
            protection = nil
            let result = await LocalSafetyCopy.Inspector.shared.protection(of: entry.url)
            if !Task.isCancelled { protection = result }
        }
    }
}

@MainActor
struct BackupFilesSection: View {
    @Environment(\.modelContext) private var context
    var openImporter = false
    #if os(macOS)
    @State private var pending: BackupArchive?
    @State private var exporting = false
    #endif
    @State private var requested = false
    @State private var showPicker = false
    @State private var sheet: Sheet?
    @State private var result: String?
    @State private var problem: String?
    @State private var safety: [LocalSafetyCopy.Entry] = []
    @State private var loading: Task<Void,Never>?
    private struct Sheet: Identifiable {
        let id = UUID()
        let mode: BackupFilePanel.Mode
        var filename: String = ""
    }

    var body: some View {
        #if os(iOS)
        Form { sections }
            .navigationDestination(isPresented: Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })) {
                if let item = sheet { panel(item).id(item.id) }
            }
        #else
        sections.sheet(item: $sheet, onDismiss: {
            reload()
            if pending != nil { exporting = true }
        }) { item in panel(item) }
        .fileExporter(isPresented: $exporting, document: pending, contentType: pending?.type ?? .promptDockBackup,
                      defaultFilename: "PromptDock-\(Date.now.ISO8601Format().prefix(10))") { response in
            pending = nil
            switch response {
            case .success: result = backupText("备份已保存。", "Backup saved.")
            case .failure(let error): if !cancelled(error) { problem = saveError(error) }
            }
        }.onChange(of: exporting) { _, shown in if !shown { pending = nil } }
        #endif
    }

    private func panel(_ item: Sheet) -> some View {
        BackupFilePanel(mode: item.mode, filename: item.filename, handoff: { archive in
            #if os(macOS)
            pending = archive
            #endif
        }) { message in
            problem = nil; result = message; reload()
        }
    }

    @ViewBuilder private var sections: some View {
        Section {
            #if os(macOS)
            HStack { controls }.buttonStyle(.bordered)
            #else
            controls
            #endif
            if loading != nil { ProgressView(backupText("正在检查备份…", "Checking backup…")) }
            if let result { Label(result, systemImage: "checkmark.circle").foregroundStyle(backupInk) }
            if let problem { backupIssue(problem) }
        } header: {
            #if os(macOS)
            Text(backupText("本地备份", "Local Backup"))
            #endif
        } footer: {
            Text(backupText("导出的备份文件默认加密。", "Exported backup files are encrypted by default.")).font(.body).foregroundStyle(backupInk)
        }
        .onAppear {
            reload()
            if openImporter && !requested { requested = true; showPicker = true }
        }
        .onChange(of: result) { _, message in if let message { AccessibilityNotification.Announcement(message).post() } }
        .onDisappear { loading?.cancel(); loading = nil }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.promptDockBackup, .json, .data]) { response in
            switch response {
            case .success(let url): read(url)
            case .failure(let error): if !cancelled(error) { problem = readError(error) }
            }
        }
        if !safety.isEmpty {
            Section(backupText("本机安全备份", "On-Device Safety Backups")) {
                ForEach(safety) { entry in
                    Button { read(entry.url) } label: {
                        SafetyCopyLabel(entry: entry)
                    }.disabled(loading != nil)
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        #if os(macOS)
        let suffix = "…"
        #else
        let suffix = ""
        #endif
        Button { problem = nil; result = nil; sheet = Sheet(mode: .export) } label: {
            Label(backupText("导出备份", "Export Backup") + suffix, systemImage: "square.and.arrow.up")
        }.disabled(loading != nil).accessibilityIdentifier("settings.privacy.exportBackup")
        Button { problem = nil; result = nil; showPicker = true } label: {
            Label(backupText("导入备份", "Import Backup") + suffix, systemImage: "square.and.arrow.down")
        }.disabled(loading != nil).accessibilityIdentifier("settings.privacy.importBackup")
    }

    private func reload() {
        safety = LocalSafetyCopy.entries()
    }

    private func read(_ url: URL) {
        problem = nil; result = nil
        loading?.cancel()
        loading = Task {
            defer { if !Task.isCancelled { loading = nil } }
            do {
                let input = try await BackupInput.read(url)
                try Task.checkCancellation()
                switch input {
                case .locked(let data): sheet = Sheet(mode: .unlock(data), filename: url.lastPathComponent)
                case .verified(let library): sheet = Sheet(mode: .preview(library, baseline: try BackupService.makeBackup(in: context)), filename: url.lastPathComponent)
                }
            } catch { if !cancelled(error) { problem = readError(error) } }
        }
    }
}

private func cancelled(_ error: Error) -> Bool {
    Task.isCancelled || error is CancellationError || (error as? CocoaError)?.code == .userCancelled
}

private func readError(_ error: Error) -> String {
    switch error {
    case BackupError.unsupportedVersion, PortableBackup.Failure.unsupported:
        return backupText("请更新 PromptDock 后再打开这份备份。", "Update PromptDock to open this backup.")
    case BackupError.fileTooLarge, PortableBackup.Failure.tooLarge, BoundedFileReaderError.fileTooLarge:
        return backupText("备份文件过大，无法导入。", "This backup is too large to import.")
    default: return backupText("无法读取这份备份。请选择其他文件。", "Couldn’t read this backup. Choose another file.")
    }
}

@MainActor
struct BackupFilePanel: View {
    enum Mode { case export, unlock(Data), preview(PromptDockBackup, baseline: PromptDockBackup) }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.font) private var preferredFont
    private enum Focus { case password, confirmation }
    @FocusState private var focus: Focus?
    @State private var showMismatch = false
    @State private var filename: String
    @State private var mode: Mode
    @State private var encrypted: Bool
    @State private var password = ""
    @State private var confirmation = ""
    @State private var problem: String?
    @State private var needsRefresh = false
    @State private var selection = BackupSelection()
    @State private var busy: Task<Void,Never>?
    @State private var document: BackupArchive?
    @State private var saving = false
    @State private var replacing = false
    @State private var reselect = false
    let handoff: (BackupArchive) -> Void
    let complete: (String) -> Void

    init(mode: Mode, filename: String = "", initialEncryption: Bool = true, handoff: @escaping (BackupArchive) -> Void = { _ in }, complete: @escaping (String) -> Void) {
        self.handoff = handoff
        _filename = State(initialValue: filename)
        _mode = State(initialValue: mode); _encrypted = State(initialValue: initialEncryption); self.complete = complete
    }

    private var title: String {
        switch mode {
        case .export: backupText("导出备份", "Export Backup")
        case .unlock: backupText("解锁备份", "Unlock Backup")
        case .preview: backupText("导入预览", "Import Preview")
        }
    }
    private var isPreview: Bool { if case .preview = mode { return true }; return false }
    private var missingSelection: Bool { if case .unlock(let data) = mode { return data.isEmpty }; return false }
    private var mismatch: Bool { !confirmation.isEmpty && !PortableBackup.passwordsMatch(password, confirmation) }

    var body: some View {
        content
            .onChange(of: problem) { _, message in if let message { AccessibilityNotification.Announcement(message).post() } }
            .onChange(of: encrypted) { _, enabled in
                if !enabled { AccessibilityNotification.Announcement(backupText("任何拿到文件的人都能查看内容，包括变量默认值。", "Anyone with the file can read its contents, including default values for variables.")).post() }
            }
            .onDisappear { if !saving && !reselect { clear() } }
            #if os(iOS)
            .fileExporter(isPresented: $saving, document: document, contentType: document?.type ?? .promptDockBackup,
                          defaultFilename: "PromptDock-\(Date.now.ISO8601Format().prefix(10))") { response in
                document = nil
                switch response {
                case .success: finish(backupText("备份已保存。", "Backup saved."))
                case .failure(let error): if !cancelled(error) { problem = saveError(error) }
                }
            }
            .onChange(of: saving) { _, shown in if !shown { document = nil } }
            #endif
            .fileImporter(isPresented: $reselect, allowedContentTypes: [.promptDockBackup,.json,.data]) { response in
                do { let url = try response.get(); loadOther(url) }
                catch { if !cancelled(error) { problem = readError(error) } }
            }
            .alert(backupText("替换本机资料库？", "Replace This Library?"), isPresented: $replacing) {
                Button(backupText("替换资料库", "Replace Library"), role: .destructive) { apply(.replace) }
                Button(backupText("取消", "Cancel"), role: .cancel) {}
            } message: { Text(replaceWarning) }
    }

    private var replaceWarning: String {
        var text = backupText("这份备份将替换本机资料库的全部内容。替换前，PromptDock 会先在本机保存一份安全备份。", "This backup will replace everything in your library on this device. PromptDock will save a safety backup on this device first.")
        #if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
        if LibrarySync.shared.enabled { text += backupText("这些更改也会同步到其他设备。", " These changes will also sync to your other devices.") }
        #endif
        return text
    }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        Form {
            fields
            Section {
                VStack(spacing: 10) { actions }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .environment(\.defaultMinListRowHeight, isPreview ? 44 : 52)
        #else
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 17, weight: .semibold))
            Form { fields }.formStyle(.grouped).scrollContentBackground(.hidden)
            HStack(spacing: 8) {
                if isPreview && !needsRefresh { replaceButton }
                Spacer(); cancelButton; actions
            }
        }.padding(24).frame(width: 464, height: isPreview ? 510 : (preferredFont == nil && problem == nil && !showMismatch ? 340 : 430))
        #endif
    }

    private var replaceButton: some View {
        Button(backupText("替换资料库…", "Replace Library…"), role: .destructive) { replacing = true }
            .foregroundStyle(.red)
            #if os(iOS)
            .buttonStyle(.borderless).frame(minHeight: 44).controlSize(.large)
            #endif
    }

    private func primary(_ text: String, action: @escaping () -> Void) -> some View {
        #if os(iOS)
        Button(action: action) {
            Text(text).font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 24)
        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
            .tint(Color(red: 0, green: 0.396, blue: 0.78))
        #else
        Button(text, action: action).keyboardShortcut(.defaultAction)
        #endif
    }

    @ViewBuilder private func entry(_ second: Bool = false, login: Bool = false) -> some View {
        let label = second ? backupText("确认密码", "Confirm Password") : backupText("备份密码", "Backup Password")
        let placeholder = second ? backupText("再次输入", "Repeat password") : (login ? backupText("输入密码", "Enter password") : backupText("设置密码", "Set password"))
        LabeledContent {
            SecureField(label, text: second ? $confirmation : $password, prompt: Text(placeholder))
                .accessibilityLabel(label)
                .accessibilityIdentifier(second ? "backup.confirm" : "backup.password")
                #if os(iOS)
                .frame(minHeight: 44)
                #endif
                #if os(macOS)
                .textFieldStyle(.roundedBorder).frame(minWidth: 155)
                #endif
                .textContentType(login ? .password : .newPassword)
                .autocorrectionDisabled()
                .focused($focus, equals: second ? .confirmation : .password)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(login || second ? .done : .next)
                #endif
                .onSubmit { focus = login || second ? nil : .confirmation; if second { showMismatch = true } }
                .labelsHidden()
        } label: { Text(label).frame(minWidth: 82, alignment: .leading).accessibilityHidden(true) }
        #if os(iOS)
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
        #endif
    }

    @ViewBuilder private var fileTitle: some View {
        if !filename.isEmpty { Text(filename).font(.headline).fixedSize(horizontal: false, vertical: true) }
    }

    private var cancelButton: some View {
        Button(backupText("取消", "Cancel")) { clear(); dismiss() }.keyboardShortcut(.cancelAction)
    }

    private func countRow(_ label: String, value: String) -> some View {
        LabeledContent { Text(value).foregroundStyle(backupInk) } label: { Text(label).foregroundStyle(backupInk) }
    }

    private func warning(_ text: String) -> some View {
        Text(text)
            #if os(macOS)
            .font(preferredFont ?? .body)
            .foregroundStyle(Color(nsColor: .labelColor))
            #else
            .font(.subheadline)
            .foregroundStyle(Color(uiColor: .label))
            #endif
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var fields: some View {
        switch mode {
        case .export:
            Section {
                Toggle(backupText("加密备份", "Encrypt Backup"), isOn: $encrypted)
                    .onChange(of: encrypted) { _, _ in resetSecrets(); problem = nil }
            } footer: {
                if !encrypted {
                    warning(backupText("任何拿到文件的人都能查看内容，包括变量默认值。", "Anyone with the file can read its contents, including default values for variables."))
                }
            }.disabled(busy != nil)
            if encrypted {
                Section {
                    entry()
                    entry(true)
                    if showMismatch && mismatch {
                        backupIssue(backupText("两次输入的密码不一致。", "The passwords don’t match."))
                    }
                } footer: {
                    warning(backupText("请妥善保存密码。忘记密码将无法恢复这份备份。", "Keep this password safe. If you forget it, you can’t restore this backup."))
                }.disabled(busy != nil).onChange(of: focus) { old, new in
                    if old == .confirmation { showMismatch = true }
                    if new == .confirmation { showMismatch = false }
                }
            }
        case .unlock:
            Section {
                fileTitle
                entry(login: true).disabled(busy != nil || missingSelection)
            } footer: { warning(backupText("输入创建这份备份时设置的密码。", "Enter the password you set when you created this backup.")) }
        case .preview(let value, _):
            Section {
                fileTitle
                countRow(backupText("创建时间", "Created"), value: value.createdAt.formatted())
                countRow(backupText("提示词", "Prompts"), value: value.prompts.count.formatted())
                countRow(backupText("历史版本", "Versions"), value: value.versions.count.formatted())
                countRow(backupText("分类", "Categories"), value: value.categories.count.formatted())
                countRow(backupText("标签", "Tags"), value: value.tags.count.formatted())
                countRow(backupText("智能集合", "Smart Collections"), value: value.smartCollections.count.formatted())
                countRow(backupText("模板变量", "Template Variables"), value: value.variableDefinitions.count.formatted())
            } footer: { warning(backupText("加入备份中的内容，保留资料库里的其他内容。", "Add content from the backup and keep other items in your library.")) }
        }
        if let problem { Section { backupIssue(problem) } }
    }

    @ViewBuilder private var actions: some View {
        if busy != nil {
            if case .export = mode { ProgressView(backupText("正在准备备份…", "Preparing backup…")) }
            else { ProgressView(backupText("正在解锁…", "Unlocking…")) }
        } else {
            switch mode {
            case .export:
                primary(encrypted ? backupText("导出加密备份", "Export Encrypted Backup") : backupText("导出明文备份", "Export Unencrypted Backup")) { prepare() }
                    .disabled(encrypted && (confirmation.isEmpty || mismatch || !PortableBackup.validPassword(password)))
            case .unlock(let data):
                if problem != nil {
                    Button(backupText("选择其他文件", "Choose Another File")) { resetSecrets(); reselect = true }
                        #if os(iOS)
                        .buttonStyle(.borderless).controlSize(.large).frame(minHeight: 44)
                        #endif
                }
                if !missingSelection { primary(problem == nil ? backupText("解锁", "Unlock") : backupText("重试", "Try Again")) { unlock(data) }
                    .disabled(!PortableBackup.validPassword(password)) }
            case .preview(let value, _):
                if needsRefresh {
                    Button(backupText("重新预览", "Refresh Preview")) {
                        do { try preview(value) } catch { problem = readError(error) }
                    }
                } else {
                    primary(backupText("合并到资料库", "Merge into Library")) { apply(.merge) }
                    #if os(iOS)
                    replaceButton
                    #endif
                }
            }
        }
    }

    private func resetSecrets() { focus = nil; showMismatch = false; password = ""; confirmation = "" }
    private func clear() { selection.reset(); busy?.cancel(); busy = nil; document = nil; resetSecrets() }
    private func finish(_ message: String) { clear(); complete(message); dismiss() }
    private func prepare() {
        guard busy == nil, !encrypted || PortableBackup.passwordsMatch(password, confirmation) else { return }
        let secret = encrypted ? password : nil
        let confirmedSecret = encrypted ? confirmation : nil
        problem = nil; document = nil
        busy = Task {
            defer { if !Task.isCancelled { busy = nil } }
            do {
                let library = try BackupService.makeBackup(in: context)
                let archive = try await BackupArchive(library, password: secret, confirmation: confirmedSecret)
                try Task.checkCancellation()
                resetSecrets()
                #if os(macOS)
                handoff(archive); dismiss()
                #else
                document = archive; saving = true
                #endif
            } catch { if !cancelled(error) { problem = saveError(error) } }
        }
    }

    private func preview(_ library: PromptDockBackup) throws {
        try Task.checkCancellation()
        mode = .preview(library, baseline: try BackupService.makeBackup(in: context))
        resetSecrets(); problem = nil; needsRefresh = false
    }

    private func unlock(_ data: Data) {
        guard busy == nil else { return }
        problem = nil
        let token = selection.begin()
        busy = Task {
            defer { if !Task.isCancelled { busy = nil } }
            do {
                let library = try await BackupInput.unlock(data, password: password)
                try selection.check(token)
                try preview(library)
            }
            catch PortableBackup.Failure.unlockFailed {
                if Task.isCancelled { return }
                resetSecrets(); busy = nil; focus = .password
                problem = backupText("无法解锁。请检查密码，或换一份备份文件。", "Couldn’t unlock this backup. Check the password or try another backup file.")
            } catch { if !cancelled(error) { problem = readError(error) } }
        }
    }

    private func loadOther(_ url: URL) {
        clear()
        // Never fall back to the prior ciphertext when a new selection fails.
        mode = .unlock(Data()); filename = url.lastPathComponent
        let token = selection.begin()
        busy = Task {
            defer { if !Task.isCancelled { busy = nil } }
            do {
                let input = try await BackupInput.read(url)
                try selection.check(token)
                switch input {
                case .verified(let library): try preview(library)
                case .locked(let data): mode = .unlock(data); problem = nil
                }
            } catch { if !Task.isCancelled { problem = readError(error) } }
        }
    }

    private enum Issue: Error { case safety }
    private func apply(_ choice: BackupImportMode) {
        guard case .preview(let value, let baseline) = mode, !needsRefresh else { return }
        do {
            if choice == .merge { try LibraryBackupValidation.validate(value, mergingWith: baseline) }
            _ = try BackupService.importBackup(value, mode: choice, in: context, expectedLocal: baseline, writeSafetyCopy: { original in
                do { return try LocalSafetyCopy.write(original) } catch { throw Issue.safety }
            })
            #if os(macOS)
            if let rows = try? context.fetch(FetchDescriptor<Prompt>()) { WidgetSnapshotService.refresh(from: rows) }
            #endif
            finish(choice == .merge ? backupText("已合并到资料库。", "Backup merged into your library.") : backupText("资料库已替换。", "Library replaced."))
        } catch BackupError.stalePreview {
            needsRefresh = true
            problem = backupText("资料库有变化，请重新预览。", "Your library has changed. Review the preview again.")
        } catch Issue.safety {
            problem = choice == .merge ? backupText("未能安全备份当前资料库，已停止合并。", "Couldn’t back up your current library safely. Nothing was merged.") : backupText("未能安全备份当前资料库，已停止替换。", "Couldn’t back up your current library safely. Nothing was replaced.")
        } catch BackupError.conflictingPrompt, BackupError.conflictingLinks {
            problem = backupText("合并会覆盖本机修改，已停止导入。", "Merging could overwrite local changes. Nothing was imported.")
        } catch {
            problem = backupText("未能导入备份。原有资料和未保存的修改都还在。", "Couldn’t import the backup. Your library and unsaved changes are intact.")
        }
    }
}

private func saveError(_ error: Error) -> String {
    if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
        return backupText("存储空间不足。请腾出空间后重试。", "Not enough storage. Free up space and try again.")
    }
    return backupText("未能保存备份。请重试。", "Couldn’t save the backup. Try again.")
}
#endif

// Superseded reads must never promote their snapshot to the current preview,
// even if a provider completes after cancellation without throwing.
struct BackupSelection {
    private var current: UUID?
    mutating func begin() -> UUID { let id = UUID(); current = id; return id }
    mutating func reset() { current = nil }
    func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard current == id else { throw CancellationError() }
    }
}
