import Foundation
import MatronModels
import MatronJournal

/// The store reads the projects surfaces need, as a protocol so tests fake
/// the store. Conformance declared here because MatronJournal cannot import
/// this module.
public protocol ProjectsStoreReading: Sendable {
    func projectsStream() -> AsyncStream<[Project]>
    func projectStream(id: String) -> AsyncStream<Project?>
    func missionsStream(projectID: String) -> AsyncStream<[Mission]>
    func unfiledOpenMissionsStream() -> AsyncStream<[Mission]>
    func needsYouItemsStream(projectID: String) -> AsyncStream<[TrackerItem]>
    func openItemsStream(projectID: String) -> AsyncStream<[TrackerItem]>
    func recentMilestonesStream(projectID: String, limit: Int) -> AsyncStream<[Milestone]>
    func projectSessionsByBoxStream(id: String) -> AsyncStream<[String: Int]>
    func projectFeedStream(id: String) -> AsyncStream<ProjectFeed?>
}

extension JournalStore: ProjectsStoreReading {}

/// The refresh/write surface, mirroring `MissionsSyncing`.
public protocol ProjectsSyncing: Sendable {
    @discardableResult func refresh() async -> ProjectsRefreshOutcome
    /// Only the projects that changed since the last read of the list: for
    /// a screen that names projects but draws none of their counts.
    @discardableResult func refreshChanges() async -> ProjectsRefreshOutcome
    /// `refreshChanges()` for a menu, which is not worth the whole list.
    func refreshForMenu() async
    /// `refresh()`, only if the list is needed now: a screen draws it
    /// (`ListScreens`), or this device holds no projects.
    func refreshAtLaunch() async -> ProjectsRefreshOutcome
    /// Fetches the one project a page names when this device has not heard
    /// of it.
    func loadProjectIfUnknown(id: String) async
    @discardableResult func refreshProject(id: String) async -> ProjectRefreshOutcome
    func beginWatching(convoID: String) async
    func endWatching(convoID: String) async
    func mergeProject(id: String, into: String) async throws
    func renameProject(id: String, title: String) async throws
    func closeProject(id: String, summary: String) async throws
    @discardableResult func setMissionProject(missionID: String, project: String?) async throws -> Mission
    func supportedStream() async -> AsyncStream<Bool>
    func projectFeed(id: String, kind: ProjectFeedKind, before: String?, limit: Int?) async throws -> ProjectFeedSlice
}

public extension ProjectsSyncing {
    /// Test doubles.
    func refreshAtLaunch() async -> ProjectsRefreshOutcome { await refresh() }
    func loadProjectIfUnknown(id: String) async {}
    func refreshChanges() async -> ProjectsRefreshOutcome { await refresh() }
    func refreshForMenu() async {}
}

extension ProjectsSync: ProjectsSyncing {}
