import AppKit
import SwiftUI

/// "Only files matching" in a SwiftUI sheet (Pack, Unpack): an AppKit combo box with the masks
/// used before (shared with Select Group and the F5 / F6 dialog), labelled for VoiceOver, with its
/// visible title hidden from VoiceOver so it is read once ("Only files matching, combo box").
struct MaskField: View {
    @Binding var text: String
    let history: [String]

    var body: some View {
        LabeledContent {
            MaskComboBox(text: $text, history: history)
                .frame(minWidth: 220)
        } label: {
            ControlLabel("Only files matching")
        }
    }
}

private struct MaskComboBox: NSViewRepresentable {
    @Binding var text: String
    let history: [String]

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSComboBox {
        let combo = NSComboBox(frame: .zero)
        combo.addItems(withObjectValues: history)
        combo.stringValue = text
        combo.completes = true
        combo.placeholderString = "All files"
        combo.setAccessibilityLabel("Only files matching")
        combo.delegate = context.coordinator
        return combo
    }

    func updateNSView(_ combo: NSComboBox, context: Context) {
        if combo.stringValue != text { combo.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSComboBoxDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let combo = notification.object as? NSComboBox else { return }
            text.wrappedValue = combo.stringValue
        }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let combo = notification.object as? NSComboBox, combo.indexOfSelectedItem >= 0,
                  let value = combo.objectValueOfSelectedItem as? String else { return }
            text.wrappedValue = value
        }
    }
}
