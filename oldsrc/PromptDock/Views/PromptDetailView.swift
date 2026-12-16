import SwiftData
import SwiftUI

struct PromptDetailView: View {
    #if PROMPTDOCK_CLOUD_DIRECT
    @Environment(\.fillPromptField) private var fillPromptField
    #endif
    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    let prompt: Prompt?
    let searchText: String
    let isCopied: Bool
    @Binding var isCopyShortcutGuidePresented: Bool
    @State private var isHistoryPresented = false
    @State private var history: [PromptVersion] = []
    @State private var historyError: String?
    let hasLearnedCopyShortcut: Bool
    let usesChinese: Bool
    let onCopy: (Prompt) -> Void
    let onEdit: (Prompt) -> Void
    let onToggleFavorite: (Prompt) -> Void
    let onDelete: (Prompt) -> Void

    @ViewBuilder
    private func promptPreview(_ prompt: Prompt, template: PromptTemplate) -> some View {
        let plainPreview = SearchHighlightedText(text: PromptTemplate.unescapeLiteral(prompt.content), query: searchText)
            .textSelection(.enabled)
        #if PROMPTDOCK_CLOUD_DIRECT
        if template.hasVariables {
            InlinePromptText(content: prompt.content) { fillPromptField(prompt, $0) }
        } else {
            plainPreview
        }
        #else
        plainPreview
        #endif
    }

