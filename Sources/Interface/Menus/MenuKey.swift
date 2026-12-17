import AppKit

/// What a key does in a menu.
public enum MenuKey: Hashable, Sendable {
    case up, down, left, right
    /// Return, Enter or Space.
    case choose
    case escape
    /// Typed text, which selects the item whose title starts with it.
    case text(String)

    /// The meaning of a key press, or nil for a key a menu has no use for.
    public init?(_ event: NSEvent) {
        switch event.keyCode {
        case 126: self = .up
        case 125: self = .down
        case 123: self = .left
        case 124: self = .right
        case 36, 76, 49: self = .choose
        case 53: self = .escape
        default:
            guard event.modifierFlags.isDisjoint(with: [.command, .control]),
                let text = event.characters, let first = text.unicodeScalars.first,
                // Control characters and the function keys' private code points are not text.
                first.value >= 0x20, first.value != 0x7F, !(0xF700...0xF8FF).contains(first.value)
            else { return nil }
            self = .text(text)
        }
    }
}
