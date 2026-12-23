import SwiftUI
import MatronSearch
import MatronChat
import MatronModels
import MatronViewModels
import MatronDesignSystem  // SearchResultRow

/// iOS search screen — pushed from the chat list. Two sections: Chats
/// (title matches, filtered in-memory from the chat-list snapshot) and
/// Messages (FTS hits via `SearchViewModel.search()`), under the row for a
/// query that is a number (`#412`). Tapping a result routes back through
/// `onSelectChat` / `onSelectMessage` / `onSelectNumber`.
struct SearchView: View {
    @State var viewModel: SearchViewModel
    let onSelectChat: (ChatSummary) -> Void
    /// Grouped message-row tap: the chat's aggregate plus the query that
    /// produced it, so the parent can arm the opened chat's in-conversation
    /// search (the VM lives inside this sheet and dies with it).
    let onSelectMessage: (SearchChatHit, String) -> Void
    /// Live chat-list snapshot from the parent. `viewModel` is held as `@State`,
    /// so the `allChats` it was built with freezes when the sheet opens; folding
    /// later updates in here keeps new rooms and renamed titles searchable while
    /// the sheet stays open (bugbot "iOS search chat snapshot stale"). Defaulted
    /// so previews / tests that don't track the list keep compiling.
    var liveChats: [ChatSummary] = []
    /// The number row's tap: opens what the number names, as the "Go to
    /// number" field does.
    var onSelectNumber: ((GoToNumberHit) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        List {
            MatronGroupedRows {
            if let hit = viewModel.numberHit, let onSelectNumber {
                Section("Go to") {
                    Button { onSelectNumber(hit) } label: {
                        Label(hit.label, systemImage: "number").lineLimit(1)
                    }
                    .accessibilityIdentifier("search.number-hit")
                }
            }
            if !viewModel.chatHits.isEmpty {
                Section("Chats") {
                    ForEach(viewModel.chatHits) { chat in
                        let line = viewModel.hitTitle(for: chat.id)
                        Button { onSelectChat(chat) } label: {
                            VStack(alignment: .leading) {
                                SessionTagText.titleLine(
                                    title: line.title, boxLetter: line.boxLetter,
                                    boxName: line.boxName, sessionShort: line.sessionShort,
                                    roomBoxNames: line.roomBoxNames,
                                    roomBoxShorts: line.roomBoxShorts,
                                    colorScheme: colorScheme)
                                if let caption = SearchViewModel.chatHitCaption(for: chat) {
                                    Text(caption).font(.caption).foregroundStyle(.matronSecondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            if !viewModel.messageHits.isEmpty {
                Section("Messages") {
                    // One row per CHAT (newest hit's snippet + match count),
                    // not one per message — see `SearchViewModel.messageHits`.
                    ForEach(viewModel.messageHits) { group in
                        let line = viewModel.hitTitle(for: group.roomID)
                        SearchResultRow(
                            hit: group.topHit,
                            chatTitle: line.title,
                            sessionShort: line.sessionShort,
                            boxLetter: line.boxLetter,
                            boxName: line.boxName,
                            roomBoxNames: line.roomBoxNames,
                            roomBoxShorts: line.roomBoxShorts,
                            subChatTitle: line.subChatTitle,
                            senderLabel: viewModel.senderLabel(for: group.topHit),
                            matchCount: group.count,
                            onTap: { onSelectMessage(group, viewModel.handoverQuery) }
                        )
                    }
                }
            }
            if viewModel.query.isEmpty {
                Section { Text("Search across chat titles and messages.").foregroundStyle(.matronSecondary) }
            } else if viewModel.hasNoResults && !viewModel.isSearching {
                Section { Text(viewModel.emptyResultsMessage).foregroundStyle(.matronSecondary) }
            }
            }
        }
        .searchable(text: $viewModel.query, placement: .navigationBarDrawer(displayMode: .always))
        // Keyed on the query so each keystroke cancels the run before it —
        // the view model waits out a typing pause before asking the index.
        .task(id: viewModel.query) { await viewModel.search() }
        .onChange(of: liveChats) { _, chats in
            viewModel.updateChats(chats)
        }
        .navigationTitle("Search")
    }
}
