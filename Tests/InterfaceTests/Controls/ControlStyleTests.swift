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
    func checkboxAndRadioStates(theme: Theme) {
        let palette = theme.palette
        let styles: [(ToggleState, Theme) -> MarkAppearance] = [CheckboxStyle.resolve, RadioStyle.resolve]
        for resolve in styles {
            func look(_ isOn: Bool, _ interaction: InteractionOverride = []) -> MarkAppearance {
                resolve(ToggleState(isOn: isOn, interaction: interaction), theme)
            }
            #expect(
                look(true)
                    == MarkAppearance(
                        fill: palette.accent,
                        mark: palette.onAccent,
                        ink: palette.text,
                        outline: nil,
                        glow: nil
                    )
            )
            #expect(
                look(false)
                    == MarkAppearance(
                        fill: palette.field,
                        mark: .clear,
                        ink: palette.text,
                        outline: palette.text3,
                        glow: nil
                    )
            )
            #expect(look(true, .hovered).fill != look(true).fill)
            #expect(look(true, .pressed).fill != look(true, .hovered).fill)
            #expect(look(false, .hovered).fill == palette.hover)
            #expect(look(false, .hovered).outline == palette.text2)
            for isOn in [true, false] {
                #expect(look(isOn, .focused).glow == palette.glow)
                #expect(look(isOn, .focused).fill == look(isOn).fill)
                #expect(look(isOn, [.disabled, .hovered, .focused]) == look(isOn, .disabled))
                #expect(look(isOn, .disabled).ink == palette.disabled)
                #expect(look(isOn, .disabled).glow == nil)
            }
            // A disabled box that is off keeps a ring; one that is on is filled.
            #expect(look(false, .disabled).outline == palette.disabled)
            #expect(look(true, .disabled).fill == palette.disabled)
        }
        #expect(CheckboxStyle.side == 18)
        #expect(CheckboxStyle.radius == 5)
        #expect(RadioStyle.dot == 7)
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
    func tileStates(theme: Theme) {
        let palette = theme.palette
        #expect(
            TileStyle.resolve([], theme) == TileAppearance(fill: palette.tile, ink: palette.text2, glow: nil)
        )
        #expect(
            TileStyle.resolve(.hovered, theme)
                == TileAppearance(fill: palette.hover, ink: palette.text, glow: nil)
        )
        #expect(TileStyle.resolve(.pressed, theme).fill != palette.hover)
        #expect(TileStyle.resolve([.hovered, .pressed], theme) == TileStyle.resolve(.pressed, theme))
        #expect(TileStyle.resolve(.focused, theme).glow == palette.glow)
        #expect(
            TileStyle.resolve([.disabled, .hovered, .focused], theme)
                == TileAppearance(fill: palette.tile, ink: palette.disabled, glow: nil)
        )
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

        #expect(CardStyle.resolve(theme) == CardAppearance(fill: palette.card, outline: palette.border))
        #expect(
            SettingsRowStyle.resolve(theme) == SettingsRowAppearance(ink: palette.text, help: palette.text2)
        )
        #expect(
            EmptyStateStyle.resolve(theme)
                == EmptyStateAppearance(outline: palette.border, ink: palette.text, message: palette.text2)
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
        let tile = TileStyle.resolve([], theme)
        #expect(tile.ink.contrast(against: tile.fill) >= 4.5)
        let settings = SettingsRowStyle.resolve(theme)
        #expect(settings.help.contrast(against: palette.card) >= 4.5)
        let selected = TreeViewStyle.resolve(TreeRowState(isSelected: true), theme)
        #expect(selected.ink.contrast(against: selected.fill) >= 4.5)
        #expect(TooltipStyle.resolve(theme).contrast(against: palette.raised) >= 4.5)
    }
}

@Suite("Popover placement")
struct PopoverPlacementTests {
    static let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
    static let size = NSSize(width: 200, height: 300)

    private func place(
        _ anchor: NSRect,
        _ edge: PopoverEdge,
        _ alignment: PopoverAlignment = .start
    ) -> (frame: NSRect, edge: PopoverEdge) {
        PopoverPlacement.frame(
            size: Self.size,
            anchor: anchor,
            edge: edge,
            alignment: alignment,
            gap: 4,
            within: Self.screen
        )
    }

