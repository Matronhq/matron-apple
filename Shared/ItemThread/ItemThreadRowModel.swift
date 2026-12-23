import SwiftUI
import MatronDesignSystem
import MatronModels

// The native item thread's row model, shared by the iPhone's UIKit thread and
// the Mac's AppKit thread: which rows are native cards and which the SwiftUI
// item view draws whole, and the content value whose equality decides when a
// row is measured again. Pure: no UIKit or AppKit.

/// What one native card draws: the item's body or a comment. Equal contents
/// measure and draw the same, so a cached measurement is reused only while
/// its content is.
struct ItemCardContent: Equatable {
    enum Part: Equatable {
        case markdown(String)
        case attachment(TrackerAttachment)
    }

    let row: ItemThreadRow
    let mine: Bool
    /// The body's text and inline attachments in order, then the
    /// attachments no reference placed.
    let parts: [Part]
    /// A reply the agent hasn't got yet draws its delivery line, dimmed.
    let hasDelivery: Bool
    /// The comment's own action buttons, under the card.
    let hasActions: Bool
    /// Everything else the card's hosted pieces (caption, delivery line,
    /// buttons) draw from.
    let hostedSignature: Int
    /// The note of a close or reopen draws the centred line that says so
    /// over its card.
    var hasStatusLine = false
    /// What each markdown part's tracker links point at, keyed by the
    /// part's text: the chips after them. Part of the content, so an answer
    /// landing measures the card again.
    var trackerLinks: [String: TrackerLinkLookups] = [:]
    /// The caption's relative date as drawn ("now", "5 min ago"). The card
    /// hugs its caption, so a date that has grown since the card was
    /// measured ("now" → "12 min ago") measures it again; otherwise the
    /// caption would run past the card's edge.
    var captionDate = ""
    /// The text as written of each markdown part the thread drew with its
    /// `collapsed` code blocks folded or opened (`CollapsedFences`), keyed
    /// by the drawn text: whole-card Copy copies what was written, not the
    /// "Show json" line.
    var unfolded: [String: String] = [:]

    /// The card's text as a whole-card Copy puts it on the pasteboard: its
    /// markdown parts as written, a blank line apart. `nil` when it has no
    /// text (only attachments).
    var copyText: String? {
        let texts = parts.compactMap { part -> String? in
            guard case .markdown(let drawn) = part else { return nil }
            let text = unfolded[drawn] ?? drawn
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }
}

/// One row of the native thread: a card with native text, or a row the
/// existing SwiftUI view draws whole.
enum ItemThreadRowContent: Equatable {
    case card(ItemCardContent)
    case hosted(ItemThreadRow, signature: Int)

    var row: ItemThreadRow {
        switch self {
        case .card(let card): return card.row
        case .hosted(let row, _): return row
        }
    }
}

enum ItemThreadContentBuilder {
    /// The thread's rows as the native thread draws them. `rows` is
    /// `ItemDetailView.threadRows`; a comment that has gone from the model
    /// is dropped.
    ///
    /// `trackerLinks` is `TrackerLinkTitles.lookups(for:)`: what a part's
    /// tracker links are known to point at. `now` is the instant the
    /// captions are drawn against (`ItemDetailView.threadNow`).
    static func contents(rows: [ItemThreadRow], model: ItemDetailView.Model, answersCommentActions: Bool,
                         now: Date = Date(),
                         expandedFences: Set<String> = [],
                         trackerLinks: (String) -> TrackerLinkLookups? = { _ in nil }) -> [ItemThreadRowContent] {
        let cards = cardContents(rows: rows, model: model, answersCommentActions: answersCommentActions)
        let comments = Dictionary(model.comments.map { ($0.id, $0.createdAt) }, uniquingKeysWith: { first, _ in first })
        return cards.map { content in
            guard case .card(var card) = content else { return content }
            let date: Date? = switch card.row {
            case .comment(let id): comments[id]
            default: model.item.createdAt
            }
            if let date { card.captionDate = ItemDetailView.relativeDate(date, now: now) }
            card = folded(card, expanded: expandedFences)
            for case .markdown(let text) in card.parts {
                if let lookups = trackerLinks(text), !lookups.isEmpty { card.trackerLinks[text] = lookups }
            }
            return .card(card)
        }
    }

    /// `card` with each part's `collapsed` code blocks folded, or open when
    /// their id is in `expanded` (`CollapsedFences`). A part's key is the
    /// row's id and the part's place in the card, so the same block stays
    /// open while the thread updates around it.
    /// The code, as written, of the folded block `id` names in `contents`:
    /// what its Copy link copies. Read from the part's original text, since
    /// the drawn text holds only the "Show" line.
    static func foldedCode(_ id: String, in contents: [ItemThreadRowContent]) -> String? {
        for case .card(let card) in contents {
            for (index, part) in card.parts.enumerated() {
                guard case .markdown(let drawn) = part else { continue }
                let key = "\(card.row.id)#\(index)"
                guard id.hasPrefix(key + "/") else { continue }
                return CollapsedFences.code(of: id, key: key, in: card.unfolded[drawn] ?? drawn)
            }
        }
        return nil
    }

