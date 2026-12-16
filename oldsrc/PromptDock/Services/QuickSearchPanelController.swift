import AppKit
import SwiftData
import SwiftUI

private final class QuickSearchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate {
    private let modelContainer: ModelContainer
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var presentationID: UUID?

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        super.init()
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func setVisible(_ isVisible: Bool) {
        if isVisible {
            installStatusItemIfNeeded()
        } else {
            presentationID = nil
            popover.performClose(nil)
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
        }
    }

    private func installStatusItemIfNeeded() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.squareLength
        )
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "text.bubble",
                accessibilityDescription: "PromptDock"
            )
            button.imagePosition = .imageOnly
            button.toolTip = "PromptDock"
            button.setAccessibilityLabel(String(localized: "Quick Search", locale: AppPreferences.selectedLanguage.locale))
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        statusItem = item
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if popover.isShown {
            popover.performClose(sender)
            return
        }

        let language = AppPreferences.selectedLanguage
        let presentationID = UUID()
        self.presentationID = presentationID
        let visibleFrame = sender.window?.screen?.visibleFrame
        let width = min(410, (visibleFrame?.width ?? 442) - 32)
        let maximumHeight = min(540, (visibleFrame?.height ?? 572) - 32)
        sender.setAccessibilityLabel(String(localized: "Quick Search", locale: language.locale))
        popover.contentSize = NSSize(width: width, height: 144)
        popover.contentViewController = NSHostingController(
            rootView: QuickSearchView(
                onClose: { [weak self] in
                    guard let self, self.presentationID == presentationID, self.popover.isShown else { return }
                    self.popover.performClose(nil)
                },
                usesNativePopoverSurface: true,
                width: width,
                maximumHeight: maximumHeight,
                onPreferredHeightChange: { [weak self] height in
                    guard let self, self.presentationID == presentationID else { return }
                    self.popover.contentSize = NSSize(width: width, height: height)
                }
            )
            .modelContainer(modelContainer)
            .environment(\.locale, language.locale)
            .id(presentationID)
        )
        popover.show(
            relativeTo: sender.bounds,
            of: sender,
            preferredEdge: .minY
        )
    }

    func popoverDidClose(_ notification: Notification) {
        guard !popover.isShown else { return }
        presentationID = nil
        popover.contentViewController = nil
    }
}

@MainActor
final class QuickSearchPanelController: NSObject, NSWindowDelegate {
    private let modelContainer: ModelContainer
    private var panel: NSPanel?
    private var eventMonitor: Any?
    private var presentationID: UUID?

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        super.init()
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }

    func show() {
        let panel = makePanelIfNeeded()
        // Repeated hotkeys should raise the current session, not discard its form.
        if presentationID != nil {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let visibleFrame = screenAtPointer()?.visibleFrame
        let width = min(520, (visibleFrame?.width ?? 552) - 32)
        let maximumHeight = min(540, (visibleFrame?.height ?? 572) - 32)
        let height: CGFloat = 144
        let language = AppPreferences.selectedLanguage
        let presentationID = UUID()
        self.presentationID = presentationID
        panel.title = String(localized: "Quick Search", locale: language.locale)
        panel.setAccessibilityLabel(panel.title)

        if let visibleFrame {
            let top = visibleFrame.maxY - min(90, max(16, visibleFrame.height - maximumHeight - 16))
            panel.setFrame(NSRect(x: visibleFrame.midX - width / 2, y: top - height, width: width, height: height), display: false)
        } else {
            panel.setContentSize(NSSize(width: width, height: height))
            panel.center()
        }

        panel.contentViewController = NSHostingController(
            rootView: QuickSearchView(
                onClose: { [weak self] in self?.dismiss(presentationID) },
                width: width,
                maximumHeight: maximumHeight,
                onPreferredHeightChange: { [weak self, weak panel] height in
                    guard let self, let panel, self.presentationID == presentationID else { return }
                    self.resize(panel, to: height)
                }
            )
            .modelContainer(modelContainer)
            .environment(\.locale, language.locale)
            .id(presentationID)
        )

        installDismissMonitorIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func resize(_ panel: NSPanel, to height: CGFloat) {
        guard abs(panel.frame.height - height) > 0.5 else { return }
        panel.setFrame(
            NSRect(x: panel.frame.minX, y: panel.frame.maxY - height, width: panel.frame.width, height: height),
            display: true,
            animate: false
        )
    }

    private func dismiss(_ presentationID: UUID) {
        guard self.presentationID == presentationID else { return }
        self.presentationID = nil
        panel?.orderOut(nil)
        panel?.contentViewController = nil
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = QuickSearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 410, height: 390),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.delegate = self
        self.panel = panel
        return panel
    }

    func windowDidResignKey(_ notification: Notification) {
        if let presentationID { dismiss(presentationID) }
    }

    private func installDismissMonitorIfNeeded() {
        guard eventMonitor == nil else { return }

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .leftMouseDown,
                .rightMouseDown,
                .otherMouseDown
            ]
        ) { [weak self] event in
            guard let self,
                  let panel = self.panel,
                  panel.isVisible
            else { return event }

            if event.window !== panel, let presentationID = self.presentationID {
                self.dismiss(presentationID)
            }
            return event
        }
    }

    private func screenAtPointer() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
    }
}

