import AppKit
import SwiftData
import SwiftUI

struct QuickSearchView: View {
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let usesNativePopoverSurface: Bool
    private let width: CGFloat
    private let maximumHeight: CGFloat

    @Query(sort: \Prompt.updatedDate, order: .reverse)
    private var prompts: [Prompt]

    let onClose: () -> Void
    let onPreferredHeightChange: (CGFloat) -> Void

    private let copyRecents = PromptCopyRecents.shared
    @State private var query = ""
    @State private var selectedPromptID: UUID?
    @State private var copiedPromptID: UUID?
    @State private var errorMessage: LocalizedStringKey?
    @State private var sections: [ResultSection] = []
    @State private var templateCopyRequest: PromptTemplateCopyRequest?
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isPrimaryFocused: Bool

    private let clipboardService = ClipboardService()

    init(
        onClose: @escaping () -> Void,
        usesNativePopoverSurface: Bool = false,
        width: CGFloat = 520,
        maximumHeight: CGFloat = 540,
        onPreferredHeightChange: @escaping (CGFloat) -> Void = { _ in }
    ) {
        self.onClose = onClose
        self.usesNativePopoverSurface = usesNativePopoverSurface
        self.width = width
        self.maximumHeight = maximumHeight
        self.onPreferredHeightChange = onPreferredHeightChange
    }

    private var promptRevision: [PromptSearchRevision] {
        prompts.map {
            PromptSearchRevision(
                id: $0.id,
                updatedDate: $0.updatedDate,
                category: $0.category,
                isFavorite: $0.isFavorite
            )
        }
    }

    private var results: [Prompt] { sections.flatMap(\.prompts) }

    private var isQueryEmpty: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isShowingCopyFeedback: Bool { copiedPromptID != nil }

    private var preferredHeight: CGFloat {
        if templateCopyRequest != nil { return maximumHeight }

        let errorHeight: CGFloat = errorMessage == nil ? 0 : 32
        let contentHeight: CGFloat
        if results.isEmpty {
            contentHeight = prompts.isEmpty || !isQueryEmpty ? 142 : 64
        } else {
            let headerHeight = sections.filter { $0.title != nil }.count * 24
            contentHeight = CGFloat(12 + results.count * 58 + headerHeight)
        }
        return min(maximumHeight, 136 + contentHeight + errorHeight)
    }

