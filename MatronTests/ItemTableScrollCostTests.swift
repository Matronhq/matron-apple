import XCTest
import UIKit
import SwiftUI
import MatronDesignSystem
@testable import Matron

/// Scrolling an item thread moves every table in it, and nothing in a
/// table may be worked out again because it moved. MarkdownUI's own table
/// view is: to draw its borders and row backgrounds every cell publishes an
/// anchor, and two geometry readers per table resolve all of them again on
/// each scroll frame — for every table in the thread, on screen or not, as
/// the thread is laid out whole. `Theme.matronItem` draws its own grid.
@MainActor
final class ItemTableScrollCostTests: XCTestCase {
    private static let rows = 12
    private static let cells = ["Part", "A long enough cell to wrap once it is capped at its width", "12.5", "**ok**"]

    private static var table: String {
        let row = "| " + cells.joined(separator: " | ") + " |"
        return ([row, "| :--- | :--- | ---: | :---: |"] + Array(repeating: row, count: rows)).joined(separator: "\n")
    }

    /// Counts work rather than timing it. This used to compare the CPU
    /// time of scrolling tables with that of scrolling their text, and on a
    /// shared CI machine the two times moved apart by chance often enough
    /// to fail it. A count is the same on every machine.
    func test_scrollingTables_worksNothingOutAgain() throws {
        let tables = 30
        let view = ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<tables, id: \.self) { _ in
                    MarkdownText(Self.table, theme: .matronItem, lineSpacing: ItemTypography.lineSpacing)
                }
            }
            .padding()
        }
        let gridsBefore = ItemTableWork.gridsBuilt
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true }

        // Let the first layout finish: wait for a turn of the run loop
        // that lays nothing out.
        var laidOut = -1
        for _ in 0..<50 where laidOut != ItemTableWork.cellLayoutPasses {
            laidOut = ItemTableWork.cellLayoutPasses
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(laidOut, ItemTableWork.cellLayoutPasses, "the thread never finished laying out")
        // The thread is not lazy: every table in it is built, on screen
        // or not. Built by `ItemTableGrid`, that is. With MarkdownUI's
        // table back on screen this count stays where it was.
        let grids = ItemTableWork.gridsBuilt
        XCTAssertGreaterThanOrEqual(grids - gridsBefore, tables, "the thread's tables are not drawn by ItemTableGrid")

        let scrollView = try XCTUnwrap(ItemThreadScrollPerfHarness.threadScrollView(in: window))
        XCTAssertGreaterThan(scrollView.contentSize.height, 4000, "nothing to scroll")
        for _ in 0..<200 {
            scrollView.contentOffset.y += 20
            // One turn of the run loop is one frame: SwiftUI applies the
            // new offset and commits.
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(ItemTableWork.gridsBuilt, grids, "tables are built again when the thread scrolls")
        XCTAssertEqual(ItemTableWork.cellLayoutPasses, laidOut, "table cells are laid out again when the thread scrolls")
    }
}
