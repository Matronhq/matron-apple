import AppKit
import SwiftUI

/// Hands a SwiftUI view its hosting `NSWindow`: whenever its view joins or
/// leaves a window (`viewDidMoveToWindow`), and on every update. Zero-size,
/// so it can sit in a `.background` without affecting layout.
///
/// Reporting only from `makeNSView` and `updateNSView` missed a view that
/// reached its window after the first report (inside an `HSplitView`, say)
/// when no update followed: the caller never learnt its window.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowReportingView {
        let view = WindowReportingView(frame: .zero)
        view.onWindow = onWindow
        view.report()
        return view
    }

    func updateNSView(_ nsView: WindowReportingView, context: Context) {
        nsView.onWindow = onWindow
        nsView.report()
    }
}

final class WindowReportingView: NSView {
    var onWindow: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        report()
    }

    /// On the next main-queue turn, as before: the callers set SwiftUI
    /// state, which must not change during a view update.
    func report() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onWindow?(self.window)
        }
    }
}
