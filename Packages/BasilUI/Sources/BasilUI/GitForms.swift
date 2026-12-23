import AppKit
import BasilGit
import BasilOperations

/// The controls of a Git sheet, one under the other: labelled text fields and checkboxes.
/// Every control carries its visible label as its accessibility name.
final class GitForm: NSView {
    private static let labelWidth: CGFloat = 110
    private static let width: CGFloat = 430
    private(set) var firstField: NSTextField?
    private var nextY: CGFloat = 0

    override var isFlipped: Bool { true }

    init() { super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 0)) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @discardableResult
    func addField(_ label: String, value: String = "", placeholder: String = "") -> NSTextField {
        let text = NSTextField(labelWithString: label + ":")
        // The field carries the same name.
        text.setAccessibilityElement(false)
        text.frame = NSRect(x: 0, y: nextY + 3, width: Self.labelWidth - 6, height: 18)
        let field = NSTextField(string: value)
        field.placeholderString = placeholder
        field.setAccessibilityLabel(label)
        add(text)
        addRow(field, x: Self.labelWidth, height: 24)
        if firstField == nil { firstField = field }
        return field
    }

    @discardableResult
    func addCheckbox(_ title: String, on: Bool) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.state = on ? .on : .off
        addRow(box, x: Self.labelWidth, height: 22)
        return box
    }

    private func add(_ view: NSView) { addSubview(view) }

    private func addRow(_ view: NSView, x: CGFloat, height: CGFloat) {
        view.frame = NSRect(x: x, y: nextY, width: Self.width - x, height: height)
        addSubview(view)
        nextY += height + 8
        setFrameSize(NSSize(width: Self.width, height: nextY - 8))
    }
}

extension NSTextField {
    var trimmed: String { stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension MainWindowController {
    /// Shows a Git sheet until `check` has no complaint or the user cancels; a complaint is shown
    /// and spoken and what was typed stays. False: cancelled.
    func askGitForm(_ form: GitForm, in window: NSWindow, message: String, info: String = "", confirm: String,
                    check: () async -> String?) async -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = form
        alert.window.initialFirstResponder = form.firstField
        while true {
            let confirmed: Bool = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
                alert.window.makeFirstResponder(form.firstField)
            }
            guard confirmed else { return false }
            guard let problem = await check() else { return true }
            alert.informativeText = problem
            announce(problem)
        }
    }

    /// A question with one action and Cancel.
    func confirmGit(_ message: String, info: String = "", action: String, warning: Bool = false, in window: NSWindow) async -> Bool {
        let alert = NSAlert()
        if warning { alert.alertStyle = .warning }
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return await present(alert, in: window) == 0
    }

    /// The name of a new branch and whether to switch to it.
    func askNewBranch(from place: String, root: String, git: GitService, in window: NSWindow) async -> (name: String, switches: Bool)? {
        let form = GitForm()
        let field = form.addField("Branch name")
        let box = form.addCheckbox("Switch to the new branch", on: true)
        let confirmed = await askGitForm(form, in: window, message: "New branch from \(place)", confirm: "Create") {
            if field.trimmed.isEmpty { return "Type a name for the branch." }
            return await git.isValidBranchName(field.trimmed, root: root) ? nil : "\(field.trimmed) is not a valid branch name."
        }
        return confirmed ? (field.trimmed, box.state == .on) : nil
    }

    /// Queues a Git operation that changes the working tree; panes and Git windows reread after it.
    @discardableResult
    func queueGit(_ operation: any QueueOperation) -> QueueItem {
        let item = queue.add(operation)
        item.whenDone = { [weak self] _ in self?.gitStateChanged() }
        return item
    }
}
