import AppKit
import Interface

@MainActor
extension Canvas {
    /// Moves the cursor down to a position, when it is above it.
    func advance(to y: CGFloat) { space(max(0, y - cursor)) }

    /// A section heading at a column that is not the first.
    func heading(_ text: String, x: CGFloat, y: CGFloat) {
        place(Label(text, style: .labelStrong, tone: .tertiary), x: x - 2, y: y)
    }

    /// Places a list on a raised surface as a popover shows it, and returns the surface. A list
    /// given less `height` than it needs scrolls.
    @discardableResult
    func surface(
        _ content: NSView,
        kind: PanelSurface.Kind = .menu,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat? = nil,
        height: CGFloat? = nil
    ) -> PanelSurface {
        let surface = PanelSurface(kind, content: content)
        let size = surface.fittingSize
        surface.setFrameSize(NSSize(width: width ?? size.width, height: height ?? size.height))
        place(surface, x: x, y: y)
        surface.layoutSubtreeIfNeeded()
        return surface
    }
}

@MainActor
extension Board {
    /// Text fields, toggles, the segmented control, the slider, the dropdown and the tooltip.
    static func controls(_ canvas: Canvas) {
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")

        canvas.section("Text fields: rest, focused, invalid")
        let fieldWidth = ((canvas.contentWidth - 32) / 3).rounded(.down)
        let rest = TextField(placeholder: "Start page", label: "Home page")
        let focused = TextField("search.example/?q=%s", label: "Search engine address")
        focused.showsFocus = true
        let invalid = TextField("/Volumes/Missing", label: "Download folder")
        invalid.invalidMessage = "This folder does not exist."
        let top = canvas.cursor
        for (index, field) in [rest, focused, invalid].enumerated() {
            let x = Canvas.margin + CGFloat(index) * (fieldWidth + 16)
            canvas.place(Label(field.label, style: .label, tone: .secondary), x: x - 2, y: top)
            field.setFrameSize(NSSize(width: fieldWidth, height: field.fittingSize.height))
            canvas.place(field, x: x, y: top + 22)
        }
        canvas.space(22 + invalid.frame.height + 22)
        // Four points in from the left edge, at mid height of the 32 point field.
        for (name, field) in [("rest", rest), ("focused", focused), ("invalid", invalid)] {
            canvas.probe("field.\(name)", field, at: NSPoint(x: 4, y: 16), measuresSize: false) {
                $0.palette.field
            }
        }
        canvas.probe("field.invalid.ring", invalid, at: NSPoint(x: 0, y: 16), measuresSize: false) {
            $0.palette.danger
        }

        canvas.section("Segmented control: selected, disabled")
        let segments = SegmentedControl(
            ["Light", "Dark", "Match system"],
            label: "Colour mode",
            selectedIndex: 1
        )
        let quiet = SegmentedControl(["Top", "Side", "Bottom"], label: "Position")
        quiet.isEnabled = false
        canvas.row([segments, quiet], gap: 24)
        canvas.probe("segmented.track", segments, at: NSPoint(x: 6, y: 15), measuresSize: false) {
            $0.palette.field
        }

        canvas.section("Switch, the small checkbox, slider")
        func rule() -> Separator {
            let rule = Separator(.vertical)
            rule.setFrameSize(NSSize(width: 1, height: 20))
            return rule
        }
        let on = Switch(label: "Switch, on", isOn: true)
        let off = Switch(label: "Switch, off")
        let checked = CompactCheckbox("Keep on navigation", isChecked: true)
        let unchecked = CompactCheckbox("Keep on navigation")
        let slider = Slider(label: "Page zoom", value: 0.6)
        canvas.row(
            [
                on, off, rule(), checked, unchecked, rule(), slider,
                Label("Page zoom 110%", style: .label, tone: .secondary),
            ],
            gap: 14
        )
        canvas.probe("switch.on", on, at: NSPoint(x: 6, y: 11)) { $0.palette.accent }
        canvas.probe("switch.on.knob", on, at: NSPoint(x: 25, y: 11), measuresSize: false) {
            $0.palette.onAccent
        }
        canvas.probe("switch.off", off, at: NSPoint(x: 30, y: 11)) { $0.palette.track }
        canvas.probe("switch.off.knob", off, at: NSPoint(x: 11, y: 11), measuresSize: false) { _ in .white }
        // Two points inside the box's corner, clear of the mark.
        let corner = NSPoint(x: CompactCheckboxStyle.padding + 2, y: 7)
        canvas.probe("checkbox.checked", checked, at: corner, measuresSize: false) { $0.palette.accent }
        canvas.probe("slider.fill", slider, at: NSPoint(x: 30, y: 9), measuresSize: false) {
            $0.palette.accent
        }
        canvas.probe("slider.track", slider, at: NSPoint(x: 160, y: 9), measuresSize: false) {
            $0.palette.track
        }
        canvas.probe("slider.thumb", slider, at: NSPoint(x: 106, y: 9), measuresSize: false) { _ in .white }

        canvas.section("Toggle states: hover, focused, disabled")
        func toggles(_ interaction: InteractionOverride) -> [NSView] {
            let views: [KitControl] = [
                Switch(label: "Switch", isOn: true), Switch(label: "Switch"),
                CompactCheckbox("Checkbox", isChecked: true), CompactCheckbox("Checkbox"),
            ]
            for view in views { view.interactionOverride = interaction }
            return views
        }
        let low = Slider(label: "Volume", value: 0.25)
        low.interactionOverride = .disabled
        low.setFrameSize(NSSize(width: 100, height: 18))
        canvas.row(toggles(.hovered) + [rule()] + toggles(.focused), gap: 12, below: 14)
        canvas.row(toggles(.disabled) + [rule(), low], gap: 12)

        canvas.section("Dropdown: rest, open, disabled")
        let positions = ["Top", "Side panel", "Bottom", "Hidden"]
        let closed = Dropdown(positions, label: "Bookmarks position")
        let open = Dropdown(positions, label: "Bookmarks position")
        open.showsOpen = true
        let fixed = Dropdown(positions, label: "Bookmarks position", selectedIndex: 3)
        fixed.isEnabled = false
        canvas.row([closed, open, fixed], gap: 16)
        canvas.probe("dropdown.rest", closed, at: NSPoint(x: 4, y: 15), measuresSize: false) {
            $0.palette.field
        }
        canvas.probe("dropdown.open.ring", open, at: NSPoint(x: 0, y: 15), measuresSize: false) {
            $0.palette.accent
        }

        canvas.section("Tooltip")
        let tip = canvas.surface(
            TooltipView("Reload", shortcut: "⌘R"),
            kind: .tooltip,
            x: Canvas.margin,
            y: canvas.cursor
        )
        canvas.probe("tooltip", tip, at: NSPoint(x: 4, y: 4), measuresSize: false) { $0.palette.raised }
        canvas.space(tip.frame.height + 28)

        canvas.section("Buttons with tooltips: rest the pointer on one in the gallery window")
        let back = IconButton(.back, label: "Back", shortcut: "⌘[")
        let forward = IconButton(.forward, label: "Forward", shortcut: "⌘]")
        let reload = IconButton(.reload, label: "Reload", shortcut: "⌘R")
        reload.interactionOverride = .hovered
        let downloads = IconButton(.download, label: "Downloads", help: "Downloads are not available yet")
        downloads.isEnabled = false
        let importer = Button("Import bookmarks", size: .medium)
        importer.help = "From a file another browser saved"
        canvas.row([back, forward, reload, downloads, importer], gap: 4, below: 0)
        // The hovered button with its tooltip where the kit opens it: centred under it, six below.
        let shown = canvas.surface(
            TooltipView(reload.label, shortcut: reload.shortcut),
            kind: .tooltip,
            x: Canvas.margin,
            y: canvas.cursor
        )
        shown.setFrameOrigin(
            NSPoint(
                x: (reload.frame.midX - shown.frame.width / 2).rounded(),
                y: reload.frame.maxY + TooltipStyle.gap
            )
        )
        canvas.probe("tooltip.button", shown, at: NSPoint(x: 4, y: 4), measuresSize: false) {
            $0.palette.raised
        }
        canvas.probe("tooltip.hovered", reload, at: NSPoint(x: 3.5, y: 15), measuresSize: false) {
            $0.palette.hover
        }
        canvas.space(TooltipStyle.gap + shown.frame.height + 28)

        statusPills(canvas)
    }

