import SwiftUI
import AppKit

/// Keeps the divider of the `HSplitView` it sits in where the user left it.
///
/// Put it in the background of the split's LAST pane. `HSplitView` opens
/// at a split of its own choosing and ignores its panes' ideal widths, so
/// this finds the `NSSplitView` behind it, moves the divider to the
/// remembered width once the split has laid out, and from then on saves the
/// pane's share of the split whenever the user drags the divider or the
/// window resizes.
///
/// The share goes straight to `UserDefaults`, never through an observed
/// value: a drag writes it on every step, and an observed value would
/// rebuild the chat beside the pane each time.
struct MacPaneDividerKeeper: NSViewRepresentable {
    let defaultsKey: String
    /// The pane width for a split this wide and a remembered share
    /// (`nil`: never dragged).
    let paneWidth: (_ containerWidth: CGFloat, _ share: Double?) -> CGFloat
    /// The share to remember for a pane this wide in a split this wide.
    let share: (_ paneWidth: CGFloat, _ containerWidth: CGFloat) -> Double?

    func makeNSView(context: Context) -> KeeperView { KeeperView(keeper: self) }

    func updateNSView(_ view: KeeperView, context: Context) { view.keeper = self }

    static func dismantleNSView(_ view: KeeperView, coordinator: ()) { view.stop() }

    final class KeeperView: NSView {
        var keeper: MacPaneDividerKeeper
        private weak var split: NSSplitView?
        private var observer: NSObjectProtocol?
        /// The remembered width has been put back; until then a resize is
        /// the split's own opening layout and is not saved.
        private var restored = false
        /// Moving the divider ourselves: not the user's choice, not saved.
        private var applying = false

        init(keeper: MacPaneDividerKeeper) {
            self.keeper = keeper
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return stop() }
            guard split == nil, let found = enclosingPaneSplit() else { return }
            split = found
            observer = NotificationCenter.default.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification, object: found, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.splitResized() }
            }
            DispatchQueue.main.async { [weak self] in self?.restoreIfLaidOut() }
        }

        func stop() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            split = nil
        }

        /// The nearest split view whose last pane holds this view.
        private func enclosingPaneSplit() -> NSSplitView? {
            var child: NSView = self
            var parent = superview
            while let view = parent {
                if let split = view as? NSSplitView, split.isVertical,
                   split.arrangedSubviews.count == 2, split.arrangedSubviews[1] === child {
                    return split
                }
                child = view
                parent = view.superview
            }
            return nil
        }

        /// The two panes' widths and the split's whole width, once laid out.
        private func widths() -> (chat: CGFloat, pane: CGFloat, total: CGFloat)? {
            guard let split, split.arrangedSubviews.count == 2 else { return nil }
            let chat = split.arrangedSubviews[0].frame.width
            let pane = split.arrangedSubviews[1].frame.width
            guard chat > 0, pane > 0 else { return nil }
            return (chat, pane, chat + pane + split.dividerThickness)
        }

        private func restoreIfLaidOut() {
            guard !restored, let split, let current = widths() else { return }
            restored = true
            let remembered = UserDefaults.standard.object(forKey: keeper.defaultsKey) as? Double
            let target = keeper.paneWidth(current.total, remembered)
            guard abs(target - current.pane) >= 1 else { return }
            applying = true
            split.setPosition(current.total - split.dividerThickness - target, ofDividerAt: 0)
            applying = false
        }

        private func splitResized() {
            guard restored else { return restoreIfLaidOut() }
            guard !applying, let current = widths(),
                  let share = keeper.share(current.pane, current.total) else { return }
            UserDefaults.standard.set(share, forKey: keeper.defaultsKey)
        }
    }
}
