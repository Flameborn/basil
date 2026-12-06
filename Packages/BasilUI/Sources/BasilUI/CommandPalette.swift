import AppKit
import BasilCore

/// Cmd+Shift+P: every command (Basil's, plugins', Start menu entries) in a sheet, found by typing
/// part of its title, its key or its menu ("arch" finds Pack, Unpack, Test Archives). Up and Down
/// pick, Return runs, Escape closes. Recently run commands come first while nothing is typed.
/// Each row reads "Pack..., Option+F5, in Files, Archives".
@MainActor
final class CommandPaletteController: NSViewController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct Entry: Sendable, Equatable {
        let id: CommandID
        let title: String
        let keys: [String]
        /// Where the command is in the menu bar ("Files, Archives"), or "" when in no menu.
        let menu: String

        var spoken: String {
            ([title] + keys + (menu.isEmpty ? [] : ["in \(menu)"])).joined(separator: ", ")
        }
    }

    private let entries: [Entry]
    private let recent: [CommandID]
    private let announce: (String) -> Void
    var onRun: ((CommandID) -> Void)?
    var onClose: (() -> Void)?

    private let field = NSTextField()
    private let list = NSTableView()
    private let countLabel = NSTextField(labelWithString: "")
    private var shown: [Entry] = []
    private var lastAnnouncedCount: Int?
    private var announceTask: Task<Void, Never>?

    init(entries: [Entry], recent: [CommandID], announce: @escaping (String) -> Void) {
        self.entries = entries
        self.recent = recent
        self.announce = announce
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let title = NSTextField(labelWithString: "Run a command:")
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        field.placeholderString = "Part of a command's name, key or menu"
        field.setAccessibilityLabel("Command")
        field.setAccessibilityIdentifier("palette.field")
        field.delegate = self

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Command"))
        column.title = "Command"
        list.addTableColumn(column)
        list.headerView = nil
        list.rowHeight = Theme.rowHeight
        list.style = .plain
        list.dataSource = self
        list.delegate = self
        list.target = self
        list.doubleAction = #selector(listDoubleClicked)
        list.refusesFirstResponder = true
        list.setAccessibilityLabel("Commands")
        list.setAccessibilityIdentifier("palette.commands")
        let scroll = NSScrollView()
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        countLabel.textColor = Theme.secondaryText
        countLabel.setAccessibilityElement(false) // spoken through announcements instead

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancel.keyEquivalent = "\u{1b}"
        let run = NSButton(title: "Run", target: self, action: #selector(runClicked))
        run.keyEquivalent = "\r"
        let buttons = NSStackView(views: [countLabel, NSView(), cancel, run])
        buttons.orientation = .horizontal

        let stack = NSStackView(views: [title, field, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.heightAnchor.constraint(equalToConstant: 300),
            root.widthAnchor.constraint(equalToConstant: 620),
        ])
        view = root
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.initialFirstResponder = field
        view.window?.makeFirstResponder(field)
    }

    // MARK: Matching

    /// Every word typed must be found in the title, a key or the menu (no case). Titles that
    /// start with the text come first, then titles with a word starting with it, then the rest;
    /// in each group recently run commands first, then by title. Nothing typed: recent first.
    nonisolated static func filter(_ entries: [Entry], text: String, recent: [CommandID]) -> [Entry] {
        let query = text.trimmingCharacters(in: .whitespaces).lowercased()
        let rank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        func recency(_ e: Entry) -> Int { rank[e.id] ?? recent.count }
        let words = query.split(separator: " ").map(String.init)
        var scored: [(entry: Entry, score: Int)] = []
        for entry in entries {
            let title = entry.title.lowercased()
            let haystack = ([title] + entry.keys.map { $0.lowercased() } + [entry.menu.lowercased()]).joined(separator: " ")
            guard words.allSatisfy({ haystack.contains($0) }) else { continue }
            let score: Int
            if query.isEmpty { score = 0 }
            else if title.hasPrefix(query) { score = 0 }
            else if title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(words.first ?? "") }) { score = 1 }
            else { score = 2 }
            scored.append((entry, score))
        }
        return scored.sorted { a, b in
            if a.score != b.score { return a.score < b.score }
            if recency(a.entry) != recency(b.entry) { return recency(a.entry) < recency(b.entry) }
            return a.entry.title.localizedStandardCompare(b.entry.title) == .orderedAscending
        }.map(\.entry)
    }

    func controlTextDidChange(_ obj: Notification) { refresh() }

    private func refresh() {
        shown = Self.filter(entries, text: field.stringValue, recent: recent)
        list.reloadData()
        if !shown.isEmpty { list.selectRowIndexes([0], byExtendingSelection: false); list.scrollRowToVisible(0) }
        let count = shown.count
        countLabel.stringValue = commandCount(count)
        announceTask?.cancel()
        guard !field.stringValue.isEmpty else { return }
        // Once typing pauses, and only when the number changed: the count, then the first match.
        announceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled, self.lastAnnouncedCount != count else { return }
            self.lastAnnouncedCount = count
            self.announce(count == 0 ? "No commands" : "\(self.commandCount(count)), first \(self.shown[0].spoken)")
        }
    }

    private func commandCount(_ n: Int) -> String { n == 1 ? "1 command" : "\(n) commands" }

    // MARK: Keys in the field

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): pick(by: 1)
        case #selector(NSResponder.moveUp(_:)): pick(by: -1)
        case #selector(NSResponder.insertNewline(_:)): runClicked()
        case #selector(NSResponder.cancelOperation(_:)): cancelClicked()
        default: return false
        }
        return true
    }

    private func pick(by delta: Int) {
        guard !shown.isEmpty else { return NSSound.beep() }
        let row = max(0, min(shown.count - 1, max(list.selectedRow, 0) + delta))
        list.selectRowIndexes([row], byExtendingSelection: false)
        list.scrollRowToVisible(row)
        announceTask?.cancel()
        announce(shown[row].spoken)
    }

    @objc private func runClicked() {
        guard shown.indices.contains(list.selectedRow) else { return NSSound.beep() }
        onRun?(shown[list.selectedRow].id)
        onClose?()
    }

    @objc private func cancelClicked() { onClose?() }

    @objc private func listDoubleClicked() {
        guard list.clickedRow >= 0 else { return }
        list.selectRowIndexes([list.clickedRow], byExtendingSelection: false)
        runClicked()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("command")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingTail
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        let entry = shown[row]
        cell.textField?.stringValue = entry.spoken
        cell.textField?.setAccessibilityLabel(entry.spoken)
        cell.setAccessibilityLabel(entry.spoken)
        return cell
    }
}

