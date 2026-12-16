#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import CloudKit
import Combine
import SwiftData
import SwiftUI

extension LibrarySync {
    var visibleDifferences: [PromptDifference] {
        enabled && phase != .account && phase != .off ? differences : []
    }
}

extension PromptDifference {
    var reason: String {
        isDeletion
            ? cloudText("“\(title)”同时有删除和修改记录。", "“\(title)” was edited and deleted.")
            : cloudText("“\(title)”有两个版本。", "“\(title)” has two versions.")
    }
}

@MainActor
struct PromptComparisonButton: View {
    let promptID: UUID
    @ObservedObject private var sync = LibrarySync.shared
    @State private var showing = false

    var body: some View {
        if let item = sync.visibleDifferences.first(where: { $0.id == promptID }) {
            Button { showing = true } label: {
                Label(cloudText("查看差异", "Compare Versions"), systemImage: "doc.on.doc")
            }
            .accessibilityValue(item.reason)
            .accessibilityIdentifier("prompt.compare")
            .sheet(isPresented: $showing) { CloudComparisonSheet(promptID: promptID) }
        }
    }
}

@MainActor
struct CloudComparisonSheet: View {
    @ObservedObject private var sync = LibrarySync.shared
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var notice: String?
    @State private var path: [UUID] = []
    @State private var directID: UUID?

    init(promptID: UUID? = nil) {
        // Never silently advance to a different prompt when the queue changes.
        let items = LibrarySync.shared.visibleDifferences
        _directID = State(initialValue: promptID ?? (items.count == 1 ? items.first?.id : nil))
    }

    private var items: [PromptDifference] { sync.visibleDifferences }
    private var selected: PromptDifference? {
        items.first { $0.id == (directID ?? path.last) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let directID {
                    comparison(directID)
                } else {
                    List(items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) { item in
                        NavigationLink(value: item.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.headline)
                                if let prompt = item.first ?? item.second {
                                    Text("\(prompt.category) · \(prompt.content.prefix(90))").lineLimit(2)
                                }
                                Text(item.isDeletion ? cloudText("删除与修改", "Edited and deleted") : cloudText("两个版本", "Two versions"))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .navigationTitle(cloudText("查看差异", "Compare Versions"))
                }
            }
            .navigationDestination(for: UUID.self) { id in comparison(id) }
            .toolbar { later }
        }
        .interactiveDismissDisabled(saving)
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            guard !saving else { return }
            if ids.isEmpty || directID.map({ !ids.contains($0) }) == true { dismiss() }
            else if let id = path.last, !ids.contains(id) { path.removeAll() }
        }
        .onChange(of: path) { _, _ in notice = nil }
        .onChange(of: selected) { before, after in
            guard !saving, let before, let after, before.id == after.id else { return }
            notice = changedMessage
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in dismiss() }
        #if os(macOS)
        .frame(width: 580, height: 560)
        #endif
    }

    private var later: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(cloudText("稍后处理", "Decide Later"), role: .cancel) { dismiss() }
                .disabled(saving).accessibilityIdentifier("comparison.later")
        }
    }

    @ViewBuilder private func comparison(_ id: UUID) -> some View {
        if let item = items.first(where: { $0.id == id }) {
            DecisionForm(item: item, notice: notice, saving: saving) { option in
                submit(item, option)
            }
            .id(item.token)
            .navigationTitle(item.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(saving)
            #endif
            .toolbar { if directID == nil { later } }
        }
    }

    private var changedMessage: String {
        cloudText("内容又有更新，请查看最新差异。", "The content changed again. Review the latest differences.")
    }

    private func submit(_ item: PromptDifference, _ option: PromptChoice) {
        guard !saving else { return }
        guard selected == item else { notice = changedMessage; return }
        saving = true
        notice = nil
        Task {
            defer { saving = false }
            do {
                try await sync.choose(item, option)
                if directID != nil || items.isEmpty { dismiss() }
                else { path.removeAll() }
            } catch {
                if selected == nil { dismiss() }
                else { notice = selected == item ? cloudText("未能保存选择，请重试。", "Couldn’t save your choice. Try again.") : changedMessage }
            }
        }
    }
}

