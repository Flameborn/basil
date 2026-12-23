import AppKit
import BasilCore
import BasilIntegrations
import BasilVFS
import Foundation
import Testing
@testable import BasilUI

/// Large-directory benchmark. Runs only when BASIL_PERF_DIR points at a big directory, e.g.:
///   mkdir -p /tmp/big && (cd /tmp/big && seq 200000 | sed 's/^/file /' | xargs -I{} touch "{}")
///   BASIL_PERF_DIR=/tmp/big swift test -c release --package-path Packages/BasilUI --filter largeDirectory
@MainActor
@Suite struct PaneModelPerformanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BASIL_PERF_DIR"] != nil))
    func largeDirectoryLoadsSortsAndFilters() async throws {
        let dir = VFSPath.local(ProcessInfo.processInfo.environment["BASIL_PERF_DIR"]!)
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        let model = PaneModel(registry: registry, directory: dir)

        func waitForReload(_ action: () -> Void) async -> Duration {
            let clock = ContinuousClock()
            let start = clock.now
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                var resumed = false
                model.onEvent = { event in
                    if case .reloaded = event, !resumed { resumed = true; c.resume() }
                }
                action()
            }
            return clock.now - start
        }

        let load = await waitForReload { model.load(dir) }
        print("PERF load+sort \(model.rows.count) items: \(load)")
        let sort = await waitForReload { model.setSortOrder(ListSortOrder(key: .size, ascending: false), cursor: nil) }
        print("PERF resort by size: \(sort)")
        let filter = await waitForReload { model.setFilter(try? NameFilter("*1234*"), cursor: nil) }
        print("PERF filter: \(filter) -> \(model.rows.count) rows")
        model.stop()
    }
}

@MainActor
@Suite struct PaneModelWatchTests {
    func poll(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// The start folder is watched too (it is loaded without a "directory change"), and both
    /// creations and removals show up.
    @Test func startFolderPicksUpCreatedAndRemovedFiles() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("basil-pane-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url.appendingPathComponent("a.txt"))
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        let dir = VFSPath.local(url.path)
        let model = PaneModel(registry: registry, directory: dir)
        model.load(dir)
        #expect(await poll { model.rows.map(\.name) == ["a.txt"] })
        try await Task.sleep(for: .milliseconds(300))
        try Data().write(to: url.appendingPathComponent("b.txt"))
        #expect(await poll { model.rows.map(\.name) == ["a.txt", "b.txt"] }, "\(model.rows.map(\.name))")
        try FileManager.default.moveItem(at: url.appendingPathComponent("b.txt"), to: url.appendingPathComponent("c.txt"))
        #expect(await poll { model.rows.map(\.name) == ["a.txt", "c.txt"] }, "\(model.rows.map(\.name))")
        model.reload(cursor: nil)
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.removeItem(at: url.appendingPathComponent("c.txt"))
        #expect(await poll { model.rows.map(\.name) == ["a.txt"] }, "\(model.rows.map(\.name))")
        model.stop()
    }

    /// A refresh keeps the cursor where it is when the listing arrives, not where it was when the
    /// refresh started: on a slow share the user moves on meanwhile (Quick Look through sounds).
    @Test func refreshKeepsTheCursorMovedWhileListing() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("basil-pane-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        for name in ["a.mp3", "b.mp3", "c.mp3"] { try Data().write(to: url.appendingPathComponent(name)) }
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        let dir = VFSPath.local(url.path)
        let model = PaneModel(registry: registry, directory: dir)
        var cursor: VFSPath? = dir.appending("a.mp3")
        var reported: [VFSPath?] = []
        model.currentCursorProvider = { cursor }
        model.onEvent = { event in if case .reloaded(let c) = event { reported.append(c) } }
        model.load(dir)
        #expect(await poll { reported.count == 1 })
        model.refresh()
        cursor = dir.appending("c.mp3") // the user pressed Down twice while the folder was read
        #expect(await poll { reported.count == 2 })
        #expect(reported.last == dir.appending("c.mp3"))
        model.stop()
    }
}

/// Total Commander's numpad selection: groups, same extension, invert, restore.
@MainActor
@Suite struct PaneSelectionTests {
    func poll(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @Test func groupsInvertAndRestore() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("basil-select-\(UUID())")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Music.d"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        for name in ["a.mp3", "b.MP3", "c.flac", "d.txt", "readme"] {
            try Data().write(to: url.appendingPathComponent(name))
        }
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        let dir = VFSPath.local(url.path)
        let model = PaneModel(registry: registry, directory: dir)
        model.load(dir)
        #expect(await poll { model.rows.count == 6 })
        func names() -> [String] { model.selectedItems.map(\.name).sorted() }

