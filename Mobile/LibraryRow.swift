import SwiftUI

struct LibraryRow: View {
    let prompt: Prompt
    let category: PromptCategory?
    let term: String
    let didCopy: Bool
    let view: () -> Void
    let use: (String?) -> Void

    private func highlight(_ value: String) -> Text {
        guard !term.isEmpty else { return Text(verbatim: value) }
        var highlighted = AttributedString(value)
        var start = highlighted.startIndex
        while start < highlighted.endIndex, let range = highlighted[start...].range(of: term, options: [.caseInsensitive, .diacriticInsensitive]), range.upperBound > start {
            highlighted[range].backgroundColor = .yellow.opacity(0.38)
            start = range.upperBound
        }
        return Text(highlighted)
    }
    private var preview: String {
        let text = prompt.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]), text.distance(from: text.startIndex, to: range.lowerBound) > 24 else { return String(text.prefix(190)) }
        return "…" + text[text.index(range.lowerBound, offsetBy: -12)...].prefix(180)
    }
    private var heading: some View {
        HStack(spacing: 5) {
            if prompt.isFavorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange) }
            highlight(prompt.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
        }
    }
    private var folder: some View {
        HStack(spacing: 5) {
            if let data = category?.iconImageData, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().frame(width: 15, height: 15).clipShape(RoundedRectangle(cornerRadius: 4))
            } else if let emoji = category?.iconEmoji { Text(emoji) }
            else { Image(systemName: category?.systemImage ?? "folder") }
            highlight(categoryName(prompt.category)).lineLimit(1)
        }.font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.top, 2)
    }
    private func detailButton<Content: View>(@ViewBuilder label: () -> Content) -> some View {
        Button(action: view) {
            label().frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(tr("查看“\(prompt.title)”", "View “\(prompt.title)”"))
    }
    var body: some View {
        let fill = PromptTemplate(prompt.content).hasVariables
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                if fill && (term.isEmpty || PromptTemplate(preview).hasVariables) {
                    detailButton { heading }
                    let snippet = term.isEmpty ? prompt.content.trimmingCharacters(in: .whitespacesAndNewlines) : preview
                    InlinePromptText(content: snippet) { use($0) }
                        .font(.subheadline).lineLimit(2).foregroundStyle(.secondary)
                    detailButton { folder }
                } else {
                    detailButton {
                        VStack(alignment: .leading, spacing: 6) {
                            heading
                            highlight(PromptTemplate.unescapeLiteral(preview)).font(.subheadline).lineLimit(2).foregroundStyle(.secondary)
                            folder
                        }
                    }
                }
            }.multilineTextAlignment(.leading)
            #if !PD_ROUND
            Button { use(nil) } label: {
                Group {
                    if didCopy { Image(systemName: "checkmark.circle").font(.title2) }
                    else { Text(fill ? tr("填写", "Fill") : tr("复制", "Copy")).font(.subheadline.weight(.semibold)) }
                }.padding(.horizontal, 12).frame(minWidth: 60, minHeight: 36).background(.blue.opacity(0.10), in: Capsule()).frame(minHeight: 48).contentShape(Rectangle())
            }.buttonStyle(.borderless).accessibilityLabel(fill ? tr("填写“\(prompt.title)”的变量", "Fill variables for “\(prompt.title)”") : tr("复制“\(prompt.title)”", "Copy “\(prompt.title)”"))
            #endif
        }
    }
}

#if !PD_ROUND
struct LibrarySettings: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppLanguage.storageKey) private var choice = AppLanguage.system
    var body: some View {
        #if REVIEW_LIVE
        LiveEntry()
        #else
        NavigationStack {
            Form {
                #if !(DEBUG && PD_SIX_DEMO)
                CloudBackupSettings()
                #endif
                Section {
                    NavigationLink { OrganizationView() } label: { Label(tr("整理资料库", "Organize Library"), systemImage: "folder") }
                    #if !OFFLINE_APP && !(DEBUG && PD_SIX_DEMO)
                    NavigationLink { LibraryBackupView() } label: { Label(tr("本地备份", "Local Backup"), systemImage: "arrow.up.arrow.down.circle") }
                    #endif
                }
                #if !(DEBUG && PD_SIX_DEMO)
                #if !PD_MAIN_LAB
                FeedbackSection()
                #endif
                CloudControls()
                #endif
                Picker(tr("界面语言", "App Language"), selection: $choice) {
                    ForEach(AppLanguage.allCases) { lang in Text(lang.title).tag(lang) }
                }
            }.navigationTitle(tr("设置", "Settings")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("完成", "Done")) { dismiss() } } }
        }
        #endif
    }
}
#endif
