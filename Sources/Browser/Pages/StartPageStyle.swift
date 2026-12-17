import AppKit
import Interface
import Profile
import Workspace

/// The start page's measures and colours, from the design. Each control resolves its look here from
/// its state and the theme, so a test reads the values the views apply.
enum StartPageStyle {
    static let searchRadius: CGFloat = 14
    static let searchPadding = Space.x16
    static let searchGap = Space.x12
    static let searchIconSide: CGFloat = 18
    static let searchTextSize: CGFloat = 15
    static let placeholder = "Search or enter address"
    static let keycap = "⌘L"
    static let keycapRadius = Radius.mini
    static let keycapPaddingX = Space.x6
    static let keycapPaddingY = Space.x2

    static let tilePadding = Space.x8
    static let tileGap = Space.x8
    static let tileRadius = Radius.card
    static let tileText = TextStyle.caption
    static let letterSide: CGFloat = 44
    static let letterRadius: CGFloat = 13
    static let letterSize: CGFloat = 18
    /// Padding, the letter, the gap and one line of title.
    static var tileHeight: CGFloat { 2 * tilePadding + letterSide + tileGap + ceil(tileText.lineHeight) }

    static let chipHeight = Height.segment
    static let chipPadding = Space.x10
    /// Space between a group's name and its count.
    static let chipGap = Space.x8
    static let chipRadius = Radius.control

    static let messageWidth: CGFloat = 340
    static let messageGap = Space.x12

    static let customizeHeight = Height.row
    static let customizePadding = Space.x10
    static let customizeGap = Space.x6
    static let customizeIconSide: CGFloat = 14
    static let customizeRadius = Radius.tab

    /// The look of a control with a fill, an ink and the focus glow.
    struct Appearance: Equatable {
        let fill: RGBA
        let ink: RGBA
        let glow: RGBA?
    }

    struct SearchAppearance: Equatable {
        let fill: RGBA
        let ring: RGBA
        let ink: RGBA
        let glow: RGBA?
    }

    static func page(_ theme: Theme) -> RGBA { theme.palette.page }
    static func dots(_ theme: Theme) -> RGBA { theme.palette.text3 }
    static func message(_ theme: Theme) -> RGBA { theme.palette.text2 }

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
    static func search(_ interaction: InteractionOverride, _ theme: Theme) -> SearchAppearance {
        let palette = theme.palette
        return SearchAppearance(
            fill: fill(interaction, rest: palette.tile, theme),
            ring: palette.border,
            ink: palette.text3,
            glow: glow(interaction, theme)
        )
    }

    /// A favorite: bare at rest, its title in the secondary text colour.
    static func favorite(_ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let palette = theme.palette
        return Appearance(
            fill: fill(interaction, rest: .clear, theme),
            ink: isActive(interaction) ? palette.text : palette.text2,
            glow: glow(interaction, theme)
        )
    }

    /// A favorite's letter: the host's hue with a white letter, as letter tiles are everywhere.
    static func letter(_ hue: Hue, _ theme: Theme) -> LetterTileAppearance {
        LetterTileStyle.resolve(hue, theme)
    }

    /// A tab group: the hue's tint behind its ink, as the strip draws the group's chip.
    static func chip(_ hue: Hue, _ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let pill = PillStyle.resolve(PillState(hue: hue, interaction: interaction), theme)
        return Appearance(fill: pill.fill, ink: pill.ink, glow: glow(interaction, theme))
    }

    /// The quiet Customize button in the corner.
    static func customize(_ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let palette = theme.palette
        return Appearance(
            fill: fill(interaction, rest: .clear, theme),
            ink: isActive(interaction) ? palette.text2 : palette.text3,
            glow: glow(interaction, theme)
        )
    }
}
