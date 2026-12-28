#if os(macOS)
import XCTest
import MatronChat
import MatronJournal
import MatronModels
import MatronViewModels
@testable import MatronMac

/// Mac mirror of `MatronTests/AppDependenciesTests`. The Mac
/// `AppDependencies` is a separate type (per-platform glue), so it gets
/// its own identity-cache coverage. See iOS test for full rationale.
@MainActor
final class MacAppDependenciesTests: XCTestCase {
    /// Held so `tearDown()` can stop the session's background maintenance
    /// sweeper — every test method assigns its own `AppDependencies()` here
    /// rather than a local `let` (review Major: a leaked `JournalMaintenance`
    /// 10 s timer otherwise outlives the test method and can fire against
    /// the shared `MATRON_APP_SUPPORT_OVERRIDE` directory after a later
    /// test deletes or recreates the store there). See
    /// `AppDependencies.stopMaintenanceForTests()`.
    private var deps: AppDependencies!

    override func tearDown() async throws {
        await deps?.stopMaintenanceForTests()
        deps = nil
        try await super.tearDown()
    }

    func test_mediaService_isCached_perSession() {
        deps = AppDependencies()
        let session = UserSession(
            userID: "@a:s", deviceID: "D",
            homeserverURL: URL(string: "https://s")!, accessToken: "t"
        )

        let first = deps.mediaService(for: session)
        let second = deps.mediaService(for: session)

        XCTAssertTrue(first as AnyObject === second as AnyObject,
                      "mediaService(for:) must return the same instance for the same session")
    }

    func test_mediaService_isDistinct_perUser() {
        deps = AppDependencies()
        let s1 = UserSession(userID: "@a:s", deviceID: "D",
                             homeserverURL: URL(string: "https://s")!, accessToken: "t")
        let s2 = UserSession(userID: "@b:s", deviceID: "D",
                             homeserverURL: URL(string: "https://s")!, accessToken: "t")

        let a = deps.mediaService(for: s1)
        let b = deps.mediaService(for: s2)

        XCTAssertFalse(a as AnyObject === b as AnyObject,
                       "different sessions must get different media services")
    }

    /// Mac mirror of `AppDependenciesTests.test_timelineCache_evictsOldestEntry_whenLimitExceeded`.
    /// See the iOS test for the full bugbot rationale — `timelineCache` was
    /// an unbounded `Dictionary`; the fix bounds it to `timelineCacheLimit`
    /// (16) entries via an LRU cap.
    func test_timelineCache_evictsOldestEntry_whenLimitExceeded() {
        deps = AppDependencies()
        let session = UserSession(
            userID: "@a:s", deviceID: "D",
            homeserverURL: URL(string: "https://s")!, accessToken: "t"
        )
        let limit = AppDependencies.timelineCacheLimit
        XCTAssertEqual(limit, 16)

        for i in 0..<limit {
            _ = deps.timelineService(for: session, roomID: "!room\(i):s")
        }
        XCTAssertEqual(deps.timelineCacheCount, limit)
        XCTAssertTrue(deps.timelineCacheContains(session: session, roomID: "!room0:s"))

        _ = deps.timelineService(for: session, roomID: "!room\(limit):s")

        XCTAssertEqual(deps.timelineCacheCount, limit)
        XCTAssertFalse(deps.timelineCacheContains(session: session, roomID: "!room0:s"))
        XCTAssertTrue(deps.timelineCacheContains(session: session, roomID: "!room\(limit):s"))
    }

    /// Mac mirror of the iOS no-touch / FIFO-eviction test. Reads do
    /// not promote (non-mutating subscript get); eviction is insertion
    /// order. See `MatronTests/AppDependenciesTests.swift` for the
    /// @Observable-render-loop rationale.
    func test_timelineCache_reaccessDoesNotPromote_evictionIsFIFO() {
        deps = AppDependencies()
        let session = UserSession(
            userID: "@a:s", deviceID: "D",
            homeserverURL: URL(string: "https://s")!, accessToken: "t"
        )
        let limit = AppDependencies.timelineCacheLimit

        for i in 0..<limit {
            _ = deps.timelineService(for: session, roomID: "!room\(i):s")
        }
        _ = deps.timelineService(for: session, roomID: "!room0:s")
        _ = deps.timelineService(for: session, roomID: "!room\(limit):s")

        XCTAssertFalse(deps.timelineCacheContains(session: session, roomID: "!room0:s"))
        XCTAssertTrue(deps.timelineCacheContains(session: session, roomID: "!room1:s"))
    }

