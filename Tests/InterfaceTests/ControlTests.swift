import AppKit
import Testing

@testable import Interface

@MainActor
@Suite("Controls")
struct ControlTests {
    @Test func togglesChangeOnAPressAndTellTheOwner() {
        let toggle = Switch(label: "Compact tabs")
        var seen: [Bool] = []
        toggle.onChange = { seen.append($0) }
        toggle.performPress()
        #expect(toggle.isOn)
        #expect(toggle.accessibilityValue() as? Int == 1)
        #expect(toggle.accessibilitySubrole() == .switch)
        #expect(toggle.accessibilityPerformPress())
        toggle.isEnabled = false
        toggle.performPress()
        #expect(seen == [true, false])
        #expect(toggle.state == ToggleState(isOn: false, interaction: .disabled))

        let box = Checkbox("Open links in a new tab")
        var checks: [Bool] = []
        box.onChange = { checks.append($0) }
        box.performPress()
        box.performPress()
        #expect(checks == [true, false])
        #expect(box.accessibilityValue() as? Int == 0)

        // A radio button is selected by a press and stays selected.
        let radio = Radio("In the same group")
        var selections = 0
        radio.onSelect = { selections += 1 }
        radio.performPress()
        radio.performPress()
        #expect(radio.isSelected)
        #expect(selections == 1)
        #expect(radio.accessibilityValue() as? Int == 1)
    }

    @Test func aTitleWidensACheckboxByItsTextAndTheGap() {
        let bare = Checkbox("Open links in a new tab")
        let titled = Checkbox("Open links in a new tab", showsTitle: true)
        let text = ceil(
            NSAttributedString(string: "Open links in a new tab", attributes: [.font: TextStyle.body.font])
                .size().width
        )
        #expect(bare.fittingSize == NSSize(width: 18, height: 18))
        #expect(titled.fittingSize == NSSize(width: 18 + 8 + text, height: 18))
        #expect(Switch(label: "x").fittingSize == NSSize(width: 36, height: 22))
        #expect(Radio("x").fittingSize == NSSize(width: 18, height: 18))
    }

    @Test func applySetsLayerPropertiesWithoutADisplayPass() throws {
        let theme = Theme.resolve(scheme: .dark, accent: .blue)
        let root = ThemeRoot()
        root.appearance = Scheme.dark.appearance

        let toggle = Switch(label: "Compact tabs", isOn: true)
        root.addSubview(toggle)
        toggle.refresh()
        #expect(toggle.layer?.backgroundColor == theme.palette.accent.cgColor)
        #expect(toggle.layer?.cornerRadius == 11)

        let chrome = FieldChrome()
        chrome.isInvalid = true
        root.addSubview(chrome)
        chrome.refresh()
        #expect(chrome.layer?.borderColor == theme.palette.danger.cgColor)
        #expect(chrome.layer?.borderWidth == 1)
        #expect(chrome.layer?.cornerRadius == 8)
        #expect(chrome.hitTest(NSPoint(x: 1, y: 1)) == nil)

        let card = Card()
        root.addSubview(card)
        card.refresh()
        #expect(card.layer?.backgroundColor == theme.palette.card.cgColor)
        #expect(card.layer?.cornerRadius == 12)

        let surface = PanelSurface()
        root.addSubview(surface)
        surface.refresh()
        let layer = try #require(surface.layer)
        #expect(layer.backgroundColor == theme.palette.raised.cgColor)
        #expect(layer.borderColor == theme.palette.outline.cgColor)
        // The design's blur of 32 and offset of 12, with the y axis pointing up.
        #expect(layer.shadowRadius == 16)
        #expect(layer.shadowOffset == CGSize(width: 0, height: -12))
        #expect(abs(layer.shadowOpacity - 0.45) < 0.001)
        let margins = PanelSurface.shadowMargins(Elevation.popover(theme))
        #expect((margins.top, margins.left, margins.bottom, margins.right) == (20, 32, 44, 32))

        let tile = Tile("Docs", leading: .letter("Docs", .blue))
        root.addSubview(tile)
        tile.refresh()
        #expect(tile.layer?.backgroundColor == theme.palette.tile.cgColor)
    }

