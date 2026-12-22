import AppKit
import Testing

@testable import Interface

/// The controls a permission surface is built from: the chip, the icon tile, the level meter, the
/// radio list and the checkbox with a line of detail.
@MainActor
@Suite("Permission controls")
struct PermissionControlTests {

    /// Checks a pair against WCAG 2 on the surfaces the control is shown on.
    private func check(
        _ ink: RGBA,
        on fill: RGBA,
        over backdrops: [RGBA],
        atLeast ratio: Double,
        _ what: String
    ) {
        for backdrop in backdrops {
            let measured = ink.contrast(against: fill.composited(over: backdrop))
            #expect(measured >= ratio, "\(what): \(ink) on \(fill) over \(backdrop) is \(measured)")
        }
    }

    @Test(arguments: StyleTests.themes)
    func tonesAreTheDesignsTintsAndInks(theme: Theme) {
        let palette = theme.palette
        let tint = Double(0x2E) / 255
        #expect(
            StatusToneStyle.resolve(.ask, theme)
                == StatusToneAppearance(fill: palette.accent.withAlpha(tint), ink: palette.accentText)
        )
        #expect(
            StatusToneStyle.resolve(.live, theme)
                == StatusToneAppearance(fill: palette.danger.withAlpha(tint), ink: palette.dangerText)
        )
        #expect(
            StatusToneStyle.resolve(.quiet, theme)
                == StatusToneAppearance(fill: palette.hover, ink: palette.text2)
        )
        #expect(IconTileStyle.side == 32)
        // A chip sits in the address field or on the window, a tile on a raised surface.
        for tone in StatusTone.allCases {
            let look = StatusToneStyle.resolve(tone, theme)
            let backdrops = [palette.field, palette.window, palette.raised]
            check(look.ink, on: look.fill, over: backdrops, atLeast: 4.5, "\(tone)")
        }
    }

    @Test(arguments: StyleTests.themes)
    func chipStates(theme: Theme) {
        let palette = theme.palette
        func look(_ tone: StatusTone, on: Bool = false, _ interaction: InteractionOverride = [])
            -> StatusChipAppearance
        {
            StatusChipStyle.resolve(StatusChipState(tone: tone, isOn: on, interaction: interaction), theme)
        }
        for tone in StatusTone.allCases {
            let rest = StatusToneStyle.resolve(tone, theme)
            #expect(look(tone) == StatusChipAppearance(fill: rest.fill, ink: rest.ink, glow: nil))
            // Under the pointer, pressed and with its panel open the fill is stronger and the ink stays.
            #expect(look(tone, .hovered).fill != rest.fill)
            #expect(look(tone, .hovered) == look(tone, .pressed))
            #expect(look(tone, on: true) == look(tone, .hovered))
            #expect(look(tone, .hovered).ink == rest.ink)
            #expect(
                look(tone, .focused)
                    == StatusChipAppearance(fill: rest.fill, ink: rest.ink, glow: palette.glow)
            )
            #expect(look(tone, [.disabled, .hovered, .focused]) == look(tone))
            for interaction: InteractionOverride in [[], .hovered] {
                let chip = look(tone, interaction)
                check(
                    chip.ink,
                    on: chip.fill,
                    over: [palette.field, palette.window],
                    atLeast: 4.5,
                    "\(tone) chip"
                )
            }
        }
    }

    @Test func aChipShowsItsIconsAndTitleAndTakesAPress() throws {
        let chip = StatusChip(icons: [.camera, .microphone], title: "In use", tone: .live)
        chip.automationIdentifier = "address.permission"
        #expect(chip.accessibilityRole() == .button)
        #expect(chip.accessibilityLabel() == "In use")
        #expect(children(of: chip).isEmpty)
        // Eight at each end, two icons of 13 with 5 after each, and the title.
        let text = ceil(
            NSAttributedString(string: "In use", attributes: [.font: TextStyle.captionStrong.font]).size()
                .width
        )
        #expect(chip.fittingSize == NSSize(width: 16 + 2 * 18 + text, height: 22))
        chip.icons = [.screen]
        #expect(chip.fittingSize.width == 16 + 18 + text)
        chip.title = "Sharing a window"
        #expect(chip.accessibilityLabel() == "Sharing a window")
        #expect(chip.fittingSize.width > 16 + 18 + text)

        var presses = 0
        chip.onPress = { presses += 1 }
        #expect(chip.accessibilityPerformPress())
        chip.keyboardFocus = .always
        #expect(chip.acceptsFirstResponder)
        chip.keyDown(with: try key(" ", code: 49))
        #expect(presses == 2)

        chip.tone = .ask
        chip.isOn = true
        #expect(chip.state == StatusChipState(tone: .ask, isOn: true))
        let root = ThemeRoot()
        root.appearance = Scheme.light.appearance
        root.addSubview(chip)
        chip.refresh()
        let theme = Theme.resolve(scheme: .light, accent: .blue)
        #expect(chip.layer?.backgroundColor == StatusChipStyle.resolve(chip.state, theme).fill.cgColor)
        #expect(chip.layer?.cornerRadius == 6)

        let tile = IconTile(.camera, tone: .live)
        root.addSubview(tile)
        tile.refresh()
        #expect(tile.fittingSize == NSSize(width: 32, height: 32))
        #expect(tile.layer?.backgroundColor == StatusToneStyle.resolve(.live, theme).fill.cgColor)
        #expect(tile.layer?.cornerRadius == 8)
        #expect(!tile.isAccessibilityElement())
    }

    @Test(arguments: StyleTests.themes)
    func theLevelMeterIsGreenOnTheTrack(theme: Theme) {
        let look = LevelMeterStyle.resolve(theme)
        #expect(look == LevelMeterAppearance(track: theme.palette.track, fill: theme.hue(.green).solid))
        #expect(look.fill.contrast(against: theme.palette.raised) >= 3)
    }

    @Test func theLevelMeterFillsThePartItsLevelSays() {
        let meter = LevelMeter(level: 0.25)
        meter.frame = NSRect(x: 0, y: 0, width: 200, height: 4)
        #expect(meter.fittingSize.height == 4)
        #expect(meter.barFrame == NSRect(x: 0, y: 0, width: 50, height: 4))
        #expect(meter.accessibilityRole() == .levelIndicator)
        #expect(meter.accessibilityLabel() == "Input level")
        #expect(meter.accessibilityValue() as? Double == 0.25)
        // A level outside the range is held to its nearest end.
        let levels: [(Double, CGFloat)] = [(1.5, 200), (-2, 0), (.nan, 0), (1, 200), (0.5, 100)]
        for (level, width) in levels {
            meter.level = level
            #expect(meter.barFrame.width == width)
        }
        #expect(meter.level == 0.5)
        #expect(LevelMeter(level: 7).level == 1)
        #expect(meter.hitTest(NSPoint(x: 2, y: 2)) == nil)
    }

    @Test(arguments: StyleTests.themes)
    func radioRowStates(theme: Theme) {
        let palette = theme.palette
        func look(_ selected: Bool, hovered: Bool = false, _ interaction: InteractionOverride = [])
            -> RadioRowAppearance
        {
            RadioListStyle.resolve(
                RadioRowState(isSelected: selected, isHovered: hovered, interaction: interaction),
                theme
            )
        }
        #expect(
            look(true)
                == RadioRowAppearance(
                    fill: palette.hover,
                    mark: palette.accent,
                    dot: palette.onAccent,
                    ink: palette.text,
                    detail: palette.text2,
                    outline: nil,
                    glow: nil
                )
        )
        #expect(
            look(false)
                == RadioRowAppearance(
                    fill: .clear,
                    mark: palette.field,
                    dot: .clear,
                    ink: palette.text,
                    detail: palette.text2,
                    outline: palette.textMenu,
                    glow: nil
                )
        )
        #expect(look(false, hovered: true).outline == palette.text2)
        // Only the selected row shows the list's focus.
        #expect(look(true, .focused).glow == palette.glow)
        #expect(look(false, .focused).glow == nil)
        #expect(look(true, [.focused, .disabled]).glow == nil)
        #expect(look(true, .disabled).ink == palette.disabled)
        #expect(look(false, hovered: true, .disabled).outline == palette.disabled)
        for selected in [false, true] {
            let row = look(selected)
            check(row.ink, on: row.fill, over: [palette.raised], atLeast: 4.5, "radio title")
            check(row.detail, on: row.fill, over: [palette.raised], atLeast: 4.5, "radio detail")
        }
        check(look(true).mark, on: palette.hover, over: [palette.raised], atLeast: 3, "radio mark")
        check(palette.textMenu, on: palette.field, over: [palette.raised], atLeast: 3, "radio ring")
    }

    @Test func theRadioListSelectsWithArrowsPressesAndThePointer() throws {
        let list = RadioList(
            [
                RadioList.Item("System default", detail: "Built-in Speakers"),
                RadioList.Item("External Display", detail: "Connected by USB-C"),
                RadioList.Item("Headphones"),
            ],
            label: "Sound output"
        )
        list.automationIdentifier = "output"
        // Three rows of 44 with 2 between them.
        #expect(list.fittingSize.height == 136)
        list.frame = NSRect(x: 0, y: 0, width: 312, height: 136)
        list.layoutSubtreeIfNeeded()
        #expect(list.frame(ofRow: 1) == NSRect(x: 0, y: 46, width: 312, height: 44))
        var seen: [Int] = []
        list.onChange = { seen.append($0) }

        #expect(list.accessibilityRole() == .radioGroup)
        #expect(list.accessibilityLabel() == "Sound output")
        #expect(list.accessibilityValue() as? String == "System default")
        let rows = elements(of: list)
        #expect(rows.map { $0.accessibilityRole() } == [.radioButton, .radioButton, .radioButton])
        #expect(rows.map { $0.accessibilityLabel() } == ["System default", "External Display", "Headphones"])
        #expect(rows.map { $0.accessibilityHelp() } == ["Built-in Speakers", "Connected by USB-C", nil])
        #expect(rows.map { $0.accessibilityValue() as? Int } == [1, 0, 0])
        #expect(rows.map { $0.accessibilityIdentifier() } == ["output.0", "output.1", "output.2"])
        #expect(rows.allSatisfy { ($0.accessibilityChildren() ?? []).isEmpty })

        // Down and Up move the selection and stop at the ends.
        list.keyDown(with: try key("\u{F701}", code: 125))
        list.keyDown(with: try key("\u{F701}", code: 125))
        list.keyDown(with: try key("\u{F701}", code: 125))
        #expect(list.selectedIndex == 2)
        list.keyDown(with: try key("\u{F700}", code: 126))
        #expect(seen == [1, 2, 1])
        // Return and Space change nothing: the selection is the answer, and a button gives it.
        list.keyDown(with: try key("\r", code: 36))
        list.keyDown(with: try key(" ", code: 49))
        #expect(!list.accessibilityPerformPress())
        #expect(seen == [1, 2, 1])

        // Assistive technology presses a row; the selected one reports it.
        #expect(rows[0].accessibilityPerformPress())
        #expect(seen == [1, 2, 1, 0])
        #expect(rows.map { $0.isAccessibilitySelected() } == [true, false, false])
        #expect((list.accessibilitySelectedChildren()?.first as? NSObject) === (rows[0] as? NSObject))

        // A press that ends on a row selects it.
        let window = testWindow()
        window.contentView?.addSubview(list)
        let onThird = list.convert(NSPoint(x: 40, y: 110), to: nil)
        list.mouseDown(with: try mouse(.leftMouseDown, at: onThird, in: window))
        list.mouseUp(with: try mouse(.leftMouseUp, at: onThird, in: window))
        #expect(list.selectedIndex == 2)

        list.isEnabled = false
        list.select(0)
        #expect(!rows[0].accessibilityPerformPress())
        #expect(seen == [1, 2, 1, 0, 2])
        #expect(list.state(of: 2) == RadioRowState(isSelected: true, interaction: .disabled))
    }

    @Test(arguments: StyleTests.themes)
    func detailCheckboxStates(theme: Theme) {
        let palette = theme.palette
        func look(_ isOn: Bool, _ interaction: InteractionOverride = []) -> DetailCheckboxAppearance {
            DetailCheckboxStyle.resolve(ToggleState(isOn: isOn, interaction: interaction), theme)
        }
        #expect(
            look(false)
                == DetailCheckboxAppearance(
                    fill: palette.field,
                    mark: .clear,
                    ink: palette.text,
                    detail: palette.text2,
                    outline: palette.textMenu,
                    glow: nil
                )
        )
        #expect(
            look(true)
                == DetailCheckboxAppearance(
                    fill: palette.accent,
                    mark: palette.onAccent,
                    ink: palette.text,
                    detail: palette.text2,
                    outline: nil,
                    glow: nil
                )
        )
        #expect(look(false, .hovered).outline == palette.text2)
        #expect(look(true, .hovered).fill != palette.accent)
        #expect(look(false, .focused).glow == palette.glow)
        #expect(look(true, [.disabled, .focused]).glow == nil)
        #expect(look(false, .disabled).ink == palette.disabled)
        check(look(true).mark, on: look(true).fill, over: [palette.raised], atLeast: 3, "check mark")
        check(palette.textMenu, on: palette.field, over: [palette.raised], atLeast: 3, "box ring")
        check(look(false).detail, on: .clear, over: [palette.raised], atLeast: 4.5, "detail")
    }

    @Test func theDetailCheckboxWrapsItsDetailAndTogglesOnAPress() throws {
        let detail = "Otherwise access ends when the call stops or you leave the site."
        let box = DetailCheckbox("Remember for this site", detail: detail)
        #expect(box.accessibilityRole() == .checkBox)
        #expect(box.accessibilityLabel() == "Remember for this site")
        #expect(box.accessibilityHelp() == detail)
        #expect(box.accessibilityValue() as? Int == 0)
        #expect(children(of: box).isEmpty)
        #expect(box.boxFrame == NSRect(x: 0, y: 0, width: 18, height: 18))

        // A narrower box needs more lines, and without detail it is as high as its box.
        let wide = box.height(forWidth: 600)
        let narrow = box.height(forWidth: 200)
        #expect(narrow > wide)
        #expect(box.fittingSize.height == wide)
        #expect(DetailCheckbox("Remember").height(forWidth: 200) == 18)
        #expect(DetailCheckbox("Remember").accessibilityHelp() == nil)

        var seen: [Bool] = []
        box.onChange = { seen.append($0) }
        #expect(box.accessibilityPerformPress())
        #expect(box.isChecked)
        #expect(box.accessibilityValue() as? Int == 1)
        box.keyDown(with: try key(" ", code: 49))
        box.isEnabled = false
        box.performPress()
        #expect(seen == [true, false])
    }

    @Test(arguments: StyleTests.themes)
    func controlsOnARaisedSurface(theme: Theme) {
        let palette = theme.palette
        // A secondary button has a fill of its own there, since the surface has the colour it rests in.
        let rest = ButtonStyle.resolve(ButtonState(kind: .secondary, isOnPanel: true), theme)
        #expect(
            rest
                == ButtonAppearance(
                    fill: palette.button,
                    ink: palette.text,
                    outline: palette.outline,
                    glow: nil
                )
        )
        #expect(rest.fill != palette.raised)
        let hovered = ButtonStyle.resolve(
            ButtonState(kind: .secondary, interaction: .hovered, isOnPanel: true),
            theme
        )
        #expect(hovered.fill == palette.button.mixed(with: palette.text, amount: ButtonStyle.hoverShift))
        let focused = ButtonStyle.resolve(
            ButtonState(kind: .secondary, interaction: .focused, isOnPanel: true),
            theme
        )
        #expect(focused.outline == palette.accent && focused.glow == palette.glow)
        for interaction: InteractionOverride in [[], .hovered, .pressed] {
            let look = ButtonStyle.resolve(
                ButtonState(kind: .secondary, interaction: interaction, isOnPanel: true),
                theme
            )
            check(look.ink, on: look.fill, over: [palette.raised], atLeast: 4.5, "button on a panel")
        }
        // The other kinds, and a disabled button, look the same wherever they are.
        for kind in Button.Kind.allCases where kind != .secondary {
            #expect(
                ButtonStyle.resolve(ButtonState(kind: kind, isOnPanel: true), theme)
                    == ButtonStyle.resolve(ButtonState(kind: kind), theme)
            )
        }
        #expect(
            ButtonStyle.resolve(ButtonState(kind: .secondary, interaction: .disabled, isOnPanel: true), theme)
                == ButtonStyle.resolve(ButtonState(kind: .secondary, interaction: .disabled), theme)
        )

        // A dropdown's ring is the surface's outline there.
        #expect(DropdownStyle.resolve(DropdownState(isOnPanel: true), theme).outline == palette.outline)
        #expect(DropdownStyle.resolve(DropdownState(), theme).outline == palette.border)
        #expect(
            DropdownStyle.resolve(DropdownState(interaction: .focused, isOnPanel: true), theme)
                == DropdownStyle.resolve(DropdownState(interaction: .focused), theme)
        )
    }

    @Test func aCompactDropdownIsLowerWithSmallerText() {
        let dropdown = Dropdown(["Ask", "Allowed this time", "Block"], label: "Camera")
        #expect(dropdown.fittingSize.height == 30)
        let regular = dropdown.fittingSize.width
        dropdown.size = .compact
        #expect(dropdown.fittingSize.height == 28)
        #expect(dropdown.fittingSize.width <= regular)
        #expect(Dropdown.Size.compact.radius == 7)
        #expect(Dropdown.Size.compact.text == .compact)
        #expect(Dropdown.Size.regular.radius == 8)
        dropdown.isOnPanel = true
        #expect(dropdown.state == DropdownState(isOnPanel: true))
        let button = Button("Not Now")
        button.isOnPanel = true
        #expect(button.state == ButtonState(kind: .secondary, isOnPanel: true))
    }
}
