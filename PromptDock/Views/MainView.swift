import SwiftData
import SwiftUI

struct MainView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Query(sort: \Prompt.updatedDate, order: .reverse)
    private var prompts: [Prompt]

    @Query(sort: [
        SortDescriptor(\PromptCategory.sortOrder),
        SortDescriptor(\PromptCategory.createdDate)
    ])
    private var categories: [PromptCategory]

    @AppStorage(AppLanguage.storageKey)
    private var languageRawValue = AppLanguage.system.rawValue

    @SceneStorage("library.selectedPrompt") private var lastSelection = ""
    @State private var searchRequest = 0
    @State private var columns = NavigationSplitViewVisibility.automatic
    @StateObject private var viewModel = PromptViewModel()
    @State private var editorRequest: PromptEditorRequest?
    @State private var promptPendingDeletionID: UUID?
    @State private var actionErrorMessage: String?
    @State private var copiedPromptID: UUID?
    @State private var copyFeedbackToken: UUID?
    @State private var templateCopyRequest: PromptTemplateCopyRequest?
    @State private var isCopyShortcutGuidePresented = false
    @State private var isSearchShortcutGuidePresented = false
    @State private var copyShortcutGuideToken: UUID?
    @State private var searchShortcutGuideToken: UUID?
    @State private var shortcutSuccessMessage: String?
    @State private var shortcutSuccessToken: UUID?

    @AppStorage(ShortcutLearningStorage.copyPrompt)
    private var hasLearnedCopyShortcut = false
    @AppStorage(ShortcutLearningStorage.nextSearchResult)
    private var hasLearnedNextSearchShortcut = false
    @AppStorage(ShortcutLearningStorage.previousSearchResult)
    private var hasLearnedPreviousSearchShortcut = false

    #if DEBUG && PROMPTDOCK_CLOUD_DIRECT && PD_SIX_DEMO
    private let clipboardService = ClipboardService(recents: PromptCopyRecents(defaults: PromptDockApp.demoDefaults))
    #else
    private let clipboardService = ClipboardService()
    #endif

    private var selectedLanguage: AppLanguage {
        AppLanguage(rawValue: languageRawValue) ?? .system
    }

    private var visiblePrompts: [Prompt] {
        viewModel.filteredPrompts(
            from: prompts,
            locale: selectedLanguage.locale
        )
    }

    private var visiblePromptIDs: [UUID] {
        visiblePrompts.map(\.id)
    }

    private var widgetSnapshotRevision: [WidgetSnapshotRevision] {
        prompts.map {
            WidgetSnapshotRevision(
                id: $0.id,
                updatedDate: $0.updatedDate,
                isFavorite: $0.isFavorite
            )
        }
    }

    private var promptPendingDeletion: Prompt? {
        guard let promptPendingDeletionID else { return nil }
        return prompts.first { $0.id == promptPendingDeletionID }
    }

    private var selectedPrompt: Prompt? {
        viewModel.selectedPrompt(in: prompts)
    }

    private var commandActions: PromptCommandActions {
        PromptCommandActions(
            selectedPromptTitle: selectedPrompt?.title,
            isSelectedPromptFavorite: selectedPrompt?.isFavorite ?? false,
            createPrompt: { presentEditor(for: nil) },
            copySelectedPrompt: {
                guard let selectedPrompt else { return }
                copy(selectedPrompt)
            },
            editSelectedPrompt: {
                guard let selectedPrompt else { return }
                presentEditor(for: selectedPrompt)
            },
            toggleSelectedPromptFavorite: {
                guard let selectedPrompt else { return }
                toggleFavorite(for: selectedPrompt)
            },
            deleteSelectedPrompt: {
                guard let selectedPrompt else { return }
                requestDeletion(of: selectedPrompt)
            }
        )
    }

    private var totalSearchMatchCount: Int {
        guard viewModel.hasSearchQuery else { return 0 }

        return visiblePrompts.reduce(into: 0) { count, prompt in
            count += SearchHighlighter.matchCount(
                in: prompt.title,
                query: viewModel.searchText
            )
            count += PromptSearchService.categoryMatchCount(
                in: prompt.category,
                query: viewModel.searchText
            )
            count += SearchHighlighter.matchCount(
                in: prompt.content,
                query: viewModel.searchText
            )
        }
    }

    private var searchMatchDescription: String {
        if selectedLanguage.usesChinese {
            return "\(totalSearchMatchCount) 处匹配"
        }

        let noun = totalSearchMatchCount == 1 ? "match" : "matches"
        return "\(totalSearchMatchCount) \(noun)"
    }

    private var searchResultPositionDescription: String {
        let position = viewModel.searchResultPosition(in: visiblePrompts)
        guard selectedLanguage.usesChinese else { return position }
        return position.replacingOccurrences(of: " of ", with: "/")
    }

    var body: some View {
        VStack(spacing: 0) {
            libraryNavigation
        }
        #if PROMPTDOCK_CLOUD_DIRECT
        #if !(DEBUG && PD_SIX_DEMO)
        .modifier(LibrarySyncObserver(
            paused: editorRequest != nil || templateCopyRequest != nil || promptPendingDeletionID != nil
        ))
        #endif
        .onChange(of: prompts.map(\.id)) { _, ids in
            if let id = promptPendingDeletionID, !ids.contains(id) { promptPendingDeletionID = nil }
            if let id = templateCopyRequest?.promptID, !ids.contains(id) { templateCopyRequest = nil }
        }
        #endif
        .focusedSceneValue(\.promptCommandActions, commandActions)
        .background {
            ShortcutKeyMonitor(onShortcut: handleShortcut)
                .frame(width: 0, height: 0)
        }
        .overlay(alignment: .top) {
            if let shortcutSuccessMessage {
                ShortcutSuccessBanner(message: shortcutSuccessMessage)
                    .allowsHitTesting(false)
                    .padding(.top, 12)
                    .transition(
                        reduceMotion ? .identity : .opacity
                    )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: shortcutSuccessMessage)
        .sheet(item: $editorRequest) { request in
            #if PROMPTDOCK_CLOUD_DIRECT
            let openingDraft = request.promptID.flatMap { promptID in
                prompts.first { $0.id == promptID }.map(PromptDraft.init(prompt:))
            }
            #else
            let openingDraft = request.opening?.draft
            #endif

            EditorView(
                opening: openingDraft,
                categories: categories,
                initialCategory: request.initialName,
                initialChoice: request.initialChoice
            ) { draft in
                #if PROMPTDOCK_CLOUD_DIRECT
                do {
                    let saved = try CloudEditorCommit.save(
                        promptID: request.promptID, draft: draft, using: viewModel,
                        opening: request.opening, in: modelContext
                    )
                    if request.promptID == nil {
                        viewModel.searchText = ""
                        viewModel.selectedSection = .all
                        viewModel.selectedPromptID = saved.id
                    }
                } catch CloudEditorCommit.Failure.deleted {
                    throw NSError(domain: "PromptDock.Editor", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: cloudText(
                            "这条提示词已被删除。请先复制草稿再关闭。",
                            "This prompt was deleted. Copy your draft before closing."
                        )
                    ])
                }
                #else
                if let opening = request.opening {
                    try viewModel.commitEdit(opening, draft: draft, in: modelContext)
                } else {
                    let createdPrompt = try viewModel.createPrompt(
                        from: draft,
                        in: modelContext
                    )
                    viewModel.searchText = ""
                    viewModel.selectedSection = .all
                    viewModel.selectedPromptID = createdPrompt.id
                }
                #endif
            }
        }
        .sheet(item: $templateCopyRequest) { request in
            PromptTemplateFillView(
                request: request,
                presentation: .sheet,
                usesChinese: selectedLanguage.usesChinese,
                onCancel: {
                    guard templateCopyRequest?.id == request.id else { return }
                    templateCopyRequest = nil
                },
                onCopy: { renderedPrompt in
                    copyToClipboard(
                        renderedPrompt,
                        promptID: request.promptID,
                        showsLibraryFeedback: false
                    )
                }
            )
        }
        .confirmationDialog(
            "Delete Prompt?",
            isPresented: deletionIsPresented,
            presenting: promptPendingDeletion
        ) { prompt in
            Button("Delete “\(prompt.title)”", role: .destructive) {
                #if PROMPTDOCK_CLOUD_DIRECT
                guard prompt.modelContext != nil, !prompt.isDeleted else { return }
                #endif
                delete(prompt)
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(
                "This will permanently delete “\(prompt.title)”. This action cannot be undone."
            )
        }
        .alert(
            "Unable to Complete Action",
            isPresented: actionErrorIsPresented
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionErrorMessage ?? "An unknown error occurred.")
        }
        .onAppear {
            #if !(DEBUG && PROMPTDOCK_CLOUD_DIRECT && PD_SIX_DEMO)
            ensureCategories()
            WidgetSnapshotService.refresh(from: prompts)
            #endif
            if viewModel.selectedPromptID == nil, let id = UUID(uuidString: lastSelection),
               visiblePromptIDs.contains(id) { viewModel.selectedPromptID = id }
        }
        .onChange(of: viewModel.selectedPromptID) { _, id in
            lastSelection = id?.uuidString ?? ""
            copiedPromptID = nil
            copyFeedbackToken = nil
            isCopyShortcutGuidePresented = false
        }
        .onChange(of: viewModel.selectedSection) {
            viewModel.reconcileSelection(
                in: prompts,
                locale: selectedLanguage.locale
            )
        }
        .onChange(of: viewModel.searchText) {
            if viewModel.hasSearchQuery { viewModel.reconcileSelection(in: prompts, locale: selectedLanguage.locale) }
        }
        .onChange(of: visiblePromptIDs) { _, ids in
            // Incoming data should not select a different item on the reader's behalf.
            if viewModel.selectedPromptID == nil, !viewModel.hasSearchQuery {
                if let id = UUID(uuidString: lastSelection), ids.contains(id) { viewModel.selectedPromptID = id }
                return
            }
            viewModel.reconcileSelection(
                in: prompts,
                locale: selectedLanguage.locale
            )
        }
        #if !(DEBUG && PROMPTDOCK_CLOUD_DIRECT && PD_SIX_DEMO)
        .onChange(of: widgetSnapshotRevision) {
            WidgetSnapshotService.refresh(from: prompts)
        }
        #endif
        .frame(minWidth: 820, minHeight: 520)
    }

    @ViewBuilder
    private var libraryNavigation: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(
                selection: $viewModel.selectedSection,
                categories: categories,
                onCreateCategory: createCategory,
                onMoveCategories: moveCategories,
                onRenameCategory: renameCategory,
                onDeleteCategory: deleteCategory
            )
                .navigationSplitViewColumnWidth(
                    min: 166,
                    ideal: 208,
                    max: 260
                )
        } content: {
            VStack(spacing: 0) {
                listHeader
                PromptListView(
                    section: viewModel.selectedSection,
                    prompts: visiblePrompts,
                    selection: $viewModel.selectedPromptID,
                    searchText: $viewModel.searchText,
                    onCreate: { presentEditor(for: nil) },
                    onCopy: copy,
                    onEdit: { presentEditor(for: $0) },
                    onToggleFavorite: { toggleFavorite(for: $0) },
                    onDelete: { requestDeletion(of: $0) },
                    libraryEmpty: prompts.isEmpty
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            .toolbar {
                if columns == .doubleColumn || columns == .detailOnly {
                    ToolbarItemGroup {
                        #if PROMPTDOCK_CLOUD_DIRECT
                        CloudBackupButton()
                        #endif
                        LanguageMenu(selection: $languageRawValue)
                    }
                }
            }
            .navigationSplitViewColumnWidth(
                min: 242,
                ideal: 302,
                max: 400
            )
        } detail: {
            if visiblePrompts.isEmpty {
                Color(nsColor: .textBackgroundColor).frame(minWidth: 360)
            } else {
                PromptDetailView(
                    prompt: selectedPrompt,
                    searchText: viewModel.searchText,
                    isCopied: copiedPromptID == viewModel.selectedPromptID,
                    isCopyShortcutGuidePresented: $isCopyShortcutGuidePresented,
                    hasLearnedCopyShortcut: hasLearnedCopyShortcut,
                    usesChinese: selectedLanguage.usesChinese,
                    onCopy: copy,
                    onEdit: { presentEditor(for: $0) },
                    onToggleFavorite: { toggleFavorite(for: $0) },
                    onDelete: { requestDeletion(of: $0) }
                )
            }
        }
        #if PROMPTDOCK_CLOUD_DIRECT
        .environment(\.fillPromptField, { prompt, fieldID in
            viewModel.selectedPromptID = prompt.id
            templateCopyRequest = PromptTemplateCopyRequest(prompt: prompt, initialFieldID: fieldID)
        })
        #endif
    }

    private var listHeader: some View {
        VStack(spacing: 10) {
            HStack {
                Text(viewModel.selectedSection.localizedTitle)
                    .font(.system(size: 18, weight: .semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { presentEditor(for: nil) } label: {
                    Image(systemName: "plus").frame(width: 18, height: 18)
                }
                .modifier(NewPromptControl())
                .accessibilityLabel("New Prompt")
                .accessibilityIdentifier("library.new")
                .help("New Prompt (Command-N)")
            }
            LibrarySearchField(query: $viewModel.searchText, request: searchRequest,
                               hint: selectedLanguage.text(english: "Search Prompts", chinese: "搜索提示词"))
                .frame(height: 32)
                .background {
                    Button("Search Prompts") { searchRequest += 1 }
                        .keyboardShortcut("f", modifiers: .command)
                        .frame(width: 0, height: 0).clipped().opacity(0).accessibilityHidden(true)
                }
            if viewModel.hasSearchQuery && !visiblePrompts.isEmpty {
                HStack {
                    Text("\(searchResultPositionDescription) · \(searchMatchDescription)")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    Spacer()
                    Button { viewModel.selectPreviousSearchResult(in: visiblePrompts) } label: {
                        Image(systemName: "chevron.up").frame(width: 22, height: 22).contentShape(Rectangle())
                    }.accessibilityLabel("Previous Search Result").keyboardShortcut("g", modifiers: [.command, .shift])
                    Button { viewModel.selectNextSearchResult(in: visiblePrompts) } label: {
                        Image(systemName: "chevron.down").frame(width: 22, height: 22).contentShape(Rectangle())
                    }.accessibilityLabel("Next Search Result").keyboardShortcut("g", modifiers: .command)
                    .popover(isPresented: $isSearchShortcutGuidePresented) { searchShortcutGuide }
                }.buttonStyle(.plain).disabled(visiblePrompts.isEmpty)
            }
        }
        .padding(.horizontal, 15).padding(.top, 10).padding(.bottom, 12)
    }

    private var deletionIsPresented: Binding<Bool> {
        Binding(
            get: { promptPendingDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    promptPendingDeletionID = nil
                }
            }
        )
    }

    private var actionErrorIsPresented: Binding<Bool> {
        Binding(
            get: { actionErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    actionErrorMessage = nil
                }
            }
        )
    }

    private func presentEditor(for prompt: Prompt?) {
        if let prompt, !prompts.contains(where: { $0.id == prompt.id }) {
            actionErrorMessage = selectedLanguage.text(english: "This prompt is no longer available.", chinese: "这条提示词已不存在。")
            return
        }
        let name = viewModel.preferredNewPromptCategory(from: categories)
        let choice = prompt == nil ? NewPromptCategory.initial(named: name, in: categories) : nil
        #if PROMPTDOCK_CLOUD_DIRECT
        editorRequest = PromptEditorRequest(initialName: name, initialChoice: choice,
                                            promptID: prompt?.id, opening: prompt.map { CloudEditorCommit.Snapshot($0) })
        #else
        editorRequest = PromptEditorRequest(initialName: name, initialChoice: choice, opening: prompt.map(PromptEditOpening.init))
        #endif
    }

    private func requestDeletion(of prompt: Prompt) {
        #if DEBUG && PROMPTDOCK_CLOUD_DIRECT && PD_SIX_DEMO
        actionErrorMessage = "Deletion is unavailable in the offline demo."
        #else
        promptPendingDeletionID = prompt.id
        #endif
    }

    private func ensureCategories() {
        performAction {
            try CategoryService.ensureCategories(
                for: prompts,
                in: modelContext
            )
        }
    }

    private func createCategory(
        named name: String,
        icon: CategoryIconDraft
    ) {
        performAction {
            let category = try CategoryService.createCategory(
                named: name,
                icon: icon,
                in: modelContext
            )
            viewModel.selectedSection = .category(category.name)
        }
    }

    private func moveCategories(
        from source: IndexSet,
        to destination: Int
    ) {
        performAction {
            try CategoryService.moveCategories(
                categories,
                from: source,
                to: destination,
                in: modelContext
            )
        }
    }

    private func renameCategory(
        _ category: PromptCategory,
        to name: String,
        icon: CategoryIconDraft
    ) {
        performAction {
            let previousName = try CategoryService.editableName(of: category, in: modelContext)
            let renamedName = try CategoryService.renameCategory(
                category,
                to: name,
                icon: icon,
                in: modelContext
            )

            if case .category(let selectedName) = viewModel.selectedSection,
               CategoryNameIdentity.normalized(selectedName) == CategoryNameIdentity.normalized(previousName) {
                viewModel.selectedSection = .category(renamedName)
            }
        }
    }

    private func deleteCategory(_ category: PromptCategory) {
        #if DEBUG && PROMPTDOCK_CLOUD_DIRECT && PD_SIX_DEMO
        actionErrorMessage = "Deletion is unavailable in the offline demo."
        #else
        performAction {
            let deletedName = try CategoryService.editableName(of: category, in: modelContext)
            let destinationName = try CategoryService.deleteCategory(
                category,
                in: modelContext
            )

            if case .category(let selectedName) = viewModel.selectedSection,
               CategoryNameIdentity.normalized(selectedName) == CategoryNameIdentity.normalized(deletedName) {
                viewModel.selectedSection = destinationName.map {
                    .category($0)
                } ?? .all
            }
        }
        #endif
    }

    private func toggleFavorite(for prompt: Prompt) {
        performAction {
            try viewModel.toggleFavorite(
                for: prompt,
                in: modelContext
            )
        }
    }

    private func copy(_ prompt: Prompt) {
        let template = PromptTemplate(prompt.content)
        guard !template.hasVariables else {
            templateCopyRequest = PromptTemplateCopyRequest(prompt: prompt)
            return
        }

        _ = copyToClipboard(PromptTemplate.unescapeLiteral(prompt.content), promptID: prompt.id)
    }

    @discardableResult
    private func copyToClipboard(
        _ content: String,
        promptID: UUID,
        showsLibraryFeedback: Bool = true
    ) -> Bool {
        guard clipboardService.copy(content, promptID: promptID) else {
            if showsLibraryFeedback {
                actionErrorMessage = selectedLanguage.text(english: "Couldn’t copy. Try again.", chinese: "未能复制，请重试。")
            }
            return false
        }

        // The template sheet shows its own receipt before dismissing.
        guard showsLibraryFeedback else { return true }

        let feedbackToken = UUID()
        copyFeedbackToken = feedbackToken
        copiedPromptID = promptID

        AccessibilityNotification.Announcement(selectedLanguage.text(
            english: "Copied to clipboard", chinese: "已复制到剪贴板"
        )).post()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard copyFeedbackToken == feedbackToken else { return }
            copiedPromptID = nil
            copyFeedbackToken = nil
        }

        return true
    }

    private func delete(_ prompt: Prompt) {
        performAction {
            try viewModel.deletePrompt(prompt, in: modelContext)
            promptPendingDeletionID = nil
        }
    }

    private func performAction(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            actionErrorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private var searchShortcutGuide: some View {
        let allLearned = hasLearnedNextSearchShortcut
            && hasLearnedPreviousSearchShortcut

        ShortcutGuidePopover(
            title: selectedLanguage.usesChinese
                ? "搜索结果快捷键"
                : "Search result shortcuts",
            message: allLearned
                ? (selectedLanguage.usesChinese
                    ? "做得好，两个快捷键都已掌握。"
                    : "Nice — you learned both shortcuts.")
                : (selectedLanguage.usesChinese
                    ? "使用快捷键切换，按对后会自动打勾。"
                    : "Use the shortcuts to move; correct keys check themselves off."),
            items: [
                ShortcutGuideItem(
                    shortcut: .nextSearchResult,
                    title: selectedLanguage.usesChinese
                        ? "下一条搜索结果"
                        : "Next search result",
                    keys: "⌘G",
                    isCompleted: hasLearnedNextSearchShortcut
                ),
                ShortcutGuideItem(
                    shortcut: .previousSearchResult,
                    title: selectedLanguage.usesChinese
                        ? "上一条搜索结果"
                        : "Previous search result",
                    keys: "⇧⌘G",
                    isCompleted: hasLearnedPreviousSearchShortcut
                )
            ]
        )
    }

    private func handleShortcut(_ shortcut: LearnableShortcut) {
        switch shortcut {
        case .copyPrompt:
            guard selectedPrompt != nil, !hasLearnedCopyShortcut else {
                return
            }
            hasLearnedCopyShortcut = true
            presentCopyShortcutGuide(
                autoDismissAfter: 2_200_000_000
            )
            showShortcutSuccess(
                selectedLanguage.usesChinese
                    ? "按对了！复制快捷键已掌握"
                    : "That’s it! Copy shortcut learned"
            )

        case .nextSearchResult:
            guard viewModel.hasSearchQuery,
                  !visiblePrompts.isEmpty,
                  !hasLearnedNextSearchShortcut
            else { return }
            hasLearnedNextSearchShortcut = true
            presentSearchShortcutGuide(
                autoDismissAfter: hasLearnedPreviousSearchShortcut
                    ? 2_200_000_000
                    : 6_000_000_000
            )
            showShortcutSuccess(
                selectedLanguage.usesChinese
                    ? "按对了！已切换到下一条结果"
                    : "Correct! Moved to the next result"
            )

        case .previousSearchResult:
            guard viewModel.hasSearchQuery,
                  !visiblePrompts.isEmpty,
                  !hasLearnedPreviousSearchShortcut
            else { return }
            hasLearnedPreviousSearchShortcut = true
            presentSearchShortcutGuide(
                autoDismissAfter: hasLearnedNextSearchShortcut
                    ? 2_200_000_000
                    : 6_000_000_000
            )
            showShortcutSuccess(
                selectedLanguage.usesChinese
                    ? "按对了！已切换到上一条结果"
                    : "Correct! Moved to the previous result"
            )
        }
    }

    private func showShortcutSuccess(_ message: String) {
        let token = UUID()
        shortcutSuccessToken = token
        shortcutSuccessMessage = message

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard shortcutSuccessToken == token else { return }
            shortcutSuccessMessage = nil
            shortcutSuccessToken = nil
        }
    }

    private func presentCopyShortcutGuide(
        autoDismissAfter nanoseconds: UInt64 = 6_000_000_000
    ) {
        let token = UUID()
        copyShortcutGuideToken = token
        isCopyShortcutGuidePresented = true

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard copyShortcutGuideToken == token else { return }
            isCopyShortcutGuidePresented = false
            copyShortcutGuideToken = nil
        }
    }

    private func presentSearchShortcutGuide(
        autoDismissAfter nanoseconds: UInt64 = 6_000_000_000
    ) {
        let token = UUID()
        searchShortcutGuideToken = token
        isSearchShortcutGuidePresented = true

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard searchShortcutGuideToken == token else { return }
            isSearchShortcutGuidePresented = false
            searchShortcutGuideToken = nil
        }
    }
}