    @Test func opensOnTheAskedEdgeWhenThereIsRoom() {
        let anchor = NSRect(x: 400, y: 400, width: 100, height: 30)
        #expect(place(anchor, .below).frame == NSRect(x: 400, y: 96, width: 200, height: 300))
        #expect(place(anchor, .above).frame == NSRect(x: 400, y: 434, width: 200, height: 300))
        #expect(place(anchor, .trailing).frame == NSRect(x: 504, y: 130, width: 200, height: 300))
        #expect(place(anchor, .leading).frame == NSRect(x: 196, y: 130, width: 200, height: 300))
        #expect(place(anchor, .below, .center).frame.minX == 350)
        #expect(place(anchor, .below, .end).frame.maxX == 500)
        for edge in PopoverEdge.allCases { #expect(place(anchor, edge).edge == edge) }
    }

    @Test func flipsAtTheScreenEdges() {
        // Too near the bottom to open below.
        let low = NSRect(x: 400, y: 100, width: 100, height: 30)
        #expect(place(low, .below).edge == .above)
        #expect(place(low, .below).frame.minY == 134)
        // Too near the top to open above.
        let high = NSRect(x: 400, y: 700, width: 100, height: 30)
        #expect(place(high, .above).edge == .below)
        #expect(place(high, .above).frame.maxY == 696)
        // Too near the right edge for a submenu to open after it.
        let right = NSRect(x: 850, y: 400, width: 100, height: 30)
        #expect(place(right, .trailing).edge == .leading)
        #expect(place(right, .trailing).frame.maxX == 846)
        let left = NSRect(x: 50, y: 400, width: 100, height: 30)
        #expect(place(left, .leading).edge == .trailing)
    }

    @Test func staysOnTheScreenAlongTheEdge() {
        // An anchor at the right edge: the panel is moved left to fit.
        let right = NSRect(x: 950, y: 400, width: 40, height: 30)
        #expect(place(right, .below).frame.maxX == 1000)
        let left = NSRect(x: -20, y: 400, width: 40, height: 30)
        #expect(place(left, .below, .center).frame.minX == 0)
        // A submenu near the bottom is moved up.
        let low = NSRect(x: 400, y: 100, width: 100, height: 30)
        #expect(place(low, .trailing).frame.minY == 0)
        // With no room on either side the asked edge is kept and the panel is held on the screen.
        let small = NSRect(x: 0, y: 0, width: 1000, height: 320)
        let tight = PopoverPlacement.frame(
            size: Self.size,
            anchor: NSRect(x: 400, y: 150, width: 100, height: 30),
            edge: .below,
            gap: 4,
            within: small
        )
        #expect(tight.edge == .below)
        #expect(tight.frame.minY == 0)
    }

    /// A panel of scrolling content, 2000 high, in a screen of 800 with a margin of 8.
    private func scrolling(
        _ anchor: NSRect,
        _ edge: PopoverEdge,
        height: CGFloat = 2000,
        maximumHeight: CGFloat = .infinity
    ) -> (frame: NSRect, edge: PopoverEdge) {
        PopoverPlacement.frame(
            size: NSSize(width: 200, height: height),
            anchor: anchor,
            edge: edge,
            gap: 4,
            within: Self.screen,
            maximumHeight: maximumHeight,
            margin: 8
        )
    }

    @Test func shortensScrollingContentToTheRoomOnTheRoomierSide() {
        // Under an anchor near the top there are 700 - 4 - 8 points below and far fewer above.
        let high = NSRect(x: 400, y: 700, width: 100, height: 30)
        #expect(scrolling(high, .below).frame == NSRect(x: 400, y: 8, width: 200, height: 688))
        #expect(scrolling(high, .below).edge == .below)
        // Asked to open above it, there is no room there, so it flips below and is shortened.
        #expect(scrolling(high, .above).frame == NSRect(x: 400, y: 8, width: 200, height: 688))
        #expect(scrolling(high, .above).edge == .below)
        // Near the bottom it flips above and ends at the margin under the top.
        let low = NSRect(x: 400, y: 50, width: 100, height: 30)
        #expect(scrolling(low, .below).frame == NSRect(x: 400, y: 84, width: 200, height: 708))
        #expect(scrolling(low, .below).edge == .above)
        // A list that fits keeps its height and flips as before, now clear of the margin.
        #expect(scrolling(low, .below, height: 300).frame == NSRect(x: 400, y: 84, width: 200, height: 300))
        let middle = NSRect(x: 400, y: 400, width: 100, height: 30)
        #expect(scrolling(middle, .below, height: 300).frame.minY == 96)
        // A smaller maximum wins over the room there is.
        #expect(
            scrolling(middle, .below, maximumHeight: 240).frame
                == NSRect(x: 400, y: 156, width: 200, height: 240)
        )
        // Beside a row it is as tall as the screen less the margins, moved to stay inside them.
        let row = NSRect(x: 400, y: 400, width: 200, height: 28)
        let submenu = scrolling(row, .trailing)
        #expect(submenu.frame == NSRect(x: 604, y: 8, width: 200, height: 784))
        #expect(submenu.edge == .trailing)
        // Content that does not scroll keeps its height, as it always did.
        let fixed = PopoverPlacement.frame(
            size: NSSize(width: 200, height: 2000),
            anchor: high,
            edge: .below,
            gap: 4,
            within: Self.screen
        )
        #expect(fixed.frame.height == 2000)
    }
}

