import AppKit
import Carbon.HIToolbox
import Interface
import Testing
import Workspace

@testable import Browser

/// Tab groups, driven through the window's actions and menus as the user's presses drive them.
extension ViewportTests {
    /// A window with three tabs, the first selected, and the first two in one group.
    private func windowWithAGroup(
        in browser: Browser
    ) throws -> (window: BrowserWindow, tabs: [BrowserTab], group: GroupID) {
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        let group = try #require(window.groupTabs([first.id, second.id], name: "Reading", color: .blue))
        #expect(window.strip.selected == first.id)
        return (window, [first, second, third], group)
    }

    private func group(_ id: GroupID, in window: BrowserWindow) throws -> TabGroup {
        try #require(window.strip.groups.first { $0.id == id })
    }

    private func typed(
        _ characters: String,
        code: Int,
        in window: NSWindow,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(code)
            )
        )
    }

    /// The field a window is editing, when its first responder is a field editor.
    private func editedField(in window: NSWindow?) -> NSView? {
        (window?.firstResponder as? NSText)?.delegate as? NSView
    }

    @Test func tabThroughTheToolbarToReachNewTabGroupAndEscapeBackToTheButton() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let host = try #require(window.window)
        let bar = window.toolbar
        let page = try #require(window.content(of: first) as? StartPage)
        page.search.keyboardFocus = .always
        try #require(window.address.onLeave(.forward))
        if NSApp.isFullKeyboardAccessEnabled {
            #expect(host.firstResponder === bar.downloads)
        } else {
            #expect(host.firstResponder === page.search)
        }
        window.openLocation(nil)
        // Make the same controls eligible without changing the system setting.
        for button in [
            bar.back, bar.forward, bar.reload, bar.address.star, bar.downloads, bar.bookmarksPanel, bar.more,
        ] {
            button.keyboardFocus = .always
        }
        let field = try #require(host.firstResponder as? NSTextView)
        field.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        try #require(host.firstResponder === bar.reload)
        host.sendEvent(try typed("\t", code: kVK_Tab, in: host))
        #expect(editedField(in: host) === bar.address.keyView)
        let editor = try #require(host.firstResponder as? NSTextView)
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(host.firstResponder === bar.downloads)
        host.sendEvent(try typed("\t", code: kVK_Tab, in: host))
        #expect(host.firstResponder === bar.bookmarksPanel)
        host.sendEvent(try typed("\t", code: kVK_Tab, in: host))
        try #require(host.firstResponder === bar.more)
        host.sendEvent(try typed(" ", code: kVK_Space, in: host))
        let popup = try #require(KitMenu.shown)
        let list = try #require(popup.levels.first?.view)
        let down = try typed("\u{F701}", code: kVK_DownArrow, in: host)
        for _ in list.elements {
            if list.highlightedItem?.title == "New Tab Group" { break }
            #expect(popup.keyDown(with: down))
        }
        #expect(list.highlightedItem?.title == "New Tab Group")
        #expect(popup.keyDown(with: try typed("\u{1B}", code: kVK_Escape, in: host)))
        #expect(!popup.isShown && host.firstResponder === bar.more)
        host.sendEvent(try typed("\t", code: kVK_Tab, in: host, modifiers: .shift))
        #expect(host.firstResponder === bar.bookmarksPanel)
        host.sendEvent(try typed("\t", code: kVK_Tab, in: host))
        host.sendEvent(try typed("\t", code: kVK_Tab, in: host))
        #expect(host.firstResponder === page.search)
    }

    /// The group items of a tab's menu, which come before Move Tab to New Window.
    private func groupTitles(in menu: NSMenu) -> [String] {
        let titles = menu.items.map(\.title).drop { $0 != "Add to New Group" }
        return Array(titles.prefix { $0 != "Move Tab to New Window" })
    }

    @Test func theTabMenuCommandPutsTheSelectedTabInANewGroupAndAsksForItsName() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)

        let menus = MenuCommands.mainMenu()
        let command = try #require(
            menus.main.item(withTitle: "Tab")?.submenu?.item(withTitle: "New Tab Group")
        )
        #expect(command.keyEquivalent == "g")
        #expect(command.keyEquivalentModifierMask == [.command, .option])
        #expect(command.action == #selector(BrowserWindow.newTabGroup(_:)))
        #expect(window.validateMenuItem(command))

        let action = try #require(command.action)
        #expect(NSApp.sendAction(action, to: window, from: command))
        let made = try #require(window.strip.groups.first)
        #expect(made.name == "New Group" && made.color == .blue && !made.isCollapsed)
        #expect(window.strip.runs == [.group(made, [first.id]), .loose([second.id])])
        #expect(window.tabStrip.chip(for: made.id)?.title == "New Group")
        // The panel for the name opens at the new chip; closing it leaves the group as it is.
        let editor = try #require(window.groupEditor)
        #expect(editor.panel.isShown)
        #expect(editor.field.text == "New Group")
        editor.panel.dismiss()
        #expect(window.groupEditor == nil)

        // A second group takes the first colour that is still free.
        window.select(second)
        window.newTabGroup(nil)
        window.groupEditor?.panel.dismiss()
        #expect(window.strip.groups.map(\.color) == [.blue, .orange])
        #expect(window.strip.runs.count == 2)
    }

    @Test(arguments: ["Rename…", "Colour", "Collapse Group", "Ungroup", "Close Group"])
    func theMenuBarActsOnTheSelectedTabsGroup(_ title: String) throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        let menu = try #require(MenuCommands.mainMenu().main.item(withTitle: "Tab")?.submenu)
        let delegate = try #require(menu.delegate as? TabGroupsMenu)
        delegate.fill(menu, from: window)
        let groupMenu = try #require(menu.item(withTitle: "Tab Group")?.submenu)
        let action = try #require(groupMenu.item(withTitle: title))
        if let colors = action.submenu {
            #expect(colors.items.first { $0.state == .on }?.title == "Blue")
            colors.performActionForItem(at: try #require(colors.items.firstIndex { $0.title == "Green" }))
        } else {
            groupMenu.performActionForItem(at: groupMenu.indexOfItem(withTitle: title))
        }
        switch title {
        case "Rename…":
            let editor = try #require(window.groupEditor)
            editor.field.text = "Notes"
            editor.panel.window.sendEvent(try typed("\r", code: kVK_Return, in: editor.panel.window))
            #expect(try group(reading, in: window).name == "Notes")
        case "Colour": #expect(try group(reading, in: window).color == .green)
        case "Collapse Group":
            #expect(try group(reading, in: window).isCollapsed)
            #expect(window.selectedTab === tabs[2])
        case "Ungroup":
            #expect(window.strip.groups.isEmpty)
            #expect(window.strip.tabs.map(\.id) == tabs.map(\.id))
        case "Close Group": #expect(browser.tabs == [tabs[2]])
        default: Issue.record("Missing check for \(title)")
        }
    }

    @Test func theTabMenuFollowsChangesOfSelectionAndGroupMembership() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        let menu = try #require(MenuCommands.mainMenu().main.item(withTitle: "Tab")?.submenu)
        let delegate = try #require(menu.delegate as? TabGroupsMenu)
        delegate.fill(menu, from: window)
        #expect(menu.item(withTitle: "Tab Group") != nil)
        window.select(tabs[2])
        delegate.fill(menu, from: window)
        #expect(menu.item(withTitle: "Tab Group") == nil)
        let join = try #require(menu.item(withTitle: "Add to Group")?.submenu)
        join.performActionForItem(at: try #require(join.items.firstIndex { $0.title == "Reading" }))
        #expect(window.strip.tabs.last?.group == reading)
        delegate.fill(menu, from: window)
        let groupMenu = try #require(menu.item(withTitle: "Tab Group")?.submenu)
        groupMenu.update()
        #expect(groupMenu.item(withTitle: "Collapse Group")?.isEnabled == false)
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "Remove from Group" }))
        #expect(window.strip.tabs.last?.group == nil)
        window.togglePinnedTab(nil)
        delegate.fill(menu, from: window)
        #expect(menu.item(withTitle: "Add to Group")?.submenu == nil)
        delegate.fill(menu, from: nil)
        #expect(menu.item(withTitle: "Add to Group") == nil)
    }

    @Test func aTabJoinsAndLeavesAGroupFromItsMenu() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        let ids = tabs.map(\.id)

        // A loose tab is offered the group; a grouped tab is offered the way out.
        let loose = window.tabMenu(for: ids[2])
        #expect(groupTitles(in: loose) == ["Add to New Group", "Add to Group"])
        let join = try #require(loose.item(withTitle: "Add to Group")?.submenu)
        #expect(join.items.map(\.title) == ["Reading"])
        join.performActionForItem(at: 0)
        #expect(window.strip.runs == [.group(try group(reading, in: window), ids)])
        #expect(window.tabStrip.tabIDs == ids)

        let grouped = window.tabMenu(for: ids[0])
        #expect(groupTitles(in: grouped) == ["Add to New Group", "Remove from Group"])
        grouped.performActionForItem(at: grouped.indexOfItem(withTitle: "Remove from Group"))
        // The tab that left sits right after the group.
        #expect(window.strip.tabs.map(\.id) == [ids[1], ids[2], ids[0]])
        #expect(
            window.strip.runs == [
                .group(try group(reading, in: window), [ids[1], ids[2]]), .loose([ids[0]]),
            ]
        )
        #expect(window.tabStrip.tabIDs == [ids[1], ids[2], ids[0]])

        // "Add to New Group" makes a group of that one tab, leaving its old group.
        let menu = window.tabMenu(for: ids[2])
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Add to New Group"))
        window.groupEditor?.panel.dismiss()
        #expect(window.strip.groups.count == 2)
        #expect(window.strip.tabs.map(\.group) == [reading, window.strip.groups[1].id, nil])
    }

    @Test func renamingAndRecolouringAGroupReachTheModelAndTheDrawnChip() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, reading) = try windowWithAGroup(in: browser)
        let chip = try #require(window.tabStrip.chip(for: reading))
        let line = try #require(window.tabStrip.line(for: reading))
        #expect(chip.title == "Reading" && chip.hue == .blue && chip.count == nil && line.hue == .blue)
        let narrow = try #require(window.tabStrip.arrangement.groups.first?.chip?.width)

        window.updateGroup(reading, name: "Reading list", color: .green)
        #expect(try group(reading, in: window).name == "Reading list")
        #expect(try group(reading, in: window).color == .green)
        #expect(chip.title == "Reading list" && chip.hue == .green && line.hue == .green)
        // The longer name widens the chip, which never shrinks.
        let wide = try #require(window.tabStrip.arrangement.groups.first?.chip)
        #expect(wide.width > narrow && wide.width == chip.intrinsicContentSize.width)
        #expect(chip.frame == wide)

        // The chip's menu lists the six colours with the current one checked.
        let menu = window.groupMenu(for: reading)
        #expect(menu.items.map(\.title) == ["Rename…", "Colour", "", "Ungroup", "Close Group"])
        let colours = try #require(menu.item(withTitle: "Colour")?.submenu)
        #expect(colours.items.map(\.title) == ["Blue", "Orange", "Green", "Purple", "Pink", "Teal"])
        #expect(colours.items.filter { $0.state == .on }.map(\.title) == ["Green"])
        colours.performActionForItem(at: 3)
        #expect(try group(reading, in: window).color == .purple)
        #expect(chip.hue == .purple && line.hue == .purple)
        let again = try #require(window.groupMenu(for: reading).item(withTitle: "Colour")?.submenu)
        #expect(again.items.filter { $0.state == .on }.map(\.title) == ["Purple"])
    }

    @Test func collapsingAGroupSelectsATabOutsideItAndIsRefusedWhenThereIsNone() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        let strip = window.tabStrip
        let chip = try #require(strip.chip(for: reading))

        // A press on the chip, released on it, collapses the group.
        let frame = try #require(strip.arrangement.groups.first?.chip)
        let point = CGPoint(x: frame.midX, y: frame.midY)
        #expect(strip.hitTest(strip.convert(point, to: strip.superview)) === strip)
        var pending = [try press(.leftMouseUp, in: strip, at: point)]
        strip.nextPointerEvent = { pending.isEmpty ? nil : pending.removeFirst() }
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: point))
        #expect(pending.isEmpty)
        #expect(try group(reading, in: window).isCollapsed)
        #expect(window.strip.selected == tabs[2].id)
        #expect(!window.content(of: tabs[2]).isHidden && window.content(of: tabs[0]).isHidden)
        #expect(strip.tabIDs == [tabs[2].id])
        #expect(chip.title == "Reading" && chip.count == 2)
        // The collapsed group is its chip alone: the line under it is gone.
        let folded = try #require(strip.arrangement.groups.first)
        strip.layoutSubtreeIfNeeded()
        #expect(!folded.isUnderlined && strip.line(for: reading)?.isHidden == true)
        #expect(folded.line.width == folded.chip?.width)

        // A release away from the chip changes nothing.
        let away = CGPoint(x: frame.midX, y: frame.maxY + 40)
        pending = [try press(.leftMouseUp, in: strip, at: away)]
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: point))
        #expect(try group(reading, in: window).isCollapsed)

        // Selecting a hidden tab opens its group again, and so does a second press.
        window.select(tabs[1])
        #expect(try !group(reading, in: window).isCollapsed)
        #expect(chip.count == nil)
        #expect(strip.tabIDs == tabs.map(\.id))
        #expect(window.toggleGroup(reading))
        #expect(window.strip.selected == tabs[2].id)
        #expect(window.toggleGroup(reading))
        #expect(try !group(reading, in: window).isCollapsed)

        // With every tab in the group there is nothing else to show, so the press does nothing.
        window.addTab(tabs[2].id, to: reading)
        let before = window.strip
        pending = [try press(.leftMouseUp, in: strip, at: point)]
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: point))
        #expect(pending.isEmpty)
        #expect(!window.toggleGroup(reading))
        #expect(window.strip == before)
        #expect(chip.count == nil && strip.tabIDs == tabs.map(\.id))
    }

    @Test func ungroupingKeepsTheTabsAndClosingAGroupClosesThem() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        let ids = tabs.map(\.id)
        let menu = window.groupMenu(for: reading)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Ungroup"))
        #expect(window.strip.groups.isEmpty)
        #expect(window.strip.runs == [.loose(ids)])
        #expect(window.tabStrip.chip(for: reading) == nil && window.tabStrip.line(for: reading) == nil)
        #expect(window.tabStrip.arrangement.groups.isEmpty)
        #expect(window.groupMenu(for: reading).items.isEmpty)

        // Closing a group that holds the selected tab leaves the tab outside it selected.
        let work = try #require(window.groupTabs([ids[0], ids[1]], name: "Work"))
        #expect(window.strip.selected == ids[0])
        let close = window.groupMenu(for: work)
        close.performActionForItem(at: close.indexOfItem(withTitle: "Close Group"))
        #expect(browser.tabs == [tabs[2]])
        #expect(window.strip.tabs.map(\.id) == [ids[2]])
        #expect(window.strip.groups.isEmpty && window.strip.selected == ids[2])
        #expect(tabs[0].host == nil && tabs[1].host == nil)
        #expect(!window.content(of: tabs[2]).isHidden)
        #expect(browser.windows.count == 1)
    }

    @Test func theStripFollowsTheGroupSettingsInTheProfile() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, _) = try windowWithAGroup(in: browser)
        browser.profile.settings.update {
            $0.showsGroupLabels = false
            $0.newTabOpensInSameGroup = false
        }
        #expect(!window.tabStripPreferences.showsGroupLabels)
        #expect(window.tabStripPreferences.placement == .endOfStrip)
        #expect(!window.tabStrip.showsGroupLabels)
        #expect(browser.openWindow().tabStripPreferences == window.tabStripPreferences)
    }

    @Test func aTabOpenedFromAGroupedTabJoinsTheGroupOnlyWhileThatIsPreferred() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        #expect(window.tabStripPreferences == TabStripPreferences())
        #expect(window.tabStripPreferences.newTabOpensInSameGroup)

        // The New Tab command and a link opened in the background both go beside their opener.
        window.newTab(nil)
        let beside = try #require(window.selectedTab)
        let behind = window.openTab(beside: tabs[1], selected: false)
        #expect(window.strip.tabs.map(\.id) == [tabs[0].id, beside.id, tabs[1].id, behind.id, tabs[2].id])
        #expect(window.strip.tabs.map(\.group) == [reading, reading, reading, reading, nil])

        window.tabStripPreferences.newTabOpensInSameGroup = false
        window.select(tabs[0])
        window.newTab(nil)
        let last = try #require(window.selectedTab)
        let link = window.openTab(beside: tabs[1], selected: false)
        #expect(window.strip.tabs.suffix(3).map(\.id) == [tabs[2].id, last.id, link.id])
        #expect(window.strip.tabs.suffix(2).map(\.group) == [nil, nil])
        #expect(window.strip.tabs.count { $0.group == reading } == 4)
        // From a loose tab the new tab still opens right beside it.
        window.select(tabs[2])
        window.newTab(nil)
        #expect(window.strip.tabs.map(\.id).firstIndex(of: try #require(window.strip.selected)) == 5)
    }

    @Test func withoutLabelsAnOpenGroupShowsOnlyItsLineAndACollapsedOneItsCount() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs, reading) = try windowWithAGroup(in: browser)
        let strip = window.tabStrip
        let chip = try #require(strip.chip(for: reading))
        let labelled = try #require(strip.frame(of: tabs[0].id))
        #expect(!chip.isHidden && labelled.minX > 0)
        #expect(window.tabMenu(for: tabs[0].id).item(withTitle: "Tab Group") == nil)

        window.tabStripPreferences.showsGroupLabels = false
        #expect(strip.showsGroupLabels == false)
        #expect(chip.isHidden)
        let first = try #require(strip.frame(of: tabs[0].id))
        let second = try #require(strip.frame(of: tabs[1].id))
        let open = try #require(strip.arrangement.groups.first)
        #expect(first.minX == 0 && open.chip == nil)
        #expect(open.line.minX == first.minX && open.line.maxX == second.maxX)
        #expect(strip.line(for: reading)?.frame == open.line)
        // A press where the chip was now lands on the tab there.
        var pending: [NSEvent] = []
        strip.nextPointerEvent = { pending.isEmpty ? nil : pending.removeFirst() }
        window.select(tabs[2])
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: CGPoint(x: 8, y: first.midY)))
        #expect(window.strip.selected == tabs[0].id)
        #expect(try !group(reading, in: window).isCollapsed)

        // With no chip to press, the menu of a tab in the group holds the group's own commands.
        let whole = try #require(window.tabMenu(for: tabs[0].id).item(withTitle: "Tab Group")?.submenu)
        #expect(
            whole.items.map(\.title) == [
                "Collapse Group", "", "Rename…", "Colour", "", "Ungroup", "Close Group",
            ]
        )
        whole.performActionForItem(at: 0)
        #expect(try group(reading, in: window).isCollapsed)
        #expect(window.strip.selected == tabs[2].id)

        // Collapsed, the group is a chip holding its tab count, and a press on it opens the group.
        #expect(!chip.isHidden && chip.title == "2" && chip.count == nil)
        let folded = try #require(strip.arrangement.groups.first?.chip)
        #expect(folded.minX == 0 && folded.width == chip.intrinsicContentSize.width && chip.frame == folded)
        let point = CGPoint(x: folded.midX, y: folded.midY)
        pending = [try press(.leftMouseUp, in: strip, at: point)]
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: point))
        #expect(try !group(reading, in: window).isCollapsed)
        #expect(chip.isHidden)

        window.tabStripPreferences.showsGroupLabels = true
        #expect(!chip.isHidden && chip.title == "Reading")
        #expect(strip.frame(of: tabs[0].id) == labelled)
    }

    @Test func theGroupPanelTakesANameOnReturnDropsItOnEscapeAndGivesFocusBack() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, reading) = try windowWithAGroup(in: browser)
        let host = try #require(window.window)
        let field = try #require(editedField(in: host))
        #expect(field === window.address.keyView)

        let menu = window.groupMenu(for: reading)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Rename…"))
        var editor = try #require(window.groupEditor)
        let panel = editor.panel
        #expect(panel.isShown && panel.mode == .interactive)
        #expect(panel.window.parent === host)
        #expect(editedField(in: panel.window) === editor.field.editor)
        #expect(editor.field.text == "Reading" && editor.swatches.selected == .blue)
        // The panel opens under the chip, at its leading edge.
        let chip = try #require(window.tabStrip.chip(for: reading))
        let anchor = host.convertToScreen(chip.convert(chip.bounds, to: nil))
        let surface = panel.window.convertToScreen(panel.surface.frame)
        #expect(surface.minX == anchor.minX && surface.maxY <= anchor.minY)

        // Typing replaces the selected name; Return takes it and closes the panel.
        (panel.window.firstResponder as? NSText)?.selectAll(nil)
        for (character, code) in [("W", kVK_ANSI_W), ("o", kVK_ANSI_O), ("r", kVK_ANSI_R), ("k", kVK_ANSI_K)]
        {
            panel.window.sendEvent(try typed(character, code: code, in: panel.window))
        }
        #expect(editor.field.text == "Work")
        #expect(try group(reading, in: window).name == "Reading")
        panel.window.sendEvent(try typed("\r", code: kVK_Return, in: panel.window))
        #expect(try group(reading, in: window).name == "Work")
        #expect(chip.title == "Work")
        #expect(!panel.isShown && window.groupEditor == nil)
        #expect(editedField(in: host) === field)

        // A colour is taken when it is chosen. Escape drops the typed name and keeps the colour.
        window.editGroup(reading)
        editor = try #require(window.groupEditor)
        #expect(editor.field.text == "Work")
        editor.swatches.choose(.pink)
        #expect(try group(reading, in: window).color == .pink)
        #expect(chip.hue == .pink && editor.panel.isShown)
        editor.panel.window.sendEvent(try typed("x", code: kVK_ANSI_X, in: editor.panel.window))
        #expect(editor.field.text != "Work")
        editor.panel.window.sendEvent(try typed("\u{1B}", code: kVK_Escape, in: editor.panel.window))
        #expect(!editor.panel.isShown && window.groupEditor == nil)
        #expect(try group(reading, in: window) == TabGroup(id: reading, name: "Work", color: .pink))
        #expect(editedField(in: host) === field)

        // Automation confirms the field through its action, and a name is trimmed.
        window.editGroup(reading)
        editor = try #require(window.groupEditor)
        editor.field.text = "  Notes "
        #expect(editor.field.editor.sendAction(editor.field.editor.action, to: editor.field.editor.target))
        #expect(try group(reading, in: window).name == "Notes")
        #expect(window.groupEditor == nil)
    }

    @Test func aGroupIsOneAccessibilityElementThatHoldsItsShownTabs() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        let reading = try #require(window.groupTabs([second.id, third.id], name: "Reading", color: .green))
        let strip = window.tabStrip

        func identifiers(_ elements: [NSObject]) -> [String] { elements.map { seen($0).identifier } }
        #expect(identifiers(children(of: strip)) == ["tab-1", "tab-group-1", "new-tab", "tab-search"])
        let element = children(of: strip)[1]
        let item = try #require(element as? NSAccessibilityProtocol)
        #expect(seen(element) == Seen(identifier: "tab-group-1", role: .group, label: "Reading"))
        #expect(item.accessibilityValue() as? String == "expanded, 2 tabs")
        #expect(item.accessibilityParent() as? NSView === strip)
        // Its tabs are its children, in strip order, numbered along the whole strip.
        let members = children(of: element)
        #expect(
            members.map(seen) == [
                Seen(identifier: "tab-2", role: .radioButton, label: "New Tab"),
                Seen(identifier: "tab-3", role: .radioButton, label: "New Tab"),
            ]
        )
        #expect(members[0] === strip.item(for: second.id) && members[1] === strip.item(for: third.id))
        #expect(
            members.allSatisfy {
                ($0 as? NSAccessibilityProtocol)?.accessibilityParent() as? NSObject === element
            }
        )
        #expect(
            (children(of: strip)[0] as? NSAccessibilityProtocol)?.accessibilityParent() as? NSView === strip
        )
        // The element covers the chip and the tabs.
        let span = try #require(strip.arrangement.groups.first?.line)
        let frame = try #require(element as? NSView).frame
        #expect(frame.minX == span.minX && frame.width == span.width && frame.height == strip.bounds.height)

        // Its press collapses the group: the value says so and the hidden tabs leave the tree.
        #expect(item.accessibilityPerformPress())
        #expect(window.strip.groups.first?.isCollapsed == true)
        #expect(item.accessibilityValue() as? String == "collapsed, 2 tabs")
        #expect(children(of: element).isEmpty)
        #expect(identifiers(children(of: strip)) == ["tab-1", "tab-group-1", "new-tab", "tab-search"])
        #expect(item.accessibilityPerformPress())
        #expect(item.accessibilityValue() as? String == "expanded, 2 tabs")
        #expect(identifiers(children(of: element)) == ["tab-2", "tab-3"])

        // A tab pressed inside the group is selected like any other.
        #expect((members[1] as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true)
        #expect(window.strip.selected == third.id)
        // With the selected tab inside and no tab outside to turn to, the press is refused quietly.
        first.close()
        #expect(identifiers(children(of: strip)) == ["tab-group-1", "new-tab", "tab-search"])
        #expect(identifiers(children(of: element)) == ["tab-1", "tab-2"])
        #expect(item.accessibilityPerformPress())
        #expect(item.accessibilityValue() as? String == "expanded, 2 tabs")

        // The show-menu action asks for the chip's menu, with no pointer event.
        var asked: [GroupID] = []
        strip.onGroupMenu = { id, event in
            #expect(event == nil)
            asked.append(id)
        }
        #expect(item.accessibilityPerformShowMenu())
        #expect(asked == [reading])

        // The panel names its field and its colours for automation.
        window.editGroup(reading)
        let editor = try #require(window.groupEditor)
        let surface = editor.panel.surface
        #expect(seen(surface) == Seen(identifier: "group-editor", role: .group, label: "Tab Group"))
        #expect(
            children(of: surface).map(seen) == [
                Seen(identifier: "group-name-field", role: .textField, label: "Group name"),
                Seen(identifier: "group-color", role: .radioGroup, label: "Group colour"),
            ]
        )
        let swatches = children(of: children(of: surface)[1])
        #expect(
            identifiers(swatches) == [
                "group-color.blue", "group-color.orange", "group-color.green", "group-color.purple",
                "group-color.pink", "group-color.teal",
            ]
        )
        #expect(
            (children(of: surface)[1] as? NSAccessibilityProtocol)?.accessibilityValue() as? String == "Green"
        )
        #expect((swatches[4] as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true)
        #expect(window.strip.groups.first?.color == .pink)
        editor.panel.dismiss()
    }
}
