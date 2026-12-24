import SwiftUI

/// Settings with no account signed in. Sign-in happens in the main window,
/// which may not be open (macOS can restore Settings alone), so this offers
/// to open it.
struct MacSettingsSignedOutView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 12) {
            Text("Sign in to view settings.")
            Button("Open Matron") { openWindow(id: "main") }
        }
        .padding()
        .frame(width: 420, height: 200)
    }
}
