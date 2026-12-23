import AppKit
import BasilIntegrations

/// The output window's text. It speaks a command's result like the pane list speaks its replies:
/// VoiceOver gets focus on an element holding the message, which cuts off whatever it was saying
/// (also its reading of the window that just opened). The next key gives focus back to the text.
final class OutputTextView: NSTextView, ImmediateSpeechHost {
    private var spokenMessage: SpokenMessageElement?

    func speakImmediately(_ message: String) -> Bool {
        guard window?.firstResponder === self else { return false }
        let element = SpokenMessageElement(message, parent: self)
        spokenMessage = element
        NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
        return true
    }

    override var accessibilityFocusedUIElement: Any? {
        nonisolated(unsafe) var focused: Any? = self
        MainActor.assumeIsolated { if let spokenMessage { focused = spokenMessage } }
        return focused
    }

    private func endMessage() {
        guard spokenMessage != nil else { return }
        spokenMessage = nil
        NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
    }

    override func keyDown(with event: NSEvent) {
        endMessage()
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        endMessage()
        super.mouseDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        spokenMessage = nil
        return super.resignFirstResponder()
    }
}