private typealias Record = PromptDockBackup.PromptRecord

private extension Color {
    static func decisionBlue(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 121/255, green: 188/255, blue: 1) : Color(red: 0, green: 101/255, blue: 199/255)
    }
    #if os(iOS)
    static let decisionBackground = Color(uiColor: .systemGroupedBackground)
    static let decisionRow = Color(uiColor: .secondarySystemGroupedBackground)
    #else
    static let decisionBackground = Color(nsColor: .windowBackgroundColor)
    static let decisionRow = Color(nsColor: .controlBackgroundColor)
    #endif
}

private struct Field {
    let label: String
    let value: String
    let other: String?

    static func body(_ record: Record, from other: Record?) -> Self {
        Field(label: cloudText("正文", "Prompt Body"), value: record.content, other: other?.content)
    }

    static func changes(_ record: Record, from other: Record?) -> [Self] {
        fields(record, from: other).filter { $0.value != $0.other }
    }

    static func fields(_ record: Record, from other: Record?) -> [Self] {
        func favorite(_ record: Record) -> String {
            record.isFavorite ? cloudText("已收藏", "Favorite") : cloudText("未收藏", "Not a favorite")
        }
        return [
            Field(label: cloudText("标题", "Title"), value: record.title, other: other?.title),
            body(record, from: other),
            Field(label: cloudText("分类", "Category"), value: record.category, other: other?.category),
            Field(label: cloudText("收藏", "Favorite"), value: favorite(record), other: other.map(favorite))
        ]
    }
}

@MainActor
private struct DecisionForm: View {
    let item: PromptDifference
    let notice: String?
    let saving: Bool
    let submit: (PromptChoice) -> Void
    @ObservedObject private var sync = LibrarySync.shared
    @Environment(\.colorScheme) private var scheme
    @State private var choice: PromptChoice?
    @ScaledMetric(relativeTo: .title2) private var heading = 24.0

    private var action: String {
        switch choice {
        case .first: cloudText("使用版本一", "Use Version 1")
        case .second: cloudText("使用版本二", "Use Version 2")
        case .both: cloudText("保留两个版本", "Keep Both")
        case .keepDeleted: cloudText("保持删除", "Keep Deleted")
        case .keepChanges: cloudText("保留修改", "Keep Changes")
        case nil: cloudText("确认选择", "Confirm Choice")
        }
    }

    private var consequence: String {
        switch choice {
        case .first, .second: cloudText("未选的版本可从历史版本中找回。", "You can recover the other version from history.")
        case .both: cloudText("保留两个版本将新增一条提示词。", "Keeping both adds a separate prompt.")
        case .keepDeleted: cloudText("修改仍可从设置的历史版本中找回。", "You can recover the changes in Version History in Settings.")
        case .keepChanges: cloudText("修改将保留在原提示词中，不会新增副本。", "The changes will be kept in the original prompt, without a copy.")
        case nil: item.isDeletion
            ? cloudText("还没想好？点“稍后处理”，修改会先保留。", "Not sure? Decide Later keeps the changes available.")
            : cloudText("还没想好？点“稍后处理”，两个版本都会先保留。", "Not sure? Decide Later keeps both versions available.")
        }
    }

