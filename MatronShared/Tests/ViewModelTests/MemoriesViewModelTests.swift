import XCTest
import MatronEvents
import MatronJournal
import MatronModels
@testable import MatronViewModels

private final class FakeMemoriesAPI: MemoriesProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _stored: [Memory] = []
    private var _listCalls = 0
    private var _saves: [(name: String, description: String, body: String, type: MemoryType, scope: String?)] = []
    private var _deletes: [String] = []
    private var _listError: Error?
    private var _saveError: Error?
    private var _deleteError: Error?
    private var _kept: LastGood<[Memory]>?

    /// The copy kept from the last good load.
    var kept: LastGood<[Memory]>? { get { lock.withLock { _kept } } set { lock.withLock { _kept = newValue } } }
    func lastGoodMemories() async -> LastGood<[Memory]>? { kept }

    var stored: [Memory] { get { lock.withLock { _stored } } set { lock.withLock { _stored = newValue } } }
    var listCalls: Int { lock.withLock { _listCalls } }
    var saves: [(name: String, description: String, body: String, type: MemoryType, scope: String?)] { lock.withLock { _saves } }
    var deletes: [String] { lock.withLock { _deletes } }
    var listError: Error? { get { lock.withLock { _listError } } set { lock.withLock { _listError = newValue } } }
    var saveError: Error? { get { lock.withLock { _saveError } } set { lock.withLock { _saveError = newValue } } }
    var deleteError: Error? { get { lock.withLock { _deleteError } } set { lock.withLock { _deleteError = newValue } } }

    func listMemories() async throws -> [Memory] {
        try lock.withLock {
            _listCalls += 1
            if let _listError { throw _listError }
            return _stored
        }
    }

    func saveMemory(name: String, description: String, body: String, type: MemoryType,
                    scope: String?) async throws -> Memory {
        try lock.withLock {
            _saves.append((name, description, body, type, scope))
            if let _saveError { throw _saveError }
            let kept = _stored.first { $0.name == name }?.scope ?? MemoryScope.global
            let memory = Memory(id: "me_\(name)", name: name, type: type, scope: scope ?? kept,
                                description: description, body: body,
                                createdBy: .user, updatedBy: .user, createdAt: Date(), updatedAt: Date())
            _stored = _stored.filter { $0.name != name } + [memory]
            return memory
        }
    }

    func deleteMemory(name: String) async throws -> Memory {
        try lock.withLock {
            _deletes.append(name)
            if let _deleteError { throw _deleteError }
            guard let memory = _stored.first(where: { $0.name == name }) else { throw MemoriesError.notFound }
            _stored.removeAll { $0.name == name }
            return memory
        }
    }
}

private func memory(_ name: String, description: String = "A rule.", scope: String = MemoryScope.global) -> Memory {
    Memory(id: "me_\(name)", name: name, type: .feedback, scope: scope, description: description,
           createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2))
}

@MainActor
final class MemoriesViewModelTests: XCTestCase {
    private var api: FakeMemoriesAPI!
    private var markers: AsyncStream<MemoryMarkerEvent>.Continuation!
    private var vm: MemoriesViewModel!

    override func setUp() async throws {
        api = FakeMemoriesAPI()
        let (stream, continuation) = AsyncStream<MemoryMarkerEvent>.makeStream()
        markers = continuation
        vm = MemoriesViewModel(api: api, markers: { stream }, refetchDelay: .milliseconds(50))
    }

    override func tearDown() async throws {
        vm.stop()
        markers.finish()
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 2,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    private let marker = MemoryMarkerEvent(memoryID: "me_x", action: .saved, created: true)

    func testNothingLoadsUntilStart() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(api.listCalls, 0)
        XCTAssertNil(vm.memories)
    }

    func testStartLoadsTheListSortedByName() async {
        api.stored = [memory("zeta"), memory("alpha"), memory("mid")]
        vm.start()
        await waitUntil { vm.memories != nil }
        XCTAssertEqual(vm.memories?.map(\.name), ["alpha", "mid", "zeta"])
        XCTAssertEqual(vm.isSupported, true)
        XCTAssertNil(vm.loadError)
    }

