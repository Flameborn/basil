import AppKit
import BasilCore
import BasilIntegrations
import SwiftUI

/// Settings > Start Menu: Total Commander's Change Start Menu. The entries as one list in menu
/// order (entries inside a submenu indented, and read "in Tools"), the buttons to add, move and
/// delete, and the chosen entry's fields, keys and Try It. Every change applies at once: the
/// main window registers each entry as a command and rebuilds the menu (`StartMenuCommands.swift`).
struct StartMenuSettings: View {
    @Bindable var store: SettingsStore
    let keys: KeysModel
    @State private var selection: UUID?
    @State private var confirmingDelete = false
    @FocusState private var titleFocused: Bool

    private var entries: [StartMenuEntry] { store.settings.startMenu }
    private var selected: StartMenuEntry? { selection.flatMap { StartMenu.entry($0, in: entries) } }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("The Start menu in the menu bar runs your own commands, like Total Commander's. Entries can run shell commands, open items with an app, go to folders or run Basil commands, and can have keys.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
                entryList
                HStack {
                    Button("Add Entry") { add(StartMenuEntry(title: "New Entry")) }
                    Button("Add Submenu") { add(.submenu("New Submenu")) }
                    Button("Add Separator") { add(.separator()) }
                    Menu("Add Example") {
                        ForEach(StartMenu.examples) { example in
                            Button(example.title) { add(example.withNewIDs(), focusTitle: false) }
                        }
                    }
                    .fixedSize()
                }
                HStack {
                    Button("Move Up") { move(by: -1) }.disabled(selection == nil)
                    Button("Move Down") { move(by: 1) }.disabled(selection == nil)
                    Button("Into Submenu Above") { moveIn() }.disabled(!canMoveIn)
                    Button("Out of Submenu") { moveOut() }.disabled(!canMoveOut)
                }
                HStack {
                    Button("Duplicate Entry") { duplicate() }.disabled(selection == nil)
                    Button("Delete Entry...") { askDelete() }.disabled(selection == nil)
                }
            }
            .frame(minWidth: 420, maxWidth: 520)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let entry = selected {
                        editor(entry)
                    } else {
                        Text(entries.isEmpty ? "The Start menu is empty. Add an entry, a submenu or one of the examples."
                             : "Choose an entry to change it.")
                            .foregroundStyle(Theme.secondaryTextColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }
        }
        .onChange(of: selection) {
            keys.selection = selected.flatMap { $0.kind == .command ? $0.commandID : nil }
            keys.recorded = nil
        }
        .alert(deleteQuestion, isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: The list

    private var entryList: some View {
        List(selection: $selection) {
            ForEach(StartMenu.flattened(entries), id: \.entry.id) { row in
                HStack(spacing: 6) {
                    Text(rowTitle(row.entry))
                    Spacer()
                    Text(rowDetail(row.entry))
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                .padding(.leading, CGFloat(row.depth) * 20)
                .tag(row.entry.id)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(spoken(row.entry))
                .accessibilityAction(named: "Move Up") { selection = row.entry.id; move(by: -1) }
                .accessibilityAction(named: "Move Down") { selection = row.entry.id; move(by: 1) }
                .accessibilityAction(named: "Move Into Submenu Above") { selection = row.entry.id; moveIn() }
                .accessibilityAction(named: "Move Out of Submenu") { selection = row.entry.id; moveOut() }
                .accessibilityAction(named: "Duplicate") { selection = row.entry.id; duplicate() }
                .accessibilityAction(named: "Delete") { selection = row.entry.id; askDelete() }
            }
        }
        .accessibilityLabel("Start menu entries")
        .accessibilityIdentifier("startMenu.entries")
        .onDeleteCommand { askDelete() }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: .down) { press in
            guard press.modifiers == .command, selection != nil else { return .ignored }
            switch press.key {
            case .upArrow: move(by: -1)
            case .downArrow: move(by: 1)
            case .rightArrow: moveIn()
            default: moveOut()
            }
            return .handled
        }
        .frame(minHeight: 260)
    }

    private func rowTitle(_ entry: StartMenuEntry) -> String {
        switch entry.kind {
        case .separator: "Separator"
        case .submenu: entry.title.isEmpty ? "Untitled submenu" : entry.title
        case .command: MainWindowController.startTitle(entry)
        }
    }

    private func rowDetail(_ entry: StartMenuEntry) -> String {
        switch entry.kind {
        case .separator: ""
        case .submenu: count(entry.children.count, "entry", "entries")
        case .command:
            ([actionWord(entry.action)] + keyNames(entry)).joined(separator: ", ")
        }
    }

    /// "Disk Usage, shell command, Cmd+Shift+U, in Tools"; "Tools, submenu, 3 entries".
    private func spoken(_ entry: StartMenuEntry) -> String {
        var parts = [rowTitle(entry)]
        switch entry.kind {
        case .separator: break
        case .submenu: parts += ["submenu", count(entry.children.count, "entry", "entries")]
        case .command: parts += [actionWord(entry.action)] + keyNames(entry)
        }
        if let path = StartMenu.path(to: entry.id, in: entries), !path.isEmpty {
            parts.append("in " + path.joined(separator: ", "))
        }
        return parts.joined(separator: ", ")
    }

    private func actionWord(_ action: StartMenuEntry.Action) -> String {
        switch action {
        case .shell: "shell command"
        case .open: "open"
        case .goTo: "go to folder"
        case .basilCommand: "Basil command"
        }
    }

    private func keyNames(_ entry: StartMenuEntry) -> [String] {
        _ = keys.version
        return keys.chords(entry.commandID).map(\.description)
    }

    private func count(_ n: Int, _ one: String, _ many: String) -> String {
        n == 0 ? "empty" : "\(n) \(n == 1 ? one : many)"
    }

    // MARK: Editing the list

    private func add(_ entry: StartMenuEntry, focusTitle: Bool = true) {
        var list = entries
        // Into a chosen submenu that is empty, else after the chosen entry, else at the end.
        if let chosen = selected, chosen.kind == .submenu, chosen.children.isEmpty {
            StartMenu.update(chosen.id, in: &list) { $0.children.append(entry) }
        } else {
            StartMenu.insert(entry, after: selection, in: &list)
        }
        store.settings.startMenu = list
        selection = entry.id
        let where_ = StartMenu.path(to: entry.id, in: list).flatMap { $0.last }.map { " in \($0)" } ?? ""
        announce("Added \(rowTitle(entry))\(where_)")
        if focusTitle, entry.kind != .separator { titleFocused = true }
    }

    private func move(by offset: Int) {
        guard let id = selection else { return }
        var list = entries
        if StartMenu.move(id, by: offset, in: &list) {
            store.settings.startMenu = list
            announce(offset < 0 ? "Moved up" : "Moved down")
        } else {
            announce(offset < 0 ? "Already first" : "Already last")
        }
    }

    private var canMoveIn: Bool {
        guard let id = selection else { return false }
        var list = entries
        return StartMenu.moveIntoSubmenuAbove(id, in: &list) != nil
    }

    private var canMoveOut: Bool {
        guard let id = selection else { return false }
        return (StartMenu.path(to: id, in: entries)?.isEmpty == false)
    }

    private func moveIn() {
        guard let id = selection else { return }
        var list = entries
        guard let title = StartMenu.moveIntoSubmenuAbove(id, in: &list) else {
            return announce("The entry above is not a submenu")
        }
        store.settings.startMenu = list
        announce("Moved into \(title.isEmpty ? "the submenu" : title)")
    }

    private func moveOut() {
        guard let id = selection else { return }
        var list = entries
        guard let parent = StartMenu.moveOutOfSubmenu(id, in: &list) else { return announce("Not in a submenu") }
        store.settings.startMenu = list
        announce(parent.isEmpty ? "Moved to the top of the menu" : "Moved into \(parent)")
    }

    private func duplicate() {
        guard let entry = selected else { return }
        var copy = entry.withNewIDs()
        if copy.kind != .separator { copy.title += " copy" }
        var list = entries
        StartMenu.insert(copy, after: entry.id, in: &list)
        store.settings.startMenu = list
        selection = copy.id
        announce("Added \(rowTitle(copy))")
    }

    private var deleteQuestion: String {
        guard let entry = selected else { return "" }
        let inside = StartMenu.flattened(entry.children).count
        return inside > 0 ? "Delete \(rowTitle(entry)) and the \(count(inside, "entry", "entries")) in it?" : "Delete \(rowTitle(entry))?"
    }

    private func askDelete() {
        guard let entry = selected else { return }
        // A single entry goes at once; a submenu with entries asks first.
        if entry.children.isEmpty { delete() } else { confirmingDelete = true }
    }

    private func delete() {
        guard let entry = selected else { return }
        // The entry that takes its place in the list, so the selection stays nearby.
        let flat = StartMenu.flattened(entries).map(\.entry.id)
        let gone = Set(StartMenu.flattened([entry]).map(\.entry.id))
        let index = flat.firstIndex(of: entry.id) ?? 0
        let next = flat[index...].first { !gone.contains($0) } ?? flat[..<index].last { !gone.contains($0) }
        // Keys of deleted entries go with them.
        for command in StartMenu.commands(in: [entry]) {
            for chord in keys.registry.chords(for: command.commandID) { keys.registry.removeKey(chord, from: command.commandID) }
        }
        var list = entries
        StartMenu.remove(entry.id, from: &list)
        store.settings.startMenu = list
        selection = next
        announce("Deleted \(rowTitle(entry))")
    }

    // MARK: The chosen entry

    private func field<T>(_ id: UUID, _ keyPath: WritableKeyPath<StartMenuEntry, T>) -> Binding<T> {
        Binding(
            get: { (StartMenu.entry(id, in: store.settings.startMenu) ?? StartMenuEntry(title: ""))[keyPath: keyPath] },
            set: { value in StartMenu.update(id, in: &store.settings.startMenu) { $0[keyPath: keyPath] = value } })
    }

    @ViewBuilder
    private func editor(_ entry: StartMenuEntry) -> some View {
        switch entry.kind {
        case .separator:
            Text("A separator line between the entries around it.")
        case .submenu:
            heading("Submenu")
            labelled("Title") {
                TextField("Title", text: field(entry.id, \.title)).focused($titleFocused)
                    .accessibilityLabel("Title")
            }
            Text("Move entries into it with Into Submenu Above (Cmd+Right in the list) while it is right above them.")
                .font(.callout)
                .foregroundStyle(Theme.secondaryTextColor)
                .fixedSize(horizontal: false, vertical: true)
        case .command:
            commandEditor(entry)
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.headline).accessibilityAddTraits(.isHeader)
    }

    /// A visible label before a control, hidden from VoiceOver: the control carries the same name
    /// (pop-ups their title, text fields an accessibility label).
    private func labelled<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading).accessibilityHidden(true)
            content()
        }
    }

    @ViewBuilder
    private func commandEditor(_ entry: StartMenuEntry) -> some View {
        let id = entry.id
        heading("Entry")
        labelled("Title") {
            TextField("Title", text: field(id, \.title)).focused($titleFocused)
                .accessibilityLabel("Title")
        }
        labelled("Does") {
            Picker("Does", selection: field(id, \.action)) {
                ForEach(StartMenuEntry.Action.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        switch entry.action {
        case .shell:
            labelled("Command") {
                TextField("Command", text: field(id, \.command), prompt: Text("du -sh %S"), axis: .vertical)
                    .accessibilityLabel("Command")
                    .lineLimit(1...4)
            }
            placeholderMenu("Insert Placeholder in Command", into: field(id, \.command))
            labelled("Start folder") {
                TextField("Start folder", text: field(id, \.startFolder), prompt: Text("Current folder"))
                    .accessibilityLabel("Start folder")
            }
            labelled("Output") {
                Picker("Output", selection: field(id, \.output)) {
                    ForEach(StartMenuEntry.Output.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            askFirstToggle(id, "Show the command to change it before it runs")
            Text("The command runs in the command line's shell (Settings, Editor and Terminal), in the start folder or the current one. Values of placeholders are quoted for the shell where they stand, so %P%N or \"%P%N\" both work with any name. A terminal entry runs in the chosen terminal if that is Terminal, Mint, iTerm2 or WezTerm, otherwise in Terminal.")
                .font(.callout)
                .foregroundStyle(Theme.secondaryTextColor)
                .fixedSize(horizontal: false, vertical: true)
        case .open:
            Text(entry.app.isEmpty ? "App: the default app of each item" : "App: \(appName(entry.app))")
            HStack {
                Button("Choose App...") { if let path = chooseApp() { field(id, \.app).wrappedValue = path } }
                Button("Use Default Apps") { field(id, \.app).wrappedValue = "" }.disabled(entry.app.isEmpty)
            }
            labelled("Opens") {
                Picker("Opens", selection: field(id, \.openTarget)) {
                    ForEach(StartMenuEntry.OpenTarget.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if entry.openTarget == .text {
                labelled("Path or address") {
                    TextField("Path or address", text: field(id, \.command), prompt: Text(verbatim: "~/Documents/notes.txt or https://..."))
                        .accessibilityLabel("Path or address")
                }
                placeholderMenu("Insert Placeholder in Path", into: field(id, \.command))
                askFirstToggle(id, "Show the path to change it before it opens")
            }
        case .goTo:
            labelled("Folder") {
                TextField("Folder", text: field(id, \.command), prompt: Text("~/Projects or %T"))
                    .accessibilityLabel("Folder")
            }
            placeholderMenu("Insert Placeholder in Folder", into: field(id, \.command))
            labelled("Show it in") {
                Picker("Show it in", selection: field(id, \.pane)) {
                    ForEach(StartMenuEntry.PaneChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            askFirstToggle(id, "Show the folder to change it before going there")
            Text("A path, ~ for the home folder, a path relative to the current folder, or the address of a server (sftp://user@host/path). A file opens its folder with the cursor on it.")
                .font(.callout)
                .foregroundStyle(Theme.secondaryTextColor)
                .fixedSize(horizontal: false, vertical: true)
        case .basilCommand:
            labelled("Command") {
                Picker("Command", selection: field(id, \.command)) {
                    if entry.command.isEmpty { Text("Choose a command").tag("") }
                    ForEach(basilCommands, id: \.id) { command in Text(command.title).tag(command.id.rawValue) }
                    if !entry.command.isEmpty, keys.registry.command(CommandID(rawValue: entry.command)) == nil {
                        Text("\(entry.command) (not available)").tag(entry.command)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        keyEditor(entry)
        if let run = SettingsWindowController.runCommand {
            Button("Try It") { run(entry.commandID) }
                .help("Runs the entry now in the main window")
        }
    }

    private func askFirstToggle(_ id: UUID, _ title: String) -> some View {
        Toggle(isOn: field(id, \.askFirst)) { ControlLabel(title) }
            .accessibilityLabel(title)
    }

    /// Every command of Basil and its plugins except the Start menu's own, by title.
    private var basilCommands: [CommandRegistry.Command] {
        keys.registry.allCommands
            .filter { !$0.id.rawValue.hasPrefix("start.") }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func placeholderMenu(_ title: String, into text: Binding<String>) -> some View {
        Menu(title) {
            ForEach(StartMenuPlaceholders.help, id: \.token) { help in
                Button("\(help.title), \(help.token)") {
                    var value = text.wrappedValue
                    if let last = value.last, !last.isWhitespace, !"/\"'=".contains(last) { value += " " }
                    text.wrappedValue = value + help.token
                    announce("Inserted \(help.token)")
                }
            }
        }
        .fixedSize()
    }

    // MARK: Keys

    @ViewBuilder
    private func keyEditor(_ entry: StartMenuEntry) -> some View {
        let id = entry.commandID
        let chords = keys.chords(id)
        heading("Keys")
        if chords.isEmpty { Text("No key") }
        ForEach(chords, id: \.self) { chord in
            HStack {
                Text(chord.description).accessibilityHidden(true)
                Button("Remove") { keys.selection = id; keys.remove(chord) }
                    .accessibilityLabel("Remove \(chord.description)")
            }
        }
        KeyRecorder(title: "Record Key", label: "Record key for \(rowTitle(entry))") { chord in
            keys.selection = id
            keys.record(chord)
        }
        .frame(width: 220, height: 24)
        if let chord = keys.recorded, keys.selection == id {
            Text(keys.recordedDescription)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Assign \(chord.description)") { keys.assignRecorded() }
                    .disabled(chords.contains(chord))
                Button("Cancel") { keys.recorded = nil }
            }
        }
    }

    // MARK: Helpers

    private func appName(_ path: String) -> String {
        FileManager.default.displayName(atPath: (path as NSString).expandingTildeInPath)
    }

    private func chooseApp() -> String? {
        let panel = NSOpenPanel()
        panel.title = "Choose App"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    private func announce(_ message: String) {
        Announcement.post(message)
    }
}
