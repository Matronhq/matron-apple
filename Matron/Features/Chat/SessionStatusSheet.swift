import SwiftUI
import MatronChat
import MatronModels
import MatronViewModels
import MatronDesignSystem
import MatronVoice

/// iOS session-status sheet — surfaced from `ChatView`'s ⓘ toolbar button.
/// Shows the context-window gauge and the stacked usage bars from the
/// last journal `status` frame; replaces the old bot-profile sheet.
/// Reads `viewModel.sessionStatus` in its own body — a value snapshot
/// passed through the `.sheet` closure isn't observation-tracked, so an
/// open sheet would never refresh when the first status frame lands.
struct SessionStatusSheet: View {
    let viewModel: ChatViewModel
    /// The agent box this session runs on, or nil when the user has fewer
    /// than two boxes (the chip gate — see `JournalChatService.boxName`).
    var boxName: String? = nil
    /// Ride-along to the media browser: the ⓘ sheet is the chat's one
    /// utility surface now (the toolbar is back to a single info button),
    /// so the media panel opens from here. The closure
    /// only FLAGS the intent; `ChatView` presents the browser from its
    /// `onDismiss`, because presenting a second sheet while this one is
    /// still up is a silent no-op.
    var onOpenMedia: (() -> Void)? = nil
    /// Source of this chat's subagents (running and finished), oldest
    /// first — the list that used to be a toolbar `Menu` on `ChatView`.
    /// The `@Observable` VM itself, not a copy of its
    /// `children`: a value snapshot taken in `ChatView`'s `.sheet` closure
    /// is not observation-tracked, so an open sheet would keep a stale
    /// list — children arriving or finishing after presentation would
    /// never show, and the running/finished icons would never flip
    /// (Bugbot, PR #189). Reading `children` here, in `body`, installs the
    /// tracking. `nil`/no children ⇒ the section is absent entirely.
    var strip: SubChatStripViewModel? = nil
    /// Ride-along to a subagent's sub-chat, on the same terms as
    /// `onOpenMedia`: the closure only reports WHICH child was tapped.
    /// `ChatView` pushes it from the sheet's `onDismiss`, because this
    /// sheet's `NavigationStack` is its own — a `NavigationLink` here would
    /// push inside the sheet, not onto the chat's stack.
    var onOpenSubagent: ((String) -> Void)? = nil
    /// "Find in chat", on the same terms as `onOpenMedia`:
    /// the closure only FLAGS the intent and `ChatView` opens the search
    /// bar from its `onDismiss`, once the sheet no longer holds the
    /// keyboard focus the bar's field asks for. `nil` draws no row.
    var onFindInChat: (() -> Void)? = nil
    /// This chat's Notifications submenu (level and mute). `nil` (previews,
    /// tests) draws no row.
    var notify: NotifySettingsStore? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appDependencies) private var deps
    @Environment(\.currentSession) private var session
    @Environment(VoiceSettings.self) private var voiceSettings: VoiceSettings?

    private var status: SessionStatus? { viewModel.sessionStatus }
    private var subagents: [SubChatSummary] { strip?.children ?? [] }
    /// Model / Effort switchers — only those the bridge
    /// publishes options for.
    private var settingRows: [SessionSettingRow] { SessionSettingRow.rows(for: status) }

    /// Any known part counts — a model-only status (first turn after a
    /// bridge boot whose turn errored before usage arrived) shows the model
    /// footnote rather than claiming "no usage data yet".
    private var hasContent: Bool {
        status?.model != nil || status?.context != nil || !(status?.limits ?? []).isEmpty
            || status?.email != nil || status?.workdir != nil || status?.vitals != nil
            || boxName != nil
    }

    /// The footer's own gate. Split out because the box name is known from
    /// the chat list, not the status frame: open the sheet before the first
    /// `status` lands and the footer is the only thing there is to show.
    private var hasFooter: Bool {
        status?.email != nil || status?.model != nil
            || status?.workdir != nil || status?.vitals != nil || boxName != nil
    }

    var body: some View {
        NavigationStack {
            // Scrolls, and may grow to `.large`: the Model / Effort rows
            // joined Find, Media and Subagents above the gauge and meters,
            // which together no longer fit a medium detent on a small
            // iPhone (Bugbot, PR #242). The stack is at least the
            // viewport tall, so the "No usage data yet" state can take the
            // space left under the rows and sit centred in it (review,
            // PR #242) — a plain ScrollView proposes no height to fill.
            GeometryReader { proxy in
                ScrollView {
                    sheetStack
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                }
            }
            .navigationTitle("Session")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private var sheetStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let onFindInChat {
                Button {
                    onFindInChat()
                    dismiss()
                } label: {
                    Label("Find in chat", systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("session-find-in-chat-row")
                .padding(.horizontal, 20)
                .padding(.top, 16)
            }
            // Above the gauge/usage content and OUTSIDE the
            // `hasContent` gate — the media browser is reachable even
            // before the first status frame lands.
            if onOpenMedia != nil {
                Button {
                    onOpenMedia?()
                    dismiss()
                } label: {
                    Label("Media, Files & Links", systemImage: "photo.on.rectangle.angled")
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
            }
            // The chat header's menu on iOS is this sheet (the toolbar is a
            // single ⓘ), so the per-chat Notifications menu lives here.
            if let notify {
                ConvoNotifyMenu(store: notify, convoID: viewModel.roomID)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
            }
            pinLink
            // Also outside the `hasContent` gate: the children are
            // known from the strip's own stream, so they must be
            // reachable before the first `status` frame lands. A link
            // to a pushed list, NOT the list inline (the sheet is for the session info; a long list on top
            // of it buried the info). The push is inside the sheet's
            // own stack; a row tap hands the id back to `ChatView`.
            if !subagents.isEmpty {
                NavigationLink {
                    SubagentsListView(subagents: subagents) { id in
                        // Order matters: arm the intent, THEN
                        // dismiss. `ChatView` reads the flag in
                        // `onDismiss`.
                        onOpenSubagent?(id)
                        dismiss()
                    }
                } label: {
                    Label("Subagents (\(subagents.count))",
                          systemImage: "arrow.triangle.branch")
                }
                .accessibilityIdentifier("subagents-link")
                .padding(.horizontal, 20)
                .padding(.top, 16)
            }
            ForEach(settingRows) { row in
                settingLink(row)
            }
            voiceDebugLink
            sheetContent
        }
    }

    /// "Pin to sidebar…" or "Edit pin…" for this chat (journal "Pinned desk
    /// chats"), pushed inside the sheet's own stack; Unpin beside it.
    @ViewBuilder private var pinLink: some View {
        if let deps, let session {
            let store = deps.pinsStore(for: session)
            let convoID = viewModel.roomID
            if let pin = store.pin(for: convoID) {
                NavigationLink {
                    PinEditorForm(title: "Edit pin", label: pin.label, emoji: pin.emoji) { label, emoji in
                        await store.edit(convoID, label: label, emoji: emoji)
                    }
                } label: {
                    Label("Edit pin “\(pin.label)”", systemImage: "pin")
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                Button(role: .destructive) {
                    Task { @MainActor in await store.unpin(convoID) }
                } label: {
                    Label("Unpin", systemImage: "pin.slash")
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
            } else if store.canPin(convoID) {
                NavigationLink {
                    PinEditorForm(title: "Pin to sidebar", saveLabel: "Pin",
                                  label: PinsStore.suggestedLabel(fromTitle: (try? deps.journalStore(for: session).conversation(id: convoID))?.title ?? ""), emoji: "") { label, emoji in
                        await store.pin(convoID, label: label, emoji: emoji)
                    }
                } label: {
                    Label("Pin to sidebar…", systemImage: "pin")
                }
                .accessibilityIdentifier("session-pin-row")
                .padding(.horizontal, 20)
                .padding(.top, 16)
            }
        }
    }

    /// Diagnostics only: hear any turn's spoken line. Shown under
    /// `MatronDebug`, or once the hidden switch in Settings ▸ Voice mode is
    /// on (a long press on the section's title).
    @ViewBuilder private var voiceDebugLink: some View {
        if let deps, let session, let voiceSettings, MatronDebug.enabled || voiceSettings.debugTools {
            NavigationLink {
                VoiceDebugView(convoID: viewModel.roomID, store: deps.journalStore(for: session),
                               synth: deps.speechSynthesiser(for: session), settings: voiceSettings)
            } label: {
                Label("Speak a reply (debug)", systemImage: "waveform")
            }
            .accessibilityIdentifier("session-voice-debug-row")
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
    }

    /// A Model / Effort row: its current value on the trailing edge, and
    /// a push (inside the sheet's own stack) to the option list. Picking
    /// one sends the command exactly as if typed — through the chat's
    /// normal send path, so the switch and the bridge's reply show in the
    /// chat — and dismisses, like Compact.
    private func settingLink(_ row: SessionSettingRow) -> some View {
        NavigationLink {
            SessionOptionPicker(row: row) { option in
                // Queued behind a Compact still sending, never dropped:
                // the sheet is gone by the time it goes out.
                Task { await viewModel.chooseSessionOption(option, in: row) }
                dismiss()
            }
        } label: {
            settingLabel(row)
        }
        .accessibilityIdentifier("session-\(row.kind.rawValue)-row")
        .padding(.horizontal, 20)
        .padding(.top, 16)
    }

    private func settingLabel(_ row: SessionSettingRow) -> some View {
        HStack {
            Label(row.title, systemImage: row.kind == .model ? "cpu" : "gauge.with.dots.needle.67percent")
            Spacer()
            if let current = row.currentLabel {
                Text(current)
                    .foregroundStyle(.matronSecondary)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var sheetContent: some View {
            Group {
                // Gated on `hasContent` alone, not on a non-nil `status`:
                // requiring a status frame here hid the box name behind
                // "No usage data yet" until the first reply landed.
                if hasContent {
                    VStack(alignment: .leading, spacing: 24) {
                        if let context = status?.context {
                            HStack(spacing: 12) {
                                ContextGaugeLabel(context: context)
                                Spacer()
                                // Sends /compact for the user (so
                                // they don't have to type it), then dismisses so the command —
                                // and the bridge's compaction reply —
                                // are visible in the chat.
                                Button {
                                    Task { await viewModel.sendCommand("/compact") }
                                    dismiss()
                                } label: {
                                    Label("Compact", systemImage: "arrow.down.right.and.arrow.up.left")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        if let limits = status?.limits, !limits.isEmpty {
                            UsageBarsView(limits: limits, scale: .regular)
                        }
                        if hasFooter {
                            // Session footer: the bridge machine's logged-in
                            // email, model, workdir (home-abbreviated — the
                            // BRIDGE machine's path) and host CPU/RAM, all
                            // quiet.
                            VStack(alignment: .leading, spacing: 2) {
                                // Leads the block: "which machine am I
                                // talking to" outranks the account and path.
                                if let boxName {
                                    Text(boxName)
                                }
                                if let email = status?.email {
                                    Text(email)
                                }
                                if let model = status?.model {
                                    Text(UsageMetersFormat.modelLine(
                                        model: model, effort: status?.effort))
                                }
                                if let workdir = status?.workdir {
                                    Text(UsageMetersFormat.homeAbbreviated(workdir))
                                }
                                if let vitals = status?.vitals,
                                   let line = UsageMetersFormat.vitalsLine(vitals) {
                                    Text(line)
                                        .accessibilityLabel("Bridge host: \(line)")
                                }
                            }
                            .font(.footnote)
                            .foregroundStyle(.matronSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                } else {
                    ContentUnavailableView(
                        "No usage data yet",
                        systemImage: "gauge",
                        description: Text("Appears after the next reply.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
    }
}

/// The pushed Model / Effort picker inside the info sheet: the bridge's
/// options in its order, the current one checked. `onSelect` receives the
/// tapped option; the sheet sends the command and dismisses.
struct SessionOptionPicker: View {
    let row: SessionSettingRow
    let onSelect: (SessionStatus.Option) -> Void

    var body: some View {
        List(row.options, id: \.value) { option in
            MatronGroupedRows {
            Button {
                onSelect(option)
            } label: {
                optionLabel(option)
            }
            .accessibilityIdentifier("session-option-\(option.value)")
            }
        }
        .navigationTitle(row.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func optionLabel(_ option: SessionStatus.Option) -> some View {
        HStack {
            Text(option.label ?? option.value)
                // List Button labels inherit the accent tint; rows should
                // read as content (see `technique_swiftui_list_button_tint`).
                .foregroundStyle(Color.primary)
            Spacer()
            if row.isCurrent(option) {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Current")
            }
        }
    }
}

/// The pushed subagents page inside the info sheet: one row per child,
/// dashed circle while running, check once finished. `onSelect` receives
/// the child's convo id; the sheet dismisses and `ChatView` pushes it.
struct SubagentsListView: View {
    let subagents: [SubChatSummary]
    let onSelect: (String) -> Void

    var body: some View {
        List(subagents) { entry in
            MatronGroupedRows {
            Button {
                onSelect(entry.id)
            } label: {
                Label(
                    entry.title,
                    systemImage: entry.isRunning ? "circle.dashed" : "checkmark.circle"
                )
                .lineLimit(1)
                // List Button labels inherit the accent tint; rows should
                // read as content (see `technique_swiftui_list_button_tint`).
                .foregroundStyle(Color.primary)
            }
            .accessibilityIdentifier("subagent-row-\(entry.id)")
            }
        }
        .navigationTitle("Subagents")
        .navigationBarTitleDisplayMode(.inline)
    }
}
