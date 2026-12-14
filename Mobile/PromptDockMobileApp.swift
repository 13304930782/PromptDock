import SwiftUI
import SwiftData

private var language: AppLanguage {
    AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "") ?? .system
}
func tr(_ chinese: String, _ english: String) -> String {
    language.text(english: english, chinese: chinese)
}
func categoryName(_ name: String) -> String {
    BuiltInCategoryPresentation.displayName(for: name, locale: language.locale)
}

@main
struct PromptDockMobileApp: App {
    @AppStorage(AppLanguage.storageKey) var choice = AppLanguage.system
    #if DEBUG && PD_SIX_DEMO
    init() { UserDefaults.standard.register(defaults: [AppLanguage.storageKey: AppLanguage.simplifiedChinese.rawValue]) }
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .modelContainer(SixDemo.shared.container)
                .environment(\.locale, choice.locale)
                .task { SixDemo.shared.start() }
        }
    }
    #else
    @State private var container: ModelContainer?
    @State private var failed = false
    var body: some Scene {
        WindowGroup {
            Group {
                if let container {
                    LibraryView().modelContainer(container)
                } else if failed {
                    ContentUnavailableView {
                        Label(tr("无法打开资料库", "Unable to Open Library"), systemImage: "exclamationmark.folder")
                    } actions: {
                        Button(tr("重试", "Try Again"), action: load)
                    }
                } else { ProgressView().task { load() } }
            }.environment(\.locale, choice.locale)
        }
    }

    @MainActor private func load() {
        do {
            let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self, SmartCollection.self, TemplateVariableDefinition.self])
            let config = ModelConfiguration("PromptDock", schema: schema, cloudKitDatabase: .none)
            let store = try ModelContainer(for: schema, configurations: [config])
            let context = store.mainContext
            try CategoryService.ensureCategories(for: context.fetch(FetchDescriptor<Prompt>()), in: context)
            container = store
        } catch { failed = true }
    }
    #endif
}