    @Test func segmentedControlSelectsAndSizesItsSegments() {
        let control = SegmentedControl(
            ["Light", "Dark", "Match system"],
            label: "Colour mode",
            selectedIndex: 1
        )
        var seen: [Int] = []
        control.onChange = { seen.append($0) }
        control.select(1)
        control.select(2)
        control.select(7)
        #expect(seen == [2])
        #expect(control.selectedIndex == 2)
        #expect(control.accessibilityValue() as? String == "Match system")
        #expect(control.state(of: 2).isSelected && !control.state(of: 0).isSelected)

        // Each segment is its title in the selected weight plus 12 on each side; 2 around and between.
        func width(_ title: String) -> CGFloat {
            ceil(
                NSAttributedString(string: title, attributes: [.font: TextStyle.bodyStrong.font]).size().width
            )
                + 24
        }
        let expected = width("Light") + width("Dark") + width("Match system") + 2 * 2 + 2 * 2
        #expect(control.fittingSize == NSSize(width: expected, height: 30))

        // The segments are the children, in order, and report which one is selected.
        let children = control.accessibilityChildren() as? [NSView] ?? []
        #expect(children.map { $0.accessibilityLabel() } == ["Light", "Dark", "Match system"])
        #expect(children.allSatisfy { $0.accessibilityRole() == .radioButton })
        control.refresh()
        #expect(children.map { $0.accessibilityValue() as? Int } == [0, 0, 1])
        #expect((control.accessibilitySelectedChildren() as? [NSView])?.first === children[2])
        #expect(children[0].accessibilityPerformPress())
        #expect(control.selectedIndex == 0)

        // A segment's identifier is the control's with the segment's position.
        #expect(children[1].accessibilityIdentifier() == "")
        control.automationIdentifier = "settings.colourMode"
        #expect(children.map { $0.accessibilityIdentifier() } == (0..<3).map { "settings.colourMode.\($0)" })

        control.isEnabled = false
        control.select(1)
        #expect(control.selectedIndex == 0)
    }

    @Test func sliderKeepsItsValueInRangeAndOnItsSteps() {
        let slider = Slider(label: "Page zoom", value: 3, in: 0.5...2, step: 0.25)
        #expect(slider.value == 2)
        var seen: [Double] = []
        slider.onChange = { seen.append($0) }
        slider.setValueFromUser(1.1)
        #expect(slider.value == 1)
        slider.setValueFromUser(1.05)
        slider.setValueFromUser(-4)
        #expect(seen == [1, 0.5])
        #expect(slider.fraction == 0)
        #expect(slider.accessibilityPerformIncrement())
        #expect(slider.value == 0.75)
        #expect(slider.accessibilityMinValue() as? Double == 0.5)
        #expect(slider.accessibilityMaxValue() as? Double == 2)

        // The thumb's centre runs from half a thumb inside one end to half a thumb inside the other.
        let plain = Slider(label: "Volume", value: 0.5)
        plain.frame = NSRect(x: 0, y: 0, width: 180, height: 18)
        plain.layoutSubtreeIfNeeded()
        let thumb = plain.subviews.last
        #expect(thumb?.frame.midX == 90)
        plain.value = 1
        plain.layoutSubtreeIfNeeded()
        #expect(thumb?.frame.maxX == 181)
        plain.isEnabled = false
        plain.setValueFromUser(0)
        #expect(plain.value == 1)
        #expect(!plain.accessibilityPerformDecrement())
    }

