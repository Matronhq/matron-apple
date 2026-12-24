import XCTest
@testable import MatronDesignSystem

/// Comment captions' dates ("5 min. ago") come from one shared formatter
/// (`RelativeDates.abbreviated`) rather than a new one per caption, and
/// still read as a new formatter's would. There is no timing check: on CI
/// runners the two cost about the same, so which was faster was chance.
final class ItemDetailRelativeDateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testCaptionsReadAsBefore() {
        func fresh(_ date: Date) -> String {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            return formatter.localizedString(for: date, relativeTo: now)
        }
        XCTAssertEqual(ItemDetailView.relativeDate(now.addingTimeInterval(-10), now: now), "now")
        for age: TimeInterval in [90, 5 * 60, 3 * 3600, 2 * 86400] {
            let date = now.addingTimeInterval(-age)
            XCTAssertEqual(ItemDetailView.relativeDate(date, now: now), fresh(date))
        }
    }
}
