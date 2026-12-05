import Foundation

/// One entry of the user's Start menu (Total Commander's Start > Change Start Menu): a command,
/// a submenu holding more entries, or a separator. Each command entry is registered as the
/// command `start.<id>`, so it can have keys (Settings > Keys or the Start Menu section).
public struct StartMenuEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case command, submenu, separator
    }

    /// What a command entry does.
    public enum Action: String, Codable, Sendable, CaseIterable {
        /// A shell command line (the command line's shell) in the start folder.
        case shell
        /// Opens items with an app, or with their default apps.
        case open
        /// Shows a folder (or a file's folder with the cursor on it) in a pane.
        case goTo
        /// Runs one of Basil's commands (also plugin commands) by its ID.
        case basilCommand

        public var title: String {
            switch self {
            case .shell: "Run a shell command"
            case .open: "Open with an app"
            case .goTo: "Go to a folder"
            case .basilCommand: "Run a Basil command"
            }
        }
    }

    /// Where a shell command's output goes.
    public enum Output: String, Codable, Sendable, CaseIterable {
        /// The command line's output window ("Finished" only for a quick silent success).
        case window
        /// A new terminal window, which stays open afterwards.
        case terminal
        /// In the background; only the result is spoken.
        case silent

        public var title: String {
            switch self {
            case .window: "Output window"
            case .terminal: "Terminal"
            case .silent: "In the background, result spoken"
            }
        }
    }

    /// What Open opens.
    public enum OpenTarget: String, Codable, Sendable, CaseIterable {
        /// The selected items, or the cursor item when nothing is selected.
        case selection
        /// The active pane's folder.
        case folder
        /// Only the app.
        case nothing
        /// The text in `command` after placeholders: a path or a web address.
        case text

        public var title: String {
            switch self {
            case .selection: "Selected items"
            case .folder: "Current folder"
            case .nothing: "Only the app"
            case .text: "Path or address below"
            }
        }
    }

    /// Which pane Go To shows the folder in.
    public enum PaneChoice: String, Codable, Sendable, CaseIterable {
        case active, other, newTab

        public var title: String {
            switch self {
            case .active: "Current pane"
            case .other: "Other pane"
            case .newTab: "New tab in the current pane"
            }
        }
    }

    public var id: UUID
    public var kind: Kind
    public var title: String
    public var action: Action
    /// The shell command, Go To's path, Open's path or address, or the Basil command's ID.
    /// Placeholders (`StartMenuPlaceholders`) are replaced when the entry runs.
    public var command: String
    /// Shell: the folder the command runs in (placeholders allowed). Empty: the active pane's folder.
    public var startFolder: String
    public var output: Output
    /// Open: the app's path; empty opens each item with its default app.
    public var app: String
    public var openTarget: OpenTarget
    public var pane: PaneChoice
    /// Total Commander's "?" before the parameters: shows the command after its placeholders
    /// were replaced, to change it before it runs.
    public var askFirst: Bool
    public var children: [StartMenuEntry]

    public init(id: UUID = UUID(), kind: Kind = .command, title: String, action: Action = .shell,
                command: String = "", startFolder: String = "", output: Output = .window,
                app: String = "", openTarget: OpenTarget = .selection, pane: PaneChoice = .active,
                askFirst: Bool = false, children: [StartMenuEntry] = []) {
        self.id = id
        self.kind = kind
        self.title = title
        self.action = action
        self.command = command
        self.startFolder = startFolder
        self.output = output
        self.app = app
        self.openTarget = openTarget
        self.pane = pane
        self.askFirst = askFirst
        self.children = children
    }

    public static func submenu(_ title: String, _ children: [StartMenuEntry] = []) -> StartMenuEntry {
        StartMenuEntry(kind: .submenu, title: title, children: children)
    }

    public static func separator() -> StartMenuEntry {
        StartMenuEntry(kind: .separator, title: "")
    }

    /// The registry command of a command entry.
    public var commandID: CommandID { CommandID(rawValue: StartMenu.commandPrefix + id.uuidString) }

    /// A copy with new IDs (Duplicate, examples added twice).
    public func withNewIDs() -> StartMenuEntry {
        var copy = self
        copy.id = UUID()
        copy.children = children.map { $0.withNewIDs() }
        return copy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StartMenuEntry(title: "")
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .command
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        action = (try? c.decodeIfPresent(Action.self, forKey: .action)) ?? d.action
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        startFolder = try c.decodeIfPresent(String.self, forKey: .startFolder) ?? ""
        output = (try? c.decodeIfPresent(Output.self, forKey: .output)) ?? d.output
        app = try c.decodeIfPresent(String.self, forKey: .app) ?? ""
        openTarget = (try? c.decodeIfPresent(OpenTarget.self, forKey: .openTarget)) ?? d.openTarget
        pane = (try? c.decodeIfPresent(PaneChoice.self, forKey: .pane)) ?? d.pane
        askFirst = try c.decodeIfPresent(Bool.self, forKey: .askFirst) ?? false
        children = try c.decodeIfPresent([StartMenuEntry].self, forKey: .children) ?? []
    }
}

