#if os(macOS)
import AppKit
import XCTest
@testable import MatronMac

/// "Open Matron" in a signed-out Settings must bring an open main window
/// forward rather than open a second one.
@MainActor
final class MacSettingsSignedOutViewTests: XCTestCase {
    private func window(_ identifier: String, visible: Bool) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(identifier)
        if visible { window.orderBack(nil) }
        addTeardownBlock { window.orderOut(nil) }
        return window
    }

    func test_findsAnOpenMainWindow() {
        let settings = window("com_apple_SwiftUI_Settings_window", visible: true)
        let main = window("main-AppWindow-1", visible: true)
        XCTAssertTrue(MacSettingsSignedOutView.mainWindow(in: [settings, main]) === main)
    }

    func test_ignoresAClosedMainWindow() {
        let closed = window("main-AppWindow-1", visible: false)
        XCTAssertNil(MacSettingsSignedOutView.mainWindow(in: [closed]))
    }

    func test_noMainWindow() {
        let settings = window("com_apple_SwiftUI_Settings_window", visible: true)
        XCTAssertNil(MacSettingsSignedOutView.mainWindow(in: [settings]))
    }
}
#endif
