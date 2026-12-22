import SwiftUI
import MatronEvents

/// The agent-chat consent card, inline in the timeline — one agent asking to
/// talk to another, and the two buttons that answer it.
///
/// Deliberately its own card rather than an `AskUserCard`: a consent decision
/// rests on facts (who is asking, about what, and why) that a generic prompt
/// has nowhere to put, and its answer leaves over HTTP rather than into the
/// conversation, so there is no timeline echo to read the outcome back from —
/// hence the explicit `state`.
///
/// Pure: plain values and closures only, so it stays in MatronDesignSystem
/// and snapshots directly.
public struct AgentChatRequestCard: View {
    public let request: AgentChatRequest
    public let state: AgentChatCardState
    /// Answers this one request. There is no standing consent to grant: the
    /// next ask from the same pair gets its own card.
    public let onApprove: () -> Void
    public let onDeny: () -> Void
    /// The Coordinator's answer, when it gave one: its reason goes on the
    /// outcome line.
    public let coordinatorBadge: CoordinatorConsentBadge?
    /// In a timeline: once answered, the card folds to one line (see
    /// `AgentSpawnRequestCard.foldsWhenSettled`).
    public let foldsWhenSettled: Bool
    /// The line's time, when folded.
    public let timestamp: Date?
    @State private var expanded: Bool

    public init(
        request: AgentChatRequest,
        state: AgentChatCardState,
        onApprove: @escaping () -> Void,
        onDeny: @escaping () -> Void,
        coordinatorBadge: CoordinatorConsentBadge? = nil,
        foldsWhenSettled: Bool = false,
        timestamp: Date? = nil,
        expanded: Bool = false
    ) {
        self.request = request
        self.state = state
        self.onApprove = onApprove
        self.onDeny = onDeny
        self.coordinatorBadge = coordinatorBadge
        self.foldsWhenSettled = foldsWhenSettled
        self.timestamp = timestamp
        self._expanded = State(initialValue: expanded)
    }

    public var body: some View {
        if foldsWhenSettled, let line = request.compactLine(state) {
            CompactCardRow(line: line, timestamp: timestamp, expanded: $expanded) {
                EmptyView()
            } detail: {
                card.frame(maxWidth: AgentSpawnRequestCard.timelineWidth, alignment: .leading)
            }
        } else if foldsWhenSettled {
            card.frame(maxWidth: AgentSpawnRequestCard.timelineWidth, alignment: .leading)
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text("Agent chat request").font(.callout.weight(.semibold))
            } icon: {
                Image(systemName: "person.2.wave.2.fill").foregroundStyle(.tint)
            }

            Text(request.headline).font(.body)

            // Which session on each side, in the form the conversation list
            // uses, so the user can match the ask against a chat they know.
            // Against an older journal that names no sessions these degrade
            // to the device alone rather than vanishing — the two ends are
            // the point of the card, so they always get a row.
            detail(label: "From", value: request.fromLabel)
            detail(label: "To", value: request.toLabel)

            if let topic = request.topic {
                detail(label: "About", value: topic)
            }
            if let justification = request.justification {
                detail(label: "Why", value: justification)
            }

            switch state {
            case .idle, .sending, .failed:
                controls
            case .answered(let approved):
                outcome(approved: approved, text: approved ? "Approved" : "Declined")
            case .answeredByCoordinator(let approved):
                outcome(approved: approved,
                        text: coordinatorBadge?.text
                            ?? (approved ? "Approved by the Coordinator" : "Declined by the Coordinator"))
            case .expired:
                // The row stopped awaiting an answer: it timed out (24h), or
                // the decision was already made on another device. Either
                // way there is nothing left to press.
                Text("This request is no longer waiting for an answer.")
                    .font(.callout)
                    .foregroundStyle(.matronSecondary)
            }

            if case .failed(let message) = state {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.matronBubbleBot)
                .shadow(color: .matronBubbleShadow, radius: 2, y: 1)
        )
    }

    @ViewBuilder
    private var controls: some View {
        // The peer's own words, quoted above; below, only the user's choice.
        HStack(spacing: 8) {
            Button("Decline", action: onDeny)
                .buttonStyle(.bordered)
            Button("Approve", action: onApprove)
                .buttonStyle(.borderedProminent)
            if state == .sending {
                ProgressView().controlSize(.small)
            }
        }
        .disabled(state == .sending)
    }

    private func outcome(approved: Bool, text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: approved ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(approved ? Color.green : Color.matronSecondaryLabel)
        }
        .font(.callout)
        .foregroundStyle(.matronSecondary)
    }

    private func detail(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.matronSecondary)
            Text(value).font(.callout)
        }
    }
}
