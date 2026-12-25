#if DEBUG
import SwiftUI
import UIKit
import XCTest
import MatronViewModels
@testable import Matron

/// Renders the Coordinator section of Settings on the iPhone to PNGs, from
/// made-up answers, for pull requests. Off unless `COORDINATOR_SHOTS` names
/// a folder on the Mac running the Simulator:
///
///     TEST_RUNNER_COORDINATOR_SHOTS=/tmp/coordinator-shots scripts/ios-test.sh MatronTests/CoordinatorApprovalRenderHarness
@MainActor
final class CoordinatorApprovalRenderHarness: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["COORDINATOR_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set COORDINATOR_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for shot in CoordinatorApprovalFixtures.cases {
            let (consent, settings) = await CoordinatorApprovalFixtures.stores(consent: shot.consent,
                                                                               autoApprove: shot.autoApprove,
                transfers: shot.transfers)
            let screen = NavigationStack {
                Form {
                    Section("Coordinator") {
                        LabeledContent("Conversation", value: "Coordinator")
                        Button("Change…") {}
                            .disabled(shot.locked)
                        Button("Clear", role: .destructive) {}
                            .disabled(shot.locked)
                        CoordinatorApprovalSwitches(consent: consent, userSettings: settings, locked: shot.locked,
                                                    keysUnread: shot.keysUnread)
                        Label("Routines", systemImage: "clock.arrow.circlepath")
                    }
                }
                .navigationTitle("Settings")
            }
            for dark in [false, true] {
                // A window outside a scene renders black, whatever it holds.
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                self.window?.isHidden = true
                self.window = window
                window.frame = scene.screen.bounds
                window.overrideUserInterfaceStyle = dark ? .dark : .light
                window.rootViewController = UIHostingController(rootView: screen)
                window.makeKeyAndVisible()
                RunLoop.main.run(until: Date().addingTimeInterval(1.0))
                window.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let suffix = dark ? "-dark" : ""
                try XCTUnwrap(image.pngData())
                    .write(to: directory.appendingPathComponent("iphone-\(shot.name)\(suffix).png"))
            }
        }
    }
}
#endif
