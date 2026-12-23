import AppKit
import BasilCore
import BasilIntegrations
import BasilOperations
import BasilVFS

/// Total Commander's numpad selection commands: Num+ / Num- select or deselect a group by mask,
/// Num* inverts, Num/ restores, Option+Num+ / Option+Num- work on the cursor file's extension.
extension MainWindowController {
    private static let maskHistoryKey = "selectGroup.history"
    private static let includeFoldersKey = "selectGroup.includeFolders"
    private static let maskHistoryLimit = 20

    /// Masks used before, newest first: Select Group, Deselect Group and every "Only files
    /// matching" field (copy, move, pack, unpack, checksums) share them, like TC.
    var maskHistory: [String] { defaults.stringArray(forKey: Self.maskHistoryKey) ?? [] }

    /// Puts `mask` first in the shared history (nothing for an empty one).
    func rememberMask(_ mask: String) {
        let mask = mask.trimmingCharacters(in: .whitespaces)
        guard !mask.isEmpty else { return }
        defaults.set(Array(([mask] + maskHistory.filter { $0 != mask }).prefix(Self.maskHistoryLimit)),
                     forKey: Self.maskHistoryKey)
    }

    /// Num+ (select) or Num- (deselect): asks for a mask in quick-filter syntax (`*.mp3;*.flac`,
    /// exclusions after `|`), then changes the matching items of the active pane.
    func selectGroup(_ select: Bool) {
        guard let window else { return }
        let pane = activePane
        Task {
            guard let answer = await askMask(in: window, select: select) else { return }
            guard let filter = try? NameFilter(answer.mask), !filter.isEmpty else { return }
            let changed = pane.model.setSelection(select, matching: filter, includeFolders: answer.includeFolders)
            announceSelection(in: pane, select: select, changed: changed)
        }
    }

    /// Option+Num+ / Option+Num-: all files with the cursor file's extension.
    func selectSameExtension(_ select: Bool) {
        let pane = activePane
        guard let item = pane.cursorItem, !item.isDirectoryLike else { return announceImmediately("No file") }
        let changed = pane.model.setSelection(select, extension: item.nameAndExtension.ext)
        announceSelection(in: pane, select: select, changed: changed)
    }

    func invertSelection() {
        let includeFolders = settings.settings.invertIncludesFolders
        let changed = activePane.model.invertSelection(includeFolders: includeFolders)
        // Nothing to invert (a folder of folders with the setting off) says why instead of
        // "Selected, 0 items".
        if changed == 0 { return announceImmediately(includeFolders ? "No items" : "No files to invert") }
        let count = activePane.model.selected.count
        Announcement.postImmediately(count > 0 ? "Selected, \(itemCount(count))" : "Deselected")
    }

    func restoreSelection() {
        let pane = activePane
        guard !pane.model.previousSelection.isEmpty else { return announceImmediately("No earlier selection") }
        pane.model.restoreSelection()
        announceSelection(in: pane, select: true, changed: 1)
    }

    /// Mark > Save Selection: Restore Selection (Num/) then brings this selection back.
    func saveSelection() {
        let pane = activePane
        guard !pane.model.selected.isEmpty else { return announceImmediately("Nothing selected") }
        pane.model.saveSelection()
        announceImmediately("Saved selection, \(itemCount(pane.model.selected.count))")
    }

