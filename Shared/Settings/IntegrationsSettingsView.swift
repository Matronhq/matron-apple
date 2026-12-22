import SwiftUI
import MatronModels
import MatronViewModels
import MatronJournal
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Words shared by the Integrations screens on both apps.
enum IntegrationsText {
    static let title = "Integrations"
    static let intro = "An integration lets a script, a CI job or a monitor post into its own feed and file "
        + "notices and questions for you. It can't read anything, and it never starts an agent. "
        + "Agents see what it wrote only after you answer."
    static let empty = "No integrations yet."
    static let add = "Add Integration"
    static let questionsWarning = "Questions put a decision in front of you. Matron files a notice in For you "
        + "whenever an integration is allowed to ask them."
    static let tokenOnce = "Copy the token now. Matron shows it only once; if you lose it, rotate it."
    static let rotateConfirm = "The old token stops working at once. Anything using it must get the new one."
    static let suspended = "The panic lock suspended this integration, so its token is refused. "
        + "Re-confirm it with Face ID or Touch ID to let it write again. The token stays the same; "
        + "rotate it as well if it may have leaked."
    static let removeConfirm = "Its token stops working at once. Its open notices and questions are cancelled, "
        + "its feed is archived and its slug is freed. Items it filed keep its name, and its change history stays."
}

/// Copies to the clipboard on either platform.
@MainActor
func copyToClipboard(_ text: String) {
    #if os(iOS)
    UIPasteboard.general.string = text
    #else
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #endif
}

/// Settings → Integrations: one row per integration, with its name, slug,
/// scopes, last write and writes today; "Add Integration" creates one and
/// shows its token once. Shared by the iPhone (pushed from Settings) and
/// the Mac (a Settings tab).
struct IntegrationsSettingsView: View {
    @Bindable var model: IntegrationsViewModel
    @State private var adding = false

