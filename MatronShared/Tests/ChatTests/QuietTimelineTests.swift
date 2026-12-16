import XCTest
import MatronEvents
import MatronJournal
@testable import MatronChat

final class QuietTimelineTests: XCTestCase {
    private var seq = 0
    private func next() -> String { seq += 1; return String(seq) }

    private func own(_ text: String) -> TimelineItem {
        TimelineItem(id: next(), sender: "alice", timestamp: Date(timeIntervalSince1970: Double(seq * 60)),
                     kind: .text(body: text, formattedHTML: nil), isOwn: true)
    }

    private func reply(_ text: String, causes: [TurnCause] = []) -> TimelineItem {
        TimelineItem(id: next(), sender: "box-a", timestamp: Date(timeIntervalSince1970: Double(seq * 60)),
                     kind: .text(body: text, formattedHTML: nil), isOwn: false, turnCauses: causes)
    }

    private func notice(_ kind: String, _ summary: String) -> TimelineItem {
        let id = next()
        return TimelineItem(id: id, sender: "box-a", timestamp: Date(timeIntervalSince1970: Double(seq * 60)),
                            kind: .systemNotice(eventID: id, SystemNoticeEvent(kind: kind, icon: "💬", summary: summary, body: "")),
                            isOwn: false)
    }

    private func visibleIDs(_ items: [TimelineItem]) -> [String] {
        let plan = QuietTimeline.plan(items)
        return items.compactMap { item in
            guard plan.hidden.contains(item.id) else { return item.id }
            return plan.folds[item.id]?.id
        }
    }

    func testTaggedRepliesShowOnlyWhenTheUserStartedTheTurn() {
        let ask = own("Why was the backup late?")
        let answer = reply("The disk check ran long.", causes: [TurnCause(kind: "user_message", ref: "c:1")])
        let room = notice("room", "infra desk: backup at 61%")
        let roomReply = reply("The backup is still running.", causes: [TurnCause(kind: "room_message", ref: "room:r@4")])
        let tap = reply("Merged.", causes: [TurnCause(kind: "item_tap", ref: "item:9@2026-01-01T00:00:00.000Z")])
        XCTAssertEqual(visibleIDs([ask, answer, room, roomReply, tap]),
                       [ask.id, answer.id, "quiet-fold:\(room.id)", tap.id])
    }

    func testAMergedTurnWithAUserCauseShows() {
        let r = reply("Both done.", causes: [TurnCause(kind: "room_message"), TurnCause(kind: "user_message", ref: "c:3")])
        XCTAssertEqual(visibleIDs([r]), [r.id])
    }

    func testUntaggedRepliesFollowTheLastInput() {
        let ask = own("Book a call")
        let a1 = reply("Booked.")
        let alert = notice("alert", "RESOLVED disk space")
        let a2 = reply("The alert resolved.")
        let ask2 = own("Thanks")
        let a3 = reply("You're welcome.")
        XCTAssertEqual(visibleIDs([ask, a1, alert, a2, ask2, a3]),
                       [ask.id, a1.id, "quiet-fold:\(alert.id)", ask2.id, a3.id])
    }

    func testAQueueNoticeDoesNotTakeAnUntaggedReplyAwayFromTheUser() {
        let ask = own("Status?")
        let queued = notice("queue", "Queued: this chat is mid-turn.")
        let answer = reply("All green.")
        XCTAssertEqual(visibleIDs([ask, queued, answer]), [ask.id, "quiet-fold:\(queued.id)", answer.id])
    }

    func testUntaggedRepliesBeforeAnyInputShow() {
        let r = reply("Hello.")
        XCTAssertEqual(visibleIDs([r]), [r.id])
    }

