import SwiftUI

struct FavoriteStar: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var fill: Color {
        if scheme == .dark {
            return contrast == .increased ? Color(red: 1, green: 223/255, blue: 101/255)
                : Color(red: 1, green: 208/255, blue: 54/255)
        }
        return contrast == .increased ? Color(red: 133/255, green: 92/255, blue: 0)
            : Color(red: 165/255, green: 116/255, blue: 0)
    }

    var body: some View {
        Image(systemName: "star.fill")
            .foregroundStyle(fill)
    }
}

struct PromptListView: View {
    let section: PromptSection
    let prompts: [Prompt]
    @Binding var selection: UUID?
    @Binding var searchText: String
    let onCreate: () -> Void
    let onCopy: (Prompt) -> Void
    let onEdit: (Prompt) -> Void
    let onToggleFavorite: (Prompt) -> Void
    let onDelete: (Prompt) -> Void

    var libraryEmpty = false
    @Environment(\.locale) private var locale
    @Environment(\.controlActiveState) private var activeState
    @FocusState private var focused: Bool

    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }
    private var hasSearchQuery: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var emptyTitle: String {
        if hasSearchQuery { return chinese ? "没有匹配的提示词" : "No Matching Prompts" }
        if libraryEmpty || section == .all { return chinese ? "还没有提示词" : "No Prompts Yet" }
        if section == .favorites { return chinese ? "还没有收藏的提示词" : "No Favorites Yet" }
        return chinese ? "这个分类里还没有提示词" : "No Prompts in This Category"
    }

    var body: some View {
        if prompts.isEmpty {
            VStack(spacing: 14) {
                Text(verbatim: emptyTitle).foregroundStyle(Color.primary.opacity(0.76))
                if hasSearchQuery { Button("Clear Search") { searchText = "" } }
                else { Button("New Prompt", action: onCreate) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(prompts, id: \.id) { prompt in
                            row(prompt).id(prompt.id)
                        }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 10)
                }
                .focusable()
                .focused($focused)
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.return) {
                    guard let prompt = prompts.first(where: { $0.id == selection }) else { return .ignored }
                    onEdit(prompt); return .handled
                }
                .onChange(of: selection, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: prompts.first?.id) { _, id in
                    if let id, selection == id { proxy.scrollTo(id, anchor: .top) }
                }
            }
        }
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard !prompts.isEmpty else { return .ignored }
        let index = prompts.firstIndex { $0.id == selection }.map { $0 + offset } ?? 0
        selection = prompts[min(prompts.count - 1, max(0, index))].id
        return .handled
    }

    private func row(_ prompt: Prompt) -> some View {
        let selected = selection == prompt.id
        let active = activeState != .inactive
        let accent = active ? Color.blue : Color.secondary
        let rowFocused = active && focused && (selected || (selection == nil && prompts.first?.id == prompt.id))
        return PromptRowView(prompt: prompt, searchText: searchText, showCategory: section == .all || section == .favorites)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? accent.opacity(rowFocused ? 0.20 : 0.12) : Color.clear, in: .rect(cornerRadius: 11))
            .overlay(alignment: .leading) {
                if selected || rowFocused {
                    Capsule().fill(rowFocused ? Color(nsColor: .keyboardFocusIndicatorColor) : accent)
                        .frame(width: 3).padding(.vertical, 14).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if !selected && prompts.last?.id != prompt.id {
                    Divider().padding(.horizontal, 14).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selection = prompt.id; focused = true }
            .simultaneousGesture(TapGesture(count: 2).onEnded { selection = prompt.id; onEdit(prompt) })
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { selection = prompt.id }
            .contextMenu {
                Button { onCopy(prompt) } label: { Label("Copy Prompt", systemImage: "doc.on.doc") }
                Button { onEdit(prompt) } label: { Label("Edit", systemImage: "pencil") }
                Button { onToggleFavorite(prompt) } label: {
                    Label(prompt.isFavorite ? "Unfavorite" : "Favorite", systemImage: prompt.isFavorite ? "star.slash" : "star")
                }
                Divider()
                Button(role: .destructive) { onDelete(prompt) } label: { Label("Delete", systemImage: "trash") }
            }
    }
}

struct PromptRowView: View {
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    #if PROMPTDOCK_CLOUD_DIRECT
    @Environment(\.fillPromptField) private var fillPromptField
    #endif
    let prompt: Prompt
    let searchText: String
    let showCategory: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                SearchHighlightedText(text: prompt.title, query: searchText)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if prompt.isFavorite {
                    FavoriteStar()
                        .accessibilityLabel("Favorite")
                }
                updatedDateLabel
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Color.primary.opacity(0.76))
            }

            Group {
                #if PROMPTDOCK_CLOUD_DIRECT
                if PromptTemplate(prompt.content).hasVariables {
                    InlinePromptText(content: prompt.content) { fillPromptField(prompt, $0) }
                } else {
                    plainPreview
                }
                #else
                plainPreview
                #endif
            }
            .font(.system(size: 13))
            .foregroundStyle(Color.primary.opacity(0.76))
            .lineLimit(1)
            .padding(.top, 4)

            if showCategory {
                HStack(spacing: 5) {
                    Image(systemName: "folder").accessibilityHidden(true)
                    SearchHighlightedText(
                        text: BuiltInCategoryPresentation.displayName(for: prompt.category, locale: locale),
                        query: searchText
                    )
                    .lineLimit(1)
                }
                .font(.system(size: 12))
                .foregroundStyle(Color.primary.opacity(0.76))
                .padding(.top, 6)
            }
        }
        .padding(.vertical, 10)
        .fixedSize(horizontal: false, vertical: true)
        #if PROMPTDOCK_CLOUD_DIRECT
        .accessibilityElement(children: .contain)
        #else
        .accessibilityElement(children: .combine)
        #endif
    }

    private var plainPreview: some View {
        Text(PromptTemplate.unescapeLiteral(prompt.content).split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    private var updatedDateLabel: some View {
        let date = prompt.updatedDate
        var localCalendar = calendar
        localCalendar.timeZone = timeZone
        let style = Date.FormatStyle(locale: locale, calendar: localCalendar, timeZone: timeZone)
        let shortDate: String
        if localCalendar.isDateInToday(date) {
            shortDate = date.formatted(style.hour().minute())
        } else if localCalendar.isDateInYesterday(date) {
            shortDate = locale.language.languageCode?.identifier == "zh" ? "昨天" : "Yesterday"
        } else if localCalendar.isDate(date, equalTo: .now, toGranularity: .year) {
            shortDate = date.formatted(style.month(.abbreviated).day())
        } else {
            shortDate = date.formatted(style.year(.twoDigits).month(.defaultDigits).day())
        }
        let timestamp = date.formatted(Date.FormatStyle(
            date: .abbreviated,
            time: .standard,
            locale: locale,
            calendar: calendar,
            timeZone: timeZone
        ))
        let updated = Text("Last updated: \(timestamp)")

        return Text(verbatim: shortDate)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help(updated)
            .accessibilityLabel(updated)
    }
}

private struct PromptListView_Previews: PreviewProvider {
    static var previews: some View {
        PromptListView(
            section: .all,
            prompts: [
                Prompt(
                    title: "Explain SwiftData",
                    category: "Coding",
                    content: "Explain SwiftData with a practical example.",
                    isFavorite: true
                )
            ],
            selection: .constant(nil),
            searchText: .constant(""),
            onCreate: {},
            onCopy: { _ in },
            onEdit: { _ in },
            onToggleFavorite: { _ in },
            onDelete: { _ in }
        )
        .frame(width: 320, height: 500)
    }
}
