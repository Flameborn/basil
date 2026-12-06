import Foundation
import Testing
@testable import BasilCore

@MainActor
struct MenuCustomizationTests {
    @Test func builtinMenusKeepTheirOrderWhateverRegisteredFirst() {
        let layout = MenuLayout()
        layout.setItems([.command("start.change")], of: "Start")
        layout.addMenu("Plugin Menu")
        layout.addMenu("Files")
        layout.addMenu("Start")
        layout.addMenu("Tabs")
        layout.arrange(["Files", "Start", "Tabs"])
        #expect(layout.menus.map(\.title) == ["Files", "Start", "Tabs", "Plugin Menu"])
    }

    @Test func customMenuReplacesTheDefaultAndKeepsTitles() {
        let layout = MenuLayout()
        layout.addMenu("Files", items: [.command("file.copy"), .command("file.move"), .separator, .command("file.delete")])
        var changes = 0
        layout.onChange = { changes += 1 }
        let custom = CustomMenu(menu: "Files", items: [
            .command("file.move", title: "Move Elsewhere"),
            .submenu("Danger", [.command("file.delete")]),
        ], known: ["file.copy", "file.move", "file.delete"])
        layout.customMenus = [custom]
        layout.customMenus = [custom]
        #expect(changes == 1)
        #expect(layout.menus[0].items.count == 4)
        #expect(layout.shownMenus[0].items == [.command("file.move"), .submenu("Danger", [.command("file.delete")])])
        #expect(layout.shownMenus[0].titles == ["file.move": "Move Elsewhere"])
    }

    @Test func commandsAddedLaterAppearAtTheirDefaultPlace() {
        let defaults: [MenuNode] = [.command("a"), .command("b"), .submenu("Plugins", [.command("plugin.new")])]
        let custom = CustomMenu(menu: "Files", items: [.command("b")], known: ["a", "b"])
        // "a" was taken out by the user and stays out; the plugin's command is new, so it shows.
        #expect(MenuEditing.apply(custom, to: defaults) == [.command("b"), .submenu("Plugins", [.command("plugin.new")])])
    }

    @Test func contextMenuCanBeChanged() {
        let layout = MenuLayout()
        layout.addToContextMenu([.command("file.copy"), .command("file.move")])
        layout.customMenus = [CustomMenu(menu: CustomMenu.contextMenu, items: [.command("file.move", title: "Move")],
                                         known: ["file.copy", "file.move"])]
        #expect(layout.shownContextMenu.items == [.command("file.move")])
        #expect(layout.shownContextMenu.titles == ["file.move": "Move"])
        #expect(layout.defaultItems(of: CustomMenu.contextMenu) == [.command("file.copy"), .command("file.move")])
    }

    @Test func treeAndNodesRoundTrip() {
        let nodes: [MenuNode] = [.command("a"), .separator, .submenu("S", [.command("b"), .submenu("T", [.command("c")])])]
        #expect(MenuEditing.nodes(from: MenuEditing.items(from: nodes)) == nodes)
        #expect(MenuEditing.commands(in: nodes).map(\.path) == [[], ["S"], ["S", "T"]])
    }

    @Test func menuFilesRoundTripAndRefuseOtherFiles() throws {
        let file = MenuFile(menus: [CustomMenu(menu: "Mark", items: [.separator(), .command("select.all", title: "All")],
                                               known: ["select.all"])])
        let read = try MenuFile.read(file.encoded())
        #expect(read.menus == file.menus)
        #expect(throws: MenuFile.ReadError.self) { try MenuFile.read(Data("{\"menus\": []}".utf8)) }
        #expect(throws: MenuFile.ReadError.self) { try MenuFile.read(Data("not json".utf8)) }
    }

    @Test func settingsWithoutCustomMenusDecode() throws {
        let settings = try JSONDecoder().decode(BasilSettings.self, from: Data("{}".utf8))
        #expect(settings.customMenus.isEmpty)
    }
}
