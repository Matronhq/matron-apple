import SwiftUI
import UIKit
import XCTest
import MatronDesignSystem
import MatronModels
import MatronViewModels
@testable import Matron

/// Renders the approval key set-up prompts on the iPhone to PNGs, from
/// fixture data, for pull requests: the card at the top of For you, the
/// Settings row, and the notice a box files when it shared a secret as a
/// plain link. Off unless `APPROVAL_PROMPT_SHOTS` names a folder on the Mac
/// running the Simulator:
///
///     TEST_RUNNER_APPROVAL_PROMPT_SHOTS=/tmp/prompt-shots scripts/ios-test.sh MatronTests/ApprovalKeyPromptRenderHarness
@MainActor
final class ApprovalKeyPromptRenderHarness: XCTestCase {
    private var window: UIWindow?
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func write(_ screen: some View, _ name: String, to directory: URL) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        self.window?.isHidden = true
        self.window = window
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: screen)
        window.makeKeyAndVisible()
        spin(1.0)
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent("iphone-\(name).png"))
    }

    private var forYouItems: [TrackerItem] {
        [
            TrackerItem(id: "it_1", num: 12, kind: .question, awaiting: .user, title: "Merge the release notes PR?",
                        body: "Ready for review, checks green.", originConvoID: "c1", createdAt: t0, updatedAt: t0,
                        actions: ["Merge", "Not yet"]),
            TrackerItem(id: "it_2", num: 13, kind: .notice, awaiting: .user, title: "Nightly backup finished",
                        body: "All three databases backed up.", originConvoID: "c2", createdAt: t0, updatedAt: t0,
                        actions: ["Seen"]),
        ]
    }

    private func forYou(card: ApprovalKeyPromptModel.Card?) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let card { ApprovalKeySetupCard(title: card.title, message: card.message, onSetUp: {}, onNotNow: {}) }
                DecisionsListView(
                    model: .forYou(awaiting: forYouItems, decided: [], decidedVisibleCount: 0, hasMoreDecided: false,
                                   tab: .open, isSupported: true, isRefreshing: false, query: "",
                                   origin: { $0.originConvoID == "c1" ? "box-b · release" : "box-a · backups" }),
                    onSelect: { _ in }, onOpenConversation: { _ in }, onRefresh: {}, now: t0.addingTimeInterval(600))
            }
            .background(MatronTimelineBackground())
            .navigationTitle("For you")
        }
    }

    private func settings(_ model: ApprovalKeysScreenModel) -> some View {
        NavigationStack {
            Form {
                Section("Account") {
                    LabeledContent("User ID", value: "alice")
                    LabeledContent("Device ID", value: "3")
                    LabeledContent("Server", value: "journal.example.com")
                }
                Section {
                    NavigationLink { EmptyView() } label: { ApprovalKeysRowLabel(model: model) }
                }
                Section("Devices") {
                    NavigationLink { EmptyView() } label: { Label("Manage Devices", systemImage: "laptopcomputer.and.iphone") }
                    NavigationLink { EmptyView() } label: { Label("Link a Device", systemImage: "qrcode") }
                }
            }
            .navigationTitle("Device")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func notice(offersSetUp: Bool) -> some View {
        let item = TrackerItem(
            id: "it_3", num: 14, kind: .notice, awaiting: .user, title: "A secret reached you as a browser link",
            body: "This box shared \"Staging database password\" as a plain one-time link, because your account has no approval key. With a key, secrets open in the Matron app only after Face ID or Touch ID. Set one up in Settings ▸ Approval keys.",
            labels: ["approval-key-setup"], originConvoID: "c2", createdAt: t0, updatedAt: t0, actions: ["Seen"])
        let detail = ItemDetailView(
            model: .init(item: item, comments: [], pending: [], availableResolutions: [.done], isBusy: false,
                         actions: item.actions),
            draft: .constant(""), image: { _ in nil },
            onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
            onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in }, onReopen: {},
            now: t0.addingTimeInterval(120), onAction: { _ in },
            onSetUpApprovalKey: offersSetUp ? {} : nil)
        return NavigationStack {
            ItemNativeThreadView(detail: detail)
                .navigationTitle("#14")
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["APPROVAL_PROMPT_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set APPROVAL_PROMPT_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        try write(forYou(card: nil), "foryou-before", to: directory)
        let first = ApprovalKeyPromptModel.card(status: .noAccountKey, accountHasKey: false, method: "Face ID", deviceNoun: "iPhone")
        try write(forYou(card: first), "foryou-after-first-key", to: directory)
        let second = ApprovalKeyPromptModel.card(status: .noDeviceKey, accountHasKey: true, method: "Face ID", deviceNoun: "iPhone")
        try write(forYou(card: second), "foryou-after-this-device", to: directory)

        let notSetUp = await ApprovalFixtures.screenModel(.notSetUp, thisDevice: "alice's iPhone", method: "Face ID")
        try write(settings(notSetUp), "settings-row-after", to: directory)

        try write(notice(offersSetUp: false), "notice-before", to: directory)
        try write(notice(offersSetUp: true), "notice-after", to: directory)
    }
}
