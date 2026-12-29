import GRDB
import MatronModels
import XCTest
@testable import MatronJournal

/// The suspend/resume state machine behind the iOS `0xdead10cc` fix: the
/// databases run in the foreground or while any background activity is in
/// flight, and are suspended the moment the app is backgrounded with none.
final class DatabaseSuspensionControllerTests: XCTestCase {
    /// Records every transition the controller applies, in order.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _transitions: [Bool] = []
        var transitions: [Bool] { lock.withLock { _transitions } }
        func record(_ suspend: Bool) { lock.withLock { _transitions.append(suspend) } }
    }

    private func makeController() -> (DatabaseSuspensionController, Recorder) {
        let recorder = Recorder()
        return (DatabaseSuspensionController(apply: { recorder.record($0) }), recorder)
    }

    func testForegroundNeverSuspends() {
        let (controller, recorder) = makeController()
        controller.setInBackground(false)
        let activity = controller.beginActivity(named: "a")
        activity.end()
        XCTAssertFalse(controller.isSuspended)
        XCTAssertEqual(recorder.transitions, [], "nothing to apply while foregrounded")
    }

    func testBackgroundWithNoActivitySuspendsAndForegroundResumes() {
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        XCTAssertTrue(controller.isSuspended)
        controller.setInBackground(true)
        XCTAssertEqual(recorder.transitions, [true], "a repeated background report is not a new transition")
        controller.setInBackground(false)
        XCTAssertFalse(controller.isSuspended)
        XCTAssertEqual(recorder.transitions, [true, false])
    }

    func testActivityClaimedBeforeBackgroundKeepsDatabasesRunningUntilItEnds() {
        // The outbox grace claims its activity before the scene reports the
        // background transition — there must be no suspend/resume blip.
        let (controller, recorder) = makeController()
        let grace = controller.beginActivity(named: "outbox-grace")
        controller.setInBackground(true)
        XCTAssertFalse(controller.isSuspended)
        XCTAssertEqual(controller.activeActivityNames, ["outbox-grace"])
        grace.end()
        XCTAssertTrue(controller.isSuspended)
        XCTAssertEqual(recorder.transitions, [true])
    }

    func testActivityStartingWhileSuspendedResumesThenSuspendsAgain() {
        // A BGAppRefresh wake arrives with the databases suspended from the
        // previous background transition.
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        let refresh = controller.beginActivity(named: "bg-refresh")
        XCTAssertFalse(controller.isSuspended)
        refresh.end()
        XCTAssertTrue(controller.isSuspended)
        XCTAssertEqual(recorder.transitions, [true, false, true])
    }

    func testEndingOneOfTwoActivitiesKeepsDatabasesRunning() {
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        let refresh = controller.beginActivity(named: "bg-refresh")
        let grace = controller.beginActivity(named: "outbox-grace")
        refresh.end()
        XCTAssertFalse(controller.isSuspended)
        grace.end()
        XCTAssertTrue(controller.isSuspended)
        XCTAssertEqual(recorder.transitions, [true, false, true])
    }

    func testEndIsIdempotentSoExpiryAndCompletionCanBothCallIt() {
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        let refresh = controller.beginActivity(named: "bg-refresh")
        let other = controller.beginActivity(named: "outbox-grace")
        refresh.end()
        refresh.end() // the late normal completion after an expiry
        XCTAssertFalse(controller.isSuspended, "a second end() must not release someone else's claim")
        other.end()
        XCTAssertEqual(recorder.transitions, [true, false, true])
    }

    func testForegroundWhileActivityRunsThenActivityEndsInForegroundStaysResumed() {
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        let refresh = controller.beginActivity(named: "bg-refresh")
        controller.setInBackground(false) // user opened the app mid-refresh
        refresh.end()
        XCTAssertFalse(controller.isSuspended)
        XCTAssertEqual(recorder.transitions, [true, false])
    }

    func testExpiryOnAnotherThreadSuspendsBeforeEndReturns() {
        // BGTask expiry handlers are not guaranteed to run on main, and iOS
        // suspends right after they return: the suspension must already be
        // applied when `end()` returns, with no hop in between.
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        let refresh = controller.beginActivity(named: "bg-refresh")
        let done = expectation(description: "expiry")
        DispatchQueue.global().async {
            refresh.end()
            XCTAssertEqual(recorder.transitions.last, true)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(controller.isSuspended)
    }

    func testDatabaseDidOpenReassertsOnlyWhileSuspended() {
        let (controller, recorder) = makeController()
        controller.databaseDidOpen()
        XCTAssertEqual(recorder.transitions, [], "nothing to re-assert while running")
        controller.setInBackground(true)
        controller.databaseDidOpen()
        XCTAssertEqual(recorder.transitions, [true, true],
                       "a database opened after the last suspension post must be suspended too")
    }

    func testResumeHandlerRunsOnResumeOnly() {
        let (controller, _) = makeController()
        let resumes = Recorder()
        controller.setResumeHandler { resumes.record(false) }
        controller.setInBackground(true)
        XCTAssertEqual(resumes.transitions.count, 0)
        let refresh = controller.beginActivity(named: "bg-refresh")
        XCTAssertEqual(resumes.transitions.count, 1)
        refresh.end()
        controller.setInBackground(false)
        XCTAssertEqual(resumes.transitions.count, 2)
    }

    // MARK: Waiting for the writers

    /// Stands in for an open database; what waiting for it does is up to
    /// the test.
    private final class OpenDatabase: Sendable {}

    private func makeController(writerWaitLimit: TimeInterval) -> DatabaseSuspensionController {
        DatabaseSuspensionController(writerWaitLimit: writerWaitLimit, apply: { _ in })
    }

    func testSuspendingReturnsOnceEveryWriterHasLetGo() {
        // Killed on a phone: one thread told iOS the background task was
        // done while another was still rolling its write back.
        let controller = makeController(writerWaitLimit: 5)
        let free = Recorder()
        let journal = OpenDatabase(), search = OpenDatabase()
        for database in [journal, search] {
            controller.databaseDidOpen(database, named: "db") { _ in
                Thread.sleep(forTimeInterval: 0.1)
                free.record(true)
            }
        }
        controller.setInBackground(true)
        XCTAssertEqual(free.transitions, [true, true])

        let refresh = controller.beginActivity(named: "bg-refresh")
        XCTAssertEqual(free.transitions.count, 2, "nothing to wait for on a resume")
        refresh.end()
        XCTAssertEqual(free.transitions.count, 4)
        withExtendedLifetime((journal, search)) {}
    }

    func testAnActivityEndedTwiceAtOnceWaitsBothTimes() {
        // The normal completion is still waiting for a writer when iOS runs
        // out of patience: the expiry handler must not return before it.
        let controller = makeController(writerWaitLimit: 5)
        let free = Recorder()
        let journal = OpenDatabase()
        let waiting = DispatchSemaphore(value: 0)
        controller.databaseDidOpen(journal, named: "journal") { _ in
            waiting.signal()
            Thread.sleep(forTimeInterval: 0.2)
            free.record(true)
        }
        let refresh = controller.beginActivity(named: "bg-refresh")
        controller.setInBackground(true)
        XCTAssertEqual(free.transitions, [], "still running: nothing is suspended yet")
        let completed = expectation(description: "normal completion")
        DispatchQueue.global().async {
            refresh.end()
            completed.fulfill()
        }
        XCTAssertEqual(waiting.wait(timeout: .now() + 5), .success)
        refresh.end()
        XCTAssertFalse(free.transitions.isEmpty)
        wait(for: [completed], timeout: 5)
        withExtendedLifetime(journal) {}
    }

    func testAWriterThatNeverLetsGoIsLeftAtTheLimit() {
        let controller = makeController(writerWaitLimit: 0.1)
        let journal = OpenDatabase()
        let never = DispatchSemaphore(value: 0)
        controller.databaseDidOpen(journal, named: "journal") { _ in never.wait() }
        let clock = ContinuousClock()
        let took = clock.measure { controller.setInBackground(true) }
        XCTAssertGreaterThanOrEqual(took, .milliseconds(100))
        XCTAssertLessThan(took, .seconds(5))
        XCTAssertTrue(controller.isSuspended)
        never.signal()
        withExtendedLifetime(journal) {}
    }

    func testAClosedDatabaseIsNotWaitedFor() {
        let controller = makeController(writerWaitLimit: 5)
        let free = Recorder()
        var journal: OpenDatabase? = OpenDatabase()
        controller.databaseDidOpen(journal!, named: "journal") { _ in free.record(true) }
        journal = nil
        controller.setInBackground(true)
        XCTAssertEqual(free.transitions, [])
    }

    func testADatabaseOpenedWhileSuspendedIsToldAtOnce() {
        let (controller, recorder) = makeController()
        controller.setInBackground(true)
        let journal = OpenDatabase()
        controller.databaseDidOpen(journal, named: "journal") { _ in }
        XCTAssertEqual(recorder.transitions, [true, true])
        withExtendedLifetime(journal) {}
    }
}

