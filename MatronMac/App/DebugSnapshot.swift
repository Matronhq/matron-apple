#if DEBUG
import AppKit
import MatronModels
import MatronDesignSystem

/// Marketing-screenshot hook, DEBUG builds only. External window capture
/// (screencapture, CGWindowList of other apps, XCUITest) all need TCC grants
/// an unattended screenshot rig doesn't have — but an app may always capture
/// its OWN window. With `MATRON_DEBUG_SNAPSHOT_AFTER=<seconds>` set, the app
/// writes a PNG of its frontmost window (title bar included) to
/// `MATRON_DEBUG_SNAPSHOT_PATH` (default /tmp/matron-mac-snapshot.png) and
/// keeps running. `MATRON_DEBUG_WINDOW_SIZE=WxH` (points, title bar
/// included) sizes the window first so the PNG lands on an App Store Mac
/// size (1280×800 at 2x = 2560×1600). Pairs with `MATRON_APP_SUPPORT_OVERRIDE`
/// and `MATRON_DEBUG_OPEN_CONVO` — see MatronUITests/rig/README.md.
///
/// Launch through LaunchServices (`open -n --env … MatronMac.app`): a binary
/// started straight from a shell gets no windows at all on macOS 26.
enum DebugSnapshot {
    static func armIfRequested() {
        let env = ProcessInfo.processInfo.environment
        // MATRON_DEBUG_OPEN_URL=<link>: handled as if opened from outside
        // (an invite link's sheet), without going through Launch Services,
        // which could hand it to another installed copy of the app.
        if let raw = env["MATRON_DEBUG_OPEN_URL"], let url = URL(string: raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if !IncomingInviteLinks.shared.receive(url) { IncomingTrackerLinks.shared.receive(url) }
            }
        }
        guard let raw = ProcessInfo.processInfo.environment["MATRON_DEBUG_SNAPSHOT_AFTER"],
              let delay = Double(raw), delay.isFinite, delay > 0 else { return }
        let path = ProcessInfo.processInfo.environment["MATRON_DEBUG_SNAPSHOT_PATH"]
            ?? "/tmp/matron-mac-snapshot.png"
        var requestedSize: NSSize?
        if let raw = ProcessInfo.processInfo.environment["MATRON_DEBUG_WINDOW_SIZE"] {
            let parts = raw.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 && parts.allSatisfy({ $0.isFinite && $0 > 0 }) {
                requestedSize = NSSize(width: parts[0], height: parts[1])
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            prepareCapture(to: path, size: requestedSize, attemptsLeft: 12) {
                if env["MATRON_DEBUG_EXIT_AFTER_SNAPSHOT"] == "1" { NSApp.terminate(nil) }
            }
        }
    }

    /// The Settings pane requested by the screenshot rig, if any.
    static var settingsTab: String? { ProcessInfo.processInfo.environment["MATRON_DEBUG_SETTINGS_TAB"] }

    private static func frontWindow() -> NSWindow? {
        let sheetHost = NSApp.windows.first { $0.isVisible && $0.attachedSheet != nil }
        let settings = settingsTab == nil ? nil
            : NSApp.windows.first { $0.isVisible && ($0.identifier?.rawValue.contains("Settings") ?? false) }
        guard let front = sheetHost ?? settings ?? NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible })
        else { return nil }
        return front.attachedSheet ?? front
    }

    private static func prepareCapture(to path: String, size: NSSize?, attemptsLeft: Int,
                                       completion: @escaping () -> Void) {
        guard attemptsLeft > 0 else {
            NSLog("DebugSnapshot: no capture window at the requested size")
            completion()
            return
        }
        if let window = frontWindow() {
            if let size, window.frame.size != size {
                resize(window, to: size)
            } else {
                window.contentView?.layoutSubtreeIfNeeded()
                capture(window, to: path)
                completion()
                return
            }
        }
        // Login and frame restoration may replace or resize the initial window.
        // Allow layout to settle, then check the actual capture target again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            prepareCapture(to: path, size: size, attemptsLeft: attemptsLeft - 1, completion: completion)
        }
    }

    private static func resize(_ window: NSWindow, to size: NSSize) {
        var frame = window.frame
        frame.origin.y += frame.height - size.height
        frame.size = size
        window.setFrame(frame, display: true)
        window.center()
    }

    private static func capture(_ window: NSWindow, to path: String) {
        // Prefer the window server's own composite of this window: glass
        // chrome, the timeline's layer-backed rows, everything as the user
        // sees it. `cacheDisplay` renders macOS 26 glass as undefined layer
        // content and skips async-drawn rows, so it is only the fallback.
        let png: Data?
        if let cg = windowServerImage(of: window) {
            png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        } else {
            NSLog("DebugSnapshot: window-server capture unavailable, falling back to cacheDisplay")
            guard let frameView = window.contentView?.superview,
                  let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
            else { NSLog("DebugSnapshot: no frame view to capture"); return }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            png = rep.representation(using: .png, properties: [:])
        }
        guard let png else { NSLog("DebugSnapshot: no png"); return }
        do { try png.write(to: URL(fileURLWithPath: path), options: .atomic); NSLog("DebugSnapshot: wrote %@", path) }
        catch { NSLog("DebugSnapshot: write failed %@", "\(error)") }
    }

    /// `CGWindowListCreateImage` is marked unavailable to Swift on the
    /// macOS 26 SDK (deprecated in favour of ScreenCaptureKit, which needs a
    /// Screen Recording grant even for one's own window). The C symbol is
    /// still exported and capturing one's own window needs no TCC grant, so
    /// resolve it at runtime; a nil here means the fallback path.
    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static func windowServerImage(of window: NSWindow) -> CGImage? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(sym, to: CreateImage.self)
        let includingWindow: UInt32 = 1 << 3          // kCGWindowListOptionIncludingWindow
        let boundsIgnoreFraming: UInt32 = 1 << 0      // kCGWindowImageBoundsIgnoreFraming
        let bestResolution: UInt32 = 1 << 3           // kCGWindowImageBestResolution
        guard let image = create(.null, includingWindow, UInt32(window.windowNumber),
                                 boundsIgnoreFraming | bestResolution)?.takeRetainedValue(),
              image.width > 1 else { return nil }
        return image
    }
}
#endif
