/// Why a `PopoverPanel` closed.
public enum PopoverDismissal: Sendable, Hashable, CaseIterable {
    /// The user pressed Escape in the panel.
    case escape
    /// A pointer button went down outside the panel and the panels opened from it.
    case outsidePress
    /// Another window took keyboard focus: of an interactive panel its own, of a passive one its parent's.
    case lostKey
    /// The window the panel was opened from moved, was resized or closed, or the panel it was opened
    /// from closed.
    case parentChanged
    /// The owner called `dismiss()`.
    case programmatic
}
