import AppKit

extension NSView {
    /// Speak a change while keyboard focus stays with the current control.
    package func announceForAccessibility(_ text: String, priority: NSAccessibilityPriorityLevel = .medium) {
        guard !text.isEmpty, window?.isVisible == true else { return }
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: priority.rawValue]
        )
    }
}
