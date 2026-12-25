import XCTest
import MatronModels
import MatronViewModels
@testable import MatronMac

/// Which attachments play in the app's own player rather than going to the
/// default app (which for audio was Music), and with which engine.
final class MacAttachmentOpenerTests: XCTestCase {
    private func url(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    private func preview(_ name: String, mime: String? = nil) -> MediaPlayerPreview? {
        MediaPlayback.engine(filename: name, mime: mime).map {
            MediaPlayerPreview(filename: name, mime: mime, playback: $0, load: { nil })
        }
    }

    func testAudioAndVideoPlayInApp() {
        for name in ["voice-note.m4a", "clip.mp3", "take.wav", "sound.aiff",
                     "movie.mov", "screen.mp4", "Clip.MP4", "phone.m4v",
                     "web.webm", "Recording.WEBM", "film.mkv"] {
            XCTAssertTrue(MacAttachmentOpener.playsInApp(url(name)), name)
        }
    }

    func testEverythingElseOpensExternally() {
        for name in ["report.pdf", "notes.txt", "photo.png", "archive.zip", "attachment"] {
            XCTAssertFalse(MacAttachmentOpener.playsInApp(url(name)), name)
        }
    }

    func testPreviewKnowsVideoFromAudio() {
        XCTAssertEqual(preview("screen.mp4")?.isVideo, true)
        XCTAssertEqual(preview("movie.mov")?.isVideo, true)
        XCTAssertEqual(preview("screen.webm")?.isVideo, true)
        XCTAssertEqual(preview("voice-note.m4a")?.isVideo, false)
        XCTAssertEqual(preview("clip.mp3")?.isVideo, false)
    }

    func testUnnamedAttachmentKeepsItsTypeFromMime() {
        XCTAssertEqual(MacAttachmentOpener.fallbackFilename(mime: "audio/mp4"), "attachment.m4a")
        XCTAssertEqual(MacAttachmentOpener.fallbackFilename(mime: "audio/mpeg"), "attachment.mp3")
        XCTAssertEqual(MacAttachmentOpener.fallbackFilename(mime: "video/quicktime"), "attachment.mov")
        XCTAssertEqual(MacAttachmentOpener.fallbackFilename(mime: "video/webm"), "attachment.webm")
        XCTAssertEqual(MacAttachmentOpener.fallbackFilename(mime: "video/x-matroska"), "attachment.mkv")
        XCTAssertEqual(MacAttachmentOpener.fallbackFilename(mime: "application/x-nonsense"), "attachment")
        // A voice note sent without a name still plays in the app, as audio.
        let voice = MacAttachmentOpener.fallbackFilename(mime: "audio/mp4")
        XCTAssertTrue(MacAttachmentOpener.playsInApp(url(voice)))
        XCTAssertEqual(preview(voice)?.isVideo, false)
    }

    @MainActor
    func testPlayableClickOpensThePlayerBeforeTheFetch() {
        var shown: MediaPlayerPreview?
        var fetched = false
        MacAttachmentOpener.open(filename: "screen.webm", mime: "video/webm",
                                 load: { fetched = true; return nil },
                                 preview: { shown = $0 })
        XCTAssertEqual(shown?.playback, .web(sourceType: "video/webm"))
        XCTAssertFalse(fetched, "the player sheet runs the fetch itself")
    }

    func testWebPageDeclaresTheSourceTypeAndReportsErrors() {
        let page = WebMediaPlayer.page(fileName: "Screen recording #2.mkv", sourceType: "video/webm", isVideo: true)
        XCTAssertTrue(page.contains(#"<video controls autoplay playsinline><source src="Screen%20recording%20%232.mkv" type="video/webm">"#))
        XCTAssertTrue(page.contains("messageHandlers.matron.postMessage('error')"))
        XCTAssertTrue(page.contains("default-src 'none'"), "the page makes no network requests")
        let audio = WebMediaPlayer.page(fileName: "song.weba", sourceType: "audio/webm", isVideo: false)
        XCTAssertTrue(audio.contains("<audio controls autoplay>"))
    }
}

/// The WebKit player's failure callback captures the sheet's state, which
/// holds the player: `stop()` must let go of it, or the pair leaks.
final class WebMediaPlayerTests: XCTestCase {
    @MainActor
    func testStopReleasesTheFailureCallback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("clip.webm")
        try Data().write(to: file)

        var sentinel: NSObject? = NSObject()
        weak var weakSentinel = sentinel
        let player: WebMediaPlayer = autoreleasepool {
            WebMediaPlayer(file: file, sourceType: "video/webm", isVideo: true,
                           onFailure: { [sentinel] in _ = sentinel })
        }
        sentinel = nil
        XCTAssertNotNil(weakSentinel, "the callback holds it while the player plays")
        autoreleasepool { player.stop() }
        XCTAssertNil(weakSentinel)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WebMediaPlayer.pageURL(for: file).path))
    }
}

/// When a video chip's poster costs a background fetch.
///
/// Posters are fetched on `MacVideoThumbnails`' own queue, two at a time,
/// and the queue is shared with every other test. So a test waits for the
/// fetches it expects, up to `timeout`, instead of sleeping for a fixed time
/// that a busy machine can overrun.
final class MacVideoThumbnailsTests: XCTestCase {
    /// Long enough for the queue to finish another test's posters first. A
    /// passing test never waits it out.
    private let timeout: TimeInterval = 30