    @Test func textFieldReportsEditsCommandsAndItsMessage() throws {
        let field = TextField(placeholder: "Start page", label: "Home page")
        #expect(field.fittingSize == NSSize(width: 220, height: 32))
        field.invalidMessage = "This folder does not exist."
        #expect(field.fittingSize.height > 32 + 6)
        #expect(field.state == FieldChromeState(isInvalid: true))
        #expect(field.editor.accessibilityHelp() == "This folder does not exist.")
        #expect(field.editor.accessibilityLabel() == "Home page")

        // The field sits at the top; the message is under it.
        field.frame = NSRect(origin: .zero, size: field.fittingSize)
        field.layoutSubtreeIfNeeded()
        let chrome = try #require(field.subviews.compactMap { $0 as? FieldChrome }.first)
        #expect(chrome.frame.maxY == field.bounds.height)
        #expect(chrome.frame.height == 32)
        #expect(chrome.frame.contains(field.editor.frame))

        var commands: [TextField.Command] = []
        field.onCommand = {
            commands.append($0)
            return $0 != .cancel
        }
        let editor = NSTextView()
        let sent: [Selector] = [
            #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)),
            #selector(NSResponder.moveUp(_:)), #selector(NSResponder.cancelOperation(_:)),
            #selector(NSResponder.moveLeft(_:)),
        ]
        let handled = sent.map { field.control(field.editor, textView: editor, doCommandBy: $0) }
        #expect(commands == [.commit, .moveDown, .moveUp, .cancel])
        #expect(handled == [true, true, true, false, false])

        var edits: [String] = []
        field.onChange = { edits.append($0) }
        field.text = "example.org"
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(edits == ["example.org"])

        field.showsFocus = true
        #expect(field.state.isFocused)
        field.refresh()
        #expect(chrome.isFocused && chrome.isInvalid)
        field.isEnabled = false
        #expect(!field.editor.isEnabled)
    }

    @Test func listPanelMovesItsHighlightOverEnabledRows() {
        let list = ListPanel(
            [
                .row(ListRow(id: "a", title: "New tab", trailing: "⌘T")),
                .separator,
                .row(ListRow(id: "b", title: "Pin tab", isEnabled: false)),
                .row(ListRow(id: "c", title: "Close tab")),
            ],
            label: "Tab menu"
        )
        var activated: [AnyHashable] = []
        var highlights: [AnyHashable?] = []
        list.onActivate = { activated.append($0) }
        list.onHighlight = { highlights.append($0) }
        #expect(!list.activateHighlighted())

        // Down from nothing starts at the top; the disabled row is skipped; the ends wrap.
        list.moveHighlight(by: 1)
        #expect(list.highlightedID == AnyHashable("a"))
        list.moveHighlight(by: 1)
        #expect(list.highlightedID == AnyHashable("c"))
        list.moveHighlight(by: 1)
        #expect(list.highlightedID == AnyHashable("a"))
        list.moveHighlight(by: -1)
        #expect(list.highlightedID == AnyHashable("c"))
        #expect(highlights == ["a", "c", "a", "c"])
        #expect(list.activateHighlighted())
        #expect(activated == ["c"])
        #expect(list.state(of: list.rows[2]) == ListRowState(highlight: .accent, isHighlighted: true))

        // Up from nothing starts at the bottom.
        list.highlightedID = nil
        list.moveHighlight(by: -1)
        #expect(list.highlightedID == AnyHashable("c"))

        // Three rows of 28, a separator of 9 and 6 around.
        #expect(list.fittingSize.height == 105)
        list.frame = NSRect(x: 0, y: 0, width: 240, height: list.fittingSize.height)
        #expect(
            list.frame(ofRow: "a") == NSRect(x: 6, y: list.bounds.height - 6 - 28, width: 228, height: 28)
        )
        // A press on a row activates it; on a disabled row or a separator it does nothing.
        list.pressed(at: NSPoint(x: 20, y: list.bounds.height - 20))
        list.pressed(at: NSPoint(x: 20, y: list.bounds.height - 6 - 28 - 9 - 14))
        list.pressed(at: NSPoint(x: 20, y: list.bounds.height - 6 - 28 - 4))
        #expect(activated == ["c", "a"])

