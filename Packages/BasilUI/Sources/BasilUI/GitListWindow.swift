import AppKit
import BasilCore
import BasilGit

/// A Git window with one list and buttons under it (Stashes, Tags, Remotes): one per repository
/// and kind. Every row reads as one sentence. Subclasses give the rows, the buttons and the keys.
@MainActor
class GitListWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        /// Keeps the cursor on the same item when the list is read again.
        var id: String
        var cells: [String]
        /// What VoiceOver reads; the cells joined with commas when nil.
        var spoken: String?
    }

    private static var open: [String: GitListWindowController] = [:]

    static func show(root: String, git: GitService, controller: MainWindowController) {
        let key = "\(self) \(root)"
        let window = open[key] ?? self.init(root: root, git: git, controller: controller)
        open[key] = window
        window.key = key
        window.showWindow(nil)
        window.window?.makeKeyAndOrderFront(nil)
        window.window?.makeFirstResponder(window.table)
        window.reload()
    }

    static func refreshAll() {
        for window in open.values { window.reload() }
    }

    let root: String
    let git: GitService
    private(set) weak var controller: MainWindowController?
    let table = CompareTableView()
    private var key = ""
    private var rows: [Row] = []
    private var generation = 0
    private let summary = NSTextField(wrappingLabelWithString: "Reading")
    private let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    // MARK: For subclasses

    /// "Tags", "Stashes", "Remotes".
    var listName: String { "" }
    var widths: [CGFloat?] { [nil] }
    /// Title, action, the key shown as help.
    var buttons: [(NSButton, Selector, String?)] { [] }
    /// Reads the items; called again whenever the repository may have changed.
    func read() async throws -> [Row] { [] }
    func updateButtons() {}
    func handle(_ chord: KeyChord, inTable: Bool) -> Bool { false }

    var selectedRow: Int? { rows.indices.contains(table.selectedRow) ? table.selectedRow : nil }
    var name: String { (root as NSString).lastPathComponent }
    func ago(_ date: Date?) -> String { date.map { relative.localizedString(for: $0, relativeTo: Date()) } ?? "" }
    func announce(_ message: String) { controller?.announce(message) }

    /// Runs a change of git's own database at once, says how it went and rereads.
    func change(_ done: String, failed: String, _ body: @escaping () async throws -> Void) {
        Task {
            do {
                try await body()
                announce(done)
            } catch {
                announce("\(failed): \(error.localizedDescription)")
            }
            controller?.gitStateChanged()
        }
    }

    // MARK: Window

    required init(root: String, git: GitService, controller: MainWindowController) {
        self.root = root
        self.git = git
        self.controller = controller
        let window = CompareNSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 480),
                                     styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                     backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "\(listName) of \(name)"
        window.basilAutosave("Basil\(listName)Window")
        window.contentMinSize = NSSize(width: 700, height: 320)
        window.delegate = self
        window.onKey = { [weak self] chord in self?.keyPressed(chord) ?? false }
        buildContent()
        if !window.setFrameUsingName("Basil\(listName)Window") { window.center() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func windowWillClose(_ notification: Notification) { Self.open[key] = nil }
    func windowDidBecomeKey(_ notification: Notification) { reload() }

    private func buildContent() {
        guard let content = window?.contentView else { return }
        let identifier = listName.lowercased()
        summary.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        summary.setAccessibilityLabel("Repository")
        summary.setAccessibilityIdentifier("\(identifier).summary")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(listName))
        column.title = listName
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .plain
        table.rowHeight = Theme.rowHeight + 2
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.setAccessibilityLabel(listName)
        table.setAccessibilityIdentifier("\(identifier).table")
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder

        for (button, action, help) in buttons {
            button.target = self
            button.action = action
            if let help { button.setAccessibilityHelp(help) }
        }
        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        close.setAccessibilityHelp("Escape")
        let bar = NSStackView(views: buttons.map(\.0) + [NSView(), close])
        bar.orientation = .horizontal
        bar.spacing = 10

        let stack = NSStackView(views: [summary, scroll, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            summary.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
        ])
        updateButtons()
    }

    func reload() {
        generation += 1
        let generation = generation
        Task {
            do {
                let new = try await read()
                guard generation == self.generation else { return }
                apply(new)
            } catch {
                guard generation == self.generation else { return }
                summary.stringValue = "Could not read the \(listName.lowercased()): \(error.localizedDescription)"
            }
        }
    }

    private func apply(_ new: [Row]) {
        let old = table.selectedRow
        let id = selectedRow.map { rows[$0].id }
        rows = new
        table.reloadData()
        if !rows.isEmpty {
            let row = id.flatMap { id in rows.firstIndex { $0.id == id } } ?? min(max(old, 0), rows.count - 1)
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        let singular = listName == "Stashes" ? "stash" : String(listName.lowercased().dropLast())
        summary.stringValue = rows.isEmpty ? "\(name), no \(listName.lowercased())"
            : "\(name), \(rows.count) \(rows.count == 1 ? singular : listName.lowercased())"
        updateButtons()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let item = rows[safe: row] else { return nil }
        let id = NSUserInterfaceItemIdentifier("gitItem")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? CompareRowCell
            ?? CompareRowCell(identifier: id, widths: widths, flexibleFont: Theme.listFont)
        cell.show(item.cells, spoken: item.spoken ?? item.cells.filter { !$0.isEmpty }.joined(separator: ", "))
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CompareRowBackground() }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    @objc private func closeWindow() { window?.close() }

    private func keyPressed(_ chord: KeyChord) -> Bool {
        if chord == KeyChord(.escape) || chord == KeyChord(.character("w"), .command) {
            closeWindow()
            return true
        }
        return handle(chord, inTable: window?.firstResponder === table)
    }
}

