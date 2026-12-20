import Foundation

/// Reply with a quote: one message, or a passage of it, waiting above the
/// message bar to be sent in front of what the user types. The sent text is
/// plain markdown, the same on every app:
///
///     > [box-a, 2:02 PM](matron://convo/<convo>#seq-<seq>)
///     >
///     > The build is ready.
///
///     Ship it.
///
/// The attribution links to the source message, so the agent can read the
/// conversation and the sequence number; the apps draw it as plain text.
public struct ChatQuote: Equatable, Hashable, Sendable, Identifiable {
    /// A whole message quotes at most this many characters.
    public static let wholeMessageChars = 280
    /// A selected passage quotes as selected, up to this many characters.
    public static let passageChars = 2000
    /// The most quotes one message carries.
    public static let maxPerMessage = 3

    public let convoID: String
    public let seq: Int64
    /// Who wrote the quoted message, as the attribution names them.
    public let author: String
    /// The chip's name for them: "You" for the user's own message.
    public let label: String
    /// When the message was sent, as the timeline shows it ("2:02 PM").
    public let time: String
    /// The quoted text, already cut to length.
    public let text: String
    /// Whether this quotes a selected passage rather than a whole message.
    public let passage: Bool
    /// This chip, as opposed to another chip quoting the same text: a send
    /// clears the chips it carried, not one added again since.
    public let occurrence = UUID()

    /// Two quotes of the same text from the same message are one.
    public var id: String { "\(seq):\(text)" }

    /// `nil` when nothing is left to quote once the text is tidied.
    public init?(convoID: String, seq: Int64, author: String, label: String? = nil, time: String,
                 text: String, passage: Bool = false) {
        let cut = Self.excerpt(text, max: passage ? Self.passageChars : Self.wholeMessageChars)
        guard !cut.isEmpty else { return nil }
        self.convoID = convoID
        self.seq = seq
        self.author = author
        self.label = label ?? author
        self.time = time
        self.text = cut
        self.passage = passage
    }

    /// The markdown this quote sends: the linked attribution, a blank quote
    /// line, then the text, escaped so it shows exactly as written.
    public var block: String {
        let head = "> [\(Self.linkText("\(author), \(time)"))](\(Self.link(convoID: convoID, seq: seq)))"
        let lines = text.components(separatedBy: "\n").map { line -> String in
            line.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> \(Self.escapeLine(line))"
        }
        return ([head, ">"] + lines).joined(separator: "\n")
    }

    /// The text a send carries: each quote's block, a blank line between,
    /// then the typed text.
    public static func join(_ quotes: [ChatQuote], typed: String) -> String {
        let body = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return (quotes.map(\.block) + (body.isEmpty ? [] : [body])).joined(separator: "\n\n")
    }

    /// A command (`/compact`, or the `!` form the composer also takes)
    /// goes out exactly as typed: quotes in front of it would hide it from
    /// the agent's command handling.
    public static func isCommand(_ typed: String) -> Bool {
        let start = typed.drop(while: { $0.isWhitespace })
        return start.hasPrefix("/") || start.hasPrefix("!")
    }

    /// The link to a message: its conversation and its sequence number.
    public static func link(convoID: String, seq: Int64) -> String {
        let id = convoID.addingPercentEncoding(withAllowedCharacters: .urlUnreservedAllowed) ?? convoID
        return "matron://convo/\(id)#seq-\(seq)"
    }

