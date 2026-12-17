import AppKit
import Interface
import Profile

/// Where the bar's items go, as pure functions of their widths.
enum BookmarksBarLayout {
    static let inset = Space.x10
    static let gap = Space.x2
    /// The widest an item may be; a longer title is cut off.
    static let maximumItemWidth: CGFloat = 200
    /// Room under the items of a bar that sits above the page.
    private static let topBarPadding = Space.x4

    /// How many of the leading items are shown. All of them when they fit in `available`; otherwise
    /// as many as fit beside the overflow button, which then holds the rest.
    static func visibleCount(widths: [CGFloat], available: CGFloat, overflowWidth: CGFloat) -> Int {
        let total = widths.reduce(0, +) + gap * CGFloat(max(0, widths.count - 1))
        if total <= available { return widths.count }
        let room = available - overflowWidth
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            // Every shown item is followed by a gap, the last one before the overflow button.
            used += width + gap
            if used > room { return index }
        }
        return widths.count
    }

    /// The top of the items in a bar of `height`. A bar above the page keeps its padding under the
    /// items; a bar under the page centres them below its rule.
    static func itemY(edge: BookmarksBar.Edge, height: CGFloat) -> CGFloat {
        switch edge {
        case .top: ((height - topBarPadding - Height.barItem) / 2).rounded()
        case .bottom:
            SeparatorStyle.thickness + ((height - SeparatorStyle.thickness - Height.barItem) / 2).rounded()
        }
    }
}
