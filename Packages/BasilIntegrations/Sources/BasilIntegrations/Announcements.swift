import AppKit

/// A view that can speak a message by handing VoiceOver focus to an element holding it
/// (`Announcement.postImmediately`). The pane list does this; other views get an announcement.
@MainActor
public protocol ImmediateSpeechHost: AnyObject {
    /// Returns false when the message could not be spoken this way.
    func speakImmediately(_ message: String) -> Bool
}

/// VoiceOver announcements. Immediate feedback (sort and view changes, errors, answers to a key
/// press) interrupts other announcements; results that arrive on their own (a queue item
/// finished) wait until VoiceOver is done.
///
/// No announcement priority interrupts VoiceOver's own speech, such as its reading of the row the
/// cursor just moved to (checked with VoiceOver on 2026-11-29: high priority cuts off other
/// announcements, medium and low only cut off each other, none cut off a focused element being
/// read). A focus change does cut it off, so `postImmediately` speaks through one.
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

    /// Feedback that must cut off whatever VoiceOver is saying, also its reading of a row
    /// (Space: "Selected, 2 items"). With VoiceOver running and a host as the key window's first
    /// responder, the host speaks it through a focus change; otherwise it is a high-priority
    /// announcement. A reload that leaves the cursor on the same item keeps the message; not for
    /// messages followed by a cursor move or another folder: the row that then gets focus cuts
    /// the message off.
    public static func postImmediately(_ message: String) {
        guard !message.isEmpty else { return }
        if NSWorkspace.shared.isVoiceOverEnabled,
           let host = NSApp.keyWindow?.firstResponder as? ImmediateSpeechHost,
           host.speakImmediately(message) {
            return
        }
        post(message)
    }
}

/// The element `ImmediateSpeechHost`s give focus to: it reads its message and nothing else
/// (no role description, no position).
public final class SpokenMessageElement: NSAccessibilityElement {
    public let message: String

    public init(_ message: String, parent: Any) {
        self.message = message
        super.init()
        setAccessibilityParent(parent)
    }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .row }
    public override func accessibilityRoleDescription() -> String? { "" }
    public override func accessibilityLabel() -> String? { message }
}
