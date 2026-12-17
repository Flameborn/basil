import AppKit
import BasilCore
import BasilVFS

/// One folder in a tab's history, with the item the cursor was on when the pane left it.
struct FolderHistoryEntry: Codable, Equatable {
    var directory: VFSPath
    var cursor: VFSPath?
}

/// Folder history like Total Commander's and Finder's: each tab keeps the folders it showed
/// (saved with the tabs). Back and Forward (Cmd+[ and Cmd+], Option+Left and Option+Right) walk
/// it, Folder History (Option+Down, TC's Alt+Down) lists it at the cursor row. Going somewhere
/// new from an earlier folder drops the later ones, like a browser.
extension PaneViewController {
    static let historyLimit = 50

    /// Before the pane loads another folder: the cursor item, to come back to it.
    func rememberHistoryCursor() {
        let index = tabs[activeTabIndex].historyIndex
        guard tabs[activeTabIndex].history.indices.contains(index),
              tabs[activeTabIndex].history[index].directory == model.directory else { return }
        tabs[activeTabIndex].history[index].cursor = cursorPath
    }

    /// The pane shows a folder: it becomes the current history entry. Back, Forward and Folder
    /// History move in the history; anything else adds the folder after the current one.
    func recordHistory() {
        defer { pendingHistoryIndex = nil }
        var tab = tabs[activeTabIndex]
        if let pending = pendingHistoryIndex, tab.history.indices.contains(pending),
           tab.history[pending].directory == model.directory {
            tab.historyIndex = pending
        } else if tab.history.indices.contains(tab.historyIndex), tab.history[tab.historyIndex].directory == model.directory {
            return
        } else {
            let kept = tab.history.isEmpty ? [] : Array(tab.history.prefix(tab.historyIndex + 1))
            tab.history = kept + [FolderHistoryEntry(directory: model.directory)]
            if tab.history.count > Self.historyLimit { tab.history.removeFirst(tab.history.count - Self.historyLimit) }
            tab.historyIndex = tab.history.count - 1
        }
        tabs[activeTabIndex] = tab
    }

    /// Back (-1) or Forward (1).
    func goInHistory(by offset: Int) {
        let target = tabs[activeTabIndex].historyIndex + offset
        guard tabs[activeTabIndex].history.indices.contains(target) else {
            return delegate?.pane(self, announceImmediately: offset < 0 ? "No earlier folder" : "No later folder") ?? ()
        }
        goToHistoryEntry(target)
    }

    func goToHistoryEntry(_ index: Int) {
        guard tabs[activeTabIndex].history.indices.contains(index) else { return }
        let entry = tabs[activeTabIndex].history[index]
        // An archive or a server closed since: the folder holding the outermost archive, or
        // the error when the server is gone (the pane stays).
        if (try? model.registry.provider(for: entry.directory.location)) == nil, var container = entry.directory.location.container {
            while let outer = container.location.container { container = outer }
            if let folder = container.parent { return model.load(folder, cursor: container) }
        }
        pendingHistoryIndex = index
        model.load(entry.directory, cursor: entry.cursor)
    }

    /// Folder History: the tab's folders, newest first, the current one checked.
    func showHistoryMenu() {
        let tab = tabs[activeTabIndex]
        guard tab.history.count > 1 else { return delegate?.pane(self, announceImmediately: "No other folders yet") ?? () }
        let menu = NSMenu(title: "Folder history")
        menu.autoenablesItems = false
        for (index, entry) in tab.history.enumerated().reversed() {
            let item = ClosureMenuItem(title: Self.historyTitle(entry.directory)) { [weak self] in
                self?.goToHistoryEntry(index)
            }
            if index == tab.historyIndex { item.state = .on }
            menu.addItem(item)
        }
        popUpMenuAtCursor(menu, positioning: menu.items.first { $0.state == .on })
    }

    /// "Downloads, /Users/erion/Downloads"; on servers the address ("Photos, sftp://alice@host/Photos").
    static func historyTitle(_ directory: VFSPath) -> String {
        let name = PathBar.segments(of: directory).last?.title ?? directory.displayName
        let full = directory.location == .local ? directory.path : directory.displayDescription
        return full == "/" || name == full ? full : "\(name), \(full)"
    }
}
