import SwiftUI
import MatronDesignSystem
import MatronModels
import MatronViewModels
#if canImport(UIKit)
import UIKit
#endif

/// The card at the top of For you that invites the user to set up an
/// approval key (`ApprovalKeyPromptModel`). Draws nothing while there is
/// nothing to set up, before the keys have been read, or for two weeks
/// after Not Now.
struct ApprovalKeySetupBanner: View {
    let session: UserSession

    @Environment(\.appDependencies) private var deps
    @State private var prompt: ApprovalKeyPromptModel?
    @State private var sheet: ApprovalKeysSheetRequest?

    var body: some View {
        Group {
            if let prompt, let card = prompt.card {
                ApprovalKeySetupCard(title: card.title, message: card.message,
                                     onSetUp: { sheet = ApprovalKeysSheetRequest(startsSetUp: card.isFirstKey) },
                                     onNotNow: { withAnimation { prompt.notNow() } })
            }
        }
        .task(id: session.userID) {
            guard let deps else { return }
            prompt = ApprovalKeyPromptModel(
                center: deps.approvals(for: session),
                snooze: ApprovalKeyPromptSnooze(user: session.userID,
                                                host: session.homeserverURL.host ?? session.homeserverURL.absoluteString),
                deviceNoun: Self.deviceNoun)
        }
        .approvalKeysSheet($sheet, session: session)
        // Not Now in another window hides this card too.
        .onReceive(NotificationCenter.default.publisher(for: ApprovalKeyPromptSnooze.didChange)) { _ in
            prompt?.reloadSnooze()
        }
    }

    static var deviceNoun: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
}

/// Asks for Settings ▸ Approval keys in a sheet. `startsSetUp` opens the
/// password-and-code form straight away (the account has no key yet, so
/// there is nothing else to choose).
struct ApprovalKeysSheetRequest: Identifiable, Equatable {
    let id = UUID()
    var startsSetUp = false
}

extension View {
    /// Settings ▸ Approval keys in a sheet, for the For you card and the
    /// notice a box files when it had to share a secret as a plain link.
    func approvalKeysSheet(_ request: Binding<ApprovalKeysSheetRequest?>, session: UserSession) -> some View {
        modifier(ApprovalKeysSheetModifier(request: request, session: session))
    }
}

private struct ApprovalKeysSheetModifier: ViewModifier {
    @Binding var request: ApprovalKeysSheetRequest?
    let session: UserSession
    @Environment(\.appDependencies) private var deps

    func body(content: Content) -> some View {
        // On close, read the keys again: a key set up while the sheet was
        // open whose follow-up read failed would otherwise leave the For
        // you card asking for one.
        content.sheet(item: $request, onDismiss: {
            guard let deps else { return }
            let center = deps.approvals(for: session)
            Task { await center.refresh() }
        }) { request in
            if let deps {
                ApprovalKeysSheet(model: ApprovalKeysScreenModel(center: deps.approvals(for: session)),
                                  startsSetUp: request.startsSetUp,
                                  onDone: { self.request = nil })
            }
        }
    }
}

private struct ApprovalKeysSheet: View {
    @State var model: ApprovalKeysScreenModel
    let startsSetUp: Bool
    let onDone: () -> Void

    var body: some View {
        content
            .task {
                guard startsSetUp else { return }
                await model.load()
                if model.canSetUp, model.form == nil { model.beginSetUp() }
            }
    }

    @ViewBuilder private var content: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            ApprovalKeysScreen(model: model)
            Divider()
            HStack {
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 560, height: 620)
        #else
        NavigationStack {
            ApprovalKeysScreen(model: model)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onDone)
                    }
                }
        }
        #endif
    }
}
