import SwiftUI
import MatronModels

/// The memory editor — one form for an existing memory (name fixed; type,
/// description and notes editable; delete behind a confirm) and for a new
/// one (name editable). Wording and behaviour from matron-web PR #38's
/// `MemoryDetail`. A pure leaf view: `onSave` validates and writes (it is
/// `MemoriesViewModel.save`), answering `nil` on success or the reason it
/// refused, which the form shows without clearing what was typed.
public struct MemoryEditorView: View {
    public struct Draft: Equatable, Sendable {
        public var name: String
        public var type: MemoryType
        /// `MemoryScope`: `global`, or the places joined with commas.
        public var scope: String
        public var description: String
        public var body: String
        /// The scope the memory had when the editor opened (`nil` for a new
        /// one). A save sends the scope only when it differs from this, so
        /// a list refresh while the editor is open can't make an untouched
        /// picker overwrite a scope an agent set meanwhile.
        public let openedScope: String?
        public init(name: String = "", type: MemoryType = .feedback, scope: String = MemoryScope.global,
                    description: String = "", body: String = "", openedScope: String? = nil) {
            self.name = name; self.type = type; self.scope = scope; self.description = description; self.body = body
            self.openedScope = openedScope
        }
        public init(memory: Memory) {
            self.init(name: memory.name, type: memory.type, scope: memory.scope,
                      description: memory.description, body: memory.body, openedScope: memory.scope)
        }
    }

    /// The boxes and repos the scope picker offers by name. Anything else
    /// can still be typed.
    public struct ScopeSuggestions: Equatable, Sendable {
        public var boxes: [String]
        public var repos: [String]
        /// Each list sorted without case, with a name listed once whatever its case.
        public init(boxes: [String] = [], repos: [String] = []) {
            self.boxes = Self.tidy(boxes); self.repos = Self.tidy(repos)
        }

        static func tidy(_ names: [String]) -> [String] {
            var seen = Set<String>()
            return names.filter(MemoryScope.isValidName)
                .sorted { $0.lowercased() < $1.lowercased() }
                .filter { seen.insert($0.lowercased()).inserted }
        }

        public func names(_ kind: MemoryScope.Kind) -> [String] { kind == .box ? boxes : repos }
    }

    public static let everySessionFooter = "Every agent session sees this memory."
    public static let someSessionsFooter = "Only sessions in these places see it: the Coordinator, sessions working in a repo, or sessions on a box."
    public static let noPlacesError = "Add at least one place, or choose Every session."

    enum NotesMode: Hashable { case edit, preview }

    /// The memory being edited, or `nil` for the new-memory form.
    let memory: Memory?
    let onSave: (Draft) async -> String?
    let onDelete: () async -> String?
    var now: Date?
    let suggestions: ScopeSuggestions

    @State private var draft: Draft
    @State private var busy = false
    @State private var error: String?
    @State private var confirmingDelete = false
    @State private var notesMode: NotesMode = .edit
    /// "Only some sessions" is picked. The places are kept while "Every
    /// session" is, so switching back brings them back.
    @State private var someSessions: Bool
    @State private var places: [String]
    /// A repo or box being typed in, or `nil`.
    @State private var adding: MemoryScope.Kind?
    @State private var typedName = ""

    public init(memory: Memory?, onSave: @escaping (Draft) async -> String?,
                onDelete: @escaping () async -> String?, now: Date? = nil,
                suggestions: ScopeSuggestions = .init()) {
        self.memory = memory; self.onSave = onSave; self.onDelete = onDelete; self.now = now
        self.suggestions = suggestions
        let draft = memory.map(Draft.init(memory:)) ?? Draft()
        _draft = State(initialValue: draft)
        let isGlobal = MemoryScope.isGlobal(draft.scope)
        _someSessions = State(initialValue: !isGlobal)
        _places = State(initialValue: isGlobal ? [] : MemoryScope.parts(draft.scope))
    }

    /// The scope to save, or `nil` when "Only some sessions" has no places.
    static func scope(someSessions: Bool, places: [String]) -> String? {
        guard someSessions else { return MemoryScope.global }
        return places.isEmpty ? nil : MemoryScope.joined(places)
    }

    var isNew: Bool { memory == nil }

