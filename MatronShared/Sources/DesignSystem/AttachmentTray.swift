import SwiftUI
import MatronModels

/// The row of attachments waiting above the composer, shown between picking
/// something and sending it.
///
/// Shared rather than written twice: the tray is the only place a user sees
/// what's about to leave, and iOS and Mac disagreeing about that — one
/// showing a thumbnail where the other shows a chip, or one offering a
/// remove button the other doesn't — would be a difference nobody chose. The
/// same reason `attachFiles(_:)` is a single choke point in the view model.
///
/// Empty by design when there's nothing staged: the caller can render it
/// unconditionally and it takes no space.
public struct AttachmentTray: View {
    private let attachments: [StagedAttachment]
    private let onRemove: (UUID) -> Void
    /// The picture opened full size from the tray, if any.
    @State private var preview: StagedImagePreview?

    public init(attachments: [StagedAttachment], onRemove: @escaping (UUID) -> Void) {
        self.attachments = attachments
        self.onRemove = onRemove
    }

    public var body: some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { attachment in
                        StagedAttachmentChip(
                            attachment: attachment,
                            onPreview: { preview = StagedImagePreview(tapped: attachment, among: attachments) },
                            onRemove: { onRemove(attachment.id) })
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            // The tray can only ever be one row tall, but a ScrollView will
            // happily claim the whole composer if left to size itself.
            .frame(height: StagedAttachmentChip.side + 16)
            // The thumbnail is too small to tell one screenshot from
            // another: a tap opens the picture full size, where it can be
            // zoomed, kept (close) or removed.
            .sheet(item: $preview) { preview in
                AttachmentFullscreenViewer(
                    gallery: preview.gallery,
                    onRemove: { entry in
                        if let id = UUID(uuidString: entry.id) { onRemove(id) }
                    },
                    onDismiss: { self.preview = nil })
            }
        }
    }
}

/// One staged attachment: an image preview, or a labelled chip for anything
/// else, with a remove button.
struct StagedAttachmentChip: View {
    let attachment: StagedAttachment
    /// Opens the picture full size. Only an image that could be read is
    /// tappable: a file chip has nothing to show.
    var onPreview: (() -> Void)? = nil
    let onRemove: () -> Void

    /// Square side for the preview. Big enough to recognise a photo at a
    /// glance, small enough that several fit without the tray dominating a
    /// phone's composer.
    static let side: CGFloat = 56

    var body: some View {
        content
            .frame(width: attachment.isImage ? Self.side : nil, height: Self.side)
            .background(Color.matronCodeBg)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) { removeButton }
            // The button hangs over the corner, so the chip needs room for
            // it or it clips against the neighbouring attachment.
            .padding(.top, 6)
            .padding(.trailing, 6)
            // Two things to do with a staged picture, so two elements:
            // the picture (opens it) and the remove button. Combined into
            // one, VoiceOver had no way to open the preview.
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var content: some View {
        if attachment.isImage, let preview = ImagePreview.load(attachment.url) {
            Button { onPreview?() } label: {
                preview
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.side, height: Self.side)
                    .clipped()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onPreview == nil)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("Opens the picture full size")
            .accessibilityIdentifier("staged-attachment-preview")
            #if os(macOS)
            .help("Click to preview")
            #endif
        } else {
            HStack(spacing: 8) {
                Image(systemName: attachment.isImage ? "photo" : "doc")
                    .font(.title3)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename)
                        .font(.caption)
                        .lineLimit(1)
                    Text(attachment.formattedSize)
                        .font(.caption2)
                        .foregroundStyle(.matronSecondary)
                }
            }
            .padding(.horizontal, 10)
            // Without a ceiling one long filename pushes every other
            // attachment off the side of the tray.
            .frame(maxWidth: 160)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityLabel)
        }
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark.circle.fill")
                .font(.body)
                .symbolRenderingMode(.palette)
                // Two-tone so the glyph stays legible against a photo of
                // any colour — a plain tinted ✕ vanishes on a busy image.
                .foregroundStyle(.white, .black.opacity(0.6))
        }
        .buttonStyle(.plain)
        .offset(x: 6, y: -6)
        .accessibilityLabel("Remove \(attachment.filename)")
    }

    private var accessibilityLabel: String {
        let kind = attachment.isImage ? "Image" : "File"
        return "\(kind) attachment, \(attachment.filename), \(attachment.formattedSize)"
    }
}

/// Loads a staged image off disk for the tray's preview.
///
/// Deliberately synchronous and uncached: the file is local, already read
/// once at stage time, and the tray holds a handful of items at most — the
/// bytes are in the page cache. An async loader here would flash a
/// placeholder for a picture the user just chose, which reads as a bug.
enum ImagePreview {
    static func load(_ url: URL) -> Image? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #elseif canImport(AppKit)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return nil
        #endif
    }
}

/// The staged pictures as the fullscreen viewer steps through them, opened
/// on the one that was tapped.
struct StagedImagePreview: Identifiable {
    let id: UUID
    let gallery: ImageGallery

    /// - Parameters:
    ///   - tapped: the attachment whose thumbnail was tapped.
    ///   - attachments: everything staged; the pictures among them, in
    ///     tray order, are what the viewer steps through.
    init(tapped: StagedAttachment, among attachments: [StagedAttachment]) {
        id = tapped.id
        let images = attachments.filter(\.isImage)
        // The entry's id is the attachment's, so Remove in the viewer can
        // name the one to take out of the tray.
        let entries = images.map {
            ImageGallery.Entry(id: $0.id.uuidString, url: $0.url, expired: false, name: $0.filename)
        }
        gallery = ImageGallery(
            entries: entries,
            startIndex: images.firstIndex { $0.id == tapped.id } ?? 0,
            // Read here, not in the viewer: the file is local and the tray
            // has just drawn it, so the viewer opens on the picture.
            initial: Self.viewerImage(at: tapped.url),
            // No Download or Copy: the file is the user's own, not sent yet.
            fetchOriginal: nil,
            load: { url in
                let data = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
                return data.flatMap(Self.viewerImage(from:))
            })
    }

    static func viewerImage(at url: URL) -> ViewerImage? {
        (try? Data(contentsOf: url)).flatMap(viewerImage(from:))
    }

    /// The whole picture with its size in pixels, which the Mac viewer
    /// needs to zoom and pan.
    static func viewerImage(from data: Data) -> ViewerImage? {
        let animation = AnimatedImageSource(data: data)
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        return ViewerImage(image: Image(uiImage: image), pixelSize: pixels, animation: animation)
        #elseif canImport(AppKit)
        guard let image = NSImage(data: data) else { return nil }
        // `NSImage.size` is in points at the file's DPI; the bitmap reps
        // hold the real resolution (a HEIC also carries a thumbnail rep,
        // so take the largest).
        var pixels = image.size
        var area: CGFloat = 0
        for rep in image.representations {
            let size = CGSize(width: CGFloat(rep.pixelsWide), height: CGFloat(rep.pixelsHigh))
            if size.width > 0, size.height > 0, size.width * size.height > area {
                pixels = size
                area = size.width * size.height
            }
        }
        return ViewerImage(image: Image(nsImage: image), pixelSize: pixels, animation: animation)
        #else
        return nil
        #endif
    }
}
