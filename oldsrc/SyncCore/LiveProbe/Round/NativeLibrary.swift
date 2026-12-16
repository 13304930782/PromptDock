#if DEBUG && PD_ROUND
import SwiftData
import SwiftUI

#if os(iOS)
// The test target deliberately never loads PromptDockMobileApp or its preferences.
func tr(_ zh: String, _ en: String) -> String {
    Locale.current.language.languageCode?.identifier == "zh" ? zh : en
}
func categoryName(_ name: String) -> String {
    BuiltInCategoryPresentation.displayName(for: name, locale: .current)
}
private struct SampleSaveKey: EnvironmentKey {
    static let defaultValue: (@MainActor (UUID?, String, String) throws -> Void)? = nil
}
extension EnvironmentValues {
    var sampleSave: (@MainActor (UUID?, String, String) throws -> Void)? {
        get { self[SampleSaveKey.self] }
        set { self[SampleSaveKey.self] = newValue }
    }
}
#endif

struct NativeLibrary: View {
    let ready: Bool
    let onSave: (PromptValue?, String, String) throws -> Void
    @Query(sort: \Prompt.updatedDate, order: .reverse) private var prompts: [Prompt]
    @Query(sort: \PromptCategory.sortOrder) private var categories: [PromptCategory]
    @State private var editor: EditTarget?

    // A sheet owns its original text; never save a stale edit as a new prompt.
    private struct EditTarget: Identifiable {
        let id = UUID()
        let prompt: Prompt?
        let original: PromptValue?
        init(_ prompt: Prompt?) {
            self.prompt = prompt
            original = prompt.map(PromptValue.init)
        }
    }
    private enum SaveError: LocalizedError {
        case unavailable
        var errorDescription: String? {
            switch self {
            case .unavailable: "示例库尚未就绪，请保留草稿。"
            }
        }
    }
    private func save(_ target: EditTarget, title: String, body: String) throws {
        guard ready else { throw SaveError.unavailable }
        try onSave(target.original, title, body)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("示例库").font(.headline)
                Spacer()
                Button("新建提示词", systemImage: "plus") { editor = EditTarget(nil) }
                    .buttonStyle(.borderedProminent)
            }
            List(prompts, id: \.id) { prompt in
                #if os(iOS)
                LibraryRow(prompt: prompt, category: categories.first { $0.name == prompt.category },
                           term: "", didCopy: false, view: { editor = EditTarget(prompt) },
                           use: { _ in editor = EditTarget(prompt) })
                #else
                Button { editor = EditTarget(prompt) } label: {
                    PromptRowView(prompt: prompt, searchText: "").contentShape(Rectangle())
                }.buttonStyle(.plain)
                #endif
            }
            .listStyle(.plain)
            .overlay { if prompts.isEmpty { Text("暂无提示词").foregroundStyle(.secondary) } }
        }
        .disabled(!ready)
        .sheet(item: $editor) { target in
            #if os(iOS)
            PromptEditor(seed: target.prompt.map(PromptEditor.Seed.init))
                .environment(\.sampleSave, { _, title, body in try save(target, title: title, body: body) })
            #else
            EditorView(prompt: target.prompt, categories: categories) { draft in
                try save(target, title: draft.title, body: draft.content)
            }
            #endif
        }
    }
}
#endif
