import AppKit
import Testing

@testable import Interface

@Suite("Control styles resolve every state")
struct ControlStyleTests {
    static let themes = StyleTests.themes

    @Test(arguments: themes)
    func fieldChromeStates(theme: Theme) {
        let palette = theme.palette
        func look(_ focused: Bool = false, invalid: Bool = false, enabled: Bool = true)
            -> FieldChromeAppearance
        {
            FieldChromeStyle.resolve(
                FieldChromeState(isFocused: focused, isInvalid: invalid, isEnabled: enabled),
                theme
            )
        }
        // Rest, focused and invalid, as the design draws the three fields.
        #expect(look() == FieldChromeAppearance(fill: palette.field, outline: palette.border, glow: nil))
        #expect(
            look(true)
                == FieldChromeAppearance(fill: palette.field, outline: palette.accent, glow: palette.glow)
        )
        #expect(
            look(invalid: true)
                == FieldChromeAppearance(fill: palette.field, outline: palette.danger, glow: nil)
        )
        // A focused invalid field glows in the danger colour at the glow's strength.
        #expect(look(true, invalid: true).outline == palette.danger)
        #expect(look(true, invalid: true).glow == palette.danger.withAlpha(palette.glow.alpha))
        // Disabled wins over focus and invalid.
        #expect(look(true, invalid: true, enabled: false) == look())

        let text = TextFieldStyle.resolve(FieldChromeState(), theme)
        #expect(text.chrome == look())
        #expect(text.ink == palette.text)
        #expect(text.placeholder == palette.text3)
        #expect(text.caret == palette.accent)
        #expect(TextFieldStyle.resolve(FieldChromeState(isInvalid: true), theme).caret == palette.danger)
        let off = TextFieldStyle.resolve(FieldChromeState(isEnabled: false), theme)
        #expect(off.ink == palette.disabled)
        #expect(off.placeholder == palette.disabled)
    }

    @Test(arguments: themes)
    func switchStates(theme: Theme) {
        let palette = theme.palette
        func look(_ isOn: Bool, _ interaction: InteractionOverride = []) -> SwitchAppearance {
            SwitchStyle.resolve(ToggleState(isOn: isOn, interaction: interaction), theme)
        }
        #expect(look(true) == SwitchAppearance(fill: palette.accent, knob: palette.onAccent, glow: nil))
        // The knob of a switch that is off is white in both schemes.
        #expect(look(false) == SwitchAppearance(fill: palette.track, knob: .white, glow: nil))
        for isOn in [true, false] {
            let rest = look(isOn)
            #expect(look(isOn, .hovered).fill != rest.fill)
            #expect(look(isOn, .pressed).fill != look(isOn, .hovered).fill)
            #expect(look(isOn, [.hovered, .pressed]) == look(isOn, .pressed))
            #expect(look(isOn, .hovered).knob == rest.knob)
            #expect(
                look(isOn, .focused) == SwitchAppearance(fill: rest.fill, knob: rest.knob, glow: palette.glow)
            )
            #expect(look(isOn, [.disabled, .hovered, .focused]) == look(isOn, .disabled))
            #expect(look(isOn, .disabled).glow == nil)
            #expect(look(isOn, .disabled).fill != rest.fill)
        }
    }

    @Test(arguments: themes)
    func segmentStates(theme: Theme) {
        let palette = theme.palette
        func look(_ selected: Bool, _ interaction: InteractionOverride = []) -> SegmentAppearance {
            SegmentedControlStyle.resolve(SegmentState(isSelected: selected, interaction: interaction), theme)
        }
        #expect(
            look(true) == SegmentAppearance(fill: palette.surface, ink: palette.text, outline: palette.border)
        )
        #expect(look(false) == SegmentAppearance(fill: .clear, ink: palette.text2, outline: nil))
        #expect(look(true, .disabled).ink == palette.disabled)
        #expect(look(false, .disabled).ink == palette.disabled)
        #expect(look(true, .disabled).fill == palette.surface)

        let track = SegmentedControlStyle.track([], theme)
        #expect(track == SegmentTrackAppearance(fill: palette.field, outline: palette.border, glow: nil))
        let focused = SegmentedControlStyle.track(.focused, theme)
        #expect(
            focused
                == SegmentTrackAppearance(fill: palette.field, outline: palette.accent, glow: palette.glow)
        )
        #expect(SegmentedControlStyle.track([.focused, .disabled], theme) == track)
        // Segments of 26 with 2 around them, and the padding the plan settled on.
        #expect(SegmentedControlStyle.height == 30)
        #expect(SegmentedControlStyle.padding == 12)
    }

    @Test(arguments: themes)
    func sliderStates(theme: Theme) {
        let palette = theme.palette
        let rest = SliderStyle.resolve([], theme)
        #expect(
            rest
                == SliderAppearance(
                    track: palette.track,
                    fill: palette.accent,
                    thumb: .white,
                    thumbRing: palette.text3,
                    glow: nil
                )
        )
        #expect(SliderStyle.resolve(.hovered, theme).thumbRing == palette.text2)
        #expect(SliderStyle.resolve(.pressed, theme).thumbRing == palette.text2)
        #expect(SliderStyle.resolve(.focused, theme).glow == palette.glow)
        let disabled = SliderStyle.resolve([.disabled, .hovered, .focused], theme)
        #expect(disabled == SliderStyle.resolve(.disabled, theme))
        #expect(disabled.fill == palette.disabled)
        #expect(disabled.glow == nil)
    }

    @Test(arguments: themes)
    func listRowStates(theme: Theme) {
        let palette = theme.palette
        func look(_ highlight: ListPanel.Highlight, on: Bool = false, enabled: Bool = true)
            -> ListRowAppearance
        {
            ListPanelStyle.resolve(
                ListRowState(highlight: highlight, isHighlighted: on, isEnabled: enabled),
                theme
            )
        }
        let rest = ListRowAppearance(fill: .clear, ink: palette.text, secondary: palette.textMenu)
        for highlight in ListPanel.Highlight.allCases {
            #expect(look(highlight) == rest)
            // A disabled row is never highlighted.
            #expect(
                look(highlight, on: true, enabled: false)
                    == ListRowAppearance(fill: .clear, ink: palette.disabled, secondary: palette.disabled)
            )
        }
        // Menus, dropdowns and suggestions fill the row with the accent; a folder's list uses hover.
        #expect(
            look(.accent, on: true)
                == ListRowAppearance(fill: palette.accent, ink: palette.onAccent, secondary: palette.onAccent)
        )
        #expect(
            look(.hover, on: true)
                == ListRowAppearance(fill: palette.hover, ink: palette.text, secondary: palette.textMenu)
        )
        #expect(ListPanel.Density.regular.rowHeight == 28)
        #expect(ListPanel.Density.suggestion.rowHeight == 38)
        // The scroll indicator is a quiet thumb that stays inside the gutter beside the rows.
        #expect(ListPanelStyle.indicator(theme) == palette.track)
        #expect(ListPanelStyle.indicator(theme) != palette.accent)
        #expect(
            ListPanelStyle.indicatorMargin + ListPanelStyle.indicatorWidth < ListPanelStyle.inset
        )
        #expect(ListPanelStyle.indicatorMinimumLength == 24)
        #expect(PopoverPanel.screenMargin == 8)
    }

    @Test(arguments: themes)
    func dropdownStates(theme: Theme) {
        let palette = theme.palette
        func look(_ open: Bool = false, _ interaction: InteractionOverride = []) -> DropdownAppearance {
            DropdownStyle.resolve(DropdownState(isOpen: open, interaction: interaction), theme)
        }
        #expect(
            look()
                == DropdownAppearance(
                    fill: palette.field,
                    ink: palette.text,
                    outline: palette.border,
                    glow: nil
                )
        )
        // Open is drawn as a focused field.
        let open = DropdownAppearance(
            fill: palette.field,
            ink: palette.text,
            outline: palette.accent,
            glow: palette.glow
        )
        #expect(look(true) == open)
        #expect(look(false, .focused) == open)
        #expect(look(false, .hovered).outline == palette.text3)
        #expect(look(true, [.disabled, .focused]) == look(false, .disabled))
        #expect(look(false, .disabled).ink == palette.disabled)
        #expect(look(false, .disabled).glow == nil)
    }

    @Test(arguments: themes)
    func treeRowStates(theme: Theme) {
        let palette = theme.palette
        func look(_ selected: Bool, _ hovered: Bool) -> TreeRowAppearance {
            TreeViewStyle.resolve(TreeRowState(isSelected: selected, isHovered: hovered), theme)
        }
        #expect(look(false, false) == TreeRowAppearance(fill: .clear, ink: palette.text2))
        #expect(look(true, false) == TreeRowAppearance(fill: palette.hover, ink: palette.text))
        // Selection wins over the pointer.
        #expect(look(true, true) == look(true, false))
        #expect(look(false, true).ink == palette.text)
        #expect(look(false, true).fill == palette.hover.withAlpha(TreeViewStyle.hoverAlpha))
        // A folder's mark is at 28, after its disclosure mark; each level adds 20.
        #expect(TreeViewStyle.markX(depth: 0) == 28)
        #expect(TreeViewStyle.markX(depth: 2) == 68)
    }

    @Test(arguments: themes)
    func swatchStates(theme: Theme) {
        for hue in Hue.allCases {
            func look(
                _ colors: SwatchPicker.Colors,
                selected: Bool = false,
                _ interaction: InteractionOverride = []
            ) -> SwatchAppearance {
                SwatchPickerStyle.resolve(
                    SwatchState(hue: hue, colors: colors, isSelected: selected, interaction: interaction),
                    theme
                )
            }
            // An accent swatch shows the accent the hue would give, whatever the current accent is.
            let accent = Theme.resolve(scheme: theme.scheme, accent: hue).palette.accent
            #expect(look(.accent) == SwatchAppearance(fill: accent, ring: nil))
            #expect(look(.accent, selected: true) == SwatchAppearance(fill: accent, ring: accent))
            // A group swatch shows the hue itself.
            let solid = theme.hue(hue).solid
            #expect(look(.hue) == SwatchAppearance(fill: solid, ring: nil))
            #expect(look(.hue, selected: true).ring == solid)
            // Keyboard focus is shown on the chosen swatch only.
            #expect(look(.hue, selected: true, .focused).ring == theme.palette.text)
            #expect(look(.hue, selected: false, .focused).ring == nil)
            #expect(look(.hue, selected: true, [.disabled, .focused]).fill.alpha < 1)
        }
        // Blue is the design's accent, which differs from the blue of the hue table.
        let blue = SwatchPickerStyle.resolve(
            SwatchState(hue: .blue),
            Theme.resolve(scheme: .dark, accent: .pink)
        )
        #expect(blue.fill == RGBA(0x7C9CFF))
    }

    @Test(arguments: themes)
    func surfacesAndPageParts(theme: Theme) {
        let palette = theme.palette
        let menu = PanelSurfaceStyle.resolve(.menu, theme)
        #expect(menu == PanelSurfaceAppearance(fill: palette.raised, shadow: Elevation.popover(theme)))
        #expect(menu.shadow.ring == palette.outline)
        let tooltip = PanelSurfaceStyle.resolve(.tooltip, theme)
        #expect(tooltip == PanelSurfaceAppearance(fill: palette.raised, shadow: Elevation.tooltip(theme)))
        #expect(PanelSurface.Kind.menu.radius == 10)
        #expect(PanelSurface.Kind.tooltip.radius == 6)
        // A panel of controls has the popover's shadow and a rounder corner than a menu.
        #expect(PanelSurfaceStyle.resolve(.popover, theme) == menu)
        #expect(PanelSurface.Kind.popover.radius == 12)

        #expect(CardStyle.resolve(theme) == CardAppearance(fill: palette.card, outline: palette.border))
        #expect(
            SettingsRowStyle.resolve(theme) == SettingsRowAppearance(ink: palette.text, help: palette.text2)
        )
        #expect(SectionHeaderStyle.resolve(theme) == palette.text3)
        #expect(TooltipStyle.resolve(theme) == palette.text)
    }

    @Test(arguments: themes)
    func textOnNewFillsIsReadable(theme: Theme) {
        let palette = theme.palette
        let row = ListPanelStyle.resolve(ListRowState(highlight: .accent, isHighlighted: true), theme)
        #expect(row.ink.contrast(against: row.fill) >= 4.5)
        let plain = ListPanelStyle.resolve(ListRowState(highlight: .accent), theme)
        #expect(plain.ink.contrast(against: palette.raised) >= 4.5)
        #expect(plain.secondary.contrast(against: palette.raised) >= 4.5)
        let hover = ListPanelStyle.resolve(ListRowState(highlight: .hover, isHighlighted: true), theme)
        #expect(hover.ink.contrast(against: hover.fill) >= 4.5)
        let field = TextFieldStyle.resolve(FieldChromeState(), theme)
        #expect(field.ink.contrast(against: field.chrome.fill) >= 4.5)
        #expect(field.placeholder.contrast(against: field.chrome.fill) >= 4.5)
        let segment = SegmentedControlStyle.resolve(SegmentState(isSelected: true), theme)
        #expect(segment.ink.contrast(against: segment.fill) >= 4.5)
        #expect(
            SegmentedControlStyle.resolve(SegmentState(), theme).ink.contrast(against: palette.field) >= 4.5
        )
        // A favorite has no fill at rest, so its title sits on the page.
        #expect(StartPageStyle.favorite([], theme).ink.contrast(against: StartPageStyle.page(theme)) >= 4.5)
        let chip = StartPageStyle.chip(.blue, [], theme)
        #expect(chip.ink.contrast(against: chip.fill.composited(over: StartPageStyle.page(theme))) >= 4.5)
        let settings = SettingsRowStyle.resolve(theme)
        #expect(settings.help.contrast(against: palette.card) >= 4.5)
        for mark in SettingsRowStatus.Mark.allCases.map(Optional.some) + [nil] {
            let status = SettingsRowStatusStyle.resolve(mark, theme)
            #expect(status.ink.contrast(against: palette.card) >= 4.5)
            #expect(status.mark.contrast(against: palette.card) >= 4.5)
        }
        let selected = TreeViewStyle.resolve(TreeRowState(isSelected: true), theme)
        #expect(selected.ink.contrast(against: selected.fill) >= 4.5)
        #expect(TooltipStyle.resolve(theme).contrast(against: palette.raised) >= 4.5)
    }
}