    private var headline: String {
        guard let first = item.first, let second = item.second else {
            return cloudText("要保留修改还是保持删除？", "Keep changes or keep deleted?")
        }
        let names = Field.changes(first, from: second).map(\.label)
        if names.count == 1, let label = names.first {
            if first.content != second.content { return cloudText("正文有两种写法", "Two versions of the prompt body") }
            return cloudText("\(label)有两个版本", "Two versions: \(label)")
        }
        return cloudText("有两种写法", "Two versions of this prompt")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 9) {
                    Text(headline).font(.system(size: heading, weight: .bold)).accessibilityAddTraits(.isHeader)
                    if !item.isDeletion {
                        Text(cloudText("同一处有不同的修改。你想保留哪一版？", "The same field was edited differently. Which version would you like to keep?"))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let notice {
                        Text(notice).font(.callout.weight(.medium))
                            .onAppear { AccessibilityNotification.Announcement(notice).post() }
                    }
                }.padding(.horizontal, 6).padding(.bottom, 6)
                if let first = item.first, let second = item.second {
                    row(.first, cloudText("版本一", "Version 1"), first, second)
                    row(.second, cloudText("版本二", "Version 2"), second, first)
                    row(.both, cloudText("保留两个版本", "Keep Both"))
                } else if let edited = item.first ?? item.second {
                    SurvivingContent(record: edited, ancestor: item.ancestor)
                    row(.keepChanges, cloudText("保留修改", "Keep Changes"))
                    row(.keepDeleted, cloudText("保持删除", "Keep Deleted"))
                }
                Text(consequence).font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 4)
                if sync.phase == .offline {
                    Text(cloudText("联网后可确认选择。", "Reconnect to confirm your choice.")).font(.subheadline)
                }
                confirm
            }
            #if os(iOS)
            .padding(16)
            #else
            .padding(24)
            #endif
        }.background(Color.decisionBackground)
        .onChange(of: item) { _, _ in choice = nil }
    }

    private var confirm: some View {
        let disabled = choice == nil || saving || sync.busy || sync.phase == .offline
        return Button {
            if let choice { submit(choice) }
        } label: {
            Text(saving ? cloudText("正在保存…", "Saving…") : action)
                #if os(iOS)
                .font(.headline).multilineTextAlignment(.center).padding(.horizontal)
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(disabled ? Color.secondary : scheme == .dark ? .black : .white)
                .background(disabled ? Color.secondary.opacity(0.09) : .decisionBlue(scheme), in: Capsule())
                #endif
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #else
        .keyboardShortcut(.defaultAction)
        .frame(maxWidth: .infinity, alignment: .trailing)
        #endif
        .disabled(disabled)
        .accessibilityIdentifier("comparison.confirm")
    }

    private func row(_ option: PromptChoice, _ title: String, _ record: Record? = nil, _ other: Record? = nil) -> some View {
        VersionRow(name: title, record: record, other: other, selected: choice == option, identifier: "comparison.\(option)") {
            choice = option
        }.disabled(saving)
    }
}

