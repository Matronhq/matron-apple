#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import MatronDesignSystem

/// A chat's file bubbles keep one width (`AttachmentFile.cardWidth`), as
/// the timeline frames them: a short name and a long one draw the same
/// size in a wide column, and a narrow column narrows the card.
@MainActor
final class AttachmentFileWidthTests: XCTestCase {
    private func width(of name: String, in column: CGFloat) -> CGFloat {
        let card = AttachmentFile(filename: name, sizeBytes: 1_000, onTap: {}, onDownload: {})
            .frame(maxWidth: AttachmentFile.cardWidth, alignment: .leading)
        let host = NSHostingController(rootView: card)
        return host.sizeThatFits(in: CGSize(width: column, height: 400)).width
    }

    func testEveryFileCardIsOneWidthInAWideColumn() {
        XCTAssertEqual(width(of: "q4.csv", in: 900), AttachmentFile.cardWidth, accuracy: 0.5)
        XCTAssertEqual(width(of: "release-notes-for-version-4.2-final-draft.pdf", in: 900),
                       AttachmentFile.cardWidth, accuracy: 0.5)
    }

    func testANarrowColumnNarrowsTheCard() {
        XCTAssertEqual(width(of: "q4.csv", in: 280), 280, accuracy: 0.5)
    }

    func testTheWidthIsAVideosCard() {
        XCTAssertEqual(AttachmentFile.cardWidth, AttachmentFile.posterSize.width + 16)
    }
}
#endif