    var body: some View {
        popupContent
            .accessibilityIdentifier("quick-search")
            .padding(12)
            .frame(width: width, height: preferredHeight)
            .background {
                if reduceTransparency || contrast == .increased {
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color(nsColor: .windowBackgroundColor))
                }
            }
        .onChange(of: query) {
            errorMessage = nil
            refreshResults(resetSelection: true)
        }
        .onChange(of: promptRevision, initial: true) { refreshResults() }
        .onChange(of: copyRecents.recentIDs) { refreshResults() }
        .onChange(of: locale.identifier) { refreshResults() }
        .onChange(of: preferredHeight, initial: true) { _, height in
            onPreferredHeightChange(height)
        }
        .task(id: copiedPromptID) { @MainActor in
            guard let copiedPromptID else { return }
            do {
                try await Task.sleep(for: .milliseconds(templateCopyRequest == nil ? 650 : 850))
                guard !Task.isCancelled, self.copiedPromptID == copiedPromptID else { return }
                onClose()
            } catch {
                // Closing or replacing the host cancels this presentation's feedback.
            }
        }
    }

    @ViewBuilder
    private var popupContent: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !usesNativePopoverSurface, !reduceTransparency, contrast != .increased {
            GlassEffectContainer(spacing: 8) { popupPage }
        } else {
            popupPage
        }
        #else
        popupPage
        #endif
    }

    @ViewBuilder
    private var popupPage: some View {
        if let request = templateCopyRequest {
            PromptTemplateFillView(
                request: request,
                presentation: .compact,
                usesChinese: usesChinese,
                copyError: errorMessage,
                didCopy: isShowingCopyFeedback,
                usesNativePopoverSurface: usesNativePopoverSurface,
                onCancel: cancelTemplateCopy,
                onCopy: { renderedPrompt in
                    finishCopy(renderedPrompt, promptID: request.promptID)
                }
            )
            .id(request.id)
        } else {
            searchContent
        }
    }

    private var searchContent: some View {
        VStack(spacing: 8) {
            searchField

            Group {
                if !results.isEmpty {
                    searchResults
                } else {
                    ScrollView {
                        if prompts.isEmpty {
                            ContentUnavailableView("No Prompts", systemImage: "doc.text", description: Text("Create a prompt in your library to get started."))
                        } else if isQueryEmpty {
                            Text("Type to search your prompts.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                        } else {
                            ContentUnavailableView("No Matching Prompts", systemImage: "magnifyingglass", description: Text("Try a title, category, or a word from the prompt."))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 14))
            .clipShape(.rect(cornerRadius: 14))

            searchFooter
        }
        .background(PromptKeyboardMonitor(handleKey: handleSearchKey))
        .task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, templateCopyRequest == nil else { return }
            isSearchFocused = true
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Search Prompts", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($isSearchFocused)
                .accessibilityLabel("Search Prompts")
                .accessibilityIdentifier("quick-search-field")

            if !query.isEmpty {
                Button {
                    query = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear Search")
                .accessibilityLabel("Clear Search")
                .accessibilityIdentifier("quick-search-clear")
            }
        }
        .font(.system(size: 15))
        .disabled(isShowingCopyFeedback)
        .padding(.horizontal, 12)
        .frame(height: 52)
        .modifier(QuickSearchChrome(usesNativePopoverSurface: usesNativePopoverSurface))
    }

    private var searchFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("quick-copy-error")
            }

            HStack(spacing: 8) {
                if isShowingCopyFeedback {
                    Spacer(minLength: 0)
                } else if let selectedPrompt {
                    let hasVariables = PromptTemplate(selectedPrompt.content).hasVariables
                    Text(hasVariables ? LocalizedStringKey("↑↓ Select · ↩ Fill · Esc Close") : "↑↓ Select · ↩ Copy · Esc Close")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(hasVariables
                            ? LocalizedStringKey("Use the arrow keys to select, Return to fill variables, or Escape to close.")
                            : "Use the arrow keys to select, Return to copy, or Escape to close.")
                    Spacer(minLength: 4)
                    Button {
                        beginCopy(selectedPrompt)
                    } label: {
                        Label(hasVariables ? LocalizedStringKey("Fill Variables") : "Copy Prompt", systemImage: hasVariables ? "curlybraces" : "doc.on.doc")
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.borderedProminent)
                    .focused($isPrimaryFocused)
                    .accessibilityIdentifier("quick-search-primary")
                } else {
                    Text("Esc Close")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .modifier(QuickSearchChrome(usesNativePopoverSurface: usesNativePopoverSurface))
    }

    private var searchResults: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.prompts) { prompt in
                                Group {
                                    if copiedPromptID == prompt.id {
                                        // A static row exposes confirmation separately instead of folding it into a button's AX label.
                                        quickSearchRow(prompt)
                                            .accessibilityElement(children: .contain)
                                    } else {
                                        Button {
                                            beginCopy(prompt)
                                        } label: {
                                            quickSearchRow(prompt)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityAddTraits(selectedPromptID == prompt.id ? .isSelected : [])
                                        .accessibilityHint(PromptTemplate(prompt.content).hasVariables
                                            ? Text("Fill Variables")
                                            : Text(verbatim: ""))
                                        .accessibilityIdentifier("quick-search-result-\(prompt.id.uuidString)")
                                        .disabled(isShowingCopyFeedback)
                                    }
                                }
                                .id(prompt.id)
                            }
                        } header: {
                            if let title = section.title {
                                Text(title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .frame(height: 22)
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }
                }
                .padding(6)
            }
            .onChange(of: selectedPromptID, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private var selectedPrompt: Prompt? {
        results.first { $0.id == selectedPromptID } ?? results.first
    }

    private var usesChinese: Bool {
        locale.identifier.lowercased().hasPrefix("zh")
    }

    private func handleSearchKey(_ event: NSEvent) -> Bool {
        guard templateCopyRequest == nil, let key = PromptNavigationKey(event) else { return false }
        if isShowingCopyFeedback {
            if key == .escape, !event.isARepeat { onClose() }
            return true
        }

        switch key {
        case .escape:
            if !event.isARepeat { onClose() }
            return true
        case .enter:
            // A held Return must not activate both search and the newly shown fill form.
            guard !event.isARepeat else { return true }
            guard isSearchFocused || isPrimaryFocused || (event.window?.firstResponder as? NSTextView)?.isFieldEditor == true,
                  let selectedPrompt else { return false }
            beginCopy(selectedPrompt)
            return true
        case .up, .down:
            guard !results.isEmpty else { return false }
            isSearchFocused = true
            moveSelection(offset: key == .down ? 1 : -1)
            return true
        case .tab, .backTab:
            // Preserve native keyboard traversal in search; arrows are for result selection.
            return false
        }
    }

    private func quickSearchRow(_ prompt: Prompt) -> some View {
        HStack(spacing: 10) {
            Group {
                if prompt.isFavorite { FavoriteStar() }
                else { Image(systemName: "doc.text").foregroundStyle(.secondary) }
            }
                .frame(width: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(
                    PromptTemplate.unescapeLiteral(prompt.content).replacingOccurrences(
                        of: "\n",
                        with: " "
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 0)

            if copiedPromptID == prompt.id {
                QuickSearchCopyConfirmation()
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .contentShape(.rect)
        .padding(.horizontal, 10)
        .frame(height: 56)
        .background(
            selectedPromptID == prompt.id
                ? (colorScheme == .dark
                    ? Color(red: 41 / 255, green: 62 / 255, blue: 96 / 255)
                    : Color(red: 226 / 255, green: 236 / 255, blue: 1))
                : Color.clear,
            in: .rect(cornerRadius: 10)
        )
        .overlay {
            if selectedPromptID == prompt.id, contrast == .increased {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.blue, lineWidth: 1)
            }
        }
    }

    private func moveSelection(offset: Int) {
        guard !results.isEmpty else { return }
        let index = results.firstIndex { $0.id == selectedPromptID }
            ?? (offset > 0 ? -1 : 0)
        let nextIndex = (index + offset + results.count) % results.count
        selectedPromptID = results[nextIndex].id
    }

    private func refreshResults(resetSelection: Bool = false) {
        // Keep the row under the checkmark stable while the successful copy updates history.
        guard !isShowingCopyFeedback else { return }
        if isQueryEmpty {
            let suggestions = copyRecents.resolve(in: prompts, locale: locale)
            sections = [
                ResultSection(id: .recent, title: "Recently Copied", prompts: suggestions.recents),
                ResultSection(id: .favorite, title: "Favorites", prompts: suggestions.favorites)
            ].filter { !$0.prompts.isEmpty }
        } else {
            let matches = PromptSearchService.results(in: prompts, query: query, locale: locale, limit: 12)
            sections = [ResultSection(id: .matches, title: nil, prompts: matches)]
        }

        if !resetSelection, let selectedPromptID,
           results.contains(where: { $0.id == selectedPromptID }) {
            return
        }
        selectedPromptID = results.first?.id
    }

    private func beginCopy(_ prompt: Prompt) {
        guard !isShowingCopyFeedback else { return }
        selectedPromptID = prompt.id
        errorMessage = nil

        let request = PromptTemplateCopyRequest(prompt: prompt)
        guard request.template.hasVariables else {
            isSearchFocused = true
            _ = finishCopy(PromptTemplate.unescapeLiteral(prompt.content), promptID: prompt.id)
            return
        }

        isSearchFocused = false
        templateCopyRequest = request
    }

    private func cancelTemplateCopy() {
        if isShowingCopyFeedback {
            onClose()
            return
        }
        errorMessage = nil
        templateCopyRequest = nil
    }

    @discardableResult
    private func finishCopy(_ content: String, promptID: UUID) -> Bool {
        guard !isShowingCopyFeedback else { return false }
        guard clipboardService.copy(content, promptID: promptID) else {
            errorMessage = "Couldn’t copy to the clipboard. Try again."
            return false
        }

        errorMessage = nil
        copiedPromptID = promptID
        AccessibilityNotification.Announcement(String(localized: "Copied to clipboard", locale: locale)).post()
        return true
    }
}

private struct ResultSection: Identifiable {
    enum Kind { case recent, favorite, matches }

    let id: Kind
    let title: LocalizedStringKey?
    let prompts: [Prompt]
}

private struct PromptSearchRevision: Equatable {
    let id: UUID
    let updatedDate: Date
    let category: String
    let isFavorite: Bool
}

struct QuickSearchCopyConfirmation: View {
    var body: some View {
        Label("Copied to clipboard", systemImage: "checkmark.circle")
            .font(.callout.weight(.medium))
            .accessibilityIdentifier("quick-copied")
    }
}

// Menu popovers already supply their own system surface. Global search uses glass
// just for header/footer, with opaque list/form content and explicit accessibility fallback.
struct QuickSearchChrome: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let usesNativePopoverSurface: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 14))
        } else if usesNativePopoverSurface {
            content
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular, in: .rect(cornerRadius: 14))
            } else {
                content.background(.regularMaterial, in: .rect(cornerRadius: 14))
            }
            #else
            content.background(.regularMaterial, in: .rect(cornerRadius: 14))
            #endif
        }
    }
}
