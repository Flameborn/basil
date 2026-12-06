import Foundation

/// An item of a tree the user edits in Settings (the Start menu, the menus of Settings > Menus).
/// The editing steps (`MenuTree`) find items by ID anywhere in the tree.
public protocol MenuTreeItem: Identifiable where ID == UUID {
    var title: String { get }
    var isSubmenu: Bool { get }
    var children: [Self] { get set }
}

/// Editing steps shared by Settings > Start Menu and Settings > Menus.
public enum MenuTree {
    /// Every item with its depth, in menu order (a submenu before its items).
    public static func flattened<T: MenuTreeItem>(_ items: [T], depth: Int = 0) -> [(entry: T, depth: Int)] {
        items.flatMap { item in [(item, depth)] + flattened(item.children, depth: depth + 1) }
    }

    public static func item<T: MenuTreeItem>(_ id: UUID, in items: [T]) -> T? {
        flattened(items).first { $0.entry.id == id }?.entry
    }

    /// The submenu titles leading to an item ("Tools", "Images"); empty at the top.
    public static func path<T: MenuTreeItem>(to id: UUID, in items: [T]) -> [String]? {
        for item in items {
            if item.id == id { return [] }
            if let inner = path(to: id, in: item.children) { return [item.title] + inner }
        }
        return nil
    }

    /// Changes the item with `id` in place.
    public static func update<T: MenuTreeItem>(_ id: UUID, in items: inout [T], _ change: (inout T) -> Void) {
        for i in items.indices {
            if items[i].id == id { change(&items[i]); return }
            update(id, in: &items[i].children, change)
        }
    }

    /// Inserts `new` after the item `after` at its level, or at the end when `after` is nil or missing.
    public static func insert<T: MenuTreeItem>(_ new: T, after: UUID?, in items: inout [T]) {
        guard let after, insertAfter(new, after, &items) else {
            items.append(new)
            return
        }
    }

    private static func insertAfter<T: MenuTreeItem>(_ new: T, _ after: UUID, _ items: inout [T]) -> Bool {
        if let i = items.firstIndex(where: { $0.id == after }) {
            items.insert(new, at: i + 1)
            return true
        }
        for i in items.indices where insertAfter(new, after, &items[i].children) { return true }
        return false
    }

    /// Removes an item (a submenu with everything in it) and returns it.
    @discardableResult
    public static func remove<T: MenuTreeItem>(_ id: UUID, from items: inout [T]) -> T? {
        if let i = items.firstIndex(where: { $0.id == id }) { return items.remove(at: i) }
        for i in items.indices {
            if let removed = remove(id, from: &items[i].children) { return removed }
        }
        return nil
    }

    /// Moves an item up or down among the items of its submenu. False at either end.
    @discardableResult
    public static func move<T: MenuTreeItem>(_ id: UUID, by offset: Int, in items: inout [T]) -> Bool {
        if let i = items.firstIndex(where: { $0.id == id }) {
            let j = i + offset
            guard items.indices.contains(j) else { return false }
            items.swapAt(i, j)
            return true
        }
        for i in items.indices where contains(id, items[i].children) {
            return move(id, by: offset, in: &items[i].children)
        }
        return false
    }

    /// Moves an item to the end of the submenu right above it (its previous sibling).
    /// Returns that submenu's title, or nil when the item above is not a submenu.
    @discardableResult
    public static func moveIntoSubmenuAbove<T: MenuTreeItem>(_ id: UUID, in items: inout [T]) -> String? {
        if let i = items.firstIndex(where: { $0.id == id }) {
            guard i > 0, items[i - 1].isSubmenu else { return nil }
            let item = items.remove(at: i)
            items[i - 1].children.append(item)
            return items[i - 1].title
        }
        for i in items.indices where contains(id, items[i].children) {
            return moveIntoSubmenuAbove(id, in: &items[i].children)
        }
        return nil
    }

    /// Moves an item out of its submenu, right after the submenu. Returns the title of the
    /// submenu it is in now ("" at the top), or nil when it already is at the top.
    @discardableResult
    public static func moveOutOfSubmenu<T: MenuTreeItem>(_ id: UUID, in items: inout [T], parentTitle: String = "") -> String? {
        for i in items.indices {
            if let j = items[i].children.firstIndex(where: { $0.id == id }) {
                let item = items[i].children.remove(at: j)
                items.insert(item, at: i + 1)
                return parentTitle
            }
            if contains(id, items[i].children) {
                return moveOutOfSubmenu(id, in: &items[i].children, parentTitle: items[i].title)
            }
        }
        return nil
    }

    public static func contains<T: MenuTreeItem>(_ id: UUID, _ items: [T]) -> Bool {
        items.contains { $0.id == id || contains(id, $0.children) }
    }
}

/// One item of a menu edited in Settings > Menus.
public struct MenuEditorItem: Codable, Hashable, Sendable, MenuTreeItem {
    public enum Kind: String, Codable, Sendable { case command, submenu, separator }

    public var id: UUID
    public var kind: Kind
    public var command: CommandID?
    /// A submenu's title; for a command the user's own title ("" shows the command's title).
    public var title: String
    public var children: [MenuEditorItem]

