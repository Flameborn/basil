/// Commands are the single entry point for user actions: F-keys, menus, the
/// function-key bar, a future command palette and Lua plugins all invoke commands
/// by ID. Keybindings map chords to command IDs and can be remapped.

public struct CommandID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
    public var description: String { rawValue }
}

/// A key plus modifiers, independent of AppKit so plugins and settings can use it.
public struct KeyChord: Hashable, Sendable, Codable, CustomStringConvertible {
    public enum Key: Hashable, Sendable, Codable {
        /// A printable character, stored lowercased.
        case character(String)
        case function(Int)
        /// A key on the numeric keypad ("-", "+", "*", "/", "0"..."9", "."), kept apart from the main keys.
        case numpad(String)
        case tab, enter, backspace, forwardDelete, space, escape
        case up, down, left, right, home, end, pageUp, pageDown
    }

    public struct Modifiers: OptionSet, Hashable, Sendable, Codable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let control = Modifiers(rawValue: 1 << 2)
        public static let shift = Modifiers(rawValue: 1 << 3)
    }

    public let key: Key
    public let modifiers: Modifiers

    public init(_ key: Key, _ modifiers: Modifiers = []) {
        if case .character(let c) = key {
            self.key = .character(c.lowercased())
        } else {
            self.key = key
        }
        self.modifiers = modifiers
    }

    /// Human-readable form in plain words, e.g. "Shift+F6", "Cmd+S". Used on screen and by VoiceOver,
    /// so it deliberately avoids symbol glyphs (they are read out awkwardly).
    public var description: String {
        var s = ""
        if modifiers.contains(.control) { s += "Ctrl+" }
        if modifiers.contains(.option) { s += "Option+" }
        if modifiers.contains(.shift) { s += "Shift+" }
        if modifiers.contains(.command) { s += "Cmd+" }
        switch key {
        case .character(let c): s += c == "\\" ? "Backslash" : c.uppercased()
        case .function(let n): s += "F\(n)"
        case .numpad(let c): s += "Numpad " + (Self.numpadNames[c] ?? c)
        case .tab: s += "Tab"
        case .enter: s += "Return"
        case .backspace: s += "Backspace"
        case .forwardDelete: s += "Forward Delete"
        case .space: s += "Space"
        case .escape: s += "Esc"
        case .up: s += "Up"
        case .down: s += "Down"
        case .left: s += "Left"
        case .right: s += "Right"
        case .home: s += "Home"
        case .end: s += "End"
        case .pageUp: s += "Page Up"
        case .pageDown: s += "Page Down"
        }
        return s
    }

    private static let numpadNames = ["-": "Minus", "+": "Plus", "*": "Multiply", "/": "Divide",
                                      ".": "Decimal", "=": "Equals", ",": "Comma"]

    /// Reads a key written the way `description` writes it ("Cmd+Shift+L", "Option+F5",
    /// "Ctrl+Page Down", "Numpad Plus"); also "Alt", "Command", "Control", "Enter", "Escape".
    /// nil when it names no key.
    public init?(parsing text: String) {
        var parts = text.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        // "Cmd++" and "Numpad +": a plus as the key itself.
        if parts.count >= 2, parts.last == "", parts[parts.count - 2] == "" { parts.removeLast(2); parts.append("+") }
        guard let keyName = parts.popLast(), !keyName.isEmpty else { return nil }
        var modifiers: Modifiers = []
        for part in parts {
            switch part.lowercased() {
            case "cmd", "command": modifiers.insert(.command)
            case "option", "opt", "alt": modifiers.insert(.option)
            case "ctrl", "control": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            default: return nil
            }
        }
        let lower = keyName.lowercased()
        let named: [String: Key] = ["tab": .tab, "return": .enter, "enter": .enter, "backspace": .backspace,
                                    "forward delete": .forwardDelete, "delete": .forwardDelete, "space": .space,
                                    "esc": .escape, "escape": .escape, "up": .up, "down": .down, "left": .left,
                                    "right": .right, "home": .home, "end": .end, "page up": .pageUp, "page down": .pageDown,
                                    "backslash": .character("\\")]
        if let key = named[lower] {
            self.init(key, modifiers)
        } else if lower.hasPrefix("f"), let n = Int(lower.dropFirst()), (1...20).contains(n) {
            self.init(.function(n), modifiers)
        } else if lower.hasPrefix("numpad ") {
            let name = String(keyName.dropFirst(7))
            if let symbol = Self.numpadNames.first(where: { $0.value.lowercased() == name.lowercased() })?.key {
                self.init(.numpad(symbol), modifiers)
            } else if name.count == 1 {
                self.init(.numpad(name), modifiers)
            } else {
                return nil
            }
        } else if keyName.count == 1 {
            self.init(.character(keyName), modifiers)
        } else {
            return nil
        }
    }
}