    /// Menus, a dropdown's list, address suggestions and a folder's list on their raised surfaces.
    static func menus(_ canvas: Canvas) {
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")
        let column = ((canvas.contentWidth - 24) / 2).rounded(.down)
        let right = Canvas.margin + column + 24
        let top = canvas.cursor

        func item(
            _ title: String,
            _ shortcut: String? = nil,
            value: String? = nil,
            checked: Bool = false,
            enabled: Bool = true,
            opens: [MenuElement]? = nil
        ) -> MenuElement {
            .item(
                MenuItem(
                    id: title,
                    title: title,
                    trailing: value,
                    shortcut: shortcut,
                    isChecked: checked,
                    isEnabled: enabled,
                    submenu: opens
                )
            )
        }

        // The menu of the highlighted item is open beside it, as the pointer or the Right arrow
        // opens it: a checked item, a disabled one and a menu of its own.
        let bookmarks = [
            item("Bookmark this page", "⌘D"), item("Show bookmarks bar", checked: true),
            item("Show side panel", "⇧⌘B"), .separator,
            item("Other bookmarks", opens: []), item("Import bookmarks", enabled: false),
        ]
        canvas.heading("Window menu, with the menu of an item open", x: Canvas.margin, y: top)
        let window = MenuView(
            [
                item("New tab", "⌘T"), item("New window", "⌘N"), item("New tab group", "⌥⌘G"), .separator,
                item("Bookmarks", opens: bookmarks), item("History", "⌘Y"), item("Downloads", "⌥⌘L"),
                .separator,
                item("Find in page", "⌘F"), item("Zoom", value: "100%", opens: []), .separator,
                item("Settings", "⌘,"),
            ],
            label: "Window menu"
        )
        window.highlightedID = "Bookmarks"
        let windowSurface = canvas.surface(window, x: Canvas.margin, y: top + 24, width: column)
        canvas.probe("menu.surface", windowSurface, at: NSPoint(x: 3, y: 20), measuresSize: false) {
            $0.palette.raised
        }
        // The highlighted row is the fifth: three rows and a separator come before it.
        let highlighted: CGFloat = 6 + 3 * 28 + 9
        canvas.probe(
            "menu.highlight",
            windowSurface,
            at: NSPoint(x: 10, y: highlighted + 14),
            measuresSize: false
        ) { $0.palette.accent }
        canvas.probe("menu.ring", windowSurface, at: NSPoint(x: 0, y: 40), measuresSize: false) {
            $0.palette.outline
        }
        // An item at rest is the surface: the first row, clear of its title.
        canvas.probe("menu.item.rest", windowSurface, at: NSPoint(x: 10, y: 6 + 14), measuresSize: false) {
            $0.palette.raised
        }

        // The open menu's first item is level with the item it belongs to.
        let submenu = MenuView(bookmarks, label: "Bookmarks")
        let submenuSurface = canvas.surface(
            submenu,
            x: windowSurface.frame.maxX + MenuStyle.submenuGap,
            y: windowSurface.frame.minY + highlighted - 6
        )
        canvas.probe("menu.submenu.surface", submenuSurface, at: NSPoint(x: 3, y: 20), measuresSize: false) {
            $0.palette.raised
        }
        canvas.probe("menu.submenu.ring", submenuSurface, at: NSPoint(x: 0, y: 40), measuresSize: false) {
            $0.palette.outline
        }
        // The last row is disabled: it has no fill of its own. Three rows, a separator and a row
        // come before it.
        let disabled: CGFloat = 6 + 3 * 28 + 9 + 28
        canvas.probe(
            "menu.item.disabled",
            submenuSurface,
            at: NSPoint(x: 10, y: disabled + 14),
            measuresSize: false
        ) { $0.palette.raised }

        let second = max(windowSurface.frame.maxY, submenuSurface.frame.maxY) + 20
        canvas.heading("Tab context menu", x: Canvas.margin, y: second)
        let tab = MenuView(
            [
                item("Reload tab", "⌘R"), item("Duplicate tab"), item("Pin tab"),
                item("Add to group", opens: []), item("Move to new window"), .separator,
                item("Close tab", "⌘W"), item("Close other tabs", enabled: false),
            ],
            label: "Tab menu"
        )
        let tabSurface = canvas.surface(tab, x: Canvas.margin, y: second + 24, width: column)

        var y = second
        canvas.heading("Dropdown, open", x: right, y: y)
        y += 24
        let positions = ["Top", "Side panel", "Bottom", "Hidden"]
        let dropdown = Dropdown(positions, label: "Bookmarks position")
        dropdown.showsOpen = true
        dropdown.setFrameSize(NSSize(width: column, height: dropdown.fittingSize.height))
        canvas.place(dropdown, x: right, y: y)
        y += dropdown.frame.height + 8
        let options = ListPanel(
            positions.enumerated().map { index, title in
                .row(ListRow(id: index, title: title, check: index == 0 ? .on : .off))
            },
            label: "Bookmarks position"
        )
        options.highlightedID = 0
        let optionSurface = canvas.surface(options, x: right, y: y, width: column)
        canvas.probe("dropdown.option", optionSurface, at: NSPoint(x: 10, y: 6 + 4), measuresSize: false) {
            $0.palette.accent
        }

        canvas.advance(to: max(tabSurface.frame.maxY, optionSurface.frame.maxY) + 24)

        canvas.section("Address field, focused, with suggestions")
        let chrome = FieldChrome(radius: Radius.field)
        chrome.isFocused = true
        chrome.setFrameSize(NSSize(width: canvas.contentWidth, height: 34))
        canvas.place(chrome, x: Canvas.margin, y: canvas.cursor)
        let glass = IconView(.search, side: 15)
        canvas.place(glass, x: Canvas.margin + 10, y: canvas.cursor + 10)
        let typed = Label("grid", style: .body)
        canvas.place(typed, x: Canvas.margin + 33 - 2, y: canvas.cursor + 9)
        canvas.probe("address.field", chrome, at: NSPoint(x: 5, y: 5), measuresSize: false) {
            $0.palette.field
        }
        canvas.space(34 + 8)
        let suggestions = ListPanel(
            [
                .row(
                    ListRow(
                        id: 0,
                        title: "Grid layout draft",
                        leading: .icon(.tabs),
                        detail: "example.org/css/grid-layout",
                        trailing: "Open tab"
                    )
                ),
                .row(
                    ListRow(
                        id: 1,
                        title: "Grid layout",
                        leading: .icon(.bookmark),
                        detail: "example.org/css/grid",
                        trailing: "Bookmark"
                    )
                ),
                .row(
                    ListRow(
                        id: 2,
                        title: "grid template areas",
                        leading: .icon(.search),
                        detail: "Search the web",
                        trailing: "Search"
                    )
                ),
            ],
            label: "Suggestions",
            density: .suggestion
        )
        suggestions.highlightedID = 0
        let suggestionSurface = canvas.surface(
            suggestions,
            x: Canvas.margin,
            y: canvas.cursor,
            width: canvas.contentWidth
        )
        canvas.probe(
            "suggestion.highlight",
            suggestionSurface,
            at: NSPoint(x: 10, y: 6 + 5),
            measuresSize: false
        ) { $0.palette.accent }
        canvas.space(suggestionSurface.frame.height + 28)

        canvas.section("Folder list, with the hover highlight")
        let folder = ListPanel(
            [
                .row(ListRow(id: 0, title: "Grid layout", leading: .letter("Grid layout", .blue))),
                .row(ListRow(id: 1, title: "Fetch standard", leading: .letter("Fetch standard", .orange))),
                .row(ListRow(id: 2, title: "Test results", leading: .letter("Test results", .green))),
                .separator,
                .row(ListRow(id: 3, title: "Drafts", leading: .icon(.folder), showsDisclosure: true)),
                .separator,
                .row(ListRow(id: 4, title: "Open all in a tab group")),
            ],
            label: "Standards",
            highlight: .hover,
            semantics: .menu
        )
        folder.highlightedID = 1
        let folderSurface = canvas.surface(folder, x: Canvas.margin, y: canvas.cursor, width: 248)
        canvas.probe("folder.hover", folderSurface, at: NSPoint(x: 10, y: 6 + 28 + 5), measuresSize: false) {
            $0.palette.hover
        }
        canvas.space(folderSurface.frame.height + 36)

        canvas.section("Long lists: 60 rows in 300 points scroll inside their surface")
        let longTop = canvas.cursor
        let height: CGFloat = 300
        canvas.heading("A folder, scrolled with the wheel", x: Canvas.margin, y: longTop)
        canvas.heading("Options, the highlight moved down by keys", x: right, y: longTop)
        let groups = ["Reading", "Work", "Notes", "Drafts", "Recipes", "Travel"]
        let pages: [ListItem] = (0..<60).map { (index: Int) -> ListItem in
            let title = "\(groups[index % groups.count]) \(index / groups.count + 1)"
            return .row(ListRow(id: index, title: title, leading: .letter(title, Hue.allCases[index % 6])))
        }
        let longFolder = ListPanel(pages, label: "A long folder", highlight: .hover, semantics: .menu)
        let longFolderSurface = canvas.surface(
            longFolder,
            x: Canvas.margin,
            y: longTop + 24,
            width: column,
            height: height
        )
        longFolder.scrollOffset = 600
        // The pointer rests on a row the wheel brought into view.
        longFolder.highlightedID = 25
        let choices: [ListItem] = (0..<60).map { (index: Int) -> ListItem in
            .row(ListRow(id: index, title: "Option \(index + 1)", check: index == 0 ? .on : .off))
        }
        let longOptions = ListPanel(choices, label: "A long list of options")
        let optionsSurface = canvas.surface(
            longOptions,
            x: right,
            y: longTop + 24,
            width: column,
            height: height
        )
        for _ in 0...44 { longOptions.moveHighlight(by: 1) }

        /// The middle of a row, down from the top of its surface.
        func middle(of row: Int, in list: ListPanel) -> CGFloat {
            height - (list.frame(ofRow: row)?.midY ?? 0)
        }
        canvas.probe(
            "long.hover",
            longFolderSurface,
            at: NSPoint(x: 10, y: middle(of: 25, in: longFolder)),
            measuresSize: false
        ) { $0.palette.hover }
        canvas.probe(
            "long.option",
            optionsSurface,
            at: NSPoint(x: 10, y: middle(of: 44, in: longOptions)),
            measuresSize: false
        ) { $0.palette.accent }
        // The thumb is three wide, two in from the trailing edge, along a track inset like the rows.
        let inset = ListPanelStyle.inset
        if let thumb = ListScrolling.thumb(
            offset: longFolder.scrollOffset,
            content: longFolder.fittingSize.height,
            viewport: height,
            track: height - 2 * inset,
            minimumLength: ListPanelStyle.indicatorMinimumLength
        ) {
            canvas.probe(
                "long.indicator",
                longFolderSurface,
                at: NSPoint(
                    x: column - ListPanelStyle.indicatorMargin - 2,
                    y: inset + thumb.top + thumb.length / 2
                ),
                measuresSize: false
            ) { ListPanelStyle.indicator($0) }
        }
        canvas.space(24 + height + 36)
    }

