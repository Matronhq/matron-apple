import XCTest
import SwiftUI
import SnapshotTesting

/// Records baselines for a view across iOS {light, dark, accessibility5} and
/// Mac {light, dark} (macOS has no Dynamic Type — see `MacSnapshotHost`).
/// In practice the SPM test bundle runs on the host platform (macOS), so the
/// `os(macOS)` branch is the one exercised by `swift test`. The `canImport(UIKit)`
/// branch is reserved for the day this suite gets wired into the iOS xcodebuild
/// scheme; keeping both means we don't have to rewrite the helper later.
///
/// `swift-snapshot-testing` ships a SwiftUI-aware `.image` strategy on iOS/tvOS
/// only — on macOS the library only exposes an `NSView`-based strategy, so we
/// host the SwiftUI view in a windowed `NSHostingView` ourselves
/// (`MacSnapshotHost`) and snapshot that.
/// CI records the Mac references and compares them on every PR: the
/// `shared-package-tests` job in `.github/workflows/ci.yml` runs this
/// bundle with `MATRON_REQUIRE_SNAPSHOT_TESTS=1`. Pixels differ between macOS
/// and Xcode versions, so the references are whatever GitHub's macOS runner
/// draws, not what a developer's Mac draws. To re-record them (after a
/// runner image update, or after a change that is meant to look different),
/// run `scripts/record-mac-snapshots.sh` and commit what it writes.
///
/// The runners have no Retina screen, so the references are 1× captures
/// (`macSnapshotReferenceScale`). On a Mac whose screen renders at another
/// scale every image would differ, so there the views still render (the
/// light/dark and settle checks still run) but the pixel comparison is
/// skipped, unless `MATRON_REQUIRE_SNAPSHOT_TESTS=1` makes that a failure.
///
/// Set `MATRON_SKIP_SNAPSHOT_TESTS=1` to skip these tests altogether.
///
/// Every variable is also read under a `TEST_RUNNER_` prefix because this
/// helper can run under `xcodebuild test`, which only forwards
/// `TEST_RUNNER_*` variables into the test runner (stripping the prefix).
/// Reading both names means the same switch works under `swift test`
/// (inherits the shell's env) and `xcodebuild test`.
func assertVariants<V: View>(
    of view: V,
    named base: String,
    file: StaticString = #file,
    testName: String = #function,
    line: UInt = #line
) {
    if snapshotSwitchIsOn("MATRON_SKIP_SNAPSHOT_TESTS") {
        return
    }
    pinSnapshotLocale()
    #if canImport(UIKit) && !os(macOS)
    assertSnapshot(
        of: view,
        as: .image(layout: .sizeThatFits, traits: .init(userInterfaceStyle: .light)),
        named: "ios-\(base)-light",
        file: file, testName: testName, line: line
    )
    assertSnapshot(
        of: view,
        as: .image(layout: .sizeThatFits, traits: .init(userInterfaceStyle: .dark)),
        named: "ios-\(base)-dark",
        file: file, testName: testName, line: line
    )
    assertSnapshot(
        of: view,
        as: .image(layout: .sizeThatFits, traits: .init(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)),
        named: "ios-\(base)-axxxl",
        file: file, testName: testName, line: line
    )
    #endif

    #if os(macOS)
    MainActor.assumeIsolated {
        let light = MacSnapshotHost(view, appearance: .aqua)
        let dark = MacSnapshotHost(view, appearance: .darkAqua)
        defer { light.close(); dark.close() }
        // A dark capture identical to the light one means the appearance
        // never reached the view (every Mac pair was).
        if light.pngData() == dark.pngData() {
            XCTFail("mac-\(base): light and dark renders are byte-identical", file: file, line: line)
        }
        for (host, name) in [(light, "light"), (dark, "dark")] where !host.settled {
            XCTFail("mac-\(base)-\(name): render never stopped changing; the snapshot would be a random frame",
                    file: file, line: line)
        }
        guard macSnapshotScaleMatches(light.window.backingScaleFactor, base: base, file: file, line: line) else {
            return
        }
        assertSnapshot(of: light.view, as: .image, named: "mac-\(base)-light",
                       file: file, testName: testName, line: line)
        assertSnapshot(of: dark.view, as: .image, named: "mac-\(base)-dark",
                       file: file, testName: testName, line: line)
    }
    #endif
}

/// True when `name` (or `TEST_RUNNER_<name>`) is set to `1`.
func snapshotSwitchIsOn(_ name: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[name] == "1" || env["TEST_RUNNER_\(name)"] == "1"
}

/// The scale the committed Mac references were captured at: CI's macOS
/// runners have a 1× screen.
let macSnapshotReferenceScale: CGFloat = 1

/// A capture takes the scale of the screen its window lands on, so a Mac
/// with a Retina screen draws 2× images that can never match CI's 1×
/// references. Returns whether to compare. Where the references are
/// recorded and checked (`MATRON_REQUIRE_SNAPSHOT_TESTS=1`, set by CI) a
/// mismatch is a failure, so a runner change can't quietly turn every
/// comparison off; anywhere else it skips the comparison.
@MainActor
func macSnapshotScaleMatches(_ scale: CGFloat, base: String, file: StaticString, line: UInt) -> Bool {
    if scale == macSnapshotReferenceScale { return true }
    if snapshotSwitchIsOn("MATRON_REQUIRE_SNAPSHOT_TESTS") {
        XCTFail("mac-\(base): the screen renders at \(scale)×; the references are \(macSnapshotReferenceScale)× captures from CI",
                file: file, line: line)
    } else if !skippedComparisonsReported {
        skippedComparisonsReported = true
        print("""
            Mac snapshots: this screen renders at \(scale)×, but the references are \
            \(macSnapshotReferenceScale)× captures from CI, so the pixel comparisons are skipped. \
            CI compares them on every PR; scripts/record-mac-snapshots.sh re-records them.
            """)
    }
    return false
}

