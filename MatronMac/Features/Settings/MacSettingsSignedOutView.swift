import AppKit
import SwiftUI

/// Settings with no account signed in. Sign-in happens in the main window,
/// which may not be open (macOS can restore Settings alone), so this offers
/// to bring it forward, opening one only if none is open.
struct MacSettingsSignedOutView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 12) {
            Text("Sign in to view settings.")
            Button("Open Matron") {
                if let window = Self.mainWindow(in: NSApp.windows) {
                    window.makeKeyAndOrderFront(nil)
                } else {
                    openWindow(id: "main")
                }
            }
        }
        .padding()
        .frame(width: 420, height: 200)
    }

    /// An open main window, on screen or in the Dock. SwiftUI names the
    /// windows of the `WindowGroup(id: "main")` scene "main-AppWindow-<n>";
    /// a closed one can linger in `NSApp.windows`, hidden.
    static func mainWindow(in windows: [NSWindow]) -> NSWindow? {
        windows.first {
            $0.identifier?.rawValue.hasPrefix("main-") == true && ($0.isVisible || $0.isMiniaturized)
        }
    }
}
