import Foundation
import XCTest
import MatronModels
import MatronJournal
@testable import MatronViewModels

/// A stream that hands its continuation to the test.
final class Feed<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<Value>.Continuation] = []
    private var last: Value?
    func stream() -> AsyncStream<Value> {
        let (s, c) = AsyncStream<Value>.makeStream()
        lock.withLock {
            continuations.append(c)
            if let last { c.yield(last) }
        }
        return s
    }
    func send(_ value: Value) {
        let cs = lock.withLock { () -> [AsyncStream<Value>.Continuation] in last = value; return continuations }
        for c in cs { c.yield(value) }
    }
    var subscribers: Int { lock.withLock { continuations.count } }
}

final class FakeProjectsStore: ProjectsStoreReading, @unchecked Sendable {
    let projects = Feed<[Project]>()
    let unfiled = Feed<[Mission]>()
    private let lock = NSLock()
    private var projectFeeds: [String: Feed<Project?>] = [:]
    private var missionFeeds: [String: Feed<[Mission]>] = [:]
    private var needsYouFeeds: [String: Feed<[TrackerItem]>] = [:]
    private var openItemFeeds: [String: Feed<[TrackerItem]>] = [:]
    private var milestoneFeeds: [String: Feed<[Milestone]>] = [:]
    private var sessionFeeds: [String: Feed<[String: Int]>] = [:]
    private var projectFeedFeeds: [String: Feed<ProjectFeed?>] = [:]

    private func feed<V>(_ table: ReferenceWritableKeyPath<FakeProjectsStore, [String: Feed<V>]>, _ id: String) -> Feed<V> {
        lock.withLock {
            if let f = self[keyPath: table][id] { return f }
            let f = Feed<V>(); self[keyPath: table][id] = f; return f
        }
    }
    func project(_ id: String) -> Feed<Project?> { feed(\.projectFeeds, id) }
    func missions(_ id: String) -> Feed<[Mission]> { feed(\.missionFeeds, id) }
    func needsYou(_ id: String) -> Feed<[TrackerItem]> { feed(\.needsYouFeeds, id) }
    func openItems(_ id: String) -> Feed<[TrackerItem]> { feed(\.openItemFeeds, id) }
    func milestones(_ id: String) -> Feed<[Milestone]> { feed(\.milestoneFeeds, id) }
    func sessions(_ id: String) -> Feed<[String: Int]> { feed(\.sessionFeeds, id) }
    func projectFeed(_ id: String) -> Feed<ProjectFeed?> { feed(\.projectFeedFeeds, id) }

    func projectsStream() -> AsyncStream<[Project]> { projects.stream() }
    func projectStream(id: String) -> AsyncStream<Project?> { project(id).stream() }
    func missionsStream(projectID: String) -> AsyncStream<[Mission]> { missions(projectID).stream() }
    func unfiledOpenMissionsStream() -> AsyncStream<[Mission]> { unfiled.stream() }
    func needsYouItemsStream(projectID: String) -> AsyncStream<[TrackerItem]> { needsYou(projectID).stream() }
    func openItemsStream(projectID: String) -> AsyncStream<[TrackerItem]> { openItems(projectID).stream() }
    func recentMilestonesStream(projectID: String, limit: Int) -> AsyncStream<[Milestone]> { milestones(projectID).stream() }
    func projectSessionsByBoxStream(id: String) -> AsyncStream<[String: Int]> { sessions(id).stream() }
    func projectFeedStream(id: String) -> AsyncStream<ProjectFeed?> { projectFeed(id).stream() }
}

