import BasilCore
import Testing
@testable import BasilUI

struct CommandPaletteTests {
    typealias Entry = CommandPaletteController.Entry
    let entries = [
        Entry(id: "file.pack", title: "Pack...", keys: ["Option+F5"], menu: "Files, Archives"),
        Entry(id: "file.unpack", title: "Unpack...", keys: ["Option+F9"], menu: "Files, Archives"),
        Entry(id: "file.copy", title: "Copy", keys: ["F5"], menu: "Files"),
        Entry(id: "file.copyPath", title: "Copy Path", keys: ["Option+Cmd+C"], menu: "Commands"),
        Entry(id: "select.all", title: "Select All", keys: [], menu: "Mark"),
    ]

    @Test func titlesStartingWithTheTextComeFirst() {
        let found = CommandPaletteController.filter(entries, text: "copy", recent: [])
        #expect(found.map(\.id) == ["file.copy", "file.copyPath"])
        #expect(CommandPaletteController.filter(entries, text: "path", recent: []).map(\.id) == ["file.copyPath"])
    }

    @Test func wordsMayMatchKeysAndMenus() {
        #expect(CommandPaletteController.filter(entries, text: "archives", recent: []).map(\.id) == ["file.pack", "file.unpack"])
        #expect(CommandPaletteController.filter(entries, text: "f5", recent: []).map(\.id) == ["file.copy", "file.pack"])
        #expect(CommandPaletteController.filter(entries, text: "copy commands", recent: []).map(\.id) == ["file.copyPath"])
    }

    @Test func recentCommandsComeFirst() {
        let found = CommandPaletteController.filter(entries, text: "", recent: ["select.all", "file.unpack"])
        #expect(found.prefix(2).map(\.id) == ["select.all", "file.unpack"])
        #expect(found.count == entries.count)
    }

    @Test func spokenRow() {
        #expect(entries[0].spoken == "Pack..., Option+F5, in Files, Archives")
        #expect(entries[4].spoken == "Select All, in Mark")
    }
}
