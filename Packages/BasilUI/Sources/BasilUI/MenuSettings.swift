import AppKit
import BasilCore
import BasilIntegrations
import SwiftUI
import UniformTypeIdentifiers

/// Settings > Menus: changing the menu bar's command menus and the pane context menu, like
/// editing Total Commander's main menu with Extended Menus. One menu at a time, as a list in menu
/// order (items inside a submenu indented and read "in Archives"); items move, go into and out
/// of submenus, get their own titles, and any command can be added. Every change applies at once
/// (`BasilSettings.customMenus`, applied by `installCommandMenus`). The Start menu has its own
/// section.
struct MenuSettings: View {
    @Bindable var store: SettingsStore
    let keys: KeysModel
    @State private var menu = "Files"
    /// The chosen menu as it is edited: the user's tree, or the default turned into one. Only
    /// registered commands are in it, so commands that come later are not taken out.
    @State private var draft: [MenuEditorItem] = []
    @State private var selection: UUID?
    @State private var confirmingRemove = false
    @State private var confirmingResetAll = false
    @State private var addingCommand = false
    @State private var importError: String?
    @FocusState private var titleFocused: Bool

    private var registry: CommandRegistry { keys.registry }
    private var layout: MenuLayout { registry.menus }
    private var menuTitles: [String] {
        layout.menus.map(\.title).filter { $0 != StartMenu.menuTitle } + [CustomMenu.contextMenu]
    }
    private var isChanged: Bool { store.settings.customMenus.contains { $0.menu == menu } }
    private var selected: MenuEditorItem? { selection.flatMap { MenuTree.item($0, in: draft) } }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Change the menus like Total Commander's Extended Menus: move items, put them in submenus, rename them and add any command. The Start menu has its own section.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Menu").accessibilityHidden(true)
                    Picker("Menu", selection: $menu) {
                        ForEach(menuTitles, id: \.self) { title in
                            let changed = store.settings.customMenus.contains { $0.menu == title }
                            Text(changed ? "\(title), changed" : title).tag(title)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                itemList
                HStack {
                    Button("Add Command...") { addingCommand = true }
                    Button("Add Submenu") { add(.submenu("New Submenu")) }
                    Button("Add Separator") { add(.separator()) }
                }
                HStack {
                    Button("Move Up") { move(by: -1) }.disabled(selection == nil)
                    Button("Move Down") { move(by: 1) }.disabled(selection == nil)
                    Button("Into Submenu Above") { moveIn() }.disabled(!canMoveIn)
                    Button("Out of Submenu") { moveOut() }.disabled(!canMoveOut)
                }
                HStack {
                    Button("Remove Item...") { askRemove() }.disabled(selection == nil)
                    Button("Reset This Menu") { resetMenu() }.disabled(!isChanged)
                    Button("Reset All Menus...") { confirmingResetAll = true }.disabled(store.settings.customMenus.isEmpty)
                }
                HStack {
                    Button("Export Menus...") { exportMenus() }.disabled(store.settings.customMenus.isEmpty)
                    Button("Import Menus...") { importMenus() }
                }
            }
            .frame(minWidth: 440, maxWidth: 540)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let item = selected {
                        editor(item)
                    } else {
                        Text("Choose an item to rename it.")
                            .foregroundStyle(Theme.secondaryTextColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }
        }
        .onAppear(perform: load)
        .onChange(of: menu) { selection = nil; load() }
        .onChange(of: store.settings.customMenus) { if draftDiffersFromSettings { load() } }
        .alert(removeQuestion, isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Reset every menu to Basil's own?", isPresented: $confirmingResetAll) {
            Button("Reset All", role: .destructive) { resetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your changes to all menus, including their item titles, are lost.")
        }
        .alert("Could not import the menus", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .sheet(isPresented: $addingCommand) {
            AddCommandSheet(registry: registry, inMenu: Set(MenuTree.flattened(draft).compactMap(\.entry.command))) { id in
                addingCommand = false
                if let id { add(.command(id)) }
            }
        }
    }

    // MARK: The list

    private var itemList: some View {
        List(selection: $selection) {
            ForEach(MenuTree.flattened(draft), id: \.entry.id) { row in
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
                .accessibilityAction(named: "Remove") { selection = row.entry.id; askRemove() }
            }
        }
        .accessibilityLabel("\(menu) items")
        .accessibilityIdentifier("menus.items")
        .onDeleteCommand { askRemove() }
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
        .frame(minHeight: 300)
    }

    private func commandTitle(_ id: CommandID) -> String {
        registry.command(id)?.title ?? id.rawValue
    }

    private func rowTitle(_ item: MenuEditorItem) -> String {
        switch item.kind {
        case .separator: "Separator"
        case .submenu: item.title.isEmpty ? "Untitled submenu" : item.title
        case .command:
            item.command.map { id in item.title.trimmingCharacters(in: .whitespaces).isEmpty ? commandTitle(id) : item.title } ?? ""
        }
    }

    private func rowDetail(_ item: MenuEditorItem) -> String {
        switch item.kind {
        case .separator: ""
        case .submenu: count(item.children.count)
        case .command: keyNames(item).joined(separator: ", ")
        }
    }

    /// "Copy, F5, in Archives"; "Archives, submenu, 4 items"; "Pack, renamed from Pack...".
    private func spoken(_ item: MenuEditorItem) -> String {
        var parts = [rowTitle(item)]
        switch item.kind {
        case .separator: break
        case .submenu: parts += ["submenu", count(item.children.count)]
        case .command:
            parts += keyNames(item)
            if let id = item.command, !item.title.trimmingCharacters(in: .whitespaces).isEmpty {
                parts.append("renamed from \(commandTitle(id))")
            }
        }
        if let path = MenuTree.path(to: item.id, in: draft), !path.isEmpty {
            parts.append("in " + path.joined(separator: ", "))
        }
        return parts.joined(separator: ", ")
    }

    private func keyNames(_ item: MenuEditorItem) -> [String] {
        _ = keys.version
        return item.command.map { keys.chords($0).map(\.description) } ?? []
    }

    private func count(_ n: Int) -> String { n == 0 ? "empty" : n == 1 ? "1 item" : "\(n) items" }

    // MARK: The chosen item

    @ViewBuilder
    private func editor(_ item: MenuEditorItem) -> some View {
        switch item.kind {
        case .separator:
            Text("A separator line between the items around it.")
        case .submenu:
            Text("Submenu").font(.headline).accessibilityAddTraits(.isHeader)
            labelled("Title") {
                TextField("Title", text: titleBinding(item.id)).focused($titleFocused)
                    .accessibilityLabel("Title")
            }
            hint("Move items into it with Into Submenu Above (Cmd+Right in the list) while it is right above them.")
        case .command:
            Text("Item").font(.headline).accessibilityAddTraits(.isHeader)
            labelled("Title") {
                TextField("Title", text: titleBinding(item.id), prompt: Text(item.command.map(commandTitle) ?? ""))
                    .focused($titleFocused)
                    .accessibilityLabel("Title")
            }
            hint("Leave the title empty to use the command's own: \(item.command.map(commandTitle) ?? "").")
            if let id = item.command {
                Text("Command: \(commandTitle(id))")
                Text(keyNames(item).isEmpty ? "No key. Keys are set in the Keys section."
                     : "Keys: \(keyNames(item).joined(separator: ", ")). Keys are set in the Keys section.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Theme.secondaryTextColor)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func labelled<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            Text(label).frame(width: 60, alignment: .leading).accessibilityHidden(true)
            content()
        }
    }

    private func titleBinding(_ id: UUID) -> Binding<String> {
        Binding(
            get: { MenuTree.item(id, in: draft)?.title ?? "" },
            set: { value in
                MenuTree.update(id, in: &draft) { $0.title = value }
                save()
            })
    }

    // MARK: Loading and saving

    /// The default layout as an editable tree, with only registered commands and without the
    /// submenus that leaves empty.
    private func pruned(_ items: [MenuEditorItem]) -> [MenuEditorItem] {
        items.compactMap { item in
            switch item.kind {
            case .command: return item.command.flatMap(registry.command) == nil ? nil : item
            case .separator: return item
            case .submenu:
                var copy = item
                copy.children = pruned(item.children)
                return copy.children.isEmpty && !item.children.isEmpty ? nil : copy
            }
        }
    }

    private func currentTree() -> [MenuEditorItem] {
        let defaults = layout.defaultItems(of: menu)
        if let custom = store.settings.customMenus.first(where: { $0.menu == menu }) {
            // The shown menu: the user's tree with commands added since.
            let shown = MenuEditing.apply(custom, to: defaults)
            let titles = MenuEditing.titles(in: custom.items)
            var tree = withTitles(MenuEditing.items(from: shown), titles)
            // Keep the user's IDs where the tree is unchanged, so the selection survives.
            if MenuEditing.nodes(from: custom.items) == shown { tree = custom.items }
            return pruned(tree)
        }
        return pruned(MenuEditing.items(from: defaults))
    }

    private func withTitles(_ items: [MenuEditorItem], _ titles: [CommandID: String]) -> [MenuEditorItem] {
        items.map { item in
            var copy = item
            if item.kind == .command, let id = item.command, let title = titles[id] { copy.title = title }
            copy.children = withTitles(item.children, titles)
            return copy
        }
    }

    private func load() {
        draft = currentTree()
        if let id = selection, !MenuTree.contains(id, draft) { selection = nil }
    }

    /// True when the settings were changed elsewhere (another window, an import), not by this list.
    private var draftDiffersFromSettings: Bool {
        guard let custom = store.settings.customMenus.first(where: { $0.menu == menu }) else { return false }
        return custom.items != draft
    }

    private func save() {
        let defaults = layout.defaultItems(of: menu)
        let registered = MenuEditing.commands(in: defaults).map(\.id).filter { registry.command($0) != nil }
        let inDraft = MenuTree.flattened(draft).compactMap(\.entry.command)
        let known = Set(registered + inDraft).sorted { $0.rawValue < $1.rawValue }
        var list = store.settings.customMenus.filter { $0.menu != menu }
        list.append(CustomMenu(menu: menu, items: draft, known: known))
        store.settings.customMenus = list
    }

    // MARK: Editing the list

    private func add(_ item: MenuEditorItem) {
        if let chosen = selected, chosen.kind == .submenu, chosen.children.isEmpty {
            MenuTree.update(chosen.id, in: &draft) { $0.children.append(item) }
        } else {
            MenuTree.insert(item, after: selection, in: &draft)
        }
        save()
        selection = item.id
        let where_ = MenuTree.path(to: item.id, in: draft).flatMap { $0.last }.map { " in \($0)" } ?? ""
        announce("Added \(rowTitle(item))\(where_)")
        if item.kind == .submenu { titleFocused = true }
    }

    private func move(by offset: Int) {
        guard let id = selection else { return }
        if MenuTree.move(id, by: offset, in: &draft) {
            save()
            announce(offset < 0 ? "Moved up" : "Moved down")
        } else {
            announce(offset < 0 ? "Already first" : "Already last")
        }
    }

    private var canMoveIn: Bool {
        guard let id = selection else { return false }
        var copy = draft
        return MenuTree.moveIntoSubmenuAbove(id, in: &copy) != nil
    }

    private var canMoveOut: Bool {
        guard let id = selection else { return false }
        return MenuTree.path(to: id, in: draft)?.isEmpty == false
    }

    private func moveIn() {
        guard let id = selection else { return }
        guard let title = MenuTree.moveIntoSubmenuAbove(id, in: &draft) else { return announce("The item above is not a submenu") }
        save()
        announce("Moved into \(title.isEmpty ? "the submenu" : title)")
    }

    private func moveOut() {
        guard let id = selection else { return }
        guard let parent = MenuTree.moveOutOfSubmenu(id, in: &draft) else { return announce("Not in a submenu") }
        save()
        announce(parent.isEmpty ? "Moved to the top of the menu" : "Moved into \(parent)")
    }

    private var removeQuestion: String {
        guard let item = selected else { return "" }
        return "Remove \(rowTitle(item)) and the \(count(MenuTree.flattened(item.children).count)) in it?"
    }

    private func askRemove() {
        guard let item = selected else { return }
        if item.children.isEmpty { remove() } else { confirmingRemove = true }
    }

    private func remove() {
        guard let item = selected else { return }
        let flat = MenuTree.flattened(draft).map(\.entry.id)
        let gone = Set(MenuTree.flattened([item]).map(\.entry.id))
        let index = flat.firstIndex(of: item.id) ?? 0
        let next = flat[index...].first { !gone.contains($0) } ?? flat[..<index].last { !gone.contains($0) }
        MenuTree.remove(item.id, from: &draft)
        save()
        selection = next
        announce("Removed \(rowTitle(item))")
    }

    private func resetMenu() {
        store.settings.customMenus.removeAll { $0.menu == menu }
        selection = nil
        load()
        announce("\(menu) is as built in")
    }

    private func resetAll() {
        store.settings.customMenus = []
        selection = nil
        load()
        announce("Every menu is as built in")
    }

    // MARK: Files

    private static let fileType = UTType(filenameExtension: MenuFile.fileExtension) ?? .json

    private func exportMenus() {
        let panel = NSSavePanel()
        panel.title = "Export Menus"
        panel.nameFieldStringValue = "Basil menus.\(MenuFile.fileExtension)"
        panel.allowedContentTypes = [Self.fileType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try MenuFile(menus: store.settings.customMenus).encoded().write(to: url, options: .atomic)
            let n = store.settings.customMenus.count
            announce(n == 1 ? "Exported 1 menu" : "Exported \(n) menus")
        } catch {
            importError = error.localizedDescription
        }
    }

    private func importMenus() {
        let panel = NSOpenPanel()
        panel.title = "Import Menus"
        panel.allowedContentTypes = [Self.fileType, .json]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try MenuFile.read(Data(contentsOf: url))
            var list = store.settings.customMenus.filter { mine in !file.menus.contains { $0.menu == mine.menu } }
            list += file.menus
            store.settings.customMenus = list
            selection = nil
            load()
            let names = file.menus.map(\.menu).joined(separator: ", ")
            announce(file.menus.isEmpty ? "The file changes no menus" : "Imported \(names)")
        } catch {
            importError = error.localizedDescription
        }
    }

    private func announce(_ message: String) { Announcement.post(message) }
}

/// Add Command: every command of Basil, its plugins and the Start menu, filtered as you type,
/// with its key and whether the menu has it already. Return or Add puts it after the chosen item.
private struct AddCommandSheet: View {
    let registry: CommandRegistry
    let inMenu: Set<CommandID>
    let done: (CommandID?) -> Void
    @State private var filter = ""
    @State private var choice: CommandID?
    @FocusState private var filterFocused: Bool

    private var commands: [CommandRegistry.Command] {
        let text = filter.trimmingCharacters(in: .whitespaces)
        return registry.allCommands
            .filter { text.isEmpty || $0.title.localizedCaseInsensitiveContains(text) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add Command").font(.headline).accessibilityAddTraits(.isHeader)
            TextField("Filter", text: $filter, prompt: Text("Type part of a command's name"))
                .accessibilityLabel("Filter")
                .focused($filterFocused)
                .onSubmit { if choice == nil { choice = commands.first?.id }; if choice != nil { done(choice) } }
            List(selection: $choice) {
                ForEach(commands, id: \.id) { command in
                    Text(spoken(command))
                        .tag(command.id)
                        .accessibilityLabel(spoken(command))
                }
            }
            .accessibilityLabel("Commands")
            .frame(minHeight: 320)
            HStack {
                Spacer()
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Add") { done(choice) }.keyboardShortcut(.defaultAction).disabled(choice == nil)
            }
        }
        .padding()
        .frame(width: 520)
        .onAppear { filterFocused = true }
        .onChange(of: filter) { choice = commands.first?.id }
    }

    /// "Copy, F5"; "Pack, Option+F5, already in this menu".
    private func spoken(_ command: CommandRegistry.Command) -> String {
        var parts = [command.title] + registry.chords(for: command.id).map(\.description)
        if inMenu.contains(command.id) { parts.append("already in this menu") }
        return parts.joined(separator: ", ")
    }
}
