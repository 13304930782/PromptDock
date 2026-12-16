import ImageIO
#if !OFFLINE_APP
import PhotosUI
#endif
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

private struct OrganizationError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum CategoryImageProcessor {
    static let maximumSourceByteCount = 20 * 1024 * 1024

    static func process(_ data: Data) throws -> Data {
        guard data.count <= maximumSourceByteCount else {
            throw BoundedFileReaderError.fileTooLarge(maximumByteCount: maximumSourceByteCount)
        }
        let invalid = CocoaError(.fileReadCorruptFile)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(width), (1...16384).contains(height),
              width * height <= 100_000_000 else { throw invalid }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(1024, 128 * max(width, height) / min(width, height))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let bitmap = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw invalid }
        let scale = 128 / CGFloat(min(image.width, image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: (128 - size.width) / 2, y: (128 - size.height) / 2,
                                      width: size.width, height: size.height))
        let output = NSMutableData()
        guard let result = bitmap.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { throw invalid }
        CGImageDestinationAddImage(destination, result, nil)
        guard CGImageDestinationFinalize(destination) else { throw invalid }
        return output as Data
    }
}

private extension PromptTagColor {
    var swatch: Color {
        switch self {
        case .gray: .gray
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        }
    }

    var title: String {
        switch self {
        case .gray: tr("灰色", "Gray")
        case .red: tr("红色", "Red")
        case .orange: tr("橙色", "Orange")
        case .yellow: tr("黄色", "Yellow")
        case .green: tr("绿色", "Green")
        case .blue: tr("蓝色", "Blue")
        case .purple: tr("紫色", "Purple")
        }
    }
}

// Navigation and list animations retain value snapshots, never a deleted SwiftData object.
private struct OrganizationDraft: Identifiable {
    enum Kind { case category, tag, collection }
    let kind: Kind
    let id: UUID
    let isNew: Bool
    var name = ""
    var builtIn = false
    var symbol = "folder"
    var iconKind = CategoryIconKind.emoji
    var emoji = "📁"
    var imageData: Data?
    var color = PromptTagColor.gray
    var query = ""
    var category = ""
    var tagIDs = Set<UUID>()
    var favorites = false
    var days = ""
    var matchAll = true

    init(_ kind: Kind, id: UUID? = nil) {
        self.kind = kind
        self.id = id ?? UUID()
        isNew = id == nil
    }

    init(_ item: PromptCategory) {
        self.init(.category, id: item.id)
        name = item.name
        builtIn = item.isBuiltIn
        symbol = item.systemImage
        iconKind = item.iconKind
        emoji = item.iconEmoji ?? "📁"
        imageData = item.iconImageData
    }

    init(_ item: PromptTag) {
        self.init(.tag, id: item.id)
        name = item.name
        color = item.color
    }

    init(_ item: SmartCollection) {
        self.init(.collection, id: item.id)
        name = item.name
        query = item.query
        category = item.category ?? ""
        tagIDs = Set(item.tagIDs)
        favorites = item.favoriteOnly
        days = item.updatedWithinDays.map { String($0) } ?? ""
        matchAll = item.matchAll
    }

    var title: String {
        switch kind {
        case .category: isNew ? tr("新建分类", "New Category") : tr("编辑分类", "Edit Category")
        case .tag: isNew ? tr("新建标签", "New Tag") : tr("编辑标签", "Edit Tag")
        case .collection: isNew ? tr("新建智能集合", "New Smart Collection") : tr("编辑智能集合", "Edit Smart Collection")
        }
    }

    @ViewBuilder var icon: some View {
        switch kind {
        case .category:
            if iconKind == .localImage, let imageData, let image = UIImage(data: imageData) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 28, height: 28)
                    .clipShape(.rect(cornerRadius: 6))
            } else if iconKind == .emoji {
                Text(emoji)
            } else {
                Image(systemName: symbol)
            }
        case .tag: Image(systemName: "tag.fill").foregroundStyle(color.swatch)
        case .collection: Image(systemName: "folder.badge.gearshape")
        }
    }

    func rule() -> SmartCollection {
        SmartCollection(id: id, name: CategoryNameIdentity.trimmed(name), query: query,
                        category: category.isEmpty ? nil : category, tagIDs: Array(tagIDs),
                        favoriteOnly: favorites, updatedWithinDays: Int(days), matchAll: matchAll)
    }
}

