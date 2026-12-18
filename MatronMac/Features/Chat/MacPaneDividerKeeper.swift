import SwiftUI
import AppKit

/// Keeps the divider of the `HSplitView` it sits in where the user left it.
///
/// Put it in the background of the split's LAST pane. `HSplitView` opens
/// at a split of its own choosing and ignores its panes' ideal widths, so
/// this finds the `NSSplitView` behind it and owns the divider's position:
///
/// - When the user drags this split's divider, the pane's share of the
///   split is saved.
/// - Any other resize (the split's first layouts, the window resizing,
///   the sidebar's divider moving) puts the divider back at the remembered
///   share. Only a drag ever changes what is remembered, and a layout pass
///   that lands after the first one cannot leave the pane at the wrong width.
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

    #if DEBUG
    /// Render harnesses move the divider with `setPosition`, which no
    /// mouse event backs: set this to count such moves as the user's drags.
    @MainActor static var treatsProgrammaticMovesAsDrags = false
    #endif

    final class KeeperView: NSView {
        var keeper: MacPaneDividerKeeper
        private weak var split: NSSplitView?
        private var observer: NSObjectProtocol?
        /// Moving the divider ourselves: neither the user's drag nor a
        /// layout to correct.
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
            DispatchQueue.main.async { [weak self] in self?.applyRemembered() }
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

        /// Whether this resize is the user dragging THIS split's divider:
        /// a mouse drag whose pointer is on the divider, outside a window
        /// resize. A sidebar divider drag or a window resize is not one.
        private func isUserDrag() -> Bool {
            #if DEBUG
            if MacPaneDividerKeeper.treatsProgrammaticMovesAsDrags { return true }
            #endif
            guard let split, let window, !window.inLiveResize,
                  let event = NSApp.currentEvent, event.type == .leftMouseDragged,
                  event.window === window, split.arrangedSubviews.count == 2 else { return false }
            let x = split.convert(event.locationInWindow, from: nil).x
            let divider = split.arrangedSubviews[0].frame.maxX + split.dividerThickness / 2
            return abs(x - divider) <= 12
        }

        /// Puts the divider at the remembered share of the split's current
        /// width (the default width when nothing is remembered).
        private func applyRemembered() {
            guard let split, let current = widths() else { return }
            let remembered = UserDefaults.standard.object(forKey: keeper.defaultsKey) as? Double
            let target = keeper.paneWidth(current.total, remembered)
            guard abs(target - current.pane) >= 1 else { return }
            applying = true
            split.setPosition(current.total - split.dividerThickness - target, ofDividerAt: 0)
            applying = false
        }

        private func splitResized() {
            guard !applying else { return }
            guard isUserDrag() else { return applyRemembered() }
            guard let current = widths(), let share = keeper.share(current.pane, current.total) else { return }
            UserDefaults.standard.set(share, forKey: keeper.defaultsKey)
        }
    }
}
