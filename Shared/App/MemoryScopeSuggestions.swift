import MatronDesignSystem
import MatronModels
import MatronViewModels

extension MemoryEditorView.ScopeSuggestions {
    /// What the memory editor's scope picker offers by name: the user's
    /// boxes from the roster plus any box another memory names, and the
    /// repos other memories name plus the repos the boxes keep memories for.
    @MainActor init(memories: MemoriesViewModel, local: LocalMemoriesViewModel) {
        self.init(boxes: local.boxes.map(\.name) + memories.scopeNames(.box),
                  repos: memories.scopeNames(.repo) + local.groups.filter { !$0.isGlobal }.map(\.title))
    }
}