/// The Start menu as a tree, with the editing steps of Settings > Start Menu. Entries are found
/// by ID anywhere in the tree.
public enum StartMenu {
    public static let commandPrefix = "start.entry."
    public static let menuTitle = "Start"

    /// Every entry with its depth, in menu order (a submenu before its entries).
    public static func flattened(_ entries: [StartMenuEntry], depth: Int = 0) -> [(entry: StartMenuEntry, depth: Int)] {
        entries.flatMap { entry in [(entry, depth)] + flattened(entry.children, depth: depth + 1) }
    }

    /// Every command entry anywhere in the tree.
    public static func commands(in entries: [StartMenuEntry]) -> [StartMenuEntry] {
        flattened(entries).map(\.entry).filter { $0.kind == .command }
    }

    public static func entry(_ id: UUID, in entries: [StartMenuEntry]) -> StartMenuEntry? {
        flattened(entries).first { $0.entry.id == id }?.entry
    }

    /// The submenu titles leading to an entry ("Tools", "Images"); empty at the top.
    public static func path(to id: UUID, in entries: [StartMenuEntry]) -> [String]? {
        for entry in entries {
            if entry.id == id { return [] }
            if let inner = path(to: id, in: entry.children) { return [entry.title] + inner }
        }
        return nil
    }

    /// Changes the entry with `id` in place.
    public static func update(_ id: UUID, in entries: inout [StartMenuEntry], _ change: (inout StartMenuEntry) -> Void) {
        for i in entries.indices {
            if entries[i].id == id { change(&entries[i]); return }
            update(id, in: &entries[i].children, change)
        }
    }

    /// Inserts `new` after the entry `after` at its level, or at the end when `after` is nil or missing.
    public static func insert(_ new: StartMenuEntry, after: UUID?, in entries: inout [StartMenuEntry]) {
        guard let after, insertAfter(new, after, &entries) else {
            entries.append(new)
            return
        }
    }

    private static func insertAfter(_ new: StartMenuEntry, _ after: UUID, _ entries: inout [StartMenuEntry]) -> Bool {
        if let i = entries.firstIndex(where: { $0.id == after }) {
            entries.insert(new, at: i + 1)
            return true
        }
        for i in entries.indices where insertAfter(new, after, &entries[i].children) { return true }
        return false
    }

    /// Removes an entry (a submenu with everything in it) and returns it.
    @discardableResult
    public static func remove(_ id: UUID, from entries: inout [StartMenuEntry]) -> StartMenuEntry? {
        if let i = entries.firstIndex(where: { $0.id == id }) { return entries.remove(at: i) }
        for i in entries.indices {
            if let removed = remove(id, from: &entries[i].children) { return removed }
        }
        return nil
    }

    /// Moves an entry up or down among the entries of its submenu. False at either end.
    @discardableResult
    public static func move(_ id: UUID, by offset: Int, in entries: inout [StartMenuEntry]) -> Bool {
        if let i = entries.firstIndex(where: { $0.id == id }) {
            let j = i + offset
            guard entries.indices.contains(j) else { return false }
            entries.swapAt(i, j)
            return true
        }
        for i in entries.indices where contains(id, entries[i].children) {
            return move(id, by: offset, in: &entries[i].children)
        }
        return false
    }

