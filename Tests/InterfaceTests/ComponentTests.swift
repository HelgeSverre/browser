import AppKit
import Testing

@testable import Interface

/// How assistive technology or automation operates a component.
enum ControlAction: Sendable {
    case none, press, increment
}

/// Every kit component that is an accessibility element, so that one test can cover each of them.
enum Control: String, CaseIterable, Sendable {
    case button, iconButton, tabItem, pill, itemButton, spinner
    case textField, toggle, compactCheckbox, segmentedControl, slider, dropdown, swatchPicker
    case listPanel, menuPanel, treeView, panelSurface, card, settingsRow, sectionHeader, tooltip
    case startSearchField, favoriteTile, groupChip, startCustomizeButton, startEmptyState
    case statusChip, levelMeter, radioList, detailCheckbox

    @MainActor func make() -> NSView {
        switch self {
        case .button: Button("Save changes", kind: .primary)
        case .iconButton: IconButton(.reload, label: "Reload")
        case .tabItem: TabItem("Reading list", leading: .letter("Reading list", .teal))
        case .pill: Pill("Work", hue: .orange, count: 4)
        case .itemButton: ItemButton("Docs", leading: .icon(.folder))
        case .spinner: Spinner()
        case .textField: TextField("example.org", label: "Home page")
        case .toggle: Switch(label: "Compact tabs", isOn: true)
        case .compactCheckbox: CompactCheckbox("Keep on navigation", isChecked: true)
        case .segmentedControl: SegmentedControl(["Light", "Dark"], label: "Colour mode")
        case .slider: Slider(label: "Page zoom", value: 0.5)
        case .dropdown: Dropdown(["Top", "Bottom"], label: "Bookmarks position")
        case .swatchPicker: SwatchPicker(label: "Accent colour")
        case .listPanel: ListPanel([.row(ListRow(id: 0, title: "Top"))], label: "Bookmarks position")
        case .menuPanel:
            ListPanel([.row(ListRow(id: 0, title: "New tab"))], label: "Window menu", semantics: .menu)
        case .treeView: TreeView([TreeNode(id: 0, title: "Docs")], label: "Bookmarks")
        case .panelSurface: PanelSurface(content: ListPanel(label: "Suggestions"))
        case .card: Self.card()
        case .settingsRow: SettingsRow("Compact tabs", help: "Shrink tabs to their icon.")
        case .sectionHeader: SectionHeader("Favorites")
        case .tooltip: TooltipView("Reload", shortcut: "⌘R")
        case .startSearchField: StartSearchField()
        case .favoriteTile: FavoriteTile("Docs", address: "https://example.org/", hue: .blue)
        case .groupChip: GroupChip("Reading", count: 3, hue: .teal)
        case .startCustomizeButton: StartCustomizeButton()
        case .startEmptyState: StartEmptyState()
        case .statusChip: StatusChip(icons: [.camera], title: "Camera", tone: .ask)
        case .levelMeter: LevelMeter(level: 0.4)
        case .radioList:
            RadioList([RadioList.Item("System default", detail: "Built-in Speakers")], label: "Sound output")
        case .detailCheckbox: DetailCheckbox("Remember for this site", detail: "Kept until you change it.")
        }
    }

    @MainActor private static func card() -> Card {
        let card = Card(rows: [SettingsRow("Compact tabs")])
        card.label = "Toolbar"
        return card
    }

    /// The view that stands for the component in the accessibility tree.
    /// A system text field is represented by its cell.
    @MainActor func element(of view: NSView) -> any NSAccessibilityProtocol {
        (view as? TextField)?.editor.cell ?? view
    }

    var role: NSAccessibility.Role {
        switch self {
        case .button, .iconButton, .pill, .itemButton, .statusChip: .button
        case .levelMeter: .levelIndicator
        case .startSearchField, .favoriteTile, .groupChip, .startCustomizeButton: .button
        case .tabItem: .radioButton
        case .spinner: .progressIndicator
        case .textField: .textField
        case .toggle, .compactCheckbox, .detailCheckbox: .checkBox
        case .segmentedControl, .swatchPicker, .radioList: .radioGroup
        case .slider: .slider
        case .dropdown: .popUpButton
        case .listPanel: .list
        case .menuPanel: .menu
        case .treeView: .outline
        case .panelSurface, .card, .settingsRow, .startEmptyState: .group
        case .sectionHeader, .tooltip: .staticText
        }
    }

