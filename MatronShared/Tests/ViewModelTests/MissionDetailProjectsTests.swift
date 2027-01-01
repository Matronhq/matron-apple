import XCTest
import MatronModels
import MatronJournal
@testable import MatronViewModels

@MainActor
final class MissionDetailProjectsTests: XCTestCase {
    private func make() -> (MissionDetailViewModel, FakeMissionPageStore, FakeProjectsStore, FakeProjectsSync) {
        let store = FakeMissionPageStore(), projectsStore = FakeProjectsStore(), projects = FakeProjectsSync()
        let vm = MissionDetailViewModel(missionID: "ms_1", store: store, sync: FakeMissionsSyncForProjects(),
                                        projectsStore: projectsStore, projects: projects)
        return (vm, store, projectsStore, projects)
    }

    /// The project list is not downloaded for a mission page, so the page
    /// has its own project fetched when this device has not heard of it.
    func testTheMissionsProjectIsAskedForOncePerProject() async {
        let (vm, store, _, projects) = make()
        vm.start()
        let filed = Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", projectID: "pj_1")
        store.mission.send(filed)
        await waitForProjects { projects.unknownAsked == ["pj_1"] }
        store.mission.send(Mission(id: "ms_1", num: 61, title: "Renamed", originConvoID: "c1", projectID: "pj_1"))
        await waitForProjects { vm.mission?.title == "Renamed" }
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", projectID: "pj_2"))
        await waitForProjects { projects.unknownAsked == ["pj_1", "pj_2"] }
        XCTAssertEqual(projects.unknownAsked, ["pj_1", "pj_2"])
        vm.stop()
    }

    /// "Move to project…" offers a project made on another device.
    func testOpeningAMissionReadsTheProjectsThatChangedForItsMenu() async {
        let (vm, _, _, projects) = make()
        vm.start()
        await waitForProjects { projects.menuReads == 1 }
        XCTAssertEqual(projects.menuReads, 1)
        XCTAssertEqual([projects.refreshCalls, projects.changeReads], [0, 0])
        vm.stop()
    }

    func testProjectAndMoveTargetsFollowTheStreams() async {
        let (vm, store, projectsStore, _) = make()
        vm.start()
        projectsStore.projects.send([Project(id: "pj_1", num: 1, title: "Docs"),
                                     Project(id: "pj_x", num: 2, state: .closed, title: "Old")])
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", projectID: "pj_1"))
        await waitForProjects { vm.project?.id == "pj_1" }
        XCTAssertEqual(vm.moveTargets.map(\.id), ["pj_1"], "closed projects are not targets")
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1", projectID: nil))
        await waitForProjects { vm.project == nil }
        vm.stop()
    }

    func testConversationGroupsFollowTheMissionState() async {
        let (vm, store, _, _) = make()
        vm.start()
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1"))
        store.conversations.send([MissionConversation(id: "c1", title: "S", box: nil, state: "running")])
        await waitForProjects { vm.conversationGroups.onItNow.count == 1 }
        store.mission.send(Mission(id: "ms_1", num: 61, state: .closed, title: "M", originConvoID: "c1"))
        await waitForProjects { vm.conversationGroups.earlier.count == 1 && vm.conversationGroups.onItNow.isEmpty }
        XCTAssertTrue(store.taggedIDs.contains("c1"), "conversation rows get their A:bc tags too")
        vm.stop()
    }

    /// Review I3: a session that finishes its turn stops being "running"
    /// on the mission page as soon as the store's session state flips, not
    /// at the next detail refetch — and On it now re-sorts.
    func testConversationGroupsFollowLiveSessionState() async {
        let (vm, store, _, _) = make()
        vm.start()
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1"))
        store.conversations.send([
            MissionConversation(id: "c1", title: "A", box: nil, state: "running"),
            MissionConversation(id: "c2", title: "B", box: nil, state: "done"),
        ])
        await waitForProjects { vm.conversationGroups.onItNow.map(\.id) == ["c1", "c2"] }
        XCTAssertEqual(vm.conversationGroups.onItNow.first?.state, .running)
        store.sessionStates.send(["c1": "done", "c2": "running"])
        await waitForProjects { vm.conversationGroups.onItNow.map(\.id) == ["c2", "c1"] }
        XCTAssertEqual(vm.conversationGroups.onItNow.map(\.state), [.running, .done])
        vm.stop()
    }

    /// A room joins the page's Rooms group once one of its participants is
    /// on the mission, and its participants' tags are read for the row.
    func testRoomsFollowTheRoomsStreamAndTagTheirParticipants() async {
        let (vm, store, _, _) = make()
        vm.start()
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1"))
        store.rooms.send([MissionRoom(id: "r1", title: "Room", sessionState: "waiting", lastActivity: nil,
                                      participantConvoIDs: ["c1", "c9"])])
        store.conversations.send([MissionConversation(id: "c1", title: "S", box: nil, state: "running")])
        await waitForProjects { vm.conversationGroups.rooms.map(\.id) == ["r1"] }
        await waitForProjects { store.taggedIDs.isSuperset(of: ["c1", "c9"]) }
        store.conversations.send([MissionConversation(id: "c1", title: "S", box: nil, state: "running",
                                                      endedAt: Date(timeIntervalSince1970: 1))])
        await waitForProjects { vm.conversationGroups.rooms.isEmpty }
        vm.stop()
    }

