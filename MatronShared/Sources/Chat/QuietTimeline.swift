import Foundation
import MatronEvents
import MatronJournal

/// The quiet view of a busy agent chat: the user's own messages, the
/// agent's real answers and the cards that need the user stay; every run
/// of other rows (bridge notices, tool runs, markers, one-line sign-offs,
/// routine and alert replies that say nothing new) folds into one
/// expandable row.
///
/// Which replies stay, checked in this order:
/// 1. a reply in a turn the user started (their message, their reply or
///    tap on a tracker item) or a helper room started (`Rooms`): always;
/// 2. a picture, a file or a briefing: always;
/// 3. a reply in a turn only routines and alerts started: when it has a
///    link or asks a question;
/// 4. any other reply (after a room message, a reminder, a session start,
///    a carry-on, a cause the app cannot read): unless the whole of it is
///    a sign-off ("Got it.", "Noted, thanks.").
/// An empty text folds whatever started its turn. A reply the rule cannot
/// place is shown.
///
/// Pure: `ChatViewModel` asks `plan(_:rooms:)` which rows to hide and what
/// to show in their place, and keeps reading every item for its own
/// captures.
public enum QuietTimeline {
    /// The fold row shown where a run of hidden rows begins.
    public static let foldKind = "quiet_fold"

    public struct Plan: Equatable, Sendable {
        /// Ids of rows that the quiet view hides.
        public var hidden: Set<TimelineItem.ID> = []
        /// The first hidden row of each run → the fold row that replaces it.
        public var folds: [TimelineItem.ID: TimelineItem] = [:]
    }

    /// The rooms the quiet view's chat opened, from the room list, for
    /// telling its helper rooms apart: a room this chat's agent opened with
    /// sessions it started. A helper works on the user's request, so what
    /// it sends back is an answer to the user.
    public struct Rooms: Equatable, Sendable {
        /// The conversation the quiet view is on.
        public var convoID: String
        /// Room id → its members' conversation ids, the one that opened it
        /// first.
        public var members: [String: [String]]

        public init(convoID: String, members: [String: [String]] = [:]) {
            self.convoID = convoID
            self.members = members
        }

        /// The helper rooms: every room a session start in this chat opened
        /// (`linked`), and every room this chat opened whose other members
        /// are all sessions it started (`started`). A room that cannot be
        /// placed is not one.
        func helperRooms(started: Set<String>, linked: Set<String>) -> Set<String> {
            var out = linked
            for (room, convos) in members where convos.count >= 2 && convos[0] == convoID {
                if convos.dropFirst().allSatisfy(started.contains) { out.insert(room) }
            }
            return out
        }
    }

