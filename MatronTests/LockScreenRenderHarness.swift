#if DEBUG
import SwiftUI
import UIKit
import XCTest
import MatronViewModels
@testable import Matron

/// Renders the iPhone lock screen to PNGs, locked and as the app switcher's
/// shield, for pull requests. Off unless `LOCK_SHOTS` names a folder on the
/// Mac running the Simulator:
///
///     TEST_RUNNER_LOCK_SHOTS=/tmp/lock-shots scripts/ios-test.sh MatronTests/LockScreenRenderHarness
@MainActor
final class LockScreenRenderHarness: XCTestCase {
    private final class FaceID: BiometricAuthenticating, @unchecked Sendable {
        func availableMethodName() -> String? { "Face ID" }
        func authenticate(reason: String) async throws -> Bool { false }
    }

    private var window: UIWindow?
    private var suiteName = ""

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["LOCK_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set LOCK_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        suiteName = "lock-shots-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        // Enabled at launch: the controller starts locked.
        defaults.set(true, forKey: AppLockController.enabledKey)
        let locked = AppLockController(auth: FaceID(), defaults: defaults)
        XCTAssertTrue(locked.isLocked)
        defaults.set(false, forKey: AppLockController.enabledKey)
        let shield = AppLockController(auth: FaceID(), defaults: defaults)

        // The largest accessibility text size, where the title wraps.
        let variants: [(String, AppLockController, DynamicTypeSize?)] = [
            ("lock-locked", locked, nil), ("lock-shield", shield, nil), ("lock-locked-axxxl", locked, .accessibility5),
        ]
        for (name, controller, size) in variants {
            for dark in [false, true] {
                // A window outside a scene renders black, whatever it holds.
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                self.window?.isHidden = true
                self.window = window
                window.frame = scene.screen.bounds
                window.overrideUserInterfaceStyle = dark ? .dark : .light
                let screen = LockScreenView(controller: controller)
                window.rootViewController = UIHostingController(
                    rootView: size.map { AnyView(screen.dynamicTypeSize($0)) } ?? AnyView(screen))
                window.makeKeyAndVisible()
                RunLoop.main.run(until: Date().addingTimeInterval(1.0))
                window.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let suffix = dark ? "-dark" : ""
                try XCTUnwrap(image.pngData())
                    .write(to: directory.appendingPathComponent("iphone-\(name)\(suffix).png"))
            }
        }
    }
}
#endif
