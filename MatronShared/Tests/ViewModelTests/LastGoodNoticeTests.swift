import XCTest
@testable import MatronViewModels

final class LastGoodNoticeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func text(_ secondsAgo: TimeInterval) -> String {
        LastGoodNotice.text(loadedAt: now.addingTimeInterval(-secondsAgo), now: now)
    }

    func testAgeIsSaidInTheLargestWholeUnit() {
        XCTAssertEqual(text(5), "Showing what was loaded less than a minute ago")
        XCTAssertEqual(text(60), "Showing what was loaded 1 minute ago")
        XCTAssertEqual(text(59 * 60), "Showing what was loaded 59 minutes ago")
        XCTAssertEqual(text(3600), "Showing what was loaded 1 hour ago")
        XCTAssertEqual(text(5 * 3600), "Showing what was loaded 5 hours ago")
        XCTAssertEqual(text(24 * 3600), "Showing what was loaded 1 day ago")
        XCTAssertEqual(text(3 * 24 * 3600), "Showing what was loaded 3 days ago")
    }

    /// A clock that moved back never reads as a negative age.
    func testACopyFromTheFutureReadsAsJustLoaded() {
        XCTAssertEqual(text(-120), "Showing what was loaded less than a minute ago")
    }
}
