import AppKit
import Testing

@testable import Interface

/// Renders components in a window that is never shown and samples flat fills, each at least three
/// points from any edge, corner or text.
@MainActor
@Suite("Rendered probes", .serialized)
struct ProbeTests {
    /// Hosts views on the window colour of a scheme and returns the picture with the theme used.
    private func render(
        _ scheme: Scheme,
        accent: Hue = .blue,
        size: NSSize = NSSize(width: 240, height: 60),
        _ views: [NSView]
    ) throws -> (NSBitmapImageRep, Theme) {
        let root = ThemeRoot(accent: accent, frame: NSRect(origin: .zero, size: size))
        root.appearance = scheme.appearance
        let backdrop = Backdrop(frame: root.bounds)
        root.addSubview(backdrop)
        for view in views { root.addSubview(view) }
        let bitmap = try #require(Offscreen.bitmap(of: root))
        #expect(bitmap.pixelsWide == Int(size.width))
        #expect(bitmap.pixelsHigh == Int(size.height))
        return (bitmap, root.theme)
    }

    /// The pixel at an offset from a view's top left corner, for a view placed in the root.
    private func pixel(_ bitmap: NSBitmapImageRep, in view: NSView, x: CGFloat, y: CGFloat) throws -> RGBA {
        try #require(
            bitmap.rgba(x: Int(view.frame.minX + x), y: bitmap.pixelsHigh - Int(view.frame.maxY) + Int(y))
        )
    }

    private func delta(_ first: RGBA, _ second: RGBA) -> Int {
        max(
            abs(first.red8 - second.red8),
            abs(first.green8 - second.green8),
            abs(first.blue8 - second.blue8)
        )
    }

    private func expectClose(_ measured: RGBA, _ expected: RGBA, _ what: String) {
        let delta = delta(measured, expected)
        #expect(delta <= 1, "\(what): measured \(measured), expected \(expected)")
    }

    @Test(arguments: Scheme.allCases)
    func tabItemFills(scheme: Scheme) throws {
        let rest = TabItem("Grid layout", leading: .letter("Grid layout", .blue))
        let hover = TabItem("Grid layout", leading: .letter("Grid layout", .blue))
        let active = TabItem("Grid layout", leading: .letter("Grid layout", .blue))
        rest.interactionOverride = []
        hover.interactionOverride = .hovered
        active.isSelected = true
        for (index, tab) in [rest, hover, active].enumerated() {
            tab.frame = NSRect(x: 10 + CGFloat(index) * 150, y: 16, width: 140, height: 28)
        }
        let (bitmap, theme) = try render(scheme, size: NSSize(width: 470, height: 60), [rest, hover, active])
        // Centre left: four points in, between the edge and the leading mark.
        expectClose(try pixel(bitmap, in: rest, x: 4, y: 14), theme.palette.window, "resting tab")
        expectClose(try pixel(bitmap, in: hover, x: 4, y: 14), theme.palette.hover, "hovered tab")
        expectClose(try pixel(bitmap, in: active, x: 4, y: 14), theme.palette.surface, "active tab")
        // The letter tile keeps the light hue in both schemes.
        expectClose(try pixel(bitmap, in: active, x: 11, y: 9), RGBA(0x2F5FD0), "letter tile")
        // Outside the item the window shows.
        expectClose(try #require(bitmap.rgba(x: 4, y: 30)), theme.palette.window, "backdrop")
    }

    @Test(arguments: Scheme.allCases, [Hue.blue, .orange])
    func buttonFills(scheme: Scheme, accent: Hue) throws {
        let buttons = Button.Kind.allCases.map { Button("Continue", kind: $0) }
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: 10 + CGFloat(index) * 110, y: 14, width: 100, height: 32)
        }
        let hovered = Button("Continue")
        hovered.interactionOverride = .hovered
        hovered.frame = NSRect(x: 450, y: 14, width: 100, height: 32)
        let (bitmap, theme) = try render(
            scheme,
            accent: accent,
            size: NSSize(width: 560, height: 60),
            buttons + [hovered]
        )
        let palette = theme.palette
        let fills = [palette.accent, palette.surface, palette.window, palette.danger]
        for (button, fill) in zip(buttons, fills) {
            // Six points in from the left edge, at mid height, before the title starts.
            expectClose(try pixel(bitmap, in: button, x: 6, y: 16), fill, "\(button.kind) button")
        }
        expectClose(try pixel(bitmap, in: hovered, x: 6, y: 16), palette.hover, "hovered button")
        // The outline of a secondary button is one pixel of the border colour on the edge.
        expectClose(try pixel(bitmap, in: buttons[1], x: 0, y: 16), palette.border, "secondary outline")
        // The title is drawn: some pixel in the middle row differs from the fill.
        let middle = (30..<70).compactMap {
            bitmap.rgba(x: Int(buttons[0].frame.minX) + $0, y: bitmap.pixelsHigh - 30)
        }
        #expect(middle.contains { $0 != palette.accent })
    }

    @Test(arguments: Scheme.allCases)
    func chipLineAndItemFills(scheme: Scheme) throws {
        let chip = Pill("Reading", hue: .green)
        chip.interactionOverride = []
        chip.frame = NSRect(origin: NSPoint(x: 10, y: 30), size: chip.fittingSize)
        let solid = Pill("Reading", hue: .purple, variant: .solid)
        solid.interactionOverride = []
        solid.frame = NSRect(origin: NSPoint(x: 90, y: 30), size: solid.fittingSize)
        let line = GroupLine(hue: .green)
        line.frame = NSRect(x: 10, y: 20, width: 120, height: 2)
        let item = ItemButton("Docs", leading: .icon(.folder))
        item.isOpen = true
        item.frame = NSRect(origin: NSPoint(x: 170, y: 30), size: item.fittingSize)
        let tool = IconButton(.sidebar, label: "Side panel")
        tool.isOn = true
        tool.frame = NSRect(x: 250, y: 20, width: 30, height: 30)
        let rule = Separator()
        rule.frame = NSRect(x: 10, y: 8, width: 280, height: 1)
        let (bitmap, theme) = try render(
            scheme,
            size: NSSize(width: 300, height: 60),
            [chip, solid, line, item, tool, rule]
        )
        let window = theme.palette.window
        expectClose(
            try pixel(bitmap, in: chip, x: 4, y: 11),
            theme.hue(.green).tint.composited(over: window),
            "chip tint"
        )
        expectClose(try pixel(bitmap, in: solid, x: 4, y: 11), theme.hue(.purple).solid, "solid chip")
        expectClose(
            try pixel(bitmap, in: line, x: 60, y: 1),
            theme.hue(.green).line.composited(over: window),
            "group line"
        )
        expectClose(try pixel(bitmap, in: item, x: 4, y: 12), theme.palette.hover, "open item")
        expectClose(try pixel(bitmap, in: tool, x: 3, y: 15), theme.palette.hover, "icon button that is on")
        expectClose(try pixel(bitmap, in: rule, x: 140, y: 0), theme.palette.border, "separator")
        // The icon is stroked in the accent: the divider of the side panel glyph crosses the middle row.
        let row = (6..<24).compactMap { try? pixel(bitmap, in: tool, x: CGFloat($0), y: 15) }
        #expect(row.contains { $0.contrast(against: theme.palette.hover) > 2 })
    }

    @Test(arguments: Scheme.allCases, [Hue.blue, .purple])
    func toggleSliderAndFieldFills(scheme: Scheme, accent: Hue) throws {
        let on = Switch(label: "On", isOn: true)
        on.frame = NSRect(x: 10, y: 20, width: 36, height: 22)
        let off = Switch(label: "Off")
        off.frame = NSRect(x: 60, y: 20, width: 36, height: 22)
        let checked = Checkbox("Checked", isChecked: true)
        checked.frame = NSRect(x: 110, y: 22, width: 18, height: 18)
        let unchecked = Checkbox("Unchecked")
        unchecked.frame = NSRect(x: 140, y: 22, width: 18, height: 18)
        let radio = Radio("Selected", isSelected: true)
        radio.frame = NSRect(x: 170, y: 22, width: 18, height: 18)
        let slider = Slider(label: "Zoom", value: 0.5)
        slider.frame = NSRect(x: 200, y: 22, width: 180, height: 18)
        let field = TextField("example.org", label: "Address")
        field.invalidMessage = "Not found."
        field.frame = NSRect(x: 400, y: 4, width: 150, height: 54)
        let focused = Switch(label: "Focused")
        focused.interactionOverride = .focused
        focused.frame = NSRect(x: 570, y: 20, width: 36, height: 22)
        let views: [NSView] = [on, off, checked, unchecked, radio, slider, field, focused]
        for case let control as KitControl in views where control !== focused {
            control.interactionOverride = []
        }
        let (bitmap, theme) = try render(scheme, accent: accent, size: NSSize(width: 620, height: 62), views)
        let palette = theme.palette
        // The track on the side away from the knob, then the knob itself.
        expectClose(try pixel(bitmap, in: on, x: 6, y: 11), palette.accent, "switch on")
        expectClose(try pixel(bitmap, in: on, x: 25, y: 11), palette.onAccent, "knob on")
        expectClose(try pixel(bitmap, in: off, x: 30, y: 11), palette.track, "switch off")
        expectClose(try pixel(bitmap, in: off, x: 11, y: 11), .white, "knob off")
        expectClose(try pixel(bitmap, in: checked, x: 3, y: 4), palette.accent, "checked box")
        expectClose(try pixel(bitmap, in: unchecked, x: 9, y: 9), palette.field, "unchecked box")
        expectClose(try pixel(bitmap, in: unchecked, x: 0, y: 9), palette.text3, "unchecked ring")
        expectClose(try pixel(bitmap, in: radio, x: 3, y: 9), palette.accent, "radio")
        expectClose(try pixel(bitmap, in: radio, x: 9, y: 9), palette.onAccent, "radio dot")
        // Before the thumb the track is the accent; after it, the track colour; the thumb is white.
        expectClose(try pixel(bitmap, in: slider, x: 30, y: 9), palette.accent, "slider fill")
        expectClose(try pixel(bitmap, in: slider, x: 150, y: 9), palette.track, "slider track")
        expectClose(try pixel(bitmap, in: slider, x: 90, y: 9), .white, "slider thumb")
        // The field is at the top of its view, with a ring in the danger colour while invalid.
        expectClose(try pixel(bitmap, in: field, x: 4, y: 16), palette.field, "field fill")
        expectClose(try pixel(bitmap, in: field, x: 0, y: 16), palette.danger, "invalid ring")
        // The focus glow is drawn outside the control, over the window.
        expectClose(
            try pixel(bitmap, in: focused, x: -2, y: 11),
            palette.glow.composited(over: palette.window),
            "focus glow"
        )
    }

    @Test(arguments: Scheme.allCases)
    func listCardTileAndSwatchFills(scheme: Scheme) throws {
        let list = ListPanel(
            [
                .row(ListRow(id: 0, title: "Top", check: .on)),
                .row(ListRow(id: 1, title: "Bottom", check: .off)),
            ],
            label: "Position"
        )
        list.interactionOverride = []
        list.highlightedID = 0
        let surface = PanelSurface(content: list)
        surface.frame = NSRect(x: 10, y: 80, width: 180, height: surface.fittingSize.height)
        let folder = ListPanel(
            [.row(ListRow(id: 0, title: "Docs")), .row(ListRow(id: 1, title: "Mail"))],
            label: "Folder",
            highlight: .hover
        )
        folder.interactionOverride = []
        folder.highlightedID = 1
        let folderSurface = PanelSurface(content: folder)
        folderSurface.frame = NSRect(x: 210, y: 80, width: 180, height: folderSurface.fittingSize.height)
        let toggle = Switch(label: "Compact tabs", isOn: true)
        let card = Card(rows: [SettingsRow("Compact tabs", accessory: toggle), SettingsRow("Pinned tabs")])
        card.frame = NSRect(x: 410, y: 20, width: 260, height: 121)
        let tile = Tile("Docs", leading: .letter("Docs", .green))
        tile.interactionOverride = []
        tile.frame = NSRect(x: 10, y: 4, width: 120, height: 64)
        let picker = SwatchPicker(label: "Accent", selected: .orange)
        picker.frame = NSRect(x: 160, y: 30, width: 180, height: 20)
        let (bitmap, theme) = try render(
            scheme,
            size: NSSize(width: 690, height: 160),
            [surface, folderSurface, card, tile, picker]
        )
        let palette = theme.palette
        expectClose(try pixel(bitmap, in: surface, x: 3, y: 20), palette.raised, "surface")
        expectClose(try pixel(bitmap, in: surface, x: 0, y: 20), palette.outline, "surface ring")
        // The first row starts 6 in and is 28 high; the second is not highlighted.
        expectClose(try pixel(bitmap, in: surface, x: 10, y: 10), palette.accent, "accent highlight")
        expectClose(try pixel(bitmap, in: surface, x: 10, y: 38), palette.raised, "plain row")
        expectClose(try pixel(bitmap, in: folderSurface, x: 10, y: 38), palette.hover, "hover highlight")
        expectClose(try pixel(bitmap, in: card, x: 6, y: 20), palette.card, "card")
        expectClose(try pixel(bitmap, in: card, x: 0, y: 20), palette.border, "card ring")
        // The rule between two rows of 60.
        expectClose(try pixel(bitmap, in: card, x: 100, y: 60), palette.border, "card rule")
        expectClose(try pixel(bitmap, in: tile, x: 6, y: 32), palette.tile, "tile")
        // Swatches are 32 apart. The chosen one has a ring 2 out and 2 wide in its own colour.
        expectClose(try pixel(bitmap, in: picker, x: 10, y: 10), palette.accent, "blue swatch")
        expectClose(try pixel(bitmap, in: picker, x: 42, y: 10), theme.hue(.orange).solid, "orange swatch")
        expectClose(try pixel(bitmap, in: picker, x: 29, y: 10), theme.hue(.orange).solid, "chosen ring")
        expectClose(try pixel(bitmap, in: picker, x: 61, y: 10), palette.window, "no ring on the next swatch")
    }

    @Test(arguments: Scheme.allCases)
    func aScrolledListIsCutOffAtItsSurface(scheme: Scheme) throws {
        let list = ListPanel(
            (0..<60).map { (index: Int) -> ListItem in .row(ListRow(id: index, title: "Row \(index + 1)")) },
            label: "Long list"
        )
        list.interactionOverride = []
        let surface = PanelSurface(content: list)
        surface.frame = NSRect(x: 20, y: 20, width: 240, height: 300)
        surface.layoutSubtreeIfNeeded()
        // The first row is highlighted and scrolled so its top eight points are past the edge.
        list.highlightedID = 0
        list.scrollOffset = 14
        let (bitmap, theme) = try render(scheme, size: NSSize(width: 280, height: 360), [surface])
        let palette = theme.palette
        // Above the surface only its faint shadow shows; a row drawn past the edge would show the accent.
        let above = try pixel(bitmap, in: surface, x: 20, y: -4)
        #expect(delta(above, palette.window) <= 8, "above the surface: \(above)")
        #expect(delta(above, palette.accent) > 60, "above the surface: \(above)")
        // Sampled left of the title, whose glyph edges depend on the host's text rendering.
        expectClose(try pixel(bitmap, in: surface, x: 12, y: 3), palette.accent, "the row's shown part")
        expectClose(try pixel(bitmap, in: surface, x: 0, y: 100), palette.outline, "ring over the rows")
        // The thumb is 3 wide, 2 in from the trailing edge, from 8 to 59 down at this offset.
        expectClose(
            try pixel(bitmap, in: surface, x: 236, y: 30),
            ListPanelStyle.indicator(theme),
            "indicator"
        )
        expectClose(try pixel(bitmap, in: surface, x: 236, y: 120), palette.raised, "track under the thumb")
    }

    /// How many pixels of a square part of a view differ from a colour by more than a little. The
    /// part is given from the view's top left corner.
    private func marks(
        _ bitmap: NSBitmapImageRep,
        in view: NSView,
        x: CGFloat,
        y: CGFloat,
        side: CGFloat,
        on fill: RGBA
    ) throws -> Int {
        var count = 0
        for dx in 0..<Int(side) {
            for dy in 0..<Int(side) {
                let found = try pixel(bitmap, in: view, x: x + CGFloat(dx), y: y + CGFloat(dy))
                if delta(found, fill) > 8 { count += 1 }
            }
        }
        return count
    }

    @Test(arguments: Scheme.allCases)
    func menuItemFillsAndMarks(scheme: Scheme) throws {
        func item(
            _ title: String,
            checked: Bool = false,
            enabled: Bool = true,
            opens: Bool = false
        ) -> MenuElement {
            .item(
                MenuItem(
                    id: title,
                    title: title,
                    isChecked: checked,
                    isEnabled: enabled,
                    submenu: opens ? [.item(MenuItem(id: 0, title: "Inner"))] : nil
                )
            )
        }
        // Four rows of 28 under an inset of 6: highlighted and checked, plain, disabled and checked,
        // and one that opens a menu.
        let menu = MenuView(
            [
                item("Pinned", checked: true), item("Open"), item("Muted", checked: true, enabled: false),
                item("More", opens: true),
            ],
            label: "Tab"
        )
        menu.highlightedID = "Pinned"
        let surface = PanelSurface(content: menu)
        surface.frame = NSRect(x: 10, y: 10, width: 200, height: surface.fittingSize.height)
        // The same menu with the highlight put on its disabled item.
        let other = MenuView([item("Open"), item("Muted", enabled: false)], label: "Tab")
        other.highlightedID = "Muted"
        let otherSurface = PanelSurface(content: other)
        otherSurface.frame = NSRect(x: 230, y: 10, width: 200, height: otherSurface.fittingSize.height)
        let (bitmap, theme) = try render(
            scheme,
            size: NSSize(width: 440, height: surface.frame.height + 20),
            [surface, otherSurface]
        )
        let palette = theme.palette
        func look(_ state: MenuItemState) -> MenuItemAppearance { MenuStyle.resolve(state, theme) }

        // Each row's fill, four points into the row and clear of its check, at mid height.
        let rows = [6, 34, 62, 90].map { CGFloat($0) }
        expectClose(
            try pixel(bitmap, in: surface, x: 10, y: rows[0] + 14),
            look(MenuItemState(isHighlighted: true, isChecked: true)).fill,
            "highlighted item"
        )
        #expect(look(MenuItemState(isHighlighted: true)).fill == palette.accent)
        for (index, name) in [(1, "plain"), (2, "disabled"), (3, "submenu")] {
            expectClose(try pixel(bitmap, in: surface, x: 10, y: rows[index] + 14), palette.raised, name)
        }
        // A disabled item shows no highlight even where the highlight is put on it.
        expectClose(try pixel(bitmap, in: otherSurface, x: 10, y: 34 + 14), palette.raised, "disabled")
        expectClose(try pixel(bitmap, in: otherSurface, x: 10, y: 6 + 14), palette.raised, "plain")

        // The check is 14 wide after the row's padding of 10, centred in the row. Checked rows have
        // marks there on their fill and the others have none, highlighted, plain or disabled.
        let fills = [palette.accent, palette.raised, palette.raised, palette.raised]
        let checks = try rows.indices.map {
            try marks(bitmap, in: surface, x: 16, y: rows[$0] + 7, side: 14, on: fills[$0])
        }
        #expect(checks[0] > 0 && checks[2] > 0, "\(checks)")
        #expect(checks[1] == 0 && checks[3] == 0, "\(checks)")
        // The mark of an item that opens a menu is 12 wide before the padding at the end.
        let ends = try rows.indices.map {
            try marks(bitmap, in: surface, x: 200 - 16 - 12, y: rows[$0] + 8, side: 12, on: fills[$0])
        }
        #expect(ends[3] > 0, "\(ends)")
        #expect(ends[0] == 0 && ends[1] == 0 && ends[2] == 0, "\(ends)")
    }

    @Test(arguments: Scheme.allCases)
    func statusPillFill(scheme: Scheme) throws {
        // A line too long for the pill, so it is cut and the text runs to the trailing padding.
        let pill = StatusPill(
            prefix: "https://",
            primary: "example.org",
            tail: "/guides/layout/level-2/sections/track-sizing"
        )
        pill.frame = NSRect(x: 20, y: 18, width: (pill.fittingSize.width * 0.75).rounded(), height: 24)
        let (bitmap, theme) = try render(scheme, size: NSSize(width: 360, height: 60), [pill])
        // In the padding before the first run and after the last, half way up.
        expectClose(try pixel(bitmap, in: pill, x: 5, y: 12), theme.palette.surface, "status pill start")
        expectClose(
            try pixel(bitmap, in: pill, x: pill.frame.width - 5, y: 12),
            theme.palette.surface,
            "status pill end"
        )
    }

    @Test func aSubtreeCanShowTheOtherScheme() throws {
        // Dark and light halves in one window, as the gallery shows them.
        let halves = Scheme.allCases.map { scheme in
            let half = ThemeRoot(frame: NSRect(x: scheme == .dark ? 0 : 120, y: 0, width: 120, height: 60))
            half.appearance = scheme.appearance
            half.addSubview(Backdrop(frame: half.bounds))
            let button = Button("Go", kind: .primary)
            button.frame = NSRect(x: 10, y: 14, width: 100, height: 32)
            half.addSubview(button)
            return half
        }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        for half in halves { host.addSubview(half) }
        let bitmap = try #require(Offscreen.bitmap(of: host))
        expectClose(try #require(bitmap.rgba(x: 16, y: 30)), RGBA(0x7C9CFF), "dark accent")
        expectClose(try #require(bitmap.rgba(x: 136, y: 30)), RGBA(0x3457D5), "light accent")
        expectClose(try #require(bitmap.rgba(x: 4, y: 4)), RGBA(0x18191C), "dark window")
        expectClose(try #require(bitmap.rgba(x: 124, y: 4)), RGBA(0xE8E9EC), "light window")
    }
}

/// Fills its bounds with the window colour of the theme.
private final class Backdrop: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = interfaceTheme.palette.window.cgColor }
}
