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

    /// Holds the next notices PATCH on its own, and answers it with the
    /// settings as they were when it reached the journal.
    private var _noticesGate: AsyncStream<Void>?
    var noticesGate: AsyncStream<Void>? { get { lock.withLock { _noticesGate } } set { lock.withLock { _noticesGate = newValue } } }
    /// An auto-approve value whose PATCH fails.
    private var _failingAutoApprove: Bool?
    var failingAutoApprove: Bool? { get { lock.withLock { _failingAutoApprove } } set { lock.withLock { _failingAutoApprove = newValue } } }

    func updateUserSettings(notices: Bool) async throws -> UserSettings {
        let held = lock.withLock { () -> (AsyncStream<Void>, UserSettings)? in
            guard let gate = _noticesGate else { return nil }
            _noticesGate = nil
            _patches.append(notices)
            _stored.notices = notices
            return (gate, _stored)
        }
        if let (gate, answer) = held {
            for await _ in gate { break }
            return answer
        }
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

    private var _autoApprovePatches: [Bool] = []
    var autoApprovePatches: [Bool] { lock.withLock { _autoApprovePatches } }

    func updateUserSettings(autoApproveCoordinatorAsks: Bool) async throws -> UserSettings {
        let gate = lock.withLock { () -> AsyncStream<Void>? in
            _autoApprovePatches.append(autoApproveCoordinatorAsks)
            let gate = _patchGate
            _patchGate = nil
            return gate
        }
        if let gate { for await _ in gate { break } }
        if let patchError { throw patchError }
        if failingAutoApprove == autoApproveCoordinatorAsks { throw URLError(.timedOut) }
        return lock.withLock {
            _stored.autoApproveCoordinatorAsks = autoApproveCoordinatorAsks
            return _stored
        }
    }

    func updateUserSettings(displayMode: DisplayMode) async throws -> UserSettings {
        let gate = lock.withLock { () -> AsyncStream<Void>? in
            _displayModePatches.append(displayMode)
            let gate = _patchGate
            _patchGate = nil
            return gate
        }
        if let gate { for await _ in gate { break } }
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

    func testTheAutoApproveSwitchDecodesFromTheJournalsKey() {
        XCTAssertEqual(UserSettings.decode(["auto_approve_coordinator_spawns": true])?.autoApproveCoordinatorAsks, true)
        XCTAssertEqual(UserSettings.decode(["auto_approve_coordinator_spawns": false])?.autoApproveCoordinatorAsks, false)
        XCTAssertNil(UserSettings.decode(["notices": true])?.autoApproveCoordinatorAsks,
                     "a journal predating the setting sends no key")
    }

    func testAJournalWithoutAutoApproveHidesTheSwitch() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: true)))
        await store.refresh()
        XCTAssertFalse(store.showsAutoApprove)
    }

    func testSetAutoApprovePatchesAndKeepsTheAnswer() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        XCTAssertTrue(store.showsAutoApprove)
        await store.setAutoApproveCoordinatorAsks(true)
        XCTAssertEqual(api.autoApprovePatches, [true])
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true)
        await store.setAutoApproveCoordinatorAsks(true)
        XCTAssertEqual(api.autoApprovePatches, [true], "no write for the value already shown")
    }

    func testAFailedAutoApproveWritePutsTheSwitchBackAndSaysWhyUnderIt() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setAutoApproveCoordinatorAsks(true)
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, false)
        XCTAssertNotNil(store.autoApproveErrorMessage)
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
        XCTAssertTrue(store.coordinatorStartsQuiet)
        XCTAssertFalse(store.showsDisplayMode, "hidden until the journal answers")
    }

    func testEachModeSetsTheCoordinatorsStartingView() async {
        let expected: [DisplayMode: Bool] = [.quiet: true, .standard: false, .developer: false]
        for (mode, quiet) in expected {
            let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(displayMode: mode)))
            await store.refresh()
            XCTAssertEqual(store.displayMode, mode)
            XCTAssertEqual(store.coordinatorStartsQuiet, quiet, "\(mode)")
            XCTAssertTrue(store.showsDisplayMode)
        }
    }

    /// An older journal sends no display mode: the Coordinator starts
    /// quiet, as it always did, and Settings offers no choice.
    func testAJournalWithoutDisplayModeStartsQuietAndHidesTheChoice() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(notices: true)))
        await store.refresh()
        XCTAssertEqual(store.displayMode, .quiet)
        XCTAssertTrue(store.coordinatorStartsQuiet)
        XCTAssertFalse(store.showsDisplayMode)
    }

    /// A new display mode from another device moves the Coordinator's
    /// starting view at once.
    func testADisplayModeFrameMovesTheCoordinator() async {
        let store = makeStore(FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet)))
        store.start()
        await store.refresh()
        XCTAssertTrue(store.coordinatorStartsQuiet)
        frames.continuation.yield(UserSettings(displayMode: .developer))
        await eventually("frame applied") { store.displayMode == .developer }
        XCTAssertFalse(store.coordinatorStartsQuiet)
        store.stop()
    }

    /// The first answer saying Quiet is no change of mode: the apps acted on
    /// Quiet already.
    func testTheRevisionCountsOnlyRealModeChanges() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        XCTAssertEqual(store.displayModeRevision, 0)
        await store.setDisplayMode(.standard)
        XCTAssertEqual(store.displayModeRevision, 1)
    }

    func testSetDisplayModePatchesAndMovesTheCoordinator() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        await store.setDisplayMode(.standard)
        XCTAssertEqual(api.displayModePatches, [.standard])
        XCTAssertEqual(store.displayMode, .standard)
        XCTAssertFalse(store.coordinatorStartsQuiet)
        XCTAssertNil(store.displayModeErrorMessage)
        await store.setDisplayMode(.standard)
        XCTAssertEqual(api.displayModePatches, [.standard], "no write for the value already shown")
    }

    /// Two choices made while the first is still saving, and both fail:
    /// the journal's own value comes back, not the first unsaved choice.
    func testOverlappingFailedWritesPutBackTheJournalsValue() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        let (gate, release) = AsyncStream<Void>.makeStream()
        api.patchGate = gate
        let first = Task { await store.setDisplayMode(.standard) }
        await eventually("first write sent") { api.displayModePatches.count == 1 }
        await store.setDisplayMode(.developer)
        release.yield()
        release.finish()
        await first.value
        XCTAssertEqual(store.displayMode, .quiet, "both failed: the journal's Quiet comes back")
        XCTAssertTrue(store.coordinatorStartsQuiet)
    }

    /// A later write fails while an earlier one is still saving, and the
    /// earlier one then succeeds: the screen shows what the journal saved.
    func testAFailureDoesNotHideAnEarlierWriteThatSaved() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        let (gate, release) = AsyncStream<Void>.makeStream()
        api.patchGate = gate
        let first = Task { await store.setDisplayMode(.standard) }
        await eventually("first write sent") { api.displayModePatches.count == 1 }
        api.patchError = JournalAPIError.transport("offline")
        await store.setDisplayMode(.developer)
        api.patchError = nil
        release.yield()
        release.finish()
        await first.value
        XCTAssertEqual(store.displayMode, .standard, "the journal saved Standard")
    }

    func testAFailedDisplayModeWritePutsTheChoiceBack() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(displayMode: .quiet))
        let store = makeStore(api)
        await store.refresh()
        api.patchError = JournalAPIError.transport("offline")
        await store.setDisplayMode(.developer)
        XCTAssertEqual(store.displayMode, .quiet)
        XCTAssertTrue(store.coordinatorStartsQuiet)
        XCTAssertNotNil(store.displayModeErrorMessage)
        XCTAssertNil(store.errorMessage, "the For you switch's message stays clear")
    }

    /// Quick taps: the second PATCH waits for the first, so the journal
    /// ends on the last tap whatever order the network would deliver them.
    func testQuickAutoApproveTapsReachTheJournalInOrder() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        let gate = AsyncStream<Void>.makeStream()
        api.patchGate = gate.stream
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the first PATCH is out") { api.autoApprovePatches == [true] }
        let off = Task { await store.setAutoApproveCoordinatorAsks(false) }
        await eventually("the switch moves at once") { store.settings?.autoApproveCoordinatorAsks == false }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(api.autoApprovePatches, [true], "the second PATCH waits for the first")
        gate.continuation.yield()
        await on.value
        await off.value
        XCTAssertEqual(api.autoApprovePatches, [true, false])
        XCTAssertEqual(api.stored.autoApproveCoordinatorAsks, false)
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, false)
    }

    /// A frame carrying the first tap's value lands while the second tap
    /// is queued: the switch keeps showing the second tap, and ends on it.
    func testAFrameFromAnEarlierAutoApproveTapDoesNotMoveTheSwitchBack() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        store.start()
        let gate = AsyncStream<Void>.makeStream()
        api.patchGate = gate.stream
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the first PATCH is out") { api.autoApprovePatches == [true] }
        let off = Task { await store.setAutoApproveCoordinatorAsks(false) }
        await eventually("the switch moves at once") { store.settings?.autoApproveCoordinatorAsks == false }
        frames.continuation.yield(UserSettings(notices: true, autoApproveCoordinatorAsks: true))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, false, "the frame is older than the queued tap")
        gate.continuation.yield()
        await on.value
        await off.value
        XCTAssertEqual(api.stored.autoApproveCoordinatorAsks, false)
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, false)
        store.stop()
    }

    /// Another setting's save answers while an auto-approve PATCH is on its
    /// way: its answer carries the old auto-approve value, which the switch
    /// does not show.
    func testAnotherSettingsSaveDoesNotUndoAQueuedAutoApproveTap() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        let gate = AsyncStream<Void>.makeStream()
        api.patchGate = gate.stream
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the PATCH is out") { api.autoApprovePatches == [true] }
        await store.setNotices(false)
        XCTAssertEqual(store.settings?.notices, false)
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true, "the save's answer predates the tap")
        gate.continuation.yield()
        await on.value
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true)
        XCTAssertEqual(store.settings?.notices, false)
    }

    /// A frame lands while the last tap's PATCH is on its way, so the epoch
    /// moves on; the tap's answer still sets the switch when it arrives.
    func testTheLastAutoApproveAnswerLandsAfterAnOlderFrame() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        store.start()
        let gate = AsyncStream<Void>.makeStream()
        api.patchGate = gate.stream
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the PATCH is out") { api.autoApprovePatches == [true] }
        frames.continuation.yield(UserSettings(notices: false, autoApproveCoordinatorAsks: false))
        await eventually("the frame lands") { store.settings?.notices == false }
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true)
        gate.continuation.yield()
        await on.value
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true)
        store.stop()
    }

    /// An auto-approve save and then a notices save go out; the journal
    /// handles the notices one first, but its answer arrives last and
    /// carries the old auto-approve value. The switch keeps the saved one.
    func testALateAnswerToAnotherSaveDoesNotUndoASavedAutoApprove() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        let autoGate = AsyncStream<Void>.makeStream()
        api.patchGate = autoGate.stream
        let noticesGate = AsyncStream<Void>.makeStream()
        api.noticesGate = noticesGate.stream
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the auto-approve PATCH is out") { api.autoApprovePatches == [true] }
        let notices = Task { await store.setNotices(false) }
        await eventually("the notices PATCH is out") { api.patches == [false] }
        autoGate.continuation.yield()
        await on.value
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true)
        noticesGate.continuation.yield()
        await notices.value
        XCTAssertEqual(api.stored.autoApproveCoordinatorAsks, true)
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true, "the notices answer predates the saved tap")
        XCTAssertEqual(store.settings?.notices, false)
    }

    /// A frame from before the first tap lands, the first tap saves, and
    /// the second tap fails: the switch goes back to what the journal
    /// saved, not to the older frame.
    func testAFailedAutoApproveTapFallsBackToTheSavedEarlierTap() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        store.start()
        let gate = AsyncStream<Void>.makeStream()
        api.patchGate = gate.stream
        api.failingAutoApprove = false
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the first PATCH is out") { api.autoApprovePatches == [true] }
        let off = Task { await store.setAutoApproveCoordinatorAsks(false) }
        await eventually("the switch moves at once") { store.settings?.autoApproveCoordinatorAsks == false }
        frames.continuation.yield(UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        try? await Task.sleep(for: .milliseconds(30))
        gate.continuation.yield()
        await on.value
        await off.value
        XCTAssertEqual(api.stored.autoApproveCoordinatorAsks, true)
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, true)
        XCTAssertNotNil(store.autoApproveErrorMessage)
        store.stop()
    }

    /// A notices save's answer is confirmed while a newer auto-approve tap
    /// is on its way: the switch keeps showing that newer tap.
    func testConfirmingAnotherSaveDoesNotMoveTheSwitchOffANewerTap() async {
        let api = FakeUserSettingsAPI(stored: UserSettings(notices: true, autoApproveCoordinatorAsks: false))
        let store = makeStore(api)
        await store.refresh()
        let firstGate = AsyncStream<Void>.makeStream()
        api.patchGate = firstGate.stream
        let noticesGate = AsyncStream<Void>.makeStream()
        api.noticesGate = noticesGate.stream
        let on = Task { await store.setAutoApproveCoordinatorAsks(true) }
        await eventually("the first PATCH is out") { api.autoApprovePatches == [true] }
        let notices = Task { await store.setNotices(false) }
        await eventually("the notices PATCH is out") { api.patches == [false] }
        firstGate.continuation.yield()
        await on.value
        let secondGate = AsyncStream<Void>.makeStream()
        api.patchGate = secondGate.stream
        let off = Task { await store.setAutoApproveCoordinatorAsks(false) }
        await eventually("the second PATCH is out") { api.autoApprovePatches == [true, false] }
        noticesGate.continuation.yield()
        await notices.value
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, false, "the newer tap stays shown")
        secondGate.continuation.yield()
        await off.value
        XCTAssertEqual(store.settings?.autoApproveCoordinatorAsks, false)
    }
}