    /// An older journal 404s the route: that is `isSupported == false`, not
    /// an error, and nothing else about the list changes.
    func testAnOlderJournalReadsAsUnsupported() async {
        api.listError = MemoriesError.unsupported
        vm.start()
        await waitUntil { vm.isSupported == false }
        XCTAssertNil(vm.memories)
        XCTAssertNil(vm.loadError)
    }

    func testAFailedRefreshKeepsTheListAndSaysSo() async {
        api.stored = [memory("alpha")]
        await vm.load()
        api.listError = MemoriesError.other("offline")
        await vm.load()
        XCTAssertEqual(vm.memories?.map(\.name), ["alpha"])
        XCTAssertEqual(vm.loadError, "offline")
        api.listError = nil
        await vm.load()
        XCTAssertNil(vm.loadError, "a later success clears the error")
    }

    /// One change lands on two conversations (writer's + Coordinator's):
    /// the burst costs one refetch.
    func testABurstOfMarkersCostsOneRefetch() async {
        vm.start()
        await waitUntil { api.listCalls == 1 && !vm.isLoading }
        api.stored = [memory("new-rule")]
        markers.yield(marker)
        markers.yield(marker)
        markers.yield(marker)
        await waitUntil { vm.memories?.map(\.name) == ["new-rule"] }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(api.listCalls, 2)
    }

    func testStoppedScreenIgnoresMarkers() async {
        vm.start()
        await waitUntil { api.listCalls == 1 && !vm.isLoading }
        vm.stop()
        markers.yield(marker)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(api.listCalls, 1)
    }

    func testSaveValidatesBeforeAnyRequest() async {
        let error = await vm.save(isNew: true, name: "Bad Name", type: .feedback, description: "d", body: "")
        XCTAssertEqual(error, "Name must be lowercase letters, digits and dashes (up to 64), starting with a letter or digit.")
        XCTAssertTrue(api.saves.isEmpty)
    }

    /// PUT is an upsert: a NEW memory must not silently replace one that
    /// already has its name.
    func testANewMemoryCannotTakeAnExistingName() async {
        api.stored = [memory("avoid-atlas")]
        await vm.load()
        let error = await vm.save(isNew: true, name: "avoid-atlas", type: .feedback, description: "d", body: "")
        XCTAssertEqual(error, "A memory named \"avoid-atlas\" already exists. Open it from the list to change it.")
        XCTAssertTrue(api.saves.isEmpty)
        // Editing the existing one is fine.
        let editError = await vm.save(isNew: false, name: "avoid-atlas", type: .user, description: "d", body: "")
        XCTAssertNil(editError)
    }

    /// Bugbot, PR #249: with no list loaded the duplicate check has nothing
    /// to look at, so a save first loads it — and an existing name is caught.
    func testANewMemoryBeforeTheFirstLoadLoadsFirstAndCatchesADuplicate() async {
        api.stored = [memory("avoid-atlas")]
        XCTAssertNil(vm.memories)
        let error = await vm.save(isNew: true, name: "avoid-atlas", type: .feedback, description: "d", body: "")
        XCTAssertEqual(error, "A memory named \"avoid-atlas\" already exists. Open it from the list to change it.")
        XCTAssertTrue(api.saves.isEmpty)
    }

    /// And when that load fails too, a new memory is refused, never PUT blind.
    func testANewMemoryIsRefusedWhileTheListCannotLoad() async {
        api.listError = MemoriesError.other("offline")
        let error = await vm.save(isNew: true, name: "avoid-atlas", type: .feedback, description: "d", body: "")
        XCTAssertEqual(error, MemoriesViewModel.notLoadedError)
        XCTAssertTrue(api.saves.isEmpty)
        XCTAssertEqual(vm.formError(isNew: true, name: "avoid-atlas", description: "d", body: ""),
                       MemoriesViewModel.notLoadedError)
        // Editing an existing memory needs no list.
        XCTAssertNil(vm.formError(isNew: false, name: "avoid-atlas", description: "d", body: ""))
    }

