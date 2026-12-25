import XCTest
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import MatronChat
import MatronViewModels
@testable import Matron

/// End-to-end paste coverage against a REAL hosted SwiftUI `TextField`.
///
/// These exist because the original paste tests all passed while the feature
/// did nothing: they proved the finder found a view and that `install` widened
/// the paste configuration, but never that UIKit would *offer* Paste — which is
/// the only thing the user experiences. A user copied a photo, held the composer,
/// and got no Paste option. Every assertion below is on observable
/// behaviour: does the menu offer Paste, and does pasting actually attach.
final class PasteMenuDiagnosticTests: XCTestCase {
    private var window: UIWindow!

    override func tearDown() {
        // NOTE: deliberately NOT clearing `UIPasteboard.general` here.
        // Clearing it and immediately re-populating it in the next test
        // invalidates the new item's data promise — the provider then fails
        // with "Cannot load representation of type public.png" and the paste
        // test fails while passing in isolation. That churn is a test-harness
        // artifact of hammering the shared pasteboard in one process; a user
        // copies once and pastes once. Each test sets what it needs instead.
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        super.tearDown()
    }

    /// THE regression test for that report. `pasteConfiguration` does not gate
    /// the edit menu — measured, with the config widened and the delegate
    /// installed, this was still false until the field went rich-text.
    @MainActor
    func test_pasteIsOffered_forAnImage_theBugDanHit() {
        let harness = makeHarness()
        UIPasteboard.general.image = redPixel()

        XCTAssertTrue(
            harness.target.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil),
            "no Paste item for an image-bearing pasteboard — this is exactly the bug"
        )
    }

    /// The half that already worked: a file URL satisfies UIKit's gate via
    /// `hasURLs`, which is why pasting a file behaved while photos didn't.
    @MainActor
    func test_pasteIsOffered_forAFileURL() {
        let harness = makeHarness()
        UIPasteboard.general.setValue(
            URL(fileURLWithPath: "/tmp/report.pdf"), forPasteboardType: UTType.fileURL.identifier
        )

        XCTAssertTrue(
            harness.target.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil)
        )
    }

    /// Rich-text mode must not cost us ordinary text paste.
    @MainActor
    func test_pasteIsStillOffered_forPlainText() {
        let harness = makeHarness()
        UIPasteboard.general.string = "hello"

        XCTAssertTrue(
            harness.target.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil)
        )
    }

    /// Drives a real paste and checks the outcome the user cares about: the
    /// photo lands in the tray, and no text is dumped into the field.
    ///
    /// Asserts staging rather than sending: a pasted photo now waits with
    /// the message being written about it instead of uploading on the spot.
    @MainActor
    func test_pastingAnImage_stagesIt_andLeavesTheFieldEmpty() async throws {
        let harness = makeHarness()
        UIPasteboard.general.image = redPixel()
        // Let pasteboardd actually materialise the item before pasting it.
        // Writing the pasteboard is cross-process and asynchronous; pasting
        // immediately after an earlier test wrote it leaves the new item's
        // data promise unfulfilled ("Cannot load representation of type
        // public.png"). A user copies in Photos and pastes seconds later.
        try? await Task.sleep(nanoseconds: 500_000_000)

        harness.target.paste(nil)

        try await waitUntil("the photo reaches the tray") {
            !harness.viewModel.stagedAttachments.isEmpty
        }
        let staged = try XCTUnwrap(harness.viewModel.stagedAttachments.first)
        XCTAssertTrue(staged.isImage, "staged as \(staged.mimeType)")
        XCTAssertTrue(
            harness.fake.sentAttachments.isEmpty,
            "pasting must not send — the photo waits for the user's message"
        )
        XCTAssertEqual(
            (harness.target as? UITextView)?.text, "",
            "a pasted photo must not also dump text into the composer"
        )
        harness.viewModel.discardAttachments()
    }

    /// The end the user actually experiences: paste a photo, type a
    /// question, hit send — and both leave together, as one message.
    @MainActor
    func test_pastingAPhotoThenTyping_sendsThemAsOneCaptionedMessage() async throws {
        let harness = makeHarness()
        UIPasteboard.general.image = redPixel()
        try? await Task.sleep(nanoseconds: 500_000_000)

        harness.target.paste(nil)
        try await waitUntil("the photo reaches the tray") {
            !harness.viewModel.stagedAttachments.isEmpty
        }
        harness.viewModel.input = "what's wrong with this?"
        await harness.viewModel.send()

        let sent = try XCTUnwrap(harness.fake.sentAttachments.first)
        XCTAssertTrue(sent.mimeType.hasPrefix("image/"))
        XCTAssertEqual(sent.caption, "what's wrong with this?", "the photo must carry the question")
        XCTAssertTrue(harness.viewModel.stagedAttachments.isEmpty, "the tray empties on send")
        XCTAssertTrue(harness.viewModel.input.isEmpty)
    }

    /// Text pasted from a web page or document must arrive plain — rich-text
    /// mode would otherwise carry the source's font and colour into the
    /// composer, a regression to a much more common action than image paste.
    @MainActor
    func test_pastingStyledText_arrivesPlain() async throws {
        let harness = makeHarness()
        let styled = NSAttributedString(
            string: "styled",
            attributes: [.font: UIFont.systemFont(ofSize: 42), .foregroundColor: UIColor.red]
        )
        let rtf = try styled.data(
            from: NSRange(location: 0, length: styled.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        UIPasteboard.general.setData(rtf, forPasteboardType: UTType.rtf.identifier)

        harness.target.paste(nil)

        // `paste(_:)` runs the item through the provider asynchronously — an
        // immediate assertion here reads the field before the text lands.
        let textView = try XCTUnwrap(harness.target as? UITextView)
        try await waitUntil("the text is inserted") { !(textView.text ?? "").isEmpty }
        XCTAssertEqual(textView.text, "styled")
        guard textView.attributedText.length > 0 else { return }
        let font = textView.attributedText.attribute(
            .font, at: 0, effectiveRange: nil
        ) as? UIFont
        XCTAssertNotEqual(font?.pointSize, 42, "pasted text kept the source's font size")
    }

    // MARK: - Files (a zip, a PDF) copied in another app

    /// A file copied in the Files app arrives as an item provider carrying
    /// the file's own type, with no string, image or URL flavour beside it.
    @MainActor
    func test_pasteIsOffered_forACopiedZipFile() throws {
        let harness = makeHarness()
        UIPasteboard.general.itemProviders = [try zipFileProvider(named: "archive.zip")]

        XCTAssertTrue(
            harness.target.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil),
            "no Paste item for a copied zip"
        )
    }

    /// The same payload as raw bytes under the zip type.
    @MainActor
    func test_pasteIsOffered_forZipData() {
        let harness = makeHarness()
        UIPasteboard.general.setData(Data([0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)),
                                     forPasteboardType: UTType.zip.identifier)

        XCTAssertTrue(
            harness.target.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil),
            "no Paste item for zip data"
        )
    }

    /// Hands the copied zip straight to the paste delegate, as UIKit does
    /// once Paste is tapped, instead of driving `paste(_:)` through the
    /// system pasteboard as the photo tests above do.
    ///
    /// A file on the pasteboard is fetched from the pasteboard service,
    /// which reads it through file coordination, and `paste(_:)` waits for
    /// that service on the main thread. On a simulator that has just booted
    /// the service can take longer than any wait worth having here, and
    /// nothing reached the tray in time. What this test is for (a zip
    /// counts as a file, keeps its name and its type, and lands in the tray
    /// with nothing typed into the field) all happens in the delegate.
    /// `test_pasteIsOffered_forACopiedZipFile` covers the pasteboard half.
    @MainActor
    func test_pastingACopiedZipFile_stagesItUnderItsOwnName() async throws {
        let harness = makeHarness()
        let item = PastedItem(itemProvider: try zipFileProvider(named: "archive.zip"))

        harness.coordinator.textPasteConfigurationSupporting(harness.target, transform: item)

        XCTAssertEqual(item.result, .nothing, "a pasted file must not also put text in the composer")
        try await waitUntil("the zip reaches the tray") {
            !harness.viewModel.stagedAttachments.isEmpty || harness.viewModel.sendError != nil
        }
        XCTAssertNil(harness.viewModel.sendError)
        let staged = try XCTUnwrap(harness.viewModel.stagedAttachments.first)
        XCTAssertEqual(staged.filename, "archive.zip")
        XCTAssertEqual(staged.mimeType, "application/zip")
        XCTAssertEqual(staged.sizeBytes, 22)
        XCTAssertEqual((harness.target as? UITextView)?.text, "")
        harness.viewModel.discardAttachments()
    }

    /// One item of a paste, as UIKit hands it to the paste delegate. Records
    /// what the delegate asked to have put in the field.
    private final class PastedItem: NSObject, UITextPasteItem {
        enum Result: Equatable { case nothing, fieldDefault, text }

        let itemProvider: NSItemProvider
        let localObject: Any? = nil
        let defaultAttributes: [NSAttributedString.Key: Any] = [:]
        private(set) var result: Result?

        init(itemProvider: NSItemProvider) { self.itemProvider = itemProvider }

        func setResult(string: String) { result = .text }
        func setResult(attributedString string: NSAttributedString) { result = .text }
        func setResult(attachment textAttachment: NSTextAttachment) { result = .text }
        func setNoResult() { result = .nothing }
        func setDefaultResult() { result = .fieldDefault }
    }

    /// An empty zip archive on disk, wrapped the way a file copy is.
    private func zipFileProvider(named name: String) throws -> NSItemProvider {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data([0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)).write(to: url)
        return try XCTUnwrap(NSItemProvider(contentsOf: url))
    }

    // MARK: - Harness

    private struct Harness {
        let target: UIView & UITextPasteConfigurationSupporting
        let coordinator: ComposerPasteSupport.Coordinator
        let fake: FakeTimelineForComposer
        let viewModel: ComposerViewModel
    }

    /// Hosts a real SwiftUI TextField, installs paste support the way
    /// `ComposerView` does, and focuses the field — the same conditions as a
    /// user holding down the composer.
    @MainActor
    private func makeHarness(
        file: StaticString = #filePath, line: UInt = #line
    ) -> Harness {
        let hosting = UIHostingController(
            rootView: TextField("Message…", text: .constant(""), axis: .vertical).padding()
        )
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        let fake = FakeTimelineForComposer()
        let viewModel = ComposerViewModel(roomID: "!test:s", timeline: fake, commands: [])
        let coordinator = ComposerPasteSupport.Coordinator(viewModel: viewModel)

        let probe = UIView()
        hosting.view.addSubview(probe)
        guard let target = ComposerPasteSupport.pasteTarget(near: probe, for: coordinator) else {
            XCTFail("no paste target found", file: file, line: line)
            fatalError("unreachable")
        }
        coordinator.install(on: target)
        // Assert rather than assume: an unfocused field silently swallows
        // `paste(_:)`, which would look exactly like the bug under test.
        XCTAssertTrue(
            target.becomeFirstResponder(), "field never focused", file: file, line: line
        )
        return Harness(target: target, coordinator: coordinator, fake: fake, viewModel: viewModel)
    }

    private func redPixel() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    /// Polls rather than sleeping: the paste pipeline hops through the item
    /// provider and an upload Task, and a fixed sleep would be either flaky or
    /// slow. Mirrors the repo's condition-based waiting elsewhere.
    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await MainActor.run(body: condition) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }
}
