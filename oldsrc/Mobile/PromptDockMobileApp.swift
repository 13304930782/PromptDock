import SwiftUI
import SwiftData
import UIKit

private var language: AppLanguage {
    AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "") ?? .system
}
func tr(_ chinese: String, _ english: String) -> String {
    language.text(english: english, chinese: chinese)
}
func categoryName(_ name: String) -> String {
    BuiltInCategoryPresentation.displayName(for: name, locale: language.locale)
}

enum MobileLibraryStore {
    // Keep the original unversioned store so SwiftData infers the additive migration.
    static func open(storeURL: URL? = nil) throws -> ModelContainer {
        #if OFFLINE_APP
        Audit.hit("actual.open")
        #endif
        let schema = Schema([Prompt.self, PromptCategory.self, PromptVersion.self, PromptTag.self,
                             SmartCollection.self, TemplateVariableDefinition.self, ProbeJournal.self])
        #if PD_MAIN_LAB
        try MainLabScope.validate()
        guard storeURL == nil else { throw CocoaError(.fileReadNoPermission) }
        let config = ModelConfiguration(MainLabScope.directoryName, schema: schema, cloudKitDatabase: .none)
        #else
        let config: ModelConfiguration
        if let storeURL {
            config = ModelConfiguration("PromptDock", schema: schema, url: storeURL, cloudKitDatabase: .none)
        } else {
            config = ModelConfiguration("PromptDock", schema: schema, cloudKitDatabase: .none)
        }
        #endif
        return try ModelContainer(for: schema, configurations: [config])
    }
}

private final class MobilePushDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if !OFFLINE_APP && !(DEBUG && targetEnvironment(simulator) && PD_BACKUP_REHEARSAL)
        // CKSyncEngine handles silent notifications without alert authorization.
        application.registerForRemoteNotifications()
        #endif
        return true
    }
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
    init() {
        #if DEBUG && targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
        if ReviewRehearsal.enabled {
            UserDefaults.standard.register(defaults: [AppLanguage.storageKey: AppLanguage.simplifiedChinese.rawValue])
        }
        #elseif OFFLINE_APP
        Lab.begin()
        #elseif !PD_MAIN_LAB
        FeedbackConfig.startCrashReports()
        #endif
    }
    #if !PD_MAIN_LAB
    @UIApplicationDelegateAdaptor(MobilePushDelegate.self) private var pushDelegate
    #endif
    @State private var container: ModelContainer?
    @State private var failed = false
    var body: some Scene {
        WindowGroup {
            Group {
                if let container {
                    #if DEBUG && targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
                    LibraryView().modelContainer(container)
                        .defaultAppStorage(ReviewRehearsal.enabled ? ReviewRehearsal.defaults : .standard)
                    #else
                    LibraryView().modelContainer(container)
                    #endif
                } else if failed {
                    #if OFFLINE_APP
                    BlockedLabView().onAppear { Lab.blockedScreen() }
                    #else
                    ContentUnavailableView {
                        Label(tr("无法打开资料库", "Unable to Open Library"), systemImage: "exclamationmark.folder")
                    } actions: {
                        Button(tr("重试", "Try Again"), action: load)
                    }
                    #endif
                } else { ProgressView().task { load() } }
            }.environment(\.locale, choice.locale)
        }
    }

    @MainActor private func load() {
        #if DEBUG && targetEnvironment(simulator) && PD_BACKUP_REHEARSAL
        if ReviewRehearsal.enabled {
            Task { @MainActor in
                do { container = try await ReviewRehearsal.open() }
                catch { failed = true }
            }
            return
        }
        #endif
        do {
        #if OFFLINE_APP
            let store = try Lab.open()
        #else
            let store = try MobileLibraryStore.open()
        #endif
            let context = store.mainContext
            try CategoryService.ensureCategories(for: context.fetch(FetchDescriptor<Prompt>()), in: context)
            container = store
        } catch { failed = true }
    }
    #endif
}
