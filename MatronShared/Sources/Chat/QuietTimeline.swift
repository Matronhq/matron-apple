import Foundation
import MatronEvents

/// The quiet view of a busy agent chat: the user's own messages, the
/// agent's replies to them, and the cards that need the user stay; every
/// run of other rows (bridge notices, replies to room messages, routines
/// and alerts, tool runs, markers) folds into one expandable row.
///
/// Pure: `ChatViewModel` asks `plan(_:)` which rows to hide and what to
/// show in their place, and keeps reading every item for its own captures.
public enum QuietTimeline {
    /// The fold row shown where a run of hidden rows begins.
    public static let foldKind = "quiet_fold"

    public struct Plan: Equatable, Sendable {
        /// Ids of rows that the quiet view hides.
        public var hidden: Set<TimelineItem.ID> = []
        /// The first hidden row of each run → the fold row that replaces it.
        public var folds: [TimelineItem.ID: TimelineItem] = [:]
    }

    public static func plan(_ items: [TimelineItem]) -> Plan {
        var plan = Plan()
        // Old replies carry no turn causes: such a reply counts as the
        // user's when the last input before it was the user's own message,
        // not a bridge notice. Before any input it counts as the user's, so
        // an untagged chat never folds away its replies.
        var lastInputWasUser = true
        var run: [TimelineItem] = []

        func closeRun() {
            guard let first = run.first else { return }
            plan.folds[first.id] = foldItem(for: run)
            run = []
        }

        for item in items {
            switch classify(item, lastInputWasUser: lastInputWasUser) {
            case .skip:
                continue
            case .show(let isUserInput):
                if isUserInput { lastInputWasUser = true }
                closeRun()
            case .hide(let isBackgroundInput):
                if isBackgroundInput { lastInputWasUser = false }
                plan.hidden.insert(item.id)
                run.append(item)
            }
        }
        closeRun()
        return plan
    }

    enum Verdict: Equatable {
        /// Never a row (hidden by every view): leaves a run open.
        case skip
        case show(isUserInput: Bool)
        case hide(isBackgroundInput: Bool)
    }

    static func classify(_ item: TimelineItem, lastInputWasUser: Bool) -> Verdict {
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
            if !item.turnCauses.isEmpty {
                return item.turnCauses.contains(where: \.isFromUser)
                    ? .show(isUserInput: false) : .hide(isBackgroundInput: false)
            }
            return lastInputWasUser ? .show(isUserInput: false) : .hide(isBackgroundInput: false)
        case .askUser, .agentChatRequest, .agentSpawnRequest, .personConsentCard, .itemMarker:
            // Cards the user may need to act on.
            return .show(isUserInput: false)
        case .systemNotice(_, let notice):
            // A queue notice only says the user's own message is waiting;
            // the reply that follows is still to them.
            return .hide(isBackgroundInput: notice.kind != "queue")
        default:
            return .hide(isBackgroundInput: false)
        }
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
