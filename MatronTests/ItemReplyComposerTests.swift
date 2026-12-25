import XCTest
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import MatronDesignSystem
import MatronModels
import MatronViewModels
@testable import Matron

/// A tracker item's reply composer on iOS takes attachments the way the chat
/// composer does: a pasted photo, a picked photo or file, and an iPad drop
/// all land in the reply's tray through the chat composer's own staging
/// code, and leave with the reply on Send (images posted
/// on their own the moment they arrived, and couldn't be pasted at all).
@MainActor
final class ItemReplyComposerTests: XCTestCase {
    /// Records what reached the tray instead of copying anything.
    private final class FakeStager: AttachmentStaging {
        /// Files the caller keeps (a Finder file, a picked original).
        var attached: [URL] = []
        /// Temp files the caller wrote and handed over.
        var temporaries: [URL] = []
        var errors: [String] = []
        func attachFiles(_ urls: [URL]) async { attached += urls }
        func attachTemporaryFiles(_ urls: [URL]) async { temporaries += urls }
        func reportAttachmentError(_ message: String) { errors.append(message) }
    }

    private func firstTextView(in view: UIView) -> UITextView? {
        if let found = view as? UITextView { return found }
        for sub in view.subviews {
            if let found = firstTextView(in: sub) { return found }
        }
        return nil
    }

