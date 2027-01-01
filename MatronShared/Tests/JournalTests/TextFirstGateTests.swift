import XCTest
@testable import MatronJournal

/// A thread's or a chat's text goes ahead of pictures and whole lists.
final class TextFirstGateTests: XCTestCase {
    private actor Log {
        var lines: [String] = []
        func add(_ line: String) { lines.append(line) }
    }

    /// A read that ends when the test says so.
    private struct Held {
        let stream: AsyncStream<Void>
        let end: AsyncStream<Void>.Continuation
        init() { (stream, end) = AsyncStream.makeStream(of: Void.self) }
        func wait() async { for await _ in stream {} }
    }

    private func settles(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    func testWhichReadsAreTextAndWhichAreLarge() {
        func kind(_ path: String, _ method: String = "GET") -> TextFirstGate.Kind { TextFirstGate.kind(method: method, path: path) }
        XCTAssertEqual(kind("/items/it_1"), .text)
        XCTAssertEqual(kind("/convo/c-1/messages"), .text)
        for large in ["/media/b1", "/media/b1/preview", "/missions", "/projects", "/roster", "/snapshot"] {
            XCTAssertEqual(kind(large), .large, large)
        }
        for other in ["/items", "/missions/m1", "/media/b1/transcript", "/settings", "/items/it_1/comments"] {
            XCTAssertEqual(kind(other), .other, other)
        }
        XCTAssertEqual(kind("/items/it_1", "PATCH"), .other)
        XCTAssertEqual(kind("/media", "POST"), .other)
    }

    func testAPictureWaitsForTheThreadAndThenLoads() async throws {
        let gate = TextFirstGate(waitLimit: .seconds(60)), log = Log(), thread = Held()
        let text = Task { try await gate.run(.text) { await log.add("thread asked"); await thread.wait(); await log.add("thread here") } }
        let asked = await settles { await log.lines == ["thread asked"] }
        XCTAssertTrue(asked)
        let picture = Task { try await gate.run(.large) { await log.add("picture") } }
        let waits = await settles { gate.waitingCount == 1 }
        XCTAssertTrue(waits)
        thread.end.finish()
        try await text.value
        try await picture.value
        let lines = await log.lines
        XCTAssertEqual(lines, ["thread asked", "thread here", "picture"])
    }

    func testAPictureWaitsForEveryThreadBeingRead() async throws {
        let gate = TextFirstGate(waitLimit: .seconds(60)), log = Log(), first = Held(), second = Held()
        let one = Task { try await gate.run(.text) { await log.add("1"); await first.wait() } }
        let two = Task { try await gate.run(.text) { await log.add("2"); await second.wait() } }
        let asked = await settles { await log.lines.count == 2 }
        XCTAssertTrue(asked)
        let picture = Task { try await gate.run(.large) { await log.add("picture") } }
        let waits = await settles { gate.waitingCount == 1 }
        XCTAssertTrue(waits)
        first.end.finish()
        try await one.value
        XCTAssertEqual(gate.waitingCount, 1, "one thread is still being read")
        second.end.finish()
        try await two.value
        try await picture.value
    }

    func testAStalledThreadHoldsAPictureOnlySoLong() async throws {
        let gate = TextFirstGate(waitLimit: .milliseconds(50)), log = Log(), thread = Held()
        let text = Task { try await gate.run(.text) { await log.add("thread asked"); await thread.wait() } }
        let asked = await settles { await log.lines == ["thread asked"] }
        XCTAssertTrue(asked)
        try await gate.run(.large) { await log.add("picture") }
        let lines = await log.lines
        XCTAssertEqual(lines, ["thread asked", "picture"])
        thread.end.finish()
        try await text.value
    }

    func testACancelledPictureStopsWaitingAndIsNotAskedFor() async throws {
        let gate = TextFirstGate(waitLimit: .seconds(60)), log = Log(), thread = Held()
        let text = Task { try await gate.run(.text) { await log.add("thread asked"); await thread.wait() } }
        let asked = await settles { await log.lines == ["thread asked"] }
        XCTAssertTrue(asked)
        let picture = Task { try await gate.run(.large) { await log.add("picture") } }
        let waits = await settles { gate.waitingCount == 1 }
        XCTAssertTrue(waits)
        picture.cancel()
        let result = await picture.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(gate.waitingCount, 0)
        thread.end.finish()
        try await text.value
        let lines = await log.lines
        XCTAssertEqual(lines, ["thread asked"])
    }

    func testAFailedThreadLetsThePictureThrough() async throws {
        let gate = TextFirstGate(waitLimit: .seconds(60)), log = Log()
        struct Failed: Error {}
        do { try await gate.run(.text) { throw Failed() } } catch is Failed {}
        try await gate.run(.large) { await log.add("picture") }
        let lines = await log.lines
        XCTAssertEqual(lines, ["picture"])
    }

    func testNothingElseWaits() async throws {
        let gate = TextFirstGate(waitLimit: .seconds(60)), log = Log(), thread = Held()
        let text = Task { try await gate.run(.text) { await log.add("thread asked"); await thread.wait() } }
        let asked = await settles { await log.lines == ["thread asked"] }
        XCTAssertTrue(asked)
        try await gate.run(.other) { await log.add("other") }
        try await gate.run(.text) { await log.add("another thread") }
        let lines = await log.lines
        XCTAssertEqual(lines, ["thread asked", "other", "another thread"])
        thread.end.finish()
        try await text.value
    }

    // MARK: Through the API

    func testTheAPIAsksForAPictureOnlyOnceTheThreadIsHere() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldThreadURLProtocol.self]
        HeldThreadURLProtocol.reset()
        let api = JournalAPI(serverURL: URL(string: "https://chat.example.com")!, urlSession: URLSession(configuration: config))
        let thread = Task { _ = try? await api.item(id: "it_1") }
        let asked = await settles { HeldThreadURLProtocol.asked == ["/items/it_1"] }
        XCTAssertTrue(asked)
        let picture = Task { try await api.mediaPreviewData(blobRef: "b1").data }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(HeldThreadURLProtocol.asked, ["/items/it_1"], "the picture is still waiting")
        HeldThreadURLProtocol.release()
        await thread.value
        let data = try await picture.value
        XCTAssertEqual(data, Data("{}".utf8))
        XCTAssertEqual(HeldThreadURLProtocol.asked, ["/items/it_1", "/media/b1/preview"])
    }

    func testAPictureCancelledWhileItWaitsReadsAsCancelled() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldThreadURLProtocol.self]
        HeldThreadURLProtocol.reset()
        let api = JournalAPI(serverURL: URL(string: "https://chat.example.com")!, urlSession: URLSession(configuration: config))
        let thread = Task { _ = try? await api.item(id: "it_1") }
        let asked = await settles { HeldThreadURLProtocol.asked == ["/items/it_1"] }
        XCTAssertTrue(asked)
        let picture = Task { try await api.mediaData(blobRef: "b1") }
        try await Task.sleep(for: .milliseconds(50))
        picture.cancel()
        let result = await picture.result
        XCTAssertThrowsError(try result.get()) { error in
            guard case JournalAPIError.transport(JournalAPIError.cancelledDetail) = error else {
                return XCTFail("\(error)")
            }
        }
        HeldThreadURLProtocol.release()
        await thread.value
    }
}

/// Answers `{}` to everything, and holds the answer to a thread's read until
/// the test lets it go.
private final class HeldThreadURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _asked: [String] = []
    nonisolated(unsafe) private static var held: [HeldThreadURLProtocol] = []

    static var asked: [String] { lock.withLock { _asked } }
    static func reset() { lock.withLock { _asked = []; held = [] } }
    static func release() {
        let waiting = lock.withLock { defer { held = [] }; return held }
        for one in waiting { one.answer() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let hold = Self.lock.withLock {
            Self._asked.append(path)
            guard path.hasPrefix("/items/") else { return false }
            Self.held.append(self)
            return true
        }
        if !hold { answer() }
    }
    override func stopLoading() {}

    private func answer() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
