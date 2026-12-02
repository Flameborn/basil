import SwiftUI

/// The visible label of a switch or stepper in a grouped Form, hidden from VoiceOver. The control
/// has the same text as its accessibility label, so VoiceOver stops once ("Folders on top, switch,
/// on") instead of reading the text and then the switch (as System Settings does).
struct ControlLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).accessibilityHidden(true)
    }
}
