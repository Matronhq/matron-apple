import Foundation
import Observation
import MatronModels

/// The quotes waiting above each chat's message bar (reply with a quote),
/// for as long as the app runs. One store for the app, so a quote survives
/// leaving the chat and coming back; emptied on sign-out.
@Observable
@MainActor
public final class ChatQuoteStore {
    public static let shared = ChatQuoteStore()

    public private(set) var lists = ChatQuoteLists()
    /// Bumped by `removeAll` (sign-out): a send that started before it
    /// must not clear quotes added after it.
    public private(set) var generation = 0

    public init() {}

    public func quotes(in convoID: String) -> [ChatQuote] { lists.quotes(in: convoID) }

    /// Adds a quote to its chat's list: `.duplicate` when it is there
    /// already, `.full` when the chat has `ChatQuote.maxPerMessage`.
    @discardableResult
    public func add(_ quote: ChatQuote) -> ChatQuoteLists.AddResult { lists.add(quote) }

    public func remove(_ quote: ChatQuote) { lists.remove(quote) }

    /// The newest quote goes (Esc in the Mac's message field). False when
    /// the chat has none, so the key can do its usual job.
    @discardableResult
    public func removeLast(in convoID: String) -> Bool { lists.removeLast(in: convoID) }

    public func send(_ typed: String, in convoID: String) -> QuotedSend { lists.send(typed, in: convoID) }

    /// After a send: drops the quotes it carried, unless the store was
    /// emptied since it started (`generation`).
    public func clear(_ sent: [ChatQuote], in convoID: String, generation: Int? = nil) {
        if let generation, generation != self.generation { return }
        lists.clear(sent, in: convoID)
    }

    /// Sign-out: another account must not find this one's quotes.
    public func removeAll() {
        lists.removeAll()
        generation += 1
    }
}
