import Foundation
import Profile

/// Where each part of the window goes, as a pure function of the window size and the measured
/// title bar. Rectangles have their origin at the top left of the window.
struct ChromeLayout: Equatable {
    typealias Position = Settings.BookmarksPosition

    static let toolbarHeight: CGFloat = 44
    static let topBarHeight: CGFloat = 32
    static let bottomBarHeight: CGFloat = 34
    static let panelWidth: CGFloat = 236
    /// The narrowest and widest the bookmarks panel may be set.
    private static let panelWidthRange: ClosedRange<CGFloat> = 180...480
    private static let separatorHeight: CGFloat = 1
    /// Space after the strip, and before it when the window has no traffic lights.
    static let edgeInset: CGFloat = 10

    var strip: CGRect
    var toolbar: CGRect
    var findBar: CGRect?
    /// The bookmarks bar under the toolbar, for position `.top`.
    var topBar: CGRect?
    /// The bookmarks bar under the page, for position `.bottom`. Its top rule is inside it.
    var bottomBar: CGRect?
    /// The bookmarks panel beside the page, for position `.side`. Its trailing rule is inside it.
    var sidePanel: CGRect?
    /// The rule between the bars and everything below them.
    var separator: CGRect
    var page: CGRect

    /// The position the window shows for the one the profile asks for. Every position has a place.
    static func supported(_ position: Position) -> Position { position }

    /// The panel's width for the one the profile stores, kept inside `panelWidthRange`.
    static func panelWidth(for stored: Double) -> CGFloat {
        guard stored.isFinite else { return panelWidth }
        return min(max(CGFloat(stored), panelWidthRange.lowerBound), panelWidthRange.upperBound)
    }

    /// - Parameters:
    ///   - stripHeight: The measured title-bar height; the strip fills it.
    ///   - leadingInset: Where the strip may start, measured past the traffic lights.
    ///   - fullScreen: A full-screen window has no traffic lights, so the strip starts at the edge inset.
    static func frames(
        size: CGSize,
        stripHeight: CGFloat,
        leadingInset: CGFloat,
        position: Position,
        panelWidth: CGFloat = ChromeLayout.panelWidth,
        fullScreen: Bool,
        showsFindBar: Bool = false
    ) -> ChromeLayout {
        let leading = fullScreen ? edgeInset : leadingInset
        let strip = CGRect(
            x: leading,
            y: 0,
            width: max(0, size.width - leading - edgeInset),
            height: stripHeight
        )
        let toolbar = CGRect(x: 0, y: strip.maxY, width: size.width, height: toolbarHeight)
        let findBar = showsFindBar ? toolbar.offsetBy(dx: 0, dy: toolbarHeight) : nil
        var top = findBar?.maxY ?? toolbar.maxY
        var topBar: CGRect?
        if position == .top {
            topBar = CGRect(x: 0, y: top, width: size.width, height: topBarHeight)
            top += topBarHeight
        }
        let separator = CGRect(x: 0, y: top, width: size.width, height: separatorHeight)
        top += separatorHeight
        var bottom = size.height
        var bottomBar: CGRect?
        if position == .bottom {
            bottom -= bottomBarHeight
            bottomBar = CGRect(x: 0, y: bottom, width: size.width, height: bottomBarHeight)
        }
        let height = max(0, bottom - top)
        var left: CGFloat = 0
        var sidePanel: CGRect?
        if position == .side {
            left = min(panelWidth, size.width / 2)
            sidePanel = CGRect(x: 0, y: top, width: left, height: height)
        }
        return ChromeLayout(
            strip: strip,
            toolbar: toolbar,
            findBar: findBar,
            topBar: topBar,
            bottomBar: bottomBar,
            sidePanel: sidePanel,
            separator: separator,
            page: CGRect(x: left, y: top, width: max(0, size.width - left), height: height)
        )
    }
}