    /// Whether the component reports a value.
    var hasValue: Bool {
        switch self {
        case .iconButton, .tabItem, .textField, .toggle, .compactCheckbox, .segmentedControl, .slider,
            .dropdown, .swatchPicker, .sectionHeader, .tooltip, .favoriteTile, .groupChip, .levelMeter,
            .radioList, .detailCheckbox:
            true
        default: false
        }
    }

    var action: ControlAction {
        switch self {
        case .button, .iconButton, .tabItem, .pill, .itemButton, .toggle, .compactCheckbox, .dropdown,
            .startSearchField, .favoriteTile, .groupChip, .startCustomizeButton, .statusChip,
            .detailCheckbox:
            .press
        case .slider: .increment
        default: .none
        }
    }

    /// The height the design gives the component, when it has one.
    var height: CGFloat? {
        switch self {
        case .button, .textField: 32
        case .iconButton, .segmentedControl, .dropdown: 30
        case .tabItem: 28
        case .pill, .toggle, .statusChip: 22
        case .groupChip: 26
        case .startCustomizeButton: 28
        case .itemButton, .compactCheckbox: 24
        case .spinner: 12
        case .slider: 18
        case .swatchPicker: 20
        case .settingsRow: 60
        default: nil
        }
    }
}

@MainActor
@Suite("Components")
struct ComponentTests {
    @Test(arguments: Control.allCases)
    func reportsARoleAndALabel(control: Control) {
        let view = control.make()
        let element = control.element(of: view)
        #expect(element.isAccessibilityElement())
        #expect(element.accessibilityRole() == control.role)
        #expect(element.accessibilityLabel()?.isEmpty == false)
    }

    @Test(arguments: Control.allCases)
    func reportsAValueWhenItHasOne(control: Control) {
        let element = control.element(of: control.make())
        #expect((element.accessibilityValue() != nil) == control.hasValue)
    }

    @Test(arguments: Control.allCases)
    func offersItsAction(control: Control) {
        let element = control.element(of: control.make())
        switch control.action {
        case .press:
            #expect(element.accessibilityPerformPress())
        case .increment:
            let before = element.accessibilityValue() as? Double
            #expect(element.accessibilityPerformIncrement())
            #expect((element.accessibilityValue() as? Double ?? 0) > (before ?? 0))
            #expect(element.accessibilityPerformDecrement())
            #expect(element.accessibilityValue() as? Double == before)
        case .none:
            break
        }
    }

    /// A plain view reports no enabled state, which assistive technology reads as disabled, so the
    /// component and each part of it that takes a press must say that it is enabled.
    @Test(arguments: Control.allCases)
    func eachPartThatTakesAPressSaysItIsEnabled(control: Control) {
        func parts(below element: any NSAccessibilityProtocol) -> [any NSAccessibilityProtocol] {
            NSAccessibility.unignoredChildren(from: element.accessibilityChildren() ?? [])
                .compactMap { $0 as? NSAccessibilityProtocol }
                .flatMap { [$0] + parts(below: $0) }
        }
        let pressable: Set<NSAccessibility.Role> = [.button, .radioButton, .checkBox, .menuItem, .row]
        let element = control.element(of: control.make())
        for part in [element] + parts(below: element) {
            guard let role = part.accessibilityRole(), pressable.contains(role) else { continue }
            #expect(part.isAccessibilityEnabled(), "\(role.rawValue) \(part.accessibilityLabel() ?? "")")
        }
    }

    @Test(arguments: Control.allCases)
    func keepsItsAutomationIdentifier(control: Control) {
        let view = control.make()
        #expect(view.automationIdentifier == nil)
        view.automationIdentifier = "kit.sample"
        #expect(view.automationIdentifier == "kit.sample")
        #expect(control.element(of: view).accessibilityIdentifier() == "kit.sample")
        // AppKit's own setter is the same mechanism.
        view.setAccessibilityIdentifier("kit.other")
        #expect(control.element(of: view).accessibilityIdentifier() == "kit.other")
    }