    /// Moves an entry to the end of the submenu right above it (its previous sibling).
    /// Returns that submenu's title, or nil when the entry above is not a submenu.
    @discardableResult
    public static func moveIntoSubmenuAbove(_ id: UUID, in entries: inout [StartMenuEntry]) -> String? {
        if let i = entries.firstIndex(where: { $0.id == id }) {
            guard i > 0, entries[i - 1].kind == .submenu else { return nil }
            let entry = entries.remove(at: i)
            entries[i - 1].children.append(entry)
            return entries[i - 1].title
        }
        for i in entries.indices where contains(id, entries[i].children) {
            return moveIntoSubmenuAbove(id, in: &entries[i].children)
        }
        return nil
    }

    /// Moves an entry out of its submenu, right after the submenu. Returns the title of the
    /// submenu it is in now ("" at the top), or nil when it already is at the top.
    @discardableResult
    public static func moveOutOfSubmenu(_ id: UUID, in entries: inout [StartMenuEntry], parentTitle: String = "") -> String? {
        for i in entries.indices {
            if let j = entries[i].children.firstIndex(where: { $0.id == id }) {
                let entry = entries[i].children.remove(at: j)
                entries.insert(entry, at: i + 1)
                return parentTitle
            }
            if contains(id, entries[i].children) {
                return moveOutOfSubmenu(id, in: &entries[i].children, parentTitle: entries[i].title)
            }
        }
        return nil
    }

    public static func contains(_ id: UUID, _ entries: [StartMenuEntry]) -> Bool {
        entries.contains { $0.id == id || contains(id, $0.children) }
    }

    /// The menu-bar layout of the Start menu: Change Start Menu first (like TC), then the entries.
    public static func menuNodes(_ entries: [StartMenuEntry]) -> [MenuNode] {
        func nodes(_ list: [StartMenuEntry]) -> [MenuNode] {
            list.map { entry in
                switch entry.kind {
                case .command: .command(entry.commandID)
                case .separator: .separator
                case .submenu: .submenu(entry.title.isEmpty ? "Untitled submenu" : entry.title, nodes(entry.children))
                }
            }
        }
        return [.command("start.change")] + (entries.isEmpty ? [] : [.separator] + nodes(entries))
    }
}

// MARK: - Placeholders

/// Total Commander's parameter placeholders, as Basil's Start menu replaces them.
///
/// In shell commands every value is quoted for where it stands: outside quotes in single quotes
/// (only when needed), inside double quotes with `"`, `$`, backquote and backslash escaped, inside
/// single quotes with `'` closed and reopened. So `%P%N`, `"%P%N"` and `'%N'` all give one word,
/// whatever the names hold. Elsewhere (paths, addresses) values go in as they are.
public enum StartMenuPlaceholders {
    public struct Values: Sendable {
        /// The active pane's folder, with a "/" at the end (TC's %P).
        public var sourceFolder: String
        /// The other pane's folder, with a "/" at the end (TC's %T).
        public var targetFolder: String
        /// The cursor item's name in the active pane (%N), and in the other pane (%M).
        public var cursorName: String
        public var targetCursorName: String
        /// Names of the selected items, or the cursor item's when nothing is selected (%S), and
        /// the same for the other pane (%R).
        public var selectedNames: [String]
        public var targetSelectedNames: [String]
        /// Full paths of the selected items, or the cursor item's (%A).
        public var selectedPaths: [String]
        public var date: Date

        public init(sourceFolder: String = "", targetFolder: String = "", cursorName: String = "",
                    targetCursorName: String = "", selectedNames: [String] = [], targetSelectedNames: [String] = [],
                    selectedPaths: [String] = [], date: Date = Date()) {
            self.sourceFolder = sourceFolder
            self.targetFolder = targetFolder
            self.cursorName = cursorName
            self.targetCursorName = targetCursorName
            self.selectedNames = selectedNames
            self.targetSelectedNames = targetSelectedNames
            self.selectedPaths = selectedPaths
            self.date = date
        }
    }