    public var isSubmenu: Bool { kind == .submenu }

    public init(id: UUID = UUID(), kind: Kind, command: CommandID? = nil, title: String = "", children: [MenuEditorItem] = []) {
        self.id = id
        self.kind = kind
        self.command = command
        self.title = title
        self.children = children
    }

    public static func command(_ id: CommandID, title: String = "") -> MenuEditorItem {
        MenuEditorItem(kind: .command, command: id, title: title)
    }
    public static func submenu(_ title: String, _ children: [MenuEditorItem] = []) -> MenuEditorItem {
        MenuEditorItem(kind: .submenu, title: title, children: children)
    }
    public static func separator() -> MenuEditorItem { MenuEditorItem(kind: .separator) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .separator
        command = try c.decodeIfPresent(CommandID.self, forKey: .command)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        children = try c.decodeIfPresent([MenuEditorItem].self, forKey: .children) ?? []
    }
}

/// A menu the user changed in Settings > Menus: the whole tree, which replaces the menu's
/// default layout, plus the commands the default layout had when it was saved. Commands the
/// default gains later (a new version of Basil, a plugin turned on) are not in `known`, so they
/// still appear, at their default place; commands the user took out stay out.
public struct CustomMenu: Codable, Hashable, Sendable {
    /// The `menu` of the pane context menu.
    public static let contextMenu = "Context Menu"

    /// A top-level menu's title ("Files"), or `contextMenu`.
    public var menu: String
    public var items: [MenuEditorItem]
    public var known: [CommandID]

    public init(menu: String, items: [MenuEditorItem], known: [CommandID]) {
        self.menu = menu
        self.items = items
        self.known = known
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        menu = try c.decode(String.self, forKey: .menu)
        items = try c.decodeIfPresent([MenuEditorItem].self, forKey: .items) ?? []
        known = try c.decodeIfPresent([CommandID].self, forKey: .known) ?? []
    }
}

/// A `.basilmenu` file (Settings > Menus, Export and Import): the changed menus.
public struct MenuFile: Codable, Sendable {
    public static let fileExtension = "basilmenu"
    public var format = "basil-menus"
    public var version = 1
    public var menus: [CustomMenu]

    public init(menus: [CustomMenu]) { self.menus = menus }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public enum ReadError: Error, LocalizedError {
        case notAMenuFile, newerVersion(Int)
        public var errorDescription: String? {
            switch self {
            case .notAMenuFile: "The file is not a Basil menu file."
            case .newerVersion(let v): "The file was made by a newer Basil (menu file version \(v))."
            }
        }
    }

    public static func read(_ data: Data) throws -> MenuFile {
        guard let file = try? JSONDecoder().decode(MenuFile.self, from: data), file.format == "basil-menus" else {
            throw ReadError.notAMenuFile
        }
        guard file.version <= 1 else { throw ReadError.newerVersion(file.version) }
        return file
    }
}

/// Turning layouts into editable trees and back, and applying a `CustomMenu` to a default layout.
public enum MenuEditing {
    public static func items(from nodes: [MenuNode]) -> [MenuEditorItem] {
        nodes.map { node in
            switch node {
            case .command(let id): .command(id)
            case .separator: .separator()
            case .submenu(let title, let children): .submenu(title, items(from: children))
            }
        }
    }

    public static func nodes(from items: [MenuEditorItem]) -> [MenuNode] {
        items.compactMap { item in
            switch item.kind {
            case .command: item.command.map(MenuNode.command)
            case .separator: .separator
            case .submenu: .submenu(item.title.isEmpty ? "Untitled submenu" : item.title, nodes(from: item.children))
            }
        }
    }

    /// Every command in a layout with the submenu titles leading to it.
    public static func commands(in nodes: [MenuNode], path: [String] = []) -> [(id: CommandID, path: [String])] {
        nodes.flatMap { node -> [(id: CommandID, path: [String])] in
            switch node {
            case .command(let id): [(id, path)]
            case .separator: []
            case .submenu(let title, let children): commands(in: children, path: path + [title])
            }
        }
    }

    /// The user's own titles of commands in an edited tree.
    public static func titles(in items: [MenuEditorItem]) -> [CommandID: String] {
        var titles: [CommandID: String] = [:]
        for (item, _) in MenuTree.flattened(items) {
            let title = item.title.trimmingCharacters(in: .whitespaces)
            if item.kind == .command, let id = item.command, !title.isEmpty { titles[id] = title }
        }
        return titles
    }

    /// The menu as shown: the user's tree, plus the default's commands that came after it was
    /// saved, appended at their default submenu (made when missing).
    public static func apply(_ custom: CustomMenu, to defaults: [MenuNode]) -> [MenuNode] {
        var nodes = nodes(from: custom.items)
        let present = Set(commands(in: nodes).map(\.id))
        let known = Set(custom.known)
        for (id, path) in commands(in: defaults) where !present.contains(id) && !known.contains(id) {
            nodes = MenuLayout.append([.command(id)], into: nodes, path: path[...])
        }
        return nodes
    }
}
