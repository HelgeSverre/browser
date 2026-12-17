import AppKit
import Interface
import Profile

/// Sizes and colours of the settings page, from the kit's settings artboard.
enum SettingsPageStyle {
    /// Space around the navigation and the content.
    static let padding: CGFloat = 40
    /// The navigation keeps this width at every window size.
    static let navigationWidth: CGFloat = 200
    /// Space between the navigation and the content beside it.
    static let columnGap: CGFloat = 40
    /// Space between the navigation and the content under it.
    static let stackedGap = Space.x16
    /// The content stands beside the navigation while it has at least this much room, and under it
    /// otherwise.
    private static let contentMinWidth: CGFloat = 560
    static let contentMaxWidth: CGFloat = 720
    /// Space between the page title and the first section, and between sections.
    static let sectionGap: CGFloat = 28
    /// Space between a section's header and its card.
    static let headerGap = Space.x10
    /// Space under the navigation's heading.
    static let headingGap = Space.x12
    static let title = TextStyle.title
    static let heading = TextStyle.heading

    /// The narrowest page that shows the navigation and the content side by side.
    static var sideBySideWidth: CGFloat { 2 * padding + navigationWidth + columnGap + contentMinWidth }

    /// The page sits on the page colour in the dark scheme and on the tile colour in the light one.
    static func background(_ theme: Theme) -> RGBA {
        theme.scheme == .dark ? theme.palette.page : theme.palette.tile
    }
}
