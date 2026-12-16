import SwiftUI
import MatronModels

/// "Your requests" with each request's answers: the list of the user's own
/// messages; a pick opens that request with the agent's replies to it and
/// a Show in chat button. The caller loads both lists and handles the
/// jump; the browser owns only its navigation.
public struct OwnRequestsBrowser: View {
    let requests: [OwnMessageSummary]?
    let loadAnswers: (OwnMessageSummary) async -> [AskAnswer]
    let onShowInChat: (OwnMessageSummary) -> Void

    @State private var path: [OwnMessageSummary] = []

    public init(requests: [OwnMessageSummary]?,
                loadAnswers: @escaping (OwnMessageSummary) async -> [AskAnswer],
                onShowInChat: @escaping (OwnMessageSummary) -> Void) {
        self.requests = requests
        self.loadAnswers = loadAnswers
        self.onShowInChat = onShowInChat
    }

    public var body: some View {
        NavigationStack(path: $path) {
            OwnRequestsList(requests: requests, rowHint: "Shows the answers") { path.append($0) }
                .navigationTitle("Your requests")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .navigationDestination(for: OwnMessageSummary.self) { request in
                    OwnRequestDetail(request: request, loadAnswers: loadAnswers,
                                     onShowInChat: { onShowInChat(request) })
                }
        }
    }
}

/// One request and the agent's replies to it, oldest first.
public struct OwnRequestDetail: View {
    let request: OwnMessageSummary
    let loadAnswers: (OwnMessageSummary) async -> [AskAnswer]
    let onShowInChat: () -> Void

    @State private var answers: [AskAnswer]?

    public init(request: OwnMessageSummary, loadAnswers: @escaping (OwnMessageSummary) async -> [AskAnswer],
                onShowInChat: @escaping () -> Void, answers: [AskAnswer]? = nil) {
        self.request = request
        self.loadAnswers = loadAnswers
        self.onShowInChat = onShowInChat
        self._answers = State(initialValue: answers)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("You asked")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(request.text)
                        .font(.body.weight(.semibold))
                        .textSelection(.enabled)
                    Text(request.date, format: .dateTime.weekday().day().month().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Divider()
                answersSection
                Button(action: onShowInChat) {
                    Label("Show in chat", systemImage: "text.bubble")
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: request.seq) {
            if answers == nil { answers = await loadAnswers(request) }
        }
    }

    @ViewBuilder
    private var answersSection: some View {
        if let answers {
            if answers.isEmpty {
                Text("No answer yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(answers) { answer in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Self.markdown(answer.text))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(answer.date, format: .dateTime.hour().minute())
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        } else {
            ProgressView()
        }
    }

    /// Inline markdown (bold, links, code), line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
