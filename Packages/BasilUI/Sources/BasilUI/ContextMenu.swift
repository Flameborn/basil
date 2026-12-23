import AppKit
import BasilCore
import BasilVFS

/// The pane context menu, like Total Commander's file context menu: right click, VO+Shift+M or
/// Shift+F10 on the cursor item. It is built from the command registry (`MenuLayout.contextMenu`),
/// so plugins add items the same way, and it leaves out commands that do not fit the items
/// (`Command.isApplicable`): Unpack only for archives, Copy Link only where the provider makes links.
/// Also the clipboard commands (Copy Link, Copy Path, Copy Name), which are in the Commands menu too.
@MainActor
enum ContextMenuCommands {
    static func register(in registry: CommandRegistry, window: MainWindowController) {
        typealias C = CommandRegistry.Command
        weak let w = window
        let commands = [
            C(id: "pane.contextMenu", title: "Show Context Menu", defaultKeys: [KeyChord(.function(10), .shift)]) { _ in
                w?.activePane.paneTable.showContextMenuAtCursor()
            },
            C(id: "file.copyLink", title: "Copy Link",
              defaultKeys: [KeyChord(.character("c"), [.command, .option, .shift])], isApplicable: { _ in w?.canCopyLinks ?? false }) { _ in
                w?.copyLinks()
            },
            C(id: "file.copyPath", title: "Copy Path",
              defaultKeys: [KeyChord(.character("c"), [.command, .option])], isApplicable: { _ in w?.hasTargets ?? false }) { _ in
                w?.copyToClipboard(\.clipboardPath, what: "Path")
            },
            C(id: "file.copyName", title: "Copy Name",
              defaultKeys: [KeyChord(.character("c"), .command)], isApplicable: { _ in w?.hasTargets ?? false }) { _ in
                w?.copyToClipboard(\.name, what: "Name")
            },
        ]
        commands.forEach(registry.register)
        for (id, check) in applicability(for: window) { registry.setApplicability(of: id, check) }
    }

    /// The built-in items, in the order of TC's (Explorer's) context menu.
    static func registerLayout(in layout: MenuLayout) {
        func c(_ ids: CommandID...) -> [MenuNode] { ids.map(MenuNode.command) }
        layout.addToContextMenu(
            c("pane.open", "pane.showPackageContents", "file.view", "file.edit") + [.separator]
            + c("file.unpack", "file.testArchive", "file.pack") + [.separator]
            + c("file.copy", "file.duplicate", "file.move", "file.copyLink", "file.copyPath", "file.copyName") + [.separator]
            + c("file.rename", "file.delete", "file.deletePermanently") + [.separator]
            + c("file.mkdir", "file.newFile", "tools.terminal") + [.separator]
            + c("file.calculateSize", "file.info"))
    }

    /// Which built-in commands fit the current items. Commands not listed always fit.
    private static func applicability(for window: MainWindowController) -> [CommandID: @MainActor (any WorkspaceContext) -> Bool] {
        weak let w = window
        let hasTargets: @MainActor (any WorkspaceContext) -> Bool = { _ in w?.hasTargets ?? false }
        return [
            "pane.open": { _ in w?.canOpenCursor ?? false },
            "file.view": { _ in w?.cursorIsFile ?? false },
            "file.edit": { _ in w?.canEditCursor ?? false },
            "file.unpack": { _ in w?.targetsIncludeArchive ?? false },
            "file.testArchive": { _ in w?.targetsIncludeArchive ?? false },
            "file.pack": hasTargets,
            "file.copy": hasTargets,
            "file.duplicate": hasTargets,
            "file.move": hasTargets,
            "file.rename": hasTargets,
            "file.delete": hasTargets,
            "file.deletePermanently": hasTargets,
            "file.info": hasTargets,
            "file.calculateSize": { _ in w?.targetItems.contains(where: \.isDirectoryLike) ?? false },
            "tools.terminal": { _ in w.map { $0.providers.localPath(of: $0.activePane.model.directory) != nil } ?? false },
        ]
    }
}

extension NSEvent {
    /// A key event posted by another process (CGEventPost or System Events), not typed on a
    /// keyboard: hardware events carry process ID 0.
    var isPostedByAnotherApp: Bool {
        guard let pid = cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) else { return false }
        return pid != 0 && pid != Int64(ProcessInfo.processInfo.processIdentifier)
    }
}

extension FileItem {
    /// The path as people write it: "/Users/erion/a.txt", "/Users/erion/a.zip/docs/b.txt" inside an
    /// archive (like TC), "dropbox://erion@example.com/Photos" on a server.
    var clipboardPath: String { path.clipboardPath }
}

extension VFSPath {
    var clipboardPath: String {
        if let container = location.container {
            return isRoot ? container.clipboardPath : container.clipboardPath + path
        }
        return location == .local ? path : displayDescription
    }
}

extension MainWindowController {
    var hasTargets: Bool { !targetItems.isEmpty }