        // New rows drop a highlight that no longer names one.
        list.items = [.row(ListRow(id: "z", title: "Settings"))]
        #expect(list.highlightedID == nil)
        #expect(!list.acceptsFirstResponder)
        list.handlesKeys = true
        #expect(list.acceptsFirstResponder)
    }

    @Test func listRowsKeepRoomForTheMarksAnyRowHas() {
        func width(_ rows: [ListRow]) -> CGFloat {
            ListPanel(rows.map { .row($0) }, label: "List").fittingSize.width
        }
        let plain = width([ListRow(id: 0, title: "Top")])
        // A check slot is 14 wide and a mark 15, each with a gap of 8, for every row.
        #expect(width([ListRow(id: 0, title: "Top", check: .off)]) == plain + 22)
        #expect(
            width([ListRow(id: 0, title: "Top"), ListRow(id: 1, title: "Top", leading: .icon(.folder))])
                == plain + 23
        )
        // A disclosure mark is 12 wide with a gap of 8.
        #expect(width([ListRow(id: 0, title: "Top", showsDisclosure: true)]) == plain + 20)
        #expect(width([ListRow(id: 0, title: "Top", trailing: "⌘T")]) > plain + 8)
        #expect(width([ListRow(id: 0, title: "Top", detail: "example.org")]) > plain + 8)
    }

    @Test func aComposedPanelExposesItsRowsInOrderWithTheSelection() throws {
        let list = ListPanel(
            [
                .row(ListRow(id: 0, title: "Top", check: .on, identifier: "position.top")),
                .separator,
                .row(ListRow(id: 1, title: "Side panel", check: .off, identifier: "position.side")),
                .row(
                    ListRow(
                        id: 2,
                        title: "Bottom",
                        detail: "Under the page",
                        trailing: "⌘B",
                        check: .off,
                        isEnabled: false,
                        identifier: "position.bottom"
                    )
                ),
            ],
            label: "Bookmarks position"
        )
        list.automationIdentifier = "position.list"
        list.highlightedID = 1
        let surface = PanelSurface(content: list)
        surface.automationIdentifier = "position.panel"

        // The surface is a group named after its content, holding the list alone.
        #expect(surface.accessibilityRole() == .group)
        #expect(surface.accessibilityLabel() == "Bookmarks position")
        #expect(surface.accessibilityIdentifier() == "position.panel")
        let content = try #require(surface.accessibilityChildren() as? [NSView])
        #expect(content.count == 1 && content[0] === list)
        #expect(list.accessibilityRole() == .list)
        #expect(list.accessibilityIdentifier() == "position.list")

        // The rows come in visual order, without the separator, each with its identifier.
        let rows = try #require(list.accessibilityChildren() as? [NSView])
        #expect(rows.map { $0.accessibilityLabel() } == ["Top", "Side panel", "Bottom, Under the page, ⌘B"])
        #expect(
            rows.map { $0.accessibilityIdentifier() } == ["position.top", "position.side", "position.bottom"]
        )
        #expect(rows.allSatisfy { $0.isAccessibilityElement() && $0.accessibilityRole() == .button })
        surface.frame = NSRect(origin: .zero, size: surface.fittingSize)
        surface.layoutSubtreeIfNeeded()
        #expect(rows.map(\.frame.minY) == rows.map(\.frame.minY).sorted(by: >))

        // The check is the value; the highlight is the selection.
        #expect(rows.map { $0.accessibilityValue() as? Int } == [1, 0, 0])
        #expect(rows.map { $0.isAccessibilitySelected() } == [false, true, false])
        let selected = try #require(list.accessibilitySelectedChildren() as? [NSView])
        #expect(selected.count == 1 && selected[0] === rows[1])
        #expect(rows.map { $0.isAccessibilityEnabled() } == [true, true, false])

        // Pressing a row activates it and moves the selection; a disabled row refuses.
        var activated: [AnyHashable] = []
        list.onActivate = { activated.append($0) }
        #expect(rows[0].accessibilityPerformPress())
        #expect(!rows[2].accessibilityPerformPress())
        #expect(activated == [0])
        #expect(rows.map { $0.isAccessibilitySelected() } == [true, false, false])

        // Decorative parts of a row are not elements.
        for row in rows {
            #expect(row.subviews.allSatisfy { !$0.isAccessibilityElement() })
        }

        // A menu reports menu items.
        let menu = ListPanel([.row(ListRow(id: 0, title: "New tab"))], label: "Window menu", semantics: .menu)
        #expect(menu.accessibilityRole() == .menu)
        #expect((menu.accessibilityChildren() as? [NSView])?.first?.accessibilityRole() == .menuItem)
    }

    @Test func treeShowsTheNodesWhoseAncestorsAreOpen() throws {
        let nodes: [TreeNode] = [
            .folder(
                id: "standards",
                title: "Standards",
                children: [
                    TreeNode(id: "grid", title: "Grid layout", identifier: "bookmark.grid"),
                    .folder(id: "drafts", title: "Drafts", children: [TreeNode(id: "deep", title: "Notes")]),
                ],
                identifier: "bookmark.standards"
            ),
            TreeNode(id: "docs", title: "Docs"),
        ]
        func ids(_ expanded: Set<AnyHashable>) -> [String] {
            TreeView.rows(of: nodes, expanded: expanded).map { "\($0.depth):\($0.node.id.base)" }
        }
        #expect(ids([]) == ["0:standards", "0:docs"])
        #expect(ids(["standards"]) == ["0:standards", "1:grid", "1:drafts", "0:docs"])
        // An open folder inside a closed one stays hidden.
        #expect(ids(["drafts"]) == ["0:standards", "0:docs"])
        #expect(ids(["standards", "drafts"]).contains("2:deep"))

        let tree = TreeView(nodes, label: "Bookmarks")
        var selections: [AnyHashable] = []
        var toggles: [String] = []
        var activations: [AnyHashable] = []
        tree.onSelect = { selections.append($0) }
        tree.onToggle = { toggles.append("\($0.base) \($1)") }
        tree.onActivate = { activations.append($0) }
        #expect(tree.fittingSize.height == 58)
        tree.frame = NSRect(x: 0, y: 0, width: 220, height: 200)
        tree.layoutSubtreeIfNeeded()

        // A press on a folder selects it and opens it; on a leaf it selects and activates.
        tree.pressed(at: NSPoint(x: 40, y: 190))
        #expect(tree.expanded == ["standards"])
        #expect(tree.fittingSize.height == 118)
        tree.layoutSubtreeIfNeeded()
        tree.pressed(at: NSPoint(x: 40, y: 200 - 30 - 14))
        #expect(selections == ["standards", "grid"])
        #expect(toggles == ["standards true"])
        #expect(activations == ["grid"])

        // The keyboard moves over the visible rows and stops at the ends.
        tree.moveSelection(by: -5)
        #expect(tree.selectedID == AnyHashable("standards"))
        tree.moveSelection(by: 3)
        #expect(tree.selectedID == AnyHashable("docs"))
        tree.moveSelection(by: 1)
        #expect(tree.selectedID == AnyHashable("docs"))
        tree.toggle("docs")
        tree.toggle("standards")
        #expect(toggles == ["standards true", "standards false"])

        // The rows are outline rows in order, with level, disclosure, selection and identifier.
        tree.expanded = ["standards"]
        tree.selectedID = "grid"
        #expect(tree.accessibilityRole() == .outline)
        let rows = try #require(tree.accessibilityChildren() as? [NSView])
        #expect(rows.map { $0.accessibilityLabel() } == ["Standards", "Grid layout", "Drafts", "Docs"])
        #expect(
            rows.allSatisfy { $0.accessibilityRole() == .row && $0.accessibilitySubrole() == .outlineRow }
        )
        #expect(rows.map { $0.accessibilityDisclosureLevel() } == [0, 1, 1, 0])
        #expect(rows.map { $0.isAccessibilityDisclosed() } == [true, false, false, false])
        #expect(rows.map { $0.isAccessibilitySelected() } == [false, true, false, false])
        #expect((tree.accessibilitySelectedChildren() as? [NSView])?.first === rows[1])
        #expect(rows.map { $0.accessibilityIdentifier() } == ["bookmark.standards", "bookmark.grid", "", ""])
        #expect(rows[3].accessibilityPerformPress())
        #expect(tree.selectedID == AnyHashable("docs"))

        // A leaf's mark starts where a folder's does at the same level.
        tree.layoutSubtreeIfNeeded()
        let title = try #require(rows[1].subviews.compactMap { $0 as? Label }.first)
        #expect(title.frame.minX + Label.inset == TreeViewStyle.markX(depth: 1))
    }

    @Test func cardStacksRowsAndFollowsWrappedHelp() throws {
        let short = SettingsRow(
            "Compact tabs",
            help: "Shrink tabs.",
            accessory: Switch(label: "Compact tabs")
        )
        let long = SettingsRow(
            "Bookmarks position",
            help: "Show bookmarks under the toolbar, in the side panel or along the bottom of the window.",
            accessory: Dropdown(["Top", "Bottom"], label: "Bookmarks position")
        )
        // A row is at least 60 high and grows when its help wraps.
        #expect(short.height(forWidth: 600) == 60)
        #expect(long.height(forWidth: 900) == 60)
        #expect(long.height(forWidth: 420) > 60)
        #expect(long.height(forWidth: 320) > long.height(forWidth: 420))

        let card = Card(rows: [short, long])
        card.label = "Toolbar"
        #expect(card.height(forWidth: 600) == short.height(forWidth: 600) + 1 + long.height(forWidth: 600))
        card.frame = NSRect(x: 0, y: 0, width: 420, height: card.height(forWidth: 420))
        card.layoutSubtreeIfNeeded()
        #expect(short.frame.maxY == card.bounds.height)
        #expect(long.frame.minY == 0)
        #expect(short.frame.minY - long.frame.maxY == 1)
        // The control sits at the end of its row, 16 from the edge.
        let toggle = try #require(short.accessory)
        short.layoutSubtreeIfNeeded()
        #expect(toggle.frame.maxX == 404)
        #expect(toggle.frame.size == NSSize(width: 36, height: 22))

        // The card is a group of its rows; a row is a group named by its title holding its control.
        #expect((card.accessibilityChildren() as? [NSView])?.count == 2)
        #expect(short.accessibilityLabel() == "Compact tabs")
        #expect(short.accessibilityHelp() == "Shrink tabs.")
        #expect((short.accessibilityChildren() as? [NSView])?.first === toggle)

        card.rows = [short]
        #expect(long.superview == nil)
        #expect(card.height(forWidth: 600) == 60)
    }

    @Test func swatchPickerChoosesAHue() throws {
        let picker = SwatchPicker(label: "Accent colour", selected: .green)
        var seen: [Hue] = []
        picker.onChange = { seen.append($0) }
        // Six discs of 20 with 12 between.
        #expect(picker.fittingSize == NSSize(width: 6 * 20 + 5 * 12, height: 20))
        picker.frame = NSRect(origin: .zero, size: picker.fittingSize)
        picker.layoutSubtreeIfNeeded()
        picker.pressed(at: NSPoint(x: 32 + 10, y: 10))
        picker.pressed(at: NSPoint(x: 32 + 10, y: 10))
        // The space between two discs belongs to the nearer one.
        picker.pressed(at: NSPoint(x: 64 - 3, y: 10))
        #expect(seen == [.orange, .green])
        #expect(picker.accessibilityValue() as? String == "Green")

        let swatches = try #require(picker.accessibilityChildren() as? [NSView])
        #expect(
            swatches.map { $0.accessibilityLabel() } == ["Blue", "Orange", "Green", "Purple", "Pink", "Teal"]
        )
        #expect(swatches.map { $0.accessibilityValue() as? Int } == [0, 0, 1, 0, 0, 0])
        #expect((picker.accessibilitySelectedChildren() as? [NSView])?.first === swatches[2])
        #expect(swatches[5].accessibilityPerformPress())
        #expect(picker.selected == .teal)
        picker.automationIdentifier = "settings.accent"
        #expect(swatches[3].accessibilityIdentifier() == "settings.accent.purple")

        picker.isEnabled = false
        picker.choose(.blue)
        #expect(picker.selected == .teal)
        #expect(picker.state(of: .teal).interaction.contains(.disabled))
    }

    @Test func emptyStateWrapsItsMessageAndRunsItsAction() throws {
        let empty = EmptyState(
            title: "No favorites yet",
            message:
                "Pages you open often show up here. To pin one yourself, use the star in the address field.",
            action: "Import bookmarks"
        )
        var presses = 0
        empty.onAction = { presses += 1 }
        let button = try #require(empty.button)
        button.performPress()
        #expect(presses == 1)
        // The message wraps at 340, so a wider block is no shorter than the fitting one.
        #expect(empty.fittingSize.width == 388)
        #expect(empty.height(forWidth: 560) == empty.fittingSize.height)
        #expect(empty.height(forWidth: 240) > empty.height(forWidth: 560))
        empty.frame = NSRect(x: 0, y: 0, width: 560, height: empty.height(forWidth: 560))
        empty.layoutSubtreeIfNeeded()
        #expect(button.frame.minY == 32)
        #expect(button.frame.midX == 280)
        #expect(empty.accessibilityHelp()?.hasPrefix("Pages you open") == true)
        #expect((empty.accessibilityChildren() as? [NSView])?.first === button)

        let bare = EmptyState(title: "Nothing here", message: "Add something.")
        #expect(bare.button == nil)
        #expect(bare.height(forWidth: 400) < empty.height(forWidth: 400))
    }

    @Test func sectionHeaderTileDropdownAndTooltipSizes() {
        let header = SectionHeader("Bookmarks")
        let add = IconButton(.plus, label: "Add folder", size: .small)
        let withButton = SectionHeader("Bookmarks", accessory: add)
        #expect(withButton.fittingSize.height == 22)
        #expect(withButton.fittingSize.width == header.fittingSize.width + 8 + 22)
        withButton.frame = NSRect(x: 0, y: 0, width: 200, height: 22)
        withButton.layoutSubtreeIfNeeded()
        #expect(add.frame == NSRect(x: 178, y: 0, width: 22, height: 22))
        #expect((withButton.accessibilityChildren() as? [NSView])?.first === add)

        #expect(Tile("Docs", leading: .letter("Docs", .blue)).fittingSize == NSSize(width: 131, height: 84))

        let dropdown = Dropdown(["Top", "Bottom"], label: "Bookmarks position", selectedIndex: 1)
        #expect(dropdown.fittingSize == NSSize(width: 180, height: 30))
        let long = Dropdown([String(repeating: "A long option ", count: 4)], label: "Option")
        #expect(long.fittingSize.width > 180)
        #expect(dropdown.accessibilityValue() as? String == "Bottom")
        var seen: [Int] = []
        dropdown.onChange = { seen.append($0) }
        dropdown.choose(0)
        dropdown.choose(0)
        dropdown.choose(5)
        #expect(seen == [0])
        #expect(dropdown.selectedOption == "Top")
        dropdown.showsOpen = true
        #expect(dropdown.state == DropdownState(isOpen: true))
        // Without a window there is nowhere to open the list.
        #expect(!dropdown.accessibilityPerformShowMenu())

        let tip = TooltipView("Reload", shortcut: "⌘R")
        #expect(tip.accessibilityLabel() == "Reload  ⌘R")
        let plain = TooltipView("Reload")
        #expect(tip.fittingSize.width > plain.fittingSize.width)
        // Caption text with 4 above and below and 8 on each side.
        #expect(plain.fittingSize.height == Label("Reload", style: .caption).fittingSize.height + 8)
    }
}
