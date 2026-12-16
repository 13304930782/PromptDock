import AppKit
import SwiftData
import SwiftUI

@main @MainActor
struct PortableMacPreview {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .aqua)
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        UserDefaults.standard.set("simplifiedChinese", forKey: "appLanguage")

        let container = try DataService.makeModelContainer(isStoredInMemoryOnly: true)
        let context = container.mainContext
        let categories = ["写作", "设计", "学习", "旅行"]
        for (index, category) in categories.enumerated() {
            context.insert(PromptCategory(name: category, sortOrder: index))
            for number in 1...6 {
                context.insert(Prompt(title: "\(category)练习 \(number)", category: category,
                                      content: "围绕{{主题}}安排一次\(category)练习。"))
            }
        }
        try context.save()
        if ProcessInfo.processInfo.environment["PREVIEW_SETTINGS"] == "1" { return try settings(container) }
        let backup = try BackupService.makeBackup(in: context)
        let filename = "PromptDock-\(backup.createdAt.ISO8601Format().prefix(10)).pdbackup"
        try capture("export", container: container, panel: BackupFilePanel(mode: .export, initialEncryption: true) { _ in })
        try capture("plain", container: container, panel: BackupFilePanel(mode: .export, initialEncryption: false) { _ in })
        try capture("unlock", container: container, panel: BackupFilePanel(mode: .unlock(Data([1])), filename: filename) { _ in })
        try capture("preview", height: 510, container: container,
                    panel: BackupFilePanel(mode: .preview(backup, baseline: backup), filename: filename) { _ in })
        try capture("large", height: 430, container: container, panel: BackupFilePanel(mode: .export) { _ in })
        try capture("mismatch", height: 430, container: container, panel: BackupFilePanel(mode: .export) { _ in })
    }

    // Process native activation and focus events before capturing the switch and text fields.
    private static func settle() {
        let end = Date().addingTimeInterval(0.6)
        while Date() < end, let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
            NSApp.updateWindows()
        }
    }

    private static func secureFields(in view: NSView) -> [NSSecureTextField] {
        if let field = view as? NSSecureTextField { return [field] }
        return view.subviews.flatMap { secureFields(in: $0) }
    }

    private static func enterMismatch(in host: NSView, window: NSWindow) throws {
        let fields = secureFields(in: host)
        guard fields.count == 2 else { throw CocoaError(.featureUnsupported) }
        for (index, field) in fields.enumerated() {
            field.selectText(nil)
            settle()
            guard let editor = field.currentEditor() as? NSTextView else { throw CocoaError(.featureUnsupported) }
            // Different lengths ensure a mismatch. Never save the synthetic text or submit the form.
            editor.insertText(String(UUID().uuidString.prefix(9 + index)), replacementRange: editor.selectedRange())
            settle()
        }
        window.makeFirstResponder(nil)
        settle()
    }

    // AppKit-backed secure fields need an actual hosting window, not ImageRenderer.
    private static func capture(_ name: String, height: CGFloat = 340,
                                container: ModelContainer, panel: BackupFilePanel) throws {
        let size = NSSize(width: 464, height: height)
        let host = NSHostingView(rootView: panel
            .modelContainer(container)
            .environment(\.font, name == "large" ? .system(size: 24) : nil)
            .environment(\.locale, AppLanguage.simplifiedChinese.locale)
            .environment(\.controlActiveState, .key)
            .environment(\.displayScale, 2)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        defer { window.orderOut(nil) }
        settle()
        print("\(name): key window = \(window.isKeyWindow)")
        if name == "mismatch" { try enterMismatch(in: host, window: window) }
        try snapshot(host, name)
        window.appearance = NSAppearance(named: .darkAqua)
        settle()
        try snapshot(host, name + "-dark")
    }

    private static func snapshot(_ host: NSView, _ name: String) throws {
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                                           pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw CocoaError(.fileWriteUnknown) }
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: URL(fileURLWithPath: "portable-mac/\(name).png"), options: .atomic)
    }

    // Queue both halves so AppKit controls running a local tracking loop can receive mouseUp.
    private static func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
        guard let host = window.contentView else { throw CocoaError(.featureUnsupported) }
        let point = host.convert(NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            else { throw CocoaError(.featureUnsupported) }
            NSApp.postEvent(event, atStart: false)
        }
        settle()
    }

    private static func scrollDown(_ view: NSView) {
        if let scroll = view as? NSScrollView, let doc = scroll.documentView {
            doc.scrollToVisible(NSRect(x: 0, y: doc.isFlipped ? doc.bounds.maxY - 1 : 0, width: 1, height: 1))
        }
        for child in view.subviews { scrollDown(child) }
    }

    private static func settings(_ container: ModelContainer) throws {
        AppPreferences.isMenuBarVisible = false
        AppPreferences.isGlobalQuickSearchEnabled = false
        let root = SettingsView(runtime: AppRuntime(modelContainer: container))
            .modelContainer(container).environment(\.locale, AppLanguage.simplifiedChinese.locale)
        let controller = NSHostingController(rootView: root)
        let host = controller.view
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 680, height: 550))
        window.title = "Settings"
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        defer { window.orderOut(nil) }
        settle()
        try snapshot(host.superview ?? host, "settings")
        try click(window, x: 488, y: 10)
        scrollDown(host)
        settle()
        try snapshot(host, "privacy")
        try click(window, x: 115, y: 465)
        guard let sheet = window.attachedSheet, let content = sheet.contentView,
              secureFields(in: content).count == 2 else { throw CocoaError(.featureUnsupported) }
        try snapshot(content, "settings-export")
        print("Export sheet with two secure fields")
        try click(sheet, x: content.bounds.width - 158, y: content.bounds.height - 36)
        guard window.attachedSheet == nil else { throw CocoaError(.featureUnsupported) }
        print("Export cancelled")
        try click(window, x: 230, y: 465)
        guard let picker = window.attachedSheet as? NSOpenPanel else { throw CocoaError(.featureUnsupported) }
        print("Import opened NSOpenPanel")
        picker.cancel(nil)
        settle()
        guard window.attachedSheet == nil else { throw CocoaError(.featureUnsupported) }
        print("Import cancelled")
        try click(window, x: 115, y: 465)
        guard let export = window.attachedSheet, let body = export.contentView else { throw CocoaError(.featureUnsupported) }
        try click(export, x: 396, y: 94)
        guard secureFields(in: body).isEmpty else { throw CocoaError(.featureUnsupported) }
        print("Plain export selected")
        try click(export, x: body.bounds.width - 70, y: body.bounds.height - 36)
        settle()
        guard let save = window.attachedSheet as? NSSavePanel, !(save is NSOpenPanel) else { throw CocoaError(.featureUnsupported) }
        print("Export opens NSSavePanel after sheet dismissal")
        save.cancel(nil)
        settle()
        guard window.attachedSheet == nil else { throw CocoaError(.featureUnsupported) }
        print("Save cancelled")
    }
}
