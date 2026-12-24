#if DEBUG
import SwiftUI
import UIKit
import XCTest
import MatronDesignSystem
@testable import Matron

/// Renders the iPhone's full-screen image viewer on a three-image gallery
/// to PNGs, at the first, middle and last image, for pull requests. Off
/// unless `IMAGE_VIEWER_SHOTS` names a folder on the Mac running the
/// Simulator:
///
///     TEST_RUNNER_IMAGE_VIEWER_SHOTS=/tmp/viewer-shots scripts/ios-test.sh MatronTests/ImageViewerRenderHarness
@MainActor
final class ImageViewerRenderHarness: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    /// A made-up photo: a soft gradient with a big number on it.
    private static func picture(_ n: Int) -> ViewerImage {
        let size = CGSize(width: 1200, height: 900)
        let hues: [CGFloat] = [0.55, 0.08, 0.33]
        let image = UIGraphicsImageRenderer(size: size).image { context in
            let colors = [UIColor(hue: hues[n], saturation: 0.45, brightness: 0.95, alpha: 1).cgColor,
                          UIColor(hue: hues[n], saturation: 0.7, brightness: 0.6, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!
            context.cgContext.drawLinearGradient(gradient, start: .zero,
                                                 end: CGPoint(x: size.width, y: size.height), options: [])
            let text = NSAttributedString(string: "\(n + 1)", attributes: [
                .font: UIFont.systemFont(ofSize: 360, weight: .bold), .foregroundColor: UIColor.white])
            let box = text.size()
            text.draw(at: CGPoint(x: (size.width - box.width) / 2, y: (size.height - box.height) / 2))
        }
        return ViewerImage(image: Image(uiImage: image), pixelSize: size)
    }

    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["IMAGE_VIEWER_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set IMAGE_VIEWER_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let entries = (0..<3).map { ImageGallery.Entry(id: "\($0)", url: URL(string: "https://example.com/\($0).png"),
                                                        expired: false, name: "photo-\($0 + 1).png") }
        for (name, start) in [("first", 0), ("middle", 1), ("last", 2)] {
            let gallery = ImageGallery(entries: entries, startIndex: start, initial: Self.picture(start)) { url in
                Self.picture(Int(url.deletingPathExtension().lastPathComponent) ?? 0)
            }
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            self.window?.isHidden = true
            self.window = window
            window.frame = scene.screen.bounds
            window.rootViewController = UIHostingController(
                rootView: AttachmentFullscreenViewer(gallery: gallery, onDismiss: {}))
            window.makeKeyAndVisible()
            RunLoop.main.run(until: Date().addingTimeInterval(1.2))
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent("iphone-viewer-\(name).png"))
        }
    }
}
#endif
