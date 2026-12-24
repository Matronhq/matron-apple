#if os(macOS)
import XCTest
@testable import MatronMac

/// A notification the main thread observes must never make a background
/// poster wait for the main thread: with `queue: .main` it does, and a
/// poster holding a lock the main thread wants deadlocks the app.
@MainActor
final class MainThreadObserverTests: XCTestCase {
    private let ping = Notification.Name("MainThreadObserverTests.ping")

    func test_backgroundPost_doesNotWaitForTheMainThread() {
        let center = NotificationCenter()
        var handled = 0
        let token = MainThreadObserver.add(center, ping) { handled += 1 }
        defer { center.removeObserver(token) }

        // The main thread blocks until the background post returns, as it
        // does waiting for a lock the poster holds. With a blocking observer
        // the post waits for the main thread and the wait times out.
        let posted = DispatchSemaphore(value: 0)
        let ping = ping
        DispatchQueue.global().async {
            center.post(name: ping, object: nil)
            posted.signal()
        }
        XCTAssertEqual(posted.wait(timeout: .now() + 2), .success, "the post waited for the main thread")

        // Handled on the main thread afterwards.
        let done = expectation(description: "handled")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(handled, 1)
    }

    func test_mainThreadPost_isHandledBeforeThePostReturns() {
        let center = NotificationCenter()
        var handled = 0
        let token = MainThreadObserver.add(center, ping) { handled += 1 }
        defer { center.removeObserver(token) }

        center.post(name: ping, object: nil)
        XCTAssertEqual(handled, 1)
    }
}
#endif
