/// The command menus of the menu bar (Total Commander style: Files, Mark, Commands, Net, Show, Tabs),
/// described by command ID so built-in features and plugins add items the same way. The UI turns
/// this into real menus and skips commands that are not registered.
public indirect enum MenuNode: Hashable, Sendable {
    case command(CommandID)
    case submenu(String, [MenuNode])
    case separator
}

@MainActor
public final class MenuLayout {
    public struct Menu: Sendable {
        public let title: String
        public var items: [MenuNode]
        /// Shown, disabled, while the menu has nothing else to show ("No connections yet").
        public var placeholder: String?
        /// The user's own titles of commands in this menu (Settings > Menus).
        public var titles: [CommandID: String] = [:]
    }

    /// Menus the user changed in Settings > Menus; each replaces its menu's layout in
    /// `shownMenus` and `shownContextMenu`, while `menus` and `contextMenu` stay the defaults.
    public var customMenus: [CustomMenu] = [] {
        didSet { if customMenus != oldValue { onChange?() } }
    }

    /// The menus as the menu bar shows them: the defaults with the user's changes.
    public var shownMenus: [Menu] {
        menus.map { menu in
            guard let custom = customMenus.first(where: { $0.menu == menu.title }) else { return menu }
            var shown = menu
            shown.items = MenuEditing.apply(custom, to: menu.items)
            shown.titles = MenuEditing.titles(in: custom.items)
            return shown
        }
    }

    /// The pane context menu as shown, with the user's titles.
    public var shownContextMenu: (items: [MenuNode], titles: [CommandID: String]) {
        guard let custom = customMenus.first(where: { $0.menu == CustomMenu.contextMenu }) else { return (contextMenu, [:]) }
        return (MenuEditing.apply(custom, to: contextMenu), MenuEditing.titles(in: custom.items))
    }

    /// The default layout of a top-level menu or the context menu (`CustomMenu.contextMenu`).
    public func defaultItems(of menu: String) -> [MenuNode] {
        menu == CustomMenu.contextMenu ? contextMenu : menus.first { $0.title == menu }?.items ?? []
    }

    public private(set) var menus: [Menu] = []
    /// The pane context menu (right click, VO+Shift+M, Shift+F10), like TC's file context menu.
    /// Commands that do not fit the items (`Command.isApplicable`) are left out when it opens.
    public private(set) var contextMenu: [MenuNode] = []
    /// Called after every change, so the menu bar can be rebuilt.
    public var onChange: (() -> Void)?

    public init() {}

    /// Adds a top-level menu, or appends to the existing one with the same title.
    public func addMenu(_ title: String, items: [MenuNode] = [], placeholder: String? = nil) {
        if let index = menus.firstIndex(where: { $0.title == title }) {
            menus[index].items += items
            if placeholder != nil { menus[index].placeholder = placeholder }
        } else {
            menus.append(Menu(title: title, items: items, placeholder: placeholder))
        }
        onChange?()
    }

    /// Replaces everything in a top-level menu (the Start menu after the user changed it); the
    /// menu keeps its place. A missing menu is added at the end.
    public func setItems(_ items: [MenuNode], of title: String) {
        if let index = menus.firstIndex(where: { $0.title == title }) {
            menus[index].items = items
        } else {
            menus.append(Menu(title: title, items: items))
        }
        onChange?()
    }

    /// Puts the menus named in `titles` first, in that order; the others (plugins' own menus)
    /// keep their order after them. The built-in menus call it, because the Start menu or a
    /// plugin may have added its menu before them.
    public func arrange(_ titles: [String]) {
        let rank = Dictionary(uniqueKeysWithValues: titles.enumerated().map { ($1, $0) })
        menus = menus.enumerated().sorted { a, b in
            (rank[a.element.title] ?? titles.count + a.offset) < (rank[b.element.title] ?? titles.count + b.offset)
        }.map(\.element)
        onChange?()
    }

    /// Takes a command out of every menu and the context menu (a plugin turned off); submenus
    /// left empty are removed too.
    public func remove(_ id: CommandID) {
        remove([id], fromMenus: true, fromContextMenu: true)
    }

    /// Takes commands out of the menu bar's menus, the context menu or both; submenus left
    /// empty are removed too.
    public func remove(_ ids: Set<CommandID>, fromMenus: Bool, fromContextMenu: Bool) {
        func strip(_ nodes: [MenuNode]) -> [MenuNode] {
            nodes.compactMap { node in
                switch node {
                case .command(let c): return ids.contains(c) ? nil : node
                case .submenu(let title, let children):
                    let kept = strip(children)
                    return kept.isEmpty && !children.isEmpty ? nil : .submenu(title, kept)
                case .separator: return node
                }
            }
        }
        if fromMenus { for i in menus.indices { menus[i].items = strip(menus[i].items) } }
        if fromContextMenu { contextMenu = strip(contextMenu) }
        onChange?()
    }

    /// Appends `items` to the pane context menu, or to a submenu of it.
    public func addToContextMenu(_ items: [MenuNode], submenu path: [String] = []) {
        contextMenu = Self.append(items, into: contextMenu, path: path[...])
    }

    /// Appends `items` to a top-level menu, or to a submenu inside it (`path` is the submenu titles).
    /// Missing menus and submenus are created.
    public func add(_ items: [MenuNode], to menu: String, submenu path: [String] = []) {
        if !menus.contains(where: { $0.title == menu }) { menus.append(Menu(title: menu, items: [])) }
        let index = menus.firstIndex { $0.title == menu }!
        menus[index].items = Self.append(items, into: menus[index].items, path: path[...])
        onChange?()
    }

    nonisolated static func append(_ items: [MenuNode], into nodes: [MenuNode], path: ArraySlice<String>) -> [MenuNode] {
        guard let title = path.first else { return nodes + items }
        var nodes = nodes
        for (i, node) in nodes.enumerated() {
            if case .submenu(let t, let children) = node, t == title {
                nodes[i] = .submenu(t, append(items, into: children, path: path.dropFirst()))
                return nodes
            }
        }
        nodes.append(.submenu(title, append(items, into: [], path: path.dropFirst())))
        return nodes
    }
}