    func testOneFoldPerRunWithASummaryAndOneLinePerRow() throws {
        let ask = own("Status?")
        let n1 = notice("room", "desk: done")
        let n2 = notice("room", "desk: also done")
        let n3 = notice("alert", "RESOLVED x")
        let r = reply("Noted.", causes: [TurnCause(kind: "alert")])
        let items = [ask, n1, n2, n3, r]
        let plan = QuietTimeline.plan(items)
        XCTAssertEqual(plan.hidden, [n1.id, n2.id, n3.id, r.id])
        XCTAssertEqual(plan.folds.count, 1)
        let fold = try XCTUnwrap(plan.folds[n1.id])
        guard case .systemNotice(_, let notice) = fold.kind else { return XCTFail("fold must be a notice row") }
        XCTAssertEqual(notice.kind, QuietTimeline.foldKind)
        XCTAssertEqual(notice.summary, "4 background events: 2 room messages, 1 alert, 1 reply")
        XCTAssertEqual(notice.body.split(separator: "\n").count, 4)
        XCTAssertTrue(notice.body.contains("💬 Noted."))
    }

    func testCardsThatNeedTheUserStayAndSplitTheRun() {
        let n1 = notice("routine", "nightly sweep")
        let card = TimelineItem(id: next(), sender: "box-a", timestamp: Date(),
                                kind: .askUser(eventID: "x", AskUserEvent(prompt: "Go?", kind: .boolean, expiresAt: nil)), isOwn: false)
        let n2 = notice("queue", "Queued")
        XCTAssertEqual(visibleIDs([n1, card, n2]), ["quiet-fold:\(n1.id)", card.id, "quiet-fold:\(n2.id)"])
    }

    func testHiddenEverywhereRowsDoNotSplitARun() {
        let n1 = notice("room", "a")
        let state = TimelineItem(id: next(), sender: "x", timestamp: Date(), kind: .stateChange(text: ""), isOwn: false)
        let n2 = notice("room", "b")
        let plan = QuietTimeline.plan([n1, state, n2])
        XCTAssertEqual(plan.folds.count, 1)
        XCTAssertFalse(plan.hidden.contains(state.id))
    }

    func testPlural() {
        XCTAssertEqual(QuietTimeline.plural("reply"), "replies")
        XCTAssertEqual(QuietTimeline.plural("alert"), "alerts")
    }
}

final class TurnCauseTests: XCTestCase {
    func testParseListKeepsKindAndRefAndDropsJunk() {
        let parsed = TurnCause.parseList([
            ["kind": "user_message", "ref": "c1:42"],
            ["kind": "alert"],
            ["ref": "no kind"],
            "not a dict",
        ])
        XCTAssertEqual(parsed, [TurnCause(kind: "user_message", ref: "c1:42"), TurnCause(kind: "alert")])
        XCTAssertEqual(TurnCause.parseList(nil), [])
        XCTAssertEqual(TurnCause.parseList("x"), [])
    }

    func testUserMessageSeq() {
        XCTAssertEqual(TurnCause(kind: "user_message", ref: "c1:42").userMessageSeq(in: "c1"), 42)
        XCTAssertNil(TurnCause(kind: "user_message", ref: "c2:42").userMessageSeq(in: "c1"))
        XCTAssertNil(TurnCause(kind: "room_message", ref: "c1:42").userMessageSeq(in: "c1"))
    }

    func testMapperReadsTurnCausesOnRepliesOnly() throws {
        func map(_ payload: [String: Any]) -> TimelineItem? {
            JournalTimelineMapper.timelineItem(
                from: JournalEvent(seq: 5, convoID: "c1", ts: Date(timeIntervalSince1970: 1), sender: "agent:box-a",
                                   type: JournalEventType.text,
                                   payloadData: try! JSONSerialization.data(withJSONObject: payload)),
                ownSender: "user:alice", serverURL: URL(string: "https://j")!)
        }
        let r = try XCTUnwrap(map(["body": "hi", "from": "assistant",
                                   "turn_causes": [["kind": "user_message", "ref": "c1:4"]]]))
        XCTAssertEqual(r.turnCauses, [TurnCause(kind: "user_message", ref: "c1:4")])
        let n = try XCTUnwrap(map(["body": "x", "notice": ["kind": "room", "summary": "s"],
                                   "turn_causes": [["kind": "user_message"]]]))
        XCTAssertEqual(n.turnCauses, [])
    }
}
