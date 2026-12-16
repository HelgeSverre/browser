import Foundation

package struct SelectionPalette: Sendable, Equatable {
    package let foreground: SIMD4<Float>
    package let background: SIMD4<Float>

    package init(foreground: SIMD4<Float>, background: SIMD4<Float>) {
        self.foreground = foreground
        self.background = background
    }

    package static let fallback = Self(foreground: SIMD4(1, 1, 1, 1), background: SIMD4(0, 0.38, 0.78, 1))
}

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
