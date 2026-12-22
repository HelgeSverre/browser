import Testing

@testable import Interface

/// Every combination of pointer and focus state a style can be asked for.
let interactions: [InteractionOverride] = [
    [], .hovered, .pressed, .focused, [.hovered, .focused], [.hovered, .pressed], .disabled,
    [.disabled, .hovered, .focused],
]

@Suite("Styles resolve every state")
struct StyleTests {
    static let themes = Scheme.allCases.flatMap { scheme in
        Hue.allCases.map { Theme.resolve(scheme: scheme, accent: $0) }
    }

    @Test(arguments: themes)
    func buttonStates(theme: Theme) {
        let palette = theme.palette
        func look(_ kind: Button.Kind, _ interaction: InteractionOverride = []) -> ButtonAppearance {
            ButtonStyle.resolve(ButtonState(kind: kind, interaction: interaction), theme)
        }
        // Rest, as the design draws the five buttons.
        #expect(
            look(.primary)
                == ButtonAppearance(fill: palette.accent, ink: palette.onAccent, outline: nil, glow: nil)
        )
        #expect(
            look(.secondary)
                == ButtonAppearance(
                    fill: palette.surface,
                    ink: palette.text,
                    outline: palette.border,
                    glow: nil
                )
        )
        #expect(look(.quiet) == ButtonAppearance(fill: .clear, ink: palette.text, outline: nil, glow: nil))
        #expect(
            look(.destructive)
                == ButtonAppearance(fill: palette.danger, ink: palette.onDanger, outline: nil, glow: nil)
        )
        #expect(
            look(.secondary, .disabled)
                == ButtonAppearance(
                    fill: palette.surface,
                    ink: palette.disabled,
                    outline: palette.border,
                    glow: nil
                )
        )
        for kind in Button.Kind.allCases {
            let rest = look(kind)
            // Hover and press each change the fill, and press wins over hover.
            #expect(look(kind, .hovered).fill != rest.fill)
            #expect(look(kind, .pressed).fill != look(kind, .hovered).fill)
            #expect(look(kind, [.hovered, .pressed]) == look(kind, .pressed))
            #expect(look(kind, .hovered).ink == rest.ink)
            // Focus adds the glow and keeps the fill.
            #expect(look(kind, .focused).glow == palette.glow)
            #expect(look(kind, .focused).fill == rest.fill)
            // Disabled wins over everything and never glows.
            #expect(look(kind, [.disabled, .hovered, .focused]) == look(kind, .disabled))
            #expect(look(kind, .disabled).ink == palette.disabled)
        }
        #expect(look(.secondary, .hovered).fill == palette.hover)
        #expect(look(.quiet, .hovered).fill == palette.hover)
        #expect(look(.secondary, .focused).outline == palette.accent)
        #expect(look(.quiet, .disabled).fill == .clear)
        #expect(look(.quiet, .disabled).outline == nil)
    }

    @Test(arguments: themes)
    func iconButtonStates(theme: Theme) {
        let palette = theme.palette
        func look(_ interaction: InteractionOverride = [], on: Bool = false) -> IconButtonAppearance {
            IconButtonStyle.resolve(IconButtonState(isOn: on, interaction: interaction), theme)
        }
        // Rest, hover, on and disabled, as the design draws them.
        #expect(look() == IconButtonAppearance(fill: .clear, ink: palette.text2, glow: nil))
        #expect(look(.hovered) == IconButtonAppearance(fill: palette.hover, ink: palette.text, glow: nil))
        #expect(look(on: true) == IconButtonAppearance(fill: palette.hover, ink: palette.accent, glow: nil))
        #expect(look(.disabled) == IconButtonAppearance(fill: .clear, ink: palette.disabled, glow: nil))
        #expect(look(.disabled, on: true) == look(.disabled))
        #expect(look(.pressed).fill != palette.hover)
        #expect(look(.pressed, on: true).ink == palette.accent)
        #expect(look(.focused).glow == palette.glow)
        #expect(look([.hovered, .pressed]) == look(.pressed))
    }

    @Test(arguments: themes)
    func tabItemStates(theme: Theme) {
        let palette = theme.palette
        func look(
            selected: Bool = false,
            _ interaction: InteractionOverride = [],
            close: Bool = false
        ) -> TabItemAppearance {
            TabItemStyle.resolve(
                TabItemState(isSelected: selected, interaction: interaction, closeHovered: close),
                theme
            )
        }
        // Default, hover and active, as the design draws them.
        #expect(
            look()
                == TabItemAppearance(
                    fill: .clear,
                    ink: palette.text2,
                    outline: nil,
                    showsClose: false,
                    closeFill: .clear,
                    capture: palette.danger,
                    waiting: palette.accent
                )
        )
        #expect(
            look(.hovered)
                == TabItemAppearance(
                    fill: palette.hover,
                    ink: palette.text,
                    outline: nil,
                    showsClose: true,
                    closeFill: .clear,
                    capture: palette.danger,
                    waiting: palette.accent
                )
        )
        #expect(
            look(selected: true)
                == TabItemAppearance(
                    fill: palette.surface,
                    ink: palette.text,
                    outline: palette.border,
                    showsClose: true,
                    closeFill: .clear,
                    capture: palette.danger,
                    waiting: palette.accent
                )
        )
        // The selected look does not change under the pointer.
        #expect(look(selected: true, .hovered) == look(selected: true))
        // In a window that is not the main one, only the selected item's ink changes.
        func inactive(selected: Bool, _ interaction: InteractionOverride = []) -> TabItemAppearance {
            TabItemStyle.resolve(
                TabItemState(isSelected: selected, interaction: interaction, isWindowActive: false),
                theme
            )
        }
        #expect(
            inactive(selected: true)
                == TabItemAppearance(
                    fill: palette.surface,
                    ink: palette.text2,
                    outline: palette.border,
                    showsClose: true,
                    closeFill: .clear,
                    capture: palette.danger,
                    waiting: palette.accent
                )
        )
        #expect(inactive(selected: false) == look())
        #expect(inactive(selected: false, .hovered) == look(.hovered))
        #expect(look(.pressed) == look(.hovered))
        // The close mark's own highlight differs from the fill it sits on.
        #expect(look(.hovered, close: true).closeFill != look(.hovered).fill)
        #expect(look(selected: true, close: true).closeFill != look(selected: true).fill)
        #expect(look(close: true).closeFill == .clear)
    }

    @Test(arguments: Scheme.allCases, Hue.allCases)
    func pillAndGroupLineStates(scheme: Scheme, hue: Hue) {
        let theme = Theme.resolve(scheme: scheme, accent: .pink)
        let colors = theme.hue(hue)
        func look(_ variant: Pill.Variant, _ interaction: InteractionOverride = []) -> PillAppearance {
            PillStyle.resolve(PillState(hue: hue, variant: variant, interaction: interaction), theme)
        }
        #expect(look(.tinted) == PillAppearance(fill: colors.tint, ink: colors.ink))
        #expect(look(.solid) == PillAppearance(fill: colors.solid, ink: theme.palette.onAccent))
        for variant in Pill.Variant.allCases {
            #expect(look(variant, .hovered).fill != look(variant).fill)
            #expect(look(variant, .hovered).ink == look(variant).ink)
            #expect(look(variant, .pressed) == look(variant, .hovered))
        }
        #expect(GroupLineStyle.resolve(hue, theme) == GroupLineAppearance(fill: colors.line))
        #expect(GroupLineStyle.thickness == 2)
    }

    @Test(arguments: themes)
    func itemButtonStates(theme: Theme) {
        let palette = theme.palette
        func look(_ interaction: InteractionOverride = [], open: Bool = false) -> ItemButtonAppearance {
            ItemButtonStyle.resolve(ItemButtonState(isOpen: open, interaction: interaction), theme)
        }
        // Link, hover and open folder, as the design draws them.
        #expect(look() == ItemButtonAppearance(fill: .clear, ink: palette.text2, glow: nil))
        #expect(look(.hovered) == ItemButtonAppearance(fill: palette.hover, ink: palette.text, glow: nil))
        #expect(look(open: true) == look(.hovered))
        #expect(look(.pressed).fill != palette.hover)
        #expect(look(.focused).glow == palette.glow)
        #expect(
            look(.disabled, open: true)
                == ItemButtonAppearance(fill: .clear, ink: palette.disabled, glow: nil)
        )
    }

    @Test(arguments: themes)
    func fixedLooks(theme: Theme) {
        let palette = theme.palette
        #expect(SeparatorStyle.resolve(theme) == SeparatorAppearance(fill: palette.border))
        #expect(SpinnerStyle.resolve(theme) == SpinnerAppearance(track: palette.border, arc: palette.accent))
        for hue in Hue.allCases {
            // A letter tile keeps the light hue and a white letter in both schemes.
            #expect(
                LetterTileStyle.resolve(hue, theme)
                    == LetterTileAppearance(fill: hue.colors(in: .light).solid, ink: .white)
            )
        }
        let tones: [(Label.Tone, RGBA)] = [
            (.primary, palette.text), (.secondary, palette.text2), (.tertiary, palette.text3),
            (.accent, palette.accent), (.danger, palette.danger), (.disabled, palette.disabled),
        ]
        for (tone, color) in tones { #expect(LabelStyle.resolve(tone, theme) == color) }
    }

    @Test(arguments: themes)
    func textAndIconsContrastWithTheirFill(theme: Theme) {
        let palette = theme.palette
        let window = palette.window
        /// Checks a pair against WCAG 2: 4.5 for text, 3 for an icon.
        func check(_ ink: RGBA, on fill: RGBA, atLeast ratio: Double = 4.5, _ what: String) {
            let backdrop = fill.composited(over: window)
            let measured = ink.contrast(against: backdrop)
            #expect(measured >= ratio, "\(what): \(ink) on \(backdrop) is \(measured)")
        }
        for kind in Button.Kind.allCases {
            for interaction: InteractionOverride in [[], .hovered, .pressed, .focused] {
                let look = ButtonStyle.resolve(ButtonState(kind: kind, interaction: interaction), theme)
                check(look.ink, on: look.fill, "\(kind) button \(interaction.rawValue)")
            }
        }
        for selected in [false, true] {
            for interaction: InteractionOverride in [[], .hovered] {
                for active in [true, false] {
                    let look = TabItemStyle.resolve(
                        TabItemState(isSelected: selected, interaction: interaction, isWindowActive: active),
                        theme
                    )
                    check(look.ink, on: look.fill, "tab item")
                }
            }
        }
        for open in [false, true] {
            for interaction: InteractionOverride in [[], .hovered, .pressed] {
                let look = ItemButtonStyle.resolve(
                    ItemButtonState(isOpen: open, interaction: interaction),
                    theme
                )
                check(look.ink, on: look.fill, "item button")
            }
        }
        for on in [false, true] {
            for interaction: InteractionOverride in [[], .hovered, .pressed] {
                let look = IconButtonStyle.resolve(IconButtonState(isOn: on, interaction: interaction), theme)
                check(look.ink, on: look.fill, atLeast: 3, "icon button")
            }
        }
        for hue in Hue.allCases {
            for variant in Pill.Variant.allCases {
                for interaction: InteractionOverride in [[], .hovered] {
                    let look = PillStyle.resolve(
                        PillState(hue: hue, variant: variant, interaction: interaction),
                        theme
                    )
                    check(look.ink, on: look.fill, "\(hue) \(variant) pill")
                }
            }
            let tile = LetterTileStyle.resolve(hue, theme)
            check(tile.ink, on: tile.fill, "\(hue) letter tile")
        }
        for tone in [Label.Tone.primary, .secondary, .tertiary] {
            check(LabelStyle.resolve(tone, theme), on: window, "\(tone) label on the window")
        }
    }
}
