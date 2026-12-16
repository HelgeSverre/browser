import Foundation

/// Anchor and focus are UTF-16 offsets into the rendered document text.
public struct TextSelection: Sendable, Equatable {
    public let anchor: Int
    public let focus: Int

    public init(anchor: Int, focus: Int) {
        self.anchor = anchor
        self.focus = focus
    }

    public var isCollapsed: Bool { anchor == focus }
}

/// A visible part of one selected run in viewport CSS pixels.
package struct TextSelectionFragment: Sendable {
    package let rect: CGRect
    package let node: ObjectIdentifier
    package let sourceNode: ObjectIdentifier
    package let range: NSRange
    package let container: ObjectIdentifier
    package let runIndex: Int
}