    /// What a whole message quotes: its text without markdown markup, and
    /// without the quotes it opened with (a reply quoting a reply quotes
    /// what was said, not what it quoted). A message that is only a quote
    /// is quoted in full.
    public static func plainText(fromMarkdown markdown: String) -> String {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        // A quote marker after at most three spaces: four make indented code.
        let isQuoteLine = { (line: String) -> Bool in
            Self.indentWidth(line) <= 3 && line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix(">")
        }
        let opening = lines.prefix(while: { isQuoteLine($0) || $0.trimmingCharacters(in: .whitespaces).isEmpty })
        let rest = Array(lines.dropFirst(opening.count))
        let kept = rest.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ? rest : lines
        var out: [String] = []
        // The open fence's character and length: only a run of the same
        // character, at least as long and with nothing after it, closes it.
        var fence: (char: Character, count: Int)?
        // Whether a paragraph is open (a four-space indent then continues it
        // rather than starting code), and whether indented code is running
        // (its later lines, and blank lines inside it, stay code).
        var paragraphOpen = false
        var inIndentedCode = false
        for line in kept {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = Self.indentWidth(line)
            if let open = fence {
                // A closing fence: the same character, at least as long,
                // indented three spaces at most, with nothing after it.
                let run = trimmed.prefix(while: { $0 == open.char }).count
                if indent <= 3, run >= open.count, trimmed.dropFirst(run).allSatisfy(\.isWhitespace) {
                    fence = nil
                    paragraphOpen = false
                } else {
                    out.append(line)
                }
                continue
            }
            // Indented code reads as written, markers and all.
            if indent >= 4, !paragraphOpen || inIndentedCode {
                inIndentedCode = true
                out.append(Self.droppingIndent(line, columns: 4))
                continue
            }
            if trimmed.isEmpty {
                paragraphOpen = false
                if inIndentedCode { out.append(""); continue }
            } else {
                inIndentedCode = false
            }
            if indent <= 3, let first = trimmed.first, first == "`" || first == "~" {
                let run = trimmed.prefix(while: { $0 == first }).count
                if run >= 3 { fence = (first, run); paragraphOpen = false; continue }
            }
            var text = Substring(trimmed)
            while text.hasPrefix(">") { text = text.dropFirst().drop(while: { $0 == " " }) }
            // A heading: `#`s after at most three spaces, then a space or
            // the end of the line.
            if indent <= 3, let heading = text.range(of: "^#{1,6}(\\s+|$)", options: .regularExpression) {
                text = text[heading.upperBound...]
                // A heading is one line: indented code may follow it.
                paragraphOpen = false
            } else {
                paragraphOpen = !trimmed.isEmpty
            }
            out.append(inlinePlain(String(text)))
        }
        return out.joined(separator: "\n")
    }

    /// `line` without its first `columns` columns of indentation.
    static func droppingIndent(_ line: String, columns: Int) -> String {
        var width = 0
        var rest = Substring(line)
        while width < columns, let char = rest.first, char == " " || char == "\t" {
            width += char == " " ? 1 : 4 - width % 4
            rest = rest.dropFirst()
        }
        return String(rest)
    }

    /// A line's leading whitespace in columns, a tab reaching the next stop
    /// of four, as CommonMark counts it.
    static func indentWidth(_ line: String) -> Int {
        var width = 0
        for char in line {
            if char == " " { width += 1 } else if char == "\t" { width += 4 - width % 4 } else { break }
        }
        return width
    }

    /// One line's inline markdown (emphasis, code, links) as the words it
    /// shows.
    private static func inlinePlain(_ line: String) -> String {
        guard !line.isEmpty,
              let attributed = try? AttributedString(
                markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return line }
        return String(attributed.characters)
    }

    /// Collapses runs of blank lines, drops trailing spaces and cuts the text
    /// at a word boundary, with an ellipsis, when it is longer than `max`.
    public static func excerpt(_ text: String, max: Int) -> String {
        var clean = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        clean = clean.replacingOccurrences(of: "[^\\S\\n]+\\n", with: "\n", options: .regularExpression)
        clean = clean.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count > max else { return clean }
        let cut = String(clean.prefix(max))
        var kept = cut
        // The last whitespace before the final word, when it leaves most of
        // the text: cut there rather than mid-word.
        if let space = cut.lastIndex(where: { $0.isWhitespace }),
           cut.distance(from: cut.startIndex, to: space) > Int(Double(max) * 0.6) {
            kept = String(cut[..<space])
        }
        while let last = kept.last, last.isWhitespace || ".,;:".contains(last) { kept.removeLast() }
        return kept + "…"
    }

    /// One line of quoted text with every ASCII punctuation character
    /// backslash-escaped (`>` as an entity), so the markdown renderer shows
    /// it as written. Bare web addresses stay raw, so they still link.
    /// Leading spaces go, so an indent never becomes a code block.
    public static func escapeLine(_ line: String) -> String {
        let text = line.trimmingCharacters(in: .whitespaces)
        var out = ""
        var rest = Substring(text)
        while let range = rest.range(of: "(?:https?://|www\\.)[^\\s<>]+", options: [.regularExpression, .caseInsensitive]) {
            out += escape(rest[rest.startIndex..<range.lowerBound]) + rest[range]
            rest = rest[range.upperBound...]
        }
        return out + escape(rest)
    }

