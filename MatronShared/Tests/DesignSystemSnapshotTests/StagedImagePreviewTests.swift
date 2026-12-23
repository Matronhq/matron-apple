import XCTest
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import MatronModels
@testable import MatronDesignSystem

/// What the attachment tray hands the fullscreen viewer when a staged
/// picture's thumbnail is tapped.
final class StagedImagePreviewTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("staged-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func png(_ name: String, width: Int, height: Int) throws -> StagedAttachment {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let url = directory.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        return StagedAttachment(url: url, filename: name, mimeType: "image/png", sizeBytes: size)
    }

    private func file(_ name: String) throws -> StagedAttachment {
        let url = directory.appendingPathComponent(name)
        try Data("notes".utf8).write(to: url)
        return StagedAttachment(url: url, filename: name, mimeType: "text/plain", sizeBytes: 5)
    }

    /// The viewer steps through the staged pictures only, in tray order,
    /// and opens on the tapped one, already read at its real size.
    func test_galleryHoldsThePicturesAndOpensOnTheTappedOne() throws {
        let first = try png("first.png", width: 40, height: 20)
        let notes = try file("notes.txt")
        let second = try png("second.png", width: 30, height: 60)

        let preview = StagedImagePreview(tapped: second, among: [first, notes, second])

        XCTAssertEqual(preview.id, second.id)
        XCTAssertEqual(preview.gallery.entries.map(\.id), [first.id.uuidString, second.id.uuidString])
        XCTAssertEqual(preview.gallery.entries.map(\.name), ["first.png", "second.png"])
        XCTAssertEqual(preview.gallery.startIndex, 1)
        XCTAssertEqual(preview.gallery.initial?.pixelSize, CGSize(width: 30, height: 60))
        XCTAssertNil(preview.gallery.fetchOriginal, "an unsent local file offers no Download")
    }

    /// Stepping to another staged picture reads it from its file.
    @MainActor
    func test_galleryLoadsANeighbourFromItsFile() async throws {
        let first = try png("first.png", width: 40, height: 20)
        let second = try png("second.png", width: 30, height: 60)
        let preview = StagedImagePreview(tapped: second, among: [first, second])

        let loaded = await preview.gallery.load(first.url)
        XCTAssertEqual(loaded?.pixelSize, CGSize(width: 40, height: 20))
    }

    /// A staged file that has gone (or is not a picture after all) opens
    /// the viewer with nothing resolved, which it shows as unavailable.
    @MainActor
    func test_anUnreadablePictureHasNoInitialImage() async throws {
        let gone = StagedAttachment(url: directory.appendingPathComponent("gone.png"), filename: "gone.png",
                                    mimeType: "image/png", sizeBytes: 0)
        let preview = StagedImagePreview(tapped: gone, among: [gone])
        XCTAssertNil(preview.gallery.initial)
        let loaded = await preview.gallery.load(gone.url)
        XCTAssertNil(loaded)
    }
}
