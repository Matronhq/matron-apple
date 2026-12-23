#if os(macOS)
import XCTest
import SwiftUI
import AppKit
import SnapshotTesting

/// Mac-side mirror of `MatronShared/Tests/DesignSystemSnapshotTests/SnapshotVariants.swift`.
///
/// The SPM-side helper lives in a different test target and isn't reachable
/// from the Xcode `MatronMacTests` bundle. Duplicated here (Mac branch only —
/// we don't need the iOS branch in this bundle) so Mac verification chrome
/// can use the same `assertVariants(of:named:)` call site.
///
/// Records baselines for a SwiftUI view in **light × dark**.
/// `swift-snapshot-testing` only ships an `NSView`-based image strategy on
/// macOS, so we host the SwiftUI view in a windowed `NSHostingView`
/// (`MacSnapshotHost`) and snapshot that. Two baseline files are produced
/// per call (`mac-{base}-{light,dark}`); macOS has no Dynamic Type, so an
/// accessibility-size variant would only duplicate the light one.
///
/// CI records these references and compares them on every PR: the
/// `mac-build-and-test` job in `.github/workflows/ci.yml` runs this bundle
/// with `TEST_RUNNER_MATRON_REQUIRE_SNAPSHOT_TESTS=1`. The references are
/// 1× captures from GitHub's macOS runner, so on a Retina Mac the pixel
/// comparison is skipped (see `macSnapshotScaleMatches`). To re-record
/// them, run `scripts/record-mac-snapshots.sh` and commit what it writes.
///
/// Set `MATRON_SKIP_SNAPSHOT_TESTS=1` to skip these tests altogether.
/// `xcodebuild test` does not pass the shell's env into the test runner,
/// only `TEST_RUNNER_*` variables (prefix stripped), so pass
/// `TEST_RUNNER_MATRON_SKIP_SNAPSHOT_TESTS=1` there. Both spellings are read.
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
}

/// Mirrors `snapshotSwitchIsOn` in the SPM `SnapshotVariants.swift`.
func snapshotSwitchIsOn(_ name: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env[name] == "1" || env["TEST_RUNNER_\(name)"] == "1"
}

/// The scale the committed Mac references were captured at: CI's macOS
/// runners have a 1× screen.
let macSnapshotReferenceScale: CGFloat = 1

/// Mirrors `macSnapshotScaleMatches` in the SPM `SnapshotVariants.swift`:
/// a capture takes the scale of the screen its window lands on, so a Retina
/// Mac can never match CI's 1× references. Where the references are
/// recorded and checked (`MATRON_REQUIRE_SNAPSHOT_TESTS=1`, set by CI) a
/// mismatch is a failure; anywhere else the comparison is skipped.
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

/// Mirrors `MacSnapshotHost` in the SPM `SnapshotVariants.swift` (whose
/// `SnapshotHarnessTests` pin the behaviour).
///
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
