#if os(macOS)
import AppKit
import SwiftUI
import XCTest
import MatronModels
@testable import MatronDesignSystem

/// Renders an item whose agent recommends one of its buttons, and one that
/// recommends none but asks a follow-up whose own buttons carry a
/// recommendation, to PNGs from fixture data, for pull requests. Off
/// unless `RECOMMENDED_ACTION_SHOTS` names a folder:
///
///     RECOMMENDED_ACTION_SHOTS=/tmp/ra-shots swift test --filter RecommendedActionMacRenderHarness
@MainActor
final class RecommendedActionMacRenderHarness: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    private func write<V: View>(_ view: V, _ name: String, appearance: NSAppearance.Name,
                                to directory: URL) throws {
        let host = MacSnapshotHost(view, appearance: appearance)
        defer { host.close() }
        let suffix = appearance == .darkAqua ? "dark" : "light"
        try XCTUnwrap(host.pngData()).write(to: directory.appendingPathComponent("mac-\(name)-\(suffix).png"))
    }

    private func detail(_ item: TrackerItem, comments: [TrackerComment] = []) -> some View {
        ItemDetailView(
            model: .init(item: item, comments: comments, pending: [], availableResolutions: [.answered],
                         isBusy: false, loadedCommentCount: comments.count, actions: item.actions),
            draft: .constant(""), image: { _ in nil },
            onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
            onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in }, onReopen: {},
            now: t0.addingTimeInterval(600), onAction: { _ in }, onCommentAction: { _, _ in })
            .frame(width: 640, height: 480)
    }

    private var recommended: TrackerItem {
        TrackerItem(id: "it_1", num: 3, kind: .question, awaiting: .user, title: "Merge the release branch?",
                    body: "The release branch has the three fixes and the new setting. CI is green on the final head.",
                    originConvoID: "c1", createdAt: t0, updatedAt: t0, actions: ["Merge", "Wait a day", "Close it"],
                    recommendedAction: "Merge", recommendedReason: "CI is green and the review found nothing.")
    }

    private var followUp: (TrackerItem, [TrackerComment]) {
        let item = TrackerItem(id: "it_2", num: 2, kind: .question, awaiting: .user, title: "Which logo for the docs site?",
                               body: "Two versions of the logo are ready. Either works on light and dark backgrounds.",
                               originConvoID: "c1", createdAt: t0, updatedAt: t0, actions: ["Round logo", "Square logo"])
        let comment = TrackerComment(id: "ic_1", itemID: "it_2", author: .agent,
                                     body: "One more: should the old logo stay on the archive pages?",
                                     createdAt: t0.addingTimeInterval(60), actions: ["Keep it", "Replace it"],
                                     recommendedAction: "Replace it",
                                     recommendedReason: "One logo everywhere is less confusing.")
        return (item, [comment])
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["RECOMMENDED_ACTION_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set RECOMMENDED_ACTION_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try write(detail(recommended), "recommended", appearance: appearance, to: directory)
            let (item, comments) = followUp
            try write(detail(item, comments: comments), "follow-up", appearance: appearance, to: directory)
        }
    }
}
#endif
