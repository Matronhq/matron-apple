import Foundation
import SwiftUI
import ImageIO
import MatronModels

/// Resolves attachment URLs (`<server>/media/<blob ref>`, as carried by
/// `TimelineItem.image(url:…)` / `.file(url:…)`) into raw bytes the UI can
/// decode. The bytes need the session's credentials (`JournalAPI`), so they
/// can't be fetched with a plain `URLSession`. The `mxcURL:` parameter
/// labels are historical; they take these URLs.
///
/// Lives in `MatronChat` (next to `TimelineService`) rather than its own
/// SPM target, with the same protocol-and-fake pattern.
public protocol MediaService: Sendable {
    /// Resolve an attachment URL to image data. Returns `nil` if the URL is
    /// not one of this server's media URLs or the fetch fails (network
    /// error, missing media).
    func image(for mxc: URL) async -> Data?

    /// Like `fetchBytes(mxcURL:)` but distinguishes a definitive "this blob
    /// no longer exists" (HTTP 404 — permanent: blob ids are immutable, and
    /// the journal's media reaper deletes blobs for over-quota users) from a
    /// transient failure worth retrying. A protocol requirement (with a
    /// default) rather than extension-only so existentials dispatch to the
    /// live service's override, not statically to the default.
    func fetchOutcome(mxcURL: URL) async -> MediaFetchOutcome

    /// The bytes to draw an image attachment inline: the journal's small
    /// copy of it (at most 1024 px on its longer side) when it has one,
    /// else the file itself. `.notFound` as for `fetchOutcome`. The
    /// fullscreen viewer, Download and Copy still fetch the original.
    func previewOutcome(mxcURL: URL) async -> MediaFetchOutcome

    /// Puts the journal's small copy of an image in the on-disk cache ahead
    /// of time, so a thread shows it at once. Never downloads an original
    /// the journal has a preview for, and never falls back to the original
    /// when the preview route is missing. True when there is nothing more
    /// to do (cached, or gone); false for a failure worth trying again.
    func prefetchPreview(mxcURL: URL) async -> Bool

    /// The words the journal transcribed a voice note into at upload
    /// (`GET /media/:id/transcript`), waiting up to `waitSeconds` while it
    /// is still working on them.
    func voiceTranscript(mxcURL: URL, waitSeconds: Int) async -> VoiceTranscriptAnswer
}

/// The journal's answer about a voice note's words.
public enum VoiceTranscriptAnswer: Sendable, Equatable {
    case words(String)
    /// Still transcribing when the wait ran out.
    case transcribing
    /// No words, and none coming from the journal: transcription is off,
    /// it failed, or the note was silent.
    case none
    /// The request got no answer (offline, a server error): ask again later.
    case unanswered
}

/// Outcome of a media fetch where the caller needs to tell "gone forever"
/// from "try again" — the file-attachment tap path uses `.notFound` to flip
/// the chip to its Expired state.
public enum MediaFetchOutcome: Sendable {
    case data(Data)
    /// The server definitively reports the blob missing (404). Permanent.
    case notFound
    /// Anything else — network error, auth failure, decode problem.
    case failure
}

public extension MediaService {
    /// Default: no status information available, so a nil byte result is a
    /// plain (retryable) failure. Fakes get this for free; `JournalMediaService` overrides it to surface the 404.
    func fetchOutcome(mxcURL: URL) async -> MediaFetchOutcome {
        if let data = await image(for: mxcURL) { return .data(data) }
        return .failure
    }

    /// Default: no previews, the file itself (fakes, previews).
    func previewOutcome(mxcURL: URL) async -> MediaFetchOutcome {
        await fetchOutcome(mxcURL: mxcURL)
    }

    /// Default: nothing to prefetch into.
    func prefetchPreview(mxcURL: URL) async -> Bool { true }

    /// Default: no journal to ask (fakes, previews).
    func voiceTranscript(mxcURL: URL, waitSeconds: Int) async -> VoiceTranscriptAnswer { .none }
}

public extension MediaService {
    /// Generic bytes accessor used by the fullscreen-attachment
    /// preview path (file attachments → temp-file → QuickLook /
    /// ShareLink). The media fetch is kind-agnostic; the existing
    /// `image(for:)` already returns the raw bytes — `fetchBytes(mxcURL:)`
    /// exists as a clearer name
    /// for non-image call sites so the public surface signals intent
    /// without needing two parallel implementations on the live
    /// service. Default implementation forwards to `image(for:)`.
    func fetchBytes(mxcURL: URL) async -> Data? {
        await image(for: mxcURL)
    }
}

/// A decoded chat image together with its native bitmap dimensions.
/// The pixel size exists because SwiftUI's `Image` is opaque — once
/// wrapped, the bitmap's resolution is unrecoverable, and the Mac
/// fullscreen viewer needs it to size its sheet without stretching the
/// bitmap past 1:1 (the "small and pixelated" preview bug).
public struct SizedImage {
    public let image: Image
    /// Native bitmap size in pixels — NOT the DPI-scaled point size
    /// `NSImage.size` reports (a 144-DPI screenshot's point size is half
    /// its pixel size).
    public let pixelSize: CGSize
    /// The frames to play when the file is an animated GIF, APNG or WebP;
    /// `image` is then its first frame, the still shown under Reduce
    /// Motion and until the first frame is decoded.
    public let animation: AnimatedImageSource?

