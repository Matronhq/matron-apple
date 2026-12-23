import SwiftUI
import MatronChat
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// Builds the `ImageGallery` the fullscreen viewer steps through, for the
/// two places an image can be opened from. Compiled into both apps (each
/// has its own `AppDependencies` type, so this cannot live in a shared
/// package).
enum ImageGalleries {
    /// Gallery for a chat-timeline tap: every image in the conversation,
    /// oldest → newest (so → / swipe-left means "newer", matching the
    /// direction the timeline reads), starting at the tapped one.
    ///
    /// The list comes straight from the journal store via the same
    /// mapping the media browser uses, so it covers the whole
    /// conversation rather than the loaded scrollback window. If the
    /// tapped URL isn't in the store yet (an outgoing image still
    /// uploading) or the environment is missing, the viewer falls back to
    /// just the tapped image.
    @MainActor
    static func conversation(
        tapped url: URL,
        image: Image,
        chatViewModel: ChatViewModel,
        deps: AppDependencies?,
        session: UserSession?
    ) -> ImageGallery {
        // The timeline holds the journal's small copy: shown at once,
        // replaced by the original as soon as it loads.
        let initial = ViewerImage(image: image, pixelSize: chatViewModel.imagePixelSize(for: url),
                                  animation: chatViewModel.imageAnimation(for: url), isPreview: true)
        guard let deps, let session else {
            return .single(image, pixelSize: initial.pixelSize, animation: initial.animation)
        }
        let media = deps.mediaService(for: session)
        let fetchOriginal = originalFetcher(media)
        let stored = (try? MediaBrowserViewModel.imageEntries(
            store: deps.journalStore(for: session),
            convoID: chatViewModel.roomID,
            serverURL: session.homeserverURL
        )) ?? []
        // Store order is newest first; the timeline reads the other way.
        let entries = stored.reversed().map {
            ImageGallery.Entry(id: String($0.id), url: $0.url, expired: $0.expired)
        }
        guard let start = entries.firstIndex(where: { $0.url == url }) else {
            // Just the tapped picture, still swapping its small copy for
            // the original once that loads.
            return ImageGallery(entries: [ImageGallery.Entry(id: url.absoluteString, url: url, expired: false)],
                                startIndex: 0, initial: initial, fetchOriginal: fetchOriginal) { url in
                guard let sized = await media.sizedImage(for: url) else { return nil }
                return ViewerImage(image: sized.image, pixelSize: sized.pixelSize, animation: sized.animation)
            }
        }
        return ImageGallery(entries: entries, startIndex: start, initial: initial,
                            fetchOriginal: fetchOriginal) { url in
            // The timeline's copies are the small previews: a neighbour
            // loads its original like any other.
            guard let sized = await media.sizedImage(for: url) else { return nil }
            return ViewerImage(image: sized.image, pixelSize: sized.pixelSize, animation: sized.animation)
        }
    }

    /// Gallery for a media-grid tap: the grid's own list in its own order
    /// (newest first), starting at the tapped cell, so "next" is the next
    /// cell on screen.
    @MainActor
    static func mediaGrid(
        items: [MediaBrowserViewModel.MediaEntry],
        tappedID: Int64,
        initial: ViewerImage,
        media: any MediaService
    ) -> ImageGallery {
        let entries = items.map {
            ImageGallery.Entry(id: String($0.id), url: $0.url, expired: $0.expired)
        }
        let start = items.firstIndex { $0.id == tappedID } ?? 0
        return ImageGallery(entries: entries, startIndex: start, initial: initial,
                            fetchOriginal: originalFetcher(media)) { url in
            guard let sized = await media.sizedImage(for: url) else { return nil }
            return ViewerImage(image: sized.image, pixelSize: sized.pixelSize, animation: sized.animation)
        }
    }

    /// Gallery for a tracker item/comment image-attachment tap (Task 10):
    /// the caller's own plain list of `serverURL/media/<ref>` URLs, in
    /// caller order, starting at the tapped one. `expired` (by position)
    /// marks the ones the journal deleted, which the viewer shows as
    /// unavailable without asking for them. `initial` is the tapped image when the caller
    /// has already resolved it (iOS fetches it before presenting, so the
    /// viewer opens on it at once); without one the viewer fetches on open
    /// like any non-tapped neighbour. `previewOnly` (by position) marks
    /// the ones of which only the journal's small preview is left: the
    /// viewer loads that and offers no Download.
    @MainActor
    static func urls(
        _ urls: [URL],
        names: [String?] = [],
        expired: [Bool] = [],
        previewOnly: [Bool] = [],
        tapped: URL,
        initial: ViewerImage? = nil,
        deps: AppDependencies?,
        session: UserSession?
    ) -> ImageGallery {
        let entries = urls.enumerated().map { i, url in
            ImageGallery.Entry(id: url.absoluteString, url: url,
                               expired: expired.indices.contains(i) && expired[i],
                               name: names.indices.contains(i) ? names[i] : nil,
                               previewOnly: previewOnly.indices.contains(i) && previewOnly[i])
        }
        let small = Set(entries.filter(\.previewOnly).compactMap(\.url))
        let start = entries.firstIndex(where: { $0.url == tapped }) ?? 0
        guard let deps, let session else {
            return ImageGallery(entries: entries, startIndex: start, initial: initial, load: { _ in nil })
        }
        let media = deps.mediaService(for: session)
        return ImageGallery(entries: entries, startIndex: start, initial: initial,
                            fetchOriginal: originalFetcher(media)) { url in
            if small.contains(url) {
                guard case .data(let sized) = await media.thumbnailOutcome(for: url, maxPixel: previewMaxPixel) else { return nil }
                return ViewerImage(image: sized.image, pixelSize: sized.pixelSize, animation: sized.animation)
            }
            guard let sized = await media.sizedImage(for: url) else { return nil }
            return ViewerImage(image: sized.image, pixelSize: sized.pixelSize, animation: sized.animation)
        }
    }

    /// Larger than any preview the journal makes (1024 px), so a kept
    /// preview decodes at its own size.
    static let previewMaxPixel: CGFloat = 2048

    /// The viewer's Download path: the stored file's bytes, as uploaded.
    static func originalFetcher(_ media: any MediaService) -> @MainActor (URL) async -> Data? {
        { url in await media.fetchBytes(mxcURL: url) }
    }
}
