import XCTest
import MatronJournal
@testable import MatronChat

final class JournalMediaServiceTests: XCTestCase {
    private func makeService(cache: MediaDiskCache? = nil,
                             serverURL: String = "https://chat.example.com") -> JournalMediaService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaStubURLProtocol.self]
        let api = JournalAPI(serverURL: URL(string: serverURL)!,
                             urlSession: URLSession(configuration: config))
        return JournalMediaService(api: api, cache: cache)
    }

    func testImageForKnownBlobReturnsBytes() async throws {
        MediaStubURLProtocol.responses = ["/media/b1": (200, "PNGDATA")]
        let service = makeService()
        let result = await service.image(for: URL(string: "https://chat.example.com/media/b1")!)
        let data = try XCTUnwrap(result)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "PNGDATA")
    }

    /// An image still in the send queue is named by its file on this
    /// device: it is read from the queue's folder, with no request.
    func testAQueuedAttachmentIsReadFromTheQueueFolder() async throws {
        MediaStubURLProtocol.requestCount = 0
        let file = try MediaOutboxFiles.adopt(try scratchFile("PNGDATA"), localID: "media-service-\(UUID().uuidString)")
        defer { MediaOutboxFiles.remove(file) }
        let url = MediaOutboxFiles.url(for: file)
        let service = makeService()

        let bytes = await service.image(for: url)
        XCTAssertEqual(bytes, Data("PNGDATA".utf8))
        guard case .data(let preview) = await service.previewOutcome(mxcURL: url) else { return XCTFail("expected the file's bytes") }
        XCTAssertEqual(preview, Data("PNGDATA".utf8), "a small file is drawn as it is")
        guard case .data(let whole) = await service.fetchOutcome(mxcURL: url) else { return XCTFail("expected the file's bytes") }
        XCTAssertEqual(whole, Data("PNGDATA".utf8))
        XCTAssertEqual(MediaStubURLProtocol.requestCount, 0)
    }

    /// Any other file on the device is not media: nothing is read.
    func testAFileOutsideTheQueueFolderIsNotRead() async throws {
        let elsewhere = try scratchFile("SECRET")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let service = makeService()
        let bytes = await service.image(for: elsewhere)
        XCTAssertNil(bytes)
        guard case .failure = await service.previewOutcome(mxcURL: elsewhere) else { return XCTFail("expected a failure") }
        // Nor one in a folder inside the queue's.
        let nested = MediaOutboxFiles.directory.appendingPathComponent("nested-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: nested) }
        let inside = nested.appendingPathComponent("a.png")
        try Data("X".utf8).write(to: inside)
        let nestedBytes = await service.image(for: inside)
        XCTAssertNil(nestedBytes)
    }

    private func scratchFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-service-tests-\(UUID().uuidString).png")
        try Data(text.utf8).write(to: url)
        return url
    }

    func testImageForMissingBlobReturnsNil() async throws {
        MediaStubURLProtocol.responses = ["/media/b1": (404, #"{"error":"not_found"}"#)]
        let service = makeService()
        let data = await service.image(for: URL(string: "https://chat.example.com/media/b1")!)
        XCTAssertNil(data)
    }

    func testSecondFetchOfABlobIsServedFromTheDiskCache() async throws {
        MediaStubURLProtocol.responses = ["/media/b1": (200, "PNGDATA")]
        MediaStubURLProtocol.requestCount = 0
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JournalMediaServiceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://chat.example.com/media/b1")!

        let first = await makeService(cache: MediaDiskCache(directory: directory)).image(for: url)
        XCTAssertEqual(first, Data("PNGDATA".utf8))
        // A fresh service (a relaunch, or the chat reopened) with the same
        // cache directory doesn't go to the network again.
        let second = await makeService(cache: MediaDiskCache(directory: directory)).fetchOutcome(mxcURL: url)
        guard case .data(let data) = second else { return XCTFail("expected cached bytes") }
        XCTAssertEqual(data, Data("PNGDATA".utf8))
        XCTAssertEqual(MediaStubURLProtocol.requestCount, 1)
    }

    func testFailedFetchIsNotCached() async throws {
        MediaStubURLProtocol.responses = ["/media/b1": (404, #"{"error":"not_found"}"#)]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JournalMediaServiceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = MediaDiskCache(directory: directory)
        let url = URL(string: "https://chat.example.com/media/b1")!
        _ = await makeService(cache: cache).image(for: url)
        let cached = await cache.data(for: "b1")
        XCTAssertNil(cached)
    }

    func testImageForURLNotUnderMediaPathReturnsNilWithoutRequest() async throws {
        MediaStubURLProtocol.responses = [:]
        MediaStubURLProtocol.requestCount = 0
        let service = makeService()
        let data = await service.image(for: URL(string: "mxc://matrix.example.com/abc123")!)
        XCTAssertNil(data)
        XCTAssertEqual(MediaStubURLProtocol.requestCount, 0)
    }

    // MARK: - Previews

    private func tempCache() -> (MediaDiskCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JournalMediaServiceTests-\(UUID().uuidString)", isDirectory: true)
        return (MediaDiskCache(directory: directory), directory)
    }

    func testPreviewFetchesTheSmallCopyAndCachesItApartFromTheOriginal() async throws {
        MediaStubURLProtocol.reset()
        MediaStubURLProtocol.responses = ["/media/b1/preview": (200, "SMALL"), "/media/b1": (200, "ORIGINAL")]
        MediaStubURLProtocol.headers = ["/media/b1/preview": ["X-Matron-Preview": "downscaled"]]
        let (cache, directory) = tempCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://chat.example.com/media/b1")!
        let service = makeService(cache: cache)

        guard case .data(let preview) = await service.previewOutcome(mxcURL: url) else { return XCTFail("expected the preview") }
        XCTAssertEqual(String(decoding: preview, as: UTF8.self), "SMALL")
        // The viewer still gets the original, not the cached preview.
        guard case .data(let original) = await service.fetchOutcome(mxcURL: url) else { return XCTFail("expected the original") }
        XCTAssertEqual(String(decoding: original, as: UTF8.self), "ORIGINAL")
        // A second preview read is the disk cache's.
        _ = await makeService(cache: MediaDiskCache(directory: directory)).previewOutcome(mxcURL: url)
        XCTAssertEqual(MediaStubURLProtocol.requestedPaths, ["/media/b1/preview", "/media/b1"])
    }

    func testAPreviewThatIsTheFileItselfIsCachedAsTheOriginal() async throws {
        MediaStubURLProtocol.reset()
        MediaStubURLProtocol.responses = ["/media/b1/preview": (200, "TINY")]
        MediaStubURLProtocol.headers = ["/media/b1/preview": ["X-Matron-Preview": "original"]]
        let (cache, directory) = tempCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://chat.example.com/media/b1")!
        let service = makeService(cache: cache)
        _ = await service.previewOutcome(mxcURL: url)
        // Opening it costs no second download.
        guard case .data(let original) = await service.fetchOutcome(mxcURL: url) else { return XCTFail("expected cached bytes") }
        XCTAssertEqual(String(decoding: original, as: UTF8.self), "TINY")
        XCTAssertEqual(MediaStubURLProtocol.requestedPaths, ["/media/b1/preview"])
    }

    func testAnOriginalAlreadyOnDiskIsUsedForThePreviewWithNoRequest() async throws {
        MediaStubURLProtocol.reset()
        MediaStubURLProtocol.responses = ["/media/b1": (200, "ORIGINAL")]
        let (cache, directory) = tempCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://chat.example.com/media/b1")!
        let service = makeService(cache: cache)
        _ = await service.fetchOutcome(mxcURL: url)
        guard case .data(let data) = await service.previewOutcome(mxcURL: url) else { return XCTFail("expected bytes") }
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ORIGINAL")
        XCTAssertEqual(MediaStubURLProtocol.requestedPaths, ["/media/b1"])
    }

    func testAJournalWithoutPreviewsFallsBackToTheOriginal() async throws {
        MediaStubURLProtocol.reset()
        // An older journal: the route is unknown, so 404.
        MediaStubURLProtocol.responses = ["/media/b1": (200, "ORIGINAL")]
        let url = URL(string: "https://chat.example.com/media/b1")!
        guard case .data(let data) = await makeService().previewOutcome(mxcURL: url) else { return XCTFail("expected the original") }
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ORIGINAL")
        XCTAssertEqual(MediaStubURLProtocol.requestedPaths, ["/media/b1/preview", "/media/b1"])
    }

    func testAPreviewOfADeletedBlobIsNotFound() async throws {
        MediaStubURLProtocol.reset()
        let url = URL(string: "https://chat.example.com/media/b1")!
        guard case .notFound = await makeService().previewOutcome(mxcURL: url) else { return XCTFail("expected notFound") }
    }

    // MARK: - Prefetch

    func testPrefetchStoresThePreviewSoTheThreadReadsItWithNoRequest() async throws {
        MediaStubURLProtocol.reset()
        MediaStubURLProtocol.responses = ["/media/b1/preview": (200, "SMALL"), "/media/b1": (200, "ORIGINAL")]
        MediaStubURLProtocol.headers = ["/media/b1/preview": ["X-Matron-Preview": "downscaled"]]
        let (cache, directory) = tempCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://chat.example.com/media/b1")!
        let settled = await makeService(cache: cache).prefetchPreview(mxcURL: url)
        XCTAssertTrue(settled)
        // A later launch: the thread's preview read is the disk cache's.
        guard case .data(let data) = await makeService(cache: MediaDiskCache(directory: directory)).previewOutcome(mxcURL: url)
        else { return XCTFail("expected the cached preview") }
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "SMALL")
        // A second prefetch asks for nothing.
        _ = await makeService(cache: MediaDiskCache(directory: directory)).prefetchPreview(mxcURL: url)
        XCTAssertEqual(MediaStubURLProtocol.requestedPaths, ["/media/b1/preview"])
    }

    func testPrefetchNeverFallsBackToTheOriginal() async throws {
        MediaStubURLProtocol.reset()
        // An older journal without the route, or a deleted blob: 404.
        MediaStubURLProtocol.responses = ["/media/b1": (200, "ORIGINAL")]
        let (cache, directory) = tempCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settled = await makeService(cache: cache).prefetchPreview(mxcURL: URL(string: "https://chat.example.com/media/b1")!)
        XCTAssertTrue(settled, "a 404 is settled, not retried")
        XCTAssertEqual(MediaStubURLProtocol.requestedPaths, ["/media/b1/preview"])
        let cached = await cache.data(for: "b1")
        XCTAssertNil(cached)
    }

    func testAFileTooLargeForTheCacheIsSettledNotRefetched() async throws {
        MediaStubURLProtocol.reset()
        MediaStubURLProtocol.responses = ["/media/b1/preview": (200, String(repeating: "x", count: 64))]
        MediaStubURLProtocol.headers = ["/media/b1/preview": ["X-Matron-Preview": "original"]]
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JournalMediaServiceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = MediaDiskCache(directory: directory, maxEntryBytes: 16)
        let settled = await makeService(cache: cache).prefetchPreview(mxcURL: URL(string: "https://chat.example.com/media/b1")!)
        XCTAssertTrue(settled, "it can never be cached, so asking again would only download it again")
    }

    func testAFailedPrefetchIsWorthTryingAgain() async throws {
        MediaStubURLProtocol.reset()
        MediaStubURLProtocol.responses = ["/media/b1/preview": (502, "bad gateway")]
        let (cache, directory) = tempCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settled = await makeService(cache: cache).prefetchPreview(mxcURL: URL(string: "https://chat.example.com/media/b1")!)
        XCTAssertFalse(settled)
    }

    // MARK: - Which URLs are this journal's media

    private func ref(_ url: String, server: String) -> String? {
        JournalMediaService.blobRef(for: URL(string: url)!, serverURL: URL(string: server)!)
    }

    func testBlobRefOnAServerAtTheRoot() {
        XCTAssertEqual(ref("https://chat.example.com/media/b1", server: "https://chat.example.com"), "b1")
        XCTAssertNil(ref("https://chat.example.com/journal/media/b1", server: "https://chat.example.com"))
        XCTAssertNil(ref("https://chat.example.com/media/", server: "https://chat.example.com"))
        XCTAssertNil(ref("https://other.example.com/media/b1", server: "https://chat.example.com"))
        XCTAssertNil(ref("http://chat.example.com/media/b1", server: "https://chat.example.com"))
    }

    func testBlobRefOnAServerWithAnExplicitPort() {
        XCTAssertEqual(ref("https://chat.example.com:9810/media/b1", server: "https://chat.example.com:9810"), "b1")
        XCTAssertNil(ref("https://chat.example.com/media/b1", server: "https://chat.example.com:9810"))
        XCTAssertNil(ref("https://chat.example.com:9811/media/b1", server: "https://chat.example.com:9810"))
    }

    func testBlobRefOnAServerUnderAPath() {
        let server = "https://chat.example.com/journal"
        XCTAssertEqual(ref("https://chat.example.com/journal/media/b1", server: server), "b1")
        XCTAssertNil(ref("https://chat.example.com/media/b1", server: server))
        XCTAssertNil(ref("https://chat.example.com/journalx/media/b1", server: server))
        XCTAssertNil(ref("https://chat.example.com/other/media/b1", server: server))
        XCTAssertEqual(ref("https://chat.example.com:9810/journal/media/b1", server: "https://chat.example.com:9810/journal"), "b1")
    }

    func testBlobRefWhenTheServerURLHasATrailingSlash() {
        XCTAssertEqual(ref("https://chat.example.com/media/b1", server: "https://chat.example.com/"), "b1")
        XCTAssertEqual(ref("https://chat.example.com/journal/media/b1", server: "https://chat.example.com/journal/"), "b1")
    }

    /// The URL every caller builds, `serverURL/media/<ref>`, round-trips
    /// to a request at the journal's own path.
    func testImageOnAServerUnderAPathIsFetchedFromThatPath() async throws {
        MediaStubURLProtocol.responses = ["/journal/media/b1": (200, "PNGDATA")]
        let server = URL(string: "https://chat.example.com/journal")!
        let service = makeService(serverURL: server.absoluteString)
        let url = server.appendingPathComponent("media").appendingPathComponent("b1")
        let result = await service.image(for: url)
        XCTAssertEqual(result, Data("PNGDATA".utf8))
    }
}

/// Minimal stub `URLProtocol` for `JournalMediaService`'s underlying
/// `JournalAPI.mediaData(blobRef:)` call, mirroring the pattern used by
/// `PaginateStubURLProtocol` in `JournalTimelineServiceTests` (JournalTests'
/// own `StubURLProtocol` lives in a separate test target and isn't
/// importable here).
private final class MediaStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (Int, String)] = [:]
    /// Extra response headers, by path.
    nonisolated(unsafe) static var headers: [String: [String: String]] = [:]
    nonisolated(unsafe) static var requestCount = 0
    nonisolated(unsafe) static var requestedPaths: [String] = []

    static func reset() {
        responses = [:]; headers = [:]; requestCount = 0; requestedPaths = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requestCount += 1
        let path = request.url!.path
        Self.requestedPaths.append(path)
        let (status, body) = Self.responses[path] ?? (404, #"{"error":"not_found"}"#)
        let fields = ["Content-Type": "application/json"].merging(Self.headers[path] ?? [:]) { $1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
