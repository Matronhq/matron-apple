import XCTest
import MatronJournal
import MatronModels
@testable import MatronViewModels

/// Plays the journal's `/settings`: answers `GET` with `stored`, stores each
/// `PATCH`, and can fail either. A gate holds a call open until the test
/// releases it: a held `GET` answers with what was stored when it started,
/// a held `PATCH` stores once released.
private final class FakeUserSettingsAPI: UserSettingsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _stored: UserSettings
    private var _patches: [Bool] = []
    private var _autoArchivePatches: [Int] = []
    private var _displayModePatches: [DisplayMode] = []
    private var _gets = 0
    private var _getError: Error?
    private var _patchError: Error?
    private var _getGate: AsyncStream<Void>?
    private var _patchGate: AsyncStream<Void>?

    init(stored: UserSettings) { _stored = stored }

    var stored: UserSettings { get { lock.withLock { _stored } } set { lock.withLock { _stored = newValue } } }
    var patches: [Bool] { lock.withLock { _patches } }
    var autoArchivePatches: [Int] { lock.withLock { _autoArchivePatches } }
    var displayModePatches: [DisplayMode] { lock.withLock { _displayModePatches } }
    var gets: Int { lock.withLock { _gets } }
    var getError: Error? { get { lock.withLock { _getError } } set { lock.withLock { _getError = newValue } } }
    var patchError: Error? { get { lock.withLock { _patchError } } set { lock.withLock { _patchError = newValue } } }
    var getGate: AsyncStream<Void>? { get { lock.withLock { _getGate } } set { lock.withLock { _getGate = newValue } } }
    var patchGate: AsyncStream<Void>? { get { lock.withLock { _patchGate } } set { lock.withLock { _patchGate = newValue } } }

    func userSettings() async throws -> UserSettings {
        let (snapshot, error, gate) = lock.withLock { () -> (UserSettings, Error?, AsyncStream<Void>?) in
            _gets += 1
            let gate = _getGate
            _getGate = nil
            return (_stored, _getError, gate)
        }
        if let gate { for await _ in gate { break } }
        if let error { throw error }
        return snapshot
    }

    func updateUserSettings(notices: Bool) async throws -> UserSettings {
        let gate = lock.withLock { () -> AsyncStream<Void>? in
            _patches.append(notices)
            let gate = _patchGate
            _patchGate = nil
            return gate
        }
        if let gate { for await _ in gate { break } }
        if let patchError { throw patchError }
        return lock.withLock {
            _stored.notices = notices
            return _stored
        }
    }

    func updateUserSettings(autoArchiveDays: Int) async throws -> UserSettings {
        lock.withLock { _autoArchivePatches.append(autoArchiveDays) }
        if let patchError { throw patchError }
        return lock.withLock {
            _stored.autoArchiveDays = autoArchiveDays
            return _stored
        }
    }

    func updateUserSettings(displayMode: DisplayMode) async throws -> UserSettings {
        lock.withLock { _displayModePatches.append(displayMode) }
        if let patchError { throw patchError }
        return lock.withLock {
            _stored.displayMode = displayMode
            return _stored
        }
    }
}

@MainActor
final class UserSettingsStoreTests: XCTestCase {
    private var frames: (stream: AsyncStream<UserSettings>, continuation: AsyncStream<UserSettings>.Continuation)!
    private var states: (stream: AsyncStream<SyncConnectionState>, continuation: AsyncStream<SyncConnectionState>.Continuation)!

    override func setUp() async throws {
        frames = AsyncStream.makeStream()
        states = AsyncStream.makeStream()
    }

    private func makeStore(_ api: FakeUserSettingsAPI) -> UserSettingsStore {
        let frameStream = frames.stream
        let stateStream = states.stream
        return UserSettingsStore(api: api, updates: { frameStream }, connectionStates: { stateStream })
    }

    private func eventually(_ message: String, _ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out: \(message)")
    }