    var body: some View {
        Group {
            if let prompt {
                let template = PromptTemplate(prompt.content)
                GeometryReader { geometry in
                    let width = geometry.size.width
                    let inset: CGFloat = width >= 480 ? 36 : 22
                    VStack(spacing: 0) {
                        actionRow(for: prompt, template: template, expanded: width >= (template.hasVariables ? 440 : 400))
                            .padding(.horizontal, inset)
                        readingPane(for: prompt, template: template, inset: inset)
                    }
                }
                .navigationTitle(prompt.title)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 36))
                        .accessibilityHidden(true)
                    Text(verbatim: usesChinese ? "从列表中选择一条提示词" : "Select a prompt from the list")
                        .font(.system(size: 16, weight: .medium))
                }
                .foregroundStyle(Color.primary.opacity(0.76))
            }
        }
        .sheet(isPresented: $isHistoryPresented) {
            PromptHistoryView(prompt: prompt, versions: history) {
                isHistoryPresented = false
            }
        }
        .alert("Unable to Load History", isPresented: Binding(
            get: { historyError != nil },
            set: { if !$0 { historyError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(historyError ?? "")
        }
        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        .background {
            (colorScheme == .dark ? Color(red: 32/255, green: 33/255, blue: 37/255) : .white)
                .ignoresSafeArea()
        }
    }

    private func readingPane(for prompt: Prompt, template: PromptTemplate, inset: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                SearchHighlightedText(
                    text: prompt.title,
                    query: searchText
                )
                    .font(.system(size: 27, weight: .bold))
                    .textSelection(.enabled)

                PromptMetadataLayout(spacing: 12) {
                    Label {
                        SearchHighlightedText(
                            text: BuiltInCategoryPresentation.displayName(
                                for: prompt.category,
                                locale: locale
                            ),
                            query: searchText
                        )
                    } icon: {
                        Image(systemName: "folder")
                    }
                    Label {
                        Text(
                            prompt.updatedDate,
                            format: .dateTime
                                .year()
                                .month()
                                .day()
                                .hour()
                                .minute()
                        )
                    } icon: {
                        Image(systemName: "clock")
                    }
                    if template.hasVariables {
                        Label {
                            Text(
                                usesChinese
                                    ? "\(template.variables.count) 个变量"
                                    : "\(template.variables.count) variables"
                            )
                        } icon: {
                            Image(systemName: "curlybraces")
                        }
                        .help(
                            usesChinese
                                ? "复制前会请你填写这些变量。"
                                : "You’ll fill these variables before copying."
                        )
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.76))

                #if PROMPTDOCK_CLOUD_DIRECT
                PromptComparisonButton(promptID: prompt.id)
                #endif

                Divider()
                    .padding(.vertical, 14)

                promptPreview(prompt, template: template)
                    .font(.system(size: 16))
                    .lineSpacing(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 650, alignment: .leading)
            .padding(.horizontal, inset)
            .padding(.top, 26)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
    }

    private func actionRow(for prompt: Prompt, template: PromptTemplate, expanded: Bool) -> some View {
        let copyTitle = isCopied
            ? (usesChinese ? "已复制" : "Copied")
            : (template.hasVariables ? (usesChinese ? "填写并复制" : "Fill and Copy") : (usesChinese ? "复制" : "Copy"))
        let copyIcon = isCopied ? "checkmark" : (template.hasVariables ? "curlybraces" : "doc.on.doc")

        return HStack(spacing: 6) {
            Button { onCopy(prompt) } label: {
                Label(copyTitle, systemImage: copyIcon)
                    .labelStyle(.titleAndIcon)
                    .frame(minWidth: template.hasVariables ? 100 : 68)
                    .contentShape(Rectangle())
            }
            .detailCopyStyle()
            .tint(.blue)
            .accessibilityIdentifier("prompt-detail-copy")
            .help("Copy Prompt (Shift-Command-C)")
            .popover(
                isPresented: $isCopyShortcutGuidePresented,
                arrowEdge: .top
            ) {
                ShortcutGuidePopover(
                    title: usesChinese
                        ? "复制快捷键"
                        : "Copy shortcut",
                    message: hasLearnedCopyShortcut
                        ? (usesChinese
                            ? "按对了，快捷键已掌握。"
                            : "That’s it — shortcut learned.")
                        : (usesChinese
                            ? "试着按下这个组合键。"
                            : "Try pressing this key combination."),
                    items: [
                        ShortcutGuideItem(
                            shortcut: .copyPrompt,
                            title: usesChinese
                                ? "复制所选提示词"
                                : "Copy selected prompt",
                            keys: "⇧⌘C",
                            isCompleted: hasLearnedCopyShortcut
                        )
                    ]
                )
            }

            Button { onEdit(prompt) } label: {
                Label("Edit", systemImage: "pencil")
                    .labelStyle(.titleAndIcon)
                    .frame(minWidth: 52)
                    .contentShape(Rectangle())
            }
            .detailActionStyle()
            .accessibilityIdentifier("prompt-detail-edit")
            .help("Edit Prompt (Command-E)")

            Spacer(minLength: 0)

            if expanded {
                secondaryActions(for: prompt)
                    .labelStyle(.iconOnly)
                    .detailActionStyle()
                    .buttonBorderShape(.circle)
            } else {
                Menu {
                    secondaryActions(for: prompt)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
                .buttonBorderShape(.circle)
                .fixedSize()
                .accessibilityLabel(usesChinese ? "更多提示词操作" : "More Prompt Actions")
                .help(Text(usesChinese ? "更多提示词操作" : "More Prompt Actions"))
            }

            Divider().frame(height: 20)

            Button(role: .destructive) { onDelete(prompt) } label: {
                Label("Delete", systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .detailActionStyle()
            .buttonBorderShape(.circle)
            .accessibilityIdentifier("prompt-detail-delete")
            .accessibilityLabel(Text(usesChinese ? "删除" : "Delete"))
            .help(Text(usesChinese ? "删除" : "Delete"))
        }
        .controlSize(.large)
        .font(.system(size: 13, weight: .medium))
        .lineLimit(1)
        .padding(.top, 14)
    }

    @ViewBuilder
    private func secondaryActions(for prompt: Prompt) -> some View {
        let favoriteTitle = prompt.isFavorite
            ? (usesChinese ? "取消收藏" : "Remove from Favorites")
            : (usesChinese ? "收藏" : "Add to Favorites")
        let historyTitle = usesChinese ? "历史版本" : "Version History"

        Button { onToggleFavorite(prompt) } label: {
            Label {
                Text(favoriteTitle)
            } icon: {
                if prompt.isFavorite { FavoriteStar() }
                else { Image(systemName: "star").foregroundStyle(colorScheme == .light ? Color(white: 0.38) : Color.secondary) }
            }
        }
        .accessibilityLabel(Text(favoriteTitle))
        .accessibilityIdentifier("prompt-detail-favorite")
        .help(Text(favoriteTitle))

        Button { loadHistory(for: prompt) } label: {
            Label(historyTitle, systemImage: "clock.arrow.circlepath")
        }
        .accessibilityLabel(Text(historyTitle))
        .accessibilityIdentifier("prompt-detail-history")
        .help(Text(historyTitle))
    }

    private func loadHistory(for prompt: Prompt) {
        do {
            let promptID = prompt.id
            var descriptor = FetchDescriptor<PromptVersion>(
                predicate: #Predicate { $0.promptID == promptID },
                sortBy: [SortDescriptor(\PromptVersion.createdAt, order: .reverse)]
            )
            descriptor.fetchLimit = Phase1Service.maximumPromptVersions
            history = try modelContext.fetch(descriptor)
            isHistoryPresented = true
        } catch {
            historyError = error.localizedDescription
        }
    }
}

private extension View {
    @ViewBuilder
    func detailCopyStyle() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
        #else
        buttonStyle(.borderedProminent)
        #endif
    }

    @ViewBuilder
    func detailActionStyle() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
        #else
        buttonStyle(.bordered)
        #endif
    }
}

private struct PromptHistoryView: View {
    @Environment(\.modelContext) private var modelContext
    let prompt: Prompt?
    let versions: [PromptVersion]
    let onClose: () -> Void
    @State private var selectedVersion: PromptVersion?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Version History")
                    .font(.title2.bold())
                Spacer()
                Button("Done", action: onClose)
            }

            #if PROMPTDOCK_CLOUD_DIRECT
            if let prompt { SavedDraftButton(promptID: prompt.id) }
            #endif

            if versions.isEmpty {
                ContentUnavailableView("No Saved Versions", systemImage: "clock.arrow.circlepath", description: Text("A version appears after you save a change."))
            } else {
                List(versions, selection: Binding<UUID?>(
                    get: { selectedVersion?.id },
                    set: { id in selectedVersion = versions.first { $0.id == id } }
                )) { version in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(version.title).font(.headline)
                        Text(version.createdAt, format: .dateTime.year().month().day().hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(version.content)
                            .font(.caption)
                            .lineLimit(2)
                    }
                    .padding(12)
                    .tag(version.id)

                }
                .frame(minHeight: 260)

                if let selectedVersion {
                    GroupBox("Preview") {
                        ScrollView {
                            Text(selectedVersion.content)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .padding(12)
                        .frame(minHeight: 120)
                        .background(Color(nsColor: .textBackgroundColor))
                    }

                    HStack {
                        Text("Restores the title and text. Keeps the current category.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Restore This Version") {
                            restore(selectedVersion)
                        }
                        .detailCopyStyle()
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 560, height: versions.isEmpty ? 360 : 560)
        .alert("Unable to Restore", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func restore(_ version: PromptVersion) {
        guard let prompt else { return }
        do {
            try Phase1Service.restore(version, to: prompt, in: modelContext)
            onClose()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct PromptDetailView_Previews: PreviewProvider {
    static var previews: some View {
        PromptDetailView(
            prompt: Prompt(
                title: "Explain SwiftData",
                category: "Coding",
                content: "Explain SwiftData with a practical example."
            ),
            searchText: "SwiftData",
            isCopied: false,
            isCopyShortcutGuidePresented: .constant(false),
            hasLearnedCopyShortcut: false,
            usesChinese: false,
            onCopy: { _ in },
            onEdit: { _ in },
            onToggleFavorite: { _ in },
            onDelete: { _ in }
        )
        .frame(width: 520, height: 500)
    }
}

// Measures the actual detail column, allowing translated metadata to wrap.
private struct PromptMetadataLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? 720).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(subviews, width: bounds.width)
        for (index, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + result.points[index].x,
                                   y: bounds.minY + result.points[index].y),
                       proposal: ProposedViewSize(width: min(view.sizeThatFits(.unspecified).width, bounds.width), height: nil))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let naturalWidth = min(view.sizeThatFits(.unspecified).width, width)
            let size = view.sizeThatFits(ProposedViewSize(width: naturalWidth, height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: width, height: y + rowHeight), points)
    }
}
