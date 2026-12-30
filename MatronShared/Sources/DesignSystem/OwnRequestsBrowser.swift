import SwiftUI
import MatronModels

/// "Your requests" with each request's answers: the list of the user's own
/// messages; a pick opens that request with the agent's replies to it and
/// a Show in chat button. The caller loads both lists and handles the
/// jump; the browser owns only its navigation. `loadAnswers` returns nil
/// when the read failed. Give the browser an `.id` per chat, so a switch
/// of chat drops an open request.
public struct OwnRequestsBrowser: View {
    let requests: [OwnMessageSummary]?
    let loadAnswers: (OwnMessageSummary) async -> [AskAnswer]?
    let onShowInChat: (OwnMessageSummary) -> Void

    @State private var path: [OwnMessageSummary] = []

    public init(requests: [OwnMessageSummary]?,
                loadAnswers: @escaping (OwnMessageSummary) async -> [AskAnswer]?,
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
    let loadAnswers: (OwnMessageSummary) async -> [AskAnswer]?
    let onShowInChat: () -> Void

    private enum Load: Equatable {
        case loading
        case loaded([AskAnswer])
        case failed
    }

    @State private var load: Load
    /// Set by previews and screenshots: shows these answers without a read.
    private let fixedAnswers: [AskAnswer]?

    public init(request: OwnMessageSummary, loadAnswers: @escaping (OwnMessageSummary) async -> [AskAnswer]?,
                onShowInChat: @escaping () -> Void, answers: [AskAnswer]? = nil) {
        self.request = request
        self.loadAnswers = loadAnswers
        self.onShowInChat = onShowInChat
        self.fixedAnswers = answers
        self._load = State(initialValue: answers.map(Load.loaded) ?? .loading)
    }

    /// Reads the answers again; a later reply shows up on the next read.
    private func reload() async {
        guard fixedAnswers == nil else { return }
        if let answers = await loadAnswers(request) {
            load = .loaded(answers)
        } else {
            load = .failed
        }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("You asked")
                        .font(.caption)
                        .foregroundStyle(.matronSecondary)
                    Text(request.text)
                        .font(.body.weight(.semibold))
                        .textSelection(.enabled)
                    Text(request.date, format: .dateTime.weekday().day().month().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.matronSecondary)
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
        // Every time the request is shown, so an answer that arrived since
        // the last look appears.
        .task(id: request.seq) { await reload() }
        .refreshable { await reload() }
        #if os(iOS)
        // This page has no list of its own, so inside a sheet it gets no
        // background: the sheet then shows through as the opposite of the
        // app's appearance and hides the text.
        .background(Color(.systemBackground))
        #endif
    }

    @ViewBuilder
    private var answersSection: some View {
        switch load {
        case .loading:
            ProgressView()
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                Text("Couldn't load the answers.")
                    .foregroundStyle(.matronSecondary)
                Button("Try again") { Task { await reload() } }
            }
        case .loaded(let answers):
            if answers.isEmpty {
                Text("No answer yet.")
                    .foregroundStyle(.matronSecondary)
            } else {
                ForEach(answers) { answer in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Self.markdown(answer.text))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(answer.date, format: .dateTime.hour().minute())
                            .font(.caption2)
                            .foregroundStyle(.matronSecondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    /// Inline markdown (bold, links, code), line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