extension MainWindowController {
    private static let paletteRecentKey = "palette.recent"

    /// The command palette's commands: those that can run now and show a title, with their keys
    /// and menu places.
    func paletteEntries() -> [CommandPaletteController.Entry] {
        var places: [CommandID: String] = [:]
        func walk(_ nodes: [MenuNode], _ path: [String]) {
            for node in nodes {
                switch node {
                case .command(let id): if places[id] == nil { places[id] = path.joined(separator: ", ") }
                case .submenu(let title, let children): walk(children, path + [title])
                case .separator: break
                }
            }
        }
        for menu in commands.menus.shownMenus { walk(menu.items, [menu.title]) }
        return commands.allCommands.compactMap { command in
            guard command.id != "tools.commandPalette", command.isEnabled(self) else { return nil }
            var title = command.title
            if let menuTitle = command.menuTitle {
                guard let t = menuTitle(self) else { return nil }
                title = t
            }
            return .init(id: command.id, title: title, keys: commands.chords(for: command.id).map(\.description),
                         menu: places[command.id] ?? "")
        }
    }

    /// Cmd+Shift+P.
    func showCommandPalette() {
        guard let window else { return }
        let recent = (defaults.stringArray(forKey: Self.paletteRecentKey) ?? []).map(CommandID.init(rawValue:))
        let controller = CommandPaletteController(entries: paletteEntries(), recent: recent,
                                                  announce: { [weak self] in self?.announce($0) })
        let sheet = NSWindow(contentViewController: controller)
        sheet.title = "Command Palette"
        var chosen: CommandID?
        controller.onClose = { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
        }
        controller.onRun = { chosen = $0 }
        window.beginSheet(sheet) { [weak self] _ in
            guard let self else { return }
            window.makeFirstResponder(self.activePane.tableView)
            guard let id = chosen else { return }
            let kept = [id.rawValue] + (defaults.stringArray(forKey: Self.paletteRecentKey) ?? []).filter { $0 != id.rawValue }
            defaults.set(Array(kept.prefix(10)), forKey: Self.paletteRecentKey)
            // After the sheet is gone, so the command's own sheet or window can open.
            DispatchQueue.main.async { self.performFromMenu(id) }
        }
    }
}
