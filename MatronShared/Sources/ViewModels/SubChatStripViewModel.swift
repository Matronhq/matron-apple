import Foundation
import MatronChat
import MatronModels

/// Drives the parent chat's running-subagent strip and the sub-chat
/// switcher menu. Subscribes to `ChatService.children(of:)` for one parent
/// conversation and republishes the latest snapshot, split into "all
/// children" (switcher) and "running children" (the sticky strip).
///
/// Deliberately tiny: the strip and switcher are pure reads of the child
/// list; identity + label + running-state is all they need. The child's
/// model / context gauge come from the per-convo session-status stream the
/// sub-chat viewer's own `ChatViewModel` already subscribes to.
///
/// Nesting recurses for free at this layer: the `parentConvoID` can itself
/// be a child's id, in which case this VM lists *that* child's children.
///
/// Mirrors `ChatViewModel`'s lifecycle: `start()` returns the observation
/// `Task` so tests can `await task.value`, and SwiftUI hosts call `stop()`
/// from `onDisappear` (no `deinit` cancel — Swift 6 forbids touching
/// `@MainActor` state from a nonisolated `deinit`).
@Observable
@MainActor
public final class SubChatStripViewModel {
    /// Every child of the parent (running and finished), in creation order
    /// (oldest first) — the switcher menu's source.
    public private(set) var children: [SubChatSummary] = []
    /// The subset still running — the sticky strip's source. Empty ⇒ the
    /// strip hides entirely.
    public private(set) var runningChildren: [SubChatSummary] = []

    public let parentConvoID: String
    private let chat: ChatService
    private var observationTask: Task<Void, Never>?

    /// Monotonic token identifying the current observation run; bumped by
    /// every `start()`. This VM is shared per-parent across surfaces (the
    /// parent chat's strip, every child viewer's switcher), and SwiftUI can
    /// run the NEW view's `.task`/`start()` before the OLD view's
    /// `onDisappear` on push navigation — the same remount hazard
    /// `ChatViewModel` guards against. Hosts record the generation after
    /// their `start()` and pass it to `stop(ifGeneration:)` so a stale
    /// surface's teardown can never cancel a successor's fresh stream.
    public private(set) var observationGeneration: Int = 0

    public init(chat: ChatService, parentConvoID: String) {
        self.chat = chat
        self.parentConvoID = parentConvoID
    }

