import SwiftUI
import UIKit
import XCTest
import MatronDesignSystem
import MatronModels
@testable import Matron

/// Renders a shared secret's View card and the View secret sheet on the
/// iPhone to PNGs, from fixture data, for pull requests. Off unless
/// `SECRET_VIEW_SHOTS` names a folder on the Mac running the Simulator:
///
///     TEST_RUNNER_SECRET_VIEW_SHOTS=/tmp/secret-view-shots scripts/ios-test.sh MatronTests/SecretViewRenderHarness
@MainActor
final class SecretViewRenderHarness: XCTestCase {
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

    static func card(t0: Date) -> TrackerItem {
        TrackerItem(id: "it_1", num: 7, kind: .question, awaiting: .user, title: "🔐 View secret: Staging API key",
                    body: """
                    An agent shared **Staging API key** with you.

                    Tap **View secret** in the Matron app. Face ID or Touch ID signs the request, this box checks the signature, and only then sends the value, straight to your device. It never passes through the journal or this tracker.

                    The link on this card does not show the value in a browser.
                    """,
                    labels: ["secret-view"],
                    links: [TrackerLink(url: "https://viewer.example.com/sensitive?token=dummy", title: "View secret")],
                    originConvoID: "c1", createdAt: t0, updatedAt: t0, actions: ["View"], stepUp: true,
                    subject: ["op": "view_secret", "box": "box-a", "secret": "dummy"])
    }

    private func write(_ screen: some View, sheet: UIViewController? = nil, _ name: String, to directory: URL) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        self.window?.isHidden = true
        self.window = window
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = .light
        let root = UIHostingController(rootView: screen)
        window.rootViewController = root
        window.makeKeyAndVisible()
        spin(1.0)
        if let sheet {
            root.present(sheet, animated: false)
            spin(0.8)
        }
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent("iphone-\(name).png"))
        if sheet != nil {
            root.dismiss(animated: false)
            spin(0.3)
        }
    }

    private func thread(onViewSecret: ((SecretViewLink) -> Void)?) -> some View {
        let item = Self.card(t0: t0)
        let detail = ItemDetailView(
            model: .init(item: item, comments: [], pending: [], availableResolutions: [.answered, .cancelled], isBusy: false,
                         actions: item.actions),
            draft: .constant(""), image: { _ in nil },
            onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
            onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in }, onReopen: {},
            now: t0.addingTimeInterval(120), onAction: { _ in }, onViewSecret: onViewSecret)
        return NavigationStack {
            ItemNativeThreadView(detail: detail)
                .navigationTitle("#7")
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func sheet(_ phase: SecretViewPhase) -> UIViewController {
        let host = UIHostingController(rootView: SecretViewSheet(phase: phase, host: "viewer.example.com",
                                                                 onRetry: {}, onClose: {}))
        host.modalPresentationStyle = .pageSheet
        return host
    }

    func test_writeRenders() throws {
        let path = ProcessInfo.processInfo.environment["SECRET_VIEW_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set SECRET_VIEW_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let value = SecretViewValue(label: "Staging API key", content: "dummy-0000-not-a-real-key-0000", filename: nil)
        let file = SecretViewValue(label: "Deploy key", content: "-----BEGIN DUMMY KEY-----\nnot-a-real-key\nfixture-data-only\n-----END DUMMY KEY-----",
                                   filename: "deploy.key")
        try write(thread(onViewSecret: { _ in }), "after-card", to: directory)
        try write(thread(onViewSecret: { _ in }), sheet: sheet(.shown(value)), "after-shown", to: directory)
        try write(thread(onViewSecret: { _ in }), sheet: sheet(.shown(file)), "after-shown-file", to: directory)
        try write(thread(onViewSecret: { _ in }), sheet: sheet(.loading), "after-loading", to: directory)
        try write(thread(onViewSecret: { _ in }), sheet: sheet(.failed(.approvalRefused)), "after-refused", to: directory)
        try write(thread(onViewSecret: { _ in }), sheet: sheet(.failed(.viewed)), "after-viewed", to: directory)
        try write(thread(onViewSecret: { _ in }), sheet: sheet(.cleared(oneTime: true)), "after-cleared", to: directory)
    }
}