        #expect(model.setSelection(true, matching: try NameFilter("*.mp3;*.flac"), includeFolders: false) == 3)
        #expect(names() == ["a.mp3", "b.MP3", "c.flac"])
        #expect(model.setSelection(false, matching: try NameFilter("*.flac"), includeFolders: false) == 1)
        #expect(names() == ["a.mp3", "b.MP3"])
        // Folders count only when asked for.
        #expect(model.setSelection(true, matching: try NameFilter("*.d"), includeFolders: false) == 0)
        #expect(model.setSelection(true, matching: try NameFilter("*.d"), includeFolders: true) == 1)
        #expect(names() == ["Music.d", "a.mp3", "b.MP3"])

        // Invert touches files only.
        model.invertSelection()
        #expect(names() == ["Music.d", "c.flac", "d.txt", "readme"])
        // With the setting it inverts folders too, and says how many items changed.
        #expect(model.invertSelection(includeFolders: true) == 6)
        #expect(names() == ["a.mp3", "b.MP3"])

        // Same extension, without case; a file without one matches files without one.
        model.deselectAll()
        #expect(model.setSelection(true, extension: "mp3") == 2)
        #expect(model.setSelection(true, extension: "") == 1)
        #expect(names() == ["a.mp3", "b.MP3", "readme"])
        #expect(model.setSelection(false, extension: "MP3") == 2)
        #expect(names() == ["readme"])

        // Num/ brings back what was selected before the last bulk change.
        model.deselectAll()
        #expect(names().isEmpty)
        model.restoreSelection()
        #expect(names() == ["readme"])
        model.stop()
    }
}

/// Cmd+Shift+S with several folders: every folder keeps its size in the rows, also when the
/// pane reloads while the sizes are calculated.
@MainActor
@Suite struct PaneFolderSizeTests {
    func poll(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test func sizesOfSeveralFoldersSurviveAReload() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("basil-sizes-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        for (folder, bytes) in [("Alpha", 100), ("Beta", 2000), ("Gamma", 30)] {
            let sub = url.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: sub.appendingPathComponent("inner"), withIntermediateDirectories: true)
            try Data(count: bytes).write(to: sub.appendingPathComponent("inner/data.bin"))
        }
        let registry = ProviderRegistry()
        registry.register(LocalProvider())
        let dir = VFSPath.local(url.path)
        let model = PaneModel(registry: registry, directory: dir)
        model.load(dir)
        #expect(await poll { model.rows.count == 3 && !model.isLoading })
        let folders = model.rows.map(\.path)

        // A reload starts while the sizes are calculated, and one after.
        let sizes = Task { try await model.calculateSizes(of: folders) }
        model.reload(cursor: nil)
        _ = try await sizes.value
        func shown() -> [String: Int64] {
            Dictionary(uniqueKeysWithValues: model.rows.compactMap { item in item.size.map { (item.name, $0) } })
        }
        let expected: [String: Int64] = ["Alpha": 100, "Beta": 2000, "Gamma": 30]
        #expect(await poll { !model.isLoading && shown() == expected }, "\(shown())")
        model.reload(cursor: nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await poll { !model.isLoading && shown() == expected }, "\(shown())")
        model.stop()
    }
}

/// The status line: zero counts left out, the selection, free space at the end.
@Suite struct StatusSummaryTests {
    func item(_ name: String, folder: Bool = false, size: Int64? = nil) -> FileItem {
        FileItem(path: .local("/x/\(name)"), kind: folder ? .directory : .file, size: size, modified: nil)
    }

