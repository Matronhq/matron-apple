#if os(macOS)
import AppKit
import SwiftUI
import XCTest
import MatronModels
@testable import MatronDesignSystem

/// Renders the quote chips waiting above the Mac message bar (reply with a
/// quote) to PNGs from fixture data, for pull requests. Off unless
/// `QUOTE_CHIP_SHOTS` names a folder:
///
///     QUOTE_CHIP_SHOTS=/tmp/quote-shots swift test --filter QuoteChipMacRenderHarness
@MainActor
final class QuoteChipMacRenderHarness: XCTestCase {
    private var quotes: [ChatQuote] {
        [
            ChatQuote(convoID: "c1", seq: 4, author: "box-a", time: "2:02 PM", text: "Display mode", passage: true)!,
            ChatQuote(convoID: "c1", seq: 6, author: "box-a", time: "2:03 PM",
                      text: "Yes. The build is ready, the three fixes are in, and CI is green on the final head. The release notes still need a read: the draft is on the docs branch, and it covers the new setting.")!,
        ]
    }

    private var bar: some View {
        VStack(spacing: 0) {
            QuoteChipTray(quotes: quotes, lineLimit: 2) { _ in }
            HStack {
                Text("Thanks. I'll read the notes now.")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.matronBubbleBot)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(12)
        }
        .frame(width: 640)
        .background(Color.matronTimelineBottom)
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["QUOTE_CHIP_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set QUOTE_CHIP_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let host = MacSnapshotHost(bar, appearance: appearance)
            defer { host.close() }
            try XCTUnwrap(host.pngData()).write(to: directory.appendingPathComponent("mac-quote-chips-\(name).png"))
        }
    }
}
#endif
