import Foundation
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
