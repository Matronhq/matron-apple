import SwiftUI
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// "Your requests" on the iPhone Coordinator: the user's own messages,
/// newest first; a pick shows the answers, and Show in chat closes the
/// sheet and jumps the transcript to the message.
struct CoordinatorRequestsSheet: View {
    let viewModel: ChatViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var requests: [OwnMessageSummary]?

    var body: some View {
        OwnRequestsBrowser(
            requests: requests,
            loadAnswers: { await viewModel.answers(to: $0) },
            onShowInChat: { request in
                dismiss()
                Task { await viewModel.jumpToMessage(seq: request.seq) }
            })
        .id(ObjectIdentifier(viewModel))
        .presentationDetents([.medium, .large])
        // A solid sheet. On the default glass one, the answers page (which
        // has no list of its own) gets no background: it comes out as the
        // opposite of the app's appearance and hides the text.
        .presentationBackground(Color(.systemBackground))
        .task(id: ObjectIdentifier(viewModel)) {
            requests = nil
            requests = await viewModel.ownRequests()
        }
    }
}