private struct SurvivingContent: View {
    let record: Record
    let ancestor: Record?
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    var body: some View {
        let fields = Field.fields(record, from: ancestor)
        // Without a shared earlier version, present the body without marking edits.
        let changed = fields.filter { $0.value != $0.other }
        let preview = ancestor == nil || changed.isEmpty ? [Field.body(record, from: nil)] : changed
        let details = fields.filter { field in !preview.contains { $0.label == field.label } }
        let excerpts = preview.map { Excerpt($0.value, comparedTo: $0.other ?? "", full: expanded, accent: .decisionBlue(scheme)) }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(preview.indices, id: \.self) { index in
                Text(preview[index].label).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(excerpts[index].text).lineSpacing(2).textSelection(.enabled)
            }
            if expanded || excerpts.contains(where: \.truncated) {
                Button(expanded ? cloudText("收起全文", "Show Less") : cloudText("查看全文", "Show Full Text")) {
                    expanded.toggle()
                }
            }
            if !details.isEmpty {
                Divider()
                DisclosureGroup(cloudText("提示词详情", "Prompt Details")) {
                    ForEach(details, id: \.label) { field in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label).font(.subheadline).foregroundStyle(.secondary)
                            Text(verbatim: field.value).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.decisionRow, in: .rect(cornerRadius: 20))
    }
}

private struct VersionRow: View {
    let name: String
    let record: Record?
    let other: Record?
    var selected = false
    var identifier = ""
    var select: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    var body: some View {
        let fields = record.map { Field.changes($0, from: other) } ?? []
        let excerpts = fields.map { Excerpt($0.value, comparedTo: $0.other ?? "", full: expanded, accent: .decisionBlue(scheme)) }
        VStack(alignment: .leading, spacing: 4) {
            if let select {
                Button(action: select) {
                    content(fields, excerpts).padding(16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(identifier)
            } else {
                content(fields, excerpts).textSelection(.enabled).padding(16)
            }
            if expanded || excerpts.contains(where: \.truncated) {
                Button(expanded ? cloudText("收起全文", "Show Less") : cloudText("查看全文", "Show Full Text")) {
                    expanded.toggle()
                }
                .accessibilityValue(name)
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .background(Color.decisionRow, in: .rect(cornerRadius: 20))
        .overlay { if selected { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.decisionBlue(scheme), lineWidth: 2) } }
    }

    private func content(_ fields: [Field], _ excerpts: [Excerpt]) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.callout.weight(.semibold))
                if let record, record.updatedDate >= record.createdDate && record.updatedDate <= Date() {
                    Text(record.updatedDate, format: .dateTime.month().day().hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(fields.indices, id: \.self) { index in
                    if fields.count > 1 { Text(fields[index].label).font(.callout.weight(.semibold)) }
                    Text(excerpts[index].text).font(.body).lineSpacing(2)
                        .accessibilityLabel(Text(fields.count > 1 ? "" : fields[index].label + ": ") + Text(excerpts[index].text))
                }
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if select != nil {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(selected ? Color.decisionBlue(scheme) : Color.secondary)
                    .accessibilityHidden(true)
            }
        }
    }
}

// Strip common context before doing a character-level diff. Bound the cost
// for unrelated long prompts and center the excerpt on the first actual edit.
private struct Excerpt {
    let text: AttributedString
    let truncated: Bool

    init(_ source: String, comparedTo other: String, full: Bool, accent: Color) {
        let start = zip(source, other).prefix { $0 == $1 }.count
        let left = source.dropFirst(start)
        let right = other.dropFirst(start)
        let end = zip(left.reversed(), right.reversed()).prefix { $0 == $1 }.count
        let middle = left.dropLast(end)
        let opposite = right.dropLast(end)
        let lower = full ? 0 : max(0, start - 48)
        let visible = source.dropFirst(lower)
        let clipped = !full && visible.prefix(181).count > 180
        let display = clipped ? visible.prefix(180) : visible
        truncated = lower > 0 || clipped

        var offsets: Set<Int> = []
        let precise = middle.prefix(513).count <= 512 && opposite.prefix(513).count <= 512
        if precise {
            for change in Array(middle).difference(from: Array(opposite)).insertions {
                if case .insert(let offset, _, _) = change { offsets.insert(offset) }
            }
        }
        var output = AttributedString(lower > 0 ? "…" : "")
        var run = ""
        var changed = false
        func flush() {
            var piece = AttributedString(run)
            if changed && !other.isEmpty {
                piece.foregroundColor = accent
                piece.underlineStyle = .single
                piece.inlinePresentationIntent = .stronglyEmphasized
            }
            output.append(piece)
            run = ""
        }
        let count = middle.count
        for (index, character) in display.enumerated() {
            let offset = lower + index - start
            let highlight = precise ? offsets.contains(offset) : (0..<count).contains(offset)
            if highlight != changed { flush(); changed = highlight }
            run.append(character)
        }
        flush()
        if clipped { output.append(AttributedString("…")) }
        text = source.isEmpty ? AttributedString(cloudText("（空）", "(Empty)")) : output
    }
}

#if OFFLINE_APP
struct SavedDraftButton: View {
    var promptID: UUID? = nil
    var body: some View { EmptyView() }
}
#else
@MainActor
struct SavedDraftButton: View {
    var promptID: UUID? = nil
    @ObservedObject private var sync = LibrarySync.shared
    @State private var showing = false

    var body: some View {
        if sync.enabled, sync.phase != .off, sync.phase != .account,
           sync.savedDrafts.contains(where: { promptID == nil || promptID == $0.prompt.id }) {
            Button { showing = true } label: {
                Label(cloudText("历史版本", "Version History"), systemImage: "clock.arrow.circlepath")
            }
            .accessibilityIdentifier("history.drafts")
            .sheet(isPresented: $showing) { SavedDraftsSheet(promptID: promptID) }
        }
    }
}

@MainActor
private struct SavedDraftsSheet: View {
    let promptID: UUID?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sync = LibrarySync.shared
    @State private var restoring = false

    private var drafts: [SavedDraft] {
        guard sync.enabled, sync.phase != .off, sync.phase != .account else { return [] }
        return sync.savedDrafts.filter { promptID == nil || $0.prompt.id == promptID }.sorted { $0.date > $1.date }
    }

    var body: some View {
        NavigationStack {
            List(drafts) { draft in
                NavigationLink(value: draft.id) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(draft.prompt.title).font(.headline)
                        Text(draft.date, format: .dateTime.year().month().day().hour().minute())
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text(draft.prompt.content).lineLimit(2)
                    }
                }
            }
            .navigationTitle(cloudText("历史版本", "Version History"))
            .navigationDestination(for: UUID.self) { id in
                if let draft = drafts.first(where: { $0.id == id }) {
                    DraftPreview(draft: draft, restoring: $restoring) { dismiss() }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cloudText("关闭", "Close"), role: .cancel) { dismiss() }.disabled(restoring)
                }
            }
        }
        .interactiveDismissDisabled(restoring)
        .onChange(of: drafts.isEmpty) { _, empty in if empty { dismiss() } }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in dismiss() }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 440)
        #endif
    }
}

