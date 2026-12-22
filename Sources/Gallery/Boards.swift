import AppKit
import Interface

@MainActor
extension Board {
    /// Colour, type and shape tokens.
    static func tokens(_ canvas: Canvas) {
        let theme = canvas.interfaceTheme
        canvas.title(
            theme.scheme == .dark ? "Dark colours and the six hues" : "Light colours and the six hues"
        )

        func grid(_ cells: [(name: String, detail: String, sample: NSView)], columns: Int) {
            let gap: CGFloat = 10
            let width = ((canvas.contentWidth - CGFloat(columns - 1) * gap) / CGFloat(columns)).rounded(.down)
            for (index, cell) in cells.enumerated() {
                let column = CGFloat(index % columns)
                let x = Canvas.margin + column * (width + gap)
                if index > 0, index % columns == 0 { canvas.space(98) }
                cell.sample.setFrameSize(NSSize(width: width, height: 52))
                canvas.place(cell.sample, x: x, y: canvas.cursor)
                canvas.place(Label(cell.name, style: .labelStrong), x: x - 2, y: canvas.cursor + 58)
                canvas.place(
                    Label(cell.detail, style: .caption, tone: .tertiary),
                    x: x - 2,
                    y: canvas.cursor + 74
                )
            }
            canvas.space(108)
        }

        canvas.section("Palette")
        grid(
            theme.palette.named.indices.map { index in
                let token = theme.palette.named[index]
                let sample = Swatch(radius: 8, ring: { $0.palette.outline }) { $0.palette.named[index].color }
                // The glow is translucent, so it is seen over the backdrop.
                canvas.probe("palette." + token.name, sample, at: NSPoint(x: 20, y: 26), measuresSize: false)
                {
                    $0.palette.named[index].color.composited(over: $0.palette.window)
                }
                return (token.name, token.color.description, sample)
            },
            columns: 7
        )

        canvas.section("Hues")
        grid(
            Hue.allCases.map { hue in
                let sample = Swatch(radius: 8) { $0.hue(hue).solid }
                canvas.probe("hue.\(hue)", sample, at: NSPoint(x: 20, y: 26)) { $0.hue(hue).solid }
                return ("\(hue)", theme.hue(hue).solid.description, sample)
            },
            columns: 6
        )

        canvas.section("Type: system font, line height 1.3")
        let samples: [(TextStyle, String)] = [
            (.title, "Title 28"), (.heading, "Heading 15"), (.large, "Large 14"), (.body, "Body 13"),
            (.compact, "Compact 12.5"), (.label, "Label 12"), (.caption, "Caption 11.5"),
        ]
        canvas.row(samples.map { Label($0.1, style: $0.0) }, gap: 12)
        canvas.row(
            [
                Label("Body strong 13", style: .bodyStrong),
                Label("Compact strong 12.5", style: .compactStrong),
                Label("Label strong 12", style: .labelStrong),
                Label("Caption strong 11.5", style: .captionStrong),
            ],
            gap: 12
        )
        canvas.row(
            Label.Tone.allCases.map { Label("\($0)".capitalized, style: .body, tone: $0) },
            gap: 12
        )

        canvas.section("Shape")
        let radii: [(CGFloat, String)] = [
            (Radius.item, "6 item"), (Radius.tab, "7 tab"), (Radius.control, "8 control"),
            (Radius.field, "9 field"), (Radius.menu, "10 menu"), (Radius.card, "12 card"),
        ]
        canvas.row(
            radii.map { radius, _ in
                let sample = Swatch(radius: radius, ring: { $0.palette.outline }) { $0.palette.surface }
                sample.setFrameSize(NSSize(width: 40, height: 40))
                return sample
            },
            gap: 24,
            captions: radii.map(\.1)
        )
    }

