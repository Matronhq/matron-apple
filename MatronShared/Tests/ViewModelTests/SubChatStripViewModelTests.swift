import XCTest
import MatronChat
import MatronModels
@testable import MatronViewModels

/// Minimal `ChatService` fake that drives `children(of:)` from a
/// continuation the test controls, so it can push child-list snapshots one
/// at a time and assert the view model reacts. Every other method is an
/// inert stub — the strip VM only touches `children(of:)`.
private final class FakeChildrenChatService: ChatService, @unchecked Sendable {
    var continuation: AsyncStream<[SubChatSummary]>.Continuation?
    private(set) var requestedParent: String?

    func children(of parentConvoID: String) -> AsyncStream<[SubChatSummary]> {
        requestedParent = parentConvoID
        return AsyncStream { continuation in
            self.continuation = continuation
        }
    }

    func chatSummaries() -> AsyncThrowingStream<[ChatSummary], Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func forceSnapshot() async throws {}
}

final class SubChatStripViewModelTests: XCTestCase {
    @MainActor
    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    func test_subscribesToParentAndSplitsRunningFromFinished() async {
        let fake = FakeChildrenChatService()
        let vm = SubChatStripViewModel(chat: fake, parentConvoID: "p1")
        vm.start()
        defer { vm.stop() }

        await waitUntil { fake.continuation != nil }
        XCTAssertEqual(fake.requestedParent, "p1")

        fake.continuation?.yield([
            SubChatSummary(id: "p1:sub:a", title: "explore", isRunning: true),
            SubChatSummary(id: "p1:sub:b", title: "test", isRunning: false),
            SubChatSummary(id: "p1:sub:c", title: "docs", isRunning: true),
        ])

        await waitUntil { vm.children.count == 3 }
        XCTAssertEqual(vm.children.map(\.id), ["p1:sub:a", "p1:sub:b", "p1:sub:c"])
        XCTAssertEqual(vm.runningChildren.map(\.id), ["p1:sub:a", "p1:sub:c"],
                       "the strip shows only running children")
    }

    /// The strip VM is shared per-parent between the parent chat's strip and
    /// every child viewer's switcher, and SwiftUI can run the NEW view's
    /// `.task`/`start()` before the OLD view's `onDisappear` on push
    /// navigation — the same remount hazard `ChatViewModel` guards with
    /// `stop(ifGeneration:)`. A stale surface's teardown must not cancel the
    /// observation a successor just started.
    @MainActor
    func test_staleSurfaceStopCannotKillSuccessorsStream() async {
        let fake = FakeChildrenChatService()
        let vm = SubChatStripViewModel(chat: fake, parentConvoID: "p1")

        vm.start()
        let parentGeneration = vm.observationGeneration
        await waitUntil { fake.continuation != nil }

        // Push: the child viewer starts (new generation) BEFORE the parent's
        // onDisappear fires with the old generation.
        fake.continuation = nil
        vm.start()
        defer { vm.stop() }
        await waitUntil { fake.continuation != nil }
        vm.stop(ifGeneration: parentGeneration)

        // The successor's stream must still be alive.
        fake.continuation?.yield([SubChatSummary(id: "p1:sub:a", title: "explore", isRunning: true)])
        await waitUntil { vm.runningChildren.count == 1 }
        XCTAssertEqual(vm.runningChildren.map(\.id), ["p1:sub:a"],
                       "a stale view's stop(ifGeneration:) must not cancel the successor's observation")

        // The CURRENT surface's stop still works.
        vm.stop(ifGeneration: vm.observationGeneration)
        fake.continuation?.yield([])
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(vm.runningChildren.count, 1, "a matching-generation stop cancels the observation")
    }

    // MARK: - Subtask-message linking (pure helpers)

    func test_subtaskDescription_parsesBridgeIndicatorText() {
        XCTAssertEqual(
            SubChatStripViewModel.subtaskDescription(fromMessageBody: "🔀 Subtask: Test sub-chat plumbing"),
            "Test sub-chat plumbing")
        XCTAssertEqual(
            SubChatStripViewModel.subtaskDescription(fromMessageBody: "  🔀 Subtask: padded  \n"),
            "padded", "surrounding whitespace must not break the match")
    }