@Suite("List scrolling")
struct ListScrollingTests {
    /// Sixty rows of 28 with 6 above and below, in a list 300 high.
    static let rows = 60
    static let row: CGFloat = 28
    static let inset: CGFloat = 6
    static let content = CGFloat(rows) * row + 2 * inset
    static let viewport: CGFloat = 300

    /// The offset after the highlight moves to row `index`, as the list reveals it: the row and the
    /// inset around it.
    private func reveal(_ index: Int, from offset: CGFloat) -> CGFloat {
        ListScrolling.offset(
            offset,
            revealing: Self.inset + CGFloat(index) * Self.row - Self.inset,
            height: Self.row + 2 * Self.inset,
            content: Self.content,
            viewport: Self.viewport
        )
    }

    private func isShownWhole(_ index: Int, at offset: CGFloat) -> Bool {
        let top = Self.inset + CGFloat(index) * Self.row - offset
        return top >= 0 && top + Self.row <= Self.viewport
    }

    @Test func movingDownAndUpKeepsTheRowInViewAndMovesOnlyWhenItMust() {
        #expect(ListScrolling.maximumOffset(content: Self.content, viewport: Self.viewport) == 1392)
        var offset: CGFloat = 0
        var down: [CGFloat] = []
        for index in 0..<Self.rows {
            offset = reveal(index, from: offset)
            #expect(isShownWhole(index, at: offset), "row \(index) moving down")
            down.append(offset)
        }
        // The first ten rows fit with room under them; after that each step moves one row, keeping the
        // highlighted row with the inset under it at the bottom, until the end of the content.
        let expectedDown: [CGFloat] = (0..<Self.rows).map { (index: Int) -> CGFloat in
            max(0, CGFloat(index) * Self.row + Self.row + 2 * Self.inset - Self.viewport)
        }
        #expect(down == expectedDown)
        #expect(down.last == 1392)

        var up: [CGFloat] = []
        for index in (0..<Self.rows).reversed() {
            offset = reveal(index, from: offset)
            #expect(isShownWhole(index, at: offset), "row \(index) moving up")
            up.append(offset)
        }
        // Going back up the list stays put until the row reaches the top, then follows it there.
        let expectedUp: [CGFloat] = (0..<Self.rows).reversed().map { (index: Int) -> CGFloat in
            min(1392, CGFloat(index) * Self.row)
        }
        #expect(up == expectedUp)
        #expect(up.last == 0)

        // A wrap from the last row to the first goes straight back to the top.
        #expect(reveal(0, from: 1392) == 0)
        #expect(reveal(59, from: 0) == 1392)
    }

    @Test func offsetsStayInsideTheContent() {
        #expect(ListScrolling.clamp(-40, content: Self.content, viewport: Self.viewport) == 0)
        #expect(ListScrolling.clamp(5000, content: Self.content, viewport: Self.viewport) == 1392)
        #expect(ListScrolling.clamp(700, content: Self.content, viewport: Self.viewport) == 700)
        // Content that fits never moves.
        #expect(ListScrolling.maximumOffset(content: 200, viewport: Self.viewport) == 0)
        #expect(ListScrolling.clamp(30, content: 200, viewport: Self.viewport) == 0)
        // A span taller than the viewport shows its top.
        #expect(ListScrolling.offset(0, revealing: 500, height: 400, content: 2000, viewport: 300) == 500)
    }

    @Test func theThumbFollowsTheOffsetAlongItsTrack() {
        func thumb(_ offset: CGFloat, content: CGFloat = Self.content) -> (top: CGFloat, length: CGFloat)? {
            ListScrolling.thumb(
                offset: offset,
                content: content,
                viewport: Self.viewport,
                track: Self.viewport - 2 * Self.inset,
                minimumLength: 24
            )
        }
        // The track is 288 long and the list shows 300 of 1692, so the thumb is 51 long.
        #expect(thumb(0)?.top == 0)
        #expect(thumb(0)?.length == 51)
        #expect(thumb(1392)?.top == 237)
        #expect(thumb(696)?.top == 119)
        // A very long list keeps the thumb long enough to see; a short one has none.
        #expect(thumb(0, content: 100_000)?.length == 24)
        #expect(thumb(0, content: 280) == nil)
    }
}
