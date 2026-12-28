import XCTest
import SwiftUI
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import MatronChat
import MatronModels
@testable import MatronViewModels

/// An image whose fetch failed for want of a connection must load once the
/// connection is back, without the chat being reopened.
@MainActor
final class ChatImageRetryTests: XCTestCase {
    private let url = URL(string: "https://journal.example.com/media/blob-1")!

    private static func png() -> Data {
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAnImageThatFailedOfflineLoadsWhenTheConnectionReturns() async {
        let media = FakeMediaService()
        let vm = ChatViewModel(roomID: "c1", timeline: FakeTimelineService(), media: media)

        // Offline: the fetch brings nothing.
        XCTAssertNil(vm.image(for: url))
        await waitUntil { vm.failedRequestCount == 1 }
        XCTAssertEqual(vm.failedRequestCount, 1)
        // Remembered as failed: asking again does not fetch again.
        XCTAssertNil(vm.image(for: url))
        XCTAssertEqual(media.requested.count, 1)

        media.stubData[url] = Self.png()
        vm.noteConnection(.offline(reason: nil))
        XCTAssertEqual(vm.failedRequestCount, 1, "still offline: nothing to retry yet")
        vm.noteConnection(.running)
        XCTAssertEqual(vm.failedRequestCount, 0)

        _ = vm.image(for: url)
        await waitUntil { vm.image(for: self.url) != nil }
        XCTAssertNotNil(vm.image(for: url))
        XCTAssertEqual(media.requested.count, 2)
    }

    /// The connection returns while a fetch that began without one is
    /// still out. When that fetch fails it is asked again at once, not
    /// left for the next reconnect.
    func testAFetchStillOutWhenTheConnectionReturnsIsAskedAgain() async {
        let media = FakeMediaService()
        media.holdsFetches = true
        let vm = ChatViewModel(roomID: "c1", timeline: FakeTimelineService(), media: media)

        XCTAssertNil(vm.image(for: url))
        await waitUntil { media.heldFetchCount == 1 }
        vm.noteConnection(.running)
        media.holdsFetches = false
        media.stubData[url] = Self.png()
        media.releaseHeldFetches()

        // The failure is forgotten as soon as it lands, so the row's next
        // ask fetches again.
        await waitUntil {
            _ = vm.image(for: self.url)
            return media.requested.count == 2
        }
        await waitUntil { vm.image(for: self.url) != nil }
        XCTAssertNotNil(vm.image(for: url))
        XCTAssertEqual(vm.failedRequestCount, 0)
    }

    /// Bytes that do not decode will not decode after a reconnect either:
    /// retrying them on every reconnect would only repeat the download.
    func testAnImageThatWouldNotDecodeIsNotRetried() async {
        let media = FakeMediaService()
        media.stubData[url] = Data("not an image".utf8)
        let vm = ChatViewModel(roomID: "c1", timeline: FakeTimelineService(), media: media)

        XCTAssertNil(vm.image(for: url))
        await waitUntil { vm.failedRequestCount == 1 }
        vm.noteConnection(.offline(reason: nil))
        vm.noteConnection(.running)

        XCTAssertEqual(vm.failedRequestCount, 1)
        XCTAssertNil(vm.image(for: url))
        XCTAssertEqual(media.requested.count, 1)
    }
}