final class FakeProjectsSync: ProjectsSyncing, @unchecked Sendable {
    private let lock = NSLock()
    let supported = Feed<Bool>()
    var refreshCalls: Int { lock.withLock { _refreshCalls } }
    var projectOutcomes: [String: ProjectRefreshOutcome] {
        get { lock.withLock { _projectOutcomes } } set { lock.withLock { _projectOutcomes = newValue } }
    }
    var refreshedProjects: [String] { lock.withLock { _refreshedProjects } }
    var merged: [(String, String)] { lock.withLock { _merged } }
    var renamed: [(String, String)] { lock.withLock { _renamed } }
    var closed: [(String, String)] { lock.withLock { _closed } }
    var filed: [(String, String?)] { lock.withLock { _filed } }
    var failWrites: Error? { get { lock.withLock { _failWrites } } set { lock.withLock { _failWrites = newValue } } }
    private var _refreshCalls = 0
    private var _projectOutcomes: [String: ProjectRefreshOutcome] = [:]
    private var _refreshedProjects: [String] = []
    private var _merged: [(String, String)] = []
    private var _renamed: [(String, String)] = []
    private var _closed: [(String, String)] = []
    private var _filed: [(String, String?)] = []
    private var _failWrites: Error?
    private var _feedPages: [String: ProjectFeedSlice] = [:]
    private var _feedCalls: [(id: String, kind: ProjectFeedKind, before: String?)] = []
    private var _feedGate: CheckedContinuation<Void, Never>?
    private var _blockNextFeed = false
    /// `projectFeed` answers, keyed by the `before` cursor asked for.
    var feedPages: [String: ProjectFeedSlice] {
        get { lock.withLock { _feedPages } } set { lock.withLock { _feedPages = newValue } }
    }
    var feedCalls: [(id: String, kind: ProjectFeedKind, before: String?)] { lock.withLock { _feedCalls } }
    /// Holds the next `projectFeed` in the network until `releaseFeedGate()`.
    var blockNextFeed: Bool { get { lock.withLock { _blockNextFeed } } set { lock.withLock { _blockNextFeed = newValue } } }
    var isFeedGated: Bool { lock.withLock { _feedGate != nil } }
    func releaseFeedGate() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { _feedGate = nil }; return _feedGate }
        c?.resume()
    }

    init() { supported.send(true) }
    func refresh() async -> ProjectsRefreshOutcome { lock.withLock { _refreshCalls += 1 }; return .succeeded }
    private var _changeReads = 0
    private var _menuReads = 0
    /// Reads of only what changed, as against `refreshCalls`.
    var changeReads: Int { lock.withLock { _changeReads } }
    var menuReads: Int { lock.withLock { _menuReads } }
    func refreshChanges() async -> ProjectsRefreshOutcome { lock.withLock { _changeReads += 1 }; return .succeeded }
    func refreshForMenu() async { lock.withLock { _menuReads += 1 } }
    private var _unknownAsked: [String] = []
    var unknownAsked: [String] { lock.withLock { _unknownAsked } }
    func loadProjectIfUnknown(id: String) async { lock.withLock { _unknownAsked.append(id) } }
    func refreshProject(id: String) async -> ProjectRefreshOutcome {
        lock.withLock { _refreshedProjects.append(id) }
        return projectOutcomes[id] ?? .loaded(projectID: id)
    }
    func beginWatching(convoID: String) async {}
    func endWatching(convoID: String) async {}
    func mergeProject(id: String, into: String) async throws {
        if let e = failWrites { throw e }
        lock.withLock { _merged.append((id, into)) }
    }
    func renameProject(id: String, title: String) async throws {
        if let e = failWrites { throw e }
        lock.withLock { _renamed.append((id, title)) }
    }
    func closeProject(id: String, summary: String) async throws {
        if let e = failWrites { throw e }
        lock.withLock { _closed.append((id, summary)) }
    }
    func setMissionProject(missionID: String, project: String?) async throws -> Mission {
        if let e = failWrites { throw e }
        lock.withLock { _filed.append((missionID, project)) }
        return Mission(id: missionID, num: 1, title: "M", originConvoID: "c1", projectID: project)
    }
    func supportedStream() async -> AsyncStream<Bool> { supported.stream() }
    func projectFeed(id: String, kind: ProjectFeedKind, before: String?, limit: Int?) async throws -> ProjectFeedSlice {
        let gate = lock.withLock { () -> Bool in
            _feedCalls.append((id, kind, before))
            defer { _blockNextFeed = false }
            return _blockNextFeed
        }
        if gate {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { _feedGate = c } }
        }
        if let e = failWrites { throw e }
        guard let page = feedPages[before ?? ""] else { throw JournalAPIError.notFound }
        return page
    }
}