// Preflight navigation before AppKit runs text commands. A composing field editor
// must receive the original event, with no SwiftUI Return/Esc shortcuts competing.
struct PromptKeyboardMonitor: NSViewRepresentable {
    let handleKey: (NSEvent) -> Bool

    @MainActor
    static func hasMarkedText(in window: NSWindow?) -> Bool {
        let responder = window?.firstResponder
        return (responder as? NSTextInputClient)?.hasMarkedText() == true
            || ((responder as? NSControl)?.currentEditor() as? NSTextInputClient)?.hasMarkedText() == true
    }

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.handleKey = handleKey
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stop()
    }

    final class MonitorView: NSView {
        var handleKey: ((NSEvent) -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window,
                      window.isKeyWindow, event.window === window else { return event }
                if PromptKeyboardMonitor.hasMarkedText(in: window) { return event }
                return self.handleKey?(event) == true ? nil : event
            }
        }

        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

enum PromptNavigationKey {
    case enter, escape, up, down, tab, backTab

    init?(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 48, modifiers == .shift {
            self = .backTab
            return
        }
        guard modifiers.isEmpty else { return nil }

        switch event.keyCode {
        case 36, 76: self = .enter    // Return or numeric keypad Enter
        case 53: self = .escape
        case 126: self = .up
        case 125: self = .down
        case 48: self = .tab
        default: return nil
        }
    }
}

@MainActor
final class AppRuntime: ObservableObject {
    let hotKeyService: GlobalHotKeyService

    private let menuBarController: MenuBarController
    private let quickSearchPanelController: QuickSearchPanelController
    private var hasStarted = false

    init(modelContainer: ModelContainer) {
        hotKeyService = GlobalHotKeyService()
        menuBarController = MenuBarController(modelContainer: modelContainer)
        quickSearchPanelController = QuickSearchPanelController(
            modelContainer: modelContainer
        )
        hotKeyService.onTrigger = { [weak quickSearchPanelController] in
            quickSearchPanelController?.show()
        }
    }

    func start() {
        guard !hasStarted else { return }
        #if OFFLINE_APP
        hasStarted = true; return
        #endif
        hasStarted = true
        menuBarController.setVisible(
            AppPreferences.isMenuBarVisible
        )
        hotKeyService.setEnabled(
            AppPreferences.isGlobalQuickSearchEnabled
        )
    }

    func setGlobalQuickSearchEnabled(_ enabled: Bool) {
        AppPreferences.isGlobalQuickSearchEnabled = enabled
        hotKeyService.setEnabled(enabled)
    }

    func setMenuBarVisible(_ isVisible: Bool) {
        AppPreferences.isMenuBarVisible = isVisible
        menuBarController.setVisible(isVisible)
    }

    func showQuickSearch() {
        quickSearchPanelController.show()
    }
}
