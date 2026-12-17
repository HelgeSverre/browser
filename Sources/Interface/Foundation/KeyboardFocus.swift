import AppKit

/// When a control takes keyboard focus.
public enum KeyboardFocus: Sendable, CaseIterable {
    /// Only with full keyboard access, like a system button, so a click never moves focus away from
    /// the content.
    case fullKeyboardAccess
    /// Always, like a control on a page, which Tab reaches whatever the system setting.
    case always

    /// Whether an enabled control with this rule takes focus now.
    @MainActor var isAvailable: Bool {
        self == .always || NSApplication.shared.isFullKeyboardAccessEnabled
    }
}
