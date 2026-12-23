import AppKit
import BasilCore
import BasilVFS
import BasilIntegrations
import BasilPlugins
import BasilUsage
import ServiceManagement
import SwiftUI

/// The sections of Settings, in the sidebar's order: the app, how the panes look, moving around,
/// working with files, tools, then what the user makes their own (sounds, keys, menus, plugins).
public enum SettingsTab: String, Hashable, Sendable, CaseIterable {
    case general, display, views, themes, navigation, bookmarks, operations, confirmations, search, editing, sounds, keys, menus, startMenu, plugins

    var title: String {
        switch self {
        case .general: "General"
        case .views: "Views and Columns"
        case .display: "Display"
        case .navigation: "Navigation and Selection"
        case .search: "Search and Disk Usage"
        case .bookmarks: "Bookmarks"
        case .startMenu: "Start Menu"
        case .menus: "Menus"
        case .operations: "File Operations"
        case .confirmations: "Confirmations"
        case .editing: "Editor and Terminal"
        case .sounds: "Sounds and Speech"
        case .keys: "Keys"
        case .plugins: "Plugins"
        case .themes: "Themes"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigation {
    var tab: SettingsTab = .general
}

/// The settings window (Cmd+,). One shared window; `show(tab:)` brings it forward on a tab.
@MainActor
public final class SettingsWindowController: NSWindowController {
    private static var shared: SettingsWindowController?
    private let navigation = SettingsNavigation()
    /// The commands whose keys the Keys tab changes (set by the main window).
    static var commands: CommandRegistry?
    /// Runs a command in the main window (Try It in Start Menu; set by the main window).
    static var runCommand: ((CommandID) -> Void)?
    /// Check for Updates Now in General (set by the main window).
    static var checkForUpdates: (() -> Void)?
    /// The search index's status and Rebuild in Search and Disk Usage (set by the main window).
    static var searchIndex: SearchIndexStatus?
    /// The plugins for the Plugins tab (set by the main window).
    static var plugins: PluginManager?
    /// Disk Usage's saved scans for Search and Disk Usage (set by the main window).
    static var savedScans: UsageSnapshotStore?
    /// Called after Settings deleted every saved scan, so an open Disk Usage window forgets them.
    static var savedScansDeleted: (() -> Void)?

    public static func show(settings: SettingsStore, tab: SettingsTab = .general) {
        let controller = shared ?? SettingsWindowController(settings: settings)
        shared = controller
        controller.navigation.tab = tab
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init(settings: SettingsStore) {
        let window = SettingsNSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1300, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Basil Settings"
        window.basilAutosave("BasilSettingsWindow")
        window.contentMinSize = NSSize(width: 1000, height: 520)
        super.init(window: window)
        let keys = Self.commands.map { KeysModel(registry: $0) }
        // The sidebar and the chosen section side by side in an AppKit split view. Neither the split
        // view nor the hosting views are accessibility groups: VoiceOver finds the two scroll areas
        // (sections and the chosen section) right in the window.
        let sidebar = SettingsSidebarController(navigation: navigation, keys: keys)
        let detail = UngroupedHostingController(rootView: SettingsView(store: settings, navigation: navigation, keys: keys))
        let split = NSSplitViewController()
        split.splitView.isVertical = true
        split.splitView.dividerStyle = .thin
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 260
        sidebarItem.canCollapse = false
        sidebarItem.holdingPriority = .init(260)
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(NSSplitViewItem(viewController: detail))
        split.splitView.setAccessibilityElement(false)
        window.contentViewController = split
        window.initialFirstResponder = sidebar.table
        window.autorecalculatesKeyViewLoop = true
        if !window.setFrameUsingName("BasilSettingsWindow") { window.center() }
        // A frame saved before a tab was added can be too narrow for all tabs.
        let content = window.contentRect(forFrameRect: window.frame)
        if content.width < window.contentMinSize.width {
            window.setContentSize(NSSize(width: window.contentMinSize.width, height: max(content.height, window.contentMinSize.height)))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Hosts SwiftUI without a group of its own around it: VoiceOver otherwise had to enter an unnamed
/// group before it reached the scroll area with the settings.
final class UngroupedHostingView<Content: View>: NSHostingView<Content> {
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { nil }
}

final class UngroupedHostingController<Content: View>: NSViewController {
    private let rootView: Content
    init(rootView: Content) {
        self.rootView = rootView
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func loadView() {
        view = UngroupedHostingView(rootView: rootView)
    }
}

/// Cmd+W closes the settings window. The main menu has no Close item, because Cmd+W must not
/// close the main window (that would quit the app).
final class SettingsNSWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // While a key is being recorded, every key goes to the recorder (Cmd+W too).
        if let recorder = firstResponder as? KeyRecorderView, recorder.isRecording {
            return recorder.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The sections of Settings: an AppKit table, so VoiceOver treats it as a list it can interact
/// with, and interacting with it gives it the keyboard focus (Up and Down then move between the
/// sections at once, like the sidebar of System Settings). The SwiftUI sidebar before took the
/// keyboard focus only from a click or VO+Space. Tab goes into the section. The selected row is
/// drawn by Basil: the system draws it white on the accent colour, under 4.5 to 1; here it is
/// the cursor colours (5.8 to 1 and more).
final class SettingsSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let navigation: SettingsNavigation
    private let sections: [SettingsTab]
    let table = SettingsSidebarTable()

    init(navigation: SettingsNavigation, keys: KeysModel?) {
        self.navigation = navigation
        self.sections = SettingsView.sections(keys: keys)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Section"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 0, height: 2)
        // Theme colours on an opaque background: on the sidebar's translucent material the
        // accessibility audit misreads the text's contrast.
        table.backgroundColor = Theme.paneBackground
        table.focusRingType = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Categories")
        table.setAccessibilityIdentifier("settings.sections")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.paneBackground
        scroll.contentInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        scroll.automaticallyAdjustsContentInsets = false
        // The table speaks for the sections; its scroll area would only be one more stop.
        scroll.setAccessibilityElement(false)
        view = scroll
        selectCurrentTab()
        followNavigation()
        table.afterReload = { [weak self] in self?.selectCurrentTab() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(table)
    }

    /// `SettingsWindowController.show(tab:)` changes the tab from outside.
    private func followNavigation() {
        withObservationTracking { _ = navigation.tab } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.selectCurrentTab()
                    self?.followNavigation()
                }
            }
        }
    }

    private func selectCurrentTab() {
        guard let row = sections.firstIndex(of: navigation.tab), row != table.selectedRow else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sections.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("SectionCell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? SettingsSidebarCell ?? SettingsSidebarCell(identifier: id)
        cell.textField?.stringValue = sections[row].title
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SettingsSidebarRowView()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // A reload (Theme.apply reloads every table) must not change the section.
        guard !table.isReloading else { return }
        let row = table.selectedRow
        guard row >= 0, row < sections.count, navigation.tab != sections[row] else { return }
        navigation.tab = sections[row]
    }
}

final class SettingsSidebarTable: NSTableView {
    // Keyboard focus in the sidebar: VoiceOver's "keyboard focus follows the VoiceOver cursor"
    // puts it here when the VoiceOver cursor enters the list.
    override var acceptsFirstResponder: Bool { true }

    private(set) var isReloading = false
    /// Called after a reload puts the current section back.
    var afterReload: (() -> Void)?

    override func reloadData() {
        isReloading = true
        super.reloadData()
        isReloading = false
        afterReload?()
    }
}

final class SettingsSidebarCell: NSTableCellView {
    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.textColor = Theme.text
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { textField?.textColor = backgroundStyle == .emphasized ? Theme.cursorText : Theme.text }
    }
}

/// The selected section in the cursor colour, also while the focus is in the section.
final class SettingsSidebarRowView: NSTableRowView {
    // Rows are always operable; without this, accessibility reports them as disabled.
    override func isAccessibilityEnabled() -> Bool { true }

    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Theme.cursorBackground.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}

extension EnvironmentValues {
    /// The title of the Settings section being shown, for its form's scroll area.
    @Entry var settingsSection = ""
}

extension View {
    /// A Settings section's form. Its scroll area is named after the section, so VoiceOver says
    /// "Display, scroll area" instead of a bare "scroll area".
    func settingsForm() -> some View {
        modifier(SettingsFormStyle())
    }
}

private struct SettingsFormStyle: ViewModifier {
    @Environment(\.settingsSection) private var section

    func body(content: Content) -> some View {
        content
            .formStyle(.grouped)
            .accessibilityLabel(section)
    }
}

/// The chosen section of Settings.
struct SettingsView: View {
    @Bindable var store: SettingsStore
    @Bindable var navigation: SettingsNavigation
    let keys: KeysModel?

    static func sections(keys: KeysModel?) -> [SettingsTab] {
        SettingsTab.allCases.filter { tab in
            switch tab {
            case .keys, .startMenu, .menus: keys != nil
            case .plugins: SettingsWindowController.plugins != nil
            case .search: SettingsWindowController.searchIndex != nil || SettingsWindowController.savedScans != nil
            default: true
            }
        }
    }

    var body: some View {
        section(navigation.tab)
            .environment(\.settingsSection, navigation.tab.title)
            .padding()
            .frame(minWidth: 800, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
    }

    @ViewBuilder
    private func section(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralSettings(store: store)
        case .views: ViewsSettings(store: store)
        case .display: DisplaySettings(store: store)
        case .navigation: NavigationSettings(store: store)
        case .search:
            Form {
                if let index = SettingsWindowController.searchIndex {
                    Section("Search index") { SearchIndexSettings(store: store, index: index) }
                }
                if let scans = SettingsWindowController.savedScans {
                    Section("Disk Usage") { SavedScansSettings(store: store, scans: scans) }
                }
            }
            .settingsForm()
        case .bookmarks: BookmarkSettings(store: store)
        case .startMenu: if let keys { StartMenuSettings(store: store, keys: keys) }
        case .menus: if let keys { MenuSettings(store: store, keys: keys) }
        case .operations: OperationSettings(store: store)
        case .confirmations: ConfirmationSettings(store: store)
        case .editing: EditorSettings(store: store)
        case .sounds: FeedbackSettingsView(store: store)
        case .keys: if let keys { KeySettings(model: keys) }
        case .plugins: if let plugins = SettingsWindowController.plugins { PluginSettings(manager: plugins) }
        case .themes: ThemeSettings(store: store)
        }
    }
}

/// General: updates and the administrator helper.
struct GeneralSettings: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section("Updates") {
                Toggle(isOn: $store.settings.checkForUpdates) { ControlLabel("Check for updates automatically") }
                    .accessibilityLabel("Check for updates automatically")
                Text("Basil looks for a new release on GitHub when it starts and once a day, and asks before installing it. Basil > Check for Updates... looks at any time.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                if let check = SettingsWindowController.checkForUpdates {
                    Button("Check for Updates Now") { check() }
                }
            }
            Section("Administrator helper") { AdministratorHelperSettings() }
        }
        .settingsForm()
    }
}

/// Search and Disk Usage: Disk Usage's saved scans (Option+Shift+F7), with a button that deletes them all.
struct SavedScansSettings: View {
    @Bindable var store: SettingsStore
    let scans: UsageSnapshotStore
    /// nil while counting.
    @State private var totals: (count: Int, bytes: Int64)?
    @State private var confirming = false

    var body: some View {
        Text("Disk Usage (Option+Shift+F7) keeps the last 10 scans of each folder, so its Changes tab can show what grew or shrank since then.")
            .font(.callout)
            .foregroundStyle(Theme.secondaryTextColor)
        HStack {
            Text(summary)
                .accessibilityLabel(summary)
                .accessibilityIdentifier("settings.savedScans")
            Spacer()
            Button("Delete All Saved Scans...") { confirming = true }
                .disabled((totals?.count ?? 0) == 0)
        }
        .task { await count() }
        .alert("Delete all saved scans?", isPresented: $confirming) {
            Button("Delete All Saved Scans", role: .destructive) { deleteAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disk Usage forgets every earlier scan of every folder, and its Changes tab starts over with the next scan.")
        }
    }

    private var summary: String {
        guard let totals else { return "Counting saved scans" }
        if totals.count == 0 { return "No saved scans" }
        return "\(totals.count.formatted()) saved scan\(totals.count == 1 ? "" : "s"), \(store.formatters.size.string(totals.bytes))"
    }

    private func count() async {
        let scans = scans
        totals = await Task.detached(priority: .utility) { scans.totals() }.value
    }

    private func deleteAll() {
        let scans = scans
        Task {
            await Task.detached(priority: .utility) { scans.deleteAll() }.value
            SettingsWindowController.savedScansDeleted?()
            totals = (0, 0)
            Announcement.post("Saved scans deleted")
        }
    }
}

// MARK: - Views and columns

struct ViewsSettings: View {
    @Bindable var store: SettingsStore
    @State private var viewID = ListView.full.id
    @State private var selectedColumn: ColumnID?

    private var viewIndex: Int? { store.settings.views.firstIndex { $0.id == viewID } }
    private var currentView: ListView? { viewIndex.map { store.settings.views[$0] } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                // A Picker's own label outside a Form fails the dark-mode contrast audit; the separate
                // text is hidden from VoiceOver, which reads the picker's label instead.
                Text("View").accessibilityHidden(true)
                Picker("View", selection: $viewID) {
                    ForEach(store.settings.views) { view in Text(view.name).tag(view.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                Button("New View", action: newView)
                Button("Delete View", action: deleteView)
                    .disabled(currentView?.isBuiltin ?? true)
            }
            if let index = viewIndex, !store.settings.views[index].isBuiltin {
                TextField("View name", text: $store.settings.views[index].name)
                    .frame(maxWidth: 280)
            }

            Text("Columns")
                .font(.headline)
            Text("Checked columns are shown, in this order. The Name column is always shown.")
                .font(.callout)
                .foregroundStyle(Theme.secondaryTextColor)

            if let index = viewIndex {
                List(selection: $selectedColumn) {
                    ForEach(store.settings.views[index].columns, id: \.id) { spec in
                        columnRow(spec, viewIndex: index)
                    }
                }
                .accessibilityLabel("Columns")
                .frame(minHeight: 200)

                HStack {
                    Button("Move Up") { moveSelected(by: -1) }
                        .disabled(!canMove(by: -1))
                    Button("Move Down") { moveSelected(by: 1) }
                        .disabled(!canMove(by: 1))
                    Menu("Add Column") {
                        ForEach(availableColumns, id: \.id) { def in
                            Button(def.fullTitle) { addColumn(def.id) }
                        }
                    }
                    .disabled(availableColumns.isEmpty)
                    .fixedSize()
                    Button("Remove Column", action: removeSelected)
                        .disabled(selectedColumn == nil || selectedColumn == .name)
                }
            }
            Spacer()
        }
    }

    @ViewBuilder
    private func columnRow(_ spec: ColumnSpec, viewIndex index: Int) -> some View {
        let title = ColumnCatalog.definition(spec.id)?.fullTitle ?? spec.id.rawValue
        Toggle(title, isOn: Binding(
            get: { spec.id == .name || spec.isVisible },
            set: { newValue in
                if let i = store.settings.views[index].columns.firstIndex(where: { $0.id == spec.id }) {
                    store.settings.views[index].columns[i].isVisible = newValue
                }
            }
        ))
        .disabled(spec.id == .name)
        .tag(spec.id)
        .accessibilityAction(named: "Move Up") { selectedColumn = spec.id; moveSelected(by: -1) }
        .accessibilityAction(named: "Move Down") { selectedColumn = spec.id; moveSelected(by: 1) }
    }

    private var availableColumns: [ColumnDefinition] {
        guard let view = currentView else { return [] }
        return ColumnCatalog.all.filter { def in !view.columns.contains { $0.id == def.id } }
    }

    private func canMove(by offset: Int) -> Bool {
        guard let view = currentView, let selected = selectedColumn,
              let i = view.columns.firstIndex(where: { $0.id == selected }) else { return false }
        return view.columns.indices.contains(i + offset)
    }

    private func moveSelected(by offset: Int) {
        guard let index = viewIndex, let selected = selectedColumn,
              let i = store.settings.views[index].columns.firstIndex(where: { $0.id == selected }),
              store.settings.views[index].columns.indices.contains(i + offset) else { return }
        store.settings.views[index].columns.swapAt(i, i + offset)
        let title = ColumnCatalog.definition(selected)?.fullTitle ?? selected.rawValue
        announce("\(title) moved to position \(i + offset + 1)")
    }

    private func addColumn(_ id: ColumnID) {
        guard let index = viewIndex else { return }
        store.settings.views[index].columns.append(ColumnSpec(id))
        selectedColumn = id
    }

    private func removeSelected() {
        guard let index = viewIndex, let selected = selectedColumn, selected != .name else { return }
        store.settings.views[index].columns.removeAll { $0.id == selected }
        selectedColumn = nil
    }

    private func newView() {
        let count = store.settings.views.filter { !$0.isBuiltin }.count
        let view = ListView(id: UUID().uuidString, name: "Custom \(count + 1)", columns: ListView.full.columns)
        store.settings.views.append(view)
        viewID = view.id
    }

    private func deleteView() {
        guard let view = currentView, !view.isBuiltin else { return }
        store.settings.views.removeAll { $0.id == view.id }
        viewID = ListView.full.id
    }
}

// MARK: - Display

struct DisplaySettings: View {
    @Bindable var store: SettingsStore
    @State private var customPattern = ""

    private static let customTag = "\u{0}custom"

    var body: some View {
        Form {
            Section("Size column") {
                Picker("Unit", selection: $store.settings.size.unit) {
                    ForEach(SizeUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("1 KB equals", selection: $store.settings.size.base) {
                    Text("1024 bytes").tag(1024)
                    Text("1000 bytes").tag(1000)
                }
                Text("Examples: \(examples)")
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Date column") {
                Picker("Date format", selection: datePresetBinding) {
                    ForEach(DateFormatSettings.presets, id: \.pattern) { Text($0.title).tag($0.pattern) }
                    Text("Custom").tag(Self.customTag)
                }
                if isCustomPattern {
                    TextField("Pattern, for example yyyy-MM-dd", text: Binding(
                        get: { store.settings.date.datePattern },
                        set: { store.settings.date.datePattern = $0 }
                    ))
                    Text("Letters: yyyy year, MM month, dd day, MMM month name, EEE weekday.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                Picker("Time", selection: $store.settings.date.time) {
                    ForEach(TimeFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle(isOn: $store.settings.date.relative) { ControlLabel("Relative dates in the last week") }
                    .accessibilityLabel("Relative dates in the last week")
                Text("When on, dates in the last week read like 5 minutes ago, 3 hours ago or 2 days ago.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                Text("Example: \(store.formatters.date(Date().addingTimeInterval(-300))), \(store.formatters.date(Date().addingTimeInterval(-30 * 86_400)))")
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Lists") {
                Toggle(isOn: $store.settings.foldersFirst) { ControlLabel("Folders on top") }
                    .accessibilityLabel("Folders on top")
                Toggle(isOn: $store.settings.showHidden) { ControlLabel("Show hidden files") }
                    .accessibilityLabel("Show hidden files")
                Text("These are the defaults for every pane tab. View Options (Cmd+J) changes them, the columns, sorting and the formats above for one tab.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
        }
        .settingsForm()
    }

    private var examples: String {
        let f = store.settings.size
        return [512, 1_536, 5_242_880, 3_221_225_472].map { f.string(Int64($0)) }.joined(separator: ", ")
    }

    private var isCustomPattern: Bool {
        !DateFormatSettings.presets.contains { $0.pattern == store.settings.date.datePattern }
            || customPattern == Self.customTag
    }

    private var datePresetBinding: Binding<String> {
        Binding(
            get: { isCustomPattern ? Self.customTag : store.settings.date.datePattern },
            set: { newValue in
                if newValue == Self.customTag {
                    customPattern = Self.customTag
                } else {
                    customPattern = ""
                    store.settings.date.datePattern = newValue
                }
            }
        )
    }
}

// MARK: - Navigation

struct NavigationSettings: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section("Volumes") {
                Toggle(isOn: $store.settings.goToRootOnVolumeSwitch) { ControlLabel("Go to the root when choosing a volume") }
                    .accessibilityLabel("Go to the root when choosing a volume")
                Text("When off, choosing a volume from the drive menu returns to the last folder you visited on it.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Selection") {
                Toggle(isOn: $store.settings.spaceCalculatesFolderSizes) { ControlLabel("Space calculates folder sizes") }
                    .accessibilityLabel("Space calculates folder sizes")
                Text("When on, selecting a folder with Space also calculates its size, like Cmd+Shift+S.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                Toggle(isOn: $store.settings.invertIncludesFolders) { ControlLabel("Invert Selection also inverts folders") }
                    .accessibilityLabel("Invert Selection also inverts folders")
                Text("When off, Invert Selection (Numpad Multiply) changes only files and leaves selected folders selected, like Total Commander.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
        }
        .settingsForm()
    }
}

/// Basil's own filename indexes (Find Files): which volumes, what each is doing, Rebuild, and how
/// often network volumes are scanned again.
struct SearchIndexSettings: View {
    @Bindable var store: SettingsStore
    let index: SearchIndexStatus

    var body: some View {
        Text("Find Files finds names at once on the volumes ticked here. Each index is built in the background and kept up to date while Basil runs; changes made while Basil was closed or the disk was not connected are read when it is back. Network volumes also see changes made from other computers only when they are scanned again.")
            .font(.callout)
            .foregroundStyle(Theme.secondaryTextColor)
        ForEach(index.rows) { row in
            let title = Self.title(row)
            Toggle(isOn: Binding(get: { index.isOn(row) }, set: { index.set(row, on: $0) })) { ControlLabel(title) }
                .accessibilityLabel(title)
            HStack {
                Text(row.status)
                    .accessibilityLabel(row.status)
                    .accessibilityIdentifier("settings.indexStatus." + (row.id == "boot" ? "boot" : row.name))
                Spacer()
                Button("Rebuild Index") { index.rebuild(row) }
                    .accessibilityLabel("Rebuild Index of \(row.name)")
                    .disabled(!index.isOn(row) || !row.isMounted)
            }
        }
        Stepper(value: $store.settings.networkIndexRescanHours, in: 1...168) {
            ControlLabel("Scan network volumes again every \(store.settings.networkIndexRescanHours) hours")
        }
        .accessibilityLabel("Scan network volumes again every \(store.settings.networkIndexRescanHours) hours")
    }

    static func title(_ row: SearchIndexStatus.Row) -> String {
        if row.id == "boot" { return "\(row.name), startup disk" }
        var title = row.name
        if row.isNetwork { title += ", network volume" }
        if !row.isMounted { title += ", not mounted" }
        return title
    }
}

// MARK: - File operations

struct OperationSettings: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section("Progress") {
                Toggle(isOn: $store.settings.showProgressWindow) { ControlLabel("Show a progress window for operations") }
                    .accessibilityLabel("Show a progress window for operations")
                Text("Like Total Commander: a running copy, move, delete, pack or test shows its progress in a window with Background, Pause and Cancel. Background hides it; the operation keeps running in the queue (Cmd+Shift+J).")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Copy and move") {
                Toggle(isOn: $store.settings.secureCopy) { ControlLabel("Secure copy and move") }
                    .accessibilityLabel("Secure copy and move")
                Text("On: Basil copies into a temporary file, checks afterwards whether the source changed during the copy and copies the changed parts again, flushes to disk, then renames the file into place. A move deletes the source only when its copy is complete. Off (default): copying works like Total Commander and writes straight to the target. A file that is still being written can then be copied incomplete.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                Toggle(isOn: $store.settings.verifyCopies) { ControlLabel("Verify copies by reading the destination back") }
                    .accessibilityLabel("Verify copies by reading the destination back")
                Text("Reads every copied file again and compares it with what was read from the source. Slower; off by default. Applies to copy and move.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                Stepper(value: $store.settings.unstableSourceRetries, in: 0...10) {
                    ControlLabel("Retries when a file changes during copying: \(store.settings.unstableSourceRetries)")
                }
                .accessibilityLabel("Retries when a file changes during copying")
                .accessibilityValue("\(store.settings.unstableSourceRetries)")
                Text("Secure mode only. A file that is still being written is read again this many times, waiting longer each time, before Basil asks what to do.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Archives") {
                Toggle(isOn: $store.settings.packMacMetadata) { ControlLabel("Store macOS metadata in archives") }
                    .accessibilityLabel("Store macOS metadata in archives")
                Text("Packing zip and tar archives keeps extended attributes, Finder tags and resource forks, the way Finder does (zip archives get a __MACOSX folder, which other systems show as extra files). Basil restores them when extracting. On by default.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
        }
        .settingsForm()
    }
}

// MARK: - Confirmations

/// Which questions Basil asks before it acts, like Total Commander's confirmation options.
struct ConfirmationSettings: View {
    @Bindable var store: SettingsStore

    var body: some View {
        Form {
            Section("Deleting") {
                Toggle(isOn: $store.settings.confirmTrash) { ControlLabel("Ask before moving items to the Trash") }
                    .accessibilityLabel("Ask before moving items to the Trash")
                Text("F8, Forward Delete, Move to Trash in the menus, the context menu and the command palette, and Disk Usage. Off: the items go to the Trash at once; Finder's Put Back still brings them back. On by default.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                Toggle(isOn: $store.settings.confirmPermanentDelete) { ControlLabel("Ask before deleting items permanently") }
                    .accessibilityLabel("Ask before deleting items permanently")
                Text("Shift+F8, Delete Permanently, deleting inside archives, on servers and on shares without a Trash. Off: the items are deleted at once and cannot be brought back. On by default. Emptying the Trash in Disk Usage always asks, and so do plugins that want to delete.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Copying") {
                Toggle(isOn: $store.settings.confirmDuplicate) { ControlLabel("Ask before duplicating several items") }
                    .accessibilityLabel("Ask before duplicating several items")
                Text("Shift+F5 with more than one item selected. One item is always duplicated at once. On by default.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
            }
            Section("Unencrypted connections") {
                Text("Basil warns before connecting to a server without encryption (plain FTP, WebDAV over HTTP, S3 over HTTP). Servers you chose not to be warned about again:")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                if store.settings.unencryptedAccepted.isEmpty {
                    Text("None")
                }
                ForEach(store.settings.unencryptedAccepted, id: \.self) { server in
                    HStack {
                        Text(server)
                        Spacer()
                        Button("Warn Again") { store.settings.unencryptedAccepted.removeAll { $0 == server } }
                            .accessibilityLabel("Warn again about \(server)")
                    }
                }
            }
        }
        .settingsForm()
    }
}

/// The administrator helper's state, installing (or updating) and removing it.
struct AdministratorHelperSettings: View {
    @State private var status = HelperInstallation.statusText
    @State private var message = ""
    @State private var working = false

    private var state: HelperInstallation.State { HelperInstallation.state() }

    var body: some View {
        Text("Administrator helper: \(status)")
            .accessibilityIdentifier("settings.helperStatus")
        Text("Copying, moving, deleting and measuring items you may not change or read as yourself asks for an administrator password and works through a helper that runs as the system administrator. Install it here, or let Basil ask the first time it is needed. It goes into the Library folder of the startup disk, which also needs an administrator password. macOS lists it under Allow in the Background in System Settings, where it must stay on. New items made this way belong to the system administrator (root).")
            .font(.callout)
            .foregroundStyle(Theme.secondaryTextColor)
        HStack {
            Button(state == .outdated ? "Update Helper" : "Install Helper") {
                working = true
                Task { @MainActor in
                    let result = await HelperInstallation.installFromSetup()
                    finished(result.message)
                }
            }
            .disabled(working || !(state == .notInstalled || state == .outdated))
            Button("Remove Helper") {
                working = true
                Task { @MainActor in
                    let message: String
                    do {
                        try await HelperInstallation.remove()
                        message = "The helper was removed."
                    } catch is PrivilegedAccessDeclined {
                        message = "The helper was not removed."
                    } catch {
                        message = "The helper could not be removed: \(error.localizedDescription)"
                    }
                    finished(message)
                }
            }
            .disabled(working || !(state == .current || state == .outdated))
            Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
        }
        if !message.isEmpty { Text(message) }
    }

    private func finished(_ message: String) {
        working = false
        self.message = message
        status = HelperInstallation.statusText
        Announcement.post(message)
    }
}

// MARK: - Editor and terminal

struct EditorSettings: View {
    @Bindable var store: SettingsStore
    @State private var ruleID: UUID?
    @State private var appIndex: Int?

    private var editorName: String {
        store.settings.editorAppPath.map(EditorLauncher.displayName(ofApp:)) ?? "System default"
    }

    private var ruleIndex: Int? { ruleID.flatMap { id in store.settings.editorRules.firstIndex { $0.id == id } } }

    var body: some View {
        // The rule lists stay outside the grouped Form: a List inside a Form fails the accessibility audit.
        HStack(alignment: .top, spacing: 16) {
            Form {
                Section("Editor") {
                    Text("Editor: \(editorName)")
                    HStack {
                        Button("Choose Editor...") { if let path = chooseApp(title: "Choose Editor") { store.settings.editorAppPath = path } }
                        Button("Use System Default") { store.settings.editorAppPath = nil }
                            .disabled(store.settings.editorAppPath == nil)
                    }
                    Text("F4 edits the file under the cursor and Shift+F4 creates a file and opens it. Files that match a rule open with that rule's apps, all others in this editor. System default opens each file in the app macOS uses for its type, and files no app opens in TextEdit.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                Section("Terminal") {
                    Picker("Terminal", selection: $store.settings.terminalID) {
                        ForEach(terminals, id: \.id) { terminal in Text(terminal.name).tag(terminal.id) }
                    }
                    if store.settings.terminalID == TerminalCatalog.custom.id {
                        TextField("Command", text: $store.settings.terminalCommand, prompt: Text("open -a Terminal {dir}"))
                            .accessibilityLabel("Command")
                    }
                    Text("Cmd+Shift+T opens the terminal in the current pane's folder. A custom command runs in the shell; {dir} is replaced by the folder path.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                Section("Command line") {
                    Picker("Shell", selection: shellChoice) {
                        Text("Login shell (\((ShellCommand.loginShell as NSString).lastPathComponent))").tag("")
                        ForEach(shells, id: \.self) { path in Text(path).tag(path) }
                        Text("Other").tag(Self.otherShell)
                    }
                    .accessibilityLabel("Shell")
                    if customShell {
                        TextField("Shell path", text: $store.settings.commandLineShell, prompt: Text("/opt/homebrew/bin/fish"))
                            .accessibilityLabel("Shell path")
                    }
                    Text("Commands typed in a pane's command line run as shell -l -c command, so the shell's login configuration is read (fish: config.fish and conf.d, with its functions and abbreviations defined there). They run without a terminal: parts of the configuration that only apply to interactive shells, key bindings and prompts are left out.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
            }
            .settingsForm()
            .frame(maxWidth: 480)

            VStack(alignment: .leading, spacing: 8) {
                Text("Editors by file pattern")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                rulesList
                HStack {
                    Button("Add Rule", action: addRule)
                    Button("Move Up") { moveRule(by: -1) }.disabled(ruleIndex == nil)
                    Button("Move Down") { moveRule(by: 1) }.disabled(ruleIndex == nil)
                    Button("Remove Rule", action: removeRule).disabled(ruleIndex == nil)
                }
                if let i = ruleIndex { ruleEditor(i) }
                Text(verbatim: "Patterns work as in the quick filter. For example, *.txt;*.md matches both types, and names after | are left out. The first matching rule wins. With one app, F4 opens it directly. With several, F4 shows a menu.")
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 10)
        }
    }

    private static let otherShell = "other"
    @State private var otherChosen = false

    /// Shells found on this Mac (a path not among them shows as Other).
    private var shells: [String] { ShellCommand.installedShells() }

    private var customShell: Bool {
        otherChosen || (!store.settings.commandLineShell.isEmpty && !shells.contains(store.settings.commandLineShell))
    }

    private var shellChoice: Binding<String> {
        Binding(
            get: { customShell ? Self.otherShell : store.settings.commandLineShell },
            set: { choice in
                otherChosen = choice == Self.otherShell
                if !otherChosen { store.settings.commandLineShell = choice }
            })
    }

    /// Installed terminals, plus the chosen one even when it is not installed (so the picker shows it).
    private var terminals: [TerminalApp] {
        var list = TerminalCatalog.available
        if !list.contains(where: { $0.id == store.settings.terminalID }),
           let chosen = TerminalCatalog.terminal(id: store.settings.terminalID) {
            list.insert(chosen, at: 0)
        }
        return list
    }

    private func describe(_ rule: EditorRule) -> String {
        let patterns = rule.patterns.trimmingCharacters(in: .whitespaces).isEmpty ? "No patterns" : rule.patterns
        let apps = rule.apps.isEmpty ? "no apps" : rule.apps.map(EditorLauncher.displayName(ofApp:)).joined(separator: ", ")
        return "\(patterns): \(apps)"
    }

    private var rulesList: some View {
        List(selection: $ruleID) {
            ForEach(store.settings.editorRules) { rule in
                Text(describe(rule))
                    .lineLimit(1)
                    .tag(rule.id)
                    .accessibilityAction(named: "Move Up") { ruleID = rule.id; moveRule(by: -1) }
                    .accessibilityAction(named: "Move Down") { ruleID = rule.id; moveRule(by: 1) }
                    .accessibilityAction(named: "Remove") { ruleID = rule.id; removeRule() }
            }
        }
        .frame(minHeight: 90)
        .accessibilityLabel("Editor rules")
        .onChange(of: ruleID) { appIndex = nil }
    }

    @ViewBuilder
    private func ruleEditor(_ i: Int) -> some View {
        TextField("Patterns", text: $store.settings.editorRules[i].patterns, prompt: Text(verbatim: "*.txt;*.md"))
            .accessibilityLabel("Patterns")
        let apps = store.settings.editorRules[i].apps
        List(selection: $appIndex) {
            ForEach(Array(apps.enumerated()), id: \.offset) { index, app in
                Text(EditorLauncher.displayName(ofApp: app))
                    .tag(index)
                    .accessibilityAction(named: "Move Up") { appIndex = index; moveApp(by: -1) }
                    .accessibilityAction(named: "Move Down") { appIndex = index; moveApp(by: 1) }
                    .accessibilityAction(named: "Remove") { appIndex = index; removeApp() }
            }
        }
        .frame(minHeight: 70)
        .accessibilityLabel("Apps for this rule")
        HStack {
            Button("Add App...") {
                guard let path = chooseApp(title: "Choose an App for \(store.settings.editorRules[i].patterns)") else { return }
                store.settings.editorRules[i].apps.append(path)
            }
            Button("Move App Up") { moveApp(by: -1) }.disabled(appIndex == nil)
            Button("Move App Down") { moveApp(by: 1) }.disabled(appIndex == nil)
            Button("Remove App", action: removeApp).disabled(appIndex == nil)
        }
    }

    private func addRule() {
        let rule = EditorRule(patterns: "")
        store.settings.editorRules.append(rule)
        ruleID = rule.id
    }

    private func moveRule(by offset: Int) {
        guard let i = ruleIndex, store.settings.editorRules.indices.contains(i + offset) else { return }
        store.settings.editorRules.swapAt(i, i + offset)
    }

    private func removeRule() {
        guard let i = ruleIndex else { return }
        store.settings.editorRules.remove(at: i)
        ruleID = nil
        announce("Rule removed")
    }

    private func moveApp(by offset: Int) {
        guard let r = ruleIndex, let a = appIndex,
              store.settings.editorRules[r].apps.indices.contains(a + offset) else { return }
        store.settings.editorRules[r].apps.swapAt(a, a + offset)
        appIndex = a + offset
    }

    private func removeApp() {
        guard let r = ruleIndex, let a = appIndex, store.settings.editorRules[r].apps.indices.contains(a) else { return }
        store.settings.editorRules[r].apps.remove(at: a)
        appIndex = nil
        announce("App removed")
    }

    private func chooseApp(title: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}

// MARK: - Bookmarks

struct BookmarkSettings: View {
    @Bindable var store: SettingsStore
    @State private var selection: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bookmarks appear in the locations menu (Cmd+D, Cmd+F1, Cmd+F2). Add one from that menu.")
                .font(.callout)
                .foregroundStyle(Theme.secondaryTextColor)
            List(selection: $selection) {
                ForEach($store.settings.bookmarks) { $bookmark in
                    HStack {
                        TextField("Name", text: $bookmark.name)
                            .frame(maxWidth: 200)
                        Text(bookmark.path.displayDescription)
                            .foregroundStyle(Theme.secondaryTextColor)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .tag(bookmark.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Move Up") { selection = bookmark.id; move(by: -1) }
                    .accessibilityAction(named: "Move Down") { selection = bookmark.id; move(by: 1) }
                    .accessibilityAction(named: "Remove") { selection = bookmark.id; remove() }
                }
            }
            .accessibilityLabel("Bookmarks")
            HStack {
                Button("Move Up") { move(by: -1) }.disabled(selection == nil)
                Button("Move Down") { move(by: 1) }.disabled(selection == nil)
                Button("Remove", action: remove).disabled(selection == nil)
            }
        }
    }

    private func move(by offset: Int) {
        guard let id = selection, let i = store.settings.bookmarks.firstIndex(where: { $0.id == id }),
              store.settings.bookmarks.indices.contains(i + offset) else { return }
        store.settings.bookmarks.swapAt(i, i + offset)
    }

    private func remove() {
        guard let id = selection else { return }
        store.settings.bookmarks.removeAll { $0.id == id }
        selection = nil
        announce("Bookmark removed")
    }
}

@MainActor
private func announce(_ message: String) {
    guard let window = NSApp.keyWindow else { return }
    Announcement.post(message)
}

// MARK: - Sounds and speech

/// Sound and speech per queue event. "Any operation" sets the defaults; each operation can
/// override any of its events.
struct FeedbackSettingsView: View {
    @Bindable var store: SettingsStore
    @State private var kind: OperationKind? = nil
    @State private var player = EventFeedbackPlayer()
    private let sounds = EventFeedbackPlayer.availableSounds()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                // See ViewsSettings: the separate text avoids the Picker label's audit failure.
                Text("Operation").accessibilityHidden(true)
                Picker("Operation", selection: $kind) {
                    Text("Any operation").tag(OperationKind?.none)
                    ForEach(OperationKindCatalog.all, id: \.kind) { info in
                        Text(info.name).tag(OperationKind?.some(info.kind))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 280)
            }
            Text("Placeholders for the spoken text: \(FeedbackText.placeholderHelp). Speech goes to VoiceOver when it is running, otherwise the system voice speaks.")
                .font(.callout)
                .foregroundStyle(Theme.secondaryTextColor)
            Form {
                Section("Progress") {
                    Toggle(isOn: $store.settings.progressSounds) { ControlLabel("Progress sounds") }
                        .accessibilityLabel("Progress sounds")
                    Text("A soft sound on every percent of the running operation, higher as it gets closer to the end.")
                        .font(.callout)
                        .foregroundStyle(Theme.secondaryTextColor)
                }
                ForEach(kind.map { OperationKindCatalog.info($0).outcomes } ?? QueueOutcome.allCases, id: \.self) { outcome in
                    Section(outcome.title) { editor(outcome) }
                }
            }
            .settingsForm()
        }
    }

    @ViewBuilder
    private func editor(_ outcome: QueueOutcome) -> some View {
        let label = outcome.title
        if let kind {
            let overridden = store.settings.feedback.override(for: kind, outcome) != nil
            Toggle(isOn: Binding(
                get: { !overridden },
                set: { useDefault in
                    let current = store.settings.feedback.feedback(for: kind, outcome)
                    store.settings.feedback.setOverride(useDefault ? nil : current, for: kind, outcome)
                }
            )) { ControlLabel("\(label): use the Any operation setting") }
            .accessibilityLabel("\(label): use the Any operation setting")
            if overridden { fields(outcome, label: label) }
        } else {
            fields(outcome, label: label)
        }
    }

    @ViewBuilder
    private func fields(_ outcome: QueueOutcome, label: String) -> some View {
        let feedback = binding(outcome)
        HStack {
            Picker("\(label) sound", selection: soundBinding(feedback)) {
                Text("None").tag("none")
                ForEach(sounds, id: \.self) { sound in
                    switch sound {
                    case .system(let name): Text(sound.title).tag("system:" + name)
                    case .file(let path): Text(sound.title).tag("file:" + path)
                    case .none: EmptyView()
                    }
                }
                if case .file(let path) = feedback.wrappedValue.sound, !sounds.contains(.file(path)) {
                    Text((path as NSString).lastPathComponent).tag("file:" + path)
                }
                Text("Choose File...").tag("choose")
            }
            Button("Play") { player.play(feedback.wrappedValue.sound) }
                .accessibilityLabel("Play \(label.lowercased()) sound")
                .disabled(feedback.wrappedValue.sound == .none)
        }
        Toggle(isOn: feedback.speak) { ControlLabel("\(label): speak") }
            .accessibilityLabel("\(label): speak")
        HStack {
            TextField("\(label) text", text: feedback.text)
            Button("Try") { player.speak(FeedbackText.render(feedback.wrappedValue.text, sample)) }
                .accessibilityLabel("Try \(label.lowercased()) text")
        }
    }

    private var sample: FeedbackValues {
        FeedbackValues(kind: OperationKindCatalog.info(kind ?? .copy), title: kind == .connect || kind == .disconnect ? "alice@example.com" : "Copy 3 items to Documents",
                       done: 2, total: 3, reason: "Permission denied")
    }

    private func binding(_ outcome: QueueOutcome) -> Binding<EventFeedback> {
        Binding(
            get: { store.settings.feedback.feedback(for: kind ?? .other, outcome) },
            set: { value in
                if let kind {
                    store.settings.feedback.setOverride(value, for: kind, outcome)
                } else {
                    store.settings.feedback.defaults[outcome.rawValue] = value
                }
            }
        )
    }

    private func soundBinding(_ feedback: Binding<EventFeedback>) -> Binding<String> {
        Binding(
            get: {
                switch feedback.wrappedValue.sound {
                case .none: "none"
                case .system(let name): "system:" + name
                case .file(let path): "file:" + path
                }
            },
            set: { tag in
                if tag == "none" {
                    feedback.wrappedValue.sound = .none
                } else if tag.hasPrefix("system:") {
                    feedback.wrappedValue.sound = .system(String(tag.dropFirst(7)))
                } else if tag.hasPrefix("file:") {
                    feedback.wrappedValue.sound = .file(String(tag.dropFirst(5)))
                } else if tag == "choose" {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.audio]
                    panel.message = "Choose a sound file"
                    if panel.runModal() == .OK, let url = panel.url {
                        feedback.wrappedValue.sound = .file(url.path)
                        player.play(.file(url.path))
                    }
                }
            }
        )
    }
}
