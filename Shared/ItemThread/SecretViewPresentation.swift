import SwiftUI
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// Presents the View secret sheet for a shared secret's View card, on the
/// iPhone and the Mac alike.
///
/// The value is wiped when the sheet closes, however it closes, and when
/// the app goes to the background, so it never outlives the sheet or sits
/// in memory behind the app switcher.
struct SecretViewPresentation: ViewModifier {
    @Binding var viewer: SecretViewModel?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .sheet(item: $viewer, onDismiss: { viewer?.clear() }) { model in
                SecretViewSheetHost(model: model, onClose: {
                    model.clear()
                    viewer = nil
                })
            }
            .onChange(of: scenePhase) { _, phase in
                // Not on `.inactive`: Face ID itself makes the scene inactive.
                if phase == .background { viewer?.clear() }
            }
    }
}

/// Reads the observable model so the sheet redraws as it changes.
private struct SecretViewSheetHost: View {
    @Bindable var model: SecretViewModel
    let onClose: () -> Void

    var body: some View {
        SecretViewSheet(phase: model.phase, host: model.host,
                        onRetry: { Task { await model.start() } },
                        onClose: onClose)
            .onDisappear { model.clear() }
    }
}

extension View {
    /// The View secret sheet for `viewer`, when set.
    func secretViewSheet(_ viewer: Binding<SecretViewModel?>) -> some View {
        modifier(SecretViewPresentation(viewer: viewer))
    }
}

extension SecretViewModel {
    /// A new sheet's model, already reading the share and asking for
    /// Face ID or Touch ID.
    @MainActor
    static func started(_ model: SecretViewModel) -> SecretViewModel {
        Task { await model.start() }
        return model
    }
}