    /// Bugbot, PR #249: the editor can be open when an older journal's 404
    /// lands; a save then says memories aren't available, not "try again".
    func testANewMemoryOnAnOlderJournalSaysUnsupported() async {
        api.listError = MemoriesError.unsupported
        let error = await vm.save(isNew: true, name: "avoid-atlas", type: .feedback, description: "d", body: "")
        XCTAssertEqual(error, MemoriesError.unsupported.localizedDescription)
        XCTAssertTrue(api.saves.isEmpty)
    }

    func testSaveSendsTheTrimmedDescriptionAndReloads() async {
        await vm.load()
        let error = await vm.save(isNew: true, name: "avoid-atlas", type: .project,
                                  description: "  Never start sessions on atlas.  ", body: "**Why:** reserved.")
        XCTAssertNil(error)
        XCTAssertEqual(api.saves.first?.description, "Never start sessions on atlas.")
        XCTAssertEqual(api.saves.first?.body, "**Why:** reserved.")
        XCTAssertEqual(api.saves.first?.type, .project)
        XCTAssertEqual(vm.memory(named: "avoid-atlas")?.type, .project)
        XCTAssertEqual(api.listCalls, 2, "the list is reloaded after a save")
    }

    func testTheSavedMemoryIsListedEvenWhenTheReloadFails() async {
        await vm.load()
        api.listError = MemoriesError.other("offline")
        let error = await vm.save(isNew: true, name: "avoid-atlas", type: .feedback, description: "d", body: "")
        XCTAssertNil(error)
        XCTAssertNotNil(vm.memory(named: "avoid-atlas"))
    }

    func testASaveTheJournalRefusesReturnsItsReason() async {
        api.saveError = MemoriesError.tooMany
        let error = await vm.save(isNew: true, name: "one-too-many", type: .feedback, description: "d", body: "")
        XCTAssertEqual(error, MemoriesError.tooMany.localizedDescription)
    }

    func testDeleteDropsTheMemory() async {
        api.stored = [memory("alpha"), memory("beta")]
        await vm.load()
        let error = await vm.delete(name: "alpha")
        XCTAssertNil(error)
        XCTAssertEqual(api.deletes, ["alpha"])
        XCTAssertEqual(vm.memories?.map(\.name), ["beta"])
    }

    /// Deleted on another device already: the goal is met.
    func testDeletingAMemoryThatIsAlreadyGoneSucceeds() async {
        api.stored = [memory("alpha")]
        await vm.load()
        api.stored = []
        let error = await vm.delete(name: "alpha")
        XCTAssertNil(error)
        XCTAssertEqual(vm.memories, [])
    }

    func testAFailedDeleteKeepsTheMemory() async {
        api.stored = [memory("alpha")]
        await vm.load()
        api.deleteError = MemoriesError.other("offline")
        let error = await vm.delete(name: "alpha")
        XCTAssertEqual(error, "offline")
        XCTAssertEqual(vm.memories?.map(\.name), ["alpha"])
    }

    // MARK: Scope

    func testANewGlobalMemorySendsNoScope() async {
        await vm.load()
        _ = await vm.save(isNew: true, name: "alpha", type: .feedback, description: "d", body: "")
        XCTAssertEqual(api.saves.count, 1)
        XCTAssertNil(api.saves[0].scope, "global is the journal's default on a create")
    }

    func testANewMemoryForSomePlacesSendsItsScope() async {
        await vm.load()
        let error = await vm.save(isNew: true, name: "alpha", type: .feedback, scope: "coordinator,box:box-a",
                                  description: "d", body: "")
        XCTAssertNil(error)
        XCTAssertEqual(api.saves[0].scope, "coordinator,box:box-a")
        XCTAssertEqual(vm.memory(named: "alpha")?.scope, "coordinator,box:box-a")
    }

    /// An edit that leaves the scope alone must not rewrite a scope an
    /// agent changed since the list loaded.
    func testAnEditThatKeepsTheScopeSendsNone() async {
        api.stored = [memory("alpha", scope: "repo:web-app")]
        await vm.load()
        _ = await vm.save(isNew: false, name: "alpha", type: .feedback, scope: "repo:web-app",
                          openedScope: "repo:web-app", description: "changed", body: "")
        XCTAssertNil(api.saves[0].scope)
        XCTAssertEqual(vm.memory(named: "alpha")?.scope, "repo:web-app")
    }

