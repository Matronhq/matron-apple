import SwiftUI
import UIKit
import UniformTypeIdentifiers
import MatronViewModels

/// Teaches the composer's text field to accept pasted photos and files.
///
/// SwiftUI's `TextField` exposes no paste hook, and UIKit only offers Paste in
/// the edit menu for content the field's `pasteConfiguration` accepts — with a
/// photo on the pasteboard a stock text field doesn't advertise Paste at all.
/// So we reach the backing text view (the same walk-the-native-hierarchy idiom
/// as `captureNativeScrollView`), widen its paste configuration, and claim the
/// non-text items via `UITextPasteDelegate`.
///
/// Attach as a `.background` of the `TextField`. If the backing view can't be
/// found the composer degrades to today's behaviour — text pastes, photos
/// don't — rather than breaking.
///
/// Serves both composers — chat (`ComposerViewModel`) and a tracker item's
/// reply (`ItemDetailViewModel`) — through `AttachmentStaging`: a pasted
/// photo lands in whichever tray the field belongs to.
struct ComposerPasteSupport: UIViewRepresentable {
    let viewModel: any AttachmentStaging

    func makeCoordinator() -> Coordinator { Coordinator(viewModel: viewModel) }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isUserInteractionEnabled = false
        view.isHidden = true
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        uiView.coordinator = context.coordinator
        uiView.installIfNeeded()
    }

    /// Zero-size helper view whose only job is to be a sibling of the text
    /// field so we can find it.
    final class InstallerView: UIView {
        var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installIfNeeded()
            // SwiftUI mounts this helper BEFORE the sibling field's text
            // view (measured: the installer's host is the first subview, the
            // `TextViewAdaptor` host is added after it), so on first mount
            // the walk finds nothing. Until now the install only happened on
            // a later `updateUIView` — the chat composer re-renders on every
            // keystroke, but a field that hasn't been typed in (paste a
            // screenshot first, then write about it) could sit without
            // Paste for images. One retry on the next main-queue turn, once
            // the field has mounted, closes that window.
            if window != nil, coordinator?.needsInstall == true {
                DispatchQueue.main.async { [weak self] in self?.installIfNeeded() }
            }
        }

        /// `updateUIView` runs on every keystroke (the composer body reads
        /// `viewModel.input`), so the hierarchy search is gated on the
        /// coordinator having lost its target — otherwise every character
        /// typed would walk the view tree.
        func installIfNeeded() {
            guard window != nil, let coordinator, coordinator.needsInstall,
                  let target = ComposerPasteSupport.pasteTarget(near: self, for: coordinator) else { return }
            coordinator.install(on: target)
        }
    }

    /// Finds the text view backing the sibling SwiftUI `TextField`: walk up
    /// the ancestors, searching each one's subtree, so the nearest text view —
    /// this composer's own — is the one found.
    ///
    /// Only a field that can be typed in is a candidate, and a text view
    /// whose paste delegate is ANOTHER live composer's coordinator never is. SwiftUI mounts this helper before
    /// its own field, so the first walk can reach past it — and during a
    /// push (a tracker item opened over a chat, a new chat over an old one)
    /// the other composer's field is still in the window. Taking it would
    /// move that composer's weak `pasteDelegate` to this coordinator, and
    /// after popping back its image paste would silently be dead until it
    /// remounted. Skipping it leaves the walk empty-handed; the deferred
    /// retry in `didMoveToWindow` (or the next `updateUIView`) then finds
    /// this composer's own field.
    ///
    /// The walk also stops at the page the composer is on: its field is a
    /// sibling of this helper, so it is never outside the view of the
    /// nearest view controller. Climbing on reaches the pages underneath
    /// (the list an item was opened from, with its search field) and the
    /// navigation bar.
    static func pasteTarget(
        near view: UIView, for owner: Coordinator
    ) -> (UIView & UITextPasteConfigurationSupporting)? {
        var ancestor = view.superview
        while let current = ancestor {
            if let target = firstPasteTarget(in: current, for: owner) { return target }
            if current.next is UIViewController { return nil }
            ancestor = current.superview
        }
        return nil
    }

    private static func firstPasteTarget(
        in view: UIView, for owner: Coordinator
    ) -> (UIView & UITextPasteConfigurationSupporting)? {
        if let target = view as? (UIView & UITextPasteConfigurationSupporting) {
            if let other = target.pasteDelegate as? Coordinator, other !== owner { return nil }
            // The composer's field is a text view that can be typed in.
            // Anything else is in the window before this composer's field
            // has mounted, and a walk that settled on it would count as
            // installed and never look again: text that is only read (a
            // timeline's or a thread's prose), or a one-line field such as
            // a search field, which can't offer Paste for a picture anyway.
            guard let text = target as? UITextView, text.isEditable else { return nil }
            return text
        }
        for subview in view.subviews {
            if let target = firstPasteTarget(in: subview, for: owner) { return target }
        }
        return nil
    }

    /// Owns the paste delegation. Held by SwiftUI as the representable's
    /// coordinator, which matters: `pasteDelegate` is a weak reference.
    @MainActor
    final class Coordinator: NSObject, UITextPasteDelegate {
        private let viewModel: any AttachmentStaging
        private weak var target: (UIView & UITextPasteConfigurationSupporting)?

        init(viewModel: any AttachmentStaging) {
            self.viewModel = viewModel
            super.init()
        }

        /// True until we're installed on a text view that's still in a window.
        /// SwiftUI can rebuild the field underneath us, and a delegate left on
        /// a dead view accepts nothing — the same trap the horizontal-overflow
        /// lock hit in PR #53.
        var needsInstall: Bool {
            guard let target else { return true }
            return target.window == nil
        }

        func install(on target: UIView & UITextPasteConfigurationSupporting) {
            guard self.target !== target else { return }
            self.target = target
            // Keep the field's own identifiers so ordinary text paste still
            // works, but never mutate the configuration the view hands back:
            // the setter stores a copy whose backing store is an immutable
            // `__NSFrozenOrderedSetM`, so `addAcceptableTypeIdentifiers` on a
            // read-back configuration throws NSInvalidArgumentException. Two
            // coordinators can reach one view — during the push of a freshly
            // created conversation the new composer's hierarchy walk runs
            // while the old composer is still in the window — and the second
            // install crashed the app exactly that way (2026-08-08).
            let existing = target.pasteConfiguration?.acceptableTypeIdentifiers ?? []
            let attachmentTypes = [
                UTType.image.identifier,
                UTType.fileURL.identifier,
                UTType.data.identifier,
            ].filter { !existing.contains($0) }
            target.pasteConfiguration = UIPasteConfiguration(
                acceptableTypeIdentifiers: existing + attachmentTypes
            )
            target.pasteDelegate = self
            allowImagePasteMenu(on: target)
        }

        /// Makes UIKit *offer* Paste when the pasteboard holds an image.
        ///
        /// This is the load-bearing line, and it is not what you'd guess.
        /// `pasteConfiguration` has nothing to do with the edit menu: measured
        /// on a hosted `TextField`, with the configuration widened AND the
        /// delegate installed, `canPerformAction(paste:)` was still `false` for
        /// an image-bearing pasteboard — which is exactly the "no Paste option
        /// appears" bug. A `UITextView` gates the Paste item on
        /// `hasStrings || (allowsEditingTextAttributes && hasImages)`, so
        /// rich-text mode is the only switch that reveals it. Flipping it took
        /// the same measurement from `false` to `true`.
        ///
        /// File URLs never needed this (`hasURLs` already satisfies the gate),
        /// which is why pasting a file worked while pasting a photo did nothing.
        ///
        /// Rich-text mode alone would let pasted text keep the source's font and
        /// colour; `combineItemAttributedStrings` below strips that back to
        /// plain so the composer looks exactly as it did before.
        private func allowImagePasteMenu(on target: UIView & UITextPasteConfigurationSupporting) {
            (target as? UITextView)?.allowsEditingTextAttributes = true
        }

        func textPasteConfigurationSupporting(
            _ textPasteConfigurationSupporting: UITextPasteConfigurationSupporting,
            transform item: UITextPasteItem
        ) {
            let provider = item.itemProvider
            guard PastedAttachment.classify(provider) != .text else {
                item.setDefaultResult()
                return
            }
            // Nothing lands in the text field: a pasted attachment joins the
            // tray, exactly like a PhotosPicker selection, and leaves with
            // the message on Send.
            item.setNoResult()
            Task { @MainActor in
                do {
                    let url = try await PastedAttachment.stage(provider)
                    // The staged file is ours: the tray takes it over.
                    await viewModel.attachTemporaryFiles([url])
                } catch {
                    viewModel.reportAttachmentError(error.localizedDescription)
                }
            }
        }

        /// Strips formatting off pasted text.
        ///
        /// `allowImagePasteMenu` has to put the field in rich-text mode to make
        /// the Paste item appear for images at all, and the side effect would be
        /// that text pasted from a web page or a document arrives carrying its
        /// source font, size, and colour — a visible regression to a far more
        /// common action than the one being fixed. The composer sends a plain
        /// `String`, so flattening to the field's own typing attributes here
        /// keeps text paste looking exactly as it did before rich text was on.
        func textPasteConfigurationSupporting(
            _ textPasteConfigurationSupporting: UITextPasteConfigurationSupporting,
            combineItemAttributedStrings itemStrings: [NSAttributedString],
            for textRange: UITextRange
        ) -> NSAttributedString {
            let plain = itemStrings.map(\.string).joined()
            let attributes = (textPasteConfigurationSupporting as? UITextView)?.typingAttributes
            return NSAttributedString(string: plain, attributes: attributes)
        }
    }
}