    // MARK: - Sign-out teardown chaining + fresh-login wipe

    /// Mac mirror of `AppDependenciesTests`
    /// `.test_wipeLocalDataForFreshLogin_removesStrayJournalMirror_andEmptiesSearch`.
    /// bugbot "Sign-out leaves local mirror" — see the iOS test for the
    /// full rationale.
    func test_wipeLocalDataForFreshLogin_removesStrayJournalMirror_andEmptiesSearch() async throws {
        deps = AppDependencies()

        let stray = deps.journalStoreDirectory.appendingPathComponent("@ghost:s.sqlite")
        try Data("leftover".utf8).write(to: stray)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path))

        let search = try XCTUnwrap(deps.search, "search index must open in the test container")
        let term = "freshlogin\(UUID().uuidString.prefix(8))"
        try await search.index(roomID: "!r:s", eventID: "$ghost", sender: "@ghost:s",
                               timestamp: Date(), body: "secret \(term) payload")
        let before = try await search.query(term, limit: 10)
        XCTAssertEqual(before.count, 1)

        await deps.wipeLocalDataForFreshLogin()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path),
                       "fresh-login wipe must delete leftover journal mirror files")
        let after = try await search.query(term, limit: 10)
        XCTAssertEqual(after.count, 0,
                       "fresh-login wipe must empty the shared search index")
    }

    /// A sign-out the process didn't live to finish leaves the previous
    /// account's cached media; the next fresh login must remove it.
    func test_wipeLocalDataForFreshLogin_removesCachedMedia() async throws {
        deps = AppDependencies()
        let cache = MediaDiskCache(directory: MediaDiskCache.directory(forAccount: "ghost-\(UUID().uuidString)"))
        await cache.store(Data("PNG".utf8), for: "blob-1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: MediaDiskCache.rootDirectory.path))

        await deps.wipeLocalDataForFreshLogin()

        XCTAssertFalse(FileManager.default.fileExists(atPath: MediaDiskCache.rootDirectory.path),
                       "fresh-login wipe must delete the previous account's cached media")
    }

    /// The same for the lists kept for showing with no connection.
    func test_wipeLocalDataForFreshLogin_removesKeptLists() async throws {
        deps = AppDependencies()
        let cache = LastGoodResponseCache(
            directory: LastGoodResponseCache.directory(forAccount: "ghost-\(UUID().uuidString)"))
        cache.save(Data("{}".utf8), for: .memories)
        XCTAssertNotNil(cache.entry(for: .memories))

        await deps.wipeLocalDataForFreshLogin()

        XCTAssertFalse(FileManager.default.fileExists(atPath: LastGoodResponseCache.rootDirectory.path),
                       "fresh-login wipe must delete the previous account's kept lists")
    }

    /// Mac mirror of the iOS `test_awaitPendingTeardown_waitsForSignOutSearchWipe`.
    /// bugbot "Teardown await drops newer job". Suspension-race determinism
    /// isn't reachable without a teardown gate seam — see the task report.
    func test_awaitPendingTeardown_waitsForSignOutSearchWipe() async throws {
        deps = AppDependencies()
        let search = try XCTUnwrap(deps.search)
        let term = "teardown\(UUID().uuidString.prefix(8))"
        try await search.index(roomID: "!r:s", eventID: "$1", sender: "@a:s",
                               timestamp: Date(), body: "\(term) here")
        let before = try await search.query(term, limit: 10)
        XCTAssertEqual(before.count, 1)

        deps.signOut()
        await deps.awaitPendingTeardown()

        let after = try await search.query(term, limit: 10)
        XCTAssertEqual(after.count, 0,
                       "awaitPendingTeardown must not return before the teardown's search wipe completes")
    }

    /// Mac mirror of the iOS `test_consecutiveSignOuts_bothTeardownsCompleteUnderAwait`.
    /// Pins only that the await drains the latest chained teardown — see the
    /// iOS doc comment for why the drop-prior-teardown interleaving itself
    /// isn't deterministically coverable without an injection seam.
    func test_consecutiveSignOuts_bothTeardownsCompleteUnderAwait() async throws {
        deps = AppDependencies()
        let search = try XCTUnwrap(deps.search)
        let term = "chain\(UUID().uuidString.prefix(8))"
        try await search.index(roomID: "!r:s", eventID: "$1", sender: "@a:s",
                               timestamp: Date(), body: "\(term) one")

        deps.signOut()
        deps.signOut()
        await deps.awaitPendingTeardown()

        let after = try await search.query(term, limit: 10)
        XCTAssertEqual(after.count, 0,
                       "both chained teardowns must complete before await returns")
    }

    /// The process-wide timeline measurement memo holds rendered copies of
    /// the previous account's messages — sign-out purges it, as on iOS.
    func test_signOut_purgesTheTimelineMeasureCache() async {
        deps = AppDependencies()
        let content = TimelineRowContent.text(TextRowContent(
            itemID: "1", body: "secret", isOwn: false, sendState: .sent,
            timestamp: Date(timeIntervalSince1970: 0), avatarSender: nil, senderLabel: "matron", pills: []))
        let roomID = "!signout-\(UUID().uuidString)"
        let cache = MacTimelineMeasureCache.shared
        cache.store(.hosted(42), roomID: roomID, content: content, width: 500)
        XCTAssertNotNil(cache.measurement(roomID: roomID, content: content, width: 500))
        deps.signOut()
        XCTAssertNil(cache.measurement(roomID: roomID, content: content, width: 500))
        // The teardown wipes the shared search index; let it finish here
        // rather than during a later test.
        await deps.awaitPendingTeardown()
    }

    /// App shell (spec §1): the Decisions instance has no home conversation
    /// and therefore starts in the cross-conversation scope.
    func test_makeDecisionsViewModel_hasNoHomeConversation_andStartsInAll() {
        deps = AppDependencies()
        let session = UserSession(userID: "@a:s", deviceID: "D",
                                  homeserverURL: URL(string: "https://s")!, accessToken: "t")
        let vm = deps.makeDecisionsViewModel(for: session)
        XCTAssertNil(vm.convoID)
        XCTAssertEqual(vm.scope, .all)
        let perChat = deps.makeItemsPanelViewModel(for: session, convoID: "c1")
        XCTAssertEqual(perChat.scope, .convo("c1"))
    }

    /// One `CoordinatorSync` per session — the chooser, the rows and the
    /// shell must all write through the same actor.
    func test_coordinatorSync_isCached_perSession() {
        deps = AppDependencies()
        let session = UserSession(userID: "@a:s", deviceID: "D",
                                  homeserverURL: URL(string: "https://s")!, accessToken: "t")
        XCTAssertTrue(deps.coordinatorSync(for: session) === deps.coordinatorSync(for: session))
    }

    /// Different users must get different `CoordinatorSync` instances, each
    /// bound to its own per-user defaults key — sharing one across users
    /// would let one account's Coordinator pick leak into (or be
    /// overwritten by) another's local cache. Modelled on
    /// `test_mediaService_isDistinct_perUser` (iOS).
    func test_coordinatorSync_isDistinct_perUser() {
        deps = AppDependencies()
        let userA = "@a-coord-\(UUID().uuidString.prefix(8)):s"
        let userB = "@b-coord-\(UUID().uuidString.prefix(8)):s"
        defer {
            CoordinatorSetting.clear(for: userA)
            CoordinatorSetting.clear(for: userB)
        }
        let s1 = UserSession(userID: userA, deviceID: "D",
                             homeserverURL: URL(string: "https://s")!, accessToken: "t")
        let s2 = UserSession(userID: userB, deviceID: "D",
                             homeserverURL: URL(string: "https://s")!, accessToken: "t")

        let a = deps.coordinatorSync(for: s1)
        let b = deps.coordinatorSync(for: s2)
        XCTAssertFalse(a === b, "different sessions must get different CoordinatorSync instances")

        // Each `CoordinatorSync` is constructed in `core(for:)` from
        // `CoordinatorSetting(userID: session.userID)` — a per-user defaults
        // key. Writing through that same key type (not through
        // `CoordinatorSync.set(_:)`, which would reach the network) and
        // reading it back under the other user's key proves the isolation
        // without a live journal.
        CoordinatorSetting(userID: userA).convoID = "!coord-a:s"
        XCTAssertEqual(CoordinatorSetting(userID: userA).convoID, "!coord-a:s")
        XCTAssertNil(CoordinatorSetting(userID: userB).convoID,
                    "a write to user A's Coordinator key must not appear under user B's")
    }

    // MARK: Signed out from another device

    private func revokeSession() -> UserSession {
        UserSession(userID: "alice", deviceID: "7",
                    homeserverURL: URL(string: "https://chat.example.com")!, accessToken: "t")
    }

    /// Lets the main-actor hop from the revocation monitor run.
    private func drainMainActor() async throws {
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(5)) }
    }

    func test_refusedHandshake_asksForSignOutOnce() async throws {
        deps = AppDependencies()
        let session = revokeSession()
        var revoked: [UserSession] = []
        deps.onCredentialsRevoked = { revoked.append($0) }

        deps.simulateConnectionAuthRejected(for: session)
        deps.simulateConnectionAuthRejected(for: session)
        for _ in 0..<5 { deps.simulateRESTResponse(status: 401, for: session) }
        try await drainMainActor()

        XCTAssertEqual(revoked, [session])
    }

    func test_revokeReportedAfterSignOut_isDropped() async throws {
        deps = AppDependencies()
        let session = revokeSession()
        var revoked: [UserSession] = []
        deps.onCredentialsRevoked = { revoked.append($0) }

        deps.simulateConnectionAuthRejected(for: session)
        // The user's own sign-out lands before the hop to the main actor.
        deps.signOut()
        try await drainMainActor()
        await deps.awaitPendingTeardown()

        XCTAssertTrue(revoked.isEmpty)
    }

    /// Another scene (the car's display) restored the account before any
    /// host was listening: the sign-out happens anyway, and the host hears
    /// about it once it starts listening, so it can say why.
    func test_revokeBeforeTheHostListens_signsOutAndIsHandedOverLater() async throws {
        deps = AppDependencies()
        let session = revokeSession()
        try deps.auth.persist(session)

        deps.simulateConnectionAuthRejected(for: session)
        try await drainMainActor()
        await deps.awaitPendingTeardown()
        let stored = try await deps.auth.restoreSession()
        XCTAssertNil(stored, "signed out without waiting for a host")

        var revoked: [UserSession] = []
        deps.onCredentialsRevoked = { revoked.append($0) }
        deps.onCredentialsRevoked = { revoked.append($0) }
        XCTAssertEqual(revoked, [session])
    }

    func test_transientErrors_doNotSignOut() async throws {
        deps = AppDependencies()
        let session = revokeSession()
        var revoked: [UserSession] = []
        deps.onCredentialsRevoked = { revoked.append($0) }

        for status in [500, 502, 503, 429, 403, 403, 404, 401] {
            deps.simulateRESTResponse(status: status, for: session)
        }
        try await drainMainActor()

        XCTAssertTrue(revoked.isEmpty)
    }

    // MARK: Sign out, then sign in again to the same account

    private func signIn(device: String, token: String) -> UserSession {
        UserSession(userID: "alice", deviceID: device,
                    homeserverURL: URL(string: "https://chat.example.com")!, accessToken: token)
    }

    /// The QR re-link race: the user signs out, a view that outlived the
    /// sign-out asks for the old sign-in's stack, and then the account is
    /// linked again. The late call used to rebuild a live stack on the
    /// revoked token under the account's user id; the new sign-in picked it
    /// up, its socket was refused, and the app said "signed out from another
    /// device". The fresh-login wipe also deleted the database that stack
    /// held open, which gave "disk I/O error".
    func test_lateCallForTheOldSignIn_neitherSignsOutNorBreaksTheNewOne() async throws {
        deps = AppDependencies()
        let old = signIn(device: "23", token: "old")
        let new = signIn(device: "26", token: "new")
        var revoked: [UserSession] = []
        deps.onCredentialsRevoked = { revoked.append($0) }

        let oldEngine = deps.syncEngine(for: old)
        deps.signOut()
        await deps.awaitPendingTeardown()

        // A view still holding the old session after sign-out.
        let lateEngine = deps.syncEngine(for: old)
        let lateStore = deps.journalStore(for: old)
        XCTAssertFalse(lateEngine === oldEngine)
        XCTAssertNil(lateStore.databaseURL, "a signed-out sign-in gets an in-memory store, not a file")

        // The new sign-in, the way the sign-in screen runs it.
        await deps.wipeLocalDataForFreshLogin()
        let newEngine = deps.syncEngine(for: new)
        let newStore = deps.journalStore(for: new)
        XCTAssertFalse(newEngine === lateEngine, "the new sign-in must get its own stack")
        XCTAssertEqual(newStore.databaseURL, deps.journalStoreURL(for: new))

        // The old token is refused, on the socket and over REST.
        deps.simulateConnectionAuthRejected(for: old)
        for _ in 0..<5 { deps.simulateRESTResponse(status: 401, for: old) }
        try await drainMainActor()
        XCTAssertTrue(revoked.isEmpty, "the old sign-in's revoke must not sign out the new one")

        // The new sign-in's database reads and writes.
        XCTAssertNoThrow(try newStore.conversations())
        XCTAssertNoThrow(try newStore.wipeOutbox())

        // And its own revoke is still heard.
        deps.simulateConnectionAuthRejected(for: new)
        try await drainMainActor()
        XCTAssertEqual(revoked, [new])
    }

    /// A leftover view asking for a conversation's timeline after sign-out
    /// gets one on the old sign-in's inert stack. It must not be cached
    /// where the next sign-in to the same account would pick it up.
    func test_lateTimelineForTheOldSignIn_isNotReusedByTheNewOne() async throws {
        deps = AppDependencies()
        let old = signIn(device: "23", token: "old")
        let new = signIn(device: "26", token: "new")
        _ = deps.timelineService(for: old, roomID: "!room:s")
        XCTAssertTrue(deps.timelineCacheContains(session: old, roomID: "!room:s"))

        deps.signOut()
        await deps.awaitPendingTeardown()
        let late = deps.timelineService(for: old, roomID: "!room:s") as AnyObject
        XCTAssertFalse(deps.timelineCacheContains(session: old, roomID: "!room:s"),
                       "a timeline on a signed-out sign-in's inert stack is not cached")

        await deps.wipeLocalDataForFreshLogin()
        let fresh = deps.timelineService(for: new, roomID: "!room:s") as AnyObject
        XCTAssertFalse(fresh === late, "the new sign-in must get its own timeline")
        XCTAssertTrue(deps.timelineCacheContains(session: new, roomID: "!room:s"))
        XCTAssertFalse(deps.timelineCacheContains(session: old, roomID: "!room:s"))
    }

    /// The check a timeline runs before indexing a history page: true for
    /// the signed-in stack, false once it is signed out, and false for the
    /// old stack after a new sign-in to the same account.
    func test_stackCheck_followsSignOut() async throws {
        deps = AppDependencies()
        let old = signIn(device: "23", token: "old")
        // Held for the whole test: an ObjectIdentifier is only unique among
        // live objects, so once the old stack is freed the new sign-in's
        // stack can be allocated at its address and compare equal.
        let oldCore = deps.core(for: old)
        defer { withExtendedLifetime(oldCore) {} }
        let stack = ObjectIdentifier(oldCore)
        XCTAssertTrue(deps.isCurrent(stack: stack, session: old))

        deps.signOut()
        await deps.awaitPendingTeardown()
        XCTAssertFalse(deps.isCurrent(stack: stack, session: old))
        _ = deps.core(for: old)
        XCTAssertFalse(deps.isCurrent(stack: stack, session: old),
                       "a late call for the old sign-in gets an inert stack, not the old one back")

        await deps.wipeLocalDataForFreshLogin()
        let new = signIn(device: "26", token: "new")
        XCTAssertTrue(deps.isCurrent(stack: ObjectIdentifier(deps.core(for: new)), session: new))
        XCTAssertFalse(deps.isCurrent(stack: stack, session: new))
    }

    /// Each sign-in has its own database file, so a fresh sign-in's wipe
    /// never deletes one a live stack holds open.
    func test_freshLoginWipe_keepsAFileALiveStackHolds() async throws {
        deps = AppDependencies()
        let live = signIn(device: "27", token: "t")
        let store = deps.journalStore(for: live)
        let file = try XCTUnwrap(store.databaseURL)
        XCTAssertEqual(file.lastPathComponent, "alice.d27.sqlite")

        await deps.wipeLocalDataForFreshLogin()

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNoThrow(try store.conversations())
        XCTAssertNoThrow(try store.wipeOutbox())
    }

    /// An update keeps the local copy: a restored session moves the mirror
    /// an older build named `<user>.sqlite` to its per-sign-in name.
    func test_restoredSession_adoptsTheOldStoreFile() async throws {
        deps = AppDependencies()
        let session = signIn(device: "31", token: "t")
        let fm = FileManager.default
        let legacy = deps.journalStoreDirectory.appendingPathComponent(session.legacyJournalStoreFileName)
        let target = deps.journalStoreURL(for: session)
        try? fm.removeItem(at: target)
        do {
            let seed = try JournalStore(databaseURL: legacy, ownSender: "user:alice")
            XCTAssertNoThrow(try seed.wipeOutbox())
        }

        let store = deps.journalStore(for: session)

        XCTAssertEqual(store.databaseURL, target)
        XCTAssertFalse(fm.fileExists(atPath: legacy.path), "the old file is moved, not copied")
        XCTAssertTrue(fm.fileExists(atPath: target.path))
    }
}
#endif
