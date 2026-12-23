import AppKit
import BasilCore
import BasilOperations
import BasilVFS

/// Files > Create Link... (Option+Shift+F5), Total Commander's Create Symbolic Link: a symbolic or
/// hard link to the cursor item, at a path prefilled with the other pane's folder and its name.
extension MainWindowController {
    func createLink() {
        guard let window else { return }
        guard let item = activePane.cursorItem else { return announceImmediately("No items") }
        let directory = activePane.model.directory
        let other = otherPane.model.directory
        let base = other.location == .local ? other.path : other.displayDescription
        let initial = (base.hasSuffix("/") ? base : base + "/") + item.name
        Task {
            guard let answer = await askLinkOptions(in: window, item: item, initial: initial) else { return }
            settings.settings.linkHard = answer.hard
            if !answer.hard { settings.settings.linkRelative = answer.relative }
            guard var link = await resolveTarget(answer.path, relativeTo: directory) else { return }
            // An existing folder (not a link to one) gets the link inside it, under the item's name.
            if let existing = try? await providers.provider(for: link.location).item(at: link), existing.kind == .directory {
                link = link.appending(item.name)
            }
            guard let parent = link.parent, ensureWritable(parent, archives: false) else { return }
            if answer.hard, item.isDirectoryLike { return announceImmediately("Folders cannot have hard links") }
            var target = item.path
            var made = link
            if link.location != target.location {
                // A mounted share and a local folder: both are files on this Mac.
                guard let localLink = providers.localPath(of: link), let localTarget = providers.localPath(of: target) else {
                    return announceImmediately("A link must be in the same place as \(item.name)")
                }
                made = localLink
                target = localTarget
            }
            let kind: CreateLinkOperation.Kind = answer.hard ? .hard : .symbolic(relative: answer.relative)
            let queued = queue.add(CreateLinkOperation(link: made, target: target, kind: kind, registry: providers))
            queued.whenDone = { [weak self] state in
                guard let self, state == .finished else { return }
                for pane in [left, right] where pane.model.directory == parent {
                    pane.model.reload(cursor: pane === activePane ? pane.cursorPath : link)
                }
            }
        }
    }

    private struct LinkAnswer {
        let path: String
        let hard: Bool
        let relative: Bool
    }

    private func askLinkOptions(in window: NSWindow, item: FileItem, initial: String) async -> LinkAnswer? {
        let alert = NSAlert()
        alert.messageText = "Create link to \(item.name):"
        alert.informativeText = "Points to \(item.path.location == .local ? item.path.path : item.path.displayDescription)"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")

        let width: CGFloat = 420
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 60, width: width, height: 24)
        field.setAccessibilityLabel("Link name")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 28, width: width, height: 26), pullsDown: false)
        popup.addItems(withTitles: ["Symbolic link", "Hard link"])
        popup.selectItem(at: settings.settings.linkHard ? 1 : 0)
        popup.setAccessibilityLabel("Kind")
        let relative = NSButton(checkboxWithTitle: "Relative path", target: nil, action: nil)
        relative.frame = NSRect(x: 0, y: 0, width: width, height: 22)
        relative.state = settings.settings.linkRelative ? .on : .off

        // A hard link has no stored path.
        let handler = LinkSheetHandler(popup: popup, relative: relative)
        popup.target = handler
        popup.action = #selector(LinkSheetHandler.changed(_:))
        handler.changed(nil)

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 84))
        [field, popup, relative].forEach(accessory.addSubview)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = field

        let confirmed: Bool = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
            alert.window.makeFirstResponder(field)
        }
        _ = handler
        let path = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard confirmed, !path.isEmpty else { return nil }
        return LinkAnswer(path: path, hard: popup.indexOfSelectedItem == 1, relative: relative.state == .on)
    }
}

@MainActor
private final class LinkSheetHandler: NSObject {
    let popup: NSPopUpButton
    let relative: NSButton

    init(popup: NSPopUpButton, relative: NSButton) {
        self.popup = popup
        self.relative = relative
    }

    @objc func changed(_ sender: Any?) {
        relative.isEnabled = popup.indexOfSelectedItem == 0
    }
}