    /// Fetches can run at the same time on different threads, so the count
    /// takes a lock.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var fetches: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    @MainActor
    private func ask(_ name: String, blobRef: String = UUID().uuidString, size: Int64?,
                     counter: Counter, fetched: XCTestExpectation? = nil) {
        _ = MacVideoThumbnails.shared.poster(
            name: name, blobRef: blobRef, mime: nil, size: size,
            fetch: { counter.add(); fetched?.fulfill(); return nil })
    }

    /// Waits until the queue has finished every poster asked for before now.
    /// It runs two at a time, in the order they were asked for, so once two
    /// posters asked for now are both fetching, everything before them is done.
    @MainActor
    private func waitForTheQueue() async {
        let bothFetching = expectation(description: "two later posters are fetching at once")
        bothFetching.expectedFulfillmentCount = 2
        // One gate each: a stream has one reader, so two fetches can't share one.
        let gates = (1...2).map { _ in AsyncStream<Never>.makeStream() }
        defer { gates.forEach { $0.continuation.finish() } }
        for (index, gate) in gates.enumerated() {
            _ = MacVideoThumbnails.shared.poster(
                name: "later-\(index + 1).mp4", blobRef: UUID().uuidString, mime: nil, size: 1_000,
                fetch: {
                    bothFetching.fulfill()
                    for await _ in gate.stream {}
                    return nil
                })
        }
        await fulfillment(of: [bothFetching], timeout: timeout)
    }

    @MainActor
    func testSmallVideosAreFetchedForTheirPoster() async {
        let counter = Counter()
        let fetched = expectation(description: "both posters are fetched")
        fetched.expectedFulfillmentCount = 2
        ask("clip.webm", size: 2_000_000, counter: counter, fetched: fetched)
        ask("clip.mp4", size: 40_000_000, counter: counter, fetched: fetched)
        await fulfillment(of: [fetched], timeout: timeout)
        XCTAssertEqual(counter.fetches, 2)
    }

    @MainActor
    func testLargeUnsizedAndNonVideoFilesAreNotFetched() async {
        let counter = Counter()
        ask("long.mp4", size: MacVideoThumbnails.fetchLimit + 1, counter: counter)
        ask("unknown.webm", size: nil, counter: counter)
        ask("voice.m4a", size: 10_000, counter: counter)
        ask("report.pdf", size: 10_000, counter: counter)
        await waitForTheQueue()
        XCTAssertEqual(counter.fetches, 0)
    }

    @MainActor
    func testAFailedFetchIsNotRetriedOnRedraw() async {
        let counter = Counter()
        let blobRef = UUID().uuidString
        ask("clip.mp4", blobRef: blobRef, size: 1_000, counter: counter)
        await waitForTheQueue()
        // Two redraws once that fetch has come back with nothing.
        ask("clip.mp4", blobRef: blobRef, size: 1_000, counter: counter)
        ask("clip.mp4", blobRef: blobRef, size: 1_000, counter: counter)
        await waitForTheQueue()
        XCTAssertEqual(counter.fetches, 1)
    }

    func testPosterPageSeeksAndReportsTheFrameSize() {
        let page = WebPosterFrame.page(fileName: "screen recording.webm", sourceType: "video/webm")
        XCTAssertTrue(page.contains(#"<source src="screen%20recording.webm" type="video/webm">"#))
        XCTAssertTrue(page.contains("v.currentTime = Math.min(1"))
        XCTAssertTrue(page.contains("post('ready ' + v.videoWidth + 'x' + v.videoHeight)"))
        XCTAssertTrue(page.contains("default-src 'none'"))
    }
}

extension MacVideoThumbnailsTests {
    /// A click during a poster fetch takes that fetch's file rather than
    /// starting a second download.
    @MainActor
    func testAClickDuringAPosterFetchJoinsIt() async throws {
        let blobRef = UUID().uuidString
        let counter = Counter()
        let fetching = expectation(description: "the poster fetch has started")
        // The fetch waits on this until the click has found it. Opened on
        // the way out too, so a failed test can't leave the queue stuck.
        let (gate, openGate) = AsyncStream<Never>.makeStream()
        defer { openGate.finish() }
        _ = MacVideoThumbnails.shared.poster(
            name: "clip.mp4", blobRef: blobRef, mime: nil, size: 1_000,
            fetch: {
                counter.add()
                fetching.fulfill()
                for await _ in gate {}
                return Data("not really a movie".utf8)
            })
        await fulfillment(of: [fetching], timeout: timeout)
        // `inFlightFile` runs on the main actor without a break until it
        // waits on the fetch, so this task only runs once it has found it.
        Task { @MainActor in openGate.finish() }
        let joined = await MacVideoThumbnails.shared.inFlightFile(name: "clip.mp4", blobRef: blobRef)
        XCTAssertEqual(joined, AttachmentTempFiles.destination(name: "clip.mp4", blobRef: blobRef))
        XCTAssertEqual(counter.fetches, 1)
        let file = try XCTUnwrap(joined)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
}