@MainActor
private struct DraftPreview: View {
    let draft: SavedDraft
    @Binding var restoring: Bool
    let done: () -> Void
    @Query private var prompts: [Prompt]
    @ObservedObject private var sync = LibrarySync.shared
    @State private var notice: String?

    init(draft: SavedDraft, restoring: Binding<Bool>, done: @escaping () -> Void) {
        self.draft = draft
        _restoring = restoring
        self.done = done
        let id = draft.prompt.id
        _prompts = Query(filter: #Predicate<Prompt> { $0.id == id })
    }

    private var current: Record? {
        guard let prompt = prompts.first, !prompt.isDeleted else { return nil }
        return Record(id: prompt.id, title: prompt.title, category: prompt.category, content: prompt.content,
                      createdDate: prompt.createdDate, updatedDate: prompt.updatedDate, isFavorite: prompt.isFavorite)
    }

    private var changed: String {
        cloudText("当前版本已更改，请查看最新差异。", "The current version changed. Review the latest differences.")
    }

    var body: some View {
        let original = current
        let identical = Field.changes(draft.prompt, from: original).isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let notice { Text(notice).font(.headline) }
                if let original, !identical {
                    VersionRow(name: cloudText("当前版本", "Current Version"), record: original, other: draft.prompt)
                }
                VersionRow(name: cloudText("历史版本", "Earlier Version"), record: draft.prompt, other: identical ? nil : original)
                if identical {
                    Text(cloudText("与当前版本相同。", "This matches the current version."))
                } else if sync.visibleDifferences.contains(where: { $0.id == draft.prompt.id }) {
                    Text(cloudText("请先处理这条提示词的版本差异。", "Resolve this prompt’s different versions first."))
                } else if sync.phase == .offline {
                    Text(cloudText("联网后可恢复。", "Reconnect to restore this version."))
                } else if restoring {
                    ProgressView(cloudText("正在恢复…", "Restoring…"))
                } else {
                    Text(original == nil ? cloudText("这条提示词已删除。恢复后将回到资料库。", "This deleted prompt will return to your library.") : cloudText("当前内容将保留在历史版本中。", "The current content will remain in version history."))
                        .foregroundStyle(.secondary)
                    Button(cloudText("恢复此版本", "Restore This Version")) { recover(replacing: original) }
                        .buttonStyle(.borderedProminent).disabled(sync.busy)
                        .accessibilityIdentifier("history.recover")
                }
            }.padding()
        }
        .background(Color.decisionBackground)
        .navigationTitle(draft.prompt.title)
        .onChange(of: current) { _, _ in if !restoring { notice = changed } }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(restoring)
        #endif
    }

    private func recover(replacing original: Record?) {
        guard !restoring else { return }
        guard original == current else { notice = changed; return }
        notice = nil
        restoring = true
        Task {
            defer { restoring = false }
            do {
                try await sync.recover(draft, replacing: original)
                done()
            } catch {
                notice = current == original ? cloudText("未能恢复，请稍后重试。", "Couldn’t restore this version. Try again later.") : changed
            }
        }
    }
}
#endif
#endif