    /// The rows of a settings page: section headings, cards, rows and the controls they carry, laid out
    /// by the column the settings page uses.
    static func settings(_ canvas: Canvas) {
        let theme = canvas.interfaceTheme
        let backdrop = Swatch(fill: SettingsPageStyle.background)
        canvas.place(backdrop, x: 0, y: 0)

        let mode = SegmentedControl(
            ["Light", "Dark", "Match system"],
            label: "Colour mode",
            selectedIndex: theme.scheme == .dark ? 1 : 0
        )
        let accent = SwatchPicker(label: "Accent colour", selected: theme.accent)
        let full = Switch(label: "Show the full address", isOn: true)
        let searchItems: [Dropdown.Option] = [
            Dropdown.Option("Brave", trailing: "search.brave.com"),
            Dropdown.Option("Kagi", trailing: "kagi.com"),
            Dropdown.Option("DuckDuckGo", trailing: "duckduckgo.com"),
            Dropdown.Option("Google", trailing: "google.com"),
            Dropdown.Option("Bing", trailing: "bing.com"),
            Dropdown.Option("Yep", trailing: "yep.com"),
            Dropdown.Option("Yahoo", trailing: "search.yahoo.com"),
            Dropdown.Option("Perplexity", trailing: "perplexity.ai"),
            Dropdown.Option("Qwant", trailing: "qwant.com"),
            Dropdown.Option("Marginalia", trailing: "marginalia-search.com"),
            Dropdown.Option("Custom", separatedBefore: true),
            Dropdown.Option("Off"),
        ]
        let searchEngine = Dropdown(items: searchItems, label: "Search engine", selectedIndex: 0)
        let searchField = TextField(
            "https://search.brave.com/search?q=%s",
            placeholder: "search.example/?q=%s",
            label: "Search address"
        )
        let column = SettingsColumn(
            title: "Appearance",
            groups: [
                (
                    "Theme",
                    [
                        SettingsRow(
                            "Colour mode",
                            help: "Applies to the window, menus and built-in pages.",
                            accessory: mode
                        ),
                        SettingsRow(
                            "Accent colour",
                            help: "Used for focus rings, selection and primary buttons.",
                            accessory: accent
                        ),
                    ]
                ),
                (
                    "Toolbar",
                    [
                        SettingsRow(
                            "Bookmarks position",
                            help: "Show bookmarks under the toolbar, in the side panel or along the bottom.",
                            accessory: Dropdown(
                                ["Top", "Side panel", "Bottom", "Hidden"],
                                label: "Bookmarks position"
                            )
                        ),
                        SettingsRow(
                            "Show the full address",
                            help: "Off shows only the site name until the field has focus.",
                            accessory: full
                        ),
                        SettingsRow(
                            "Compact tabs",
                            help: "Shrink tabs to their icon when the tab strip is full.",
                            accessory: Switch(label: "Compact tabs")
                        ),
                    ]
                ),
                (
                    "Tab groups",
                    [
                        SettingsRow(
                            "Show group labels",
                            help: "Off shows a coloured line only.",
                            accessory: Switch(label: "Show group labels", isOn: true)
                        ),
                        SettingsRow(
                            "New tab opens",
                            help: "Where a tab opened from a grouped tab goes.",
                            accessory: Dropdown(
                                ["In the same group", "At the end of the strip"],
                                label: "New tab opens"
                            )
                        ),
                    ]
                ),
                (
                    "Search engine",
                    [
                        SettingsRow(
                            "Search engine",
                            help: "Choose a preset or enter a custom search address below.",
                            accessory: searchEngine
                        ),
                        SettingsRow(
                            "Search address",
                            help:
                                "%s is replaced by what you type in the address field. Leave it empty to turn "
                                + "search suggestions off.",
                            accessory: GalleryFieldColumn(searchField)
                        ),
                    ]
                ),
            ]
        )
        let bottom = column.arrange(left: Canvas.margin, top: 0, width: canvas.contentWidth)
        column.frame = NSRect(x: 0, y: canvas.cursor, width: canvas.bounds.width, height: bottom)
        canvas.addSubview(column)
        canvas.space(bottom + SettingsPageStyle.sectionGap)

        let themeCard = column.groups[0].card
        canvas.probe("card", themeCard, at: NSPoint(x: 6, y: 30), measuresSize: false) { $0.palette.card }
        canvas.probe("card.ring", themeCard, at: NSPoint(x: 0, y: 30), measuresSize: false) {
            $0.palette.border
        }
        canvas.probe("card.rule", themeCard, at: NSPoint(x: 40, y: 60), measuresSize: false) {
            $0.palette.border
        }
        // Six points into the selected segment: the first in the light scheme, the second in the dark one.
        let light = SegmentedControl(["Light"], label: "Light").fittingSize.width
        canvas.probe(
            "segment.selected",
            mode,
            at: NSPoint(x: theme.scheme == .dark ? light + 6 : 8, y: 15),
            measuresSize: false
        ) { $0.palette.surface }
        canvas.probe("swatch.selected", accent, at: NSPoint(x: 10, y: 10), measuresSize: false) {
            Theme.resolve(scheme: $0.scheme, accent: theme.accent).palette.accent
        }
        canvas.probe("swatch.orange", accent, at: NSPoint(x: 42, y: 10), measuresSize: false) {
            $0.hue(.orange).solid
        }
        canvas.probe("settings.switch", full, at: NSPoint(x: 6, y: 11), measuresSize: false) {
            $0.palette.accent
        }

        let header = SectionHeader("Group colour: the six hues")
        header.setFrameSize(NSSize(width: canvas.contentWidth, height: header.fittingSize.height))
        canvas.place(header, x: Canvas.margin, y: canvas.cursor)
        canvas.space(header.frame.height + 12)
        canvas.row([SwatchPicker(label: "Group colour", selected: .green, colors: .hue)], below: 24)

        let openHeader = SectionHeader("Search engine dropdown, open")
        openHeader.setFrameSize(NSSize(width: canvas.contentWidth, height: openHeader.fittingSize.height))
        canvas.place(openHeader, x: Canvas.margin, y: canvas.cursor)
        canvas.space(openHeader.frame.height + 12)
        let openEngine = Dropdown(items: searchItems, label: "Search engine", selectedIndex: 0)
        openEngine.showsOpen = true
        let openList = ListPanel(openEngine.listItems(), label: "Search engine")
        openList.highlightedID = 1
        let menuWidth = max(openEngine.fittingSize.width, openList.fittingSize.width)
        openEngine.setFrameSize(
            NSSize(width: openEngine.fittingSize.width, height: openEngine.fittingSize.height)
        )
        canvas.place(openEngine, x: Canvas.margin, y: canvas.cursor)
        let menuSurface = canvas.surface(
            openList,
            x: Canvas.margin,
            y: canvas.cursor + openEngine.frame.height + 6,
            width: menuWidth
        )
        canvas.probe(
            "search.dropdown.highlight",
            menuSurface,
            at: NSPoint(x: 10, y: 6 + 28 + 5),
            measuresSize: false
        ) {
            $0.palette.accent
        }
        canvas.space(openEngine.frame.height + 6 + menuSurface.frame.height + 24)

        backdrop.setFrameSize(NSSize(width: canvas.bounds.width, height: canvas.cursor + Canvas.margin + 400))
    }