    /// Buttons, icon buttons, icons and rules.
    static func buttons(_ canvas: Canvas) {
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")

        canvas.section("Buttons: primary, secondary, quiet, destructive, disabled")
        let unavailable = Button("Unavailable")
        unavailable.isEnabled = false
        let kinds: [(Button, String)] = [
            (Button("Save changes", kind: .primary), "primary"),
            (Button("Import bookmarks"), "secondary"),
            (Button("Cancel", kind: .quiet), "quiet"),
            (Button("Clear history", kind: .destructive), "destructive"),
            (unavailable, "disabled"),
        ]
        canvas.row(kinds.map(\.0))
        canvas.probe("button.primary", kinds[0].0, at: NSPoint(x: 6, y: 16)) { $0.palette.accent }
        canvas.probe("button.secondary", kinds[1].0, at: NSPoint(x: 6, y: 16)) { $0.palette.surface }
        canvas.probe("button.destructive", kinds[3].0, at: NSPoint(x: 6, y: 16)) { $0.palette.danger }
        canvas.probe("button.disabled", unavailable, at: NSPoint(x: 6, y: 16)) { $0.palette.surface }

        canvas.section("States: rest, hover, pressed, focused, disabled")
        let states: [(String, InteractionOverride)] = [
            ("Rest", []), ("Hover", .hovered), ("Pressed", .pressed), ("Focused", .focused),
            ("Disabled", .disabled),
        ]
        for kind in Button.Kind.allCases {
            canvas.row(
                states.map { name, interaction in
                    let button = Button(name, kind: kind)
                    button.interactionOverride = interaction
                    button.setFrameSize(NSSize(width: 96, height: button.fittingSize.height))
                    if interaction == .hovered {
                        canvas.probe("button.\(kind).hover", button, at: NSPoint(x: 6, y: 16)) {
                            ButtonStyle.resolve(ButtonState(kind: kind, interaction: .hovered), $0).fill
                                .composited(over: $0.palette.window)
                        }
                    }
                    return button
                },
                gap: 14,
                below: 12
            )
        }
        canvas.space(8)

        canvas.section("Sizes: 32, 28, 24")
        canvas.row([
            Button("Regular", size: .regular), Button("Medium", size: .medium), Button("Small", size: .small),
            Button("Regular", kind: .primary, size: .regular),
            Button("Medium", kind: .primary, size: .medium),
            Button("Small", kind: .primary, size: .small),
        ])

        canvas.section("Toolbar buttons: rest, hover, on, disabled, pressed, focused")
        func tool(_ name: String, _ interaction: InteractionOverride, on: Bool = false) -> IconButton {
            let button = IconButton(.sidebar, label: "Side panel, " + name)
            button.interactionOverride = interaction
            button.isOn = on
            return button
        }
        let tools = [
            tool("rest", []), tool("hover", .hovered), tool("on", [], on: true), tool("disabled", .disabled),
            tool("pressed", .pressed), tool("focused", .focused),
        ]
        canvas.row(tools, gap: 8)
        canvas.probe("iconButton.hover", tools[1], at: NSPoint(x: 3.5, y: 15)) { $0.palette.hover }
        canvas.probe("iconButton.on", tools[2], at: NSPoint(x: 3.5, y: 15)) { $0.palette.hover }

        canvas.section("Icon button sizes: 30, 28, 24, 22, 18")
        let icons: [Icon] = [.reload, .plus, .star, .plus, .close]
        canvas.row(
            zip(IconButton.Size.allCases, icons).map { size, icon in
                let button = IconButton(icon, label: "\(icon)", size: size)
                button.interactionOverride = .hovered
                return button
            },
            gap: 8
        )

        canvas.section("Icons")
        // As many to a row as the board is wide.
        let perRow = Int((canvas.contentWidth + 18) / (17 + 18))
        for start in stride(from: 0, to: Icon.allCases.count, by: perRow) {
            let chunk = Icon.allCases.dropFirst(start).prefix(perRow)
            canvas.row(chunk.map { IconView($0, side: 17) }, gap: 18, below: 14)
        }
        canvas.space(6)

        canvas.section("Separator")
        let rule = Separator()
        rule.setFrameSize(NSSize(width: canvas.contentWidth, height: SeparatorStyle.thickness))
        canvas.row([rule])
    }

