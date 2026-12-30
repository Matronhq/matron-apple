import Foundation
import Observation
import MatronEvents
import MatronJournal
import MatronModels

/// Backs the Memories screen (spec 2026-09-27 memories, Apps): the user's
/// standing rules and facts, sorted by name, with save and delete.
///
/// Nothing is cached locally and nothing loads until the screen is shown:
/// `start()` is called by the screen, never by the shell, so a journal that
/// predates `/memories` answers its 404 on this screen alone (as
/// `isSupported == false`) and never puts an error anywhere else — the web
/// tracker's rule (matron-web PR #38).
///
/// Live: while started, every `memory` marker schedules one refetch after a
/// short delay. The journal appends one change to up to two conversations
/// (the writer's and the Coordinator's), so a burst costs a single
/// `GET /memories`.
@MainActor @Observable
public final class MemoriesViewModel {
    /// Sorted by name. `nil` until the first load lands (so an empty array
    /// really means "no memories", never "not loaded yet").
    public private(set) var memories: [Memory]?
    /// `false` once the journal has 404'd `GET /memories`; `nil` until the
    /// first answer; `true` once a load has succeeded.
    public private(set) var isSupported: Bool?
    public private(set) var isLoading = false
    /// The last load's failure. Loads never clear `memories` on failure, so
    /// with a list on screen this reads as "may be out of date".
    public private(set) var loadError: String?
    /// When the list on screen was fetched: now for a live answer, earlier
    /// for the copy kept from the last good one.
    public private(set) var loadedAt: Date?
    /// Set while the list on screen is older than the last attempt to
    /// refresh it (no connection): when it was fetched. The screen says
    /// "Showing what was loaded … ago" instead of an error.
    public var staleSince: Date? {
        loadError != nil && memories != nil ? loadedAt : nil
    }

    private let api: any MemoriesProviding
    private let markers: @Sendable () -> AsyncStream<MemoryMarkerEvent>
    private let refetchDelay: Duration
    private var markerTask: Task<Void, Never>?
    private var refetchTask: Task<Void, Never>?
    /// Bumped by every load: an older answer that lands after a newer load
    /// started must never overwrite it.
    private var loadGeneration = 0

    public init(api: any MemoriesProviding,
                markers: @escaping @Sendable () -> AsyncStream<MemoryMarkerEvent>,
                refetchDelay: Duration = .milliseconds(250)) {
        self.api = api; self.markers = markers; self.refetchDelay = refetchDelay
    }

    public var isStarted: Bool { markerTask != nil }

    /// The screen appeared: follow markers (once) and load.
    public func start() {
        if markerTask == nil {
            let stream = markers()
            markerTask = Task { [weak self] in
                for await _ in stream {
                    guard let self, !Task.isCancelled else { return }
                    self.scheduleRefetch()
                }
            }
        }
        Task { await load() }
    }

    /// The screen went away: stop following markers. The loaded list is
    /// kept, so coming back shows it at once while the reload runs.
    public func stop() {
        markerTask?.cancel(); markerTask = nil
        refetchTask?.cancel(); refetchTask = nil
    }