private let categoryOrder = [SortDescriptor(\PromptCategory.sortOrder), SortDescriptor(\PromptCategory.createdDate)]

@MainActor
struct OrganizationView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: categoryOrder) private var categories: [PromptCategory]
    @Query(sort: \PromptTag.name) private var tags: [PromptTag]
    @Query(sort: \SmartCollection.name) private var collections: [SmartCollection]
    @State private var failure: String?

    var body: some View {
        let rows = categories.filter { $0.modelContext != nil && !$0.isDeleted }.map(OrganizationDraft.init)
        List {
            Section {
                ForEach(rows) { item in
                    if item.builtIn {
                        LabeledContent {
                            Text(tr("内置", "Built-in")).font(.caption)
                        } label: { row(item) }
                    } else {
                        link(item)
                    }
                }
                .onMove { source, destination in
                    do {
                        let live = try context.fetch(FetchDescriptor<PromptCategory>(sortBy: categoryOrder))
                        guard live.map(\.id) == rows.map(\.id), source.allSatisfy(live.indices.contains),
                              (0...live.count).contains(destination) else { throw staleItem() }
                        try CategoryService.moveCategories(live, from: source, to: destination, in: context)
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                link(OrganizationDraft(.category))
            } header: { Text(tr("分类", "Categories")) }
            Section(tr("标签", "Tags")) {
                ForEach(tags.filter { $0.modelContext != nil && !$0.isDeleted }.map(OrganizationDraft.init)) { link($0) }
                link(OrganizationDraft(.tag))
            }
            Section(tr("智能集合", "Smart Collections")) {
                ForEach(collections.filter { $0.modelContext != nil && !$0.isDeleted }.map(OrganizationDraft.init)) { link($0) }
                link(OrganizationDraft(.collection))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(tr("整理资料库", "Organize Library"))
        .toolbar { EditButton() }
        .alert(tr("排序失败", "Couldn’t Reorder"), isPresented: .constant(failure != nil)) {
            Button(tr("好", "OK")) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func link(_ item: OrganizationDraft) -> some View {
        NavigationLink {
            OrganizationEditor(original: item)
        } label: {
            if item.isNew {
                Label(item.title, systemImage: "plus").foregroundStyle(.tint)
            } else { row(item) }
        }
    }

    private func row(_ item: OrganizationDraft) -> some View {
        Label {
            Text(item.kind == .category ? categoryName(item.name) : item.name)
        } icon: { item.icon.accessibilityHidden(true) }
        .accessibilityValue(item.kind == .tag ? item.color.title : "")
    }
}

private func staleItem() -> OrganizationError {
    OrganizationError(tr("资料库已更改，请返回后重试。", "The library changed. Go back and try again."))
}

@MainActor
private struct OrganizationEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: categoryOrder) private var categories: [PromptCategory]
    @Query(sort: \PromptTag.name) private var tags: [PromptTag]
    @State private var draft: OrganizationDraft
    #if !OFFLINE_APP
    @State private var photo: PhotosPickerItem?
    #endif
    @State private var confirming = false
    @State private var failure: String?
    private let original: OrganizationDraft

    init(original: OrganizationDraft) {
        self.original = original
        _draft = State(initialValue: original)
    }

    var body: some View {
        Form {
            Section {
                TextField(tr("名称", "Name"), text: $draft.name)
            }
            switch draft.kind {
            case .category: iconFields
            case .tag:
                Picker(tr("颜色", "Color"), selection: $draft.color) {
                    ForEach(PromptTagColor.allCases) { color in
                        Label { Text(color.title) } icon: {
                            Image(systemName: "circle.fill").foregroundStyle(color.swatch)
                        }.tag(color)
                    }
                }.pickerStyle(.inline)
            case .collection: rules
            }
            if !draft.isNew {
                Section {
                    Button(tr("删除", "Delete"), role: .destructive) { confirming = true }
                }
            }
        }
        .navigationTitle(draft.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(tr("保存", "Save")) { commit(delete: false) }
                    #if OFFLINE_APP
                    .disabled(CategoryNameIdentity.trimmed(draft.name).isEmpty)
                    #else
                    .disabled(CategoryNameIdentity.trimmed(draft.name).isEmpty || photo != nil)
                    #endif
            }
        }
        .alert(tr("删除“\(original.name)”？", "Delete “\(original.name)”?"), isPresented: $confirming) {
            Button(tr("删除", "Delete"), role: .destructive) { commit(delete: true) }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: { Text(deleteMessage) }
        .alert(tr("操作失败", "Couldn’t Complete Action"), isPresented: .constant(failure != nil)) {
            Button(tr("好", "OK")) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var deleteMessage: String {
        switch draft.kind {
        case .category:
            let next = categories.first { $0.modelContext != nil && !$0.isDeleted && $0.id != draft.id }
            let name = categoryName(next?.name ?? "Uncategorized")
            return tr("提示词将移至“\(name)”。如有智能集合使用此分类，请先修改其筛选条件。", "Prompts will move to “\(name)”. If any smart collections use this category, change their filters first.")
        case .tag: return tr("将从提示词移除此标签。若有智能集合使用它，请先调整筛选条件。", "This removes the tag from prompts. Change any smart collection filters that use it first.")
        case .collection: return tr("不会删除提示词。", "Your prompts will be kept.")
        }
    }

    private var iconFields: some View {
        Section(tr("图标", "Icon")) {
            Picker(tr("类型", "Type"), selection: $draft.iconKind) {
                Text(tr("符号", "Symbol")).tag(CategoryIconKind.sfSymbol)
                Text(tr("表情", "Emoji")).tag(CategoryIconKind.emoji)
                #if OFFLINE_APP
                if draft.imageData != nil { Text(tr("照片", "Photo")).tag(CategoryIconKind.localImage) }
                #else
                Text(tr("照片", "Photo")).tag(CategoryIconKind.localImage)
                #endif
            }.pickerStyle(.segmented)
            HStack {
                draft.icon.accessibilityHidden(true)
                switch draft.iconKind {
                case .sfSymbol: Text(tr("默认图标", "Default Icon"))
                case .emoji:
                    TextField(tr("输入一个表情", "Enter one emoji"), text: $draft.emoji)
                case .localImage:
                    #if OFFLINE_APP
                    Text(tr("照片", "Photo"))
                    #else
                    PhotosPicker(selection: $photo, matching: .images) {
                        Text(tr("选择照片", "Choose Photo"))
                    }
                    #if DEBUG && PD_SIX_DEMO
                    .disabled(true)
                    #endif
                    if photo != nil { ProgressView() }
                    #endif
                }
            }
        }
        #if !OFFLINE_APP
        .task(id: photo) {
            guard let selected = photo else { return }
            defer { if photo == selected { photo = nil } }
            do {
                guard let data = try await selected.loadTransferable(type: Data.self) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let png = try await Task.detached(priority: .userInitiated) {
                    try CategoryImageProcessor.process(data)
                }.value
                try Task.checkCancellation()
                if photo == selected { draft.imageData = png }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        #endif
    }

    @ViewBuilder private var rules: some View {
        let choices = categories.filter { $0.modelContext != nil && !$0.isDeleted }.map(OrganizationDraft.init)
        let labels = tags.filter { $0.modelContext != nil && !$0.isDeleted }.map(OrganizationDraft.init)
        Section(tr("规则", "Rules")) {
            Picker(tr("匹配", "Match"), selection: $draft.matchAll) {
                Text(tr("全部规则", "All Rules")).tag(true)
                Text(tr("任一规则", "Any Rule")).tag(false)
            }
            TextField(tr("包含文字", "Contains Text"), text: $draft.query)
            Picker(tr("分类", "Category"), selection: $draft.category) {
                Text(tr("不限", "Any")).tag("")
                ForEach(choices) { Text(categoryName($0.name)).tag($0.name) }
            }
            Toggle(tr("已收藏", "Favorites"), isOn: $draft.favorites)
            LabeledContent(tr("最近更新（天）", "Updated Within (Days)")) {
                TextField(tr("不限", "Any"), text: $draft.days)
                    .keyboardType(.numberPad).multilineTextAlignment(.trailing)
            }
        }
        if !labels.isEmpty {
            Section(tr("标签", "Tags")) {
                ForEach(labels) { tag in
                    Toggle(tag.name, isOn: Binding(get: { draft.tagIDs.contains(tag.id) }, set: { on in
                        if on { draft.tagIDs.insert(tag.id) } else { draft.tagIDs.remove(tag.id) }
                    }))
                }
            }
        }
        RulePreview(draft: draft)
    }

    private func commit(delete: Bool) {
        guard !context.hasChanges else {
            failure = CategoryValidationError.pendingChanges.localizedDescription
            return
        }
        do {
            let name = CategoryNameIdentity.trimmed(draft.name)
            switch draft.kind {
            case .category: try commitCategory(name, delete: delete)
            case .tag:
                let all = try context.fetch(FetchDescriptor<PromptTag>())
                let tag = all.first { $0.id == draft.id }
                guard draft.isNew || tag?.name == original.name else { throw staleItem() }
                if delete, let tag {
                    if let problem = tag.deleteIfUnused(in: context) { throw OrganizationError(problem) }
                    dismiss()
                    return
                } else {
                    try checkName(name, others: all.filter { $0.id != draft.id }.map(\.name))
                    let target = tag ?? PromptTag(id: draft.id, name: name)
                    if tag == nil { context.insert(target) }
                    target.name = name
                    target.color = draft.color
                }
                try context.save()
            case .collection:
                let collections = try context.fetch(FetchDescriptor<SmartCollection>())
                let existing = collections.first { $0.id == draft.id }
                guard draft.isNew || existing?.name == original.name else { throw staleItem() }
                if delete, let existing {
                    context.delete(existing)
                } else {
                    try checkName(name, others: collections.filter { $0.id != draft.id }.map(\.name))
                    guard draft.days.isEmpty || (Int(draft.days) ?? 0) > 0 else {
                        throw OrganizationError(tr("请输入正整数天数。", "Enter a positive whole number of days."))
                    }
                    let liveTags = try context.fetch(FetchDescriptor<PromptTag>())
                    let liveCategories = try context.fetch(FetchDescriptor<PromptCategory>())
                    guard draft.tagIDs.isSubset(of: Set(liveTags.map(\.id))),
                          draft.category.isEmpty || liveCategories.contains(where: { $0.name == draft.category })
                    else { throw staleItem() }
                    let rule = draft.rule()
                    if let existing {
                        existing.name = name
                        existing.query = rule.query
                        existing.category = rule.category
                        existing.tagIDs = rule.tagIDs
                        existing.favoriteOnly = rule.favoriteOnly
                        existing.updatedWithinDays = rule.updatedWithinDays
                        existing.matchAll = rule.matchAll
                    } else { context.insert(rule) }
                }
                try context.save()
            }
            dismiss()
        } catch {
            if context.hasChanges { context.rollback() }
            failure = error.localizedDescription
        }
    }

    private func checkName(_ name: String, others: [String]) throws {
        if others.contains(where: { CategoryNameIdentity.normalized($0) == CategoryNameIdentity.normalized(name) }) {
            throw OrganizationError(tr("名称已被使用。", "This name is already in use."))
        }
    }

    private func commitCategory(_ name: String, delete: Bool) throws {
        let emoji = CategoryNameIdentity.trimmed(draft.emoji)
        if !delete && draft.iconKind == .emoji && emoji.count != 1 {
            throw OrganizationError(tr("请输入一个表情或字符。", "Enter one emoji or character."))
        }
        if !delete && draft.iconKind == .localImage && draft.imageData == nil {
            throw OrganizationError(tr("请选择一张照片。", "Choose a photo first."))
        }
        let icon = CategoryIconDraft(kind: draft.iconKind, emoji: draft.iconKind == .emoji ? emoji : nil,
                                     imageData: draft.iconKind == .localImage ? draft.imageData : nil)
        if draft.isNew {
            try CategoryService.createCategory(named: name, icon: icon, in: context)
            return
        }
        let all = try context.fetch(FetchDescriptor<PromptCategory>(sortBy: categoryOrder))
        guard let item = all.first(where: { $0.id == draft.id }), item.name == original.name else { throw staleItem() }
        if delete {
            try CategoryService.deleteCategory(item, in: context)
        } else {
            try CategoryService.renameCategory(item, to: name, icon: icon, in: context)
        }
    }
}

@MainActor
private struct RulePreview: View {
    let draft: OrganizationDraft
    @Query private var prompts: [Prompt]
    @Query private var tags: [PromptTag]

    var body: some View {
        let rule = draft.rule()
        let liveTags = tags.filter { $0.modelContext != nil && !$0.isDeleted }
        let count = prompts.lazy.filter {
            $0.modelContext != nil && !$0.isDeleted && Phase1Service.matches($0, collection: rule, tags: liveTags)
        }.count
        LabeledContent(tr("匹配的提示词", "Matching Prompts"), value: count.formatted())
    }
}
