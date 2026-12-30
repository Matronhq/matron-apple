import SwiftUI
import MatronModels

public struct ItemsListView: View {
    /// A local "create" outbox row not yet confirmed by the server (fix
    /// wave, item C) — see `ItemsPanelViewModel.PendingItem`, which this
    /// mirrors; hosts build one per `PendingItem`.
    public struct PendingRow: Equatable, Identifiable {
        public let id: String
        public let kind: ItemKind
        public let title: String
        public let isFailed: Bool
        public let error: String?
        /// Tried and not sent yet (no connection, most often): it waits,
        /// and is sent when it can be. Not a failure.
        public let isWaiting: Bool
        /// Why the journal refused this create, when it did. A refused row
        /// is kept until the user retries or discards it.
        public let refusal: String?
        public init(id: String, kind: ItemKind, title: String, isFailed: Bool, error: String?,
                    isWaiting: Bool = false, refusal: String? = nil) {
            self.id = id; self.kind = kind; self.title = title; self.isFailed = isFailed; self.error = error
            self.isWaiting = isWaiting; self.refusal = refusal
        }

        /// The line under the title.
        public var caption: String {
            if let refusal { return "Not created. \(refusal)" }
            if isFailed { return "Failed — will retry" }
            return isWaiting ? "Waiting to send…" : "Sending…"
        }
        /// Whether `caption` reports a failure (drawn red).
        public var captionIsAlert: Bool { refusal != nil || isFailed }
        /// The caption as VoiceOver reads it after the title.
        public var spokenCaption: String {
            if let refusal { return "not created. \(refusal)" }
            if isFailed { return "failed, will retry" }
            return isWaiting ? "waiting to send" : "sending"
        }
    }

    public struct Model: Equatable {
        public var needsYou: [TrackerItem]
        public var tasks: [TrackerItem]
        public var decisions: [TrackerItem]
        public var done: [TrackerItem]
        public var originTitles: [String: String]
        public var isSupported: Bool
        public var isRefreshing: Bool
        /// Defaulted (fix wave, item C) so existing call sites keep
        /// compiling without adopting pending creates immediately.
        public var pending: [PendingRow]
        public init(needsYou: [TrackerItem], tasks: [TrackerItem], decisions: [TrackerItem], done: [TrackerItem],
                    originTitles: [String: String], isSupported: Bool, isRefreshing: Bool, pending: [PendingRow] = []) {
            self.needsYou = needsYou; self.tasks = tasks; self.decisions = decisions; self.done = done
            self.originTitles = originTitles; self.isSupported = isSupported; self.isRefreshing = isRefreshing
            self.pending = pending
        }
        var isEmpty: Bool { needsYou.isEmpty && tasks.isEmpty && decisions.isEmpty && done.isEmpty && pending.isEmpty }
    }

    let model: Model
    @Binding var scope: ItemsScope
    /// The home conversation, or `nil` for the app-wide instance (app
    /// shell, spec §1) — with no home chat the scope picker is hidden.
    let convoID: String?
    let thumbnail: (TrackerItem) -> Image?
    let onSelect: (TrackerItem) -> Void
    let onMove: (String, Int) -> Void
    let onCreate: () -> Void
    let onOpenConversation: (String) -> Void
    /// Retry on a pending row the journal refused, by row id.
    let onRetryPending: ((String) -> Void)?
    /// Discard on a pending row, by row id.
    let onDiscardPending: ((String) -> Void)?

    public init(model: Model, scope: Binding<ItemsScope>, convoID: String?, thumbnail: @escaping (TrackerItem) -> Image?,
                onSelect: @escaping (TrackerItem) -> Void, onMove: @escaping (String, Int) -> Void,
                onCreate: @escaping () -> Void, onOpenConversation: @escaping (String) -> Void,
                onRetryPending: ((String) -> Void)? = nil, onDiscardPending: ((String) -> Void)? = nil) {
        self.model = model; self._scope = scope; self.convoID = convoID; self.thumbnail = thumbnail
        self.onSelect = onSelect; self.onMove = onMove; self.onCreate = onCreate; self.onOpenConversation = onOpenConversation
        self.onRetryPending = onRetryPending; self.onDiscardPending = onDiscardPending
    }

