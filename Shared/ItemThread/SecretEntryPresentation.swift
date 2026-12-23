import SwiftUI
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// Presents the native secret entry sheet for a secret request, on the
/// iPhone and the Mac alike.
///
/// The typed value is wiped when the sheet closes, however it closes, and
/// when the app leaves the foreground, so it never outlives the sheet or
/// sits in memory behind the app switcher.
struct SecretEntryPresentation: ViewModifier {
    @Binding var entry: SecretEntryModel?
    let openLink: (URL) -> Void
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .sheet(item: $entry, onDismiss: { entry?.clear() }) { model in
                SecretEntrySheetHost(model: model, onClose: {
                    model.clear()
                    entry = nil
                }, onOpenInBrowser: {
                    model.clear()
                    entry = nil
                    openLink(model.link.url)
                })
            }
            .onChange(of: scenePhase) { _, phase in
                // Not on `.inactive`: a system alert or Control Centre makes
                // the scene inactive while the user is still on the sheet.
                if phase == .background { entry?.clear() }
            }
    }
}

/// Reads the observable model so the sheet redraws as it changes.
private struct SecretEntrySheetHost: View {
    @Bindable var model: SecretEntryModel
    let onClose: () -> Void
    let onOpenInBrowser: () -> Void

    var body: some View {
        SecretEntrySheet(phase: model.phase, host: model.host, value: $model.value, canSend: model.canSend,
                         onSend: { Task { await model.send() } },
                         onRetry: { Task { await model.start() } },
                         onCancel: onClose,
                         onOpenInBrowser: onOpenInBrowser)
            .onDisappear { model.clear() }
    }
}

extension View {
    /// The secret entry sheet for `entry`, when set. `openLink` opens the
    /// request's browser form when the user picks that instead.
    func secretEntrySheet(_ entry: Binding<SecretEntryModel?>, openLink: @escaping (URL) -> Void) -> some View {
        modifier(SecretEntryPresentation(entry: entry, openLink: openLink))
    }
}

extension SecretEntryModel {
    /// A new sheet's model, already reading the request.
    @MainActor
    static func started(for link: SecretRequestLink) -> SecretEntryModel {
        let model = SecretEntryModel(link: link)
        Task { await model.start() }
        return model
    }
}