    var cursorIsFile: Bool {
        guard let item = activePane.cursorItem else { return false }
        return !item.isDirectoryLike
    }

    /// Enter does something: a folder, an archive, or a local file (opened with its app).
    var canOpenCursor: Bool {
        guard let item = activePane.cursorItem else { return false }
        return item.isDirectoryLike || providers.isContainer(item) || providers.localPath(of: item.path) != nil
    }

    /// F4 works on local files, files on mounted shares and files in archives (servers not yet).
    var canEditCursor: Bool {
        guard cursorIsFile, let item = activePane.cursorItem else { return false }
        return providers.localPath(of: item.path) != nil || item.path.location.container != nil
    }

    var targetsIncludeArchive: Bool {
        targetItems.contains { !$0.isDirectoryLike && providers.isContainer($0) }
    }

    private var linkProvider: (any SharedLinkProvider)? {
        (try? providers.provider(for: activePane.model.directory.location) as? any SharedLinkProvider)
            .flatMap { $0.canShareLinks ? $0 : nil }
    }

    var canCopyLinks: Bool { hasTargets && linkProvider != nil }

    /// Copy Path / Copy Name: the selected items (or the cursor item), one per line, like TC.
    func copyToClipboard(_ text: (FileItem) -> String, what: String) {
        let items = targetItems
        guard !items.isEmpty else { return announceImmediately("No items") }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(items.map(text).joined(separator: "\n"), forType: .string)
        announceImmediately(items.count == 1 ? "\(what) copied" : "\(items.count) \(what.lowercased())s copied")
    }

    /// The selected items (or the cursor item) as files on the clipboard, like Finder's Copy, for
    /// another app that posted Cmd+C to get the selection. Silent: that app is showing its own UI.
    /// False when no item has a local file (servers, archives), so the bound command runs instead.
    func copyFilesForAnotherApp() -> Bool {
        let urls = targetItems.compactMap { item in
            providers.localPath(of: item.path).map { NSURL(fileURLWithPath: $0.path) }
        }
        guard !urls.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects(urls)
    }

    /// Copy Link: the provider's shared link of each selected item (or the cursor item), one per
    /// line. Dropbox makes a link where there is none yet.
    func copyLinks() {
        let items = targetItems
        guard !items.isEmpty else { return announceImmediately("No items") }
        guard let provider = linkProvider else {
            return activePane.report("Links can only be made for files on a service that shares them, such as Dropbox, Nextcloud or S3")
        }
        let pane = activePane
        Task {
            // Links that expire (S3): ask how long they should work, remembering the choice.
            var lifetime: LinkLifetime?
            let lifetimes = provider.linkLifetimes
            if !lifetimes.isEmpty {
                guard let window = window,
                      let chosen = await askLinkLifetime(lifetimes, count: items.count, in: window) else { return }
                lifetime = chosen
            }
            let slow = Task { [weak self] in
                try await Task.sleep(for: .seconds(1))
                self?.announceImmediately("Getting the link")
            }
            defer { slow.cancel() }
            var links: [String] = []
            for item in items {
                do {
                    // Items sharing one link (files of one upload) give it once.
                    let link = try await provider.sharedLink(for: item.path, lifetime: lifetime).absoluteString
                    if !links.contains(link) { links.append(link) }
                } catch {
                    slow.cancel()
                    return pane.report(PaneViewController.describe(error))
                }
            }
            slow.cancel()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
            announceImmediately(links.count == 1 ? "Link copied" : "\(links.count) links copied")
        }
    }

    /// "How long should the link work?" with the provider's lifetimes; nil when cancelled.
    private func askLinkLifetime(_ lifetimes: [LinkLifetime], count: Int, in window: NSWindow) async -> LinkLifetime? {
        let alert = NSAlert()
        alert.messageText = count == 1 ? "How long should the link work?" : "How long should the \(count) links work?"
        alert.informativeText = "Anyone with the link can download the file until it expires."
        alert.addButton(withTitle: "Copy Link")
        alert.addButton(withTitle: "Cancel")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26), pullsDown: false)
        popup.addItems(withTitles: lifetimes.map(\.title))
        let remembered = settings.settings.linkLifetimeSeconds
        popup.selectItem(at: lifetimes.firstIndex { $0.seconds == remembered } ?? min(1, lifetimes.count - 1))
        popup.setAccessibilityLabel("Link works for")
        alert.accessoryView = popup
        alert.window.initialFirstResponder = popup
        let confirmed: Bool = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
            alert.window.makeFirstResponder(popup)
        }
        guard confirmed else { return nil }
        let chosen = lifetimes[popup.indexOfSelectedItem]
        settings.settings.linkLifetimeSeconds = chosen.seconds
        return chosen
    }

    /// The context menu for `pane`, which becomes the active pane.
    func contextMenu(for pane: PaneViewController) -> NSMenu? {
        if pane.side != activeSide { setActive(pane.side) }
        return menuBuilder?.contextMenu()
    }
}
