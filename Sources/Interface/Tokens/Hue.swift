import AppKit

/// The six hues used for accents, grouping lines and letter tiles.
public enum Hue: CaseIterable, Sendable {
    case blue, orange, green, purple, pink, teal

    /// The hue's colours in a scheme. They never change with the accent.
    public func colors(in scheme: Scheme) -> HueColors {
        let solid: UInt32
        let ink: UInt32
        switch (scheme, self) {
        case (.dark, .blue): (solid, ink) = (0x8AB4FF, 0xA9C8FF)
        case (.dark, .orange): (solid, ink) = (0xF2A65A, 0xF5BB80)
        case (.dark, .green): (solid, ink) = (0x7DD3A0, 0x9BE0B8)
        // The design defines three inks. The other three use the same shift: a quarter of the way to white
        // in the dark scheme, and channels scaled to 0.6 in the light scheme.
        case (.dark, .purple): (solid, ink) = (0xB79CFF, 0xC9B5FF)
        case (.dark, .pink): (solid, ink) = (0xF28DB8, 0xF5AACA)
        case (.dark, .teal): (solid, ink) = (0x6FD0DA, 0x93DCE3)
        case (.light, .blue): (solid, ink) = (0x2F5FD0, 0x1B3A85)
        case (.light, .orange): (solid, ink) = (0xB4530A, 0x6E3104)
        case (.light, .green): (solid, ink) = (0x1F7A46, 0x0F4A29)
        case (.light, .purple): (solid, ink) = (0x7445C7, 0x462977)
        case (.light, .pink): (solid, ink) = (0xB93A7A, 0x6F2349)
        case (.light, .teal): (solid, ink) = (0x0F7480, 0x09464D)
        }
        return HueColors(solid: RGBA(solid), ink: RGBA(ink))
    }
}
