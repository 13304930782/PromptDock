import SwiftUI
import SwiftData

struct PromptDetail: View {
    let prompt: Prompt
    let onUse: () -> Void
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \PromptTag.name) private var tags: [PromptTag]
    @Query private var versions: [PromptVersion]
    @State private var editing = false
    @State private var deleting = false
    @State private var preview: PromptVersion?
    @State private var saveError: String?

    init(prompt: Prompt, onUse: @escaping () -> Void) {
        self.prompt = prompt
        self.onUse = onUse
        let id = prompt.id
        _versions = Query(filter: #Predicate<PromptVersion> { $0.promptID == id }, sort: \PromptVersion.createdAt, order: .reverse)
    }

    private var assignedTags: [PromptTag] { tags.filter { $0.promptIDs.contains(prompt.id) } }

    var body: some View {
        List {
            Section {
                PromptReadingView(title: prompt.title, category: prompt.category, tags: assignedTags.map(\.name), content: prompt.content)
            }
            if !versions.isEmpty {
                Section(tr("版本历史", "Version History")) {
                    ForEach(versions) { version in
                        Button { preview = version } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(version.createdAt.formatted(date: .abbreviated, time: .standard)).font(.subheadline.weight(.medium))
                                    Text(version.title).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.blue)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(tr("预览此版本", "Preview this version"))
                    }
                }
            }
            Section {
                Button(role: .destructive) { deleting = true } label: {
                    Label(tr("删除提示词", "Delete Prompt"), systemImage: "trash")
                }
                .confirmationDialog(tr("删除“\(prompt.title)”？", "Delete “\(prompt.title)”?"), isPresented: $deleting, titleVisibility: .visible) {
                    Button(tr("删除", "Delete"), role: .destructive, action: deletePrompt)
                    Button(tr("取消", "Cancel"), role: .cancel) {}
                } message: {
                    Text(tr("提示词及其所有历史版本将永久删除。", "The prompt and all its versions will be permanently deleted."))
                }
            }
        }
        .navigationTitle(tr("提示词", "Prompt"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    _ = commit { prompt.isFavorite.toggle() }
                } label: {
                    Label(prompt.isFavorite ? tr("取消收藏", "Remove from Favorites") : tr("收藏", "Add to Favorites"), systemImage: prompt.isFavorite ? "star.fill" : "star")
                }
                Button(tr("编辑", "Edit")) { editing = true }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: onUse) {
                let template = PromptTemplate(prompt.content).hasVariables
                Label(template ? tr("填写变量", "Fill Variables") : tr("复制提示词", "Copy Prompt"), systemImage: template ? "text.cursor" : "doc.on.doc")
                    .font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .padding(.horizontal).padding(.vertical, 10)
            .background(.bar)
        }
        .sheet(isPresented: $editing) { PromptEditor(prompt: prompt) }
        .sheet(item: $preview) { version in
            VersionPreview(prompt: prompt, version: version)
        }
        .alert(tr("操作失败", "Couldn’t Save Changes"), isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button(tr("好", "OK"), role: .cancel) {}
        } message: { Text(saveError ?? "") }
    }

    private func commit(_ change: () throws -> Void) -> Bool {
        do {
            try change()
            try context.save()
            return true
        } catch {
            context.rollback()
            saveError = error.localizedDescription
            return false
        }
    }

    private func deletePrompt() {
        let id = prompt.id
        let succeeded = commit {
            let definitions = try context.fetch(FetchDescriptor<TemplateVariableDefinition>(predicate: #Predicate { $0.promptID == id }))
            for definition in definitions { context.delete(definition) }
            for version in versions { context.delete(version) }
            for tag in assignedTags { tag.promptIDs.removeAll { $0 == id } }
            context.delete(prompt)
        }
        if succeeded { dismiss() }
    }
}

private struct PromptReadingView: View {
    let title: String
    let category: String
    var tags: [String] = []
    let content: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                if !category.isEmpty {
                    Label(categoryName(category), systemImage: "folder")
                }
                if !tags.isEmpty {
                    Label(tags.joined(separator: " · "), systemImage: "tag")
                }
            }
            .font(.subheadline).foregroundStyle(.secondary)
            Divider()
            Text(verbatim: content).lineSpacing(4).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
    }
}

private struct VersionPreview: View {
    let prompt: Prompt
    let version: PromptVersion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @State private var restoring = false
    @State private var restoreError: String?

    var body: some View {
        NavigationStack {
            List {
                Section(version.createdAt.formatted(date: .abbreviated, time: .standard)) {
                    PromptReadingView(title: version.title, category: version.category, content: version.content)
                }
                Button(tr("恢复此版本", "Restore This Version")) { restoring = true }
                    .confirmationDialog(tr("恢复“\(prompt.title)”？", "Restore “\(prompt.title)”?"), isPresented: $restoring, titleVisibility: .visible) {
                        Button(tr("恢复版本", "Restore Version"), action: restore)
                        Button(tr("取消", "Cancel"), role: .cancel) {}
                    } message: {
                        Text(tr("将恢复到 \(version.createdAt.formatted()) 的版本，当前内容会保留在版本历史中。", "Restore the version from \(version.createdAt.formatted())? Your current content will remain in history."))
                    }
            }
            .navigationTitle(tr("版本预览", "Version Preview"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("关闭", "Close")) { dismiss() } }
            }
            .alert(tr("无法恢复版本", "Couldn’t Restore Version"), isPresented: Binding(get: { restoreError != nil }, set: { if !$0 { restoreError = nil } })) {
                Button(tr("好", "OK"), role: .cancel) {}
            } message: { Text(restoreError ?? "") }
        }
    }

    private func restore() {
        do {
            let categories = try context.fetch(FetchDescriptor<PromptCategory>())
            let key = CategoryNameIdentity.normalized(version.category)
            if !key.isEmpty && !categories.contains(where: { CategoryNameIdentity.normalized($0.name) == key }) {
                context.insert(PromptCategory(name: version.category, sortOrder: (categories.map(\.sortOrder).max() ?? -1) + 1))
            }
            try Phase1Service.restore(version, to: prompt, in: context)
            dismiss()
        } catch {
            context.rollback()
            restoreError = error.localizedDescription
        }
    }
}
