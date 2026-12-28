import XCTest
import MatronModels
@testable import MatronViewModels

/// The in-chat connection banner: only for a connection that has been down
/// for a while, and gone the moment it is back.
@MainActor
final class ConnectionNoticeModelTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func testNothingIsShownWhileConnected() {
        let model = ConnectionNoticeModel(delay: .milliseconds(20))
        model.note(.running)
        model.note(.catchingUp)
        XCTAssertEqual(model.notice, .none)
        XCTAssertTrue(model.hasEverConnected)
    }

    func testABriefDropShowsNothing() async {
        let model = ConnectionNoticeModel(delay: .milliseconds(200))
        model.note(.running)
        model.note(.connecting)
        XCTAssertEqual(model.notice, .none, "not at once")
        model.note(.running)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.notice, .none, "the wait was called off")
    }

    func testADropThatLastsIsShownAndFollowsTheState() async {
        let model = ConnectionNoticeModel(delay: .milliseconds(20))
        model.note(.running)
        model.note(.connecting)
        // The latest state when the wait ends is the one shown.
        model.note(.offline(reason: "No network"))
        await waitUntil { model.notice != .none }
        XCTAssertEqual(model.notice, .offline(reason: "No network"))
        // Once up, it follows the engine at once.
        model.note(.connecting)
        XCTAssertEqual(model.notice, .connecting)
    }

    func testTheNoticeGoesAsSoonAsTheConnectionIsBack() async {
        let model = ConnectionNoticeModel(delay: .milliseconds(20))
        model.note(.offline(reason: nil))
        await waitUntil { model.notice != .none }
        XCTAssertEqual(model.notice, .offline(reason: nil))
        XCTAssertFalse(model.hasEverConnected)
        // Loading history counts as connected.
        model.note(.catchingUp)
        XCTAssertEqual(model.notice, .none)
        XCTAssertTrue(model.hasEverConnected)
    }

    func testEachDropWaitsAgain() async {
        let model = ConnectionNoticeModel(delay: .milliseconds(200))
        model.note(.offline(reason: nil))
        model.note(.running)
        model.note(.offline(reason: nil))
        XCTAssertEqual(model.notice, .none)
        await waitUntil { model.notice != .none }
        XCTAssertEqual(model.notice, .offline(reason: nil))
    }

    func testObserveFollowsAStream() async {
        let model = ConnectionNoticeModel(delay: .milliseconds(20))
        let (stream, continuation) = AsyncStream<SyncConnectionState>.makeStream()
        let task = Task { await model.observe(stream) }
        continuation.yield(.offline(reason: nil))
        await waitUntil { model.notice != .none }
        XCTAssertEqual(model.notice, .offline(reason: nil))
        continuation.yield(.running)
        await waitUntil { model.notice == .none }
        XCTAssertEqual(model.notice, .none)
        continuation.finish()
        await task.value
    }
}