/// What commands can see and do in the file manager window.
/// Implemented by the UI; used by built-in commands and plugins alike.
@MainActor
public protocol WorkspaceContext: AnyObject {
    var activeDirectory: VFSPath? { get }
    var otherDirectory: VFSPath? { get }
    /// The item under the cursor in the active pane (nil for "..").
    var cursorItem: FileItem? { get }
    /// Marked items in the active pane, or the cursor item when nothing is marked.
    var targetItems: [FileItem] { get }
    func navigate(to directory: VFSPath)
    /// Post a VoiceOver announcement and show it in the status area.
    func announce(_ message: String)
}

@MainActor
public final class CommandRegistry {
    public struct Command {
        public let id: CommandID
        public let title: String
        public let defaultKeys: [KeyChord]
        public let isEnabled: @MainActor (any WorkspaceContext) -> Bool
        public let run: @MainActor (any WorkspaceContext) -> Void
        /// The title menus show right now; nil hides the item (a custom view slot with no view).
        /// Without it menus use `title`.
        public let menuTitle: (@MainActor (any WorkspaceContext) -> String?)?
        /// Whether menus show the item checked (the current sort order or view).
        public let isChecked: (@MainActor (any WorkspaceContext) -> Bool)?
        /// Whether the command fits the items it would work on now (Unpack for archives, Copy Link
        /// where the provider makes links). The pane context menu leaves out commands that do not
        /// fit; the menu bar always shows them. nil: always fits.
        public let isApplicable: (@MainActor (any WorkspaceContext) -> Bool)?

        public init(id: CommandID, title: String, defaultKeys: [KeyChord] = [],
                    isEnabled: @escaping @MainActor (any WorkspaceContext) -> Bool = { _ in true },
                    menuTitle: (@MainActor (any WorkspaceContext) -> String?)? = nil,
                    isChecked: (@MainActor (any WorkspaceContext) -> Bool)? = nil,
                    isApplicable: (@MainActor (any WorkspaceContext) -> Bool)? = nil,
                    run: @escaping @MainActor (any WorkspaceContext) -> Void) {
            self.id = id
            self.title = title
            self.defaultKeys = defaultKeys
            self.isEnabled = isEnabled
            self.menuTitle = menuTitle
            self.isChecked = isChecked
            self.isApplicable = isApplicable
            self.run = run
        }
    }

    private var commands: [CommandID: Command] = [:]
    private var registrationOrder: [CommandID] = []
    /// User overrides: chord -> command (or nil to unbind a default).
    private var overrides: [KeyChord: CommandID?] = [:]
    private var defaultKeymap: [KeyChord: CommandID] = [:]

    /// The menu bar's command menus. Built-in features and plugins add items here.
    public let menus = MenuLayout()

    public init() {}

    public func register(_ command: Command) {
        if commands[command.id] == nil { registrationOrder.append(command.id) }
        commands[command.id] = command
        for chord in command.defaultKeys { defaultKeymap[chord] = command.id }
    }

    public func command(_ id: CommandID) -> Command? { commands[id] }

    /// Removes a command (a plugin turned off): its default keys go, menus leave it out, and the
    /// user's own keys for it stay saved for when it comes back.
    public func unregister(_ id: CommandID) {
        guard commands.removeValue(forKey: id) != nil else { return }
        registrationOrder.removeAll { $0 == id }
        defaultKeymap = defaultKeymap.filter { $0.value != id }
        applicabilityChecks[id] = nil
        onKeymapChange?()
    }

    private var applicabilityChecks: [CommandID: @MainActor (any WorkspaceContext) -> Bool] = [:]

    /// Sets when a command fits the current items, for commands registered without
    /// `isApplicable` (or to replace it). See `Command.isApplicable`.
    public func setApplicability(of id: CommandID, _ check: @escaping @MainActor (any WorkspaceContext) -> Bool) {
        applicabilityChecks[id] = check
    }