    /// Review I2: the rooms stream re-emits on every message in ANY room.
    /// An emission where only an unrelated room's activity moved leaves the
    /// page's rooms as they were and reads no tags.
    func testAnUnrelatedRoomsMessageChangesNothingOnThePage() async {
        let (vm, store, _, _) = make()
        vm.start()
        store.mission.send(Mission(id: "ms_1", num: 61, title: "M", originConvoID: "c1"))
        store.conversations.send([MissionConversation(id: "c1", title: "S", box: nil, state: "running")])
        let ours = MissionRoom(id: "r1", title: "Ours", sessionState: "waiting", lastActivity: nil,
                               participantConvoIDs: ["c1", "c9"])
        func other(_ t: TimeInterval) -> MissionRoom {
            MissionRoom(id: "r-other", title: "Elsewhere", sessionState: "waiting",
                        lastActivity: Date(timeIntervalSince1970: t), participantConvoIDs: ["c-x"])
        }
        store.rooms.send([ours, other(1)])
        await waitForProjects { vm.conversationGroups.rooms.map(\.id) == ["r1"] && store.taggedIDs.contains("c9") }
        let groups = vm.conversationGroups, reads = store.tagReads
        store.rooms.send([ours, other(2)])
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(vm.conversationGroups, groups, "an unrelated room's activity leaves the page's rooms alone")
        // A later emission that DOES touch this page (same participants)
        // proves the unrelated one was handled first — streams are ordered.
        let renamed = MissionRoom(id: "r1", title: "Ours, renamed", sessionState: "waiting", lastActivity: nil,
                                  participantConvoIDs: ["c1", "c9"])
        store.rooms.send([renamed, other(3)])
        await waitForProjects { vm.conversationGroups.rooms.first?.room.title == "Ours, renamed" }
        XCTAssertEqual(store.tagReads, reads, "no tag re-read while this page's room participants are unchanged")
        vm.stop()
    }

    func testMoveToProjectFilesThroughTheSync() async {
        let (vm, _, projectsStore, projects) = make()
        vm.start()
        projectsStore.projects.send([Project(id: "pj_2", num: 2, title: "Docs")])
        await waitForProjects { vm.moveTargets.map(\.id) == ["pj_2"] }
        XCTAssertTrue(vm.canMove)
        await vm.moveToProject("pj_2")
        XCTAssertEqual(projects.filed.first?.0, "ms_1"); XCTAssertEqual(projects.filed.first?.1, "pj_2")
        projects.failWrites = JournalAPIError.forbidden
        await vm.moveToProject(nil)
        XCTAssertNotNil(vm.error)
        vm.stop()
    }

    /// pr3-review M2: a journal that answered 404 for `/projects` offers no
    /// "Move to project…"; unknown support keeps today's behaviour, and a
    /// journal that starts answering brings it back.
    func testCanMoveFollowsProjectsSupport() async {
        let (vm, _, _, projects) = make()
        XCTAssertNil(vm.projectsSupported)
        XCTAssertTrue(vm.canMove, "unknown support keeps the control")
        vm.start()
        await waitForProjects { vm.projectsSupported == true }
        XCTAssertTrue(vm.canMove)
        projects.supported.send(false)
        await waitForProjects { vm.projectsSupported == false }
        XCTAssertFalse(vm.canMove, "an old journal has no projects to move into")
        projects.supported.send(true)
        await waitForProjects { vm.projectsSupported == true }
        XCTAssertTrue(vm.canMove)
        vm.stop()
    }

    func testMoveToProjectRefusesAClosedTarget() async {
        let (vm, _, projectsStore, projects) = make()
        vm.start()
        projectsStore.projects.send([Project(id: "pj_1", num: 1, title: "Docs"),
                                     Project(id: "pj_x", num: 2, state: .closed, title: "Old")])
        await waitForProjects { vm.moveTargets.map(\.id) == ["pj_1"] }
        await vm.moveToProject("pj_x")
        XCTAssertTrue(projects.filed.isEmpty, "a closed project is never a valid move target")
        vm.stop()
    }

    func testMoveToProjectRefusesAnUnknownTarget() async {
        let (vm, _, projectsStore, projects) = make()
        vm.start()
        projectsStore.projects.send([Project(id: "pj_1", num: 1, title: "Docs")])
        await waitForProjects { vm.moveTargets.map(\.id) == ["pj_1"] }
        await vm.moveToProject("pj_unheard_of")
        XCTAssertTrue(projects.filed.isEmpty, "a project this device has never cached is never a valid move target")
        vm.stop()
    }

    func testMoveToProjectAllowsUnfiling() async {
        let (vm, _, _, projects) = make()
        await vm.moveToProject(nil)
        XCTAssertEqual(projects.filed.first?.0, "ms_1")
        XCTAssertNil(projects.filed.first?.1, "nil always unfiles, whatever allProjects holds")
    }
}