@MainActor private var skippedComparisonsReported = false

/// Captions with times and dates render in the process's locale and time
/// zone, so a baseline recorded on one Mac failed on a Mac set to another
/// language or region ("7:13 pm" against "7:13 PM", "2 hr ago" against
/// "2h ago"). Every snapshot renders in US English on London time, whatever
/// the machine is set to. US English is also what CI runs in, so the string
/// tests in this target that run after the first snapshot still see the
/// forms they expect. The language goes in the argument domain, which
/// outranks the user's own settings and is never written to disk;
/// `Locale.current` reads it from then on.
func pinSnapshotLocale() {
    _ = snapshotLocalePin
}

private let snapshotLocalePin: Void = {
    var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    arguments["AppleLocale"] = "en_US"
    arguments["AppleLanguages"] = ["en-US"]
    // The Mac's "24-hour time" switch overrides the locale's own clock.
    arguments["AppleICUForce24HourTime"] = false
    arguments["AppleICUForce12HourTime"] = false
    UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    NSTimeZone.default = TimeZone(identifier: "Europe/London")!
}()

#if os(macOS)
import AppKit

/// Renders `view` through the Mac harness and returns the captured bitmap.
@MainActor
func macSnapshotImage<V: View>(of view: V, appearance: NSAppearance.Name) -> NSBitmapImageRep? {
    pinSnapshotLocale()
    let host = MacSnapshotHost(view, appearance: appearance)
    defer { host.close() }
    return host.bitmap()
}

/// Hosts a SwiftUI view the way the app does — inside a window — so the
/// NSView-based snapshot strategy captures what a user would see.
///
/// A window-less `NSHostingView` (the old harness) is not enough on macOS:
/// - `List` is an `NSTableView`, which only loads its rows once it is in a
///   window and the run loop has turned; without that the capture showed
///   the header, an opaque black band where the section header's backdrop
///   should be, and a blank body.
/// - `preferredColorScheme` is applied to the hosting WINDOW's appearance,
///   so with no window the dark variant rendered light: every Mac
///   light/dark reference pair was byte-identical.
///
/// So the view goes into a borderless, never-ordered-in window whose
/// `appearance` is set explicitly, over a backdrop that paints the
/// window background colour (dark text on a transparent PNG is unreadable
/// in review), and the run loop turns before capture.
///
/// There is no Mac accessibility-size variant: macOS has no Dynamic Type,
/// so `.dynamicTypeSize(.accessibility5)` leaves Mac text unchanged and the
/// old `mac-*-axxxl` references were copies of the light ones.
@MainActor
final class MacSnapshotHost {
    let window: NSWindow
    let view: NSView
    /// `false` when the render was still changing at the settle bound.
    private(set) var settled = false

    init<V: View>(_ content: V, appearance: NSAppearance.Name) {
        keepDisplayAwake()
        let host = NSHostingView(rootView: content)
        let frame = NSRect(origin: .zero, size: host.fittingSize)
        let backdrop = SnapshotBackdropView(frame: frame)
        host.frame = backdrop.bounds
        host.autoresizingMask = [.width, .height]
        backdrop.addSubview(host)

        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        // ARC owns the window; `close()` must not also release it.
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = backdrop
        view = backdrop

        backdrop.layoutSubtreeIfNeeded()
        // Let SwiftUI's update pass and the table view's deferred row load run.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        settled = settle()
    }

    /// Releases the window; call once the capture is done.
    func close() {
        window.close()
    }

    /// In a window, SwiftUI animations actually run (with no window they
    /// never started), so a view whose state changes on appear — e.g. the
    /// item detail's 0.18 s jump-to-bottom fade — would be captured
    /// mid-transition. Turn the run loop until two consecutive renders
    /// match, bounded so an endless animation can't hang the suite; a view
    /// that hits the bound fails its test (`assertVariants`) rather than
    /// recording whichever frame it happened to be on. An indeterminate
    /// `ProgressView` is not such a view: its spin is a Core Animation
    /// layer animation, which `cacheDisplay` never captures, so it draws
    /// the same static frame every time (checked: `test_downloading`
    /// settles on the first comparison).
    private func settle() -> Bool {
        var previous = renderedBytes()
        for _ in 0..<40 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            let current = renderedBytes()
            if current == previous { return true }
            previous = current
        }
        return false
    }

    private func renderedBytes() -> Data? {
        view.layoutSubtreeIfNeeded()
        return bitmap()?.tiffRepresentation
    }

    func bitmap() -> NSBitmapImageRep? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    func pngData() -> Data? {
        bitmap()?.representation(using: .png, properties: [:])
    }
}

/// Paints the window background in the view's effective appearance.
private final class SnapshotBackdropView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}
#endif