final class FakeMissionsSyncForProjects: MissionsSyncing, @unchecked Sendable {
    private let lock = NSLock()
    private var _refreshedMissions: [String] = []
    private var _refreshes = 0
    private var _changeReads = 0
    /// The missions that changed elsewhere (`deferredMissionsRead()`).
    let changed = Feed<Set<String>>()
    var refreshedMissions: [String] { lock.withLock { _refreshedMissions } }
    var refreshes: Int { lock.withLock { _refreshes } }
    var changeReads: Int { lock.withLock { _changeReads } }
    func deferredMissionsRead() async -> AsyncStream<Set<String>> { changed.stream() }
    func refresh() async -> MissionsRefreshOutcome { lock.withLock { _refreshes += 1 }; return .succeeded }
    func refreshChanges() async -> MissionsRefreshOutcome { lock.withLock { _changeReads += 1 }; return .succeeded }
    func refreshMission(id: String) async -> MissionsRefreshOutcome {
        lock.withLock { _refreshedMissions.append(id) }; return .succeeded
    }
    func closeMission(id: String, summary: String) async throws -> Mission {
        Mission(id: id, num: 1, state: .closed, title: "M", originConvoID: "c1")
    }
    func supportedStream() async -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
}

final class FakeDashboardStoreForProjects: MissionsDashboardStoreReading, @unchecked Sendable {
    let missions = Feed<[Mission]>()
    let needsYou = Feed<[String: [TrackerItem]]>()
    func missionsStream(state: MissionState?) -> AsyncStream<[Mission]> { missions.stream() }
    func allMissionConversationsStream() -> AsyncStream<[String: [MissionConversation]]> { AsyncStream { $0.yield([:]) } }
    func latestMilestonesStream() -> AsyncStream<[String: Milestone]> { AsyncStream { $0.yield([:]) } }
    func needsYouItemsByMissionStream() -> AsyncStream<[String: [TrackerItem]]> { needsYou.stream() }
    func latestSummaryTOCsStream() -> AsyncStream<[String: String]> { AsyncStream { $0.yield([:]) } }
    func sessionStatesStream() -> AsyncStream<[String: String]> { AsyncStream { $0.yield([:]) } }
}

final class FakeMissionPageStore: MissionsStoreReading, @unchecked Sendable {
    let mission = Feed<Mission?>()
    let milestones = Feed<[Milestone]>()
    let items = Feed<[TrackerItem]>()
    let conversations = Feed<[MissionConversation]>()
    let sessionStates = Feed<[String: String]>()
    let rooms = Feed<[MissionRoom]>()
    private let lock = NSLock()
    private var _taggedIDs: Set<String> = []
    private var _tagReads = 0
    var taggedIDs: Set<String> { lock.withLock { _taggedIDs } }
    /// How many times the page read tags — a rooms-stream emission that
    /// changes nothing on the page must not add one.
    var tagReads: Int { lock.withLock { _tagReads } }
    func missionsStream(state: MissionState?) -> AsyncStream<[Mission]> { AsyncStream { $0.yield([]) } }
    func missionStream(id: String) -> AsyncStream<Mission?> { mission.stream() }
    func milestonesStream(missionID: String) -> AsyncStream<[Milestone]> { milestones.stream() }
    func itemsStream(missionID: String) -> AsyncStream<[TrackerItem]> { items.stream() }
    func missionConversationsStream(missionID: String) -> AsyncStream<[MissionConversation]> { conversations.stream() }
    func sessionTag(convoID: String) -> SessionTagInputs? { nil }
    func sessionTags(convoIDs: Set<String>) -> [String: SessionTagInputs] {
        lock.withLock { _taggedIDs = convoIDs; _tagReads += 1 }
        return [:]
    }
    func sessionStatesStream() -> AsyncStream<[String: String]> { sessionStates.stream() }
    func roomsStream() -> AsyncStream<[MissionRoom]> { rooms.stream() }
}

@MainActor
func waitForProjects(timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool,
               file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { return XCTFail("timed out", file: file, line: line) }
        try? await Task.sleep(for: .milliseconds(10))
    }
}
