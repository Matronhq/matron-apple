import Foundation
import ImageIO
import MatronJournal

/// Live `MediaService` backed by the journal server's `GET /media/:id`
/// endpoint. The endpoint is live server-side (not dormant) — an unknown or
/// expired blob ref currently returns an error body from the server, which
/// `JournalAPI.mediaData(blobRef:)` maps to a thrown `JournalAPIError`; this
/// service maps that (and any other failure) to `nil`, and the UI already
/// renders placeholders for `nil` image results.
public final class JournalMediaService: MediaService, @unchecked Sendable {
    private let api: JournalAPI
    /// Bytes already fetched, by blob id. Nil keeps every fetch on the
    /// network (tests, previews).
    private let cache: MediaDiskCache?

    public init(api: JournalAPI, cache: MediaDiskCache? = nil) {
        self.api = api
        self.cache = cache
    }

    /// Resolves a `serverURL/media/<ref>` URL to its raw bytes. Any URL not
    /// under that prefix (e.g. a legacy `mxc://` URL) returns `nil` without
    /// issuing a request.
    public func image(for url: URL) async -> Data? {
        if url.isFileURL { return Self.queuedFileData(url) }
        guard let blobRef = Self.blobRef(for: url, serverURL: api.serverURL) else { return nil }
        if let cached = await cache?.data(for: blobRef) { return cached }
        guard let data = try? await api.mediaData(blobRef: blobRef) else { return nil }
        await cache?.store(data, for: blobRef)
        return data
    }

    /// Surfaces the server's 404 as `.notFound` so the file-tap path can
    /// mark a reaped blob permanently unavailable instead of treating every
    /// failure as retryable. A URL outside this journal's media namespace is
    /// `.failure`, not `.notFound` — we know nothing definitive about it.
    public func fetchOutcome(mxcURL: URL) async -> MediaFetchOutcome {
        if mxcURL.isFileURL { return Self.queuedFileData(mxcURL).map { MediaFetchOutcome.data($0) } ?? .failure }
        guard let blobRef = Self.blobRef(for: mxcURL, serverURL: api.serverURL) else { return .failure }
        if let cached = await cache?.data(for: blobRef) { return .data(cached) }
        do {
            let data = try await api.mediaData(blobRef: blobRef)
            await cache?.store(data, for: blobRef)
            return .data(data)
        } catch JournalAPIError.notFound {
            return .notFound
        } catch {
            return .failure
        }
    }

    /// The journal's small copy of an image (`GET /media/<ref>/preview`),
    /// cached under its own key. When the original is already on disk it
    /// is used as it is, with no request. When the journal answers the
    /// file itself (a small image, no preview), it is cached as the
    /// original, so opening it later costs nothing. A 404 is either a
    /// missing blob or an older journal without the route: the original
    /// fetch then tells which.
    public func previewOutcome(mxcURL: URL) async -> MediaFetchOutcome {
        if mxcURL.isFileURL { return Self.queuedFilePreview(mxcURL).map { MediaFetchOutcome.data($0) } ?? .failure }
        guard let blobRef = Self.blobRef(for: mxcURL, serverURL: api.serverURL) else { return .failure }
        let previewKey = Self.previewCacheKey(blobRef)
        if let cached = await cache?.data(for: previewKey) { return .data(cached) }
        if let cached = await cache?.data(for: blobRef) { return .data(cached) }
        do {
            let (data, isOriginal) = try await api.mediaPreviewData(blobRef: blobRef)
            await cache?.store(data, for: isOriginal ? blobRef : previewKey)
            return .data(data)
        } catch JournalAPIError.notFound {
            return await fetchOutcome(mxcURL: mxcURL)
        } catch {
            return .failure
        }
    }

    /// `previewOutcome`'s first half, for the background prefetch: a 404
    /// (no blob, or a journal without the route) settles it without
    /// fetching the original, and nothing is decoded.
    public func prefetchPreview(mxcURL: URL) async -> Bool {
        guard let blobRef = Self.blobRef(for: mxcURL, serverURL: api.serverURL), let cache else { return true }
        let previewKey = Self.previewCacheKey(blobRef)
        if await cache.contains(previewKey) { return true }
        if await cache.contains(blobRef) { return true }
        do {
            let (data, isOriginal) = try await api.mediaPreviewData(blobRef: blobRef)
            // Too large for the cache (a big original served as its own
            // preview): it can never be kept, so fetching it again would
            // only repeat the download. Settled.
            guard cache.accepts(byteCount: data.count) else { return true }
            // Not kept otherwise (a failed write, say): worth trying again.
            return await cache.store(data, for: isOriginal ? blobRef : previewKey)
        } catch JournalAPIError.notFound {
            return true
        } catch {
            return false
        }
    }

    static func previewCacheKey(_ blobRef: String) -> String { "\(blobRef)#preview" }

    /// The bytes of an attachment still in the send queue, which the
    /// timeline names by its file on this device until it is delivered
    /// (`JournalTimelineService.pendingMediaItem`). Only a file directly
    /// inside the queue's own folder is read; any other file URL is not
    /// media and answers `nil`.
    static func queuedFileData(_ url: URL) -> Data? {
        guard url.isFileURL,
              url.deletingLastPathComponent().standardizedFileURL.path
                == MediaOutboxFiles.directory.standardizedFileURL.path
        else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    /// `queuedFileData` for drawing inline: a large still image is reduced
    /// to at most `maxPixel` on its longer side, as the journal's preview
    /// of a delivered one is, so a queue of full-size photos is not held
    /// decoded in memory. A small file, an animation, or anything that
    /// can't be reduced is returned as it is.
    static func queuedFilePreview(_ url: URL, maxPixel: Int = 1024) -> Data? {
        guard let data = queuedFileData(url) else { return nil }
        guard data.count > 1_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1
        else { return data }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        let reduced = NSMutableData()
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(reduced, "public.png" as CFString, 1, nil)
        else { return data }
        CGImageDestinationAddImage(destination, small, nil)
        return CGImageDestinationFinalize(destination) ? reduced as Data : data
    }

    public func voiceTranscript(mxcURL: URL, waitSeconds: Int) async -> VoiceTranscriptAnswer {
        guard let blobRef = Self.blobRef(for: mxcURL, serverURL: api.serverURL) else { return .none }
        switch try? await api.mediaTranscriptStatus(blobRef: blobRef, waitSeconds: waitSeconds) {
        case .done(let words)?: return .words(words)
        case .pending?: return .transcribing
        case .unavailable?: return .none
        case .unanswered?, nil: return .unanswered
        }
    }

    /// Extracts the blob reference from a URL of the form
    /// `serverURL/media/<ref>`: the same scheme, host and port as the
    /// server, under the server's own path. A journal served under a path
    /// (`https://example.com/journal`) has its media at
    /// `/journal/media/<ref>`, which is what every caller builds with
    /// `serverURL.appendingPathComponent("media")`. Anything else is not
    /// this journal's media and gets no request. `internal` so the matching
    /// rules are pinned by direct tests.
    static func blobRef(for url: URL, serverURL: URL) -> String? {
        guard url.scheme == serverURL.scheme,
              url.host == serverURL.host,
              url.port == serverURL.port
        else { return nil }

        var basePath = serverURL.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        let mediaPrefix = basePath + "/media/"
        guard url.path.hasPrefix(mediaPrefix) else { return nil }
        let ref = String(url.path.dropFirst(mediaPrefix.count))
        return ref.isEmpty ? nil : ref
    }
}
