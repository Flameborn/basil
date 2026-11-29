import AppKit

/// VoiceOver announcements. Immediate feedback (Space "Selected", sort and view changes, errors,
/// answers to a key press) interrupts what VoiceOver is reading; results that arrive on their
/// own (a queue item finished) wait until it is done.
@MainActor
public enum Announcement {
    /// Posted on the key window when there is one (an announcement on the app object, which
    /// Basil used before, was queued behind VoiceOver's current speech; Chromium also posts on
    /// the active window), else on the app, so it is heard whichever Basil window is in front.
    public static func post(_ message: String, interrupting: Bool = true) {
        guard !message.isEmpty else { return }
        let element: Any = NSApp.keyWindow ?? NSApp as Any
        NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: (interrupting ? NSAccessibilityPriorityLevel.high : .medium).rawValue,
        ])
    }
}
