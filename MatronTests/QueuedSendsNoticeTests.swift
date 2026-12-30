import XCTest
import MatronJournal
@testable import Matron

/// The notice that sends are still waiting: one per stretch in the
/// background, only with permission already given, gone when the queue
/// empties.
@MainActor
final class QueuedSendsNoticeTests: XCTestCase {
    private final class Recorder {
        var allowed = true
        var inBackground = true
        var posted: [String] = []
        var removals = 0
        /// Run while the notice is asking the system whether it may post.
        var whileAsking: (() -> Void)?
        /// Run while the system is adding the notification.
        var whilePosting: (() -> Void)?
    }

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "queued-sends-notice-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeNotice(_ recorder: Recorder) -> QueuedSendsNotice {
        QueuedSendsNotice(center: QueuedSendsNotice.Center(
            mayNotify: {
                recorder.whileAsking?()
                return recorder.allowed
            },
            post: {
                recorder.whilePosting?()
                recorder.posted.append($0)
            },
            remove: { recorder.removals += 1 },
            isInBackground: { recorder.inBackground }
        ), defaults: defaults)
    }

    private let two = QueuedSends.Snapshot(pending: true, count: 2)

    func testWording() {
        XCTAssertEqual(QueuedSendsNotice.body(count: 2),
                       "2 messages are waiting to send. Open Matron when you're back online.")
        XCTAssertEqual(QueuedSendsNotice.body(count: 1),
                       "1 message is waiting to send. Open Matron when you're back online.")
        // Queued work the app cannot count is still announced.
        XCTAssertEqual(QueuedSendsNotice.body(count: 0),
                       "Messages are waiting to send. Open Matron when you're back online.")
    }

    func testStuckQueueIsAnnouncedOnce() async {
        let recorder = Recorder()
        let notice = makeNotice(recorder)
        await notice.update(two, stuck: true)
        await notice.update(two, stuck: true)
        await notice.update(QueuedSends.Snapshot(pending: true, count: 3), stuck: true)
        XCTAssertEqual(recorder.posted, ["2 messages are waiting to send. Open Matron when you're back online."])
    }

    /// A fresh process (a background wake after iOS evicted the app) must
    /// not post a second notice for the same queue.
    func testAnotherProcessDoesNotPostAgain() async {
        let recorder = Recorder()
        await makeNotice(recorder).update(two, stuck: true)
        await makeNotice(recorder).update(two, stuck: true)
        XCTAssertEqual(recorder.posted.count, 1)
    }

    func testNothingIsPostedWhileTheQueueCanStillGoOut() async {
        let recorder = Recorder()
        await makeNotice(recorder).update(two, stuck: false)
        XCTAssertTrue(recorder.posted.isEmpty)
    }

    func testNothingIsPostedWhenEverythingWentOut() async {
        let recorder = Recorder()
        await makeNotice(recorder).update(.empty, stuck: false)
        XCTAssertTrue(recorder.posted.isEmpty)
        XCTAssertEqual(recorder.removals, 0)
    }

    func testNothingIsPostedWithoutPermission() async {
        let recorder = Recorder()
        recorder.allowed = false
        await makeNotice(recorder).update(two, stuck: true)
        XCTAssertTrue(recorder.posted.isEmpty)
    }

    func testNothingIsPostedWithTheAppInFront() async {
        let recorder = Recorder()
        recorder.inBackground = false
        await makeNotice(recorder).update(two, stuck: true)
        XCTAssertTrue(recorder.posted.isEmpty)
    }

    func testTheNoticeGoesWhenTheQueueEmpties() async {
        let recorder = Recorder()
        let notice = makeNotice(recorder)
        await notice.update(two, stuck: true)
        await notice.update(.empty, stuck: false)
        XCTAssertEqual(recorder.removals, 1)
        // And the next stuck queue is a new one to announce.
        await notice.update(QueuedSends.Snapshot(pending: true, count: 1), stuck: true)
        XCTAssertEqual(recorder.posted.count, 2)
    }

    func testClearTakesTheNoticeAwayOnce() async {
        let recorder = Recorder()
        let notice = makeNotice(recorder)
        await notice.update(two, stuck: true)
        notice.clear()
        notice.clear()
        XCTAssertEqual(recorder.removals, 1)
    }

    /// With a connection the sends only ran out of time: nothing about
    /// being back online.
    func testWordingWhenOnlineButOutOfTime() async {
        XCTAssertEqual(QueuedSendsNotice.body(count: 2, offline: false),
                       "2 messages are waiting to send. Open Matron to finish sending.")
        let recorder = Recorder()
        await makeNotice(recorder).update(two, stuck: true, offline: false)
        XCTAssertEqual(recorder.posted, ["2 messages are waiting to send. Open Matron to finish sending."])
    }

    /// The sends went out (or the app opened, or the account signed out)
    /// while the system was being asked: the old picture is not posted.
    func testAClearWhileAskingPermissionStopsThePost() async {
        let recorder = Recorder()
        let notice = makeNotice(recorder)
        recorder.whileAsking = { notice.clear() }
        await notice.update(two, stuck: true)
        XCTAssertTrue(recorder.posted.isEmpty)
        // Nothing is left marked as posted: the next stuck queue is announced.
        recorder.whileAsking = nil
        await notice.update(two, stuck: true)
        XCTAssertEqual(recorder.posted.count, 1)
    }

    /// The same while the notification was being added: it is taken away
    /// again rather than left up with nothing to clear it.
    func testAClearWhilePostingTakesTheNoticeAway() async {
        let recorder = Recorder()
        let notice = makeNotice(recorder)
        recorder.whilePosting = { notice.clear() }
        await notice.update(two, stuck: true)
        XCTAssertEqual(recorder.posted.count, 1, "the system had already been asked")
        XCTAssertEqual(recorder.removals, 2, "once by the clear, once after the add finished")
        recorder.whilePosting = nil
        await notice.update(two, stuck: true)
        XCTAssertEqual(recorder.posted.count, 2, "not left marked as posted")
    }
}
