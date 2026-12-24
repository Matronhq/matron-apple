#if os(macOS) && DEBUG
import AppKit
import XCTest
import MatronChat
import MatronModels
@testable import MatronMac

/// Renders a chat on the Mac where the user sent an audio file they picked,
/// before and after it carried `as_file`, for pull requests. Off unless
/// `AUDIO_FILE_SHOTS` names a folder:
///
///     TEST_RUNNER_AUDIO_FILE_SHOTS=/tmp/audio-shots xcodebuild test \
///       -project Matron.xcodeproj -scheme MatronMac -destination 'platform=macOS' \
///       -only-testing:MatronMacTests/MacPickedAudioRenderHarness
@MainActor
final class MacPickedAudioRenderHarness: XCTestCase {
    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["AUDIO_FILE_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set AUDIO_FILE_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for (name, asFile) in [("before", false), ("after", true)] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let h = MacTimelineHarness(size: CGSize(width: 760, height: 420))
                h.window.appearance = NSAppearance(named: appearance)
                try await h.start(with: PickedAudioFixture.items(asFile: asFile))
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
                let view = try XCTUnwrap(h.window.contentView)
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let suffix = appearance == .darkAqua ? "-dark" : ""
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("mac-picked-audio-\(name)\(suffix).png"))
                h.window.close()
            }
        }
    }
}
#endif
