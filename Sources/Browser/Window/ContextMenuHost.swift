import AppKit

/// A view that opens its context menu from `rightMouseDown(with:)`. The window gives it the right
/// clicks and the control-clicks made over it and over everything inside it.
@MainActor
protocol ContextMenuHost: NSView {}

extension NSEvent {
    /// A press of the left button with Control held, which macOS treats as a right click.
    var isControlClick: Bool { type == .leftMouseDown && modifierFlags.contains(.control) }
}