    @discardableResult
    public func start() -> Task<Void, Never> {
        observationGeneration += 1
        observationTask?.cancel()
        let chat = chat
        let parentConvoID = parentConvoID
        let task = Task { [weak self] in
            for await snapshot in chat.children(of: parentConvoID) {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self else { return }
                    self.children = snapshot
                    self.runningChildren = snapshot.filter(\.isRunning)
                }
            }
        }
        observationTask = task
        return task
    }

    /// Stops the observation only if `generation` still identifies the
    /// current run — a stale view instance's `onDisappear` (which can fire
    /// AFTER its successor's `start()`) becomes a no-op instead of killing
    /// the shared stream.
    public func stop(ifGeneration generation: Int) {
        guard generation == observationGeneration else { return }
        stop()
    }

    public func stop() {
        observationTask?.cancel()
        observationTask = nil
    }

    // MARK: - Subtask-message linking

    /// The bridge announces every Task/Agent tool call in the parent
    /// timeline as a plain text message `🔀 Subtask: <description>` — with
    /// no machine-readable link to the child conversation it spawns (the
    /// linking `task_ref` only rides the CHILD's status frames). Until the
    /// bridge publishes a structured event, these two helpers make those
    /// messages tappable: parse the indicator, then match it to a child by
    /// title (the child's title is the same watcher label the indicator's
    /// description came from).
    nonisolated private static let subtaskIndicatorPrefix = "🔀 Subtask: "

    /// The description carried by a bridge subtask-indicator message, or
    /// `nil` when `body` isn't one. The indicator is always the whole
    /// message (modulo surrounding whitespace), never an infix.
    nonisolated public static func subtaskDescription(fromMessageBody body: String) -> String? {
        // Runs in the timeline list body for EVERY message row (outside the
        // per-row Equatable gate), so it must bail without copying the body:
        // drop leading whitespace lazily, prefix-check, and only then touch
        // the (short) remainder. The old full `trimmingCharacters` allocated
        // a copy of every message body on every body evaluation.
        let head = body.drop(while: \.isWhitespace)
        guard head.hasPrefix(subtaskIndicatorPrefix) else { return nil }
        let description = head.dropFirst(subtaskIndicatorPrefix.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? nil : description
    }

    /// The child conversation a subtask indicator most plausibly refers to.
    /// Exact title matches are considered first, against the title as
    /// published and without its `[ab] ` session short and marker (which
    /// the description never carries). Only when there is none does a title
    /// cut short by the bridge count (`isCutMatch`): the indicator carries
    /// the description's first 80 UTF-16 units, and the subagent watcher
    /// titles the child with its first 37 and "…" once it is longer than
    /// 40. Duplicate titles (the same agent re-run) tie-break by preferring
    /// a still-running child, then the newest — `children` arrives in
    /// creation order, so `last` is the most recent spawn, which is the
    /// likeliest referent when the user taps a fresh indicator.
    nonisolated public static func resolveSubtaskTarget(
        description: String,
        among children: [SubChatSummary]
    ) -> SubChatSummary? {
        let candidates = children.map { (child: $0, titles: titleForms($0.title)) }
        var matches = candidates.filter { $0.titles.contains(description) }
        if matches.isEmpty {
            let units = Array(description.utf16)
            matches = candidates.filter { candidate in
                candidate.titles.contains { isCutMatch(description: units, title: Array($0.utf16)) }
            }
        }
        return (matches.last(where: \.child.isRunning) ?? matches.last)?.child
    }

    /// The bridge cuts an indicator's description at this many UTF-16 units.
    nonisolated private static let subtaskDescriptionLimit = 80
    /// The subagent watcher cuts a title only from a description longer
    /// than this many UTF-16 units.
    nonisolated private static let watcherTitleLimit = 40
    /// "…", which ends a title the subagent watcher cut short.
    nonisolated private static let titleEllipsis: UInt16 = 0x2026
    /// A cut title whose stem is shorter than this says too little to link
    /// an indicator to it.
    nonisolated private static let minCutTitleLength = 12

    /// A child's title as published, and without its session short and
    /// marker (`🐣 [7a] lint` → `lint`).
    nonisolated private static func titleForms(_ raw: String) -> [String] {
        var bare = SessionTitle.split(raw).title
        if let marker = SessionTitle.markers.first(where: { bare.hasPrefix($0) }) {
            bare = String(bare.dropFirst(marker.count))
        }
        return bare != raw && !bare.isEmpty ? [raw, bare] : [raw]
    }

    /// Whether `title` and `description` are the same label cut short by
    /// the bridge on either side: a watcher title "<first 37>…" that a
    /// description long enough for the watcher to cut starts with, or a
    /// description cut at the limit that the longer title starts with.
    /// Compared in UTF-16 units, as the bridge cuts. A short description
    /// that merely starts a longer title is not a match: its own child may
    /// simply not have arrived yet.
    nonisolated private static func isCutMatch(description: [UInt16], title: [UInt16]) -> Bool {
        if title.last == titleEllipsis {
            let stem = title.dropLast()
            if stem.count >= minCutTitleLength, description.count > watcherTitleLimit,
               starts(description, withCut: stem) {
                return true
            }
        }
        // Trimming can take a space off the end of a cut description, so
        // allow one unit less.
        if description.count >= subtaskDescriptionLimit - 1,
           starts(title, withCut: description[...]) {
            return true
        }
        return false
    }

    /// Whether `full` is longer than `cut` and starts with it, where `cut`
    /// is a prefix the bridge took at a UTF-16 unit. A cut through an emoji
    /// leaves its first half, which reaches the app as U+FFFD; that unit
    /// matches only where `full` has the first half of a surrogate pair.
    nonisolated private static func starts(_ full: [UInt16], withCut cut: ArraySlice<UInt16>) -> Bool {
        guard full.count > cut.count else { return false }
        if full.starts(with: cut) { return true }
        guard cut.last == 0xFFFD else { return false }
        let stem = cut.dropLast()
        return full.starts(with: stem) && UTF16.isLeadSurrogate(full[stem.count])
    }

    /// The navigation path after switching the OPEN sub-chat viewer from
    /// `current` to `sibling`: replace the stack tail (pop-then-push) so
    /// hopping between siblings doesn't grow the back stack — back always
    /// returns to the parent chat. `nil` means no navigation is needed
    /// (tapping the already-open child). Falls back to a plain push when
    /// the tail isn't `current` (defensive — shouldn't happen).
    nonisolated public static func pathReplacingCurrentChild(
        in path: [String],
        current: String,
        with sibling: String
    ) -> [String]? {
        guard sibling != current else { return nil }
        var newPath = path
        if newPath.last == current { newPath.removeLast() }
        newPath.append(sibling)
        return newPath
    }
}
