import AppKit
import Testing

@testable import Interface

@Suite("Start page styles")
struct StartPageStyleTests {
    @Test(arguments: Scheme.allCases)
    func bothSchemesResolveTheDesignsColours(scheme: Scheme) {
        let theme = Theme.resolve(scheme: scheme, accent: .blue)
        let dark = scheme == .dark
        let page = dark ? RGBA(0x111214) : RGBA(0xFFFFFF)
        let tile = dark ? RGBA(0x1C1D21) : RGBA(0xF3F4F6)
        let border = dark ? RGBA(0x34373E) : RGBA(0xCFD2D8)
        let text2 = dark ? RGBA(0xB1B5BD) : RGBA(0x4E5259)
        let text3 = dark ? RGBA(0x8E939D) : RGBA(0x5F636B)
        #expect(StartPageStyle.page(theme) == page)
        #expect(StartPageStyle.dots(theme) == text3)
        #expect(StartPageStyle.message(theme) == text2)
        #expect(
            StartPageStyle.search([], theme)
                == StartPageStyle.SearchAppearance(fill: tile, ring: border, ink: text3, glow: nil)
        )
        #expect(
            StartPageStyle.favorite([], theme)
                == StartPageStyle.Appearance(fill: .clear, ink: text2, glow: nil)
        )
        #expect(
            StartPageStyle.customize([], theme)
                == StartPageStyle.Appearance(fill: .clear, ink: text3, glow: nil)
        )
        // Letters are white on the light scheme's hues in both schemes, as the design's tiles are.
        let letters: [(Hue, UInt32)] = [
            (.blue, 0x2F5FD0), (.orange, 0xB4530A), (.green, 0x1F7A46), (.purple, 0x7445C7),
            (.pink, 0xB93A7A), (.teal, 0x0F7480),
        ]
        for (hue, fill) in letters {
            let letter = StartPageStyle.letter(hue, theme)
            #expect(letter.fill == RGBA(fill) && letter.ink == .white)
        }
        // A chip is its hue at alpha 2E behind the hue's ink.
        let chips: [(Hue, UInt32, UInt32)] =
            dark
            ? [(.blue, 0x8AB4FF, 0xA9C8FF), (.orange, 0xF2A65A, 0xF5BB80), (.green, 0x7DD3A0, 0x9BE0B8)]
            : [(.blue, 0x2F5FD0, 0x1B3A85), (.orange, 0xB4530A, 0x6E3104), (.green, 0x1F7A46, 0x0F4A29)]
        for (hue, solid, ink) in chips {
            let chip = StartPageStyle.chip(hue, [], theme)
            #expect(
                chip
                    == StartPageStyle.Appearance(
                        fill: RGBA(solid, alpha: Double(0x2E) / 255),
                        ink: RGBA(ink),
                        glow: nil
                    )
            )
        }
        // The pointer and the focus glow follow the theme, and the glow follows the accent.
        #expect(StartPageStyle.search(.hovered, theme).fill == theme.palette.hover)
        #expect(
            StartPageStyle.favorite(.hovered, theme)
                == StartPageStyle.Appearance(fill: theme.palette.hover, ink: theme.palette.text, glow: nil)
        )
        let orange = Theme.resolve(scheme: scheme, accent: .orange)
        #expect(StartPageStyle.search(.focused, orange).glow == orange.palette.glow)
        #expect(StartPageStyle.search(.focused, orange).glow != StartPageStyle.search(.focused, theme).glow)
    }
}