    @Test func leavesOutZeroCountsAndEndsWithFreeSpace() {
        let size = SizeFormat(unit: .dynamic, base: 1000)
        let rows = [item("a", folder: true), item("b.txt", size: 1500), item("c.txt", size: 500)]
        let space = FreeSpace(available: 120_000_000_000, total: 500_000_000_000)

        let none = StatusSummary(rows: rows, selected: [])
        #expect(none.text(size: size, freeSpace: space, filter: nil, hiddenShown: false)
                == "Nothing selected, 2 files, 1 folder, 2 KB, 120 GB free of 500 GB")
        let two = StatusSummary(rows: rows, selected: [rows[1].path, rows[2].path])
        #expect(two.text(size: size, freeSpace: nil, filter: nil, hiddenShown: false) == "Selected 2 of 2 files, 2 KB")
        let mixed = StatusSummary(rows: rows, selected: [rows[0].path, rows[1].path])
        #expect(mixed.text(size: size, freeSpace: nil, filter: "*.txt", hiddenShown: true)
                == "Selected 1 of 2 files, 1 of 1 folder, 1.5 KB, filter *.txt, hidden files shown")
        #expect(StatusSummary(rows: [], selected: []).text(size: size, freeSpace: nil, filter: nil, hiddenShown: false) == "Empty folder")
        #expect(FreeSpace.of(localFolder: NSTemporaryDirectory()).map { $0.total > 0 && $0.available <= $0.total } == true)
    }
}

