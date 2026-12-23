#if os(macOS)
import AppKit
import SwiftUI
import XCTest
import MatronModels
@testable import MatronDesignSystem

/// Renders the approval key set-up card over the Mac's For you column, and
/// the Set Up Approval Key button on the notice a box files when it shared
/// a secret as a plain link, to PNGs from fixture data, for pull requests.
/// Off unless `APPROVAL_PROMPT_SHOTS` names a folder:
///
///     APPROVAL_PROMPT_SHOTS=/tmp/prompt-shots swift test --filter ApprovalKeyPromptMacRenderHarness
@MainActor
final class ApprovalKeyPromptMacRenderHarness: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    private func write<V: View>(_ view: V, _ name: String, to directory: URL) throws {
        let host = MacSnapshotHost(view, appearance: .aqua)
        defer { host.close() }
        try XCTUnwrap(host.pngData()).write(to: directory.appendingPathComponent("mac-\(name).png"))
    }

    private var items: [TrackerItem] {
        [
            TrackerItem(id: "it_1", num: 12, kind: .question, awaiting: .user, title: "Merge the release notes PR?",
                        body: "Ready for review, checks green.", originConvoID: "c1", createdAt: t0, updatedAt: t0,
                        actions: ["Merge", "Not yet"]),
            TrackerItem(id: "it_2", num: 13, kind: .notice, awaiting: .user, title: "Nightly backup finished",
                        body: "All three databases backed up.", originConvoID: "c2", createdAt: t0, updatedAt: t0,
                        actions: ["Seen"]),
        ]
    }

    private func column(card: Bool) -> some View {
        VStack(spacing: 0) {
            if card {
                ApprovalKeySetupCard(
                    title: "Approve with Touch ID",
                    message: "Set up an approval key on this Mac. Secrets your agents share will then open only after Touch ID, and risky approvals will need it too. A stolen password can't approve them.",
                    onSetUp: {}, onNotNow: {})
            }
            DecisionsListView(
                model: .forYou(awaiting: items, decided: [], decidedVisibleCount: 0, hasMoreDecided: false,
                               tab: .open, isSupported: true, isRefreshing: false, query: "",
                               origin: { $0.originConvoID == "c1" ? "box-b · release" : "box-a · backups" }),
                onSelect: { _ in }, onOpenConversation: { _ in }, onRefresh: {}, now: t0.addingTimeInterval(600))
        }
        .frame(width: 400, height: 560)
    }

    private func notice(offersSetUp: Bool) -> some View {
        let item = TrackerItem(
            id: "it_3", num: 14, kind: .notice, awaiting: .user, title: "A secret reached you as a browser link",
            body: "This box shared \"Staging database password\" as a plain one-time link, because your account has no approval key. With a key, secrets open in the Matron app only after Face ID or Touch ID. Set one up in Settings ▸ Approval keys.",
            labels: ["approval-key-setup"], originConvoID: "c2", createdAt: t0, updatedAt: t0, actions: ["Seen"])
        return ItemDetailView(
            model: .init(item: item, comments: [], pending: [], availableResolutions: [.done], isBusy: false,
                         actions: item.actions),
            draft: .constant(""), image: { _ in nil },
            onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
            onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in }, onReopen: {},
            now: t0.addingTimeInterval(120), onAction: { _ in },
            onSetUpApprovalKey: offersSetUp ? {} : nil)
            .frame(width: 640, height: 560)
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["APPROVAL_PROMPT_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set APPROVAL_PROMPT_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(column(card: false), "foryou-before", to: directory)
        try write(column(card: true), "foryou-after", to: directory)
        try write(notice(offersSetUp: false), "notice-before", to: directory)
        try write(notice(offersSetUp: true), "notice-after", to: directory)
    }
}
#endif
