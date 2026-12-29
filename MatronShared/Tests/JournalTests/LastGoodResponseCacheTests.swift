import XCTest
import MatronModels
@testable import MatronJournal

final class LastGoodResponseCacheTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LastGoodResponseCacheTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private let savedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeCache() -> LastGoodResponseCache {
        let savedAt = savedAt
        return LastGoodResponseCache(directory: directory, now: { savedAt })
    }

    /// Same stub as `MemoriesAPITests` (`ItemsStubURLProtocol`).
    private func makeStubbedAPI(status: Int, body: [String: Any],
                                cache: LastGoodResponseCache?) -> JournalAPI {
        ItemsStubURLProtocol.status = status
        ItemsStubURLProtocol.body = try! JSONSerialization.data(withJSONObject: body)
        ItemsStubURLProtocol.lastRequest = nil
        ItemsStubURLProtocol.lastBody = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ItemsStubURLProtocol.self]
        return JournalAPI(serverURL: URL(string: "https://chat.example.com")!,
                          urlSession: URLSession(configuration: config), token: "t", lastGood: cache)
    }

    func testSavedAnswerReadsBackAcrossInstancesWithWhenItWasSaved() throws {
        makeCache().save(Data("{}".utf8), for: .memories)
        let entry = try XCTUnwrap(makeCache().entry(for: .memories))
        XCTAssertEqual(entry.data, Data("{}".utf8))
        XCTAssertEqual(entry.savedAt.timeIntervalSince1970, savedAt.timeIntervalSince1970, accuracy: 1)
        XCTAssertNil(makeCache().entry(for: .routines))
    }

    func testANewerAnswerReplacesTheOlderOne() throws {
        let cache = makeCache()
        cache.save(Data("old".utf8), for: .pins)
        cache.save(Data("new".utf8), for: .pins)
        XCTAssertEqual(cache.entry(for: .pins)?.data, Data("new".utf8))
    }

    func testRemoveAllDeletesFilesAndStopsLaterWrites() {
        let cache = makeCache()
        cache.save(Data("{}".utf8), for: .memories)
        cache.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        // A request that was in flight at sign-out answers afterwards.
        cache.save(Data("{}".utf8), for: .memories)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertNil(cache.entry(for: .memories))
        XCTAssertNil(makeCache().entry(for: .memories))
    }

    func testDirectoryIsExcludedFromBackup() throws {
        makeCache().save(Data("{}".utf8), for: .memories)
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testTestRunsUseAThrowawayRoot() {
        XCTAssertTrue(LastGoodResponseCache.rootDirectory.path
            .hasPrefix(FileManager.default.temporaryDirectory.path))
    }

    func testAccountDirectoryDoesNotContainTheAccountID() {
        let url = LastGoodResponseCache.directory(forAccount: "alice")
        XCTAssertFalse(url.path.contains("alice"))
        XCTAssertNotEqual(url, LastGoodResponseCache.directory(forAccount: "bob"))
    }

    func testRemoveAllOnDiskDeletesEveryAccount() {
        let cache = LastGoodResponseCache(directory: LastGoodResponseCache.directory(forAccount: "alice"))
        cache.save(Data("{}".utf8), for: .memories)
        XCTAssertNotNil(cache.entry(for: .memories))
        LastGoodResponseCache.removeAllOnDisk()
        XCTAssertNil(cache.entry(for: .memories))
    }

    // MARK: Through the API client

    func testAGoodMemoriesListIsKeptAndReadBackThroughTheDecoder() async throws {
        let api = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: makeCache())
        let live = try await api.listMemories()
        // A later launch with no connection: a new client over the same files.
        let offline = makeStubbedAPI(status: 500, body: [:], cache: makeCache())
        let kept = await offline.lastGoodMemories()
        XCTAssertEqual(kept?.value, live)
        XCTAssertEqual(try XCTUnwrap(kept).savedAt.timeIntervalSince1970, savedAt.timeIntervalSince1970, accuracy: 1)
    }

    func testAFailedListLeavesTheKeptCopyAlone() async throws {
        let cache = makeCache()
        let api = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: cache)
        _ = try await api.listMemories()
        let failing = makeStubbedAPI(status: 500, body: ["error": "boom"], cache: cache)
        do {
            _ = try await failing.listMemories()
            XCTFail("expected a throw")
        } catch {}
        let kept = await failing.lastGoodMemories()
        XCTAssertEqual(kept?.value.count, 1)
    }

    func testAMalformedAnswerIsNotKept() async {
        let api = makeStubbedAPI(status: 200, body: ["nonsense": true], cache: makeCache())
        do {
            _ = try await api.listMemories()
            XCTFail("expected a throw")
        } catch {}
        let kept = await api.lastGoodMemories()
        XCTAssertNil(kept)
    }

    func testWithoutACacheNothingIsKept() async throws {
        let api = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: nil)
        _ = try await api.listMemories()
        let kept = await api.lastGoodMemories()
        XCTAssertNil(kept)
    }

    func testDevicesAndRosterAreKept() async throws {
        let cache = makeCache()
        let devices = makeStubbedAPI(status: 200, body: ["devices": [
            ["device_id": 7, "kind": "agent", "name": "box-a", "connected": true],
        ]], cache: cache)
        let live = try await devices.devices()
        let keptDevices = await devices.lastGoodDevices()
        XCTAssertEqual(keptDevices?.value, live)
        XCTAssertEqual(keptDevices?.value.first?.name, "box-a")

        let roster = makeStubbedAPI(status: 200, body: ["conversations": [], "agents": [
            ["device_id": 7, "wakeable": true],
        ]], cache: cache)
        _ = try await roster.roster()
        let keptRoster = await roster.lastGoodRoster()
        XCTAssertEqual(keptRoster?.value.wakeableBoxes, [7])
    }

    /// The pins are kept as the screen shows them, every field included.
    func testKeptPinsReadBackAsTheyWereShown() async {
        let api = makeStubbedAPI(status: 200, body: [:], cache: makeCache())
        let successor = ConvoPinSuccessor(convoID: "c9", title: "Next", createdAt: Date(timeIntervalSince1970: 1_700_000_000.123))
        let shown = ConvoPinList(pins: [
            ConvoPin(convoID: "c2", label: "Docs", emoji: "📚", position: 0, deviceID: 7, successor: successor),
            ConvoPin(convoID: "c1", label: "Release", position: 1, missing: true)
        ], limit: 3)
        await api.keepPins(shown)
        let kept = await api.lastGoodPins()
        XCTAssertEqual(kept?.value, shown)
    }

    /// The order shown is the order kept, whatever positions the rows carry.
    func testKeptPinsStayInTheOrderShown() async {
        let api = makeStubbedAPI(status: 200, body: [:], cache: makeCache())
        await api.keepPins(ConvoPinList(pins: [ConvoPin(convoID: "c2", label: "Docs", position: 5),
                                               ConvoPin(convoID: "c1", label: "Release", position: 1)]))
        let kept = await api.lastGoodPins()
        XCTAssertEqual(kept?.value.pins.map(\.convoID), ["c2", "c1"])
    }

    // MARK: When the kept copy is dropped

    /// A write changes the list. Until the next good list answer the kept
    /// copy is from before the change, so it is not shown.
    func testASuccessfulWriteDropsTheKeptList() async throws {
        let cache = makeCache()
        let list = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: cache)
        _ = try await list.listMemories()
        let write = makeStubbedAPI(status: 200, body: ["memory": MemoryModelTests.memoryJSON], cache: cache)
        _ = try await write.deleteMemory(name: "avoid-atlas-and-birch")
        let kept = await write.lastGoodMemories()
        XCTAssertNil(kept)
    }

    func testARefusedWriteLeavesTheKeptList() async throws {
        let cache = makeCache()
        let list = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: cache)
        _ = try await list.listMemories()
        let write = makeStubbedAPI(status: 400, body: ["error": "bad_request"], cache: cache)
        do {
            _ = try await write.saveMemory(name: "x", description: "", body: "", type: .feedback, scope: nil)
            XCTFail("expected a throw")
        } catch {}
        let kept = await write.lastGoodMemories()
        XCTAssertEqual(kept?.value.count, 1)
    }

    func testWritesDropOnlyTheListTheyChange() {
        XCTAssertEqual(JournalAPI.lastGoodKey(changedBy: "/memories/some-rule"), .memories)
        XCTAssertEqual(JournalAPI.lastGoodKey(changedBy: "/routines/rt_1/run"), .routines)
        XCTAssertEqual(JournalAPI.lastGoodKey(changedBy: "/devices/7/revoke"), .devices)
        XCTAssertEqual(JournalAPI.lastGoodKey(changedBy: "/pair/approve"), .devices)
        XCTAssertNil(JournalAPI.lastGoodKey(changedBy: "/pair/preview"), "looking a code up changes nothing")
        XCTAssertNil(JournalAPI.lastGoodKey(changedBy: "/pins/c1"), "the pins shown are what is kept")
        XCTAssertNil(JournalAPI.lastGoodKey(changedBy: "/items"))
    }

    /// A journal that no longer offers the list answers 404: the copy from
    /// when it did must not come back as if it were supported.
    func testAnUnsupportedAnswerDropsTheKeptList() async throws {
        let cache = makeCache()
        let list = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: cache)
        _ = try await list.listMemories()
        let older = makeStubbedAPI(status: 404, body: ["error": "not_found"], cache: cache)
        do {
            _ = try await older.listMemories()
            XCTFail("expected a throw")
        } catch {}
        let kept = await older.lastGoodMemories()
        XCTAssertNil(kept)

        await older.keepPins(ConvoPinList(pins: []))
        await older.keepPins(nil)
        let keptPins = await older.lastGoodPins()
        XCTAssertNil(keptPins)
    }

    func testUnreachableIsNoAnswerAtAll() {
        XCTAssertTrue(JournalAPIError.transport("The Internet connection appears to be offline.").isUnreachable)
        XCTAssertFalse(JournalAPIError.transport(JournalAPIError.cancelledDetail).isUnreachable)
        XCTAssertFalse(JournalAPIError.transport("non-JSON response for /search/all").isUnreachable)
        XCTAssertFalse(JournalAPIError.rateLimited.isUnreachable)
    }

    /// A delete that answers 404 is treated as done: what it named is gone,
    /// so the kept list that still has it goes too.
    func testAWriteThatFindsNothingDropsTheKeptList() async throws {
        let cache = makeCache()
        let list = makeStubbedAPI(status: 200, body: ["memories": [MemoryModelTests.memoryJSON]], cache: cache)
        _ = try await list.listMemories()
        let write = makeStubbedAPI(status: 404, body: ["error": "not_found"], cache: cache)
        do {
            _ = try await write.deleteMemory(name: "avoid-atlas-and-birch")
            XCTFail("expected a throw")
        } catch {}
        let kept = await write.lastGoodMemories()
        XCTAssertNil(kept)
    }

    /// Changing a box's settings on a journal without that route answers
    /// 404 too, and says nothing about the list: the box is still there.
    func testASettingTheJournalLacksKeepsTheDevices() async throws {
        let cache = makeCache()
        cache.save(Data(#"{"devices":[]}"#.utf8), for: .devices)
        let api = makeStubbedAPI(status: 404, body: ["error": "not_found"], cache: cache)
        _ = try? await api.setBoxDefaults(deviceID: 7, [])
        XCTAssertNotNil(cache.entry(for: .devices))

        // A device that is already signed out has left the list.
        try? await api.revokeDevice(id: 7)
        XCTAssertNil(cache.entry(for: .devices))
    }

    /// A list answer from before a write must not be kept after it.
    func testAnAnswerFromBeforeAWriteIsNotKept() async {
        let api = makeStubbedAPI(status: 200, body: [:], cache: makeCache())
        let mark = await api.lastGoodMark(.memories)
        await api.forgetLastGood(changedBy: "/memories/some-rule")
        await api.rememberLastGood(["memories": [MemoryModelTests.memoryJSON]], as: .memories, since: mark)
        let stale = await api.lastGoodMemories()
        XCTAssertNil(stale)

        let later = await api.lastGoodMark(.memories)
        await api.rememberLastGood(["memories": [MemoryModelTests.memoryJSON]], as: .memories, since: later)
        let kept = await api.lastGoodMemories()
        XCTAssertEqual(kept?.value.count, 1)
    }

    /// Two list requests can answer out of order: the one sent later is the
    /// newer list, whichever lands last.
    func testAnEarlierRequestAnsweringLateIsNotKeptOverALaterOne() async {
        let api = makeStubbedAPI(status: 200, body: [:], cache: makeCache())
        let earlier = await api.lastGoodMark(.memories)
        let later = await api.lastGoodMark(.memories)
        await api.rememberLastGood(["memories": [MemoryModelTests.memoryJSON]], as: .memories, since: later)
        await api.rememberLastGood(["memories": [[String: Any]]()], as: .memories, since: earlier)
        let kept = await api.lastGoodMemories()
        XCTAssertEqual(kept?.value.count, 1)
    }

    /// "The journal has no such list" is an answer too: one from before a
    /// good list does not drop it, and a list from before it stays away.
    func testAnUnsupportedAnswerTakesItsPlaceAmongTheOthers() async {
        let api = makeStubbedAPI(status: 200, body: [:], cache: makeCache())
        let marks = [await api.lastGoodMark(.memories), await api.lastGoodMark(.memories),
                     await api.lastGoodMark(.memories), await api.lastGoodMark(.memories)]
        await api.rememberLastGood(["memories": [MemoryModelTests.memoryJSON]], as: .memories, since: marks[1])
        await api.forgetLastGood(.memories, since: marks[0])
        var kept = await api.lastGoodMemories()
        XCTAssertEqual(kept?.value.count, 1, "the 404 is older than the list")
        await api.forgetLastGood(.memories, since: marks[3])
        await api.rememberLastGood(["memories": [MemoryModelTests.memoryJSON]], as: .memories, since: marks[2])
        kept = await api.lastGoodMemories()
        XCTAssertNil(kept, "the list is older than the 404")
    }

    /// After sign-out the files belong to whoever signs in next.
    func testRemoveAfterSignOutLeavesTheNextSessionsCopy() {
        let old = makeCache()
        old.removeAll()
        let next = makeCache()
        next.save(Data("{}".utf8), for: .memories)
        old.remove(.memories)
        XCTAssertNotNil(next.entry(for: .memories))
    }
}
