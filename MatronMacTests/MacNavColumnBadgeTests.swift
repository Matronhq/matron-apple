#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import MatronMac
import MatronDesignSystem
import MatronModels

/// The nav column's count badges: a count shows in full up to 999 and
/// stays on one line over every glyph, and each entry's tooltip says what
/// its counts mean.
///
/// To write the column to PNGs for a pull request, name a folder:
///
///     TEST_RUNNER_NAV_BADGE_SHOTS=/tmp/nav-badge-shots xcodebuild test \
///       -project Matron.xcodeproj -scheme MatronMac -destination 'platform=macOS' \
///       -only-testing:MatronMacTests/MacNavColumnBadgeTests
@MainActor
final class MacNavColumnBadgeTests: XCTestCase {
    /// The counts drawn, as the column draws them, in an overlay of a
    /// glyph `glyphWidth` wide: how many pixel rows the red fill covers,
    /// and how many pixels are red.
    private func redFill(needsYou: Int? = nil, _ count: Int, glyphWidth: CGFloat) throws -> (rows: Int, pixels: Int) {
        let view = Color.white.frame(width: glyphWidth, height: 28)
            .overlay(alignment: .top) { MacNavColumn.countBadges(needsYou: needsYou, count: count) }
            .frame(width: 160, height: 100)
            .background(Color.white)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        var rows = 0, pixels = 0
        for y in 0..<rep.pixelsHigh {
            let red = (0..<rep.pixelsWide).filter { x in
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.redComponent > 0.7 && c.greenComponent < 0.45 && c.blueComponent < 0.45
            }.count
            if red > 0 { rows += 1 }
            pixels += red
        }
        return (rows, pixels)
    }

    private func badgeRows(_ count: Int, glyphWidth: CGFloat) throws -> Int {
        try redFill(count, glyphWidth: glyphWidth).rows
    }

    /// Two long counts on one entry sit side by side: the orange one
    /// covers none of the red one.
    func test_twoLongCountsDoNotCoverEachOther() throws {
        for width: CGFloat in [20, 28] {
            for count in [120, 1200] {
                let alone = try redFill(count, glyphWidth: width).pixels
                XCTAssertGreaterThan(alone, 0)
                XCTAssertEqual(try redFill(needsYou: 1200, count, glyphWidth: width).pixels, alone,
                               "\(count) beside 999+ over a glyph \(width) pt wide")
            }
        }
    }

    func test_countShowsInFullUpTo999() {
        XCTAssertEqual(MacNavColumn.badgeText(7), "7")
        XCTAssertEqual(MacNavColumn.badgeText(100), "100")
        XCTAssertEqual(MacNavColumn.badgeText(999), "999")
        XCTAssertEqual(MacNavColumn.badgeText(1000), "999+")
    }

    func test_longCountStaysOnOneLineOverANarrowGlyph() throws {
        let oneLine = try badgeRows(9, glyphWidth: 40)
        XCTAssertGreaterThan(oneLine, 0)
        for width: CGFloat in [14, 20, 28, 40] {
            for count in [77, 585, 1200] {
                XCTAssertEqual(try badgeRows(count, glyphWidth: width), oneLine,
                               "\(count) over a glyph \(width) pt wide")
            }
        }
    }

    func test_tooltipSaysWhatTheCountsMean() {
        XCTAssertEqual(MacNavColumn.tooltip("Coordinator", needsYou: nil, unread: nil), "Coordinator")
        XCTAssertEqual(MacNavColumn.tooltip("Coordinator", needsYou: 77, unread: 3),
                       "Coordinator — 77 items waiting for you — 3 unread")
        XCTAssertEqual(MacNavColumn.tooltip("Projects", needsYou: 120, unread: nil),
                       "Projects — 120 items waiting for you")
        XCTAssertEqual(MacNavColumn.tooltip("For you", needsYou: 1, unread: nil), "For you — 1 item waiting for you")
        XCTAssertEqual(MacNavColumn.tooltip("Releases", needsYou: nil, unread: 2, hint: "conversation gone"),
                       "Releases — 2 unread — conversation gone")
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["NAV_BADGE_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set NAV_BADGE_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        let groups = MacSidebarFixtures.grouped(Array(MacSidebarFixtures.rows(now: now).prefix(6)), now: now)
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let view = HStack(spacing: 0) {
                MacNavColumn(selection: .constant(.conversations),
                             badges: [.coordinator: 3, .missions: 413, .decisions: 585],
                             needsYou: [.coordinator: 75], onSearch: {})
                Divider()
                List(selection: .constant(String?.none)) {
                    ForEach(groups, id: \.group) { group in
                        Section(group.group.rawValue) {
                            ForEach(group.rows, id: \.summary.id) { fixture in
                                MacChatRow(summary: fixture.summary, isNotifySilenced: fixture.isSilenced,
                                           isNew: fixture.isNew)
                                    .tag(fixture.summary.id)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
            let host = NSHostingView(rootView: view)
            let window = MacSidebarRender.window(size: NSSize(width: 480, height: 520), appearance: appearance,
                                                 content: host)
            defer { window.close() }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
            let table = try XCTUnwrap(MacSidebarRender.findTable(in: host))
            try XCTUnwrap(MacSidebarRender.capture(window, table: table, pixelScale: 2).png())
                .write(to: directory.appendingPathComponent("mac-nav-badges-\(suffix).png"))
        }
    }
}
#endif