    /// Whether the command fits the current items; true when nothing says otherwise.
    public func isApplicable(_ id: CommandID, in context: any WorkspaceContext) -> Bool {
        guard let check = applicabilityChecks[id] ?? commands[id]?.isApplicable else { return true }
        return check(context)
    }

    public var allCommands: [Command] { registrationOrder.compactMap { commands[$0] } }

    public func commandID(for chord: KeyChord) -> CommandID? {
        if let override = overrides[chord] { return override }
        return defaultKeymap[chord]
    }

    /// The chords currently bound to a command (defaults plus overrides).
    public func chords(for id: CommandID) -> [KeyChord] {
        var result = Set(defaultKeymap.filter { $0.value == id && overrides[$0.key] == nil }.map(\.key))
        for (chord, target) in overrides where target == id { result.insert(chord) }
        return result.sorted { $0.description < $1.description }
    }

    /// The chord shown for a command (menus, function-key bar): its first default key that is still
    /// bound to it, otherwise any chord bound to it.
    public func primaryChord(for id: CommandID) -> KeyChord? {
        let bound = chords(for: id)
        if let command = commands[id], let first = command.defaultKeys.first(where: bound.contains) { return first }
        return bound.first
    }

    public func bind(_ chord: KeyChord, to id: CommandID?) {
        overrides[chord] = .some(id)
        onKeymapChange?()
    }

    /// Called after every change to the user's keys (to save them).
    public var onKeymapChange: (() -> Void)?

    /// The user's changes to the default keys, for saving. Setting it replaces them all
    /// without calling `onKeymapChange`.
    public var keyOverrides: [KeyBindingOverride] {
        get {
            overrides.map { KeyBindingOverride(chord: $0.key, command: $0.value) }
                .sorted { $0.chord.description < $1.chord.description }
        }
        set {
            overrides = Dictionary(newValue.map { ($0.chord, $0.command) }, uniquingKeysWith: { _, last in last })
        }
    }

    /// The command a chord runs now, other than `id` (to warn before taking the chord away from it).
    public func command(using chord: KeyChord, otherThan id: CommandID) -> Command? {
        guard let current = commandID(for: chord), current != id else { return nil }
        return commands[current]
    }

    /// Gives `chord` to `id`; a command that had it loses it.
    public func assign(_ chord: KeyChord, to id: CommandID) {
        overrides[chord] = defaultKeymap[chord] == id ? nil : .some(id)
        onKeymapChange?()
    }

    /// Takes `chord` away from `id`, leaving it unbound.
    public func removeKey(_ chord: KeyChord, from id: CommandID) {
        guard commandID(for: chord) == id else { return }
        overrides[chord] = defaultKeymap[chord] == nil ? nil : .some(nil)
        onKeymapChange?()
    }

    /// Gives `id` its default keys back (taking them from commands they were given to) and
    /// removes the keys the user added to it.
    public func resetKeys(of id: CommandID) {
        for (chord, target) in overrides where target == id || defaultKeymap[chord] == id { overrides[chord] = nil }
        onKeymapChange?()
    }

    /// Back to every command's default keys.
    public func resetAllKeys() {
        overrides = [:]
        onKeymapChange?()
    }

    /// Whether `id` has keys other than its defaults.
    public func hasChangedKeys(_ id: CommandID) -> Bool {
        overrides.contains { $0.value == id || defaultKeymap[$0.key] == id }
    }

    /// Runs the command bound to `chord`. Returns false if nothing is bound.
    @discardableResult
    public func perform(_ chord: KeyChord, in context: any WorkspaceContext) -> Bool {
        guard let id = commandID(for: chord) else { return false }
        return perform(id, in: context)
    }

    @discardableResult
    public func perform(_ id: CommandID, in context: any WorkspaceContext) -> Bool {
        guard let command = commands[id], command.isEnabled(context) else { return false }
        command.run(context)
        return true
    }
}

/// One change to the default keys: `chord` runs `command`, or nothing when `command` is nil
/// (a default key the user removed).
public struct KeyBindingOverride: Codable, Hashable, Sendable {
    public var chord: KeyChord
    public var command: CommandID?

    public init(chord: KeyChord, command: CommandID?) {
        self.chord = chord
        self.command = command
    }
}