private struct PromptEditorRequest: Identifiable {
    let id = UUID()
    let initialName: String
    let initialChoice: NewPromptCategory?
    #if PROMPTDOCK_CLOUD_DIRECT
    let promptID: UUID?
    let opening: CloudEditorCommit.Snapshot?
    #else
    let opening: PromptEditOpening?
    #endif
}

private struct WidgetSnapshotRevision: Hashable {
    let id: UUID
    let updatedDate: Date
    let isFavorite: Bool
}

private struct MainView_Previews: PreviewProvider {
    static var previews: some View {
        MainView()
            .modelContainer(for: Prompt.self, inMemory: true)
    }
}

private struct NewPromptControl: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
        } else {
            content.buttonStyle(.bordered).buttonBorderShape(.circle).controlSize(.large)
        }
    }
}

private struct LibrarySearchField: NSViewRepresentable {
    @Binding var query: String
    let request: Int
    let hint: String

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var query: Binding<String>
        var request: Int
        init(_ field: LibrarySearchField) {
            query = field.$query
            request = field.request
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            query.wrappedValue = field.stringValue
        }
        @objc func submit(_ field: NSSearchField) {
            query.wrappedValue = field.stringValue
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.controlSize = .large
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.query = $query
        field.placeholderString = hint
        field.setAccessibilityLabel(hint)
        if field.stringValue != query { field.stringValue = query }
        if request != context.coordinator.request {
            context.coordinator.request = request
            field.selectText(nil)
        }
    }
}