final class BackgroundDeadlineTests: XCTestCase {
    func testFiresWhileTheMainThreadIsBusy() {
        // The main thread stands still here, as when a wake's time runs out
        // while a long list is being laid out.
        XCTAssertTrue(Thread.isMainThread)
        let expired = DispatchSemaphore(value: 0)
        BackgroundDeadline.arm(.milliseconds(50)) { expired.signal() }
        XCTAssertEqual(expired.wait(timeout: .now() + 5), .success)
    }

    func testDoesNotFireEarly() {
        let expired = DispatchSemaphore(value: 0)
        BackgroundDeadline.arm(.seconds(60)) { expired.signal() }
        XCTAssertEqual(expired.wait(timeout: .now() + 0.2), .timedOut)
    }
}

/// What the journal mirror does while GRDB suspension is in force — the
/// contract the sync engine relies on: a refused write rolls back whole, so
/// the cursor never moves past a frame that did not land, and reads keep
/// working (WAL) so the UI can still render.
class JournalStoreSuspensionTests: XCTestCase {
    /// `JournalStoreSuspensionPoolTests` runs the whole suite again on a pool.
    class var writerKind: StoreWriterKind { .queue }

    private var url: URL!
    private var controller: DatabaseSuspensionController!

    override func setUp() {
        super.setUp()
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("suspension-\(UUID().uuidString).sqlite")
        // A private controller posting GRDB's real notifications. Only
        // stores opened with `observesSuspension: true` react, and on the
        // macOS test host that is only the one built below.
        controller = DatabaseSuspensionController()
    }