    static func folded(_ card: ItemCardContent, expanded: Set<String>) -> ItemCardContent {
        var unfolded = card.unfolded
        var changed = false
        let parts = card.parts.enumerated().map { index, part -> ItemCardContent.Part in
            guard case .markdown(let text) = part, CollapsedFences.mayContain(text) else { return part }
            let drawn = CollapsedFences.present(text, key: "\(card.row.id)#\(index)", expanded: expanded)
            guard drawn != text else { return part }
            unfolded[drawn] = text
            changed = true
            return .markdown(drawn)
        }
        guard changed else { return card }
        var result = ItemCardContent(row: card.row, mine: card.mine, parts: parts, hasDelivery: card.hasDelivery,
                                     hasActions: card.hasActions, hostedSignature: card.hostedSignature)
        result.hasStatusLine = card.hasStatusLine
        result.trackerLinks = card.trackerLinks
        result.captionDate = card.captionDate
        result.unfolded = unfolded
        return result
    }

    private static func cardContents(rows: [ItemThreadRow], model: ItemDetailView.Model,
                                     answersCommentActions: Bool) -> [ItemThreadRowContent] {
        let comments = Dictionary(model.comments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.compactMap { row in
            switch row {
            case .body:
                var hasher = Hasher()
                hasher.combine(model.item.createdBy)
                hasher.combine(model.item.createdAt)
                hasher.combine(model.item.contributor)
                return .card(ItemCardContent(row: row, mine: model.item.isMine,
                                             parts: parts(body: model.item.body, attachments: model.item.attachments),
                                             hasDelivery: false, hasActions: false,
                                             hostedSignature: hasher.finalize()))
            case .comment(let id):
                guard let comment = comments[id] else { return nil }
                guard comment.kind == .status else {
                    let delivery = comment.author == .user ? model.queuedReplies[id] : nil
                    return .card(ItemCardContent(
                        row: row, mine: comment.isMine,
                        parts: parts(body: comment.threadBody, attachments: comment.attachments),
                        hasDelivery: delivery != nil,
                        hasActions: ItemDetailView.offersCommentActions(comment, in: model, answers: answersCommentActions),
                        hostedSignature: signature(of: row, model: model, comment: comment)))
                }
                // A bare status row is one centred line: the SwiftUI row
                // draws it.
                guard !comment.body.isEmpty else {
                    return .hosted(row, signature: signature(of: row, model: model, comment: comment))
                }
                // The note left when closing or reopening is a message
                // like any other, and as long: a card under that line,
                // measured as every card is. It has no delivery line or
                // buttons, and draws only the attachments its text places.
                return .card(ItemCardContent(
                    row: row, mine: comment.isMine,
                    parts: parts(body: comment.body, attachments: comment.attachments, showsTrailing: false),
                    hasDelivery: false, hasActions: false,
                    hostedSignature: signature(of: row, model: model, comment: comment),
                    hasStatusLine: ItemDetailView.statusLine(comment) != nil))
            default:
                return .hosted(row, signature: signature(of: row, model: model, comment: nil))
            }
        }
    }

    static func parts(body: String, attachments: [TrackerAttachment],
                      showsTrailing: Bool = true) -> [ItemCardContent.Part] {
        let split = splitInlineAttachments(body: body, attachments: attachments)
        var parts: [ItemCardContent.Part] = split.segments.compactMap { segment in
            switch segment {
            case .text(let text):
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .markdown(text)
            case .attachment(let attachment):
                return .attachment(attachment)
            }
        }
        if showsTrailing { parts += split.trailing.map { .attachment($0) } }
        return parts
    }

    /// What a hosted row, or a card's hosted pieces, draws from. It only
    /// has to change when their height might: a hosted view on screen
    /// redraws from the live model whatever this says.
    private static func signature(of row: ItemThreadRow, model: ItemDetailView.Model, comment: TrackerComment?) -> Int {
        var hasher = Hasher()
        let item = model.item
        switch row {
        case .header:
            hasher.combine(item.num)
            hasher.combine(item.title)
            hasher.combine(item.kind)
            hasher.combine(item.state)
            hasher.combine(item.resolution)
            hasher.combine(item.awaiting)
            hasher.combine(String(describing: model.context))
            // The phone's header draws the links too.
            hasher.combine(item.links)
        case .meta:
            hasher.combine(item.labels)
            hasher.combine(item.links)
        case .consent:
            hasher.combine(String(describing: model.spawnConsent))
        case .actions:
            hasher.combine(model.actions)
            hasher.combine(model.selectedAction)
            hasher.combine(item.recommendedAction)
            hasher.combine(item.recommendedReason)
            hasher.combine(model.multiSelect)
        case .secret:
            hasher.combine(item.links)
            hasher.combine(item.state)
        case .body, .divider:
            break
        case .comment(let id):
            hasher.combine(comment)
            hasher.combine(model.selectedCommentActions[id])
            hasher.combine(model.commentMultiSelects[id])
            hasher.combine(String(describing: model.queuedReplies[id]))
            hasher.combine(item.state)
            if let convo = comment?.convoID { hasher.combine(model.openableConvoIDs.contains(convo)) }
        case .pending(let id):
            if let pending = model.pending.first(where: { $0.id == id }) {
                hasher.combine(pending.body)
                hasher.combine(pending.attachmentCount)
                hasher.combine(pending.attempts)
                hasher.combine(pending.lastError)
                hasher.combine(pending.attachmentNames)
            }
        case .working:
            hasher.combine(model.working)
        }
        return hasher.finalize()
    }
}
