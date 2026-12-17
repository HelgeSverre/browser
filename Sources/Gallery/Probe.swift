import AppKit
import Interface

/// A point on a board whose colour is known from the tokens.
struct Probe {
    let name: String
    let view: NSView
    /// Offset from the view's top left corner.
    let offset: NSPoint
    let expected: (Theme) -> RGBA
    /// Whether the view is a filled shape whose size can be measured against the backdrop.
    let measuresSize: Bool
}