/// VoiceOver also asks a table through the array calls (a count, then one child at a time).
/// AppKit answered those with one proxy per row, so VoiceOver fetched every row of a big folder
/// on each cursor move; the answers must come from Basil's own elements.
@MainActor
@Suite struct PaneTableAccessibilityTests {
    final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 3000 }
    }

    /// Gives each row an identity, so a reload keeps the elements of unchanged rows.
    final class Keys: PaneTableViewKeyDelegate {
        func paneTable(_ table: PaneTableView, perform chord: KeyChord) -> Bool { false }
        func paneTable(_ table: PaneTableView, typeAhead text: String) {}
        func paneTableDidBecomeFirstResponder(_ table: PaneTableView) {}
        func paneTableMenu(_ table: PaneTableView) -> NSMenu? { nil }
        func paneTable(_ table: PaneTableView, spokenTextForRow row: Int, column: Int) -> String { "row \(row)" }
        func paneTable(_ table: PaneTableView, identityOfRow row: Int) -> AnyHashable? { row }
    }

    @Test func arrayCallsAnswerWithOwnElements() throws {
        let rows = Rows()
        let table = PaneTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        table.dataSource = rows
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.documentView = table
        table.frame.size.width = 400
        table.reloadData()
        table.sizeToFit()
        table.selectRowIndexes(IndexSet(integer: 2500), byExtendingSelection: false)

        let children = table.accessibilityChildren() ?? []
        #expect(table.accessibilityArrayAttributeCount(.children) == children.count)
        #expect(children.count < 100)
        #expect(table.accessibilityArrayAttributeCount(.rows) == 3000)
        let last = table.accessibilityArrayAttributeValues(.rows, index: 2998, maxCount: 5)
        #expect(last.count == 2)
        #expect((last.first as? PaneRowElement)?.row == 2998)
        let selected = try #require(table.accessibilityArrayAttributeValues(.selectedRows, index: 0, maxCount: 1).first as? PaneRowElement)
        #expect(selected.row == 2500)
        #expect(selected === table.rowElement(2500))
        let index = table.accessibilityIndex(ofChild: selected)
        #expect(index >= 0 && (children[index] as AnyObject) === selected)
    }

    /// Sorting and refreshing move rows: the message stays while the cursor is on the same item at
    /// another row, and gives way when the cursor lands on another item.
    @Test func immediateSpeechSurvivesAReloadThatMovesTheSameItem() throws {
        final class Shifting: PaneTableViewKeyDelegate {
            var offset = 0
            func paneTable(_ table: PaneTableView, perform chord: KeyChord) -> Bool { false }
            func paneTable(_ table: PaneTableView, typeAhead text: String) {}
            func paneTableDidBecomeFirstResponder(_ table: PaneTableView) {}
            func paneTableMenu(_ table: PaneTableView) -> NSMenu? { nil }
            func paneTable(_ table: PaneTableView, spokenTextForRow row: Int, column: Int) -> String { "row \(row)" }
            func paneTable(_ table: PaneTableView, identityOfRow row: Int) -> AnyHashable? { row - offset }
        }
        let rows = Rows()
        let keys = Shifting()
        let table = PaneTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        table.dataSource = rows
        table.keyDelegate = keys
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.documentView = table
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        table.reloadData()
        #expect(window.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        table.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
        #expect(table.speakImmediately("Sorted by size, descending"))
        let message = try #require(table.accessibilityFocusedUIElement as? SpokenMessageElement)

        keys.offset = 3
        table.withoutFocusAnnouncements {
            table.reloadData()
            table.selectRowIndexes(IndexSet(integer: 8), byExtendingSelection: false)
        }
        table.rowsReplaced()
        #expect((table.accessibilityFocusedUIElement as AnyObject) === message)

        table.selectRowIndexes(IndexSet(integer: 9), byExtendingSelection: false)
        #expect((table.accessibilityFocusedUIElement as AnyObject) === table.rowElement(9))
    }

    /// Which typed keys may run a command menu item.
    @Test func menuKeysLeaveTextEditingAlone() {
        let optionLeft = KeyChord(.left, .option), commandLeft = KeyChord(.left, [.command, .option])
        let copy = KeyChord(.function(5)), connect = KeyChord(.character("k"), .command)
        for chord in [optionLeft, commandLeft, copy, connect] {
            #expect(!CommandMenuBuilder.takesKey(chord, focus: .fileList))
            #expect(CommandMenuBuilder.takesKey(chord, focus: .mainWindow))
        }
        for focus in [CommandMenuBuilder.KeyFocus.mainWindowText, .otherWindow] {
            #expect(!CommandMenuBuilder.takesKey(optionLeft, focus: focus))
            #expect(!CommandMenuBuilder.takesKey(commandLeft, focus: focus))
            #expect(!CommandMenuBuilder.takesKey(KeyChord(.character("="), .option), focus: focus))
            #expect(CommandMenuBuilder.takesKey(connect, focus: focus))
        }
        #expect(CommandMenuBuilder.takesKey(copy, focus: .mainWindowText))
        #expect(!CommandMenuBuilder.takesKey(copy, focus: .otherWindow))
        #expect(!CommandMenuBuilder.takesKey(KeyChord(.function(8)), focus: .otherWindow))
    }

    /// Space: "Selected, 2 items" is spoken through a focus change (an announcement cannot cut
    /// off VoiceOver's reading of a row). The message keeps focus through a reload of the same
    /// rows, and the next cursor move gives focus back to the row.
    @Test func immediateSpeechTakesFocusUntilTheCursorMoves() throws {
        let rows = Rows()
        let keys = Keys()
        let table = PaneTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        table.dataSource = rows
        table.keyDelegate = keys
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.documentView = table
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        table.reloadData()
        #expect(window.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        table.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
        #expect((table.accessibilityFocusedUIElement as AnyObject) === table.rowElement(5))

        #expect(table.speakImmediately("Selected, 2 items"))
        let message = try #require(table.accessibilityFocusedUIElement as? SpokenMessageElement)
        #expect(message.accessibilityLabel() == "Selected, 2 items")
        #expect(message.accessibilityRoleDescription() == "")
        table.reloadData()
        table.rowsReplaced()
        #expect((table.accessibilityFocusedUIElement as AnyObject) === message)

        table.selectRowIndexes(IndexSet(integer: 6), byExtendingSelection: false)
        #expect((table.accessibilityFocusedUIElement as AnyObject) === table.rowElement(6))
    }
}