    private static func escape(_ part: Substring) -> String {
        var out = ""
        for char in part {
            if char == ">" {
                out += "&gt;"
            } else if char.isASCII, let ascii = char.asciiValue, isASCIIPunctuation(ascii) {
                out += "\\\(char)"
            } else {
                out.append(char)
            }
        }
        return out
    }

    /// `!`…`/`, `:`…`@`, `[`…`` ` ``, `{`…`~`: CommonMark's escapable set.
    private static func isASCIIPunctuation(_ c: UInt8) -> Bool {
        (0x21...0x2F).contains(c) || (0x3A...0x40).contains(c) || (0x5B...0x60).contains(c) || (0x7B...0x7E).contains(c)
    }

    /// Link text can't hold brackets, backslashes or line breaks.
    private static func linkText(_ text: String) -> String {
        text.replacingOccurrences(of: "[\\[\\]\\\\]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

private extension CharacterSet {
    /// RFC 3986 unreserved characters: what `encodeURIComponent` leaves alone
    /// (plus `!*'()`, which it also keeps).
    static let urlUnreservedAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~!*'()")
}

/// What a send carries once its quotes are folded in.
public struct QuotedSend: Equatable, Sendable {
    /// The message text: the quotes' blocks, then the typed text.
    public let text: String
    /// The quotes it carried, to drop once the message is queued.
    public let sent: [ChatQuote]

    public init(text: String, sent: [ChatQuote]) {
        self.text = text
        self.sent = sent
    }
}

/// The quotes waiting above each chat's message bar, by conversation, for
/// as long as the app runs. One message carries up to
/// `ChatQuote.maxPerMessage`.
public struct ChatQuoteLists: Equatable, Sendable {
    public enum AddResult: Equatable, Sendable { case added, duplicate, full }

    private var lists: [String: [ChatQuote]] = [:]

    public init() {}

    public func quotes(in convoID: String) -> [ChatQuote] { lists[convoID] ?? [] }

    public mutating func add(_ quote: ChatQuote) -> AddResult {
        var list = quotes(in: quote.convoID)
        if list.contains(where: { $0.id == quote.id }) { return .duplicate }
        if list.count >= ChatQuote.maxPerMessage { return .full }
        list.append(quote)
        lists[quote.convoID] = list
        return .added
    }

    public mutating func remove(_ quote: ChatQuote) {
        guard var list = lists[quote.convoID] else { return }
        list.removeAll { $0.id == quote.id }
        lists[quote.convoID] = list.isEmpty ? nil : list
    }

    /// Removes the newest quote in `convoID` (Esc in the field); false when
    /// there is none.
    @discardableResult
    public mutating func removeLast(in convoID: String) -> Bool {
        guard var list = lists[convoID], !list.isEmpty else { return false }
        list.removeLast()
        lists[convoID] = list.isEmpty ? nil : list
        return true
    }

    /// What sending `typed` in `convoID` carries: the waiting quotes and the
    /// typed text, or the typed text alone for a slash command (the quotes
    /// then wait for the next message).
    public func send(_ typed: String, in convoID: String) -> QuotedSend {
        let waiting = quotes(in: convoID)
        guard !waiting.isEmpty, !ChatQuote.isCommand(typed) else { return QuotedSend(text: typed, sent: []) }
        return QuotedSend(text: ChatQuote.join(waiting, typed: typed), sent: waiting)
    }

    /// After a send: drops the quotes it carried, keeping any added while it
    /// was on its way.
    public mutating func clear(_ sent: [ChatQuote], in convoID: String) {
        guard !sent.isEmpty, var list = lists[convoID] else { return }
        list.removeAll { quote in sent.contains(where: { $0.occurrence == quote.occurrence }) }
        lists[convoID] = list.isEmpty ? nil : list
    }

    /// Sign-out or an account switch: every list goes.
    public mutating func removeAll() { lists.removeAll() }
}
