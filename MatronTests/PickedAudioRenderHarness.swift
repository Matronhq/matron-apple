#if DEBUG
import UIKit
import XCTest
import MatronModels
@testable import Matron

/// Renders a chat on the iPhone where the user sent an audio file they
/// picked, before and after it carried `as_file`, for pull requests. Off
/// unless `AUDIO_FILE_SHOTS` names a folder on the Mac running the Simulator:
///
///     TEST_RUNNER_AUDIO_FILE_SHOTS=/tmp/audio-shots scripts/ios-test.sh MatronTests/PickedAudioRenderHarness
@MainActor
final class PickedAudioRenderHarness: XCTestCase {
    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["AUDIO_FILE_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set AUDIO_FILE_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for (name, asFile) in [("before", false), ("after", true)] {
            for dark in [false, true] {
                let h = TimelineHarness(size: CGSize(width: 393, height: 520))
                try h.showInAppScene(for: self)
                h.window.overrideUserInterfaceStyle = dark ? .dark : .light
                try await h.start(with: PickedAudioFixture.items(asFile: asFile))
                RunLoop.main.run(until: Date().addingTimeInterval(0.8))
                h.window.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: h.window.bounds).image { _ in
                    h.window.drawHierarchy(in: h.window.bounds, afterScreenUpdates: true)
                }
                // Below the status bar, which a window in the test host's
                // scene draws as a stray strip.
                let top = h.window.safeAreaInsets.top * image.scale
                let cg = try XCTUnwrap(image.cgImage?.cropping(to: CGRect(
                    x: 0, y: top, width: CGFloat(image.cgImage?.width ?? 0),
                    height: CGFloat(image.cgImage?.height ?? 0) - top)))
                let cropped = UIImage(cgImage: cg, scale: image.scale, orientation: .up)
                let suffix = dark ? "-dark" : ""
                try XCTUnwrap(cropped.pngData())
                    .write(to: directory.appendingPathComponent("iphone-picked-audio-\(name)\(suffix).png"))
                h.window.isHidden = true
            }
        }
    }
}
#endif
