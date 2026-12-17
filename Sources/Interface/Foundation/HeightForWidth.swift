import AppKit

/// A view whose height depends on the width it is given, such as one that wraps text.
@MainActor
public protocol HeightForWidth {
    /// The height the view needs at a width.
    func height(forWidth width: CGFloat) -> CGFloat
}
