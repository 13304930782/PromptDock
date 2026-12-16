import SwiftData
import SwiftUI
import UIKit

enum LibrarySearchSort: Hashable {
    case relevance, updated, title

    func results(in prompts: [Prompt], query: String, locale: Locale) -> [Prompt] {
        let matches = PromptSearchService.results(in: prompts, query: query, locale: locale)
        switch self {
        case .relevance: return matches
        case .updated: return matches.sorted { $0.updatedDate > $1.updatedDate }
        case .title: return matches.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
}

struct LibraryView: View {
    @Query(sort: \Prompt.updatedDate, order: .reverse) private var prompts: [Prompt]
    @Query(sort: \PromptCategory.sortOrder) private var categories: [PromptCategory]
    @Query(sort: \PromptTag.name) private var tags: [PromptTag]
    @Query(sort: \SmartCollection.name) private var collections: [SmartCollection]
    @State private var scope = 0
    @State private var category: UUID?
    @State private var tag: UUID?
    @State private var collection: UUID?
    @AppStorage("sortByTitle") private var byTitle = false
    @AppStorage("recentIDs") private var recentIDs = ""
    @AppStorage(AppLanguage.storageKey) private var localeChoice = AppLanguage.system
    @State private var query = ""
    @State private var searchSort: LibrarySearchSort = .relevance
    @State private var create = false
    @State private var createdID: UUID?
    @State private var pendingRevealID: UUID?
    @State private var editing: PromptEditor.Seed?
    @State private var importer = false
    @State private var settings = false
    @State private var cloudSource = UIView()
    @State private var cloudOpen = false
    private struct FillRequest: Identifiable {
        let id: UUID
        let fieldID: String?
    }
    @State private var filling: FillRequest?
    @State private var path: [UUID] = []
    @State private var copied: UUID?
    @State private var noticeTask: Task<Void, Never>?
    @State private var failed = false
    @FocusState private var searching: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    #if !(DEBUG && PD_SIX_DEMO)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @ObservedObject private var backups = LibraryBackups.shared
    @ObservedObject private var sync = LibrarySync.shared

    private var showBackupOffer: Bool {
        guard backups.offerAutomatic, !backups.unconfirmed, scenePhase == .active, !prompts.isEmpty, !context.hasChanges,
              path.isEmpty, !create, editing == nil, filling == nil, !settings, !importer, !cloudOpen,
              !failed, !searching, query.isEmpty, scope == 0, !filtered else { return false }
        return !sync.busy && !sync.failed && (sync.phase == .off || sync.phase == .synced) && sync.visibleDifferences.isEmpty
    }
    #endif
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var recent: [UUID] { recentIDs.split(separator: ",").compactMap { UUID(uuidString: String($0)) } }
    private var selectedCategory: PromptCategory? { categories.first { $0.id == category } }
    private var selectedTag: PromptTag? { tags.first { $0.id == tag } }
    private var selectedRule: SmartCollection? { collections.first { $0.id == collection } }
    private var filtered: Bool { selectedCategory != nil || selectedTag != nil || selectedRule != nil }
    private var results: [Prompt] {
        let recents = recent
        let category = selectedCategory?.name, tag = selectedTag, rule = selectedRule
        var list = prompts.filter { prompt in
            if scope == 1 && !prompt.isFavorite { return false }
            if scope == 2 && !recents.contains(prompt.id) { return false }
            if let category, prompt.category != category { return false }
            if let tag, !tag.promptIDs.contains(prompt.id) { return false }
            if let rule, !Phase1Service.matches(prompt, collection: rule, tags: tags) { return false }
            return true
        }
        if !search.isEmpty {
            let order: LibrarySearchSort = scope == 2 ? .relevance : searchSort
            list = order.results(in: list, query: search, locale: localeChoice.locale)
        }
        if scope == 2 { list.sort { (recents.firstIndex(of: $0.id) ?? .max) < (recents.firstIndex(of: $1.id) ?? .max) } }
        else if search.isEmpty && byTitle { list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
        return list
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                if !prompts.isEmpty { controls }
                content
            }
            .navigationTitle(tr("资料库", "Library"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { filterMenu }
                #if !(DEBUG && PD_SIX_DEMO)
                ToolbarItem(placement: .topBarTrailing) { CloudBackupButton(presented: $cloudOpen, source: cloudSource) }
                #endif
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settings = true } label: { Label(tr("设置", "Settings"), systemImage: "gearshape") }
                    #if REVIEW_LIVE
                    .accessibilityIdentifier("settings")
                    #endif
                }
            }
            .promptBottomBar {
                if !prompts.isEmpty { LibraryDock(query: $query, searching: $searching) { create = true } }
            }
            .navigationDestination(for: UUID.self) { id in
                if let prompt = prompts.first(where: { $0.id == id }) {
                    PromptDetail(prompt: prompt, onEdit: { editing = $0 }) { use(prompt, fieldID: $0) }
                }
            }
        }
        #if !(DEBUG && PD_SIX_DEMO)
        .modifier(CloudOverlay(presented: $cloudOpen, source: cloudSource))
        .modifier(LibrarySyncObserver(paused: !path.isEmpty || create || editing != nil || filling != nil || settings || importer))
        #endif
        .sheet(isPresented: $create, onDismiss: {
            pendingRevealID = createdID
            createdID = nil
            revealHiddenCreation()
        }) {
            PromptEditor(initialCategory: selectedCategory?.name) { createdID = $0 }
        }
        // Keep the draft available even if its detail destination disappears.
        .sheet(item: $editing) { seed in PromptEditor(seed: seed) }
        .sheet(item: $filling) { request in
            if let prompt = prompts.first(where: { $0.id == request.id }) {
                TemplateFill(prompt: prompt, initialFieldID: request.fieldID) { copy($0, id: request.id) }
            }
        }
        .sheet(isPresented: $settings) { LibrarySettings() }
        #if !OFFLINE_APP && !(DEBUG && PD_SIX_DEMO)
        .sheet(isPresented: $importer) {
            NavigationStack {
                LibraryBackupView(openImporter: true).toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button(tr("完成", "Done")) { importer = false } }
                }
            }
        }
        #endif
        .overlay(alignment: .top) {
            if copied != nil {
                Label(copyNotice, systemImage: "checkmark.circle")
                    .font(.subheadline.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.1), radius: 6, y: 3)
                    .padding(.top, 6).allowsHitTesting(false).transition(.opacity)
            }
        }
        .alert(tr("未能复制到剪贴板。请重试。", "Couldn’t copy to the clipboard. Try again."), isPresented: $failed) {}
        .onChange(of: search.isEmpty) { _, empty in
            if empty { searchSort = .relevance }
        }
        .onChange(of: prompts.map(\.id)) { old, new in
            if new.isEmpty || (old.isEmpty && createdID == nil && pendingRevealID == nil) {
                reset(); scope = 0; query = ""
            }
            let valid = Set(new)
            path.removeAll { !valid.contains($0) }
            revealHiddenCreation()
            if let filling, !valid.contains(filling.id) { self.filling = nil }
            recentIDs = recent.filter(valid.contains).map(\.uuidString).joined(separator: ",")
        }
    }

    private func revealHiddenCreation() {
        // Dismissal can precede the SwiftData query refresh. Consume only the saved identity.
        guard let id = pendingRevealID, prompts.contains(where: { $0.id == id }) else { return }
        pendingRevealID = nil
        guard !results.contains(where: { $0.id == id }) else { return }
        searching = false
        path.append(id)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(tr("资料库", "Library"), selection: $scope) {
                Text(tr("全部", "All")).tag(0)
                Text(tr("收藏", "Favorites")).tag(1)
                Text(tr("最近复制", "Recently Copied")).tag(2)
            }.pickerStyle(.segmented)
            if filtered {
                Button(action: reset) {
                    Label([selectedCategory.map { categoryName($0.name) }, selectedTag?.name, selectedRule?.name].compactMap { $0 }.joined(separator: " · "), systemImage: "xmark.circle.fill").font(.subheadline).lineLimit(2)
                }.accessibilityHint(tr("清除筛选", "Clear Filters"))
            }
        }.padding(.horizontal, 18).padding(.vertical, 10)
    }
    private func reset() { category = nil; tag = nil; collection = nil }
    private var filterMenu: some View {
        Menu {
            Picker(tr("分类", "Categories"), selection: $category) {
                Text(tr("全部", "All")).tag(nil as UUID?)
                ForEach(categories) { Text(categoryName($0.name)).tag(Optional($0.id)) }
            }.pickerStyle(.menu)
            if !tags.isEmpty {
                Picker(tr("标签", "Tags"), selection: $tag) {
                    Text(tr("全部", "All")).tag(nil as UUID?)
                    ForEach(tags) { Text($0.name).tag(Optional($0.id)) }
                }.pickerStyle(.menu)
            }
            if !collections.isEmpty {
                Picker(tr("智能集合", "Smart Collections"), selection: $collection) {
                    Text(tr("全部", "All")).tag(nil as UUID?)
                    ForEach(collections) { Text($0.name).tag(Optional($0.id)) }
                }.pickerStyle(.menu)
            }
            if filtered { Button(tr("清除筛选", "Clear Filters"), action: reset) }
            if scope != 2 {
                Section(tr("排序", "Sort")) {
                    if search.isEmpty {
                        Picker(tr("排序", "Sort"), selection: $byTitle) {
                            Text(tr("最近更新", "Last Updated")).tag(false)
                            Text(tr("标题", "Title")).tag(true)
                        }.pickerStyle(.inline)
                    } else {
                        Picker(tr("排序", "Sort"), selection: $searchSort) {
                            Text(tr("相关性", "Relevance")).tag(LibrarySearchSort.relevance)
                            Text(tr("最近更新", "Last Updated")).tag(LibrarySearchSort.updated)
                            Text(tr("标题", "Title")).tag(LibrarySearchSort.title)
                        }.pickerStyle(.inline)
                    }
                }
            }
        } label: {
            Label(tr("筛选", "Filter"), systemImage: filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
    }
    @ViewBuilder private var content: some View {
        let list = results
        if prompts.isEmpty {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: "rectangle.on.rectangle.angled").font(.system(size: 56, weight: .medium)).foregroundStyle(.blue).padding(.bottom, 10).accessibilityHidden(true)
                    Text(tr("暂无提示词", "No Prompts")).font(.title2.bold())
                    #if !OFFLINE_APP && !(DEBUG && PD_SIX_DEMO)
                    Text(tr("新建一条提示词，或导入 Mac 上的 PromptDock 备份。", "Create a prompt or import a PromptDock backup from your Mac."))
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 285)
                    #endif
                    Button { create = true } label: { Label(tr("新建提示词", "New Prompt"), systemImage: "plus").fontWeight(.semibold).padding(.horizontal, 12) }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large).padding(.top, 12)
                    #if !OFFLINE_APP && !(DEBUG && PD_SIX_DEMO)
                    Button(tr("导入备份", "Import Backup")) { importer = true }.frame(minHeight: 44)
                    #endif
                }.padding(.horizontal, 24).padding(.vertical, 28).frame(maxWidth: .infinity).containerRelativeFrame(.vertical) { height, _ in max(380, height * 0.91) }
            }.scrollBounceBehavior(.basedOnSize)
        } else if list.isEmpty {
            ContentUnavailableView {
                Image(systemName: search.isEmpty ? (scope == 1 ? "star" : "tray") : "magnifyingglass")
            } description: {
                Text(emptyMessage)
            } actions: {
                if filtered || !search.isEmpty { Button(tr("清除筛选", "Clear Filters")) { reset(); query = "" } }
            }
        } else {
            List {
                #if !(DEBUG && PD_SIX_DEMO)
                if showBackupOffer {
                    AutomaticBackupOffer { cloudOpen = true }
                        .listRowInsets(EdgeInsets(top: 4, leading: 18, bottom: 2, trailing: 18))
                        .listRowSeparator(.hidden)
                        .onAppear { backups.noteOfferDisplayed() }
                }
                #endif
                ForEach(list) { prompt in
                    LibraryRow(prompt: prompt, category: categories.first { $0.name == prompt.category }, term: search, didCopy: copied == prompt.id, view: { searching = false; path.append(prompt.id) }, use: { use(prompt, fieldID: $0) })
                        .listRowInsets(EdgeInsets(top: 15, leading: 20, bottom: 15, trailing: 14))
                }
            }.listStyle(.plain).scrollDismissesKeyboard(.interactively)
        }
    }
    private var emptyMessage: String {
        if !search.isEmpty { return tr("没有匹配的提示词。试试标题、分类或正文里的词。", "No matching prompts. Try a title, category, or a word from the prompt.") }
        if filtered { return tr("没有符合筛选条件的提示词。", "No prompts match these filters.") }
        return scope == 1 ? tr("还没有收藏的提示词。", "No favorites yet.") : tr("复制过的提示词会出现在这里。", "Prompts you copy will appear here.")
    }
    private func use(_ p: Prompt, fieldID: String?) {
        guard p.modelContext != nil, !p.isDeleted else { return }
        searching = false
        if PromptTemplate(p.content).hasVariables { filling = FillRequest(id: p.id, fieldID: fieldID) }
        else { _ = copy(PromptTemplate.unescapeLiteral(p.content), id: p.id) }
    }
    private var copyNotice: String {
        #if DEBUG && PD_SIX_DEMO
        tr("演示模式：未写入剪贴板", "Demo: Clipboard unchanged")
        #else
        tr("已复制到剪贴板", "Copied to clipboard")
        #endif
    }
    private func copy(_ text: String, id: UUID) -> Bool {
        #if !(DEBUG && PD_SIX_DEMO)
        let board = UIPasteboard.general, before = UIPasteboard.general.changeCount
        board.string = text
        guard board.changeCount != before else { failed = true; return false }
        #endif
        recentIDs = ([id] + recent.filter { $0 != id }.prefix(49)).map(\.uuidString).joined(separator: ",")
        noticeTask?.cancel()
        copied = id
        UIAccessibility.post(notification: .announcement, argument: copyNotice)
        noticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.65))
            if !Task.isCancelled { withAnimation { copied = nil } }
        }
        return true
    }
}