    public var body: some View {
        Form {
            MatronGroupedRows {
            #if os(macOS)
            // No navigation bar in the Mac detail column: the title is the
            // form's own header.
            Section {
                Text(memory?.name ?? "New memory").font(.title2.weight(.semibold))
                if let memory { historyCaption(memory) }
            }
            #else
            if let memory {
                Section { historyCaption(memory) }
            }
            #endif
            if isNew {
                Section {
                    TextField("Name", text: $draft.name, prompt: Text("avoid-slow-boxes"))
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        #endif
                        // The section header names it; a Mac grouped form
                        // would otherwise draw the label beside the field.
                        .labelsHidden()
                        .accessibilityIdentifier("memory.name")
                } header: {
                    Text("Name")
                } footer: {
                    Text("Lowercase letters, digits and dashes. It can't be changed later.")
                }
            }
            Section("Type") {
                Picker("Type", selection: $draft.type) {
                    ForEach(MemoryType.pickerOrder, id: \.self) { type in
                        Text(type.label).tag(type)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("memory.type")
            }
            scopeSection
            Section {
                TextField("Description", text: $draft.description,
                          prompt: Text("The rule, in one line — this is what the Coordinator reads"), axis: .vertical)
                    .lineLimit(1...4)
                    .labelsHidden()
                    .accessibilityIdentifier("memory.description")
            } header: {
                Text("Description")
            } footer: {
                Text("\(MemoryRules.normalizedDescription(draft.description).utf16.count)/\(MemoryRules.descriptionMaxLength)")
                    .monospacedDigit()
            }
            Section {
                Picker("Notes", selection: $notesMode) {
                    Text("Edit").tag(NotesMode.edit)
                    Text("Preview").tag(NotesMode.preview)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                notes
            } header: {
                Text("Notes")
            } footer: {
                Text("Why, and how to apply it. Markdown, up to 8 KB.")
            }
            Section {
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("memory.error")
                }
                Button { Task { await save() } } label: {
                    Text(busy ? "Saving…" : "Save").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .accessibilityIdentifier("memory.save")
            }
            if memory != nil {
                Section {
                    Button("Delete memory", role: .destructive) { confirmingDelete = true }
                        .accessibilityIdentifier("memory.delete")
                }
            }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        #if os(iOS)
        .navigationTitle(memory?.name ?? "New memory")
        #endif
        .confirmationDialog("Delete this memory?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await delete() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agents stop seeing it at once. This can't be undone.")
        }
    }

    // MARK: Who it's for

    private var scopeSection: some View {
        Section {
            Picker("Who it's for", selection: $someSessions) {
                Text("Every session").tag(false)
                Text("Only some sessions").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("memory.scope")
            if someSessions {
                ForEach(places, id: \.self) { place in
                    HStack(spacing: 8) {
                        Image(systemName: MemoryScope.symbol(place))
                            .foregroundStyle(.matronSecondary)
                            .frame(width: 20)
                        Text(MemoryScope.label(place))
                        Spacer()
                        Button {
                            places.removeAll { $0 == place }
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .help("Remove")
                        .accessibilityLabel("Remove \(MemoryScope.label(place))")
                    }
                    .accessibilityIdentifier("memory.scope.place.\(place)")
                }
                if let adding {
                    typedPlaceRow(adding)
                } else if places.count < MemoryScope.maxParts {
                    addMenu
                }
            }
        } header: {
            Text("Who it's for")
        } footer: {
            Text(someSessions ? Self.someSessionsFooter : Self.everySessionFooter)
        }
    }

    private var addMenu: some View {
        Menu {
            if !MemoryScope.contains(places, MemoryScope.coordinator) {
                Button { places.append(MemoryScope.coordinator) } label: {
                    Label("The Coordinator", systemImage: "person.crop.circle")
                }
            }
            kindMenu(.box, title: "A box", symbol: "desktopcomputer")
            kindMenu(.repo, title: "A repo", symbol: "folder")
        } label: {
            Label("Add a place", systemImage: "plus.circle.fill")
        }
        .accessibilityIdentifier("memory.scope.add")
    }

    @ViewBuilder
    private func kindMenu(_ kind: MemoryScope.Kind, title: String, symbol: String) -> some View {
        let names = suggestions.names(kind).filter { !MemoryScope.contains(places, MemoryScope.part(kind, $0)) }
        Menu {
            ForEach(names, id: \.self) { name in
                Button(name) { places.append(MemoryScope.part(kind, name)) }
            }
            if !names.isEmpty { Divider() }
            Button(kind == .box ? "Type a box name…" : "Type a repo name…") {
                typedName = ""
                adding = kind
            }
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    private func typedPlaceRow(_ kind: MemoryScope.Kind) -> some View {
        let name = typedName.trimmingCharacters(in: .whitespaces)
        let part = MemoryScope.part(kind, name)
        let canAdd = MemoryScope.isValidName(name) && !MemoryScope.contains(places, part)
        return HStack(spacing: 8) {
            Image(systemName: kind == .box ? "desktopcomputer" : "folder")
                .foregroundStyle(.matronSecondary)
                .frame(width: 20)
            TextField(kind == .box ? "Box name" : "Repo name", text: $typedName,
                      prompt: Text(kind == .box ? "box-a" : "web-app"))
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                #endif
                .labelsHidden()
                .onSubmit { if canAdd { places.append(part); adding = nil } }
                .accessibilityIdentifier("memory.scope.typed")
            Button("Add") { places.append(part); adding = nil }
                .disabled(!canAdd)
            Button("Cancel") { adding = nil }
        }
    }

    private func historyCaption(_ memory: Memory) -> some View {
        Text("\(memory.type.label) · \(MemoryRowView.historyLine(memory, now: now ?? Date()))")
            .font(.caption).foregroundStyle(.matronSecondary)
    }

    @ViewBuilder
    private var notes: some View {
        switch notesMode {
        case .edit:
            ZStack(alignment: .topLeading) {
                if draft.body.isEmpty {
                    Text("Why, and how to apply it (markdown)")
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8).padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $draft.body)
                    .font(.body.monospaced())
                    .frame(minHeight: 160)
                    .scrollContentBackground(.hidden)
                    .accessibilityIdentifier("memory.notes")
            }
        case .preview:
            if draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No notes").foregroundStyle(.matronSecondary)
            } else {
                MarkdownText(draft.body, cacheParsed: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func save() async {
        guard !busy else { return }
        guard let scope = Self.scope(someSessions: someSessions, places: places) else {
            error = Self.noPlacesError
            return
        }
        draft.scope = scope
        busy = true
        error = await onSave(draft)
        busy = false
    }

    private func delete() async {
        guard !busy else { return }
        busy = true
        error = await onDelete()
        busy = false
    }
}