    public init(image: Image, pixelSize: CGSize, animation: AnimatedImageSource? = nil) {
        self.image = image
        self.pixelSize = pixelSize
        self.animation = animation
    }
}

public extension MediaService {
    /// Convenience wrapper that decodes the resolved bytes into a SwiftUI
    /// `Image`. Cross-platform: iOS uses `UIImage`, macOS uses `NSImage`.
    /// Returns `nil` if the bytes don't decode as a known image format.
    func swiftUIImage(for mxc: URL) async -> Image? {
        await sizedImage(for: mxc)?.image
    }

    /// `swiftUIImage(for:)` plus the decoded bitmap's pixel dimensions.
    /// Protocol-extension so every implementation (live and fakes) gets
    /// it from the existing `image(for:)` bytes.
    func sizedImage(for mxc: URL) async -> SizedImage? {
        guard let data = await image(for: mxc) else { return nil }
        return SizedImage.decode(data)
    }
}

public extension MediaService {
    /// The image decoded no larger than `maxPixel` on its longer side, for
    /// a surface that shows it small (an item thread's 280 pt box). The
    /// full bitmap of a 4K screenshot is over 30 MB, and SwiftUI decodes
    /// it on the main thread the first time it is drawn; a thread with
    /// thirty of them stuttered as each scrolled in and could run the app
    /// out of memory. Decoded here, off the main thread, and never
    /// enlarged. `pixelSize` is the decoded bitmap's.
    ///
    /// Fetches the journal's preview (`previewOutcome`), not the file: a
    /// 5 MB screenshot is a 150 KB download.
    func thumbnailImage(for mxc: URL, maxPixel: CGFloat) async -> SizedImage? {
        guard case .data(let data) = await thumbnailOutcome(for: mxc, maxPixel: maxPixel) else { return nil }
        return data
    }

    /// `thumbnailImage`, telling a blob the journal no longer has
    /// (`.notFound`, permanent) from a failure worth retrying.
    func thumbnailOutcome(for mxc: URL, maxPixel: CGFloat) async -> ThumbnailOutcome {
        switch await previewOutcome(mxcURL: mxc) {
        case .notFound: return .notFound
        case .failure: return .failure
        case .data(let data):
            let sized = await Task.detached(priority: .userInitiated) {
                SizedImage.decodeThumbnail(data, maxPixel: maxPixel)
            }.value
            return sized.map { .data($0) } ?? .failure
        }
    }
}

/// `MediaService.thumbnailOutcome`'s answer.
public enum ThumbnailOutcome {
    case data(SizedImage)
    /// The journal no longer has the blob (404). Permanent.
    case notFound
    case failure
}

public extension SizedImage {
    /// Decodes raw bytes into a bitmap no larger than `maxPixel` on its
    /// longer side, upright, ready to draw (nothing is left to decode when
    /// it first reaches the screen).
    static func decodeThumbnail(_ data: Data, maxPixel: CGFloat) -> SizedImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let pixels = CGSize(width: cg.width, height: cg.height)
        // The player decodes its own frames at the size it draws them, so
        // the thumbnail's limit doesn't apply to it.
        let animation = AnimatedImageSource(data: data)
        #if canImport(UIKit) && !os(macOS)
        return SizedImage(image: Image(uiImage: UIImage(cgImage: cg)), pixelSize: pixels, animation: animation)
        #elseif os(macOS)
        return SizedImage(image: Image(nsImage: NSImage(cgImage: cg, size: .zero)), pixelSize: pixels,
                          animation: animation)
        #else
        return nil
        #endif
    }

    /// Decodes raw bytes into a `SizedImage`. Extracted from
    /// `sizedImage(for:)` so callers that fetch through
    /// `fetchOutcome(mxcURL:)` (which must see the 404, not just nil
    /// bytes) can reuse the exact same decode.
    static func decode(_ data: Data) -> SizedImage? {
        #if canImport(UIKit) && !os(macOS)
        guard let ui = UIImage(data: data) else { return nil }
        // `UIImage(data:)` always decodes at scale 1, but multiply anyway
        // so a future scale-aware decode keeps the pixel math right.
        let pixels = CGSize(width: ui.size.width * ui.scale,
                            height: ui.size.height * ui.scale)
        return SizedImage(image: Image(uiImage: ui), pixelSize: pixels,
                          animation: AnimatedImageSource(data: data))
        #elseif os(macOS)
        guard let ns = NSImage(data: data) else { return nil }
        // `NSImage.size` is DPI-scaled points; the real resolution lives
        // on the bitmap reps. Take the largest rep (HEIC containers also
        // carry an embedded thumbnail rep). Vector reps report 0 pixels —
        // fall back to the point size for those.
        let repSizes: [CGSize] = ns.representations.compactMap { rep in
            let size = CGSize(width: CGFloat(rep.pixelsWide),
                              height: CGFloat(rep.pixelsHigh))
            return size.width > 0 && size.height > 0 ? size : nil
        }
        let largest = repSizes.max { a, b in
            a.width * a.height < b.width * b.height
        }
        let pixels = largest ?? ns.size
        return SizedImage(image: Image(nsImage: ns), pixelSize: pixels,
                          animation: AnimatedImageSource(data: data))
        #else
        return nil
        #endif
    }
}
