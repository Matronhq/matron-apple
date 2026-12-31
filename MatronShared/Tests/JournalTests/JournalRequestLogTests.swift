import XCTest
@testable import MatronJournal

/// The diagnostic file's record of slow, large and failed requests.
final class JournalRequestLogTests: XCTestCase {
    /// The lines written, and a clock the test moves by hand.
    private final class Bench: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        private var _now = ContinuousClock.now
        var lines: [String] { lock.withLock { _lines } }
        func wait(_ duration: Duration) { lock.withLock { _now += duration } }
        func makeLog() -> JournalRequestLog {
            JournalRequestLog(now: { self.lock.withLock { self._now } },
                              write: { line in self.lock.withLock { self._lines.append(line) } })
        }
    }

    func testLabelKeepsTheRouteAndHidesWhatItNames() {
        func label(_ path: String) -> String { JournalRequestLog.label(method: "GET", path: path) }
        XCTAssertEqual(label("/missions"), "GET /missions")
        XCTAssertEqual(label("/items/it_abc123"), "GET /items/:id")
        XCTAssertEqual(label("/items/%2312/comments"), "GET /items/:id/comments")
        XCTAssertEqual(label("/memories/a-private-rule"), "GET /memories/:id")
        XCTAssertEqual(label("/memories/history"), "GET /memories/:id", "the user can name one after a route")
        XCTAssertEqual(label("/timeline/weeks/2026-W52/projects"), "GET /timeline/weeks/:id/projects")
        XCTAssertEqual(label("/convo/3f2a-11/messages"), "GET /convo/:id/messages")
    }

    func testQuickSmallRequestIsNotWritten() {
        let bench = Bench(), log = bench.makeLog()
        let sent = log.begin(method: "GET", path: "/items/it_1")
        bench.wait(.milliseconds(300))
        log.end(sent, status: 200, unpacked: 2_000)
        XCTAssertEqual(bench.lines, [])
    }

    func testSlowRequestSaysWhatElseWasDownloading() {
        let bench = Bench(), log = bench.makeLog()
        let before = log.begin(method: "GET", path: "/search")
        bench.wait(.seconds(1))
        log.end(before, status: 200, unpacked: 10)
        bench.wait(.milliseconds(1))

        let missions = log.begin(method: "GET", path: "/missions")
        let thread = log.begin(method: "GET", path: "/items/it_1")
        let other = log.begin(method: "GET", path: "/items/it_2")
        let projects = log.begin(method: "GET", path: "/projects")
        bench.wait(.milliseconds(1500))
        log.end(other, status: 200, unpacked: 1_000)
        bench.wait(.seconds(7))
        log.end(missions, status: 200, unpacked: 10_000_000)
        bench.wait(.milliseconds(500))
        log.end(thread, status: 200, unpacked: 2_200)

        XCTAssertEqual(bench.lines.count, 2)
        XCTAssertEqual(bench.lines.last,
                       "request GET /items/:id: 200 in 9.00 s (2 KB unpacked), alongside: "
                       + "GET /items/:id, GET /missions (10000 KB unpacked), GET /projects (unfinished)")
        log.end(projects, status: 200, unpacked: 1)
    }

    func testRequestsOfOneKindAlongsideAreCountedTogether() {
        let bench = Bench(), log = bench.makeLog()
        let thread = log.begin(method: "GET", path: "/items/it_1")
        let last = log.begin(method: "GET", path: "/projects")
        for _ in 0..<3 {
            let projects = log.begin(method: "GET", path: "/projects")
            bench.wait(.seconds(1))
            log.end(projects, status: 200, unpacked: 400_000)
        }
        log.end(thread, status: 200, unpacked: 2_200)
        XCTAssertEqual(bench.lines,
                       ["request GET /items/:id: 200 in 3.00 s (2 KB unpacked), alongside: GET /projects ×4 (1200 KB unpacked, 1 unfinished)"])
        log.end(last, status: 200, unpacked: 1)
    }

    func testLargeRequestIsWrittenHoweverQuick() {
        let bench = Bench(), log = bench.makeLog()
        let sent = log.begin(method: "GET", path: "/projects")
        bench.wait(.milliseconds(400))
        log.end(sent, status: 200, unpacked: 3_210_000)
        XCTAssertEqual(bench.lines, ["request GET /projects: 200 in 0.40 s (3210 KB unpacked)"])
    }

    func testMeasuredSizesAndTimesAreWritten() {
        let bench = Bench(), log = bench.makeLog()
        let sent = log.begin(method: "GET", path: "/projects")
        sent.measured = .init(firstByte: 0.812, received: 700_400, connection: "h2, new connection, cellular")
        bench.wait(.milliseconds(6250))
        log.end(sent, status: 200, unpacked: 3_210_000)
        XCTAssertEqual(bench.lines, ["request GET /projects: 200 in 6.25 s (first byte 0.81 s, 700 KB, 3210 KB unpacked, "
                                     + "h2, new connection, cellular)"])
    }

    func testFailureIsWrittenAndACancelledRequestIsNot() {
        let bench = Bench(), log = bench.makeLog()
        let failed = log.begin(method: "GET", path: "/items/it_1")
        bench.wait(.seconds(1))
        log.end(failed, failure: URLError(.networkConnectionLost))
        let cancelled = log.begin(method: "GET", path: "/items/it_1")
        bench.wait(.seconds(5))
        log.end(cancelled, failure: URLError(.cancelled))
        XCTAssertEqual(bench.lines, ["request GET /items/:id: failed in 1.00 s (NSURLErrorDomain -1005)"])
    }

    func testFailurePartWayKeepsWhatWasMeasured() {
        let bench = Bench(), log = bench.makeLog()
        let sent = log.begin(method: "GET", path: "/projects")
        sent.measured = .init(firstByte: 0.5, received: 700_400, connection: "h2")
        bench.wait(.seconds(20))
        log.end(sent, failure: URLError(.timedOut))
        XCTAssertEqual(bench.lines, ["request GET /projects: failed in 20.00 s (NSURLErrorDomain -1001, first byte 0.50 s, 700 KB, h2)"])
    }

    func testAServerErrorIsWrittenHoweverQuickAndARefusalIsNot() {
        let bench = Bench(), log = bench.makeLog()
        log.end(log.begin(method: "GET", path: "/projects"), status: 503, unpacked: 20)
        log.end(log.begin(method: "GET", path: "/projects"), status: 404, unpacked: 20)
        XCTAssertEqual(bench.lines, ["request GET /projects: 503 in 0.00 s (1 KB unpacked)"])
    }

    /// A finished request is remembered only while one it overlapped is
    /// still out.
    func testFinishedRequestsAreForgotten() {
        let bench = Bench(), log = bench.makeLog()
        let slow = log.begin(method: "GET", path: "/missions")
        for _ in 0..<5 { log.end(log.begin(method: "GET", path: "/items/it_1"), status: 200, unpacked: 1) }
        XCTAssertEqual(log.rememberedCount, 5)
        log.end(slow, status: 200, unpacked: 1)
        XCTAssertEqual(log.rememberedCount, 0)
    }

    // MARK: Through the API

    private func makeAPI(_ log: JournalRequestLog) -> JournalAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return JournalAPI(serverURL: URL(string: "https://chat.example.com")!,
                          urlSession: URLSession(configuration: config), token: "sesame", requestLog: log)
    }

    func testAPIRequestIsWrittenWithoutItsTokenOrQuery() async throws {
        let bench = Bench()
        let filler = String(repeating: "x", count: 600_000)
        StubURLProtocol.responses = ["/items": (200, #"{"items":[],"filler":"\#(filler)"}"#)]
        _ = try await makeAPI(bench.makeLog()).request(path: "/items", query: [URLQueryItem(name: "q", value: "private words")])
        let line = try XCTUnwrap(bench.lines.first)
        XCTAssertEqual(bench.lines.count, 1)
        XCTAssertTrue(line.hasPrefix("request GET /items: 200 in "), line)
        XCTAssertTrue(line.contains("600 KB unpacked"), line)
        XCTAssertFalse(line.contains("sesame") || line.contains("private"), line)
    }

    func testAPIRefusalEndsTheRequest() async throws {
        let bench = Bench(), log = bench.makeLog()
        StubURLProtocol.responses = [:]
        do { _ = try await makeAPI(log).request(path: "/items/it_1"); XCTFail("expected a 404") } catch {}
        XCTAssertEqual(log.runningCount, 0)
        XCTAssertEqual(bench.lines, [])
    }
}