    func test_subtaskDescription_rejectsNonSubtaskBodies() {
        XCTAssertNil(SubChatStripViewModel.subtaskDescription(fromMessageBody: "plain message"))
        XCTAssertNil(SubChatStripViewModel.subtaskDescription(fromMessageBody: "🔀 Subtask: "),
                     "an empty description is not a link target")
        XCTAssertNil(SubChatStripViewModel.subtaskDescription(fromMessageBody: "prefix 🔀 Subtask: x"),
                     "the indicator is the whole message, not an infix")
    }

    func test_subtaskDescription_toleratesSurroundingWhitespace_withoutFullTrim() {
        XCTAssertEqual(
            SubChatStripViewModel.subtaskDescription(fromMessageBody: "\n  🔀 Subtask: fix the tests  \n"),
            "fix the tests"
        )
        XCTAssertNil(SubChatStripViewModel.subtaskDescription(fromMessageBody: "a long message body\nwith 🔀 Subtask: inside"))
        XCTAssertNil(SubChatStripViewModel.subtaskDescription(fromMessageBody: String(repeating: "x", count: 100_000)))
    }

    func test_resolveSubtaskTarget_matchesTitleExactly() {
        let children = [
            SubChatSummary(id: "p:sub:a", title: "explore", isRunning: false),
            SubChatSummary(id: "p:sub:b", title: "test suites", isRunning: false),
        ]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: "test suites", among: children)?.id,
            "p:sub:b")
        XCTAssertNil(SubChatStripViewModel.resolveSubtaskTarget(description: "unknown", among: children))
    }

    func test_resolveSubtaskTarget_prefixMatchesTruncatedIndicator() {
        // The bridge slices the indicator's description to 80 UTF-16
        // units; a child titled with the full label still links, because
        // that title starts with the cut description.
        let longTitle = String(repeating: "x", count: 100)
        let truncated = String(longTitle.prefix(80))
        let children = [SubChatSummary(id: "p:sub:long", title: longTitle, isRunning: false)]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: truncated, among: children)?.id,
            "p:sub:long")
    }

    func test_resolveSubtaskTarget_exactMatchOutranksLongerPrefixMatch() {
        let children = [
            SubChatSummary(id: "p:sub:short", title: "lint", isRunning: false),
            SubChatSummary(id: "p:sub:long", title: "linting tool", isRunning: true),
        ]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: "lint", among: children)?.id,
            "p:sub:short",
            "an exact title match wins over a newer/running child whose title merely extends it")
    }

    func test_resolveSubtaskTarget_prefersRunningThenNewestOnDuplicateTitles() {
        let children = [
            SubChatSummary(id: "p:sub:old", title: "lint", isRunning: false),
            SubChatSummary(id: "p:sub:mid", title: "lint", isRunning: true),
            SubChatSummary(id: "p:sub:new", title: "lint", isRunning: false),
        ]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: "lint", among: children)?.id,
            "p:sub:mid", "a still-running child outranks finished duplicates")

        let allDone = children.map { SubChatSummary(id: $0.id, title: $0.title, isRunning: false) }
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: "lint", among: allDone)?.id,
            "p:sub:new", "with no running match, the newest (last-created) wins")
    }

    // What the bridge does with one description: the Subtask line carries
    // its first 80 UTF-16 units, and the subagent watcher titles the child
    // with its first 37 units and "…" once it is longer than 40. A cut
    // through an emoji leaves half of it, which reaches the app as U+FFFD.
    private func bridgeLine(_ description: String) -> String {
        String(decoding: description.utf16.prefix(80), as: UTF16.self)
    }

    private func watcherTitle(_ description: String) -> String {
        guard description.utf16.count > 40 else { return description }
        return String(decoding: description.utf16.prefix(37), as: UTF16.self) + "…"
    }

    func test_resolveSubtaskTarget_matchesLongDescriptionToWatcherCutTitle() {
        let description = "Explore every auth call site and list the ones that skip the check"
        let children = [SubChatSummary(id: "p:sub:a", title: watcherTitle(description), isRunning: false)]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: bridgeLine(description), among: children)?.id,
            "p:sub:a")
    }

    func test_resolveSubtaskTarget_matchesLineCutAt80ToCutTitleBehindSessionShort() {
        let description = String(repeating: "Audit the payment retry path end to end, ", count: 3) + "and report"
        XCTAssertEqual(bridgeLine(description).utf16.count, 80)
        let line = SubChatStripViewModel.subtaskDescription(fromMessageBody: "🔀 Subtask: \(bridgeLine(description))")
        let children = [SubChatSummary(id: "p:sub:a", title: "🐣 [7a] \(watcherTitle(description))", isRunning: false)]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: line ?? "", among: children)?.id,
            "p:sub:a")
    }

    func test_resolveSubtaskTarget_matchesLineWhoseCutEndedOnASpace() {
        // The 80th unit is a space, which the indicator parser trims off,
        // so the description arrives one unit short of the cut.
        let description = String(repeating: "x", count: 79) + " and more"
        let line = SubChatStripViewModel.subtaskDescription(fromMessageBody: "🔀 Subtask: \(bridgeLine(description))")
        XCTAssertEqual(line?.utf16.count, 79)
        let children = [SubChatSummary(id: "p:sub:a", title: description, isRunning: false)]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: line ?? "", among: children)?.id,
            "p:sub:a")
    }

    func test_resolveSubtaskTarget_survivesACutThroughAnEmoji() {
        // The watcher's cut splits the fox: the title ends "…a\u{FFFD}…".
        let description = String(repeating: "a", count: 36) + "🦊 " + String(repeating: "b", count: 60)
        let title = watcherTitle(description)
        XCTAssertTrue(title.hasSuffix("\u{FFFD}…"))
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: bridgeLine(description),
                among: [SubChatSummary(id: "p:sub:a", title: title, isRunning: false)])?.id,
            "p:sub:a", "a title cut through an emoji")

        // The line's cut splits the fox: the description ends "a\u{FFFD}".
        let long = String(repeating: "a", count: 79) + "🦊 and the rest"
        XCTAssertTrue(bridgeLine(long).hasSuffix("\u{FFFD}"))
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: bridgeLine(long),
                among: [SubChatSummary(id: "p:sub:b", title: long, isRunning: false)])?.id,
            "p:sub:b", "a description cut through an emoji")
    }

    func test_resolveSubtaskTarget_doesNotLinkShortDescriptionToLongerTitle() {
        // "lint" may be a child that hasn't arrived yet: opening
        // "linting tool" instead would be wrong.
        XCTAssertNil(SubChatStripViewModel.resolveSubtaskTarget(
            description: "lint",
            among: [SubChatSummary(id: "p:sub:long", title: "linting tool", isRunning: true)]))
        XCTAssertNil(SubChatStripViewModel.resolveSubtaskTarget(
            description: "Explore every auth call site",
            among: [SubChatSummary(id: "p:sub:a", title: "Explore every auth call site and fix", isRunning: false)]))
    }

    func test_resolveSubtaskTarget_doesNotLinkDescriptionThatOnlySharesACutTitlesStart() {
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: "Explore the cache layer, the queue and every worker that reads it",
                among: [SubChatSummary(id: "p:sub:a", title: "Explore…", isRunning: false)]),
            "a cut title this short says too little to link to")
        let other = "Explore every auth call site and list the ones that skip the check"
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: "Explore every auth call",
                among: [SubChatSummary(id: "p:sub:a", title: watcherTitle(other), isRunning: false)]),
            "a description shorter than the cut title's stem is a different label")
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: "Explore every auth call site and list",
                among: [SubChatSummary(id: "p:sub:a", title: watcherTitle(other), isRunning: false)]),
            "a description equal to the stem is short enough for its own child to carry it whole")
    }

    func test_resolveSubtaskTarget_linksCutTitleOnlyToDescriptionsTheWatcherWouldCut() {
        // The watcher cuts only descriptions longer than 40 units, so a
        // description of 38 to 40 units has a child of its own titled in
        // full, even when it starts with another child's cut title.
        let stem = String(repeating: "a", count: 37)
        let children = [SubChatSummary(id: "p:sub:cut", title: stem + "…", isRunning: true)]
        for extra in ["B", "BCD"] {
            XCTAssertNil(
                SubChatStripViewModel.resolveSubtaskTarget(description: stem + extra, among: children),
                "\(stem.count + extra.count) units: the watcher would not have cut it")
        }
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: stem + "BCDE", among: children)?.id,
            "p:sub:cut", "41 units: the watcher cuts it to this title")
    }

    func test_resolveSubtaskTarget_matchesHalfAnEmojiOnlyAgainstAnEmoji() {
        // A U+FFFD left by a cut stands for the first half of an emoji, not
        // for any character.
        let title = String(repeating: "a", count: 36) + "\u{FFFD}…"
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: String(repeating: "a", count: 36) + "X " + String(repeating: "b", count: 60),
                among: [SubChatSummary(id: "p:sub:a", title: title, isRunning: false)]),
            "the title's cut split an emoji where this description has a letter")

        let line = String(repeating: "a", count: 79) + "\u{FFFD}"
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: line,
                among: [SubChatSummary(id: "p:sub:b", title: String(repeating: "a", count: 79) + "X and more", isRunning: false)]),
            "the line's cut split an emoji where this title has a letter")
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: line,
                among: [SubChatSummary(id: "p:sub:c", title: String(repeating: "a", count: 79), isRunning: false)]),
            "a title that ends where the split emoji began is not longer than the line")

        let fox = String(repeating: "a", count: 36) + "🦊 " + String(repeating: "b", count: 60)
        XCTAssertNil(
            SubChatStripViewModel.resolveSubtaskTarget(
                description: fox,
                among: [SubChatSummary(id: "p:sub:d", title: String(repeating: "a", count: 36) + "X…", isRunning: false)]),
            "only U+FFFD stands for half an emoji; a letter there is a different label")
    }

    func test_resolveSubtaskTarget_matchesTitleBehindSessionShortAndMarker() {
        let children = [
            SubChatSummary(id: "p:sub:a", title: "🐣 [7a] test triage", isRunning: false),
            SubChatSummary(id: "p:sub:b", title: "[WIP] notes", isRunning: false),
        ]
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: "test triage", among: children)?.id,
            "p:sub:a")
        XCTAssertNil(SubChatStripViewModel.resolveSubtaskTarget(description: "test tri", among: children))
        XCTAssertEqual(
            SubChatStripViewModel.resolveSubtaskTarget(description: "[WIP] notes", among: children)?.id,
            "p:sub:b", "a bracketed word that isn't a session short stays part of the title")
    }

    func test_pathReplacingCurrentChild_swapsStackTail() {
        XCTAssertEqual(
            SubChatStripViewModel.pathReplacingCurrentChild(
                in: ["p:sub:a"], current: "p:sub:a", with: "p:sub:b"),
            ["p:sub:b"], "switching siblings replaces the tail, not pushes")
    }

    func test_pathReplacingCurrentChild_sameChildIsNoOp() {
        XCTAssertNil(
            SubChatStripViewModel.pathReplacingCurrentChild(
                in: ["p:sub:a"], current: "p:sub:a", with: "p:sub:a"),
            "tapping the currently-open child changes nothing")
    }

    func test_pathReplacingCurrentChild_unexpectedTailFallsBackToPush() {
        XCTAssertEqual(
            SubChatStripViewModel.pathReplacingCurrentChild(
                in: ["other"], current: "p:sub:a", with: "p:sub:b"),
            ["other", "p:sub:b"], "defensive: tail mismatch appends instead")
    }

    @MainActor
    func test_stripEmptiesWhenAllChildrenFinish() async {
        let fake = FakeChildrenChatService()
        let vm = SubChatStripViewModel(chat: fake, parentConvoID: "p1")
        vm.start()
        defer { vm.stop() }
        await waitUntil { fake.continuation != nil }

        fake.continuation?.yield([SubChatSummary(id: "p1:sub:a", title: "explore", isRunning: true)])
        await waitUntil { vm.runningChildren.count == 1 }
        XCTAssertEqual(vm.runningChildren.map(\.id), ["p1:sub:a"])

        // The subagent finishes: the strip empties, but the switcher still
        // lists it (finished children remain reachable).
        fake.continuation?.yield([SubChatSummary(id: "p1:sub:a", title: "explore", isRunning: false)])
        await waitUntil { vm.runningChildren.isEmpty }
        XCTAssertTrue(vm.runningChildren.isEmpty, "no running children ⇒ strip hides")
        XCTAssertEqual(vm.children.count, 1, "finished child stays in the switcher")
    }
}