    /// Strip items, group chips and lines, bar items, letter tiles and the spinner.
    static func tabs(_ canvas: Canvas) {
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")

        canvas.section("Tab states")
        func tab(_ title: String, _ hue: Hue, width: CGFloat = 168, _ configure: (TabItem) -> Void = { _ in })
            -> TabItem
        {
            let item = TabItem(title, leading: .letter(title, hue))
            item.interactionOverride = []
            configure(item)
            item.setFrameSize(NSSize(width: width, height: TabItemStyle.height))
            return item
        }
        let hover = tab("Grid layout draft", .blue) { $0.interactionOverride = .hovered }
        let active = tab("Grid layout draft", .blue) { $0.isSelected = true }
        let inactive = tab("Grid layout draft", .blue) {
            $0.isSelected = true
            $0.isWindowActive = false
        }
        canvas.row(
            [tab("Grid layout draft", .blue), hover, active, inactive],
            gap: 16,
            captions: ["Default", "Hover", "Active", "Active, window inactive"]
        )
        canvas.probe("tab.hover", hover, at: NSPoint(x: 4, y: 14)) { $0.palette.hover }
        canvas.probe("tab.active", active, at: NSPoint(x: 4, y: 14)) { $0.palette.surface }
        canvas.row(
            [
                tab("Loading…", .blue) { $0.isLoading = true },
                tab("Music", .pink) { $0.isAudible = true },
                tab("Mail", .purple, width: TabItemStyle.pinnedWidth) { $0.isPinned = true },
                tab("A long title that is cut off at the end", .teal) { $0.isSelected = true },
            ],
            gap: 16,
            captions: ["Loading", "Playing audio", "Pinned", "Truncated"]
        )

        canvas.section("Groups: open, open with the active tab, collapsed")
        /// Lays out one group as the strip does: the chip, its tabs, and the line under all of them.
        func group(_ name: String, _ hue: Hue, count: Int? = nil, tabs: [TabItem], x: CGFloat) -> CGFloat {
            let top = canvas.cursor
            let chip = Pill(name, hue: hue, count: count)
            let rowHeight = tabs.isEmpty ? PillStyle.height : TabItemStyle.height + 4
            let chipSize = chip.fittingSize
            canvas.place(chip, x: x, y: top + ((rowHeight - chipSize.height) / 2).rounded())
            var end = x + chipSize.width
            for (index, item) in tabs.enumerated() {
                canvas.place(item, x: end + (index == 0 ? 4 : 2), y: top + 2)
                end = item.frame.maxX
            }
            let line = GroupLine(hue: hue)
            line.setFrameSize(NSSize(width: end - x, height: GroupLineStyle.thickness))
            canvas.place(line, x: x, y: top + rowHeight)
            canvas.probe("group.\(hue).chip", chip, at: NSPoint(x: 4, y: 11)) {
                $0.hue(hue).tint.composited(over: $0.palette.window)
            }
            canvas.probe("group.\(hue).line", line, at: NSPoint(x: 6, y: 1)) {
                $0.hue(hue).line.composited(over: $0.palette.window)
            }
            return end
        }
        let first = group(
            "Reading",
            .blue,
            tabs: [tab("Grid layout", .blue, width: 140), tab("Flexbox notes", .teal, width: 140)],
            x: Canvas.margin
        )
        canvas.space(5)
        _ = group("Notes", .green, count: 4, tabs: [], x: first + 16)
        canvas.space(TabItemStyle.height + 4 + GroupLineStyle.thickness - 5 + 14)
        _ = group(
            "Work",
            .orange,
            tabs: [
                tab("Fetch standard", .orange, width: 140) { $0.isSelected = true },
                tab("Test results", .green, width: 140),
            ],
            x: Canvas.margin
        )
        canvas.space(TabItemStyle.height + 4 + GroupLineStyle.thickness + 20)

        canvas.section("The six group colours: label chips and solid chips")
        canvas.row(Hue.allCases.map { Pill("\($0)".capitalized, hue: $0) }, gap: 6, below: 8)
        let solids = Hue.allCases.map { Pill("\($0)".capitalized, hue: $0, variant: .solid) }
        canvas.row(solids, gap: 6)
        for (hue, pill) in zip(Hue.allCases, solids) {
            canvas.probe("pill.solid.\(hue)", pill, at: NSPoint(x: 4, y: 11)) { $0.hue(hue).solid }
        }

        canvas.section("Bar items: link, hover, folder, open folder")
        let hot = ItemButton("Docs", leading: .letter("Docs", .green))
        hot.interactionOverride = .hovered
        let open = ItemButton("Standards", leading: .icon(.folder))
        open.isOpen = true
        canvas.row(
            [
                ItemButton("Docs", leading: .letter("Docs", .green)), hot,
                ItemButton("Standards", leading: .icon(.folder)), open,
            ],
            gap: 12
        )
        canvas.probe("item.hover", hot, at: NSPoint(x: 4, y: 12)) { $0.palette.hover }
        canvas.probe("item.open", open, at: NSPoint(x: 4, y: 12)) { $0.palette.hover }

        canvas.section("Letter tiles and the spinner")
        var marks: [NSView] = []
        for (hue, size) in zip(
            Hue.allCases,
            [LetterTile.Size.small, .compact, .regular, .regular, .compact, .small]
        ) {
            let tile = LetterTile("\(hue)", hue: hue, size: size)
            canvas.probe("tile.\(hue)", tile, at: NSPoint(x: 3, y: 3)) { _ in hue.colors(in: .light).solid }
            marks.append(tile)
        }
        let spinner = Spinner()
        spinner.isAnimating = false
        marks.append(spinner)
        canvas.row(marks, gap: 12)
    }
}
