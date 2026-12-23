import AppKit
import BasilCore
import BasilVFS

/// Total Commander's pane exchange commands, Mac keys: Swap Folders (TC Ctrl+U, Cmd+U), Swap Panes
/// with Tabs (TC Ctrl+Shift+U, no default key: Cmd+Shift+U is Go to Utilities), Same Folder
/// in Other Pane (TC Target = Source, Option+Return) and Open in Left / Right Pane (TC
/// Ctrl+Left / Ctrl+Right, Cmd+Option+Left / Right; Ctrl+arrows switch Spaces on the Mac).
extension MainWindowController {
    /// Swaps only the active tabs' folders and cursors (TC's Ctrl+U): each pane keeps its own view,
    /// sort order and view options, so one pane's view can be applied to the other's folder.
    /// A locked tab takes the other folder too. The keyboard stays on the same side.
    func swapFolders() {
        let (leftFolder, leftCursor) = (left.model.directory, left.cursorPath)
        let (rightFolder, rightCursor) = (right.model.directory, right.cursorPath)
        left.model.load(rightFolder, cursor: rightCursor)
        right.model.load(leftFolder, cursor: leftCursor)
        announce("Swapped folders")
    }

    /// Swaps everything the panes show: their tabs, folders, cursors, views and sort orders.
    /// The keyboard stays on the same side.
    func swapPanes() {
        left.saveActiveTab()
        right.saveActiveTab()
        let (leftTabs, leftIndex) = (left.tabs, left.activeTabIndex)
        left.replaceTabs(right.tabs, active: right.activeTabIndex)
        right.replaceTabs(leftTabs, active: leftIndex)
        announce("Swapped panes")
    }

    /// The other pane shows this pane's folder, with the cursor on the same item.
    func showSameFolderInOtherPane() {
        let pane = activePane
        otherPane.navigate(to: pane.model.directory, cursor: pane.cursorPath)
        announceImmediately("\(pane.model.directory.displayName), other pane")
    }

    /// The cursor folder (or, on a file, the current folder) in the left or right pane.
    func openInPane(_ side: PaneSide) {
        let pane = activePane
        let target = side == .left ? left : right
        if let item = pane.cursorItem, item.isDirectoryLike {
            target.navigate(to: item.path)
            if target !== pane { announceImmediately("\(item.name), \(side == .left ? "left" : "right") pane") }
        } else if target !== pane {
            target.navigate(to: pane.model.directory, cursor: pane.cursorPath)
            announceImmediately("\(pane.model.directory.displayName), \(side == .left ? "left" : "right") pane")
        }
    }
}

extension PaneViewController {
    /// Writes the live state into the active tab.
    func saveActiveTab() { tabsDirectoryChanged() }

    /// Shows another set of tabs (Swap Panes), without announcing the tab.
    func replaceTabs(_ new: [PaneTab], active: Int) {
        guard !new.isEmpty else { return }
        tabs = new
        activeTabIndex = min(max(active, 0), new.count - 1)
        switchToTab(activeTabIndex, saveCurrent: false, announce: false)
    }
}
