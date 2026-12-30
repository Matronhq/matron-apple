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

    private func reply(_ text: String, causes: [TurnCause] = [], relayed: Bool = false) -> TimelineItem {
        TimelineItem(id: next(), sender: "box-a", timestamp: Date(timeIntervalSince1970: Double(seq * 60)),
                     kind: .text(body: text, formattedHTML: nil), isOwn: false, turnCauses: causes,
                     isRelayedAnswer: relayed)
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

    private func media(_ kind: TimelineItem.Kind, causes: [TurnCause] = []) -> TimelineItem {
        TimelineItem(id: next(), sender: "box-a", timestamp: Date(timeIntervalSince1970: Double(seq * 60)),
                     kind: kind, isOwn: false, turnCauses: causes)
    }

    private func started(room: String? = nil, child: String? = nil) -> TimelineItem {
        let id = next()
        return TimelineItem(id: id, sender: "journal", timestamp: Date(timeIntervalSince1970: Double(seq * 60)),
                            kind: .spawnOutcomeRow(eventID: id, SpawnOutcome(requestID: "req-\(id)", outcome: "started",
                                                                              roomID: room, childConvoID: child)),
                            isOwn: false)
    }

    func testTaggedRepliesShowWhenTheUserStartedTheTurn() {
        let ask = own("Why was the backup late?")
        let answer = reply("Got it.", causes: [TurnCause(kind: "user_message", ref: "c:1")])
        let itemReply = reply("Noted.", causes: [TurnCause(kind: "item_reply", ref: "item:9@2026-01-01T00:00:00.000Z")])
        let tap = reply("Thanks.", causes: [TurnCause(kind: "item_tap", ref: "item:9@2026-01-01T00:00:00.000Z")])
        XCTAssertEqual(visibleIDs([ask, answer, itemReply, tap]), [ask.id, answer.id, itemReply.id, tap.id])
    }

    func testAReplyAfterARoomMessageReminderSessionStartOrCarryOnShows() {
        for kind in ["room_message", "reminder", "spawn_outcome", "carry_on", "handoff", "other", "integration", "a_new_kind"] {
            let r = reply("The infra desk says the backup finished at 61 GB.", causes: [TurnCause(kind: kind)])
            XCTAssertEqual(visibleIDs([r]), [r.id], kind)
        }
    }

    func testASignOffAfterABackgroundTurnFolds() {
        let room = notice("room", "infra desk: backup done")
        let signOffs = ["Got it.", "Nothing needs you.", "Noted, thanks.", "  Understood.  "].map {
            reply($0, causes: [TurnCause(kind: "room_message", ref: "room:r@4")])
        }
        XCTAssertEqual(visibleIDs([room] + signOffs), ["quiet-fold:\(room.id)"])
    }

    func testEverySignOffPhraseFolds() {
        for phrase in ["Nothing else needs you", "Nothing needs you", "Nothing needs Alice", "Nothing needs Mary-Jane",
                       "Nothing to do", "Nothing to reply", "Nothing more to reply", "No reply needed",
                       "No action needed", "Noted", "Got it", "Understood", "Thanks", "Still waiting", "No change"] {
            XCTAssertTrue(QuietTimeline.isSignOff(phrase), phrase)
            XCTAssertTrue(QuietTimeline.isSignOff(phrase.uppercased().replacingOccurrences(of: "ALICE", with: "Alice")
                .replacingOccurrences(of: "MARY-JANE", with: "Mary-Jane") + "."), phrase)
            XCTAssertTrue(QuietTimeline.isSignOff("  " + phrase + "!…\n"), phrase)
            XCTAssertFalse(QuietTimeline.isSignOff(phrase + "?"), phrase)
            XCTAssertFalse(QuietTimeline.isSignOff(phrase + ", the build failed."), phrase)
        }
    }

    func testTwoSignOffPhrasesFoldAndThreeShow() {
        for text in ["Got it, thanks.", "Noted and understood.", "Got it — thanks", "Noted; no change.",
                     "Thanks. Nothing needs you.", "Got it! Thanks!", "Noted – still waiting…"] {
            XCTAssertTrue(QuietTimeline.isSignOff(text), text)
        }
        XCTAssertFalse(QuietTimeline.isSignOff("Got it, noted, thanks."))
        XCTAssertFalse(QuietTimeline.isSignOff("Got it thanks"))
    }

    func testNewsAfterASignOffPhraseShows() {
        for text in ["Got it — the review is READY at 85b3b551.",
                     "Noted: the backup failed again on box-a.",
                     "OK, the pull request merged and main is green.",
                     "All clear on box-a: disk at 40%.",
                     "Got it, the build failed.",
                     "Got it?",
                     "Noted, see https://example.com/report",
                     "The backup is still running.",
                     "Nothing needs fixing",
                     "nothing needs alice",
                     "Got it.\nThe disk check ran long.",
                     "OK"] {
            XCTAssertFalse(QuietTimeline.isSignOff(text), text)
            let r = reply(text, causes: [TurnCause(kind: "room_message", ref: "room:r@4")])
            XCTAssertEqual(visibleIDs([r]), [r.id], text)
        }
    }

    func testAnEmptyTextFoldsWhateverStartedItsTurn() {
        let ask = own("Status?")
        let empties = [
            reply("", causes: [TurnCause(kind: "user_message", ref: "c:1")]),
            reply("  \n\t", causes: [TurnCause(kind: "room_message", ref: "room:r@4")]),
            reply("", causes: [TurnCause(kind: "routine")]),
            reply(" "),
        ]
        XCTAssertEqual(visibleIDs([ask] + empties), [ask.id, "quiet-fold:\(empties[0].id)"])
    }

    func testAPictureFileOrBriefingWithNoTextStillShows() {
        let fired = notice("routine", "nightly sweep")
        let picture = media(.image(url: nil, caption: nil, sizeBytes: nil, expired: false), causes: [TurnCause(kind: "routine")])
        let file = media(.file(url: nil, filename: "report.pdf", caption: "", sizeBytes: nil, expired: false, contentType: nil),
                         causes: [TurnCause(kind: "room_message", ref: "room:r@4")])
        let briefing = TimelineItem(id: next(), sender: "journal", timestamp: Date(timeIntervalSince1970: 1),
                                    kind: .text(body: "", formattedHTML: nil), isOwn: false, isBriefing: true)
        XCTAssertEqual(visibleIDs([fired, picture, file, briefing]),
                       ["quiet-fold:\(fired.id)", picture.id, file.id, briefing.id])
    }

    func testASignOffIsAtMost140Characters() {
        let dots = String(repeating: ".", count: 134)
        XCTAssertTrue(QuietTimeline.isSignOff("Got it" + dots))
        XCTAssertFalse(QuietTimeline.isSignOff("Got it" + dots + "."))
    }

    func testLinksAndQuestions() {
        for text in ["See https://example.com", "ssh://box-a/repo", "Write to mailto:alice@example.com",
                     "The [report](reports/7) is in.", "The [report][1] is in.", "[1]: reports/7", "www.example.com",
                     "Close them?", "Close them？", "هل انتهى؟"] {
            XCTAssertTrue(QuietTimeline.hasLinkOrQuestion(text), text)
        }
        XCTAssertFalse(QuietTimeline.hasLinkOrQuestion("Swept 14 sessions [all healthy]. Nothing changed: see above."))
    }

    func testARoutineOrAlertReplyShowsOnlyWithALinkOrAQuestion() {
        for kind in ["routine", "alert"] {
            let fired = notice(kind, "nightly sweep")
            let plain = reply("Swept 14 sessions. All of them are healthy and nothing changed.", causes: [TurnCause(kind: kind)])
            let link = reply("The sweep found a failed build: https://example.com/builds/7", causes: [TurnCause(kind: kind)])
            let question = reply("Two sessions are idle. Close them?", causes: [TurnCause(kind: kind)])
            XCTAssertEqual(visibleIDs([fired, plain, link, question]), ["quiet-fold:\(fired.id)", link.id, question.id], kind)
        }
    }

    func testARoutineTurnThatAlsoTookARoomMessageCountsAsBackground() {
        let r = reply("The desk finished the export.", causes: [TurnCause(kind: "routine"), TurnCause(kind: "room_message", ref: "room:r@2")])
        XCTAssertEqual(visibleIDs([r]), [r.id])
    }

    func testAMalformedCauseBesideARoutineCountsAsBackground() {
        let causes = TurnCause.parseList([["kind": "routine", "ref": "routine:sweep@x"], ["ref": "no kind"]])
        let plain = reply("Swept 14 sessions. All healthy.", causes: causes)
        let signOff = reply("Noted.", causes: causes)
        XCTAssertEqual(visibleIDs([plain, signOff]), [plain.id, "quiet-fold:\(signOff.id)"])
    }

    func testAnUntaggedReplyAfterATaggedAnswerToTheUserIsPartOfIt() {
        let room = notice("room", "desk: done")
        let answer = reply("Here is what the desk found.", causes: [TurnCause(kind: "user_message", ref: "c:1")])
        let more = reply("Noted.")
        let fired = notice("routine", "nightly sweep")
        let swept = reply("Noted.")
        XCTAssertEqual(visibleIDs([room, answer, more, fired, swept]),
                       ["quiet-fold:\(room.id)", answer.id, more.id, "quiet-fold:\(fired.id)"])
    }

    func testPicturesAndFilesAlwaysShow() {
        let fired = notice("routine", "nightly sweep")
        let picture = media(.image(url: nil, caption: nil, sizeBytes: nil, expired: false), causes: [TurnCause(kind: "routine")])
        let file = media(.file(url: nil, filename: "report.pdf", caption: nil, sizeBytes: nil, expired: false, contentType: nil),
                         causes: [TurnCause(kind: "alert")])
        let untagged = media(.image(url: nil, caption: nil, sizeBytes: nil, expired: false))
        XCTAssertEqual(visibleIDs([fired, picture, file, untagged]),
                       ["quiet-fold:\(fired.id)", picture.id, file.id, untagged.id])
    }

    func testBriefingsAlwaysShow() {
        let fired = notice("routine", "morning briefing")
        let briefing = TimelineItem(id: next(), sender: "journal", timestamp: Date(timeIntervalSince1970: 1),
                                    kind: .text(body: "Overnight: three builds passed.", formattedHTML: nil),
                                    isOwn: false, isBriefing: true)
        XCTAssertEqual(visibleIDs([fired, briefing]), ["quiet-fold:\(fired.id)", briefing.id])
    }

    func testAReplyToAHelperRoomCountsAsTheUsers() {
        let rooms = QuietTimeline.Rooms(
            convoID: "coord",
            members: ["helper": ["coord", "child"], "mixed": ["coord", "child", "session"],
                      "other": ["coord", "session"], "theirs": ["child", "coord"]])
        let outcome = started(room: "linked", child: "child")
        func after(_ room: String) -> TimelineItem {
            reply("Got it.", causes: [TurnCause(kind: "room_message", ref: "room:\(room)@7-9")])
        }
        let linked = after("linked"), helper = after("helper"), mixed = after("mixed")
        let other = after("other"), theirs = after("theirs"), unknown = after("unknown")
        let items = [outcome, linked, helper, mixed, other, theirs, unknown]
        let plan = QuietTimeline.plan(items, rooms: rooms)
        XCTAssertEqual(plan.hidden, [outcome.id, mixed.id, other.id, theirs.id, unknown.id])
        // Without the room list, only the room the session start opened.
        XCTAssertEqual(QuietTimeline.plan(items).hidden,
                       [outcome.id, helper.id, mixed.id, other.id, theirs.id, unknown.id])
    }

    func testAHelperRoomReplyShowsEvenInARoutineTurn() {
        let outcome = started(room: "linked")
        let r = reply("Swept.", causes: [TurnCause(kind: "routine"), TurnCause(kind: "room_message", ref: "room:linked#key-12345678")])
        XCTAssertFalse(QuietTimeline.plan([outcome, r]).hidden.contains(r.id))
    }

    func testAMergedTurnWithAUserCauseShows() {
        let r = reply("Got it.", causes: [TurnCause(kind: "routine"), TurnCause(kind: "user_message", ref: "c:3")])
        XCTAssertEqual(visibleIDs([r]), [r.id])
    }

    func testUntaggedRepliesFollowTheLastInput() {
        let ask = own("Book a call")
        let a1 = reply("Got it.")
        let alert = notice("alert", "RESOLVED disk space")
        let a2 = reply("The alert resolved.")
        let a3 = reply("The disk is full again. Clear the cache?")
        let room = notice("room", "desk: done")
        let a4 = reply("The desk finished the export.")
        let a5 = reply("Noted.")
        let ask2 = own("Thanks")
        let a6 = reply("Noted.")
        XCTAssertEqual(visibleIDs([ask, a1, alert, a2, a3, room, a4, a5, ask2, a6]),
                       [ask.id, a1.id, "quiet-fold:\(alert.id)", a3.id, "quiet-fold:\(room.id)", a4.id,
                        "quiet-fold:\(a5.id)", ask2.id, a6.id])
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

    /// A sign-off relayed for the user's message shows, though the room it
    /// came through is not a helper room; the same reply without the mark
    /// folds.
    func testARelayedAnswerShowsEvenAsASignOff() {
        func signOff(relayed: Bool) -> TimelineItem {
            reply("Got it.", causes: [TurnCause(kind: "room_message", ref: "room:room-9@4")], relayed: relayed)
        }
        let relayed = signOff(relayed: true)
        XCTAssertEqual(QuietTimeline.classify(relayed, lastInput: .background), .show(isUserInput: true))
        XCTAssertEqual(QuietTimeline.classify(relayed, lastInput: .scheduled), .show(isUserInput: true))
        XCTAssertEqual(QuietTimeline.classify(signOff(relayed: false), lastInput: .background), .hide(input: nil))
    }
}

final class TurnCauseTests: XCTestCase {
    func testParseListKeepsKindAndRefAndMarksJunk() {
        let parsed = TurnCause.parseList([
            ["kind": "user_message", "ref": "c1:42"],
            ["kind": "alert"],
            ["ref": "no kind"],
            "not a dict",
        ])
        XCTAssertEqual(parsed, [TurnCause(kind: "user_message", ref: "c1:42"), TurnCause(kind: "alert"),
                                TurnCause(kind: TurnCause.malformedKind), TurnCause(kind: TurnCause.malformedKind)])
        XCTAssertEqual(TurnCause.parseList(nil), [])
        XCTAssertEqual(TurnCause.parseList("x"), [])
    }

    func testRoomID() {
        XCTAssertEqual(TurnCause(kind: "room_message", ref: "room:r1").roomID, "r1")
        XCTAssertEqual(TurnCause(kind: "room_message", ref: "room:r1@4").roomID, "r1")
        XCTAssertEqual(TurnCause(kind: "room_message", ref: "room:r1@4-9").roomID, "r1")
        XCTAssertEqual(TurnCause(kind: "room_message", ref: "room:r1#key-12345678").roomID, "r1")
        XCTAssertNil(TurnCause(kind: "room_message").roomID)
        XCTAssertNil(TurnCause(kind: "room_message", ref: "room:").roomID)
        XCTAssertNil(TurnCause(kind: "user_message", ref: "room:r1").roomID)
    }

    func testMapperReadsBriefings() throws {
        func map(_ payload: [String: Any]) -> TimelineItem? {
            JournalTimelineMapper.timelineItem(
                from: JournalEvent(seq: 5, convoID: "c1", ts: Date(timeIntervalSince1970: 1), sender: "journal",
                                   type: JournalEventType.text,
                                   payloadData: try! JSONSerialization.data(withJSONObject: payload)),
                ownSender: "user:alice", serverURL: URL(string: "https://j")!)
        }
        XCTAssertTrue(try XCTUnwrap(map(["body": "Overnight", "from": "assistant", "briefing_id": "br_1"])).isBriefing)
        XCTAssertFalse(try XCTUnwrap(map(["body": "hi", "from": "assistant"])).isBriefing)
        XCTAssertFalse(try XCTUnwrap(map(["body": "hi", "from": "assistant", "briefing_id": ""])).isBriefing)
    }

    func testMapperReadsRelayedAnswers() throws {
        func map(_ payload: [String: Any]) -> TimelineItem? {
            JournalTimelineMapper.timelineItem(
                from: JournalEvent(seq: 5, convoID: "c1", ts: Date(timeIntervalSince1970: 1), sender: "agent:box-a",
                                   type: JournalEventType.text,
                                   payloadData: try! JSONSerialization.data(withJSONObject: payload)),
                ownSender: "user:alice", serverURL: URL(string: "https://j")!)
        }
        XCTAssertTrue(try XCTUnwrap(map(["body": "Got it.", "relayed_for": ["c1:3"]])).isRelayedAnswer)
        XCTAssertTrue(try XCTUnwrap(map(["body": "Got it.", "relayed_for": ["c2:9", "c1:3"]])).isRelayedAnswer)
        // A request in another chat, a prefix of this chat's id, or no list.
        XCTAssertFalse(try XCTUnwrap(map(["body": "Got it.", "relayed_for": ["c11:3"]])).isRelayedAnswer)
        XCTAssertFalse(try XCTUnwrap(map(["body": "Got it.", "relayed_for": [String]()])).isRelayedAnswer)
        XCTAssertFalse(try XCTUnwrap(map(["body": "Got it.", "relayed_for": "c1:3"])).isRelayedAnswer)
        XCTAssertFalse(try XCTUnwrap(map(["body": "Got it."])).isRelayedAnswer)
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