    /// One placeholder for the editor's Insert Placeholder menu.
    public struct Help: Sendable, Hashable {
        public let token: String
        public let title: String
    }

    public static let help: [Help] = [
        Help(token: "%P", title: "Current folder, ending in a slash"),
        Help(token: "%N", title: "Name of the item under the cursor"),
        Help(token: "%O", title: "Cursor name without extension"),
        Help(token: "%E", title: "Cursor name's extension"),
        Help(token: "%S", title: "Names of the selected items"),
        Help(token: "%A", title: "Full paths of the selected items"),
        Help(token: "%L", title: "List file with the full paths of the selected items"),
        Help(token: "%F", title: "List file with the names of the selected items"),
        Help(token: "%T", title: "Other pane's folder, ending in a slash"),
        Help(token: "%M", title: "Name of the item under the other pane's cursor"),
        Help(token: "%R", title: "Names of the other pane's selected items"),
        Help(token: "%D", title: "Today's date, like 2026-12-05"),
        Help(token: "%[Question]", title: "Ask a question and put in the answer"),
        Help(token: "%[Question;default]", title: "Ask with a suggested answer"),
        Help(token: "%%", title: "A percent sign"),
    ]

    /// A question in the text: `%[New name]` or `%[New name;draft.txt]`.
    public struct Question: Sendable, Hashable {
        public let prompt: String
        public let defaultAnswer: String
    }

    /// The questions in `text`, in order (each asked once even when it appears twice).
    public static func questions(in text: String) -> [Question] {
        var result: [Question] = []
        for part in parse(text) {
            if case .question(let q) = part, !result.contains(q) { result.append(q) }
        }
        return result
    }

    /// Whether `text` uses a list file (%L or %F).
    public static func usesListFile(_ text: String) -> Bool {
        parse(text).contains { if case .token(let c) = $0 { return c == "L" || c == "F" } else { return false } }
    }

    /// Replaces the placeholders in `text`. `answers` are keyed by question; `listFile` writes
    /// the given lines to a file and returns its path (called only for %L and %F).
    public static func expand(_ text: String, values: Values, forShell: Bool,
                              answers: [Question: String] = [:],
                              listFile: (([String]) throws -> String)? = nil) rethrows -> String {
        var out = ""
        // The quoting the shell is in at this point of the text (outside, '...', "...").
        var quote: Character?
        func put(_ value: String) {
            guard forShell else { out += value; return }
            switch quote {
            case "'": out += value.replacingOccurrences(of: "'", with: "'\\''")
            case "\"":
                var escaped = ""
                for ch in value {
                    if ch == "\"" || ch == "$" || ch == "`" || ch == "\\" { escaped.append("\\") }
                    escaped.append(ch)
                }
                out += escaped
            default: out += shellQuoted(value)
            }
        }
        /// Several values: each its own word outside quotes, joined with spaces inside them.
        func putList(_ values: [String]) {
            guard forShell, quote == nil else { put(values.joined(separator: " ")); return }
            out += values.map(shellQuoted).joined(separator: " ")
        }
        for part in parse(text) {
            switch part {
            case .literal(let s):
                out += s
                if forShell {
                    var escape = false
                    for ch in s {
                        if escape { escape = false; continue }
                        switch (quote, ch) {
                        case (nil, "\\"), ("\"", "\\"): escape = true
                        case (nil, "'"), (nil, "\""): quote = ch
                        case ("'", "'"), ("\"", "\""): quote = nil
                        default: break
                        }
                    }
                }
            case .percent:
                out += "%"
            case .question(let q):
                put(answers[q] ?? q.defaultAnswer)
            case .token(let c):
                switch c {
                case "P": put(values.sourceFolder)
                case "T": put(values.targetFolder)
                case "N": put(values.cursorName)
                case "M": put(values.targetCursorName)
                case "O": put(nameAndExtension(values.cursorName).name)
                case "E": put(nameAndExtension(values.cursorName).ext)
                case "S": putList(values.selectedNames)
                case "R": putList(values.targetSelectedNames)
                case "A": putList(values.selectedPaths)
                case "D": put(dateText(values.date))
                case "L": put(try listFile?(values.selectedPaths) ?? "")
                case "F": put(try listFile?(values.selectedNames) ?? "")
                default: out += "%" + String(c)
                }
            }
        }
        return out
    }