    override func tearDown() {
        controller.setInBackground(false)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
        super.tearDown()
    }

    private func event(_ seq: Int64, body: String = "hi") -> JournalEvent {
        JournalEvent(seq: seq, convoID: "c1", ts: Date(timeIntervalSince1970: Double(seq)),
                     sender: "agent:box-2", type: "text",
                     payloadData: try! JSONSerialization.data(withJSONObject: ["body": body]))
    }

    func testSuspendedStoreRefusesWritesWithoutMovingTheCursorAndResumes() throws {
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true,
                                     usesPool: Self.writerKind.usesPool)
        XCTAssertTrue(try store.applyJournal(event(1)))

        controller.setInBackground(true)
        XCTAssertThrowsError(try store.applyJournal(event(2))) { error in
            XCTAssertTrue((error as? DatabaseError)?.isInterruptionError == true,
                          "expected SQLITE_ABORT/INTERRUPT, got \(error)")
        }
        XCTAssertThrowsError(try store.applyJournalBatch([event(2), event(3)]))
        // Reads are still served while suspended (WAL).
        XCTAssertEqual(store.cursor, 1, "a refused frame must leave the cursor where it was")
        XCTAssertEqual(try store.events(convoID: "c1").map(\.seq), [1])

        controller.setInBackground(false)
        XCTAssertEqual(try store.applyJournalBatch([event(2), event(3)]).map(\.seq), [2, 3],
                       "the replay after resume lands the frames that were refused")
        XCTAssertEqual(store.cursor, 3)
    }

    func testStoreOptedOutIgnoresSuspension() throws {
        // The Mac default: suspension notifications have no effect.
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: false,
                                     usesPool: Self.writerKind.usesPool)
        controller.setInBackground(true)
        XCTAssertTrue(try store.applyJournal(event(1)))
        XCTAssertEqual(store.cursor, 1)
        XCTAssertNoThrow(try store.refreshSummaries(summaries(2)))
    }

    private func summaries(_ count: Int) -> [ConvoSummaryDTO] {
        (1...count).map {
            ConvoSummaryDTO(id: "c\($0)", title: "T\($0)", sessionState: "running",
                            lastSeq: 1, snippet: "", createdAt: 1)
        }
    }

    func testSuspensionEndsASummaryMergeThatWritesNothing() throws {
        // GRDB lets a suspended WAL database keep reading, and refuses only
        // statements that write. A merge of unchanged summaries is one
        // lookup per row and no write, so on its own it would run to the
        // end holding the write lock it took before the suspension — the
        // lock iOS kills a suspended process for.
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true,
                                     usesPool: Self.writerKind.usesPool)
        let convos = summaries(5)
        try store.applyColdSnapshot(convos, headSeq: 1)

        var rowsMerged = 0
        store.afterSummaryRowForTesting = { [controller] in
            rowsMerged += 1
            if rowsMerged == 1 { controller!.setInBackground(true) }
        }
        XCTAssertThrowsError(try store.refreshSummaries(convos)) { error in
            XCTAssertTrue((error as? DatabaseError)?.isInterruptionError == true,
                          "expected SQLITE_ABORT/INTERRUPT, got \(error)")
        }
        XCTAssertEqual(rowsMerged, 1, "the merge stops at the first row after the suspension")

        controller.setInBackground(false)
        rowsMerged = 0
        store.afterSummaryRowForTesting = { rowsMerged += 1 }
        XCTAssertNoThrow(try store.refreshSummaries(convos))
        XCTAssertEqual(rowsMerged, 5, "a resumed store merges the whole snapshot")
    }

    /// Takes and gives back the write lock from a second connection, which
    /// fails at once while anyone else holds it.
    private func takeWriteLock() throws {
        var configuration = Configuration()
        configuration.busyMode = .immediateError
        let other = try DatabaseQueue(path: url.path, configuration: configuration)
        try other.inDatabase { db in try db.inTransaction(.immediate) { .rollback } }
        try other.close()
    }

    func testTheWriteLockIsFreeWhenSuspendingReturns() throws {
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true,
                                     usesPool: Self.writerKind.usesPool)
        controller.databaseDidOpen(store, named: "journal") { $0.waitForWriter() }
        let convos = summaries(5)
        try store.applyColdSnapshot(convos, headSeq: 1)

        // A merge on another thread, slow on every row as on a cold cache.
        // Its first row changes something, which is what takes the lock: a
        // transaction that has only read so far does not hold it.
        let renamed = ConvoSummaryDTO(id: "c1", title: "Renamed", sessionState: "running",
                                      lastSeq: 1, snippet: "", createdAt: 1)
        let changed = [renamed] + convos.dropFirst()
        let inside = DispatchSemaphore(value: 0)
        store.afterSummaryRowForTesting = {
            inside.signal()
            Thread.sleep(forTimeInterval: 0.2)
        }
        let ended = expectation(description: "the merge ends")
        DispatchQueue.global().async {
            do {
                try store.refreshSummaries(changed)
                XCTFail("the merge was not stopped")
            } catch {}
            ended.fulfill()
        }
        XCTAssertEqual(inside.wait(timeout: .now() + 5), .success)
        XCTAssertThrowsError(try takeWriteLock(), "the merge holds the lock")

        controller.setInBackground(true)
        XCTAssertNoThrow(try takeWriteLock(), "iOS may stop the process from here on")
        wait(for: [ended], timeout: 5)
    }

    func testSuspensionEndsEveryWriteThatOnlyReads() throws {
        // Like the summary merge above: rows that match what is stored are
        // looked up and not written, so without a check of its own such a
        // write reads on to the last row in its open transaction, and keeps
        // the lock if an earlier row did change.
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true,
                                     usesPool: Self.writerKind.usesPool)
        try store.applyColdSnapshot(summaries(3), headSeq: 1)
        try store.applyJournal(event(2))
        let date = Date(timeIntervalSince1970: 1)
        let projects = [JournalStoreProjectsTests.project("pj_1", num: 1)]
        let missions = [Mission(id: "ms_1", num: 2, state: .open, title: "M", originConvoID: "c1",
                                createdAt: date, updatedAt: date, lastMilestoneAt: date)]
        let milestones = [Milestone(id: "ml_1", missionID: "ms_1", num: 3, kind: .progress, title: "T", body: "b",
                                    convoID: "c1", seq: 1, createdAt: date)]
        let marks = [UnreadMarkChange(convoID: "c1", markedUnread: false, unreadCount: 0)]
        let archive = [ArchiveChange(convoID: "c1", archivedAt: nil)]
        let writes: [(name: String, run: () throws -> Void)] = [
            ("upsertProjects", { try store.upsertProjects(projects) }),
            ("upsertMissions", { try store.upsertMissions(missions) }),
            ("upsertMilestones", { try store.upsertMilestones(milestones) }),
            ("applyUnreadMarkChanges", { try store.applyUnreadMarkChanges(marks, advancingSinceTo: nil) }),
            ("noteRead", { try store.noteRead(["c1"], upTo: ["c1": 2]) }),
            ("setArchived", { try store.setArchived(["c1"], archived: false) }),
            ("applyArchiveChanges", { try store.applyArchiveChanges(archive, advancingSinceTo: nil) }),
            ("adoptArchiveSet", { _ = try store.adoptArchiveSet(archive) }),
            ("applyJournalBatch", { [self] in _ = try store.applyJournalBatch([event(1), event(2)]) }),
        ]
        for write in writes {
            // Once to store the rows: the next run finds nothing to change.
            try write.run()
            store.onSuspensionCheckForTesting = { [controller] in controller!.setInBackground(true) }
            XCTAssertThrowsError(try write.run(), write.name) { error in
                XCTAssertTrue((error as? DatabaseError)?.isInterruptionError == true, "\(write.name): got \(error)")
            }
            store.onSuspensionCheckForTesting = nil
            controller.setInBackground(false)
            XCTAssertNoThrow(try write.run(), write.name)
        }
    }

    func testStoreOpenedWhileSuspendedIsToldByTheReassert() throws {
        // `databaseDidOpen()` re-posts for a store opened after the last
        // suspension; the store's own flag has to hear that post too.
        controller.setInBackground(true)
        let store = try JournalStore(databaseURL: url, ownSender: "user:alice", observesSuspension: true,
                                     usesPool: Self.writerKind.usesPool)
        controller.databaseDidOpen()
        XCTAssertThrowsError(try store.throwIfSuspended())
        controller.setInBackground(false)
        XCTAssertNoThrow(try store.throwIfSuspended())
    }
}

final class JournalStoreSuspensionPoolTests: JournalStoreSuspensionTests {
    override class var writerKind: StoreWriterKind { .pool }
}
