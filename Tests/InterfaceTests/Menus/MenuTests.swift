import AppKit
import Testing

@testable import Interface

/// Menus opened from a window that is never ordered front. Keys are given to the menu as its key
/// monitor gives them, the pointer is replaced by the events a list's tracking area would receive,
/// and the delay before a submenu opens is moved by hand.
@MainActor
@Suite("Menus", .serialized)
struct MenuTests {
    private struct Host {
        let window: NSWindow
        let anchor: Button
        let scheduler = ManualScheduler()
    }

    private func host() -> Host {
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 300, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        let root = ThemeRoot(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        let anchor = Button("Menu")
        anchor.frame = NSRect(x: 20, y: 240, width: 80, height: 32)
        root.addSubview(anchor)
        return Host(window: window, anchor: anchor)
    }

    /// Two commands, a menu two levels deep, a disabled item and two more commands. Chosen titles
    /// are appended to `chosen`.
    private func elements(_ chosen: @escaping @MainActor (String) -> Void = { _ in }) -> [MenuElement] {
        func item(
            _ title: String,
            shortcut: String? = nil,
            checked: Bool = false,
            enabled: Bool = true,
            submenu: [MenuElement]? = nil
        ) -> MenuElement {
            let name = title.lowercased().replacingOccurrences(of: " ", with: "-")
            return .item(
                MenuItem(
                    id: title,
                    title: title,
                    shortcut: shortcut,
                    isChecked: checked,
                    isEnabled: enabled,
                    submenu: submenu,
                    identifier: "sample.\(name)",
                    action: { chosen(title) }
                )
            )
        }
        return [
            item("New tab", shortcut: "⌘T"),
            item("New window", shortcut: "⌘N"),
            .separator,
            item(
                "Lists",
                submenu: [
                    item("Show bar", checked: true),
                    item("Sort", submenu: [item("By name"), item("By date")]),
                    item("Import", enabled: false),
                ]
            ),
            item("Notes", enabled: false),
            item("Settings", shortcut: "⌘,"),
            item("Sidebar"),
        ]
    }

    private func key(
        _ characters: String,
        code: UInt16 = 0,
        at time: TimeInterval = 0,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: time,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: code
            )
        )
    }

    private enum Arrow: UInt16 {
        case left = 123
        case right = 124
        case down = 125
        case up = 126
    }

    private func press(_ arrow: Arrow, in menu: PopupMenu) throws {
        #expect(menu.keyDown(with: try key("", code: arrow.rawValue)))
    }

    private func highlighted(_ menu: PopupMenu) -> [String?] {
        menu.levels.map { $0.view.highlightedID?.base as? String }
    }

    /// Moves the pointer onto an item, as the list's tracking area reports it.
    private func point(at title: String, in level: PopupMenu.Level) throws {
        let frame = try #require(level.view.list.frame(ofRow: title))
        let event = try #require(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: level.view.list.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: level.panel.window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 0,
                pressure: 0
            )
        )
        level.view.mouseEntered(with: event)
        level.view.list.mouseMoved(with: event)
    }

    // MARK: Style

    @Test(arguments: StyleTests.themes)
    func itemStates(theme: Theme) {
        let palette = theme.palette
        func look(
            highlighted: Bool = false,
            enabled: Bool = true,
            checked: Bool = false,
            opens: Bool = false
        ) -> MenuItemAppearance {
            MenuStyle.resolve(
                MenuItemState(
                    isHighlighted: highlighted,
                    isEnabled: enabled,
                    isChecked: checked,
                    opensSubmenu: opens
                ),
                theme
            )
        }
        func colours(_ look: MenuItemAppearance) -> [RGBA] { [look.fill, look.ink, look.secondary] }
        // At rest the shortcut is quieter than the title; highlighted, both are on the accent.
        #expect(colours(look()) == [.clear, palette.text, palette.textMenu])
        #expect(colours(look(highlighted: true)) == [palette.accent, palette.onAccent, palette.onAccent])
        // A disabled item is dimmed and never shows the highlight.
        #expect(colours(look(enabled: false)) == [.clear, palette.disabled, palette.disabled])
        #expect(look(highlighted: true, enabled: false) == look(enabled: false))
        // The check and the submenu mark follow the item alone, in every other state.
        for highlighted in [false, true] {
            for enabled in [false, true] {
                for checked in [false, true] {
                    for opens in [false, true] {
                        let look = look(
                            highlighted: highlighted,
                            enabled: enabled,
                            checked: checked,
                            opens: opens
                        )
                        #expect(look.showsCheck == checked)
                        #expect(look.showsDisclosure == opens)
                        #expect(
                            colours(look)
                                == colours(
                                    MenuStyle.resolve(
                                        MenuItemState(isHighlighted: highlighted, isEnabled: enabled),
                                        theme
                                    )
                                )
                        )
                    }
                }
            }
        }
    }

    @Test func anItemIsDrawnAsARowThatKeepsRoomForACheckWhenAnyItemHasOne() throws {
        let theme = Theme.resolve(scheme: .light, accent: .blue)
        let plain = MenuItem(id: 0, title: "Zoom", trailing: "100%", shortcut: "⌘+", identifier: "zoom")
        let row = MenuStyle.row(for: plain, reservesCheck: false, theme)
        #expect(row.title == "Zoom" && row.trailing == "100%" && row.shortcut == "⌘+")
        #expect(row.check == .none && !row.showsDisclosure && row.isEnabled)
        #expect(row.identifier == "zoom")
        #expect(MenuStyle.row(for: plain, reservesCheck: true, theme).check == .off)
        let checked = MenuItem(id: 1, title: "Green", isChecked: true, isEnabled: false, indentation: 2)
        let other = MenuStyle.row(for: checked, reservesCheck: true, theme)
        #expect(other.check == .on && !other.isEnabled && other.indentation == 2)
        let parent = MenuItem(id: 2, title: "Colour", submenu: [.item(checked)])
        #expect(MenuStyle.row(for: parent, reservesCheck: false, theme).showsDisclosure)

        // A menu with a checked item gives every item a check or its absence as a value.
        let colours = MenuView([.item(plain), .separator, .item(checked)], label: "Colour")
        #expect(colours.list.rows.map(\.check) == [.off, .on])
        #expect(
            MenuView([.item(plain), .item(parent)], label: "View").list.rows.map(\.check) == [.none, .none]
        )
        // An indented title starts further in, and the menu is never narrower than the least width.
        let flat = MenuView(
            [.item(MenuItem(id: 0, title: "A long enough title to set the width"))],
            label: ""
        )
        let indented = MenuView(
            [.item(MenuItem(id: 0, title: "A long enough title to set the width", indentation: 2))],
            label: ""
        )
        #expect(
            indented.fittingSize.width - flat.fittingSize.width == 2 * ListPanelStyle.indentation
        )
        // The title itself is drawn that much further in.
        func titleX(_ menu: MenuView) throws -> CGFloat {
            menu.frame = NSRect(origin: .zero, size: NSSize(width: 400, height: menu.fittingSize.height))
            menu.layoutSubtreeIfNeeded()
            let labels = menu.list.subviews.flatMap(\.subviews).compactMap { $0 as? Label }
            return try #require(labels.first { $0.text.hasPrefix("A long") }).frame.minX
        }
        #expect(try titleX(indented) - titleX(flat) == 2 * ListPanelStyle.indentation)
        #expect(
            MenuView([.item(MenuItem(id: 0, title: "Go"))], label: "").fittingSize.width
                == MenuStyle.minimumWidth
        )
    }

    // MARK: Keys

    @Test func keysAreReadAsMenuKeys() throws {
        #expect(MenuKey(try key("", code: 126)) == .up)
        #expect(MenuKey(try key("", code: 125)) == .down)
        #expect(MenuKey(try key("", code: 123)) == .left)
        #expect(MenuKey(try key("", code: 124)) == .right)
        #expect(MenuKey(try key("\r", code: 36)) == .choose)
        #expect(MenuKey(try key(" ", code: 49)) == .choose)
        #expect(MenuKey(try key("\u{1B}", code: 53)) == .escape)
        #expect(MenuKey(try key("s", code: 1)) == .text("s"))
        // Tab, a function key and a key with Control are not text.
        #expect(MenuKey(try key("\t", code: 48)) == nil)
        #expect(MenuKey(try key("\u{F704}", code: 122)) == nil)
        #expect(MenuKey(try key("s", code: 1, modifiers: .control)) == nil)
    }

    @Test func typedTextSelectsTheTitleItStarts() {
        let titles: [String?] = ["New tab", "New window", nil, "Settings", "Sidebar", "Édition"]
        var typing = MenuTypeSelect()
        // One key typed again goes on to the next title it starts, and round.
        #expect(typing.select("s", at: 0, among: titles, current: nil) == 3)
        #expect(typing.select("s", at: 0.3, among: titles, current: 3) == 4)
        #expect(typing.select("S", at: 0.6, among: titles, current: 4) == 3)
        // After a pause the typing starts again. Keys close together spell one start, and the
        // selected title stays while it still fits.
        #expect(typing.select("n", at: 5, among: titles, current: 3) == 0)
        #expect(typing.select("e", at: 5.2, among: titles, current: 0) == 0)
        #expect(typing.select("w", at: 5.4, among: titles, current: 0) == 0)
        #expect(typing.select(" ", at: 5.6, among: titles, current: 0) == 0)
        #expect(typing.select("w", at: 5.8, among: titles, current: 0) == 1)
        #expect(typing.typed == "new w")
        // Exactly the pause is still the same word; a moment more is a new one.
        #expect(typing.select("x", at: 5.8 + MenuStyle.typingPause, among: titles, current: 1) == nil)
        #expect(typing.typed == "new wx")
        #expect(typing.select("e", at: 7.9, among: titles, current: 1) == 5)
        // A title that cannot be selected is passed over, and nothing fits an unknown start.
        #expect(typing.select("n", at: 20, among: [nil, "Notes"], current: nil) == 1)
        #expect(typing.select("q", at: 40, among: titles, current: 2) == nil)
        #expect(typing.select("q", at: 60, among: [], current: nil) == nil)
    }

    @Test func theKeyboardMovesThroughTheMenusAndChooses() throws {
        let host = host()
        var chosen: [String] = []
        var wasShownWhenChosen: [Bool] = []
        var menu: PopupMenu?
        let popup = PopupMenu(
            elements { title in
                chosen.append(title)
                wasShownWhenChosen.append(menu?.isShown ?? false)
            },
            label: "Sample",
            scheduler: host.scheduler
        )
        menu = popup
        var dismissals = 0
        popup.onDismiss = { dismissals += 1 }
        // A closed menu takes no key.
        #expect(!popup.keyDown(with: try key("", code: Arrow.down.rawValue)))

        popup.show(relativeTo: host.anchor)
        #expect(popup.isShown && popup.levels.count == 1)
        // No panel takes the keyboard from the window.
        #expect(!popup.levels[0].panel.window.canBecomeKey)
        #expect(highlighted(popup) == [nil])

        // Down and Up pass over the separator and the disabled item, and go round the ends.
        var seen: [String?] = []
        for _ in 0..<6 {
            try press(.down, in: popup)
            seen.append(highlighted(popup)[0])
        }
        #expect(seen == ["New tab", "New window", "Lists", "Settings", "Sidebar", "New tab"])
        try press(.up, in: popup)
        #expect(highlighted(popup) == ["Sidebar"])
        // Right does nothing on an item without a menu.
        try press(.right, in: popup)
        #expect(popup.levels.count == 1)
        try press(.up, in: popup)
        try press(.up, in: popup)
        #expect(highlighted(popup) == ["Lists"])

        // Moving onto an item with a menu does not open it; Right does, and enters it.
        #expect(popup.levels.count == 1 && host.scheduler.waiting == 0)
        try press(.right, in: popup)
        #expect(highlighted(popup) == ["Lists", "Show bar"])
        #expect(popup.activeDepth == 1)
        #expect(popup.levels[1].parentID == AnyHashable("Lists"))
        #expect(popup.levels[1].panel.window.parent === popup.levels[0].panel.window)
        try press(.down, in: popup)
        try press(.right, in: popup)
        #expect(highlighted(popup) == ["Lists", "Sort", "By name"])
        #expect(popup.activeDepth == 2)

        // Escape closes one menu and gives the keys to the one before it.
        #expect(popup.keyDown(with: try key("\u{1B}", code: 53)))
        #expect(highlighted(popup) == ["Lists", "Sort"])
        #expect(popup.activeDepth == 1 && dismissals == 0)
        try press(.down, in: popup)
        #expect(highlighted(popup) == ["Lists", "Show bar"])
        // Left closes the menu it is in, and does nothing in the first.
        try press(.left, in: popup)
        #expect(highlighted(popup) == ["Lists"])
        try press(.left, in: popup)
        #expect(popup.isShown && popup.levels.count == 1 && popup.activeDepth == 0)

        // Return on an item with a menu opens it, and moving on in the first menu closes it.
        #expect(popup.keyDown(with: try key("\r", code: 36)))
        #expect(highlighted(popup) == ["Lists", "Show bar"])
        try press(.left, in: popup)
        // Typing selects by title; a key the menu has no use for is taken and changes nothing.
        #expect(popup.keyDown(with: try key("s", code: 1, at: 10)))
        #expect(popup.keyDown(with: try key("i", code: 34, at: 10.1)))
        #expect(highlighted(popup) == ["Sidebar"])
        #expect(popup.keyDown(with: try key("\t", code: 48, at: 10.2)))
        #expect(popup.keyDown(with: try key("n", code: 45, at: 30)))
        #expect(highlighted(popup) == ["New tab"])
        #expect(popup.keyDown(with: try key("n", code: 45, at: 30.1)))
        #expect(highlighted(popup) == ["New window"])

        // Space chooses: the menu closes first, then the item's action runs.
        #expect(chosen.isEmpty)
        #expect(popup.keyDown(with: try key(" ", code: 49, at: 40)))
        #expect(chosen == ["New window"] && wasShownWhenChosen == [false])
        #expect(!popup.isShown && popup.levels.isEmpty && dismissals == 1)

        // Return chooses in a menu opened from an item, and closes every menu.
        popup.show(relativeTo: host.anchor)
        #expect(highlighted(popup) == [nil])
        #expect(popup.keyDown(with: try key("l", code: 37, at: 50)))
        try press(.right, in: popup)
        #expect(popup.keyDown(with: try key("\r", code: 36, at: 50)))
        #expect(chosen == ["New window", "Show bar"] && wasShownWhenChosen == [false, false])
        #expect(!popup.isShown && dismissals == 2)

        // With nothing highlighted Return chooses nothing. Escape in the first menu closes it.
        popup.show(relativeTo: host.anchor)
        #expect(popup.keyDown(with: try key("\r", code: 36, at: 60)))
        #expect(popup.isShown && chosen.count == 2)
        #expect(popup.keyDown(with: try key("\u{1B}", code: 53, at: 60)))
        #expect(!popup.isShown && dismissals == 3)

        // A key with Command closes the menu and is left to the application.
        popup.show(relativeTo: host.anchor)
        #expect(!popup.keyDown(with: try key("t", code: 17, at: 70, modifiers: .command)))
        #expect(!popup.isShown && dismissals == 4 && chosen.count == 2)
    }

    // MARK: Pointer

    @Test func thePointerHighlightsOpensAMenuAfterTheDelayAndChooses() throws {
        let host = host()
        var chosen: [String] = []
        let popup = PopupMenu(elements { chosen.append($0) }, label: "Sample", scheduler: host.scheduler)
        popup.show(relativeTo: host.anchor)
        let first = try #require(popup.levels.first)

        // The highlight follows the pointer, and never rests on a disabled item.
        try point(at: "New window", in: first)
        #expect(highlighted(popup) == ["New window"])
        try point(at: "Notes", in: first)
        #expect(highlighted(popup) == ["New window"])
        #expect(host.scheduler.waiting == 0)

        // Resting on an item with a menu opens it after the delay, and not before.
        try point(at: "Lists", in: first)
        host.scheduler.advance(by: MenuStyle.submenuDelay - 0.01)
        #expect(popup.levels.count == 1)
        host.scheduler.advance(by: 0.01)
        #expect(popup.levels.count == 2)
        // The menu opened by the pointer has no highlight, and the keys stay with the first.
        #expect(highlighted(popup) == ["Lists", nil])
        #expect(popup.activeDepth == 0)
        // Moving on with the keyboard closes it at once; the pointer back on the item opens it again.
        try press(.down, in: popup)
        #expect(highlighted(popup) == ["Settings"])
        try point(at: "Lists", in: first)
        host.scheduler.advance(by: MenuStyle.submenuDelay)
        #expect(highlighted(popup) == ["Lists", nil])
        // It opens beside its item: after the first menu, its first item level with that item.
        let parent = first.panel.window.convertToScreen(first.panel.surface.frame)
        let second = popup.levels[1]
        let child = second.panel.window.convertToScreen(second.panel.surface.frame)
        if second.panel.edge == .trailing {
            #expect(child.minX == parent.maxX + MenuStyle.submenuGap)
        } else {
            #expect(child.maxX == parent.minX - MenuStyle.submenuGap)
        }
        let item = try #require(first.view.frame(ofItem: "Lists"))
        let opened = try #require(second.view.frame(ofItem: "Show bar"))
        let itemOnScreen = first.panel.window.convertToScreen(first.view.convert(item, to: nil))
        let openedOnScreen = second.panel.window.convertToScreen(second.view.convert(opened, to: nil))
        // A menu that fits on the screen lines up; one moved to fit does not.
        let screen = try #require(host.window.screen ?? NSScreen.main).visibleFrame
        if child.minY > screen.minY + PopoverPanel.screenMargin {
            #expect(openedOnScreen.maxY == itemOnScreen.maxY)
        }

        // Passing over another item on the way into the open menu does not close it: the pointer
        // arrives before the delay ends, and the item the menu belongs to is highlighted again.
        try point(at: "Settings", in: first)
        #expect(highlighted(popup) == ["Settings", nil])
        #expect(host.scheduler.waiting == 1)
        try point(at: "Show bar", in: second)
        #expect(host.scheduler.waiting == 0)
        #expect(highlighted(popup) == ["Lists", "Show bar"])
        #expect(popup.activeDepth == 1)
        host.scheduler.advance(by: 1)
        #expect(popup.levels.count == 2)

        // A press on an item with a menu opens it at once.
        try point(at: "Sort", in: second)
        second.view.list.pressed(at: try #require(second.view.list.frame(ofRow: "Sort")).origin)
        #expect(popup.levels.count == 3)
        #expect(host.scheduler.waiting == 0)

        // Resting on an item without a menu closes the menus opened from that menu, after the delay.
        try point(at: "Settings", in: first)
        host.scheduler.advance(by: MenuStyle.submenuDelay - 0.01)
        #expect(popup.levels.count == 3)
        host.scheduler.advance(by: 0.01)
        #expect(popup.levels.count == 1 && popup.activeDepth == 0)

        // A press chooses the item under it and closes the menu; a disabled item ignores it.
        first.view.list.pressed(at: try #require(first.view.list.frame(ofRow: "Notes")).origin)
        #expect(popup.isShown && chosen.isEmpty)
        first.view.list.pressed(at: try #require(first.view.list.frame(ofRow: "Settings")).origin)
        #expect(chosen == ["Settings"])
        #expect(!popup.isShown)
        #expect(first.panel.window.parent == nil)
    }

    @Test func menusCloseWithTheMenuTheyWereOpenedFromAndWithTheWindow() throws {
        let host = host()
        let popup = PopupMenu(elements(), label: "Sample", scheduler: host.scheduler)
        var dismissals = 0
        popup.onDismiss = { dismissals += 1 }
        popup.show(at: NSPoint(x: 40, y: 40), in: host.anchor)
        try press(.down, in: popup)
        try press(.down, in: popup)
        try press(.down, in: popup)
        try press(.right, in: popup)
        try press(.down, in: popup)
        try press(.right, in: popup)
        let panels = popup.levels.map(\.panel)
        #expect(panels.count == 3 && panels.allSatisfy(\.isShown))

        // Closing a middle menu closes the one opened from it and keeps the first.
        popup.closeSubmenus(below: 0)
        #expect(popup.levels.count == 1 && popup.activeDepth == 0)
        #expect(panels.map(\.isShown) == [true, false, false])
        #expect(dismissals == 0)

        // The window losing key status closes everything, once.
        try press(.right, in: popup)
        #expect(popup.levels.count == 2)
        let open = popup.levels.map(\.panel)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
        #expect(!popup.isShown && popup.levels.isEmpty)
        #expect(open.allSatisfy { !$0.isShown })
        #expect(dismissals == 1)

        // A menu opened from a view of a panel closes when that panel does.
        let list = ListPanel([.row(ListRow(id: 0, title: "Reading"))], label: "Folder")
        let folder = PopoverPanel(content: list, mode: .passive)
        folder.show(relativeTo: host.anchor)
        popup.show(at: NSPoint(x: 10, y: 10), in: list)
        #expect(popup.isShown)
        #expect(popup.levels[0].panel.window.parent === folder.window)
        folder.dismiss()
        #expect(!popup.isShown && dismissals == 2)

        // A view outside any window has nowhere to open a menu from.
        popup.show(relativeTo: Button("Nowhere"))
        #expect(!popup.isShown && dismissals == 2)
    }

    @Test func aPressOutsideEveryMenuClosesThemAndAPressInsideDoesNot() throws {
        let host = host()
        let root = try #require(host.window.contentView)
        let popup = PopupMenu(elements(), label: "Sample", scheduler: host.scheduler)
        /// Gives a press at a point of a view to every open panel, as each one's monitor does.
        func pointerDown(in view: NSView, at point: NSPoint) {
            for panel in popup.levels.map(\.panel) {
                panel.pointerWentDown(in: view.window, at: view.convert(point, to: nil))
            }
        }
        func openTwoMenus(atPoint: Bool) throws {
            if atPoint {
                popup.show(at: NSPoint(x: 10, y: 10), in: host.anchor)
            } else {
                popup.show(relativeTo: host.anchor)
            }
            for _ in 0..<3 { try press(.down, in: popup) }
            try press(.right, in: popup)
            #expect(popup.levels.count == 2)
        }

        // A press in either menu belongs to the menus: on the first, with the second open, and on
        // the second.
        try openTwoMenus(atPoint: false)
        let first = popup.levels[0].view
        let second = popup.levels[1].view
        pointerDown(in: first, at: NSPoint(x: first.bounds.midX, y: 20))
        #expect(popup.levels.count == 2)
        pointerDown(in: second, at: NSPoint(x: second.bounds.midX, y: 20))
        #expect(popup.levels.count == 2)
        // A button's menu leaves a press on the button to the button, which closes the menu.
        let onAnchor = NSPoint(x: host.anchor.bounds.midX, y: host.anchor.bounds.midY)
        pointerDown(in: host.anchor, at: onAnchor)
        #expect(popup.isShown)
        // A press elsewhere in the window closes every menu.
        pointerDown(in: root, at: NSPoint(x: 300, y: 20))
        #expect(!popup.isShown && popup.levels.isEmpty)

        // A menu opened at a point closes on a press on the view it was opened in too.
        try openTwoMenus(atPoint: true)
        pointerDown(in: host.anchor, at: onAnchor)
        #expect(!popup.isShown)
    }

    @Test func aListReportsARightClickAndAControlClickOnARow() throws {
        let list = ListPanel(
            [
                .row(ListRow(id: 0, title: "Reading")),
                .row(ListRow(id: 1, title: "Empty", isEnabled: false)),
            ],
            label: "Folder"
        )
        list.frame = NSRect(origin: .zero, size: list.fittingSize)
        var asked: [AnyHashable?] = []
        var activated: [AnyHashable] = []
        list.onActivate = { activated.append($0) }
        func click(_ type: NSEvent.EventType, on id: Int, _ modifiers: NSEvent.ModifierFlags = []) throws {
            let frame = try #require(list.frame(ofRow: id))
            let event = try #require(
                NSEvent.mouseEvent(
                    with: type,
                    location: NSPoint(x: frame.midX, y: frame.midY),
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: 1
                )
            )
            switch type {
            case .rightMouseDown: list.rightMouseDown(with: event)
            case .leftMouseDown: list.mouseDown(with: event)
            default: list.mouseUp(with: event)
            }
        }
        list.onContextMenu = { id, _ in asked.append(id) }
        try click(.rightMouseDown, on: 0)
        try click(.leftMouseDown, on: 0, .control)
        // The control-click is no press: its release activates nothing.
        try click(.leftMouseUp, on: 0, .control)
        #expect(asked == [0, 0] && activated.isEmpty)
        // A disabled row is reported as no row. A plain click is still a press.
        try click(.rightMouseDown, on: 1)
        #expect(asked == [0, 0, nil])
        try click(.leftMouseDown, on: 0)
        try click(.leftMouseUp, on: 0)
        #expect(asked.count == 3 && activated == [0])
    }

    // MARK: Accessibility

    /// The elements assistive technology meets directly below an element, in its order.
    private func children(of element: NSObject) -> [NSObject] {
        let all = (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []
        return NSAccessibility.unignoredChildren(from: all).compactMap { $0 as? NSObject }
    }

    @Test func theAccessibilityTreeIsAMenuOfItemsInOrder() throws {
        let host = host()
        var chosen: [String] = []
        let popup = PopupMenu(elements { chosen.append($0) }, label: "Sample", scheduler: host.scheduler)
        popup.automationIdentifier = "sample"
        popup.show(relativeTo: host.anchor)

        // The panel's surface is a group named after the menu; the menu is its only element.
        let surface = popup.levels[0].panel.surface
        #expect(surface.accessibilityRole() == .group)
        #expect(surface.accessibilityLabel() == "Sample")
        #expect(surface.accessibilityIdentifier() == "sample")
        let menus = children(of: surface).compactMap { $0 as? NSView }
        #expect(menus.count == 1)
        let menu = try #require(menus.first)
        #expect(menu.accessibilityRole() == .menu)
        #expect(menu.accessibilityLabel() == "Sample")
        #expect(menu.accessibilityIdentifier() == "sample.list")

        // The items come top to bottom without the separator: a title, the shortcut as help.
        let items = children(of: menu).compactMap { $0 as? NSView }
        #expect(items.allSatisfy { $0.isAccessibilityElement() && $0.accessibilityRole() == .menuItem })
        #expect(
            items.map { $0.accessibilityLabel() }
                == ["New tab", "New window", "Lists", "Notes", "Settings", "Sidebar"]
        )
        #expect(items.map { $0.accessibilityHelp() } == ["⌘T", "⌘N", nil, nil, "⌘,", nil])
        #expect(
            items.map { $0.accessibilityIdentifier() } == [
                "sample.new-tab", "sample.new-window", "sample.lists", "sample.notes", "sample.settings",
                "sample.sidebar",
            ]
        )
        #expect(items.map { $0.isAccessibilityEnabled() } == [true, true, true, false, true, true])
        // No item of this menu is checked, so none has a value.
        #expect(items.allSatisfy { $0.accessibilityValue() == nil })
        #expect(items.map(\.frame.minY) == items.map(\.frame.minY).sorted(by: >))
        // The marks and texts of an item are not elements.
        #expect(items.allSatisfy { children(of: $0).isEmpty })
        // The highlight is the selection.
        popup.levels[0].view.highlightedID = "Settings"
        #expect(items.map { $0.isAccessibilitySelected() } == [false, false, false, false, true, false])

        // Pressing an item with a menu opens it in a panel of its own, named after the item.
        #expect(!items[3].accessibilityPerformPress())
        #expect(items[2].accessibilityPerformPress())
        #expect(popup.levels.count == 2 && chosen.isEmpty)
        let opened = popup.levels[1].panel.surface
        #expect(opened.accessibilityIdentifier() == "sample.lists.menu")
        #expect(opened.accessibilityLabel() == "Lists")
        let submenu = try #require(children(of: opened).first as? NSView)
        #expect(submenu.accessibilityRole() == .menu)
        #expect(submenu.accessibilityIdentifier() == "sample.lists.menu.list")
        let inner = children(of: submenu).compactMap { $0 as? NSView }
        #expect(inner.map { $0.accessibilityLabel() } == ["Show bar", "Sort", "Import"])
        // In a menu with a checked item the check is each item's value.
        #expect(inner.map { $0.accessibilityValue() as? Int } == [1, 0, 0])
        #expect(inner.map { $0.isAccessibilityEnabled() } == [true, true, false])

        // Pressing an item without a menu chooses it and closes every menu.
        #expect(inner[0].accessibilityPerformPress())
        #expect(chosen == ["Show bar"])
        #expect(!popup.isShown)
    }
}
