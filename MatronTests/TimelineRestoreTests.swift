import XCTest
import UIKit
import MatronViewModels
@testable import Matron

/// Spec §2 Scroll restoration.
@MainActor
final class TimelineRestoreTests: XCTestCase {
    func test_leavingAndReopening_restoresTheExactPosition() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(100))
        h.drag(to: 1500)
        let anchor = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        h.bridge.storeScrollPosition()
        h.remount()
        try await h.settle()
        try await waitUntil { !h.controller.hasPendingRestore }
        let restored = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        XCTAssertEqual(restored.rowID, anchor.rowID)
        XCTAssertEqual(restored.offsetInRow, anchor.offsetInRow, accuracy: 0.5)
        XCTAssertFalse(h.bridge.isFollowingTail)
    }

    func test_swiftUIPathEntry_restoresBottomAligned() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "60")
        h.attach()
        try await h.start(with: TimelineFixtures.conversation(100))
        try await waitUntil { !h.controller.hasPendingRestore }
        let index = try XCTUnwrap(h.controller.scrollModel.index(of: "60"))
        let bottom = h.controller.scrollModel.rowMinY(at: index) + h.controller.scrollModel.rows[index].height
            - h.collectionView.contentOffset.y
        XCTAssertEqual(bottom, h.collectionView.bounds.height, accuracy: 0.5)
    }

    func test_goneRow_fallsBackToTheTail_andForgets() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "9999", offsetInRow: 10)
        h.attach()
        try await h.start(with: TimelineFixtures.conversation(40))
        try await waitUntil { !h.controller.hasPendingRestore }
        XCTAssertTrue(h.bridge.isFollowingTail)
        XCTAssertEqual(h.collectionView.contentOffset.y, h.maxOffset, accuracy: 0.5)
        XCTAssertNil(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID))
    }

    /// Review F3: no `jumpToBottom()` here — that forgets on its own, so the
    /// test never reached the store-versus-forget decision. The stale entry
    /// is written after mount (a pre-mount entry would be restored, which
    /// releases follow-tail), so the controller is genuinely following.
    func test_leavingWhileFollowing_forgetsTheMemory() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(40))
        XCTAssertTrue(h.bridge.isFollowingTail)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "3")
        h.bridge.storeScrollPosition()
        XCTAssertNil(ChatScrollPositionMemory.retrieve(roomID: h.viewModel.roomID))
    }

    // MARK: Review rulings

    /// A deep entry outside the default 120-row window widens once, then lands.
    func test_targetOutsideTheWindow_widensThenLandsExactly() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "30", offsetInRow: 12)
        h.attach()
        try await h.start(with: TimelineFixtures.conversation(200))
        try await waitUntil(timeout: 5) { !h.controller.hasPendingRestore && !h.controller.hasPendingWork }
        let restored = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        XCTAssertEqual(restored.rowID, "30")
        XCTAssertEqual(restored.offsetInRow, 12, accuracy: 0.5)
    }

    /// F5: the jump-to-bottom button cancels a pending restore.
    func test_jumpToBottom_cancelsAPendingRestore() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "60", offsetInRow: 5)
        h.attach()
        XCTAssertTrue(h.controller.hasPendingRestore, "no rows yet: the restore waits")
        h.bridge.jumpToBottom()
        XCTAssertFalse(h.controller.hasPendingRestore)
        try await h.start(with: TimelineFixtures.conversation(100))
        XCTAssertTrue(h.bridge.isFollowingTail)
        XCTAssertEqual(h.collectionView.contentOffset.y, h.maxOffset, accuracy: 0.5)
    }

    /// F5: a user drag cancels a pending restore — the user has taken over.
    func test_userDrag_cancelsAPendingRestore() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "60", offsetInRow: 5)
        h.attach()
        XCTAssertTrue(h.controller.hasPendingRestore)
        h.controller.scrollViewWillBeginDragging(h.collectionView)
        XCTAssertFalse(h.controller.hasPendingRestore)
        try await h.start(with: TimelineFixtures.conversation(100))
        XCTAssertNotEqual(h.controller.scrollModel.topAnchor()?.rowID, "60", "the restore never landed")
    }

    /// F5: a pending focus jump wins over a pending restore.
    func test_pendingFocus_cancelsTheRestore_andTheJumpLands() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "60", offsetInRow: 5)
        h.service.emit(TimelineFixtures.conversation(200))
        _ = await h.viewModel.start()
        await h.viewModel.focus(seq: 150)
        h.attach()
        try await waitUntil(timeout: 5) {
            h.viewModel.pendingFocusID == nil && !h.controller.hasPendingWork && !h.controller.hasPendingRestore
        }
        XCTAssertEqual(try XCTUnwrap(h.onScreenY("150")), 0, accuracy: 0.5)
    }

    /// Task 10 carry-over: an offset past the row's height (the row got
    /// shorter since) is clamped to the row — the viewport top sits at the
    /// row's bottom edge, not wherever the stale offset would have thrown it.
    /// A row that shrank since the offset was stored stays the top row (its
    /// last point at the viewport top), not parked just above the viewport.
    func test_offsetBeyondTheRow_keepsThatRowOnScreen() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "20", offsetInRow: 50_000)
        h.attach()
        try await h.start(with: TimelineFixtures.conversation(100))
        try await waitUntil { !h.controller.hasPendingRestore }
        let height = try XCTUnwrap(h.controller.scrollModel.height(of: "20"))
        XCTAssertEqual(try XCTUnwrap(h.onScreenY("20")), -(height - 1), accuracy: 0.5)
        XCTAssertEqual(h.controller.scrollModel.visibleRowIDs.first, "20")
    }

    /// Task 10 carry-over: nothing restores against a zero-height viewport
    /// (a bottom-aligned restore would compute against 0); it lands once
    /// the real height arrives.
    func test_restoreWaitsForTheViewportHeight() async throws {
        let h = TimelineHarness(size: CGSize(width: 393, height: 0), attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "60")
        h.attach()
        try await h.start(with: TimelineFixtures.conversation(100))
        XCTAssertTrue(h.controller.hasPendingRestore, "no viewport height yet")
        h.window.frame = CGRect(x: 0, y: 0, width: 393, height: 700)
        h.controller.view.frame = h.window.bounds
        h.controller.view.layoutIfNeeded()
        try await waitUntil { !h.controller.hasPendingRestore }
        let index = try XCTUnwrap(h.controller.scrollModel.index(of: "60"))
        let bottom = h.controller.scrollModel.rowMinY(at: index) + h.controller.scrollModel.rows[index].height
            - h.collectionView.contentOffset.y
        XCTAssertEqual(bottom, 700, accuracy: 0.5)
    }

    /// Task 22 carry-over: a restore landing near the top must not read as
    /// the user paging — no older-history request off the landing apply.
    func test_restoreLandingNearTheTop_doesNotPage() async throws {
        let h = TimelineHarness(attach: false)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "2", offsetInRow: 0)
        h.attach()
        try await h.start(with: TimelineFixtures.conversation(100))
        try await waitUntil { !h.controller.hasPendingRestore }
        XCTAssertTrue(h.controller.scrollModel.isNearTop)
        try await h.settle()
        XCTAssertEqual(h.controller.extendRequestCount, 0)
    }

    /// F6: the representable's dismantle stores through the controller, so
    /// a position is remembered even when `onDisappear`'s weak bridge call
    /// finds the controller already gone.
    func test_tearDown_storesThePosition() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(100))
        h.drag(to: 1500)
        let anchor = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        h.controller.tearDown()
        let stored = try XCTUnwrap(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID))
        h.viewModel.noteOwnSend()
        XCTAssertEqual(stored.itemID, anchor.rowID)
        XCTAssertEqual(try XCTUnwrap(stored.offsetInRow), Double(anchor.offsetInRow), accuracy: 0.5)
    }

    /// F6: `onDisappear` stores first and then shrinks the window; a later
    /// dismantle must not overwrite that entry with the post-shrink position.
    func test_tearDownAfterAnExplicitStore_keepsTheExplicitEntry() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(200))
        h.viewModel.ensureWindowContains("30")
        try await h.settle()
        h.drag(to: 1500)
        let anchor = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        h.bridge.storeScrollPosition()
        h.viewModel.resetHistoryWindow()
        try await h.settle()
        XCTAssertNil(h.controller.scrollModel.index(of: anchor.rowID), "precondition: the shrink dropped the row")
        h.controller.tearDown()
        XCTAssertEqual(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID)?.itemID, anchor.rowID)
    }

    // MARK: Final whole-branch review

    /// MUST 1: leaving without a dismantle (tab switch, a pushed sub-chat /
    /// item / mission) runs `onDisappear` — store, then the window shrinks to
    /// the 40-row entry tail — while this controller stays alive off screen.
    /// Coming back, `.task` regrows the window. The reader must be exactly
    /// where they left: same top row at the same on-screen Y.
    func test_disappearWithoutDismantle_thenWindowShrink_reappearsInPlace() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(200))
        h.drag(to: 1500)
        let top = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        let screenY = try XCTUnwrap(h.onScreenY(top.rowID))
        // onDisappear: store, shrink. The controller is detached, not dismantled.
        h.bridge.storeScrollPosition()
        h.window.rootViewController = UIViewController()
        h.viewModel.resetHistoryWindow(ifGeneration: h.viewModel.observationGeneration)
        try await Task.sleep(nanoseconds: 200_000_000)
        // Re-appear, then the `.task`'s steady-state regrow.
        h.window.rootViewController = h.controller
        h.controller.view.layoutIfNeeded()
        await h.viewModel.settleEntryWindow()
        try await h.settle(timeout: 5)
        try await waitUntil { !h.controller.hasPendingRestore }
        try await h.settle(timeout: 5)
        XCTAssertEqual(h.controller.scrollModel.topAnchor()?.rowID, top.rowID)
        XCTAssertEqual(try XCTUnwrap(h.onScreenY(top.rowID)), screenY, accuracy: 0.5)
        XCTAssertFalse(h.bridge.isFollowingTail)
    }

    /// MUST 3: while a widened restore is still to land, the viewport never
    /// shows the entry window's history (offset clamped to its top) — it
    /// holds at the bottom, not following, until the restore lands.
    func test_widenedRestore_neverShowsTheWindowTopWhilePending() async throws {
        let h = TimelineHarness(attach: false, precomputeDelayNanosecondsForTesting: 300_000_000)
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "30", offsetInRow: 12)
        h.attach()
        h.service.emit(TimelineFixtures.conversation(200))
        _ = await h.viewModel.start()
        var sawHistoryFlash = false
        try await waitUntil(timeout: 8) {
            if !h.controller.appliedRowIDs.isEmpty, h.controller.hasPendingRestore,
               abs(h.collectionView.contentOffset.y - h.maxOffset) > 0.5 {
                sawHistoryFlash = true
            }
            return !h.controller.hasPendingRestore && !h.controller.hasPendingWork
        }
        XCTAssertFalse(sawHistoryFlash, "a pending restore showed the window's top")
        let restored = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        XCTAssertEqual(restored.rowID, "30")
        XCTAssertEqual(restored.offsetInRow, 12, accuracy: 0.5)
    }

    /// MUST 4: an explicit store latches "don't overwrite on tearDown". Your
    /// own send from that place keeps it, so a dismantle keeps the entry.
    func test_ownSendAfterAnExplicitStore_tearDownKeepsTheEntry() async throws {
        let h = TimelineHarness()
        let items = TimelineFixtures.conversation(60)
        try await h.start(with: items)
        h.drag(to: 1000)
        h.bridge.storeScrollPosition()
        let stored = try XCTUnwrap(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID))
        h.viewModel.noteOwnSend()
        try await h.emit(items + [TimelineFixtures.text(61, own: true)])
        XCTAssertFalse(h.bridge.isFollowingTail, "precondition: own send keeps the place")
        h.controller.tearDown()
        XCTAssertEqual(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID)?.itemID, stored.itemID)
    }

    /// MUST 4: a status-bar scroll-to-top after an explicit store moves the
    /// reader; tearDown stores the new position, not the stale one.
    func test_scrollToTopAfterAnExplicitStore_tearDownStoresTheNewPosition() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(60))
        h.drag(to: 1500)
        let stale = try XCTUnwrap(h.controller.scrollModel.topAnchor()).rowID
        h.bridge.storeScrollPosition()
        XCTAssertTrue(h.controller.scrollViewShouldScrollToTop(h.collectionView))
        h.collectionView.contentOffset = .zero
        h.controller.scrollViewDidScrollToTop(h.collectionView)
        let top = try XCTUnwrap(h.controller.scrollModel.topAnchor()).rowID
        XCTAssertNotEqual(top, stale)
        h.controller.tearDown()
        XCTAssertEqual(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID)?.itemID, top)
    }

    /// MUST 1, ChatView's own path: `onDisappear` → `chatDidDisappear()`
    /// parks the controller (the window shrink applies nothing), and
    /// `onAppear` → `chatWillAppear()` brings the reader back in place.
    func test_bridgeDisappearAndAppear_keepThePlace_andApplyNothingWhileAway() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(200))
        h.drag(to: 1500)
        let top = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        let screenY = try XCTUnwrap(h.onScreenY(top.rowID))
        let appliedBefore = h.controller.appliedRowIDs
        h.bridge.chatDidDisappear()
        XCTAssertTrue(h.controller.isSuspended)
        XCTAssertEqual(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID)?.itemID, top.rowID)
        h.viewModel.resetHistoryWindow(ifGeneration: h.viewModel.observationGeneration)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.controller.appliedRowIDs, appliedBefore, "nothing applies while off screen")
        h.bridge.chatWillAppear()
        XCTAssertFalse(h.controller.isSuspended)
        await h.viewModel.settleEntryWindow()
        try await h.settle(timeout: 5)
        try await waitUntil { !h.controller.hasPendingRestore }
        XCTAssertEqual(h.controller.scrollModel.topAnchor()?.rowID, top.rowID)
        XCTAssertEqual(try XCTUnwrap(h.onScreenY(top.rowID)), screenY, accuracy: 0.5)
        XCTAssertEqual(h.controller.layoutDesyncCount, 0)
    }

    /// Bugbot "Restore loses place on reappear": ChatView's `.task` runs
    /// `beginEntryWindow()` AFTER `onAppear`'s resume. A resume that widened
    /// for the target spent the restore's one widen; when that widen came
    /// to exactly the steady-state size, the entry shrink undid it and the
    /// apply gave up at the tail. The target here sits exactly 100 rows from
    /// the end, so the widen lands on 120 — the one size the shrink hits.
    func test_resumeThenBeginEntryWindow_stillLandsTheRestore() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(200))
        h.drag(to: 1500)
        h.bridge.chatDidDisappear()
        h.viewModel.resetHistoryWindow(ifGeneration: h.viewModel.observationGeneration)
        let rows = h.viewModel.rows
        guard case .message(let item) = rows[rows.count - 100] else {
            return XCTFail("fixture: expected a message 100 rows from the end")
        }
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: item.id, offsetInRow: 8)
        h.bridge.chatWillAppear()
        h.viewModel.beginEntryWindow()
        // ChatView's `.task` order: the first frame applies well before the
        // 300ms settle regrows the window.
        try await Task.sleep(nanoseconds: 300_000_000)
        await h.viewModel.settleEntryWindow()
        try await waitUntil(timeout: 5) { !h.controller.hasPendingRestore && !h.controller.hasPendingWork }
        let restored = try XCTUnwrap(h.controller.scrollModel.topAnchor())
        XCTAssertEqual(restored.rowID, item.id)
        XCTAssertEqual(restored.offsetInRow, 8, accuracy: 0.5)
        XCTAssertFalse(h.bridge.isFollowingTail)
    }

    /// MUST 1: a reader who left while following comes back following, at
    /// the tail, with whatever arrived while away.
    func test_disappearWhileFollowing_reappearsAtTheTail() async throws {
        let h = TimelineHarness()
        let items = TimelineFixtures.conversation(60)
        try await h.start(with: items)
        h.bridge.chatDidDisappear()
        XCTAssertNil(ChatScrollPositionMemory.retrievePosition(roomID: h.viewModel.roomID))
        h.service.emit(items + [TimelineFixtures.text(61)])
        try await waitUntil { h.viewModel.items.count == 61 }
        h.bridge.chatWillAppear()
        try await h.settle()
        XCTAssertTrue(h.bridge.isFollowingTail)
        XCTAssertEqual(h.collectionView.contentOffset.y, h.maxOffset, accuracy: 0.5)
        XCTAssertEqual(h.controller.appliedRowIDs.last, "61")
    }

    /// Minor 5: a remembered target that proved gone re-arms follow-tail —
    /// and, like `jumpToBottom`, puts the window back on the live tail.
    func test_goneRestoreTarget_onADetachedWindow_resetsTheWindowToTheTail() async throws {
        let h = TimelineHarness()
        try await h.start(with: TimelineFixtures.conversation(600))
        h.viewModel.ensureWindowContains("50")
        try await h.settle(timeout: 5)
        XCTAssertFalse(h.viewModel.windowContainsTail, "precondition: the window is detached")
        h.drag(to: 800)
        h.bridge.chatDidDisappear()
        ChatScrollPositionMemory.store(roomID: h.viewModel.roomID, itemID: "9999", offsetInRow: 0)
        h.bridge.chatWillAppear()
        try await waitUntil(timeout: 5) { !h.controller.hasPendingRestore }
        try await h.settle(timeout: 5)
        XCTAssertTrue(h.viewModel.windowContainsTail)
        XCTAssertTrue(h.bridge.isFollowingTail)
        XCTAssertEqual(h.collectionView.contentOffset.y, h.maxOffset, accuracy: 0.5)
    }

    // MARK: Latch backstop

    /// Final re-review: `isSuspended` is only ever cleared by `chatWillAppear`
    /// / `viewWillAppear`. If the view genuinely comes back on screen without
    /// either of those firing (a missed callback in some host), the timeline
    /// must not stay frozen forever — a real window attach is itself proof
    /// the timeline is visible again. Reproduced here by moving the
    /// collection view straight into a window, bypassing the view controller
    /// containment that normally drives `viewWillAppear`.
    func test_reenteringAWindow_withoutAnAppearCallback_stillResumes() async throws {
        let h = TimelineHarness()
        var items = TimelineFixtures.conversation(60)
        try await h.start(with: items)
        h.controller.suspend()
        XCTAssertTrue(h.controller.isSuspended)
        let appliedBefore = h.controller.appliedRowIDs
        // Detach, then reattach directly to a window — no `rootViewController`
        // assignment, so neither `viewWillAppear` nor `chatWillAppear` runs.
        h.collectionView.removeFromSuperview()
        XCTAssertNil(h.collectionView.window)
        h.window.addSubview(h.collectionView)
        XCTAssertNotNil(h.collectionView.window)
        items.append(TimelineFixtures.text(61))
        try await h.emit(items)
        XCTAssertFalse(h.controller.isSuspended)
        XCTAssertEqual(h.controller.appliedRowIDs, appliedBefore + ["61"])
    }
}