    private func scheduleRefetch() {
        guard refetchTask == nil else { return }
        let delay = refetchDelay
        refetchTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.refetchTask = nil
            await self.load()
        }
    }

    public func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        // Nothing on screen yet: show the copy from the last good load
        // while this one runs (and instead of it, with no connection).
        if memories == nil, let kept = await api.lastGoodMemories() {
            guard generation == loadGeneration else { return }
            if memories == nil {
                memories = Self.sorted(kept.value)
                loadedAt = kept.savedAt
                if isSupported == nil { isSupported = true }
            }
        }
        do {
            let fetched = try await api.listMemories()
            guard generation == loadGeneration else { return }
            memories = Self.sorted(fetched)
            loadedAt = Date()
            isSupported = true
            loadError = nil
        } catch MemoriesError.unsupported {
            guard generation == loadGeneration else { return }
            isSupported = false
            loadError = nil
        } catch {
            guard generation == loadGeneration else { return }
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    /// The journal's order (`ORDER BY name`); names are ASCII, so a plain
    /// comparison agrees with SQLite's binary collation.
    static func sorted(_ memories: [Memory]) -> [Memory] {
        memories.sorted { $0.name < $1.name }
    }

    public func memory(named name: String) -> Memory? {
        memories?.first { $0.name == name }
    }

    /// The repo and box names other memories' scopes already use, sorted:
    /// the editor offers them so the same repo isn't spelt two ways.
    public func scopeNames(_ kind: MemoryScope.Kind) -> [String] {
        let names = (memories ?? []).flatMap { MemoryScope.parts($0.scope) }
            .compactMap { MemoryScope.kindAndName($0) }.filter { $0.kind == kind }.map(\.name)
        var seen = Set<String>()
        return names.sorted { $0.lowercased() < $1.lowercased() }.filter { seen.insert($0.lowercased()).inserted }
    }

    static let notLoadedError = "Memories haven't loaded yet, so this name can't be checked. Try again in a moment."

    /// Why this form can't be saved, or `nil`. The journal's own rules
    /// (`MemoryRules.formError`), plus one of the app's: a NEW memory must
    /// not take a name that is already in the list — `PUT` is an upsert,
    /// so it would silently replace that memory (an agent's, say). With no
    /// list loaded there is nothing to check against, so a new memory is
    /// refused rather than let through (Bugbot, PR #249).
    public func formError(isNew: Bool, name: String, description: String, body: String,
                          scope: String = MemoryScope.global) -> String? {
        if let problem = MemoryRules.formError(name: name, description: description, body: body, scope: scope) {
            return problem
        }
        if isNew, memories == nil {
            // An older journal has no list to load, ever: say so rather than
            // "try again" (Bugbot, PR #249).
            return isSupported == false ? MemoriesError.unsupported.localizedDescription : Self.notLoadedError
        }
        if isNew, memory(named: name) != nil {
            return "A memory named \"\(name)\" already exists. Open it from the list to change it."
        }
        return nil
    }

    /// Validates, then `PUT`s the whole memory. `nil` on success, otherwise
    /// the message to show. The saved memory goes into the list at once (so
    /// an editor that looks it up by name finds it even if the reload that
    /// follows fails), then the list is reloaded so the journal's copy —
    /// and any concurrent agent edit — wins.
    /// `scope` is sent only when it differs from `openedScope`, the scope
    /// the editor opened with (`nil`: a new memory, so `global`, the
    /// journal's default). Comparing with the opened scope rather than the
    /// live list means an edit that leaves the picker alone never rewrites
    /// a scope an agent set while the editor was open.
    public func save(isNew: Bool, name: String, type: MemoryType, scope: String = MemoryScope.global,
                     openedScope: String? = nil, description: String, body: String) async -> String? {
        // A new memory needs the list to check its name against: if the
        // first load hasn't landed (or failed), try once more before refusing.
        if isNew, memories == nil { await load() }
        if let problem = formError(isNew: isNew, name: name, description: description, body: body, scope: scope) {
            return problem
        }
        let unchanged = openedScope ?? MemoryScope.global
        do {
            let saved = try await api.saveMemory(name: name, description: MemoryRules.normalizedDescription(description),
                                                 body: body, type: type, scope: scope == unchanged ? nil : scope)
            memories = Self.sorted((memories ?? []).filter { $0.name != saved.name } + [saved])
        } catch {
            return error.localizedDescription
        }
        await load()
        return nil
    }

    /// `nil` on success, otherwise the message to show. A memory already
    /// gone (deleted on another device) counts as deleted.
    public func delete(name: String) async -> String? {
        do {
            try await api.deleteMemory(name: name)
        } catch MemoriesError.notFound {
            // Already gone: fall through and drop it here too.
        } catch {
            return error.localizedDescription
        }
        memories = memories?.filter { $0.name != name }
        await load()
        return nil
    }
}
