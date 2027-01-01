import XCTest
import MatronModels
import MatronJournal
@testable import MatronViewModels

/// Where a tapped `matron://mission/<n>` / `matron://project/<n>` resolves.
/// As with item links, the miss path matters as much as the hit: exactly
/// one refresh, and a failed refresh is reported as a failure rather than
/// as "isn't on this device".
final class PageLinkResolverTests: XCTestCase {

    /// The pages on this "device", and what a refresh does to them.
    private final class Fake: @unchecked Sendable {
        var pages: [MatronPageLink: MatronPageTarget]
        var throwsOnRead = false
        var failure: MissionsRefreshFailure?
        var onRefresh: () -> Void = {}
        private(set) var refreshed: [MatronPageLink] = []

        init(_ pages: [MatronPageLink: MatronPageTarget] = [:]) { self.pages = pages }

        var resolver: PageLinkResolver {
            PageLinkResolver(
                lookup: { link in
                    if self.throwsOnRead { throw JournalAPIError.transport("store") }
                    return self.pages[link]
                },
                refresh: { link in
                    self.refreshed.append(link)
                    self.onRefresh()
                    return self.failure
                })
        }
    }

    func test_localHit_opensWithoutRefreshing() async {
        let fake = Fake([.mission(61): .mission(id: "ms_1"), .project(12): .project(id: "pj_1")])

        guard case .open(let mission) = await fake.resolver.resolve(.mission(61)),
              case .open(let project) = await fake.resolver.resolve(.project(12))
        else { return XCTFail("expected both to open") }
        XCTAssertEqual(mission, .mission(id: "ms_1"))
        XCTAssertEqual(project, .project(id: "pj_1"))
        XCTAssertTrue(fake.refreshed.isEmpty, "a local hit must not fetch anything")
    }

    func test_miss_refreshesOnceAndOpensWhatArrived() async {
        let fake = Fake()
        fake.onRefresh = { fake.pages[.mission(61)] = .mission(id: "ms_1") }

        guard case .open(let target) = await fake.resolver.resolve(.mission(61))
        else { return XCTFail("expected .open after the refresh") }
        XCTAssertEqual(target, .mission(id: "ms_1"))
        XCTAssertEqual(fake.refreshed, [.mission(61)])
    }

    func test_missAfterRefresh_isNotSynced() async {
        let fake = Fake()
        let resolution = await fake.resolver.resolve(.project(12))

        guard case .notSynced = resolution else { return XCTFail("expected .notSynced, got \(resolution)") }
        XCTAssertEqual(fake.refreshed, [.project(12)], "exactly one refresh")
        XCTAssertEqual(resolution.alertMessage(for: .project(12)), "Project #12 isn't on this device yet.")
    }

    func test_failedRefresh_isReportedAsAFailure() async {
        let fake = Fake()
        fake.failure = MissionsRefreshFailure(message: "offline")
        let resolution = await fake.resolver.resolve(.mission(61))

        guard case .failed = resolution else { return XCTFail("expected .failed, got \(resolution)") }
        XCTAssertEqual(resolution.alertMessage(for: .mission(61)), "Couldn't open mission #61 — offline")
    }

    /// A refresh that failed part-way may still have landed the page.
    func test_failedRefresh_stillOpensAPageThatArrived() async {
        let fake = Fake()
        fake.failure = MissionsRefreshFailure(message: "offline")
        fake.onRefresh = { fake.pages[.mission(61)] = .mission(id: "ms_1") }

        guard case .open = await fake.resolver.resolve(.mission(61)) else { return XCTFail("expected .open") }
    }

    func test_throwingStore_isAFailureWithoutARefresh() async {
        let fake = Fake()
        fake.throwsOnRead = true
        let resolution = await fake.resolver.resolve(.mission(61))

        guard case .failed = resolution else { return XCTFail("expected .failed, got \(resolution)") }
        XCTAssertTrue(fake.refreshed.isEmpty)
    }

    func test_anOpenResolutionHasNothingToSay() {
        XCTAssertNil(PageLinkResolver.Resolution.open(.mission(id: "ms_1")).alertMessage(for: .mission(61)))
    }

    /// The real wiring: a link to a page made on another device reads what
    /// changed since the last list, not every mission or project there is.
    func test_miss_readsOnlyWhatChanged() async throws {
        let store = try JournalStore(databaseURL: nil, ownSender: "user:alice")
        let api = ListsAPI()
        let missions = MissionsSync(api: api, store: store, markers: { AsyncStream { $0.finish() } },
                                    connectionStates: { AsyncStream { $0.finish() } }, listScreens: ListScreens())
        let projects = ProjectsSync(api: api, store: store, markers: { AsyncStream { $0.finish() } },
                                    connectionStates: { AsyncStream { $0.finish() } }, listScreens: ListScreens())
        api.missions = [Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 100))]
        api.projects = [Project(id: "pj_1", num: 12, title: "P", updatedAt: Date(timeIntervalSince1970: 100))]
        await missions.refresh()
        await projects.refresh()
        api.missions.append(Mission(id: "ms_2", num: 62, title: "M", originConvoID: "c1", updatedAt: Date(timeIntervalSince1970: 200)))
        api.projects.append(Project(id: "pj_2", num: 13, title: "P", updatedAt: Date(timeIntervalSince1970: 200)))

        let resolver = PageLinkResolver(store: store, missions: missions, projects: projects)
        guard case .open(.mission(id: "ms_2")) = await resolver.resolve(.mission(62)),
              case .open(.project(id: "pj_2")) = await resolver.resolve(.project(13))
        else { return XCTFail("expected both to open") }
        XCTAssertEqual(api.asked, ["missions", "projects", "missions since 99", "projects since 99"])
    }
}

/// A journal's two lists, and what they were asked for.
private final class ListsAPI: MissionsProviding, ProjectsProviding, @unchecked Sendable {
    var missions: [Mission] = []
    var projects: [Project] = []
    private(set) var asked: [String] = []

    private func note(_ list: String, _ since: Date?) {
        asked.append(since.map { "\(list) since \(Int($0.timeIntervalSince1970))" } ?? list)
    }
    func listMissions(_ query: MissionsListQuery) async throws -> MissionsListDecode {
        note("missions", query.since)
        return MissionsListDecode(missions: missions.filter { $0.updatedAt >= query.since ?? .distantPast }, droppedIDs: [])
    }
    func listProjects(since: Date?) async throws -> ProjectsListDecode {
        note("projects", since)
        return ProjectsListDecode(projects: projects.filter { $0.updatedAt >= since ?? .distantPast }, droppedIDs: [],
                                  isPartial: since != nil)
    }
    func mission(id: String) async throws -> MissionDetail { throw JournalAPIError.notFound }
    func milestones(convoID: String) async throws -> [Milestone] { [] }
    func closeMission(id: String, summary: String) async throws -> Mission { throw JournalAPIError.notFound }
    func project(id: String) async throws -> ProjectDetail { throw JournalAPIError.notFound }
    func mergeProject(id: String, into: String) async throws {}
    func renameProject(id: String, title: String) async throws {}
    func closeProject(id: String, summary: String) async throws {}
    func setMissionProject(missionID: String, project: String?) async throws -> Mission { throw JournalAPIError.notFound }
    func conversationMissions(convoID: String) async throws -> [ConversationMissionLink] { [] }
    func projectFeed(id: String, kind: ProjectFeedKind, before: String?, limit: Int?) async throws -> ProjectFeedSlice {
        throw JournalAPIError.notFound
    }
}
