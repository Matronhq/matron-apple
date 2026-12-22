import Foundation
import MatronModels

extension ChatQuote {
    /// A quote of a sent text row: the whole message (`passage` nil) or the
    /// passage selected in it. `nil` for a row with no journal seq yet (a
    /// local echo, the streaming reply) and when nothing is left to quote.
    ///
    /// The attribution names the user's own messages by `ownName` (their
    /// user name) and every other message by the name the timeline gives
    /// its sender; the chip says "You" for the user's own.
    static func from(_ content: TextRowContent, convoID: String, ownName: String?, passage: String?) -> ChatQuote? {
        guard let seq = Int64(content.itemID) else { return nil }
        let author = content.isOwn ? (ownName.flatMap { $0.isEmpty ? nil : $0 } ?? "You") : content.senderLabel
        let text: String
        if let passage {
            text = passage
        } else {
            let plain = ChatQuote.plainText(fromMarkdown: content.body)
            text = plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? content.body : plain
        }
        return ChatQuote(convoID: convoID, seq: seq, author: author, label: content.isOwn ? "You" : author,
                         time: content.timestamp.formatted(.dateTime.hour().minute()), text: text,
                         passage: passage != nil)
    }
}