    /// `Rooms` for the chat `convoID`, live from the store's room list.
    public static func roomsStream(store: JournalStore, convoID: String) -> AsyncStream<Rooms> {
        AsyncStream { continuation in
            let task = Task {
                var last: Rooms?
                for await rows in store.missionRoomsStream() {
                    var rooms = Rooms(convoID: convoID)
                    for row in rows {
                        guard let ids = try? JSONDecoder().decode([String].self, from: Data(row.participantConvos.utf8)),
                              ids.count >= 2, ids[0] == convoID else { continue }
                        rooms.members[row.id] = ids
                    }
                    if rooms != last {
                        last = rooms
                        continuation.yield(rooms)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// What the last input before an untagged reply was.
    enum LastInput: Equatable {
        case user
        /// A routine firing or an alert.
        case scheduled
        /// Any other bridge notice: a room message, a session start…
        case background
    }

    public static func plan(_ items: [TimelineItem], rooms: Rooms? = nil) -> Plan {
        var plan = Plan()
        let helperRooms = helperRooms(items, rooms: rooms)
        // Old replies carry no turn causes: such a reply is placed by the
        // last input before it. Before any input it counts as the user's,
        // so an untagged chat never folds away its replies.
        var lastInput = LastInput.user
        var run: [TimelineItem] = []

        func closeRun() {
            guard let first = run.first else { return }
            plan.folds[first.id] = foldItem(for: run)
            run = []
        }

        for item in items {
            switch classify(item, lastInput: lastInput, helperRooms: helperRooms) {
            case .skip:
                continue
            case .show(let isUserInput):
                if isUserInput { lastInput = .user }
                closeRun()
            case .hide(let input):
                if let input { lastInput = input }
                plan.hidden.insert(item.id)
                run.append(item)
            }
        }
        closeRun()
        return plan
    }

    /// The helper rooms of the chat `items` belong to: the rooms its
    /// session starts opened, plus what the room list adds.
    static func helperRooms(_ items: [TimelineItem], rooms: Rooms?) -> Set<String> {
        var started: Set<String> = []
        var linked: Set<String> = []
        for item in items {
            guard case .spawnOutcomeRow(_, let outcome) = item.kind, outcome.kind == .started else { continue }
            if let child = outcome.childConvoID { started.insert(child) }
            if let room = outcome.roomID { linked.insert(room) }
        }
        return rooms?.helperRooms(started: started, linked: linked) ?? linked
    }

    enum Verdict: Equatable {
        /// Never a row (hidden by every view): leaves a run open.
        case skip
        case show(isUserInput: Bool)
        /// `input`: what this row makes the last input, when it is one.
        case hide(input: LastInput?)
    }

    static func classify(_ item: TimelineItem, lastInput: LastInput, helperRooms: Set<String> = []) -> Verdict {
        switch item.kind {
        case .stateChange, .askUserAnswer, .activityIndicator:
            return .skip
        default:
            break
        }
        if item.isOwn { return .show(isUserInput: true) }
        if item.isEphemeralStreamingPlaceholder { return .show(isUserInput: false) }
        switch item.kind {
        case .text, .image, .file:
            let start = turnStart(of: item, lastInput: lastInput, helperRooms: helperRooms)
            // A tagged answer to the user: an untagged reply after it is
            // part of the same answer.
            let answersUser = start == .user && (!item.turnCauses.isEmpty || item.isRelayedAnswer)
            guard case .text(let body, _) = item.kind, !item.isBriefing else { return .show(isUserInput: answersUser) }
            // An empty text has nothing in it to lose, whoever it is to.
            if body.allSatisfy(\.isWhitespace) { return .hide(input: answersUser ? .user : nil) }
            if start == .user { return .show(isUserInput: answersUser) }
            let shown = start == .scheduled ? hasLinkOrQuestion(body) : !isSignOff(body)
            return shown ? .show(isUserInput: false) : .hide(input: nil)
        case .askUser, .agentChatRequest, .agentSpawnRequest, .personConsentCard, .itemMarker:
            // Cards the user may need to act on.
            return .show(isUserInput: false)
        case .systemNotice(_, let notice):
            switch notice.kind {
            // A queue notice only says the user's own message is waiting;
            // the reply that follows is still to them.
            case "queue": return .hide(input: nil)
            case "routine", "alert": return .hide(input: .scheduled)
            default: return .hide(input: .background)
            }
        default:
            return .hide(input: nil)
        }
    }

    /// What started the turn a reply belongs to. Several things can start
    /// one turn: the user's part wins, then anything that is not a routine
    /// or an alert. A reply relayed for one of the user's messages is the
    /// user's whatever started its turn.
    static func turnStart(of item: TimelineItem, lastInput: LastInput, helperRooms: Set<String>) -> LastInput {
        if item.isRelayedAnswer { return .user }
        let causes = item.turnCauses
        if causes.isEmpty { return lastInput }
        if causes.contains(where: { $0.isFromUser || $0.roomID.map(helperRooms.contains) == true }) { return .user }
        return causes.allSatisfy(\.isScheduled) ? .scheduled : .background
    }

    // MARK: - What a reply says

    /// One phrase that only acknowledges. "Nothing needs <name>" captures
    /// the name, which must be capitalised (`isSignOff`).
    static let signOffPhrase = #"nothing (?:else needs you|needs (?:you|([\p{L}][\p{L}'’–-]*))|to do|(?:more )?to reply)"#
        + "|no (?:reply|action) needed|noted|got it|understood|thanks|still waiting|no change"

    /// The whole of a sign-off: one phrase, or two joined by punctuation, a
    /// dash or "and", with closing full stops or exclamation marks.
    static let signOffPattern: NSRegularExpression = {
        let pattern = "^(?:\(signOffPhrase))(?:[ \\t]*(?:[,;.!]|[–—]|\\band\\b)[ \\t]*(?:\(signOffPhrase)))?[.!…]*$"
        // The pattern is a constant: it compiles or the tests fail.
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// A sign-off: at most 140 characters, all of it one or two
    /// acknowledging phrases ("Got it.", "Noted, thanks.", "Nothing needs
    /// you."). The whole text must match, so news after the phrase ("Got
    /// it, the build failed."), a link or a question makes it a real reply.
    static func isSignOff(_ body: String) -> Bool {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf16.count <= 140 else { return false }
        let whole = NSRange(text.startIndex..., in: text)
        guard let match = signOffPattern.firstMatch(in: text, options: [], range: whole) else { return false }
        // "Nothing needs Alice" is a sign-off; "nothing needs fixing" is news.
        for group in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: group), in: text), let first = text[range].first else { continue }
            if !first.isUppercase { return false }
        }
        return true
    }

    /// Whether a reply carries a link or asks something.
    static func hasLinkOrQuestion(_ body: String) -> Bool {
        if body.contains(where: { $0 == "?" || $0 == "\u{FF1F}" || $0 == "\u{061F}" }) { return true }
        if ["](", "][", "]:"].contains(where: body.contains) { return true }
        let lowered = body.lowercased()
        return ["://", "mailto:", "www."].contains(where: lowered.contains)
    }

    // MARK: - The fold row

    static func foldItem(for run: [TimelineItem]) -> TimelineItem {
        let first = run[0]
        let notice = SystemNoticeEvent(
            kind: foldKind,
            icon: "⋯",
            summary: summary(for: run),
            body: run.map(line(for:)).joined(separator: "\n"))
        return TimelineItem(
            id: "quiet-fold:\(first.id)",
            sender: first.sender,
            timestamp: first.timestamp,
            kind: .systemNotice(eventID: "quiet-fold:\(first.id)", notice),
            isOwn: false)
    }

    /// "5 background events: 2 room messages, 2 alerts, 1 reply".
    static func summary(for run: [TimelineItem]) -> String {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for item in run {
            let c = category(of: item)
            if counts[c] == nil { order.append(c) }
            counts[c, default: 0] += 1
        }
        let parts = order.map { c -> String in
            let n = counts[c] ?? 0
            return "\(n) \(n == 1 ? c : plural(c))"
        }
        let total = run.count == 1 ? "1 background event" : "\(run.count) background events"
        return "\(total): " + parts.joined(separator: ", ")
    }

    static func category(of item: TimelineItem) -> String {
        switch item.kind {
        case .systemNotice(_, let notice):
            switch notice.kind {
            case "room": return "room message"
            case "alert": return "alert"
            case "routine": return "routine"
            case "queue": return "queue notice"
            case "spawn": return "session start"
            case "consent", "invite": return "request"
            default: return "notice"
            }
        case .text, .image, .file: return "reply"
        case .toolCall, .diff, .toolStreamLive: return "tool run"
        default: return "update"
        }
    }

    static func plural(_ noun: String) -> String {
        noun.hasSuffix("y") && !noun.hasSuffix("ay") ? String(noun.dropLast()) + "ies" : noun + "s"
    }

    private static let timeFormat: Date.FormatStyle = .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)

    /// One line per hidden row in the fold's expanded text.
    static func line(for item: TimelineItem) -> String {
        let time = item.timestamp.formatted(timeFormat)
        let text: String
        switch item.kind {
        case .systemNotice(_, let notice): text = "\(notice.icon) \(notice.summary)"
        case .text(let body, _): text = "💬 " + firstLine(body)
        case .image: text = "🖼 Image"
        case .file(_, let filename, _, _, _, _): text = "📎 \(filename)"
        case .toolCall(_, let evt): text = "⚙️ \(firstLine(evt.commandString ?? "Tool run"))"
        case .diff: text = "✏️ File edit"
        default: text = "• Update"
        }
        return "\(time)  \(text)"
    }

    static func firstLine(_ s: String, max: Int = 140) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > max ? String(line.prefix(max - 1)) + "…" : line
    }
}