/// Commands > Git > Stashes...: the stashes, newest first ("half a parser, on main, 2 days
/// ago"). Return shows what is in one, Delete drops it (asks); Apply and Pop are queue items.
final class StashesWindowController: GitListWindowController {
    private var stashes: [GitStash] = []
    private let showButton = NSButton(title: "Show Diff", target: nil, action: nil)
    private let applyButton = NSButton(title: "Apply", target: nil, action: nil)
    private let popButton = NSButton(title: "Pop", target: nil, action: nil)
    private let dropButton = NSButton(title: "Drop Stash...", target: nil, action: nil)
    private let newButton = NSButton(title: "Stash Changes...", target: nil, action: nil)

    override var listName: String { "Stashes" }
    override var widths: [CGFloat?] { [nil, 200, 140] }
    override var buttons: [(NSButton, Selector, String?)] {
        [(showButton, #selector(showDiff), "Return"), (applyButton, #selector(applyStash), "Applies the stash and keeps it"),
         (popButton, #selector(popStash), "Applies the stash and removes it"), (dropButton, #selector(dropStash), "Delete"),
         (newButton, #selector(newStash), "Cmd+N")]
    }

    override func read() async throws -> [Row] {
        stashes = try await git.stashes(root: root)
        return stashes.map { Row(id: $0.id, cells: [$0.title, $0.branch.map { "on \($0)" } ?? "on no branch", ago($0.date)]) }
    }

    override func updateButtons() {
        for button in [showButton, applyButton, popButton, dropButton] { button.isEnabled = selected != nil }
    }

    private var selected: GitStash? { selectedRow.flatMap { stashes[safe: $0] } }

    @objc private func showDiff() {
        guard let stash = selected else { return }
        Task {
            do {
                let diffs = try await git.diffs(of: stash, root: root)
                var rows: [GitLinesWindowController.Row] = []
                for (file, diff) in diffs {
                    rows.append(.init(cells: ["File", "", "", "\(file.path), \(file.text)"], spoken: "File \(file.path), \(file.text)",
                                      background: .changed, isMarked: true))
                    if diff.lines.isEmpty, let note = diff.note {
                        rows.append(.init(cells: ["Note", "", "", note], spoken: note))
                    }
                    rows += GitLinesWindowController.rows(for: diff)
                }
                weak var announcer = controller
                GitLinesWindowController(title: "Stash \(stash.title)", summary: "\(stash.title): \(diffs.count) file\(diffs.count == 1 ? "" : "s")",
                                         rows: rows, widths: [64, 40, 40, nil], identifier: "diff",
                                         announce: { announcer?.announce($0) }).show()
            } catch {
                announce("Could not show the stash: \(error.localizedDescription)")
            }
        }
    }

    @objc private func applyStash() {
        guard let stash = selected else { return }
        controller?.queueGit(GitTreeOperation(.applyStash(stash), root: root, git: git))
    }

    @objc private func popStash() {
        guard let stash = selected else { return }
        controller?.queueGit(GitTreeOperation(.popStash(stash), root: root, git: git))
    }

    @objc private func dropStash() {
        guard let stash = selected, let window, let controller else { return }
        Task {
            guard await controller.confirmGit("Drop the stash \(stash.title)?", info: "The changes in it are lost.",
                                              action: "Drop", warning: true, in: window) else { return }
            change("Dropped the stash", failed: "Could not drop the stash") { [git, root] in
                try await git.dropStash(stash, root: root)
            }
        }
    }

    @objc private func newStash() {
        guard let window else { return }
        controller?.stashChanges(root: root, in: window)
    }

    override func handle(_ chord: KeyChord, inTable: Bool) -> Bool {
        switch chord {
        case KeyChord(.enter) where inTable: showDiff()
        case KeyChord(.backspace) where inTable, KeyChord(.forwardDelete) where inTable: dropStash()
        case KeyChord(.character("n"), .command): newStash()
        default: return false
        }
        return true
    }
}

/// Commands > Git > Tags...: the tags, newest first ("v1.1, Second release, at a1b2c3d, 2 days
/// ago"). Return checks one out (asks: HEAD is detached then), Cmd+N tags the current commit,
/// Delete deletes (asks), Push Tag sends one to a remote.
final class TagsWindowController: GitListWindowController {
    private var tags: [GitTag] = []
    private let checkoutButton = NSButton(title: "Check Out Tag...", target: nil, action: nil)
    private let newButton = NSButton(title: "New Tag...", target: nil, action: nil)
    private let pushButton = NSButton(title: "Push Tag", target: nil, action: nil)
    private let deleteButton = NSButton(title: "Delete Tag...", target: nil, action: nil)

    override var listName: String { "Tags" }
    override var widths: [CGFloat?] { [200, nil, 100, 140] }
    override var buttons: [(NSButton, Selector, String?)] {
        [(checkoutButton, #selector(checkOut), "Return"), (newButton, #selector(newTag), "Cmd+N"),
         (pushButton, #selector(push), nil), (deleteButton, #selector(deleteTag), "Delete")]
    }

    override func read() async throws -> [Row] {
        tags = try await git.tags(root: root)
        return tags.map { Row(id: $0.id, cells: [$0.name, $0.message.isEmpty ? $0.subject : $0.message, "at \($0.commit)", ago($0.date)]) }
    }

    override func updateButtons() {
        for button in [checkoutButton, pushButton, deleteButton] { button.isEnabled = selected != nil }
    }

    private var selected: GitTag? { selectedRow.flatMap { tags[safe: $0] } }

    @objc private func checkOut() {
        guard let tag = selected, let window, let controller else { return }
        Task {
            guard await controller.confirmGit("Check out the tag \(tag.name)?",
                                              info: "You are then on no branch (detached HEAD). To keep commits you make there, create a branch in the Branches window.",
                                              action: "Check Out", in: window) else { return }
            controller.queueGit(GitTreeOperation(.checkoutTag(tag.name), root: root, git: git))
        }
    }

    @objc private func newTag() {
        guard let window, let controller else { return }
        Task {
            guard let commit = try? await git.log(root: root, limit: 1).first else { return announce("There is no commit to tag yet") }
            let form = GitForm()
            let nameField = form.addField("Tag name", placeholder: "v1.0")
            let messageField = form.addField("Message", placeholder: "Optional")
            var created = false
            _ = await controller.askGitForm(form, in: window, message: "New tag at \(commit.shortHash)",
                                            info: "The current commit: \(commit.subject)", confirm: "Create") { [git, root] in
                let name = nameField.trimmed
                if name.isEmpty { return "Type a name for the tag." }
                guard await git.isValidTagName(name, root: root) else { return "\(name) is not a valid tag name." }
                do {
                    try await git.createTag(name, message: messageField.trimmed, root: root)
                    created = true
                    return nil
                } catch {
                    return "Could not create the tag: \(error.localizedDescription)"
                }
            }
            guard created else { return }
            announce("Created the tag \(nameField.trimmed)")
            controller.gitStateChanged()
        }
    }

    @objc private func push() {
        guard let tag = selected, let window, let controller else { return }
        Task {
            guard let remote = await controller.askRemote(for: "Push \(tag.name) to:", root: root, in: window) else { return }
            controller.queueGitRemote(.pushTag(tag.name, remote: remote), root: root)
        }
    }

    @objc private func deleteTag() {
        guard let tag = selected, let window, let controller else { return }
        Task {
            guard await controller.confirmGit("Delete the tag \(tag.name)?",
                                              info: "Its commit stays. If the tag was pushed to a remote, it stays there too.",
                                              action: "Delete", in: window) else { return }
            change("Deleted \(tag.name)", failed: "Could not delete \(tag.name)") { [git, root] in
                try await git.deleteTag(tag.name, root: root)
            }
        }
    }

    override func handle(_ chord: KeyChord, inTable: Bool) -> Bool {
        switch chord {
        case KeyChord(.enter) where inTable: checkOut()
        case KeyChord(.character("n"), .command): newTag()
        case KeyChord(.backspace) where inTable, KeyChord(.forwardDelete) where inTable: deleteTag()
        default: return false
        }
        return true
    }
}

/// Commands > Git > Remotes...: the remotes with their URLs ("origin, git@github.com:me/x.git").
/// Return changes the URL, Cmd+N adds one, Shift+F6 renames, Delete removes (asks), Fetch gets
/// that remote's branches.
final class RemotesWindowController: GitListWindowController {
    private var remotes: [GitRemote] = []
    private let urlButton = NSButton(title: "Change URL...", target: nil, action: nil)
    private let addButton = NSButton(title: "Add Remote...", target: nil, action: nil)
    private let renameButton = NSButton(title: "Rename Remote...", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove Remote...", target: nil, action: nil)
    private let fetchButton = NSButton(title: "Fetch", target: nil, action: nil)

    override var listName: String { "Remotes" }
    override var widths: [CGFloat?] { [180, nil] }
    override var buttons: [(NSButton, Selector, String?)] {
        [(urlButton, #selector(changeURL), "Return"), (addButton, #selector(addRemote), "Cmd+N"),
         (renameButton, #selector(renameRemote), "Shift+F6"), (removeButton, #selector(removeRemote), "Delete"),
         (fetchButton, #selector(fetch), nil)]
    }

    override func read() async throws -> [Row] {
        remotes = try await git.remoteDetails(root: root)
        return remotes.map { remote in
            // A password somebody put in a URL is not shown or spoken.
            var url = remote.url.isEmpty ? "no URL" : GitURL.withoutPassword(remote.url)
            if let push = remote.pushURL { url += ", pushes to \(GitURL.withoutPassword(push))" }
            return Row(id: remote.id, cells: [remote.name, url])
        }
    }

    override func updateButtons() {
        for button in [urlButton, renameButton, removeButton, fetchButton] { button.isEnabled = selected != nil }
    }

    private var selected: GitRemote? { selectedRow.flatMap { remotes[safe: $0] } }

    @objc private func changeURL() {
        guard let remote = selected, let window, let controller else { return }
        Task {
            let form = GitForm()
            let field = form.addField("URL", value: GitURL.withoutPassword(remote.url))
            var changed = false
            _ = await controller.askGitForm(form, in: window, message: "URL of \(remote.name)", confirm: "Change") { [git, root] in
                do {
                    try await git.setRemoteURL(remote.name, url: field.trimmed, root: root)
                    changed = true
                    return nil
                } catch { return error.localizedDescription }
            }
            guard changed else { return }
            announce("Changed the URL of \(remote.name)")
            controller.gitStateChanged()
        }
    }

    @objc private func addRemote() {
        guard let window, let controller else { return }
        Task {
            let form = GitForm()
            let urlField = form.addField("URL", value: GitURL.fromClipboard(NSPasteboard.general.string(forType: .string)) ?? "",
                                         placeholder: "git@github.com:user/repo.git")
            let nameField = form.addField("Name", value: remotes.isEmpty ? "origin" : "")
            let existing = remotes.map(\.name)
            var added = false
            _ = await controller.askGitForm(form, in: window, message: "Add a remote", confirm: "Add") { [git, root] in
                if let problem = GitService.remoteNameProblem(nameField.trimmed, existing: existing) { return problem }
                do {
                    try await git.addRemote(nameField.trimmed, url: urlField.trimmed, root: root)
                    added = true
                    return nil
                } catch { return error.localizedDescription }
            }
            guard added else { return }
            announce("Added \(nameField.trimmed)")
            controller.gitStateChanged()
        }
    }

    @objc private func renameRemote() {
        guard let remote = selected, let window, let controller else { return }
        Task {
            let form = GitForm()
            let field = form.addField("New name", value: remote.name)
            let existing = remotes.map(\.name).filter { $0 != remote.name }
            guard await controller.askGitForm(form, in: window, message: "Rename \(remote.name)", confirm: "Rename", check: {
                GitService.remoteNameProblem(field.trimmed, existing: existing)
            }), field.trimmed != remote.name else { return }
            let name = field.trimmed
            change("Renamed to \(name)", failed: "Could not rename \(remote.name)") { [git, root] in
                try await git.renameRemote(remote.name, to: name, root: root)
            }
        }
    }

    @objc private func removeRemote() {
        guard let remote = selected, let window, let controller else { return }
        Task {
            guard await controller.confirmGit("Remove the remote \(remote.name)?",
                                              info: "Its remote branches are no longer listed here, and branches that track them stop doing so. Nothing on the server changes.",
                                              action: "Remove", in: window) else { return }
            change("Removed \(remote.name)", failed: "Could not remove \(remote.name)") { [git, root] in
                try await git.removeRemote(remote.name, root: root)
            }
        }
    }

    @objc private func fetch() {
        guard let remote = selected else { return }
        controller?.queueGitRemote(.fetchRemote(remote.name), root: root)
    }

    override func handle(_ chord: KeyChord, inTable: Bool) -> Bool {
        switch chord {
        case KeyChord(.enter) where inTable: changeURL()
        case KeyChord(.character("n"), .command): addRemote()
        case KeyChord(.function(6), .shift) where inTable: renameRemote()
        case KeyChord(.backspace) where inTable, KeyChord(.forwardDelete) where inTable: removeRemote()
        default: return false
        }
        return true
    }
}
