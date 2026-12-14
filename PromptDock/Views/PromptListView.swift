import SwiftUI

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

    var body: some View {
        Group {
            if prompts.isEmpty {
                ContentUnavailableView {
                    Label(
                        emptyStateTitle,
                        systemImage: emptyStateSystemImage
                    )
                } description: {
                    emptyStateDescription
                } actions: {
                    if hasSearchQuery {
                        Button("Clear Search") {
                            searchText = ""
                        }
                    } else {
                        Button("New Prompt") {
                            onCreate()
                        }
                    }
                }
            } else {
                List(prompts, selection: $selection) { prompt in
                    PromptRowView(
                        prompt: prompt,
                        searchText: searchText
                    )
                        .tag(prompt.id)
                        .onTapGesture(count: 2) {
                            onEdit(prompt)
                        }
                        .contextMenu {
                            Button {
                                onCopy(prompt)
                            } label: {
                                Label(
                                    "Copy Prompt",
                                    systemImage: "doc.on.doc"
                                )
                            }

                            Divider()

                            Button {
                                onEdit(prompt)
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }

                            Button {
                                onToggleFavorite(prompt)
                            } label: {
                                Label(
                                    prompt.isFavorite
                                        ? "Unfavorite"
                                        : "Favorite",
                                    systemImage: prompt.isFavorite
                                        ? "star.slash"
                                        : "star"
                                )
                            }

                            Divider()

                            Button(role: .destructive) {
                                onDelete(prompt)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                }
            }
        }
        .navigationTitle(Text(section.localizedTitle))
    }

    private var emptyStateTitle: LocalizedStringKey {
        guard !hasSearchQuery else { return "No Results" }
        return section == .all
            ? "No Prompts"
            : "No Prompts in This Category"
    }

    private var emptyStateSystemImage: String {
        hasSearchQuery ? "magnifyingglass" : section.systemImage
    }

    @ViewBuilder
    private var emptyStateDescription: some View {
        if hasSearchQuery {
            Text(
                "No prompts match “\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))”."
            )
        } else if section == .all {
            Text(
                "Create your first prompt to start building your AI workflow library."
            )
        } else {
            Text("Prompts in this section will appear here.")
        }
    }

    private var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
    }
}

private struct PromptRowView: View {
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    #if PROMPTDOCK_CLOUD_DIRECT
    @Environment(\.fillPromptField) private var fillPromptField
    #endif
    let prompt: Prompt
    let searchText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SearchHighlightedText(
                    text: prompt.title,
                    query: searchText
                )
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(2)

                Spacer(minLength: 8)

                if prompt.isFavorite {
                    Image(systemName: "star.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Favorite")
                }
            }

            #if PROMPTDOCK_CLOUD_DIRECT
            if PromptTemplate(prompt.content).hasVariables {
                InlinePromptText(content: prompt.content) { fillPromptField(prompt, $0) }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            } else {
                plainPreview
            }
            #else
            plainPreview
            #endif

            HStack {
                SearchHighlightedText(
                    text: BuiltInCategoryPresentation.displayName(
                        for: prompt.category,
                        locale: locale
                    ),
                    query: searchText
                )
                    .lineLimit(1)

                Spacer()

                updatedDateLabel
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        #if PROMPTDOCK_CLOUD_DIRECT
        .accessibilityElement(children: .contain)
        #else
        .accessibilityElement(children: .combine)
        #endif
    }

    private var plainPreview: some View {
        Text(prompt.content.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var updatedDateLabel: some View {
        let date = prompt.updatedDate
        var shortStyle = Date.FormatStyle(
            locale: locale, calendar: calendar, timeZone: timeZone
        ).month(.abbreviated).day()
        var localCalendar = calendar
        localCalendar.timeZone = timeZone
        if !localCalendar.isDate(date, equalTo: .now, toGranularity: .year) {
            shortStyle = shortStyle.year()
        }
        let timestamp = date.formatted(Date.FormatStyle(
            date: .abbreviated,
            time: .standard,
            locale: locale,
            calendar: calendar,
            timeZone: timeZone
        ))
        let updated = Text("Last updated: \(timestamp)")

        return Text(verbatim: date.formatted(shortStyle))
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