    @Test(arguments: Control.allCases.filter { $0.height != nil })
    func fitsItsDesignHeight(control: Control) {
        let size = control.make().fittingSize
        #expect(size.height == control.height)
        #expect(size.width >= size.height || control == .spinner)
    }

    @Test func fittingSizesFollowTheContent() {
        #expect(Button.Size.allCases.map { Button("Go", size: $0).fittingSize.height } == [32, 28, 24])
        #expect(
            IconButton.Size.allCases.map { IconButton(.plus, label: "Add", size: $0).fittingSize.width } == [
                30, 28, 24, 22, 18,
            ]
        )
        #expect(
            LetterTile.Size.allCases.map { LetterTile("a", hue: .blue, size: $0).fittingSize.width } == [
                14, 15, 16,
            ]
        )

        // A button is its text plus the padding of its size.
        let button = Button("Save changes")
        let text = ceil(
            NSAttributedString(string: "Save changes", attributes: [.font: TextStyle.bodyStrong.font]).size()
                .width
        )
        #expect(button.fittingSize.width == text + 28)
        #expect(Button("Save changes and close").fittingSize.width > button.fittingSize.width)

        // A tab item grows with its title up to the widest it may be, and a pinned one is fixed.
        let short = TabItem("Mail", leading: .letter("Mail", .purple))
        let long = TabItem(String(repeating: "A long title ", count: 8), leading: .letter("A", .blue))
        #expect(short.fittingSize.width < long.fittingSize.width)
        #expect(long.fittingSize == NSSize(width: 184, height: 28))
        short.isPinned = true
        #expect(short.fittingSize == NSSize(width: 34, height: 28))

        // An item without a leading mark is narrower by the mark and its gap.
        let plain = ItemButton("Docs")
        let marked = ItemButton("Docs", leading: .icon(.folder))
        #expect(marked.fittingSize.width - plain.fittingSize.width == 20)

        // A count is part of the chip.
        #expect(
            Pill("Work", hue: .green, count: 12).fittingSize.width
                > Pill("Work", hue: .green).fittingSize.width
        )
    }

    @Test func applySetsLayerPropertiesWithoutADisplayPass() throws {
        let theme = Theme.resolve(scheme: .light, accent: .blue)
        let root = ThemeRoot()
        root.appearance = Scheme.light.appearance

        let button = Button("Import", kind: .secondary)
        root.addSubview(button)
        button.refresh()
        var layer = try #require(button.layer)
        #expect(layer.backgroundColor == theme.palette.surface.cgColor)
        #expect(layer.borderColor == theme.palette.border.cgColor)
        #expect(layer.borderWidth == 1)
        #expect(layer.cornerRadius == 8)
        button.apply(ButtonAppearance(fill: RGBA(0x123456), ink: RGBA(0xABCDEF), outline: nil, glow: nil))
        #expect(layer.backgroundColor == RGBA(0x123456).cgColor)
        #expect(layer.borderWidth == 0)
        let label = try #require(button.subviews.compactMap { $0 as? Label }.first)
        #expect(label.ink == RGBA(0xABCDEF))

        let tab = TabItem("Notes", leading: .letter("Notes", .green))
        tab.isSelected = true
        root.addSubview(tab)
        tab.refresh()
        layer = try #require(tab.layer)
        #expect(layer.backgroundColor == theme.palette.surface.cgColor)
        #expect(layer.borderColor == theme.palette.border.cgColor)
        #expect(layer.cornerRadius == 7)

        let pill = Pill("Work", hue: .orange)
        root.addSubview(pill)
        pill.refresh()
        #expect(pill.layer?.backgroundColor == theme.hue(.orange).tint.cgColor)
        #expect(pill.layer?.cornerRadius == 6)

        let line = GroupLine(hue: .orange)
        root.addSubview(line)
        line.refresh()
        #expect(line.layer?.backgroundColor == theme.hue(.orange).line.cgColor)

        let tile = LetterTile("docs", hue: .teal, size: .regular)
        root.addSubview(tile)
        tile.refresh()
        #expect(tile.layer?.backgroundColor == RGBA(0x0F7480).cgColor)
        #expect(tile.layer?.cornerRadius == Radius.glyph)
        #expect(tile.subviews.compactMap { $0 as? Label }.first?.text == "D")
    }

    @Test func overrideReplacesTheLiveState() {
        let button = Button("Go")
        #expect(button.state.interaction == [])
        button.isEnabled = false
        #expect(button.state.interaction == .disabled)
        button.interactionOverride = [.hovered, .focused]
        #expect(button.state.interaction == [.hovered, .focused])
        button.interactionOverride = nil
        button.isEnabled = true
        button.liveInteraction = .hovered
        #expect(button.state.interaction == .hovered)

        let tab = TabItem("Notes")
        tab.isSelected = true
        tab.interactionOverride = .hovered
        #expect(tab.state == TabItemState(isSelected: true, interaction: .hovered))
        tab.isWindowActive = false
        #expect(tab.state == TabItemState(isSelected: true, interaction: .hovered, isWindowActive: false))
        let item = ItemButton("Docs")
        item.isOpen = true
        #expect(item.state == ItemButtonState(isOpen: true))
        let tool = IconButton(.sidebar, label: "Side panel")
        tool.isOn = true
        #expect(tool.state == IconButtonState(isOn: true))
        #expect(Pill("Work", hue: .pink, variant: .solid).state == PillState(hue: .pink, variant: .solid))
    }

    @Test func aPressRunsTheClosureAndTheAction() {
        final class Receiver: NSObject {
            var count = 0
            @objc func act(_ sender: Any?) { count += 1 }
        }
        let receiver = Receiver()
        var presses = 0
        for control: KitControl in [Button("Go"), IconButton(.reload, label: "Reload"), ItemButton("Docs")] {
            control.target = receiver
            control.action = #selector(Receiver.act)
            control.onPress = { presses += 1 }
            #expect(control.target === receiver)
            #expect(control.action == #selector(Receiver.act))
            #expect(control.accessibilityPerformPress())
            control.performPress()
            control.isEnabled = false
            #expect(!control.isEnabled)
            #expect(!control.isAccessibilityEnabled())
            #expect(!control.accessibilityPerformPress())
            control.performPress()
        }
        #expect(presses == 6)
        #expect(receiver.count == 6)
    }

    @Test func spinnerKeepsTurningBetweenProgressUpdates() {
        let window = testWindow()
        defer { window.close() }
        let spinner = Spinner()
        window.contentView = spinner

        func turns() -> Bool {
            spinner.layer?.sublayers?.contains { layer in
                layer.animationKeys()?.contains { key in
                    layer.animation(forKey: key)?.repeatCount == .infinity
                } == true
            } == true
        }

        let shouldTurn = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for fraction in [0.0, 0.25, 0.75] {
            spinner.progress = fraction
            #expect(turns() == shouldTurn, "Progress \(fraction)")
            #expect(spinner.accessibilityValue() as? Double == fraction)
        }
        spinner.progress = 1
        #expect(!turns())
    }

    @Test func changingTheLeadingMarkReusesTheTileAndDoesNotRestartLoading() throws {
        let slot = LeadingSlot(side: 16, tile: .regular)
        slot.leading = .letter("Notes", .blue)
        let tile = try #require(slot.subviews.first as? LetterTile)
        slot.leading = .letter("draft", .green)
        #expect(slot.subviews.first === tile)
        #expect(tile.subviews.compactMap { $0 as? Label }.first?.text == "D")
        #expect(tile.hue == .green)

        slot.isLoading = true
        #expect(tile.isHiddenOrHasHiddenAncestor || tile.superview == nil)
        slot.leading = .letter("Welcome", .teal)
        slot.isLoading = false
        #expect(slot.spinner == nil)
        #expect(slot.subviews.first === tile)
        #expect(!tile.isHidden)
        #expect(tile.text == "Welcome")
        #expect(tile.hue == .teal)

        slot.isLoading = true
        let spinner = try #require(slot.spinner)
        let image = NSImage(size: slot.bounds.size)
        slot.leading = .image(image)
        #expect(slot.spinner === spinner)
        slot.isLoading = false
        #expect((slot.subviews.first as? NSImageView)?.image === image)
    }

    @Test func tabItemRoutesPressesToSelectAndClose() {
        let tab = TabItem("Notes", leading: .letter("Notes", .green))
        tab.frame = NSRect(x: 0, y: 0, width: 168, height: 28)
        var selected = 0
        var closed = 0
        tab.onSelect = { selected += 1 }
        tab.onClose = { closed += 1 }
        tab.interactionOverride = []
        tab.layoutSubtreeIfNeeded()
        tab.refresh()

        // At rest the close mark is hidden, so its place selects.
        let closePoint = NSPoint(x: 168 - 6 - 9, y: 14)
        tab.pressed(at: closePoint)
        #expect((selected, closed) == (1, 0))

        tab.isSelected = true
        tab.refresh()
        tab.pressed(at: closePoint)
        tab.pressed(at: NSPoint(x: 60, y: 14))
        #expect((selected, closed) == (2, 1))

        #expect(tab.accessibilityPerformPress())
        #expect(selected == 3)
        #expect(tab.accessibilityValue() as? Int == 1)
        #expect(tab.accessibilitySubrole() == .tabButtonSubrole)
        #expect(tab.accessibilityCustomActions()?.map(\.name) == ["Close"])

        // A pinned item has no close mark and offers no close action.
        tab.isPinned = true
        tab.layoutSubtreeIfNeeded()
        tab.refresh()
        tab.pressed(at: closePoint)
        #expect((selected, closed) == (4, 1))
        #expect(tab.accessibilityCustomActions() == nil)
    }

    @Test func tabItemKeepsItsPartsInsideItsBounds() throws {
        let tab = TabItem(
            "A long title that cannot fit in the room it is given",
            leading: .letter("A", .blue)
        )
        tab.isAudible = true
        tab.setAccessibilityIdentifier("tab-1")
        tab.isSelected = true
        tab.frame = NSRect(x: 0, y: 0, width: 140, height: 28)
        tab.layoutSubtreeIfNeeded()
        tab.refresh()
        let audio = try #require(tab.accessibilityChildren()?.first as? NSView)
        #expect(audio.accessibilityIdentifier() == "tab-1.audio")
        #expect(audio.accessibilityRole() == .button)
        #expect(audio.accessibilityLabel() == "Mute Tab")
        #expect(audio.accessibilityValue() as? Int == 0)
        let label = try #require(tab.subviews.compactMap { $0 as? Label }.first)
        // Padding 8, a 16 point mark and a gap of 8 come before the title.
        #expect(label.frame.minX + Label.inset == 32)
        #expect(label.frame.maxX - Label.inset <= audio.frame.minX - 8)
        // The close mark is 18 wide, 6 from the end, with a gap of 4 before it.
        let closeStart: CGFloat = 140 - 6 - 18
        #expect(audio.frame.maxX == closeStart - 4)
        for view in tab.subviews where !view.isHidden {
            #expect(tab.bounds.contains(view.frame), "\(type(of: view)) \(view.frame)")
        }
        var presses = 0
        tab.onToggleMute = { presses += 1 }
        #expect(audio.accessibilityPerformPress())
        #expect(presses == 1)
        tab.isAudible = false
        tab.isMuted = true
        tab.isPinned = true
        tab.frame.size = tab.intrinsicContentSize
        tab.layoutSubtreeIfNeeded()
        #expect(tab.bounds.contains(audio.frame))
        #expect(audio.accessibilityLabel() == "Unmute Tab")
        #expect(audio.accessibilityValue() as? Int == 1)
        #expect(audio.accessibilityPerformPress())
        #expect(presses == 2)
        tab.isMuted = false
        #expect(tab.accessibilityChildren()?.isEmpty == true)
    }

    @Test func pillPressAndLabel() {
        let pill = Pill("Reading", hue: .green, count: 4)
        var presses = 0
        pill.onPress = { presses += 1 }
        pill.pressed(at: .zero)
        #expect(pill.accessibilityPerformPress())
        #expect(presses == 2)
        #expect(pill.accessibilityLabel() == "Reading, 4")
        pill.count = nil
        #expect(pill.accessibilityLabel() == "Reading")
    }

    @Test func decorationsStayOutOfTheAccessibilityTree() {
        let views: [NSView] = [
            IconView(.star), LetterTile("a", hue: .blue), Separator(), GroupLine(hue: .blue),
            StatusPill(prefix: "https://", primary: "example.org", tail: "/guides"),
        ]
        for view in views {
            #expect(!view.isAccessibilityElement())
            #expect(view.hitTest(NSPoint(x: 1, y: 1)) == nil)
            #expect(NSAccessibility.unignoredChildren(from: view.accessibilityChildren() ?? []).isEmpty)
        }
    }

    @Test func themeRootDeliversAccentAndScheme() {
        let root = ThemeRoot(accent: .green)
        root.appearance = Scheme.dark.appearance
        let inner = NSView()
        let button = Button("Go", kind: .primary)
        inner.addSubview(button)
        root.addSubview(inner)
        #expect(root.theme == Theme.resolve(scheme: .dark, accent: .green))
        #expect(button.interfaceTheme == root.theme)

        // A subtree with its own appearance keeps the accent and changes scheme.
        inner.appearance = Scheme.light.appearance
        #expect(button.interfaceTheme == Theme.resolve(scheme: .light, accent: .green))

        // A view outside any root uses the design's accent.
        #expect(Button("Go").interfaceTheme.accent == .blue)

        var seen: [Theme] = []
        let observation = root.observe { seen.append($0) }
        button.refresh()
        #expect(button.layer?.backgroundColor == RGBA(0x1F7A46).cgColor)
        root.accent = .pink
        #expect(seen == [Theme.resolve(scheme: .dark, accent: .pink)])
        button.refresh()
        #expect(button.layer?.backgroundColor == RGBA(0xB93A7A).cgColor)
        root.accent = .pink
        #expect(seen.count == 1)

        observation.cancel()
        root.accent = .teal
        #expect(seen.count == 1)
    }

    @Test func themeRootAdoptsAnotherViewsTheme() {
        // A panel's root copies the theme of the view it was opened from.
        let source = ThemeRoot(accent: .orange)
        source.appearance = Scheme.dark.appearance
        let panel = ThemeRoot()
        panel.appearance = Scheme.light.appearance
        let label = Label("Open", tone: .accent)
        panel.addSubview(label)
        panel.adopt(source.theme)
        #expect(panel.theme == source.theme)
        #expect(label.interfaceTheme == source.theme)
        #expect(
            label.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                == RGBA(0xF2A65A).nsColor
        )
    }

    @Test func labelMeasuresAndStylesItsText() {
        let label = Label("Grid layout draft", style: .compact)
        let font = label.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == 12.5)
        #expect(label.fittingSize.width == label.textWidth + 2 * Label.inset)
        #expect(label.fittingSize.width >= ceil(label.cell?.cellSize.width ?? .infinity))
        #expect(!label.isEditable && !label.isSelectable && !label.drawsBackground && !label.isBezeled)
        label.text = "Grid"
        #expect(label.stringValue == "Grid")
        #expect(label.fittingSize.width < 60)
        // Only the title is tracked; other styles keep the font's own kerning.
        let title = Label("Start", style: .title)
        #expect(title.attributedStringValue.attribute(.kern, at: 0, effectiveRange: nil) as? CGFloat == -0.28)
        #expect(label.attributedStringValue.attribute(.kern, at: 0, effectiveRange: nil) == nil)
    }

    /// A label is met as its cell, so naming or hiding the label names or hides the cell.
    @Test func aLabelIsNamedAndHiddenThroughTheCellAssistiveTechnologyMeets() throws {
        let holder = NSView()
        let label = Label("Grid layout")
        holder.addSubview(label)
        func met() -> [NSObject] { children(of: holder) }
        let cell = try #require(label.cell)
        #expect(met() == [cell])
        label.automationIdentifier = "kit.label"
        #expect(cell.accessibilityIdentifier() == "kit.label")
        label.setAccessibilityElement(false)
        #expect(met().isEmpty)
    }
}