    /// The field the host installs carries the chat composer's paste
    /// support: its backing text view gets the paste delegate and the
    /// rich-text switch that makes UIKit OFFER Paste for an image.
    func test_replyField_installsTheChatComposersPasteSupport() async throws {
        let composer = ItemCommentComposer(draft: .constant(""), isBusy: false,
                                           onSubmit: {}, onAttach: {}, onVoiceNote: {})
            .environment(\.itemCommentField, ItemDetailHost.replyField(stagingInto: FakeStager()))
        let hosting = UIHostingController(rootView: composer)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
        window.rootViewController = hosting
        window.isHidden = false
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()
        // Nothing re-renders the composer here (no typing), so this only
        // passes if the install happens on its own after mounting — the
        // state a user is in when they paste before typing.
        var textView: UITextView?
        for _ in 0..<50 {
            textView = firstTextView(in: hosting.view)
            if textView?.pasteDelegate is ComposerPasteSupport.Coordinator { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let field = try XCTUnwrap(textView, "the reply field is backed by a UIKit text view")
        XCTAssertTrue(field.pasteDelegate is ComposerPasteSupport.Coordinator)
        XCTAssertTrue(field.allowsEditingTextAttributes, "without this UIKit offers no Paste for an image")
        let accepted = field.pasteConfiguration?.acceptableTypeIdentifiers ?? []
        XCTAssertTrue(accepted.contains(UTType.image.identifier))
        window.isHidden = true
    }

    func test_startingANote_replacesTheReplyField() async throws {
        let composer = ItemCommentComposer(draft: .constant("A draft"), isBusy: false,
                                           onSubmit: {}, onAttach: {}, onVoiceNote: {})
            .environment(\.itemCommentField, ItemDetailHost.replyField(stagingInto: FakeStager()))
        let hosting = UIHostingController(rootView: composer.environment(\.itemCommentRecording, nil))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
        window.rootViewController = hosting
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        hosting.view.layoutIfNeeded()
        for _ in 0..<50 {
            if firstTextView(in: hosting.view) != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let field = try XCTUnwrap(firstTextView(in: hosting.view))

        // SwiftUI may keep a removed UIKit text view alive for a moment, so
        // check that the field the composer showed has left the window.
        let recording = ItemCommentRecording(start: nil, onCancel: {}, microphone: AnyView(EmptyView()))
        hosting.rootView = composer.environment(\.itemCommentRecording, recording)
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        for _ in 0..<150 {
            if field.window == nil || !field.isDescendant(of: hosting.view) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(field.window == nil || !field.isDescendant(of: hosting.view),
                      "the recording bar replaces the reply field")
    }

    /// Review, PR #274: an item opened over a chat is pushed while the chat
    /// composer's field is still in the window. The item field's paste
    /// install must not take the chat field's delegate — after popping
    /// back, chat's image paste would otherwise be dead (the delegate is
    /// weak, and the item's coordinator is gone).
    func test_openingAnItemOverAChat_leavesTheChatFieldsPasteAlone() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        let chat = UIHostingController(rootView: TextField("Message…", text: .constant(""), axis: .vertical)
            .background(ComposerPasteSupport(viewModel: FakeStager())))
        window.rootViewController = chat
        window.isHidden = false
        window.layoutIfNeeded()
        var chatField: UITextView?
        for _ in 0..<50 {
            chatField = firstTextView(in: chat.view)
            if chatField?.pasteDelegate != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let field = try XCTUnwrap(chatField)
        let chatCoordinator = try XCTUnwrap(field.pasteDelegate as? ComposerPasteSupport.Coordinator)

        // The push: the item's composer mounts in the same window, above the chat.
        var item: UIHostingController<AnyView>? = UIHostingController(rootView: AnyView(
            ItemCommentComposer(draft: .constant(""), isBusy: false, onSubmit: {}, onAttach: {}, onVoiceNote: {})
                .environment(\.itemCommentField, ItemDetailHost.replyField(stagingInto: FakeStager()))))
        item!.view.frame = CGRect(x: 0, y: 200, width: 390, height: 200)
        chat.view.addSubview(item!.view)
        item!.view.layoutIfNeeded()
        var itemField: UITextView?
        for _ in 0..<50 {
            itemField = firstTextView(in: item!.view)
            if itemField?.pasteDelegate != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(field.pasteDelegate === chatCoordinator, "the chat field keeps its own delegate during the push")
        XCTAssertTrue(itemField?.pasteDelegate is ComposerPasteSupport.Coordinator, "the item field gets its own")
        XCTAssertFalse(itemField?.pasteDelegate === chatCoordinator)

        // The pop.
        item!.view.removeFromSuperview()
        item = nil
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(field.pasteDelegate === chatCoordinator, "chat image paste still works after popping back")
        window.isHidden = true
    }

    /// The native thread draws its prose in text views of its own, above
    /// the reply field and mounted before it. The paste install must pass
    /// over them: settled on a thread's text, it never reaches the field,
    /// and the field offers no Paste for a copied photo.
    func test_replyFieldUnderTheNativeThread_getsThePasteSupport_notTheThreadsText() async throws {
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        let item = TrackerItem(id: "it_1", num: 1, kind: .question, title: "A thread", body: "The item's body.",
                               originConvoID: "c1", createdAt: t0, updatedAt: t0)
        let comments = (0..<3).map { (index: Int) -> TrackerComment in
            TrackerComment(id: "c\(index)", itemID: "it_1", author: index % 2 == 0 ? .agent : .user,
                           body: "Comment \(index).", createdAt: t0.addingTimeInterval(Double(index + 1) * 60))
        }
        let detail = ItemDetailView(
            model: .init(item: item, comments: comments, pending: [], availableResolutions: [.done], isBusy: false),
            draft: .constant(""), image: { _ in nil },
            onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
            onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in },
            now: t0.addingTimeInterval(86_400))
        let hosting = UIHostingController(rootView: ItemNativeThreadView(detail: detail)
            .environment(\.itemCommentField, ItemDetailHost.replyField(stagingInto: FakeStager())))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        window.layoutIfNeeded()

        var field: UITextView?
        for _ in 0..<50 {
            field = textViews(in: hosting.view).first(where: \.isEditable)
            if field?.pasteDelegate is ComposerPasteSupport.Coordinator { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let reply = try XCTUnwrap(field, "the reply field is backed by an editable text view")
        let prose = textViews(in: hosting.view).filter { !$0.isEditable }
        XCTAssertFalse(prose.isEmpty, "the thread draws its prose in text views")
        XCTAssertTrue(prose.allSatisfy { $0.pasteDelegate == nil }, "the thread's text is nobody's paste target")
        XCTAssertTrue(reply.pasteDelegate is ComposerPasteSupport.Coordinator)

        XCTAssertTrue(reply.becomeFirstResponder())
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertTrue(reply.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil),
                      "a copied photo must be offered Paste in the reply field")
        UIPasteboard.general.setData(Data("%PDF-1.4".utf8), forPasteboardType: UTType.pdf.identifier)
        XCTAssertTrue(reply.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil),
                      "and so must a copied document")
    }

    /// An item opened from a list with a search field: the list's page is
    /// still in the window, under the item's, when the reply field's paste
    /// install first looks around, before the reply field has mounted. It
    /// must not settle on the search field: the reply field then never got
    /// the paste support, and offered no Paste for a copied screenshot.
    func test_replyFieldOverAListWithASearchField_getsThePasteSupport_notTheSearchField() async throws {
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        let item = TrackerItem(id: "it_1", num: 1, kind: .question, title: "A thread", body: "The item's body.",
                               originConvoID: "c1", createdAt: t0, updatedAt: t0)
        let detail = ItemDetailView(
            model: .init(item: item, comments: [], pending: [], availableResolutions: [.done], isBusy: false),
            draft: .constant(""), image: { _ in nil },
            onOpenAttachment: { _ in }, onOpenLink: { _ in }, onOpenConversation: { _ in },
            onSubmit: {}, onAttach: {}, onVoiceNote: {}, onClose: { _ in },
            now: t0.addingTimeInterval(86_400))

        // The list's page, with its search field, and the item's page over
        // it, as a navigation push leaves them.
        let container = UIViewController()
        let list = UIViewController()
        let search = UISearchBar(frame: CGRect(x: 0, y: 60, width: 390, height: 56))
        list.view.addSubview(search)
        let page = UIHostingController(rootView: ItemNativeThreadView(detail: detail)
            .environment(\.itemCommentField, ItemDetailHost.replyField(stagingInto: FakeStager())))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.rootViewController = container
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        for child in [list, page] {
            container.addChild(child)
            child.view.frame = container.view.bounds
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
        }
        window.layoutIfNeeded()

        var field: UITextView?
        for _ in 0..<50 {
            field = textViews(in: page.view).first(where: \.isEditable)
            if field?.pasteDelegate is ComposerPasteSupport.Coordinator { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(search.searchTextField.pasteDelegate, "the list's search field is nobody's paste target")
        let reply = try XCTUnwrap(field, "the reply field is backed by an editable text view")
        XCTAssertTrue(reply.pasteDelegate is ComposerPasteSupport.Coordinator)

        XCTAssertTrue(reply.becomeFirstResponder())
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertTrue(reply.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil),
                      "a copied screenshot must be offered Paste in the reply field")
    }

    private func textViews(in view: UIView) -> [UITextView] {
        (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews(in:))
    }

    /// A picked photo goes to the tray (the chat composer's photo path), not
    /// out as its own comment.
    func test_pickedPhoto_isStagedInTheTray() async throws {
        let stager = FakeStager()
        let tmp = ComposerView.photoTempURL(ext: "heic")
        await ComposerView.stagePhotoData(Data([1, 2, 3]), to: tmp, viewModel: stager)
        XCTAssertEqual(stager.temporaries, [tmp], "the photo's temp file is handed over")
        XCTAssertEqual(try Data(contentsOf: tmp), Data([1, 2, 3]))
        try? FileManager.default.removeItem(at: tmp)
    }

    /// A picked or dropped file is read (inside its security scope) into a
    /// temp copy and staged — the chat composer's file path.
    func test_pickedOrDroppedFile_isStagedInTheTray() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID()).txt")
        try Data("notes".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let stager = FakeStager()
        await ItemDetailHost.stagePicked([source], into: stager)
        XCTAssertEqual(stager.temporaries.count, 1)
        XCTAssertEqual(stager.temporaries.first?.lastPathComponent.hasSuffix(source.lastPathComponent), true)
        XCTAssertEqual(try stager.temporaries.first.map { try Data(contentsOf: $0) }, Data("notes".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the user's original is never handed over")
        XCTAssertEqual(stager.errors, [])
    }

    /// Review, PR #274: an oversized pick is refused inside its security
    /// scope before any read — no temp copy, nothing staged.
    func test_oversizedPick_isRefusedBeforeItIsRead() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("huge-\(UUID()).mov")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: source) }
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(ItemDetailViewModel.maxAttachmentBytes + 1))
        try handle.close()
        let stager = FakeStager()
        await ItemDetailHost.stagePicked([source], into: stager)
        XCTAssertEqual(stager.temporaries, [])
        XCTAssertEqual(stager.attached, [])
        XCTAssertEqual(stager.errors, [ItemDetailViewModel.oversizeMessage(filename: source.lastPathComponent)])
    }
}
