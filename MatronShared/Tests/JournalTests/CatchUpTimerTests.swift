import XCTest
@testable import MatronJournal

final class CatchUpTimerTests: XCTestCase {
    private let start = ContinuousClock.now

    private func timer() -> CatchUpTimer {
        CatchUpTimer(tick: .seconds(1), freezeLimit: .seconds(3), startedAt: start, runsTicker: false)
    }

    func testRegularTicksCountTheWholeCatchUp() throws {
        let timer = timer()
        for second in 1...5 { timer.noteTick(at: start + .seconds(second)) }
        let seconds = try XCTUnwrap(timer.finish(at: start + .milliseconds(5_500)))
        XCTAssertEqual(seconds, 5.5, accuracy: 0.001)
    }

    func testAGapBetweenTicksMarksAFreeze() {
        let timer = timer()
        timer.noteTick(at: start + .seconds(1))
        timer.noteTick(at: start + .seconds(40))   // frozen in between
        timer.noteTick(at: start + .seconds(41))
        XCTAssertNil(timer.finish(at: start + .seconds(41)))
    }

    /// After a wake the replay can finish before the ticker runs again.
    func testAFinishLongAfterTheLastTickMarksAFreeze() {
        let timer = timer()
        timer.noteTick(at: start + .seconds(1))
        XCTAssertNil(timer.finish(at: start + .seconds(30)))
    }

    func testAGapJustUnderTheLimitStillCounts() {
        let timer = timer()
        timer.noteTick(at: start + .milliseconds(2_900))
        XCTAssertNotNil(timer.finish(at: start + .milliseconds(5_000)))
    }
}
