import AppKit
import BasilCore
import BasilOperations
import BasilVFS

/// The controls a receiving provider (a plugin's upload place) adds to the F5 / F6 dialog:
/// pop-ups and checkboxes under the target field, each with a visible title the control is
/// named after, and a sentence of help under it when the provider gives one.
@MainActor
final class TransferOptionControls {
    let options: [RemoteOption]
    let view: NSView
    private var controls: [String: NSControl] = [:]

    static let width: CGFloat = 420

    /// `field`, when given, goes at the top (the target folder), then `mask` ("Only files
    /// matching") with its visible title; the options follow.
    init(options: [RemoteOption], field: NSTextField?, mask: NSComboBox? = nil) {
        self.options = options
        let width = Self.width
        // Each row: view, width, height, space above. Texts are only as wide as they are (the
        // accessibility audit samples the whole frame for contrast).
        var rows: [(view: NSView, width: CGFloat, height: CGFloat, space: CGFloat)] = []
        if let field { rows.append((field, width, 24, 0)) }
        if let mask {
            // The combo box is named after it, so VoiceOver reads the title once.
            let label = NSTextField(labelWithString: "Only files matching:")
            label.textColor = Theme.text
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
            rows.append((label, min(width, ceil(label.fittingSize.width)), 17, rows.isEmpty ? 0 : 12))
            rows.append((mask, width, 26, 4))
        }
        for option in options {
            switch option.kind {
            case .choice(let choices, let initial):
                // The pop-up is named after it, so VoiceOver reads the title once, with the pop-up.
                let label = NSTextField(labelWithString: option.title + ":")
                label.textColor = Theme.text
                label.setAccessibilityElement(false)
                label.cell?.setAccessibilityElement(false)
                let popup = NSPopUpButton(frame: .zero, pullsDown: false)
                popup.addItems(withTitles: choices.map(\.title))
                popup.selectItem(at: choices.firstIndex { $0.value == initial } ?? 0)
                popup.setAccessibilityLabel(option.title)
                controls[option.key] = popup
                rows.append((label, min(width, ceil(label.fittingSize.width)), 17, rows.isEmpty ? 0 : 12))
                rows.append((popup, width, 26, 4))
            case .toggle(let on):
                let box = NSButton(checkboxWithTitle: option.title, target: nil, action: nil)
                box.state = on ? .on : .off
                controls[option.key] = box
                rows.append((box, min(width, ceil(box.fittingSize.width)), 22, rows.isEmpty ? 0 : 10))
            }
            if let help = option.help, !help.isEmpty {
                let text = NSTextField(wrappingLabelWithString: help)
                text.textColor = Theme.text
                text.font = .systemFont(ofSize: NSFont.systemFontSize)
                text.preferredMaxLayoutWidth = width
                let size = text.sizeThatFits(NSSize(width: width, height: 1000))
                rows.append((text, min(width, ceil(size.width)), ceil(size.height), 3))
            }
        }
        let total = rows.reduce(0) { $0 + $1.height + $1.space }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: total))
        var y = total
        for row in rows {
            y -= row.space + row.height
            row.view.frame = NSRect(x: 0, y: y, width: row.width, height: row.height)
            container.addSubview(row.view)
        }
        view = container
    }

    /// The value chosen in each control, by option key.
    var choices: [String: String] {
        var result: [String: String] = [:]
        for option in options {
            switch (option.kind, controls[option.key]) {
            case (.choice(let choices, _), let popup as NSPopUpButton):
                let index = popup.indexOfSelectedItem
                if choices.indices.contains(index) { result[option.key] = choices[index].value }
            case (.toggle, let box as NSButton):
                result[option.key] = box.state == .on ? "true" : "false"
            default:
                break
            }
        }
        return result
    }
}

/// The controls a place adds to the F5 / F6 dialog, with the place's name.
struct TransferChoices {
    var place = ""
    var options: [RemoteOption] = []
}

extension MainWindowController {
    /// The controls the provider of `folder` adds to copies into it (none for ordinary places).
    func transferOptions(into folder: VFSPath, mode: TransferMode) async -> TransferChoices {
        guard let receiver = try? providers.provider(for: folder.location) as? any ReceivingProvider,
              receiver.receives(into: folder) else { return TransferChoices() }
        do {
            return TransferChoices(place: receiver.receiverTitle,
                                   options: try await receiver.transferOptions(into: folder, mode: mode))
        } catch {
            activePane.report(error.localizedDescription)
            return TransferChoices()
        }
    }

    /// What the F5 / F6 dialog returns.
    struct TransferAnswer {
        var text: String
        /// "Only files matching" as typed (empty: every file).
        var mask: String
        var choices: [String: String]
    }

    /// An "Only files matching" combo box: empty (every file), with the shared mask history.
    func makeMaskComboBox(_ text: String = "") -> NSComboBox {
        let combo = NSComboBox(frame: .zero)
        combo.addItems(withObjectValues: maskHistory)
        combo.stringValue = text
        combo.completes = true
        combo.placeholderString = "All files"
        combo.setAccessibilityLabel("Only files matching")
        combo.toolTip = "Patterns such as *.txt;*.md, exclusions after |. Empty for all files."
        return combo
    }

    /// The F5 / F6 dialog: the target field (empty means the active pane's folder), "Only files
    /// matching", plus the controls of the place it starts at. `notice` says why the dialog came
    /// back. Returns what was typed and chosen, or nil when cancelled.
    func askTransferTarget(in window: NSWindow, message: String, initial: String, mask: String = "", notice: String? = nil,
                           confirm: String, choices wanted: TransferChoices) async -> TransferAnswer? {
        let options = wanted.options
        let alert = NSAlert()
        alert.messageText = message
        var info: [String] = []
        if let notice { info.append(notice) }
        if !options.isEmpty { info.append("Choices for \(wanted.place):") }
        alert.informativeText = info.joined(separator: "\n\n")
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: initial)
        field.setAccessibilityLabel("Target folder")
        field.placeholderString = "This pane's folder"
        let combo = makeMaskComboBox(mask)
        let controls = TransferOptionControls(options: options, field: field, mask: combo)
        alert.accessoryView = controls.view
        alert.window.initialFirstResponder = field
        let confirmed: Bool = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
            alert.window.makeFirstResponder(field)
        }
        guard confirmed else { return nil }
        return TransferAnswer(text: field.stringValue, mask: combo.stringValue.trimmingCharacters(in: .whitespaces),
                              choices: controls.choices)
    }

    /// Asks only for the controls, when the target typed is another place than the one the
    /// dialog showed controls for. Nil when cancelled.
    func askTransferOptions(in window: NSWindow, message: String, confirm: String,
                            choices wanted: TransferChoices) async -> [String: String]? {
        let options = wanted.options
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "Choices for \(wanted.place):"
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        let controls = TransferOptionControls(options: options, field: nil)
        alert.accessoryView = controls.view
        let first = controls.view.subviews.first { $0 is NSPopUpButton || $0 is NSButton }
        alert.window.initialFirstResponder = first
        let confirmed: Bool = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
            if let first { alert.window.makeFirstResponder(first) }
        }
        return confirmed ? controls.choices : nil
    }
}