    var body: some View {
        Form {
            Section {
                Text(IntegrationsText.intro).font(.callout).foregroundStyle(.matronSecondary)
            }
            if let error = model.errorMessage {
                Section { Text(error).foregroundStyle(.red) }
            }
            if model.isDisabled {
                Section {
                    Text(IntegrationError.disabled.localizedDescription).foregroundStyle(.matronSecondary)
                }
            } else {
                Section {
                    if model.live.isEmpty {
                        Text(model.isLoading ? "Loading…" : IntegrationsText.empty).foregroundStyle(.matronSecondary)
                    }
                    ForEach(model.live) { integration in
                        link(integration)
                    }
                    Button {
                        adding = true
                    } label: {
                        Label(IntegrationsText.add, systemImage: "plus")
                    }
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("integrations.add")
                }
                if !model.revoked.isEmpty {
                    Section("Revoked") {
                        ForEach(model.revoked) { integration in
                            link(integration)
                        }
                    }
                }
                // Removed ones fold into one row: all that is left of
                // each is its change history, rarely wanted.
                if !model.removed.isEmpty {
                    Section {
                        NavigationLink {
                            RemovedIntegrationsView(model: model)
                        } label: {
                            LabeledContent("Removed integrations", value: "\(model.removed.count)")
                        }
                        .accessibilityIdentifier("integrations.removed")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(IntegrationsText.title)
        .sheet(isPresented: $adding, onDismiss: { model.dismissToken() }) {
            AddIntegrationSheet(model: model, isPresented: $adding)
        }
        .task { await model.load() }
        .refreshable { await model.load() }
    }

    /// A destination link, not a value link: the iPhone's Settings stack
    /// routes values of its own type only.
    private func link(_ integration: Integration) -> some View {
        NavigationLink {
            IntegrationDetailView(model: model, id: integration.id)
        } label: {
            IntegrationRow(integration: integration)
        }
        .accessibilityIdentifier("integrations.row.\(integration.slug.isEmpty ? String(integration.id) : integration.slug)")
    }
}

/// The removed integrations, folded out of the main list. Each opens to
/// its change history, the only thing the journal keeps of it.
struct RemovedIntegrationsView: View {
    @Bindable var model: IntegrationsViewModel

    var body: some View {
        Form {
            Section {
                if model.removed.isEmpty {
                    Text("No removed integrations.").foregroundStyle(.matronSecondary)
                }
                ForEach(model.removed) { integration in
                    NavigationLink {
                        IntegrationDetailView(model: model, id: integration.id)
                    } label: {
                        IntegrationRow(integration: integration)
                    }
                    .accessibilityIdentifier("integrations.row.\(integration.id)")
                }
            } footer: {
                Text("Only their change history is kept.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Removed Integrations")
    }
}

/// One integration in the list.
struct IntegrationRow: View {
    let integration: Integration

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: integration.isSuspended ? "exclamationmark.triangle.fill" : IntegrationIdentities.symbol)
                .foregroundStyle(integration.isRevoked ? Color.matronSecondaryLabel
                                 : integration.isSuspended ? Color.orange : Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: integration.displayName).font(.body.weight(.medium))
                    if !integration.slug.isEmpty {
                        Text(verbatim: integration.slug).font(.caption.monospaced()).foregroundStyle(.matronSecondary)
                    }
                    if integration.pushLevel == .quiet, !integration.isRevoked {
                        Image(systemName: "bell.slash").font(.caption).foregroundStyle(.matronSecondary)
                            .accessibilityLabel("Quiet")
                    }
                }
                if !integration.isRemoved {
                    Text(verbatim: integration.scopeSummary).font(.caption).foregroundStyle(.matronSecondary)
                }
                Text(verbatim: Self.activity(integration)).font(.caption).foregroundStyle(.matronSecondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    static func activity(_ integration: Integration, now: Date = Date()) -> String {
        if let removed = integration.removedAt {
            return Self.isKnown(removed) ? "Removed " + relative(removed, now: now) : "Removed"
        }
        if let revoked = integration.revokedAt {
            return Self.isKnown(revoked) ? "Revoked " + relative(revoked, now: now) : "Revoked"
        }
        if let suspended = integration.suspendedAt {
            return Self.isKnown(suspended) ? "Suspended " + relative(suspended, now: now) : "Suspended"
        }
        let last = integration.lastWriteAt.map { "Last write " + relative($0, now: now) } ?? "Never written"
        return last + " · \(integration.writesToday) today"
    }

    /// A time the journal sent, not a flag without one (stored as 1970).
    static func isKnown(_ date: Date) -> Bool { date.timeIntervalSince1970 > 0 }

    static func relative(_ date: Date, now: Date = Date()) -> String {
        // A time set here a moment ago must not read "in 0 sec.".
        if now.timeIntervalSince(date) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

/// One integration: rename, scopes, quiet, rotate the token, remove, and
/// its two logs.
struct IntegrationDetailView: View {
    @Bindable var model: IntegrationsViewModel
    let id: Integration.ID
    @State private var name = ""
    @State private var confirmRotate = false
    @State private var confirmRemove = false

    var body: some View {
        if let integration = model.integration(id: id) {
            form(integration)
                .navigationTitle(integration.displayName)
                .onAppear { name = integration.displayName }
                .task { await model.loadLogs(for: integration) }
        } else {
            Text("This integration is gone.").foregroundStyle(.matronSecondary)
        }
    }

    private func form(_ integration: Integration) -> some View {
        Form {
            if let error = model.errorMessage {
                Section { Text(error).foregroundStyle(.red) }
            }
            if integration.isSuspended {
                Section {
                    LabeledContent("Status", value: IntegrationRow.activity(integration))
                    Button("Re-confirm…") { Task { await model.confirm(integration) } }
                        .disabled(model.isWorking)
                        .accessibilityIdentifier("integration.reconfirm")
                } footer: {
                    Text(IntegrationsText.suspended)
                }
            }
            if integration.isRemoved {
                Section {
                    LabeledContent("Status", value: IntegrationRow.activity(integration))
                } footer: {
                    Text("This integration was removed. Its slug is free again and its feed is archived.")
                }
            } else {
                Section {
                    LabeledContent("Slug") { Text(verbatim: integration.slug).font(.body.monospaced()).textSelection(.enabled) }
                    LabeledContent("Last write", value: integration.lastWriteAt.map { IntegrationRow.relative($0) } ?? "Never")
                    LabeledContent("Writes today", value: "\(integration.writesToday)")
                    // "Revoked 1 wk. ago", or just "Revoked" when the journal
                    // sent the flag without a time.
                    if integration.isRevoked {
                        LabeledContent("Status", value: IntegrationRow.activity(integration))
                    }
                }
            }
            if !integration.isRevoked {
                Section("Name") {
                    HStack {
                        TextField("Name", text: $name)
                            .accessibilityIdentifier("integration.name")
                        Button("Rename") { Task { await model.rename(integration, to: name) } }
                            .disabled(model.isWorking || IntegrationSource.cleanDisplayName(name) == integration.displayName
                                      || IntegrationSource.cleanDisplayName(name).isEmpty)
                    }
                }
                Section {
                    ForEach(IntegrationScope.allCases) { scope in
                        Toggle(isOn: scopeBinding(scope, of: integration)) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: scope.title)
                                Text(verbatim: scope.detail).font(.caption).foregroundStyle(.matronSecondary)
                            }
                        }
                        .disabled(model.isWorking)
                    }
                } header: {
                    Text("What it may do")
                } footer: {
                    Text(IntegrationsText.questionsWarning)
                }
                Section {
                    Toggle(isOn: Binding(
                        get: { integration.pushLevel == .quiet },
                        set: { quiet in Task { await model.setQuiet(integration, quiet) } })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Quiet")
                            Text("Its messages don't notify you. They still show as unread.")
                                .font(.caption).foregroundStyle(.matronSecondary)
                        }
                    }
                    .disabled(model.isWorking)
                }
            }
            Section("History") {
                if !integration.isRemoved {
                    NavigationLink {
                        IntegrationWritesView(writes: model.writes[id] ?? [])
                    } label: {
                        LabeledContent("Recent writes", value: "\(model.writes[id]?.count ?? 0)")
                    }
                }
                NavigationLink {
                    IntegrationChangesView(changes: model.changes[id] ?? [])
                } label: {
                    LabeledContent("Changes", value: "\(model.changes[id]?.count ?? 0)")
                }
            }
            // A rotated token is shown by this screen, so it stays on top
            // until the rotation answers.
            .disabled(model.isWorking)
            if !integration.isRevoked {
                Section {
                    Button("Rotate Token…") { confirmRotate = true }
                        .disabled(model.isWorking)
                }
            }
            // One step: Remove revokes a live integration and removes it.
            // (Revoked ones come from the journal's command line.)
            if !integration.isRemoved {
                Section {
                    Button("Remove…", role: .destructive) { confirmRemove = true }
                        .disabled(model.isWorking)
                        .accessibilityIdentifier("integration.remove")
                } footer: {
                    Text("Removing stops its token, frees its slug and archives its feed. Its change history stays.")
                }
            }
        }
        .formStyle(.grouped)
        // Stay until a rotation answers: the token it brings is shown by
        // this screen's sheet, and nowhere else.
        .navigationBarBackButtonHidden(model.isWorking)
        // The rotated token, once. Presented here, where Rotate was tapped:
        // a sheet asked for by a screen that is not on top can be dropped.
        .sheet(item: $model.shownToken) { minted in
            IntegrationTokenSheet(minted: minted, curl: model.curlExample) { model.dismissToken() }
        }
        .confirmationDialog("Rotate the token for \(integration.displayName)?", isPresented: $confirmRotate,
                            titleVisibility: .visible) {
            Button("Rotate Token") { Task { await model.rotate(integration) } }
        } message: {
            Text(IntegrationsText.rotateConfirm)
        }
        .confirmationDialog("Remove \(integration.displayName)?", isPresented: $confirmRemove,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await model.remove(integration) } }
        } message: {
            Text(IntegrationsText.removeConfirm)
        }
    }

    private func scopeBinding(_ scope: IntegrationScope, of integration: Integration) -> Binding<Bool> {
        Binding(
            get: { integration.scopes.contains(scope) },
            set: { on in
                var scopes = Set(integration.scopes)
                if on { scopes.insert(scope) } else { scopes.remove(scope) }
                Task { await model.setScopes(integration, scopes) }
            })
    }
}

/// "Add Integration": a name, a slug and what it may do.
struct AddIntegrationSheet: View {
    @Bindable var model: IntegrationsViewModel
    @Binding var isPresented: Bool
    @State private var name = ""
    @State private var slug = ""
    @State private var slugEdited = false
    @State private var scopes = Set(IntegrationScope.defaults)