    func testRunningConnectionReadsTheSettings() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: false)))
        store.start()
        XCTAssertFalse(store.showsNoticesSwitch, "hidden until the journal answers")
        states.continuation.yield(.running)
        await eventually("GET on running") { store.settings != nil }
        XCTAssertEqual(store.settings?.notices, false)
        XCTAssertTrue(store.showsNoticesSwitch)
        store.stop()
    }

    func testOldJournalHidesTheSwitch() async {
        let api = FakeUserSettingsAPI(stored: UserSettings())
        api.getError = JournalAPIError.notFound
        let store = makeStore(api)
        await store.refresh()
        XCTAssertEqual(store.isSupported, false)
        XCTAssertFalse(store.showsNoticesSwitch)
    }

    func testAJournalWithoutArchivingHidesTheAutoArchiveChoice() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: true)))
        await store.refresh()
        XCTAssertTrue(store.showsNoticesSwitch)
        XCTAssertFalse(store.showsAutoArchive)
    }

    func testSetAutoArchiveDaysPatchesAndKeepsTheAnswer() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoArchiveDays: 30))
        let store = makeStore(api)
        await store.refresh()
        XCTAssertTrue(store.showsAutoArchive)
        XCTAssertEqual(store.autoArchiveChoices, [0, 14, 30, 90])
        await store.setAutoArchiveDays(0)
        XCTAssertEqual(api.autoArchivePatches, [0])
        XCTAssertEqual(store.settings, UserSettings(notices: true, autoArchiveDays: 0))
        await store.setAutoArchiveDays(0)
        XCTAssertEqual(api.autoArchivePatches, [0], "no write for the value already shown")
    }

    func testAFailedAutoArchiveWritePutsTheChoiceBackAndSaysWhyUnderIt() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoArchiveDays: 30))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setAutoArchiveDays(90)
        XCTAssertEqual(store.settings?.autoArchiveDays, 30)
        XCTAssertNotNil(store.autoArchiveErrorMessage)
        XCTAssertNil(store.errorMessage, "the For you switch's message stays clear")
    }

    func testAStoredValueOutsideTheChoicesIsStillOffered() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: true, autoArchiveDays: 7)))
        await store.refresh()
        XCTAssertEqual(store.autoArchiveChoices, [0, 7, 14, 30, 90])
    }

    func testSetNoticesPatchesAndKeepsTheAnswer() async {

        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        await store.refresh()
        await store.setNotices(false)
        XCTAssertEqual(api.patches, [false])
        XCTAssertEqual(store.settings?.notices, false)
        XCTAssertNil(store.errorMessage)
        await store.setNotices(false)
        XCTAssertEqual(api.patches, [false], "no write for no change")
    }

    func testFailedWritePutsTheSwitchBack() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setNotices(false)
        XCTAssertEqual(store.settings?.notices, true)
        XCTAssertNotNil(store.errorMessage)
    }

    func testLiveFrameUpdatesTheSwitch() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: true)))
        store.start()
        frames.continuation.yield(UserSettings(notices: false))
        await eventually("frame applied") { store.settings?.notices == false }
        XCTAssertEqual(store.isSupported, true)
        store.stop()
    }

    func testGetStartedDuringAWriteDoesNotUndoIt() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        await store.refresh()
        let (patchGate, releasePatch) = AsyncStream<Void>.makeStream()
        api.patchGate = patchGate
        let write = Task { await store.setNotices(false) }
        await eventually("PATCH sent") { api.patches == [false] }
        // A reconnect reads the journal before the write is stored there.
        let (getGate, releaseGet) = AsyncStream<Void>.makeStream()
        api.getGate = getGate
        let read = Task { await store.refresh() }
        await eventually("GET sent") { api.gets == 2 }
        releasePatch.finish()
        await write.value
        releaseGet.finish()
        await read.value
        XCTAssertEqual(store.settings?.notices, false, "the stale GET must not flip the switch back")
    }

    func testGetAnsweringBeforeTheWriteLandsDoesNotUndoIt() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        await store.refresh()
        let (patchGate, releasePatch) = AsyncStream<Void>.makeStream()
        api.patchGate = patchGate
        let write = Task { await store.setNotices(false) }
        await eventually("PATCH sent") { api.patches == [false] }
        await store.refresh()
        XCTAssertEqual(store.settings?.notices, false, "a GET while the write is out keeps the flipped switch")
        releasePatch.finish()
        await write.value
        XCTAssertEqual(store.settings?.notices, false)
    }

    func testGetStartedBeforeALiveFrameIsDropped() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        store.start()
        let (getGate, releaseGet) = AsyncStream<Void>.makeStream()
        api.getGate = getGate
        let read = Task { await store.refresh() }
        await eventually("GET sent") { api.gets == 1 }
        frames.continuation.yield(UserSettings(notices: false))
        await eventually("frame applied") { store.settings?.notices == false }
        releaseGet.finish()
        await read.value
        XCTAssertEqual(store.settings?.notices, false)
        store.stop()
    }

    func testA404StartedBeforeALiveFrameKeepsTheSwitch() async {
        let api = FakeUserSettingsAPI(stored: UserSettings())
        api.getError = JournalAPIError.notFound
        let store = makeStore(api)
        store.start()
        let (getGate, releaseGet) = AsyncStream<Void>.makeStream()
        api.getGate = getGate
        let read = Task { await store.refresh() }
        await eventually("GET sent") { api.gets == 1 }
        frames.continuation.yield(UserSettings(notices: true))
        await eventually("frame applied") { store.settings != nil }
        releaseGet.finish()
        await read.value
        XCTAssertEqual(store.isSupported, true)
        XCTAssertTrue(store.showsNoticesSwitch)
        store.stop()
    }

    func testSuccessfulRefreshClearsAFailedWritesError() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setNotices(false)
        XCTAssertNotNil(store.errorMessage)
        await store.refresh()
        XCTAssertNil(store.errorMessage)
    }

    func testLiveFrameClearsAFailedWritesError() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setNotices(false)
        XCTAssertNotNil(store.errorMessage)
        store.start()
        frames.continuation.yield(UserSettings(notices: false))
        await eventually("error cleared") { store.errorMessage == nil }
        XCTAssertEqual(store.settings?.notices, false)
        store.stop()
    }

    // MARK: Display mode and the Coordinator's starting view

    func testTheCoordinatorStartsQuietBeforeTheJournalAnswers() {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings()))
        XCTAssertEqual(store.displayMode, .quiet)
        XCTAssertTrue(store.coordinatorShowsQuiet)
        XCTAssertFalse(store.showsDisplayMode, "hidden until the journal answers")
    }

    func testEachModeSetsTheCoordinatorsStartingView() async {
        let expected: [DisplayMode: Bool] = [.quiet: true, .standard: false, .developer: false]
        for (mode, quiet) in expected {
            let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(displayMode: mode)))
            await store.refresh()
            XCTAssertEqual(store.displayMode, mode)
            XCTAssertEqual(store.coordinatorShowsQuiet, quiet, "\(mode)")
            XCTAssertTrue(store.showsDisplayMode)
        }
    }

    /// An older journal sends no display mode: the Coordinator starts
    /// quiet, as it always did, and Settings offers no choice.
    func testAJournalWithoutDisplayModeStartsQuietAndHidesTheChoice() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: true)))
        await store.refresh()
        XCTAssertEqual(store.displayMode, .quiet)
        XCTAssertTrue(store.coordinatorShowsQuiet)
        XCTAssertFalse(store.showsDisplayMode)
    }

    func testAPeekFlipsTheViewAndFlippingBackFollowsTheModeAgain() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet)))
        await store.refresh()
        store.peekCoordinator(quiet: false)
        XCTAssertFalse(store.coordinatorShowsQuiet)
        XCTAssertEqual(store.coordinatorPeekQuiet, false)
        store.peekCoordinator(quiet: true)
        XCTAssertTrue(store.coordinatorShowsQuiet)
        XCTAssertNil(store.coordinatorPeekQuiet, "back on the mode's own view: no peek left")
    }

    /// A peek is never saved: the next launch (a new store) starts from the
    /// display mode, and nothing is written to `UserDefaults`.
    func testAPeekIsNotKept() async {
        // The key the Coordinator's switch was once saved under.
        let oldKey = "coordinator.quietView"
        UserDefaults.standard.removeObject(forKey: oldKey)
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .standard))
        let first = makeStore(api)
        await first.refresh()
        first.peekCoordinator(quiet: true)
        XCTAssertTrue(first.coordinatorShowsQuiet)
        XCTAssertEqual(api.displayModePatches, [], "a peek sends nothing to the journal")
        XCTAssertNil(UserDefaults.standard.object(forKey: oldKey), "a peek writes nothing to disk")

        let next = makeStore(api)
        await next.refresh()
        XCTAssertFalse(next.coordinatorShowsQuiet, "the next launch starts from Standard: Everything")
    }

    func testANewDisplayModeEndsAPeek() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet)))
        store.start()
        await store.refresh()
        store.peekCoordinator(quiet: false)
        frames.continuation.yield(UserSettings(notices: false, displayMode: .quiet))
        await eventually("same-mode frame applied") { store.settings?.notices == false }
        XCTAssertFalse(store.coordinatorShowsQuiet, "a frame that keeps the mode keeps the peek")
        frames.continuation.yield(UserSettings(displayMode: .developer))
        await eventually("frame applied") { store.displayMode == .developer }
        XCTAssertNil(store.coordinatorPeekQuiet)
        XCTAssertFalse(store.coordinatorShowsQuiet)
        store.peekCoordinator(quiet: true)
        frames.continuation.yield(UserSettings(displayMode: .quiet))
        await eventually("frame applied") { store.displayMode == .quiet }
        XCTAssertNil(store.coordinatorPeekQuiet)
        XCTAssertTrue(store.coordinatorShowsQuiet)
        store.stop()
    }

    func testSetDisplayModePatchesAndMovesTheCoordinator() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        await store.setDisplayMode(.standard)
        XCTAssertEqual(api.displayModePatches, [.standard])
        XCTAssertEqual(store.displayMode, .standard)
        XCTAssertFalse(store.coordinatorShowsQuiet)
        XCTAssertNil(store.displayModeErrorMessage)
        await store.setDisplayMode(.standard)
        XCTAssertEqual(api.displayModePatches, [.standard], "no write for the value already shown")
    }

    func testAFailedDisplayModeWritePutsTheChoiceBack() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setDisplayMode(.developer)
        XCTAssertEqual(store.displayMode, .quiet)
        XCTAssertTrue(store.coordinatorShowsQuiet)
        XCTAssertNotNil(store.displayModeErrorMessage)
        XCTAssertNil(store.errorMessage, "the For you switch's message stays clear")
    }
}