    /// Mark > Save Selection to File...: the selected names, one per line, in a text file.
    func saveSelectionToFile() {
        guard let window else { return }
        let pane = activePane
        let names = pane.model.rows.filter { pane.model.selected.contains($0.path) }.map(\.name)
        guard !names.isEmpty else { return announceImmediately("Nothing selected") }
        let panel = NSSavePanel()
        panel.title = "Save Selection to File"
        panel.message = "The selected names are saved one per line."
        panel.nameFieldStringValue = "Selection.txt"
        panel.directoryURL = URL(fileURLWithPath: (providers.localPath(of: pane.model.directory)
            ?? .local(FileManager.default.homeDirectoryForCurrentUser.path)).path, isDirectory: true)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            let path = VFSPath.local(url.path)
            let queued = queue.add(SaveTextFileOperation(path: path, text: names.joined(separator: "\n") + "\n", registry: providers))
            queued.whenDone = { [weak self] state in
                guard let self, state == .finished else { return }
                for p in [left, right] where p.model.directory == path.parent { p.model.refresh() }
            }
        }
    }

    /// Mark > Load Selection from File...: selects the items named in a text file (names or full
    /// paths, one per line; also lists made elsewhere).
    func loadSelectionFromFile() {
        guard let window else { return }
        let pane = activePane
        let panel = NSOpenPanel()
        panel.title = "Load Selection from File"
        panel.message = "Items named in the file (one name or path per line) are selected."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let local = providers.localPath(of: pane.model.directory) {
            panel.directoryURL = URL(fileURLWithPath: local.path, isDirectory: true)
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            Task {
                let text = await Task.detached(priority: .userInitiated) { () -> String? in
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 16 << 20 else { return nil }
                    return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
                }.value
                guard let text else { return self.announceImmediately("Could not read \(url.lastPathComponent)") }
                self.selectNamed(text.components(separatedBy: .newlines), in: pane)
            }
        }
    }

    /// Mark > Select Names on Clipboard (TC's Paste Selection): files copied in Finder, or text
    /// with one name or path per line.
    func selectFromClipboard() {
        let board = NSPasteboard.general
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let lines = !urls.isEmpty ? urls.map(\.path) : (board.string(forType: .string)?.components(separatedBy: .newlines) ?? [])
        guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return announceImmediately("No names on the clipboard")
        }
        selectNamed(lines, in: activePane)
    }

    private func selectNamed(_ lines: [String], in pane: PaneViewController) {
        let count = pane.model.selectNamed(lines)
        Announcement.postImmediately(count == 0 ? "No matching items" : "Selected, \(itemCount(count))")
    }

    /// Show > Show Only Selected: the pane lists only the selected items until this is turned off
    /// or another folder is shown.
    func toggleOnlySelected() {
        let pane = activePane
        if pane.model.onlySelected != nil {
            pane.model.setOnlySelected(false, cursor: pane.cursorPath)
            return announceImmediately("Showing all items")
        }
        guard !pane.model.selected.isEmpty else { return announceImmediately("Nothing selected") }
        let count = pane.model.selected.count
        let cursor = pane.cursorPath.flatMap { pane.model.selected.contains($0) ? $0 : nil }
            ?? pane.model.rows.first { pane.model.selected.contains($0.path) }?.path
        let staysOnItem = cursor == pane.cursorPath
        pane.model.setOnlySelected(true, cursor: cursor)
        // When the cursor has to move to another item, that row is read afterwards.
        let message = "Showing only \(itemCount(count)) selected"
        if staysOnItem { announceImmediately(message) } else { announce(message) }
    }

    /// Same words as Space: "Selected, 3 items", "Deselected, 1 item", "Deselected".
    private func announceSelection(in pane: PaneViewController, select: Bool, changed: Int) {
        let count = pane.model.selected.count
        let message = changed == 0 ? "No matching items"
            : select ? "Selected, \(itemCount(count))"
            : count > 0 ? "Deselected, \(itemCount(count))" : "Deselected"
        Announcement.postImmediately(message)
    }

    private struct MaskAnswer {
        let mask: String
        let includeFolders: Bool
    }

    /// The Select Group / Deselect Group sheet: a mask with the masks used before, and whether
    /// folders count. Both sheets share the history, like TC.
    private func askMask(in window: NSWindow, select: Bool) async -> MaskAnswer? {
        let history = defaults.stringArray(forKey: Self.maskHistoryKey) ?? []
        let alert = NSAlert()
        alert.messageText = select ? "Select group:" : "Deselect group:"
        alert.informativeText = "Patterns such as *.mp3;*.flac, exclusions after |"
        alert.addButton(withTitle: select ? "Select" : "Deselect")
        alert.addButton(withTitle: "Cancel")

        let combo = NSComboBox(frame: NSRect(x: 0, y: 30, width: 420, height: 26))
        combo.addItems(withObjectValues: history)
        combo.stringValue = history.first ?? "*"
        combo.completes = true
        combo.setAccessibilityLabel("Mask")
        let folders = NSButton(checkboxWithTitle: "Include folders", target: nil, action: nil)
        folders.frame = NSRect(x: 0, y: 0, width: 420, height: 22)
        folders.state = defaults.bool(forKey: Self.includeFoldersKey) ? .on : .off
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 56))
        accessory.addSubview(combo)
        accessory.addSubview(folders)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = combo

        let confirmed: Bool = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
            alert.window.makeFirstResponder(combo)
            combo.currentEditor()?.selectAll(nil)
        }
        let mask = combo.stringValue.trimmingCharacters(in: .whitespaces)
        guard confirmed, !mask.isEmpty else { return nil }
        let includeFolders = folders.state == .on
        defaults.set(includeFolders, forKey: Self.includeFoldersKey)
        rememberMask(mask)
        return MaskAnswer(mask: mask, includeFolders: includeFolders)
    }
}
