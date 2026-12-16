// Disposable Builder only. swiftc Native.swift -o native; native PID COMMANDS OUTPUT
import AppKit
import ApplicationServices

func fail(_ reason: String) -> Never {
    fputs("Native: \(reason)\n", stderr)
    exit(1)
}
let args = CommandLine.arguments
guard args.count == 4, let pid = pid_t(args[1]), pid > 0 else { fail("Expected PID, commands, output") }
for _ in 0..<30 {
    if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier != nil { break }
    pause(0.1)
}
guard let process = NSRunningApplication(processIdentifier: pid),
      process.bundleIdentifier == "invalid.offline.mac" else { fail("Expected running invalid.offline.mac PID, commands, output") }
guard AXIsProcessTrusted(), CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess() else {
    fail("Accessibility, event posting and screen recording permissions required")
}
let output = URL(fileURLWithPath: args[3], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let app = AXUIElementCreateApplication(pid)
let system = AXUIElementCreateSystemWide()
func pause(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
func front() -> Bool { !process.isTerminated && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
func focus() {
    process.unhide()
    for _ in 0..<30 {
        if front() { return }
        process.activate(options: [])
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        pause(0.15)
    }
    fail("Cannot activate PID \(pid)")
}
extension AXUIElement {
    func attr(_ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &result) == .success else { return nil }
        return result
    }
    func text(_ key: String) -> String { attr(key) as? String ?? "" }
    var rect: CGRect {
        var frame = CGRect.zero
        guard let p = attr("AXPosition"), let s = attr("AXSize"),
              AXValueGetValue(p as! AXValue, .cgPoint, &frame.origin),
              AXValueGetValue(s as! AXValue, .cgSize, &frame.size) else { return .zero }
        return frame
    }
}
struct Tree {
    var text = ""
    var matches: [AXUIElement] = []
    var count = 0
    init(_ target: String? = nil) {
        for window in app.attr("AXWindows") as? [AXUIElement] ?? [] { walk(window, 0, target) }
    }
    mutating func walk(_ node: AXUIElement, _ depth: Int, _ target: String?) {
        count += 1
        if depth > 80 || count > 5000 { fail("Accessibility tree too large") }
        let id = node.text("AXIdentifier")
        let label = [node.text("AXTitle"), node.text("AXDescription"), node.text("AXValue")].filter { !$0.isEmpty }.joined(separator: " ")
        text += String(repeating: " ", count: depth) + "\(node.text("AXRole")) identifier: '\(id)' \(node.rect) \(label.prefix(120))\n"
        if id == target { matches.append(node) }
        for child in node.attr("AXChildren") as? [AXUIElement] ?? [] { walk(child, depth + 1, target) }
    }
    func save(_ name: String) throws {
        try Data(text.utf8).write(to: output.appendingPathComponent(name + ".txt"), options: .withoutOverwriting)
    }
}
func shot(_ name: String, _ tree: Tree) throws {
    try tree.save(name)
    let file = output.appendingPathComponent(name + ".png")
    guard front(), !FileManager.default.fileExists(atPath: file.path),
          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String:Any]],
          let window = windows.first(where: { $0[kCGWindowOwnerPID as String] as? Int == Int(pid) && $0[kCGWindowLayer as String] as? Int == 0 }),
          let id = window[kCGWindowNumber as String] as? Int else { fail("No front window for \(name)") }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-o", "-l", String(id), file.path]
    try task.run(); task.waitUntilExit()
    guard task.terminationStatus == 0, NSImage(contentsOf: file) != nil else { fail("Window capture failed") }
}
func hit(_ node: AXUIElement) -> CGPoint? {
    let frame = node.rect
    guard !frame.isEmpty, node.attr("AXEnabled") as? Bool != false else { return nil }
    let point = CGPoint(x: frame.midX, y: frame.midY)
    var item: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &item) == .success else { return nil }
    for _ in 0..<15 {
        guard let current = item else { break }
        if CFEqual(current, node) { return point }
        guard let parent = current.attr("AXParent") else { break }
        item = (parent as! AXUIElement)
    }
    return nil
}
func click(_ node: AXUIElement, _ point: CGPoint) {
    for eventType in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        if eventType == .leftMouseDown && (!front() || hit(node) != point) { fail("Target moved or lost focus") }
        guard let e = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: point, mouseButton: .left) else { fail("Cannot create mouse event") }
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        e.post(tap: .cghidEventTap)
        pause(0.08)
    }
    pause(0.42)
}
focus()
pause(0.35)
let lines = try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n")
guard !lines.isEmpty else { fail("Empty script") }
for (index, line) in lines.enumerated() {
    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
    guard parts.count == 2, front() else { fail("Invalid line or lost focus: \(line)") }
    let arg = parts[1]
    print("\(index) \(line)"); fflush(stdout)
    let deadline = Date().addingTimeInterval(12)
    var tree = Tree(arg)
    if ["wait", "tap"].contains(parts[0]) {
        while Date() < deadline && (tree.matches.count != 1 || (parts[0] == "tap" && hit(tree.matches[0]) == nil)) {
            pause(0.2); tree = Tree(arg)
        }
    }
    try tree.save(String(format: "step-%03d", index))
    switch parts[0] {
    case "tap", "wait":
        guard tree.matches.count == 1, front() else {
            try shot("failure", tree); fail("\(arg) has \(tree.matches.count) matches")
        }
        if parts[0] == "tap" {
            guard let point = hit(tree.matches[0]) else { try shot("failure", tree); fail("Not hittable: \(arg)") }
            click(tree.matches[0], point)
        }
    case "key":
        guard let key = ["end":119,"home":115,"return":36,"down":125,"up":126][arg] else { fail("Unknown navigation key") }
        for down in [true,false] {
            guard let event=CGEvent(keyboardEventSource:nil,virtualKey:CGKeyCode(key),keyDown:down) else {fail("No key event")}
            event.post(tap:.cghidEventTap);pause(0.12)
        }
        pause(0.4)
    case "sleep":
        guard let duration = Double(arg), (0...100).contains(duration) else { fail("Invalid sleep") }
        pause(duration)
    case "shot":
        guard !arg.contains("/"), !tree.text.isEmpty else { fail("Invalid shot or empty tree") }
        try shot(arg, tree)
    case "background" where arg == "once":
        func switchApp() {
            for (key, down) in [(55,true),(48,true),(48,false),(55,false)] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down) else { fail("Cannot create key event") }
                e.flags = key == 55 && !down ? [] : .maskCommand
                e.post(tap: .cghidEventTap)
                pause(0.09)
            }
            pause(1)
        }
        switchApp()
        guard !front(), !process.isTerminated else { fail("Did not background") }
        switchApp()
        focus(); pause(0.5)
    default: fail("Unknown command: \(line)")
    }
}
try shot("finished", Tree())
