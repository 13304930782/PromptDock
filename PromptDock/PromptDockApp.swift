import AppKit
import SwiftUI
import SwiftData

#if DEBUG && PROMPTDOCK_CLOUD_DIRECT && PD_SIX_DEMO
@main
@MainActor
struct PromptDockApp: App {
    static let demoDefaults = UserDefaults(suiteName: "PromptDock.OfflineSixDemo")!
    @AppStorage(AppLanguage.storageKey, store: PromptDockApp.demoDefaults)
    private var language = AppLanguage.system.rawValue

    var body: some Scene {
        WindowGroup("PromptDock — Offline Demo", id: "main") {
            MainView()
                .modelContainer(SixDemo.shared.container)
                .environment(\.locale, (AppLanguage(rawValue: language) ?? .system).locale)
                .task { SixDemo.shared.start() }
        }
        .defaultSize(width: 1_080, height: 720)
        .commands { PromptCommands() }
        .defaultAppStorage(Self.demoDefaults)

        Window("Template Variables Guide", id: "template-guide") {
            TemplateGuideView()
        }
        .defaultAppStorage(Self.demoDefaults)
    }
}
#else
private final class PromptDockAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldSaveSecureApplicationState(
        _ app: NSApplication
    ) -> Bool {
        false
    }

    func applicationShouldRestoreSecureApplicationState(
        _ app: NSApplication
    ) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if OFFLINE_APP
        NSApp.activate(ignoringOtherApps:true)
        #endif
        guard Self.wasLaunchedAtLogin else { return }

        // A main-app login item still creates the SwiftUI WindowGroup during launch.
        // Hide that initial window after services have started so login remains quiet.
        DispatchQueue.main.async {
            NSApp.windows
                .filter { !($0 is NSPanel) }
                .forEach { $0.orderOut(nil) }
        }
    }

    private static var wasLaunchedAtLogin: Bool {
        if UserDefaults.standard.bool(forKey: "NSApplicationLaunchIsDefaultLaunchKey") {
            return true
        }

        return ProcessInfo.processInfo.arguments.contains(
            "-NSApplicationLaunchIsDefaultLaunch"
        )
    }
}

@main
struct PromptDockApp: App {
    @NSApplicationDelegateAdaptor(PromptDockAppDelegate.self)
    private var appDelegate

    @AppStorage(AppLanguage.storageKey)
    private var languageRawValue = AppLanguage.system.rawValue

    @StateObject private var bootstrap: AppBootstrapController

    init() {
        #if OFFLINE_APP
        Lab.begin()
        #elseif !PD_MAIN_LAB
        FeedbackConfig.startCrashReports()
        #endif
        AppPreferences.registerDefaults()
        _bootstrap = StateObject(wrappedValue: AppBootstrapController())
    }

    private var selectedLanguage: AppLanguage {
        AppLanguage(rawValue: languageRawValue) ?? .system
    }

    private var mainWindowTitle: LocalizedStringKey {
        #if PROMPTDOCK_AD_HOC_TRIAL
        return "PromptDock Trial"
        #else
        return "PromptDock"
        #endif
    }

    var body: some Scene {
        WindowGroup(mainWindowTitle, id: "main") {
            BootstrapMainView(bootstrap: bootstrap)
                .environment(\.locale, selectedLanguage.locale)
        }
        .defaultSize(width: 1_080, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            PromptCommands()
        }

        Settings {
            BootstrapSettingsView(bootstrap: bootstrap)
                .environment(\.locale, selectedLanguage.locale)
        }

        Window(
            selectedLanguage.text(
                english: "Template Variables Guide",
                chinese: "模板变量操作手册"
            ),
            id: "template-guide"
        ) {
            TemplateGuideView()
                .environment(\.locale, selectedLanguage.locale)
        }
        .defaultSize(width: 720, height: 760)
        .windowResizability(.contentMinSize)
    }
}

private struct BootstrapMainView: View {
    @ObservedObject var bootstrap: AppBootstrapController

    var body: some View {
        Group {
            switch bootstrap.state {
            case .loading:
                ProgressView("Opening PromptDock…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready(let container, let runtime):
                MainView()
                    #if REVIEW_LIVE
                    .toolbar { ToolbarItem { SettingsLink { Label("设置",systemImage:"gearshape") }.accessibilityIdentifier("settings") } }
                    #endif
                    .modelContainer(container)
                    .onAppear { runtime.start() }
            case .failed(let failure):
                #if OFFLINE_APP
                BlockedLabView().onAppear { Lab.blockedScreen() }
                #else
                StartupFailureView(failure: failure, onRetry: bootstrap.retry)
                #endif
            }
        }
    }
}

private struct BootstrapSettingsView: View {
    @ObservedObject var bootstrap: AppBootstrapController

    var body: some View {
        Group {
            switch bootstrap.state {
            case .loading:
                ProgressView("Opening PromptDock…")
                    .frame(width: 580, height: 450)
            case .ready(let container, let runtime):
                SettingsView(runtime: runtime)
                    .modelContainer(container)
            case .failed(let failure):
                #if OFFLINE_APP
                BlockedLabView()
                #else
                StartupFailureView(
                    failure: failure,
                    onRetry: bootstrap.retry
                )
                .frame(width: 580, height: 450)
                #endif
            }
        }
    }
}
#endif
