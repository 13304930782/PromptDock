import XCTest
#if os(macOS)
import AppKit
import ApplicationServices
#endif

final class Input: XCTestCase {
    @MainActor func testInput() throws {
        continueAfterFailure = false
        #if os(macOS)
        let process = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        XCTAssertEqual(process.bundleIdentifier, bundle)
        let app = XCUIApplication(url: try XCTUnwrap(process.bundleURL))
        process.activate(options: [])
        if !process.isActive {
            let target = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(target, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        #else
        let app = XCUIApplication(bundleIdentifier: bundle)
        #endif
        let foreground=app.wait(for: .runningForeground, timeout: 10)
        XCTAssertTrue(foreground,
                      "Not foreground: \(bundle), PID \(pid), state \(app.state.rawValue), \(app.debugDescription.prefix(500))")
        // The XCUI runner is a separate process. Never launch or terminate the target.
        let header = app.debugDescription.prefix { $0 != "\n" }
        XCTAssertTrue(header.contains("pid: \(pid),") || header.hasSuffix("pid: \(pid)"), "Unexpected target: \(header)")
        func capture(_ name: String) {
            let tree = app.debugDescription
            let png = app.screenshot().pngRepresentation
            for (suffix, data) in [("txt", Data(tree.utf8)), ("png", png)] {
                let item = XCTAttachment(data: data)
                item.name = "input-\(name).\(suffix)"
                item.lifetime = .keepAlways
                add(item)
            }
        }
        let commands = String(decoding: Data(base64Encoded: encoded)!, as: UTF8.self)
        for line in commands.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let arg = parts[1]
            XCTAssertEqual(app.state, .runningForeground, "Lost foreground: \(pid)")
            print("INPUT \(line)")
            switch parts[0] {
            case "tap", "wait":
                let query = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", arg))
                guard query.firstMatch.waitForExistence(timeout: 12), query.count == 1 else {
                    capture("failure")
                    return XCTFail("Missing or ambiguous: \(arg)")
                }
                if parts[0] == "tap" {
                    let element = query.element
                    let limit = Date().addingTimeInterval(5)
                    while Date() < limit && (!element.isEnabled || !element.isHittable) {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                    guard element.isEnabled, element.isHittable, query.count == 1,
                          app.state == .runningForeground else {
                        capture("failure")
                        return XCTFail("Cannot tap \(arg)")
                    }
                    #if os(macOS)
                    element.click()
                    #else
                    element.tap()
                    #endif
                }
            case "background":
                #if os(iOS)
                XCUIDevice.shared.press(.home)
                XCTAssertTrue(app.wait(for:.runningBackground,timeout:8))
                Thread.sleep(forTimeInterval:1)
                app.activate()
                #else
                XCTAssertTrue(process.hide())
                Thread.sleep(forTimeInterval:1)
                XCTAssertFalse(process.isActive)
                process.unhide();app.activate()
                #endif
                XCTAssertTrue(app.wait(for:.runningForeground,timeout:10))
                let resumed=app.debugDescription.prefix { $0 != "\n" }
                XCTAssertTrue(resumed.contains("pid: \(pid),") || resumed.hasSuffix("pid: \(pid)"))
            case "shot": capture(arg)
            case "sleep": Thread.sleep(forTimeInterval: Double(arg)!)
            default: return XCTFail("Invalid command")
            }
        }
        XCTAssertEqual(app.state, .runningForeground, "Lost foreground: \(pid)")
        capture("finished")
    }
}
