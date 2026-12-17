import AppKit
import Interface

@MainActor
extension Board {
    /// The parts of the start page on the page colour: the search field, favorites, tab group chips,
    /// the Customize button and what shows when there are no favorites.
    static func start(_ canvas: Canvas) {
        let backdrop = Swatch(fill: StartPageStyle.page)
        canvas.place(backdrop, x: 0, y: 0)
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")
        /// A translucent fill as it shows over the page.
        func onPage(_ color: RGBA, _ theme: Theme) -> RGBA {
            color.composited(over: StartPageStyle.page(theme))
        }

        canvas.section("Search field: rest, hovered, focused")
        let states: [(name: String, state: InteractionOverride)] = [
            ("rest", []), ("hovered", .hovered), ("focused", .focused), ("pressed", .pressed),
        ]
        for (name, state) in states.prefix(3) {
            let field = StartSearchField()
            field.interactionOverride = state
            field.setFrameSize(NSSize(width: canvas.contentWidth, height: StartPageStyle.searchHeight))
            canvas.row([field], below: 12)
            canvas.probe("search.\(name)", field, at: NSPoint(x: 8, y: 24), measuresSize: false) {
                StartPageStyle.search(state, $0).fill
            }
        }
        canvas.space(8)

        canvas.section("Favorites: rest, hovered, focused, pressed, and a title cut at the tile's end")
        let width = StartPageStyle.favoriteWidth(inRow: canvas.contentWidth)
        let favorites: [(String, Hue, InteractionOverride)] = [
            ("Docs", .blue, []), ("Mail", .orange, .hovered), ("Calendar", .green, .focused),
            ("Code", .purple, .pressed), ("Standards reference", .teal, []),
        ]
        let tiles = favorites.map { title, hue, state in
            let tile = FavoriteTile(title, address: "https://example.org/", hue: hue)
            tile.interactionOverride = state
            tile.setFrameSize(NSSize(width: width, height: StartPageStyle.tileHeight))
            return tile
        }
        canvas.row(
            tiles,
            gap: StartPageStyle.favoriteGap,
            captions: ["rest", "hovered", "focused", "pressed"]
        )
        for (tile, state) in zip(tiles, favorites.map(\.2)).prefix(4) {
            canvas.probe("favorite.\(tile.title)", tile, at: NSPoint(x: 3, y: 40), measuresSize: false) {
                onPage(StartPageStyle.favorite(state, $0).fill, $0)
            }
            canvas.probe(
                "favorite.\(tile.title).letter",
                tile,
                at: NSPoint(x: width / 2, y: StartPageStyle.tilePadding + 6),
                measuresSize: false
            ) { StartPageStyle.letter(tile.hue, $0).fill }
        }

        canvas.section("Tab group chips: the six hues, then hovered and focused")
        let chipStates: [(String, Hue, InteractionOverride)] =
            Hue.allCases.map { ("\($0)".capitalized, $0, []) } + [
                ("Hovered", .blue, .hovered), ("Focused", .green, .focused),
            ]
        let chips = chipStates.enumerated().map { place, chip in
            let (title, hue, state) = chip
            let view = GroupChip(title, count: place + 1, hue: hue)
            view.interactionOverride = state
            return view
        }
        canvas.row(Array(chips.prefix(6)), gap: StartPageStyle.favoriteGap, below: 10)
        canvas.row(Array(chips.suffix(2)), gap: StartPageStyle.favoriteGap)
        for (chip, state) in zip(chips, chipStates.map(\.2)) {
            canvas.probe("chip.\(chip.title)", chip, at: NSPoint(x: 4, y: 13), measuresSize: false) {
                onPage(StartPageStyle.chip(chip.hue, state, $0).fill, $0)
            }
        }

        canvas.section("Customize: rest, hovered, focused")
        let buttons = [[], .hovered, .focused].map { (state: InteractionOverride) in
            let button = StartCustomizeButton()
            button.interactionOverride = state
            return button
        }
        canvas.row(buttons, gap: 12)
        canvas.probe("customize.hovered", buttons[1], at: NSPoint(x: 4, y: 14), measuresSize: false) {
            StartPageStyle.customize(.hovered, $0).fill
        }

        canvas.section("No favorites yet")
        let empty = StartEmptyState()
        empty.setFrameSize(
            NSSize(width: canvas.contentWidth, height: empty.height(forWidth: canvas.contentWidth))
        )
        canvas.row([empty])

        backdrop.setFrameSize(NSSize(width: canvas.bounds.width, height: canvas.cursor + Canvas.margin + 400))
    }
}
