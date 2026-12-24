import Foundation
import UniformTypeIdentifiers

/// A file the user has attached but not yet sent.
///
/// Attachments used to upload the instant they were picked, pasted or
/// dropped, which meant a photo reached claude as its own context-free turn
/// — the user's explanation arrived afterwards as a separate message, and
/// claude could (and did) start answering the bare image before it landed.
/// Staging holds attachments in the composer so they leave with the text
/// that explains them, as one turn.
///
/// The bytes are copied into `stagingDirectory` at attach time rather than
/// read at send time. Three of the six attach routes hand over a URL we
/// don't own — a security-scoped `fileImporter` result, a drag-and-drop
/// promise, a pasteboard temp file — and none of them guarantee the URL is
/// still readable once the user has typed a sentence and hit send. Copying
/// up front also means an unreadable file fails while the user is still
/// looking at the picker, not after they've composed a message.
public struct StagedAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// Location of OUR copy, inside `stagingDirectory`. Deleted when the
    /// attachment is removed, sent, or discarded.
    public let url: URL
    public let filename: String
    public let mimeType: String
    public let sizeBytes: Int
    /// The batch tag this attachment's frame carried when a send failed,
    /// or nil for an attachment that hasn't failed out of a batch. Freshly
    /// staged attachments never have one — the composer stamps it onto the
    /// unsent leftovers of a failed multi-attachment send so a retry can
    /// re-emit the frame under the SAME `batch_id`/`batch_index`/
    /// `batch_total`. The bridge gathers frames by batch id: a retried
    /// frame under the original id either deposits into the still-open
    /// gather (completing the message) or, if the batch already finalized,
    /// is routed down the per-frame path. A fresh id could do neither —
    /// the frame would sit waiting for siblings that already went out, and
    /// the user's one message would arrive fractured.
    public var batchTag: AttachmentBatchTag?
    /// An audio file the user picked, dropped or pasted, as opposed to a
    /// recording the app made: it goes out marked `as_file`, so the bridge
    /// delivers it as a file instead of transcribing it as a voice note.
    /// Set when it is staged, from where it came from, never guessed from
    /// the name at send time.
    public var sendsAsFile: Bool

    public init(id: UUID = UUID(), url: URL, filename: String, mimeType: String, sizeBytes: Int,
                batchTag: AttachmentBatchTag? = nil, sendsAsFile: Bool = false) {
        self.id = id
        self.url = url
        self.filename = filename
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.batchTag = batchTag
        self.sendsAsFile = sendsAsFile
    }

    /// Drives both the tray (thumbnail vs. file chip) and the send path
    /// (`sendImage` vs. `sendFile`), so the two can never disagree about
    /// what a given attachment is.
    public var isImage: Bool { mimeType.hasPrefix("image/") }

    /// Human-readable size for the tray's file chips.
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }

    /// Where staged copies live. The apps point it at a folder in
    /// Application Support at launch (`useStagingDirectory(_:)`): a reply
    /// that hasn't been sent is kept until it is sent or the user removes
    /// it, across leaving the page and restarting the app
    /// (`UnsentReplyStore`), and tmp may be emptied by the system while the
    /// app isn't running. Tests and previews keep the tmp default.
    public static var stagingDirectory: URL { stagingRoot.directory }

    /// Points `stagingDirectory` at `directory` (created if missing, and
    /// kept out of device backups). Call once, at launch, before anything
    /// is staged.
    public static func useStagingDirectory(_ directory: URL) {
        var directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        stagingRoot.directory = directory
    }

    /// Deletes every staged copy (sign-out: nothing the old account was
    /// writing may be left for the next one).
    public static func removeAllStagedCopies() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil) else { return }
        for entry in entries { try? fm.removeItem(at: entry) }
    }

    private final class StagingRoot: @unchecked Sendable {
        private let lock = NSLock()
        private var value = FileManager.default.temporaryDirectory
            .appendingPathComponent("staged-attachments", isDirectory: true)
        var directory: URL {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }
    private static let stagingRoot = StagingRoot()

    /// This copy's path inside `stagingDirectory` (`<id>/<filename>`) —
    /// what `UnsentReplyStore` saves, since the app's container path can
    /// change between launches (an update moves it on iOS).
    public var stagedPath: String {
        url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }

    /// Copies `source` into the staging directory and describes the result.
    ///
    /// The `UUID` directory (rather than a UUID filename prefix) keeps the
    /// user-visible filename intact — it's what the tray shows, what the
    /// journal event carries, and what claude sees in the upload annotation
    /// — while still letting two attachments with the same name coexist.
    public static func stage(copying source: URL) throws -> StagedAttachment {
        // Copied file to file rather than read into memory: an attachment
        // can be 100 MB. Only a regular file is accepted (a link is followed),
        // as reading one did; a folder is refused rather than copied whole.
        let file = source.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: source.path])
        }
        let id = UUID()
        let directory = stagingDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = source.lastPathComponent.isEmpty ? "attachment" : source.lastPathComponent
        let destination = directory.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: file, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? 0
        let type = mimeType(forExtension: source.pathExtension)
        // A file the user chose: audio goes as a file, never as a voice note.
        return StagedAttachment(
            id: id,
            url: destination,
            filename: name,
            mimeType: type,
            sizeBytes: size,
            sendsAsFile: type.hasPrefix("audio/")
        )
    }

    /// Like `stage(copying:)`, for a temporary file the app itself wrote:
    /// the file is MOVED into the staging directory (same volume, so no
    /// bytes are rewritten) and no longer exists at `source` afterwards.
    ///
    /// `filename` and `mimeType` override what the source's name implies —
    /// a voice note is recorded to a unique temp name but travels as
    /// `voice-note.m4a`, `audio/mp4`.
    public static func stage(moving source: URL, filename: String? = nil,
                             mimeType: String? = nil) throws -> StagedAttachment {
        let id = UUID()
        let directory = stagingDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let requested = filename ?? source.lastPathComponent
        let name = requested.isEmpty ? "attachment" : requested
        let destination = directory.appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        // Nothing may throw past the move: the file no longer exists at
        // `source`, so a caller falling back to it would find nothing.
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? 0
        return StagedAttachment(
            id: id,
            url: destination,
            filename: name,
            mimeType: mimeType ?? Self.mimeType(forExtension: (name as NSString).pathExtension),
            sizeBytes: size
        )
    }

    /// Best-effort removal of this attachment's staged copy. Failures are
    /// ignored: a file we couldn't delete is swept at the next launch
    /// (`UnsentReplyStore.sweepOrphans()`), not something worth surfacing
    /// to the user mid-compose.
    public func deleteStagedCopy() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Same rule `attachFiles(_:)` used before staging existed: the MIME
    /// type comes from the path extension, and an unmappable extension
    /// falls back to a generic binary rather than guessing.
    static func mimeType(forExtension ext: String) -> String {
        UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }
}