    private var isAll: Bool { if case .all = scope { return true } else { return false } }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let convoID {
                    Picker("Scope", selection: Binding(get: { isAll ? 1 : 0 }, set: { scope = $0 == 1 ? .all : .convo(convoID) })) {
                        Text("This chat").tag(0)
                        Text("All").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } else {
                    Spacer(minLength: 0)
                }
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Refreshing")
                }
                Button(action: onCreate) { Image(systemName: "plus") }
                    .buttonStyle(.plain)
                    .disabled(!model.isSupported)   // an old journal can't accept the create
                    .accessibilityLabel("New item")
                    .help("New item")
            }
            .padding(.horizontal).padding(.vertical, 8)
            if !model.isSupported {
                ContentUnavailableView("Tracker not available", systemImage: "exclamationmark.triangle",
                                       description: Text("Update the journal server to use items."))
            } else if model.isEmpty {
                ContentUnavailableView("Nothing tracked yet", systemImage: "checklist",
                                       description: Text("Questions, tasks and decisions the agent files appear here."))
            } else {
                List {
                    MatronGroupedRows {
                    pendingSection()
                    section("Needs you", model.needsYou, movable: false)
                    section("Tasks", model.tasks, movable: true)
                    section("Decisions", model.decisions, movable: false)
                    section("Done", model.done, movable: false)
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                #else
                .listStyle(.inset)
                #endif
            }
        }
        #if os(iOS)
        // Same cream ground as the chat and the item thread — the grouped
        // list's own backdrop is solid black in dark mode.
        .background(MatronTimelineBackground())
        #endif
    }

    /// Above "Needs you" (fix wave, item C): rows the local outbox is
    /// still trying to send. Not selectable — no `Button`/`onSelect` — and
    /// not movable — no `.onMove`.
    @ViewBuilder
    private func pendingSection() -> some View {
        if !model.pending.isEmpty {
            Section("Pending") {
                ForEach(model.pending) { row in
                    PendingItemRow(row: row)
                        .swipeActions(edge: .trailing) { pendingActions(row) }
                        .contextMenu { pendingActions(row) }
                }
            }
        }
    }

    /// A refused row offers Retry; every pending row can be discarded.
    @ViewBuilder
    private func pendingActions(_ row: PendingRow) -> some View {
        if row.refusal != nil, let onRetryPending {
            Button("Retry") { onRetryPending(row.id) }
        }
        if let onDiscardPending {
            Button("Discard", role: .destructive) { onDiscardPending(row.id) }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [TrackerItem], movable: Bool) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    Button { onSelect(item) } label: {
                        ItemRow(item: item, showsOrigin: isAll ? (model.originTitles[item.originConvoID] ?? "Another chat") : nil,
                                thumbnail: thumbnail(item))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary)
                    .contextMenu {
                        if isAll { Button("Open conversation") { onOpenConversation(item.originConvoID) } }
                    }
                }
                .onMove(perform: movable ? { from, to in
                    guard let f = from.first else { return }
                    let id = items[f].id
                    onMove(id, to > f ? to - 1 : to)
                } : nil)
                .moveDisabled(!movable)
            }
        }
    }
}

/// A single "Pending" row: muted kind glyph + title + a "Sending…" /
/// "Failed — will retry" caption. Deliberately not `ItemRow`-based — the
/// row has no `#num` (the server hasn't minted one yet) and needs a
/// send-state caption `ItemRow` has no slot for. `internal` (not
/// `private`) so `ItemsListSnapshotTests`, `@testable import
/// MatronDesignSystem`, can pin it directly in the row-variants baseline.
struct PendingItemRow: View {
    let row: ItemsListView.PendingRow

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ItemGlyph.symbol(row.kind))
                .foregroundStyle(.tertiary)
                .font(.body)
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.body.weight(.medium)).lineLimit(2).foregroundStyle(.matronSecondary)
                Text(row.caption)
                    .font(.caption2)
                    .foregroundStyle(row.captionIsAlert ? Color.red : Color.matronSecondaryLabel)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.spokenCaption)")
    }
}
