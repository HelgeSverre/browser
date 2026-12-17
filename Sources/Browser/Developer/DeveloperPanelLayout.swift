import AppKit
import Interface
import Profile

/// Where the page and the developer panel go inside the room the window's chrome leaves for the
/// page, as a pure function of that room. Rectangles have their origin at its top left.
///
/// The panel takes its room from the page alone. It sits under the page or at its trailing side,
/// so it is always inside the bookmarks: above a bookmarks bar at the bottom, and with the page
/// between it and a bookmarks panel at the leading side.
struct DeveloperPanelLayout: Equatable {
    typealias Dock = Settings.DeveloperPanelDock

    static let defaultHeight: CGFloat = 400
    private static let defaultWidth: CGFloat = 480
    /// The least the panel may be set to.
    static let minimumHeight: CGFloat = 140
    private static let minimumWidth: CGFloat = 320
    /// What the page keeps while the panel is dragged larger.
    static let minimumPage = CGSize(width: 240, height: 120)

    var page: CGRect
    var panel: CGRect?

    private static func defaultSize(_ dock: Dock) -> CGFloat {
        dock == .bottom ? defaultHeight : defaultWidth
    }
    static func minimumSize(_ dock: Dock) -> CGFloat { dock == .bottom ? minimumHeight : minimumWidth }

    /// The panel's height or width for the one the profile stores: its default for a value that is
    /// no size, and never under its minimum.
    static func size(for stored: Double, dock: Dock) -> CGFloat {
        guard stored.isFinite else { return defaultSize(dock) }
        return max(CGFloat(stored), minimumSize(dock))
    }

    /// The size the panel is shown at in a room `extent` long on the panel's axis: what is asked
    /// for, less when the page would fall under its minimum, and never under the panel's own
    /// minimum or over the room there is.
    static func fitted(_ size: CGFloat, dock: Dock, extent: CGFloat) -> CGFloat {
        let keep = dock == .bottom ? minimumPage.height : minimumPage.width
        let most = max(minimumSize(dock), extent - keep)
        return min(max(minimumSize(dock), min(size, most)), max(0, extent))
    }

    /// - Parameter dock: Nil while the panel is closed; the page then takes everything.
    static func frames(in bounds: CGSize, dock: Dock?, size: CGFloat) -> DeveloperPanelLayout {
        let all = CGRect(origin: .zero, size: bounds)
        switch dock {
        case nil:
            return DeveloperPanelLayout(page: all, panel: nil)
        case .bottom:
            let height = fitted(size, dock: .bottom, extent: bounds.height)
            return DeveloperPanelLayout(
                page: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - height),
                panel: CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
            )
        case .side:
            let width = fitted(size, dock: .side, extent: bounds.width)
            return DeveloperPanelLayout(
                page: CGRect(x: 0, y: 0, width: bounds.width - width, height: bounds.height),
                panel: CGRect(x: bounds.width - width, y: 0, width: width, height: bounds.height)
            )
        }
    }
}
