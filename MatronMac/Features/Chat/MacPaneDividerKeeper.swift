import SwiftUI
import AppKit

/// Keeps the divider of the `HSplitView` it sits in where the user left it.
///
/// Put it in the background of the split's LAST pane. `HSplitView` opens
/// at a split of its own choosing and ignores its panes' ideal widths, so
/// this finds the `NSSplitView` behind it and owns the divider's position:
///
/// - While the user drags this split's divider (from a mouse-down on the
///   divider until the button is released), the divider is left alone,
///   and when the drag ends the pane's share of the split is saved if the
///   drag moved it.
/// - Any other resize (the split's first layouts, the window resizing,
///   the sidebar's divider moving) puts the divider back at the remembered
///   share. Only a drag ever changes what is remembered, and a layout pass
///   that lands after the first one cannot leave the pane at the wrong width.
///
/// - A double-click on the divider forgets what was remembered and puts the
///   pane back at its default width.
///
/// What is remembered goes straight to storage (`UserDefaults`), never
/// through an observed value, which would rebuild the chat beside the pane
/// when it changes.
struct MacPaneDividerKeeper: NSViewRepresentable {
    /// What is remembered (a share of the split, or a width: whatever
    /// `paneWidth` and `share` agree on), and where it is kept. Storing
    /// `nil` forgets it.
    let load: () -> Double?
    let store: (Double?) -> Void
    /// The pane width for a split this wide and a remembered value
    /// (`nil`: never dragged).
    let paneWidth: (_ containerWidth: CGFloat, _ share: Double?) -> CGFloat
    /// The value to remember for a pane this wide in a split this wide.
    let share: (_ paneWidth: CGFloat, _ containerWidth: CGFloat) -> Double?

    init(load: @escaping () -> Double?, store: @escaping (Double?) -> Void,
         paneWidth: @escaping (_ containerWidth: CGFloat, _ share: Double?) -> CGFloat,
         share: @escaping (_ paneWidth: CGFloat, _ containerWidth: CGFloat) -> Double?) {
        self.load = load
        self.store = store
        self.paneWidth = paneWidth
        self.share = share
    }

    /// Remembers under `defaultsKey` in the standard defaults.
    init(defaultsKey: String,
         paneWidth: @escaping (_ containerWidth: CGFloat, _ share: Double?) -> CGFloat,
         share: @escaping (_ paneWidth: CGFloat, _ containerWidth: CGFloat) -> Double?) {
        self.init(load: { UserDefaults.standard.object(forKey: defaultsKey) as? Double },
                  store: { value in
                      if let value { UserDefaults.standard.set(value, forKey: defaultsKey) }
                      else { UserDefaults.standard.removeObject(forKey: defaultsKey) }
                  },
                  paneWidth: paneWidth, share: share)
    }

    func makeNSView(context: Context) -> KeeperView { KeeperView(keeper: self) }

    func updateNSView(_ view: KeeperView, context: Context) { view.keeper = self }

    static func dismantleNSView(_ view: KeeperView, coordinator: ()) { view.stop() }

    final class KeeperView: NSView {
        var keeper: MacPaneDividerKeeper
        private weak var split: NSSplitView?
        private var observer: NSObjectProtocol?
        private var mouseMonitor: Any?
        /// A mouse-down landed on this split's divider and its button is
        /// not released yet: every resize until then is the user's drag.
        private var dragging = false
        /// The pane's width when the drag started: a click that moves
        /// nothing saves nothing.
        private var widthAtDragStart: CGFloat = 0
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
            // `queue: nil`: handled as the split posts it, inside the
            // resize, never after the drag's events have moved on.
            observer = NotificationCenter.default.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification, object: found, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.splitResized() }
            }
            // The mouse-down reaches the monitor before the split starts
            // tracking the drag. The split may track it in a loop of its
            // own that the monitor never sees, so the drag's end is also
            // checked once the run loop is back in its default mode, which
            // it only reaches after that loop.
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                if event.type == .leftMouseDown, event.clickCount == 2, self.isOnDivider(event) {
                    // A double-click resets the pane to its default width.
                    self.keeper.store(nil)
                    DispatchQueue.main.async { [weak self] in self?.applyRemembered() }
                    return event
                }
                if event.type == .leftMouseDown, self.isOnDivider(event) {
                    self.dragging = true
                    self.widthAtDragStart = self.widths()?.pane ?? 0
                    RunLoop.main.perform(inModes: [.default]) { [weak self] in
                        MainActor.assumeIsolated { self?.endDragIfReleased() }
                    }
                } else if event.type == .leftMouseUp, self.dragging {
                    DispatchQueue.main.async { [weak self] in self?.endDrag() }
                }
                return event
            }
            DispatchQueue.main.async { [weak self] in self?.applyRemembered() }
        }

        func stop() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            observer = nil
            mouseMonitor = nil
            split = nil
            dragging = false
        }

        /// Whether a mouse event in this window is on this split's divider:
        /// the split view itself takes the click (not the chat's scroller or
        /// anything else beside the line), and it lands by the divider.
        private func isOnDivider(_ event: NSEvent) -> Bool {
            guard let split, let window, event.window === window, split.arrangedSubviews.count == 2,
                  let container = split.superview else { return false }
            guard split.hitTest(container.convert(event.locationInWindow, from: nil)) === split else { return false }
            let point = split.convert(event.locationInWindow, from: nil)
            let divider = split.arrangedSubviews[0].frame.maxX + split.dividerThickness / 2
            return abs(point.x - divider) <= 6
        }

        /// After a split's own tracking loop the button is up and its
        /// mouse-up never reached the monitor: end the drag here. If the
        /// button is still down, the drag runs through ordinary events and
        /// the monitor's mouse-up ends it.
        private func endDragIfReleased() {
            if NSEvent.pressedMouseButtons & 1 == 0 { endDrag() }
        }

        /// Saves where the drag left the divider and stops treating
        /// resizes as the user's.
        private func endDrag() {
            guard dragging else { return }
            save()
            dragging = false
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

        /// Saves the pane's share, if the drag moved the divider.
        private func save() {
            guard let current = widths(), abs(current.pane - widthAtDragStart) >= 1,
                  let share = keeper.share(current.pane, current.total) else { return }
            keeper.store(share)
        }

        /// Puts the divider at the remembered share of the split's current
        /// width (the default width when nothing is remembered).
        private func applyRemembered() {
            guard let split, let current = widths() else { return }
            let remembered = keeper.load()
            let target = keeper.paneWidth(current.total, remembered)
            guard abs(target - current.pane) >= 1 else { return }
            applying = true
            split.setPosition(current.total - split.dividerThickness - target, ofDividerAt: 0)
            applying = false
        }

        private func splitResized() {
            guard !applying else { return }
            // During a drag the divider is the user's: saved once it ends.
            guard dragging else { return applyRemembered() }
        }
    }
}
