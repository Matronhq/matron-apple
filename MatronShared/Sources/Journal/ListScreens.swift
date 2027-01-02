import os

/// Whether a screen that draws the whole mission or project list is up: the
/// missions dashboard that Projects is on a journal without the timeline.
/// (The timeline draws lists of its own, and a project page one project.)
///
/// Those two lists hold every mission and project the account ever had, so
/// each read is a download of megabytes. `MissionsSync` and `ProjectsSync`
/// make it while such a screen shows; otherwise they only note that the
/// list has changed, and the next screen to appear reads it. On a slow
/// connection a read nobody is waiting for holds up the ones somebody is.
/// A screen that only names missions or projects has what changed read
/// instead (`refreshChanges()`).
///
/// Counted, because two windows can each show one.
public final class ListScreens: @unchecked Sendable {
    private let count: OSAllocatedUnfairLock<Int>

    public init(showing: Bool = false) {
        count = OSAllocatedUnfairLock(initialState: showing ? 1 : 0)
    }

    public var isShowing: Bool { count.withLock { $0 > 0 } }

    /// Pair every call with one `disappeared()`.
    public func appeared() { count.withLock { $0 += 1 } }
    public func disappeared() { count.withLock { $0 = max(0, $0 - 1) } }
}
