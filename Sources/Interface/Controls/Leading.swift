import AppKit

/// What an item shows before its title.
public enum Leading: Equatable {
    case none
    case icon(Icon)
    /// A tile with the first letter of the text, in a hue.
    case letter(String, Hue)
    case image(NSImage)
}