    /// An agent changes the scope while the editor is open and the list
    /// refreshes: the untouched picker still holds the scope the editor
    /// opened with, which must not be sent back over the agent's.
    func testAnEditAfterARefreshDoesNotSendBackTheOpenedScope() async {
        api.stored = [memory("alpha", scope: "repo:web-app")]
        await vm.load()
        api.stored = [memory("alpha", scope: "box:box-a")]
        await vm.load()
        _ = await vm.save(isNew: false, name: "alpha", type: .feedback, scope: "repo:web-app",
                          openedScope: "repo:web-app", description: "changed", body: "")
        XCTAssertNil(api.saves[0].scope)
        XCTAssertEqual(vm.memory(named: "alpha")?.scope, "box:box-a")
    }

    func testAnEditThatChangesTheScopeSendsIt() async {
        api.stored = [memory("alpha", scope: "repo:web-app")]
        await vm.load()
        _ = await vm.save(isNew: false, name: "alpha", type: .feedback, scope: MemoryScope.global,
                          openedScope: "repo:web-app", description: "d", body: "")
        XCTAssertEqual(api.saves[0].scope, "global")
    }

    func testABadScopeIsRefusedBeforeAnyRequest() async {
        await vm.load()
        let error = await vm.save(isNew: true, name: "alpha", type: .feedback, scope: "global,coordinator",
                                  description: "d", body: "")
        XCTAssertEqual(error, "\"Every session\" can't be combined with other places.")
        XCTAssertTrue(api.saves.isEmpty)
    }

    func testScopeNamesAreTheReposAndBoxesOtherMemoriesUse() async {
        api.stored = [memory("a", scope: "repo:web-app,box:box-b"), memory("b", scope: "repo:Infra,repo:web-app"),
                      memory("c", scope: "box:box-a"), memory("d")]
        await vm.load()
        XCTAssertEqual(vm.scopeNames(.repo), ["Infra", "web-app"])
        XCTAssertEqual(vm.scopeNames(.box), ["box-a", "box-b"])
    }

    // MARK: The copy kept from the last good load

    func testWithNoConnectionTheKeptCopyIsShownWithItsAge() async {
        let savedAt = Date(timeIntervalSince1970: 1_800_000_000)
        api.kept = LastGood(value: [memory("zeta"), memory("alpha")], savedAt: savedAt)
        api.listError = MemoriesError.other("offline")
        await vm.load()
        XCTAssertEqual(vm.memories?.map(\.name), ["alpha", "zeta"])
        XCTAssertEqual(vm.isSupported, true)
        XCTAssertEqual(vm.staleSince, savedAt)
    }

    func testALiveAnswerReplacesTheKeptCopyAndIsNotStale() async {
        api.kept = LastGood(value: [memory("old")], savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        api.stored = [memory("new")]
        await vm.load()
        XCTAssertEqual(vm.memories?.map(\.name), ["new"])
        XCTAssertNil(vm.staleSince)
    }

    /// A list loaded this session and then cut off is stale from when it
    /// loaded, not from the older copy on disk.
    func testAFailedRefreshOfALiveListIsStaleSinceThatLoad() async throws {
        api.kept = LastGood(value: [memory("old")], savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        api.stored = [memory("new")]
        let before = Date()
        await vm.load()
        api.listError = MemoriesError.other("offline")
        await vm.load()
        XCTAssertEqual(vm.memories?.map(\.name), ["new"])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(vm.staleSince), before)
        api.listError = nil
        await vm.load()
        XCTAssertNil(vm.staleSince, "back online: nothing to say")
    }

    func testWithNothingKeptAFailedFirstLoadIsJustAnError() async {
        api.listError = MemoriesError.other("offline")
        await vm.load()
        XCTAssertNil(vm.memories)
        XCTAssertNil(vm.staleSince)
        XCTAssertEqual(vm.loadError, "offline")
    }
}
