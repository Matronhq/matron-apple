import XCTest
import SwiftUI
import MatronModels
@testable import MatronDesignSystem

/// The Memories list and editor (spec 2026-09-27 memories; wording from
/// matron-web PR #38).
final class MemoriesSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_560_000)

    private var memories: [Memory] {
        [
            Memory(id: "me_1", name: "avoid-atlas-and-birch", type: .feedback,
                   description: "Start sessions on atlas or birch only as a last resort.",
                   body: "**Why:** they run long benchmarks.\n**How to apply:** pick another box first.",
                   createdBy: .agent, updatedBy: .agent,
                   createdAt: now.addingTimeInterval(-3 * 86_400), updatedAt: now.addingTimeInterval(-2 * 3_600)),
            Memory(id: "me_2", name: "busy-boxes-take-short-tasks", type: .user, scope: "coordinator,box:box-a",
                   description: "A box at its session limit can still take short review tasks.",
                   createdBy: .user, updatedBy: .user,
                   createdAt: now.addingTimeInterval(-5 * 60), updatedAt: now.addingTimeInterval(-5 * 60)),
        ]
    }

    // MARK: Pure logic

    func testRowMetaLines() {
        XCTAssertEqual(MemoryRowView.updatedLine(memories[0], now: now), "Updated 2 hours ago by an agent")
        XCTAssertEqual(MemoryRowView.updatedLine(memories[1], now: now), "Updated 5 minutes ago by you")
        XCTAssertEqual(MemoryRowView.historyLine(memories[0], now: now),
                       "Saved 3 days ago by an agent, updated 2 hours ago by an agent")
        XCTAssertEqual(MemoryRowView.relative(now.addingTimeInterval(-10), now: now), "just now")
    }

    func testEmptyStateWording() {
        XCTAssertEqual(MemoriesListView.emptyTitle, "No memories yet")
        XCTAssertEqual(MemoriesListView.emptyHint,
                       "Tell an agent a rule about how you want work done and it saves one here, or add one yourself.")
    }

    func testEditorDraftStartsFromTheMemoryOrBlankWithTheDefaultType() {
        XCTAssertEqual(MemoryEditorView.Draft(memory: memories[1]),
                       MemoryEditorView.Draft(name: "busy-boxes-take-short-tasks", type: .user,
                                              scope: "coordinator,box:box-a",
                                              description: "A box at its session limit can still take short review tasks.",
                                              body: "", openedScope: "coordinator,box:box-a"))
        XCTAssertNil(MemoryEditorView.Draft().openedScope)
        XCTAssertEqual(MemoryEditorView.Draft().type, .feedback)
        XCTAssertEqual(MemoryEditorView.Draft().scope, "global")
    }

    func testEditorScopeFromThePicker() {
        XCTAssertEqual(MemoryEditorView.scope(someSessions: false, places: ["coordinator"]), "global")
        XCTAssertEqual(MemoryEditorView.scope(someSessions: true, places: ["coordinator", "repo:web-app"]),
                       "coordinator,repo:web-app")
        XCTAssertNil(MemoryEditorView.scope(someSessions: true, places: []))
    }

    func testScopeSuggestionsAreSortedListedOnceAndValid() {
        let suggestions = MemoryEditorView.ScopeSuggestions(boxes: ["box-b", "Box-A", "box-a", "bad name"],
                                                            repos: ["web-app", "infra"])
        XCTAssertEqual(suggestions.boxes, ["Box-A", "box-b"])
        XCTAssertEqual(suggestions.repos, ["infra", "web-app"])
    }

    // MARK: Snapshots

    func testRow() {
        assertVariants(of: MemoryRowView(memory: memories[0], now: now).frame(width: 380).padding(), named: "memory-row")
    }

    func testList() {
        let model = MemoriesListView.Model(memories: memories, isSupported: true, isLoading: false)
        assertVariants(of: MemoriesListView(model: model, onSelect: { _ in }, onNew: {}, onRefresh: {}, now: now)
            .frame(width: 380, height: 360), named: "memories-list")
    }

    func testListEmpty() {
        let model = MemoriesListView.Model(memories: [], isSupported: true, isLoading: false)
        assertVariants(of: MemoriesListView(model: model, onSelect: { _ in }, onNew: {}, onRefresh: {}, now: now)
            .frame(width: 380, height: 320), named: "memories-empty")
    }

    func testListUnsupported() {
        let model = MemoriesListView.Model(memories: nil, isSupported: false, isLoading: false)
        assertVariants(of: MemoriesListView(model: model, onSelect: { _ in }, onNew: {}, onRefresh: {}, now: now)
            .frame(width: 380, height: 280), named: "memories-unsupported")
    }

    func testListStaleAfterAFailedRefresh() {
        let model = MemoriesListView.Model(memories: memories, isSupported: true, isLoading: false, loadError: "offline")
        assertVariants(of: MemoriesListView(model: model, onSelect: { _ in }, onNew: {}, onRefresh: {}, now: now)
            .frame(width: 380, height: 360), named: "memories-stale")
    }

    func testEditorForAnExistingMemory() {
        assertVariants(of: MemoryEditorView(memory: memories[0], onSave: { _ in nil }, onDelete: { nil }, now: now)
            .frame(width: 420, height: 720), named: "memory-editor")
    }

    func testEditorForAMemoryForSomeSessions() {
        assertVariants(of: MemoryEditorView(memory: memories[1], onSave: { _ in nil }, onDelete: { nil }, now: now,
                                            suggestions: .init(boxes: ["box-a", "box-b"], repos: ["web-app"]))
            .frame(width: 420, height: 820), named: "memory-editor-some-sessions")
    }

    func testEditorForANewMemory() {
        assertVariants(of: MemoryEditorView(memory: nil, onSave: { _ in nil }, onDelete: { nil }, now: now)
            .frame(width: 420, height: 720), named: "memory-editor-new")
    }

    // MARK: On your boxes

    private var boxesSection: LocalMemoriesSection {
        func ref(_ path: String) -> LocalMemoryRef { LocalMemoryRef(boxID: 1, path: path) }
        return LocalMemoriesSection(
            groups: [
                .init(id: "acme-app", title: "acme-app", path: "~/acme-app", countLine: "128 on 3 boxes",
                      isExpanded: true,
                      chips: [.init(boxID: 1, name: "alder", count: 46, isSelected: true),
                              .init(boxID: 2, name: "aspen", count: 38, isSelected: false),
                              .init(boxID: 3, name: "slate", count: 44, isSelected: false)],
                      rows: [
                        .init(ref: ref("/c"), title: "CLAUDE.md", summary: "Repo instructions · 30 KB"),
                        .init(ref: ref("/a"), title: "Lint needs the box to itself",
                              summary: "dies silently next to the test runner; rerun alone", isSelected: true),
                        .init(ref: ref("/b"), title: "Release notes: one line per PR",
                              summary: "one release-notes line in every pull request", overlap: "release-notes-in-every-pr"),
                      ],
                      hiddenCount: 43, selectedBoxName: "alder"),
                .init(id: "matron-bridge", title: "matron-bridge", path: "~/matron-bridge", countLine: "9 on 3 boxes",
                      isExpanded: false, chips: [], rows: []),
                .init(id: LocalMemoryRepoGroup.globalID, title: "Global CLAUDE.md", path: "~/.claude/CLAUDE.md",
                      countLine: "3 boxes", isExpanded: false, chips: [], rows: []),
            ],
            hasLoaded: true, isLoading: true, loadingBoxes: ["cove"], asleepBoxes: ["box-a", "reef"],
            outdatedBoxes: ["juno"])
    }

    private let noActions = LocalMemoriesSectionRows.Actions(toggleGroup: { _ in }, selectBox: { _, _ in },
                                                             showAll: { _ in }, open: { _ in })

    func testListWithTheBoxesSection() {
        let model = MemoriesListView.Model(memories: memories, isSupported: true, isLoading: false)
        assertVariants(of: MemoriesListView(model: model, onSelect: { _ in }, onNew: {}, onRefresh: {}, now: now,
                                            local: boxesSection, localActions: noActions)
            .frame(width: 380, height: 760), named: "memories-list-boxes")
    }

    /// An older journal must not hide the boxes' own memories.
    func testListWithTheBoxesSectionOnAnUnsupportedJournal() {
        let model = MemoriesListView.Model(memories: nil, isSupported: false, isLoading: false)
        assertVariants(of: MemoriesListView(model: model, onSelect: { _ in }, onNew: {}, onRefresh: {}, now: now,
                                            local: boxesSection, localActions: noActions)
            .frame(width: 380, height: 620), named: "memories-list-boxes-unsupported")
    }

    func testLocalMemoryDetail() {
        let detail = LocalMemoryDetail(
            boxName: "alder", title: "Release notes: one line per PR", repoTitle: "acme-app",
            shortPath: "~/.claude/projects/-home-alice-acme-app/memory/release-notes-one-line.md",
            type: "project", modifiedAt: Date(timeIntervalSince1970: 1_790_500_000), isMemory: true,
            overlap: "release-notes-in-every-pr",
            text: .loaded("---\nname: release-notes-one-line\ndescription: one release-notes line per PR\n---\n\nEvery pull request carries **one** short release-notes line.\n\n**Why:** the changelog is built from them.\n\n**How to apply:** add the line to the PR description."))
        assertVariants(of: LocalMemoryDetailView(model: detail, onRetry: {}, onOpenJournalMemory: { _ in })
            .frame(width: 460, height: 520), named: "local-memory-detail")
    }

    func testLocalMemoryDetailFailed() {
        let detail = LocalMemoryDetail(boxName: "alder", title: "CLAUDE.md", repoTitle: "acme-app",
                                       shortPath: "~/acme-app/CLAUDE.md", isMemory: false,
                                       text: .failed("The box is asleep or offline."))
        assertVariants(of: LocalMemoryDetailView(model: detail, onRetry: {})
            .frame(width: 460, height: 300), named: "local-memory-detail-failed")
    }

    func testLocalMemoryDetailLogic() {
        XCTAssertEqual(LocalMemoryDetailView.withoutFrontmatter("---\nname: x\n---\n\nBody\n---\nmore"), "Body\n---\nmore")
        XCTAssertEqual(LocalMemoryDetailView.withoutFrontmatter("# Title\n---\nrest"), "# Title\n---\nrest",
                       "a rule further down is not frontmatter")
        XCTAssertEqual(LocalMemoryDetailView.withoutFrontmatter("---\nname: x\nnever closed"), "---\nname: x\nnever closed")
        XCTAssertEqual(LocalMemoryDetailView.withoutFrontmatter("---\nname: x\n---\n"), "---\nname: x\n---\n",
                       "a file that is only frontmatter still shows something")
        XCTAssertEqual(LocalMemoriesSection.sizeText(590), "590 B")
        XCTAssertEqual(LocalMemoriesSection.sizeText(1203), "1.2 KB")
        XCTAssertEqual(LocalMemoriesSection.sizeText(30878), "30 KB")
        XCTAssertEqual(LocalMemoriesSectionRows.waitingLine(["cove", "juno"]), "Waiting for cove, juno…")
        let file = LocalMemoryDetail(boxName: "alder", title: "CLAUDE.md", repoTitle: "", shortPath: "/srv/app/CLAUDE.md",
                                     isMemory: false, text: .loading)
        XCTAssertEqual(LocalMemoryDetailView.metaLine(file), "/srv/app/CLAUDE.md")
    }
}