    /// Single quotes around text the shell would split or expand.
    public static func shellQuoted(_ text: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+/@%,:=")
        if !text.isEmpty, text.unicodeScalars.allSatisfy(plain.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func dateText(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// "song.mp3" -> ("song", "mp3"); ".zshrc" and "README" have no extension.
    static func nameAndExtension(_ name: String) -> (name: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    private enum Part {
        case literal(String)
        case token(Character)
        case question(Question)
        case percent
    }

    private static let tokens: Set<Character> = ["P", "T", "N", "M", "O", "E", "S", "R", "A", "D", "L", "F"]

    private static func parse(_ text: String) -> [Part] {
        var parts: [Part] = []
        var literal = ""
        var i = text.startIndex
        func flush() {
            if !literal.isEmpty { parts.append(.literal(literal)); literal = "" }
        }
        while i < text.endIndex {
            let ch = text[i]
            let next = text.index(after: i)
            guard ch == "%", next < text.endIndex else {
                literal.append(ch)
                i = next
                continue
            }
            let c = text[next]
            if c == "%" {
                flush()
                parts.append(.percent)
                i = text.index(after: next)
            } else if c == "[", let close = text[next...].firstIndex(of: "]") {
                flush()
                let inside = text[text.index(after: next)..<close]
                let pieces = inside.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                let prompt = pieces.first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                let answer = pieces.count > 1 ? String(pieces[1]) : ""
                parts.append(.question(Question(prompt: prompt.isEmpty ? "Value" : prompt, defaultAnswer: answer)))
                i = text.index(after: close)
            } else if tokens.contains(Character(c.uppercased())), c.isUppercase {
                flush()
                parts.append(.token(c))
                i = text.index(after: next)
            } else {
                literal.append(ch)
                i = next
            }
        }
        flush()
        return parts
    }
}

// MARK: - Examples

extension StartMenu {
    /// Ready-made entries offered by Add Example in Settings > Start Menu.
    public static let examples: [StartMenuEntry] = [
        StartMenuEntry(title: "New Text File...", action: .shell,
                       command: "touch %[Name of the new file;untitled.txt]", output: .silent),
        StartMenuEntry(title: "Disk Usage of Selection", action: .shell, command: "du -sh %S", output: .window),
        StartMenuEntry(title: "Make Executable", action: .shell, command: "chmod +x %S", output: .silent),
        StartMenuEntry(title: "Zip with Today's Date", action: .shell,
                       command: "ditto -c -k --sequesterRsrc --keepParent %N %O-%D.zip", output: .silent),
        StartMenuEntry(title: "Convert Images to PNG in Other Pane", action: .shell,
                       command: "sips -s format png %S --out %T", output: .window),
        StartMenuEntry(title: "Show Git Status", action: .shell, command: "git status", output: .window),
        StartMenuEntry(title: "Edit Command First: List Files", action: .shell, command: "ls -la %S",
                       output: .window, askFirst: true),
        StartMenuEntry(title: "Open in a Terminal and Run top", action: .shell, command: "top -o cpu", output: .terminal),
        StartMenuEntry(title: "Open with TextEdit", action: .open,
                       app: "/System/Applications/TextEdit.app", openTarget: .selection),
        StartMenuEntry(title: "Open Folder in Finder", action: .open, openTarget: .folder),
        StartMenuEntry(title: "Downloads in Other Pane", action: .goTo, command: "~/Downloads", pane: .other),
        StartMenuEntry(title: "Same Folder in Other Pane", action: .goTo, command: "%P", pane: .other),
        StartMenuEntry(title: "Synchronize Directories", action: .basilCommand, command: "tools.sync"),
    ]
}
