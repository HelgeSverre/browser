import AppKit

/// The start page's measures and colours, from the design. Each control resolves its look here from
/// its state and the theme, so a test reads the values the views apply.
public enum StartPageStyle {
    public static let searchHeight: CGFloat = 48
    public static let searchRadius: CGFloat = 14
    public static let searchPadding = Space.x16
    public static let searchGap = Space.x12
    public static let searchIconSide: CGFloat = 18
    public static let searchTextSize: CGFloat = 15
    public static let placeholder = "Search or enter address"
    public static let keycap = "⌘L"
    public static let keycapRadius = Radius.mini
    public static let keycapPaddingX = Space.x6
    public static let keycapPaddingY = Space.x2

    /// Favorites per row, and the space between them across and down.
    public static let favoriteColumns = 8
    public static let favoriteGap = Space.x8
    public static let tilePadding = Space.x8
    public static let tileGap = Space.x8
    public static let tileRadius = Radius.card
    public static let tileText = TextStyle.caption
    public static let letterSide: CGFloat = 44
    public static let letterRadius: CGFloat = 13
    public static let letterSize: CGFloat = 18

    /// The width of a favorite in a row of `favoriteColumns` that is `width` wide.
    public static func favoriteWidth(inRow width: CGFloat) -> CGFloat {
        ((width - CGFloat(favoriteColumns - 1) * favoriteGap) / CGFloat(favoriteColumns)).rounded(.down)
    }

    /// Padding, the letter, the gap and one line of title.
    public static var tileHeight: CGFloat {
        2 * tilePadding + letterSide + tileGap + ceil(tileText.lineHeight)
    }

    public static let chipHeight = Height.segment
    public static let chipPadding = Space.x10
    /// Space between a group's name and its count.
    public static let chipGap = Space.x8
    public static let chipRadius = Radius.control

    public static let messageWidth: CGFloat = 340
    public static let messageGap = Space.x12

    public static let customizeHeight = Height.row
    public static let customizePadding = Space.x10
    public static let customizeGap = Space.x6
    public static let customizeIconSide: CGFloat = 14
    public static let customizeRadius = Radius.tab

    /// The look of a control with a fill, an ink and the focus glow.
    public struct Appearance: Equatable {
        public let fill: RGBA
        public let ink: RGBA
        public let glow: RGBA?
    }

    public struct SearchAppearance: Equatable {
        public let fill: RGBA
        public let ring: RGBA
        public let ink: RGBA
        public let glow: RGBA?
    }

    public static func page(_ theme: Theme) -> RGBA { theme.palette.page }
    public static func dots(_ theme: Theme) -> RGBA { theme.palette.text3 }
    public static func message(_ theme: Theme) -> RGBA { theme.palette.text2 }

    private static func glow(_ interaction: InteractionOverride, _ theme: Theme) -> RGBA? {
        interaction.contains(.focused) ? theme.palette.glow : nil
    }

    /// A fill that appears under the pointer, over `rest` otherwise.
    private static func fill(_ interaction: InteractionOverride, rest: RGBA, _ theme: Theme) -> RGBA {
        let palette = theme.palette
        if interaction.contains(.pressed) {
            return palette.hover.mixed(with: palette.text, amount: ButtonStyle.hoverShift)
        }
        return interaction.contains(.hovered) ? palette.hover : rest
    }

    private static func isActive(_ interaction: InteractionOverride) -> Bool {
        !interaction.isDisjoint(with: [.hovered, .pressed])
    }

    /// The field that hands the keyboard to the address field: the tile fill inside a border ring.
    public static func search(_ interaction: InteractionOverride, _ theme: Theme) -> SearchAppearance {
        let palette = theme.palette
        return SearchAppearance(
            fill: fill(interaction, rest: palette.tile, theme),
            ring: palette.border,
            ink: palette.text3,
            glow: glow(interaction, theme)
        )
    }

    /// A favorite: bare at rest, its title in the secondary text colour.
    public static func favorite(_ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let palette = theme.palette
        return Appearance(
            fill: fill(interaction, rest: .clear, theme),
            ink: isActive(interaction) ? palette.text : palette.text2,
            glow: glow(interaction, theme)
        )
    }

    /// A favorite's letter: the host's hue with a white letter, as letter tiles are everywhere.
    public static func letter(_ hue: Hue, _ theme: Theme) -> LetterTileAppearance {
        LetterTileStyle.resolve(hue, theme)
    }

    /// A tab group: the hue's tint behind its ink, as the strip draws the group's chip.
    public static func chip(_ hue: Hue, _ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let pill = PillStyle.resolve(PillState(hue: hue, interaction: interaction), theme)
        return Appearance(fill: pill.fill, ink: pill.ink, glow: glow(interaction, theme))
    }

    /// The quiet Customize button in the corner.
    public static func customize(_ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let palette = theme.palette
        return Appearance(
            fill: fill(interaction, rest: .clear, theme),
            ink: isActive(interaction) ? palette.text2 : palette.text3,
            glow: glow(interaction, theme)
        )
    }
}