    var body: some View {
        // After Create, the same sheet turns into the token, shown once:
        // closing it and opening a second sheet in the same update can
        // drop the second, and the token with it.
        if let minted = model.shownToken {
            IntegrationTokenSheet(minted: minted, curl: model.curlExample) {
                model.dismissToken()
                isPresented = false
            }
        } else {
            form
        }
    }

    private var form: some View {
        NavigationStack {
            Form {
                if let error = model.errorMessage {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    TextField("Name, such as GitHub", text: $name)
                        .accessibilityIdentifier("integrations.add.name")
                        .onChange(of: name) { _, new in
                            if !slugEdited { slug = IntegrationSlug.suggested(from: new) }
                        }
                    TextField("Slug", text: Binding(get: { slug }, set: { slug = $0; slugEdited = true }))
                        .font(.body.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } footer: {
                    Text("The slug is its permanent id: lowercase letters, digits and dashes.")
                }
                Section {
                    ForEach(IntegrationScope.allCases) { scope in
                        Toggle(isOn: Binding(
                            get: { scopes.contains(scope) },
                            set: { if $0 { scopes.insert(scope) } else { scopes.remove(scope) } })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: scope.title)
                                Text(verbatim: scope.detail).font(.caption).foregroundStyle(.matronSecondary)
                            }
                        }
                    }
                } header: {
                    Text("What it may do")
                } footer: {
                    Text(IntegrationsText.questionsWarning)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(IntegrationsText.add)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not while Create is on its way: its token is shown
                    // once, by this sheet.
                    Button("Cancel") { isPresented = false }
                        .disabled(model.isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task { await model.create(name: name, slug: slug, scopes: scopes) }
                    }
                    .disabled(model.isWorking || IntegrationSource.cleanDisplayName(name).isEmpty
                              || !IntegrationSlug.isValid(slug))
                }
            }
        }
        .interactiveDismissDisabled(model.isWorking)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }
}

