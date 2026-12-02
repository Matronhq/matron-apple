import XCTest
@testable import MatronChat

/// A thread's pictures that fail to load (offline for a moment) are tried
/// again after a wait, and only those.
final class RetryingLoadsTests: XCTestCase {
    private actor Log {
        var attempts: [String] = []
        var waits: [Duration] = []
        func attempt(_ id: String) { attempts.append(id) }
        func wait(_ d: Duration) { waits.append(d) }
        func count(_ id: String) -> Int { attempts.filter { $0 == id }.count }
    }

    func testOnlyTheFailedOnesAreTriedAgainUntilTheyLoad() async {
        let log = Log()
        // b fails twice, then loads; a and c load first time.
        await RetryingLoads.run(["a", "b", "c"], maxConcurrent: 2, delays: [.seconds(1), .seconds(2), .seconds(3)],
                                sleep: { await log.wait($0) }) { id in
            await log.attempt(id)
            let tries = await log.count(id)
            return id != "b" || tries > 2
        }
        let a = await log.count("a"), b = await log.count("b"), c = await log.count("c")
        XCTAssertEqual([a, b, c], [1, 3, 1])
        let waits = await log.waits
        XCTAssertEqual(waits, [.seconds(1), .seconds(2)], "two waits, then b loaded")
    }

    func testItGivesUpWhenTheWaitsRunOut() async {
        let log = Log()
        await RetryingLoads.run(["a"], maxConcurrent: 4, delays: [.seconds(1), .seconds(2)],
                                sleep: { await log.wait($0) }) { id in
            await log.attempt(id)
            return false
        }
        let a = await log.count("a")
        XCTAssertEqual(a, 3, "the first try and one after each wait")
    }

    func testACancelledWaitStopsTheLoop() async {
        let log = Log()
        await RetryingLoads.run(["a"], maxConcurrent: 1, delays: [.seconds(1), .seconds(2)],
                                sleep: { _ in throw CancellationError() }) { id in
            await log.attempt(id)
            return false
        }
        let a = await log.count("a")
        XCTAssertEqual(a, 1)
    }

    func testNothingToLoadIsNoWork() async {
        let log = Log()
        await RetryingLoads.run([], maxConcurrent: 4, sleep: { await log.wait($0) }) { _ in true }
        let waits = await log.waits
        XCTAssertTrue(waits.isEmpty)
    }
}
