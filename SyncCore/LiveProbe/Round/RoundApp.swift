#if DEBUG && PD_ROUND
import SwiftUI
import CloudKit
import SwiftData
#if os(macOS)
import AppKit
typealias PlatformApp = NSApplication
typealias PlatformDelegate = NSApplicationDelegate
#else
import UIKit
typealias PlatformApp = UIApplication
typealias PlatformDelegate = UIApplicationDelegate
#endif

@MainActor final class PushGate: NSObject, PlatformDelegate {
    let lab = OnlineEngine()
    func application(_ application: PlatformApp, didRegisterForRemoteNotificationsWithDeviceToken _: Data) {
        Task { await lab.registered() }
    }
    func application(_ application: PlatformApp, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        lab.stop(error)
    }
}

@main @MainActor struct RoundApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(PushGate.self) private var delegate
    #else
    @UIApplicationDelegateAdaptor(PushGate.self) private var delegate
    #endif
    var body: some Scene {
        WindowGroup {
            LibraryHost(lab: delegate.lab)
                .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in delegate.lab.accountChanged() }
                .task { delegate.lab.start() }
                #if os(macOS)
                .frame(minWidth: 820, minHeight: 460)
                #endif
        }
    }
}

private struct LibraryHost: View {
    @ObservedObject var lab: OnlineEngine
    var body: some View {
        VStack(spacing: 0) {
            Text(lab.status).font(.caption).foregroundStyle(.secondary).padding(8)
            if !lab.issue.isEmpty { Text(lab.issue).foregroundStyle(.orange) }
            if let store = lab.state {
                NativeLibrary(ready: lab.ready, onSave: lab.save)
                    .modelContainer(store.library)
            } else {
                Spacer()
            }
        }
    }
}
#endif