    /// The bookmarks tree: an open folder, the selected row, closed folders and links.
    static func bookmarks(_ canvas: Canvas) {
        canvas.title(canvas.interfaceTheme.scheme == .dark ? "Dark" : "Light")

        canvas.section("Tree: an open folder, the selected row, closed folders, links")
        let add = IconButton(.plus, label: "Add folder", size: .small)
        let header = SectionHeader("Bookmarks", accessory: add)
        header.setFrameSize(NSSize(width: 204, height: header.fittingSize.height))
        canvas.place(header, x: Canvas.margin + 8, y: canvas.cursor)
        canvas.space(header.frame.height + 8)
        func link(_ title: String, _ hue: Hue) -> TreeNode {
            TreeNode(id: title, title: title, leading: .letter(title, hue))
        }
        let tree = TreeView(
            [
                .folder(
                    id: "Standards",
                    title: "Standards",
                    children: [
                        link("Grid layout", .blue), link("Fetch standard", .orange),
                        link("Test results", .green),
                    ]
                ),
                .folder(id: "Reference", title: "Reference", children: [link("Glossary", .teal)]),
                .folder(id: "Reading list", title: "Reading list", children: []),
                link("Docs", .purple), link("Mail", .pink), link("Calendar", .teal),
            ],
            label: "Bookmarks",
            expanded: ["Standards"]
        )
        tree.selectedID = "Fetch standard"
        tree.setFrameSize(NSSize(width: 220, height: tree.fittingSize.height))
        canvas.place(tree, x: Canvas.margin, y: canvas.cursor)
        // The selected row is the third; each row is 28 high with 2 between.
        canvas.probe("tree.selected", tree, at: NSPoint(x: 5, y: 2 * 30 + 14), measuresSize: false) {
            $0.palette.hover
        }
        canvas.space(tree.frame.height + Canvas.margin)
    }
}

/// Sizes a text field for a settings card preview, matching `SettingsPage`'s 300-point search field.
@MainActor
private final class GalleryFieldColumn: NSView {
    private let field: TextField

    init(_ field: TextField) {
        self.field = field
        super.init(frame: .zero)
        addSubview(field)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: 300, height: field.intrinsicContentSize.height)
    }
    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        field.frame = bounds
    }
}