/// The token, shown once after a create or a rotate, with a copy button
/// and a curl example.
struct IntegrationTokenSheet: View {
    let minted: IntegrationToken
    let curl: String
    let onDone: () -> Void
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: minted.token)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("integrations.token")
                    Button {
                        copyToClipboard(minted.token)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy Token", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } header: {
                    Text("Token for \(minted.integration.displayName)")
                } footer: {
                    Text(IntegrationsText.tokenOnce)
                }
                Section {
                    Text(verbatim: curl)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button {
                        copyToClipboard(curl)
                    } label: {
                        Label("Copy Example", systemImage: "doc.on.doc")
                    }
                } header: {
                    Text("Try it")
                } footer: {
                    Text("Set MATRON_TOKEN to the token, then run this to post a message into its feed.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Copy the Token")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        .interactiveDismissDisabled()
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

/// "Recent writes": what the integration's token did, newest first.
struct IntegrationWritesView: View {
    let writes: [IntegrationWrite]

    var body: some View {
        List {
            if writes.isEmpty {
                Text("No writes in the last 90 days.").foregroundStyle(.matronSecondary)
            }
            ForEach(writes) { write in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: write.summary)
                        .foregroundStyle(write.isProblem ? Color.orange : Color.primary)
                    Text(verbatim: IntegrationRow.relative(write.at) + " · \(write.httpStatus)")
                        .font(.caption).foregroundStyle(.matronSecondary)
                }
            }
        }
        .navigationTitle("Recent Writes")
    }
}

/// "Changes": what was done to the integration, and from which device.
struct IntegrationChangesView: View {
    let changes: [IntegrationChange]

    var body: some View {
        List {
            if changes.isEmpty {
                Text("No changes yet.").foregroundStyle(.matronSecondary)
            }
            ForEach(changes) { change in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: change.title)
                    if let detail = change.detail {
                        Text(verbatim: detail).font(.caption).foregroundStyle(.matronSecondary)
                    }
                    Text(verbatim: "From \(change.actor) · " + IntegrationRow.relative(change.at))
                        .font(.caption).foregroundStyle(.matronSecondary)
                }
            }
        }
        .navigationTitle("Changes")
    }
}

/// Holds the screen's view model for as long as the screen is up.
struct IntegrationsScreen: View {
    @State private var model: IntegrationsViewModel

    init(model: @autoclosure () -> IntegrationsViewModel) {
        _model = State(initialValue: model())
    }

    var body: some View {
        IntegrationsSettingsView(model: model)
    }
}
