import AppKit
import Testing

@testable import Interface

/// Panels opened from a window that is never ordered front. Nothing here needs the pointer, the
/// application to be active or a real key window: key changes are delivered as the notifications
/// AppKit posts for them, and keys are sent to the panel itself.
@MainActor
@Suite("Panels", .serialized)
struct PanelTests {
    /// A window with a themed root holding an address field and an anchor button.
    private struct Host {
        let window: NSWindow
        let root: ThemeRoot
        let address: TextField
        let anchor: Button
    }

    private func host(_ scheme: Scheme = .light, accent: Hue = .blue) -> Host {
        let window = testWindow()
        // The window keeps the other scheme, so the root's own appearance is what a panel must copy.
        window.appearance = (scheme == .dark ? Scheme.light : .dark).appearance
        let root = ThemeRoot(accent: accent, frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        root.appearance = scheme.appearance
        window.contentView = root
        let address = TextField("example.org", label: "Address")
        address.frame = NSRect(x: 20, y: 240, width: 300, height: 32)
        let anchor = Button("Search tabs")
        anchor.frame = NSRect(x: 20, y: 180, width: 120, height: 32)
        root.addSubview(address)
        root.addSubview(anchor)
        return Host(window: window, root: root, address: address, anchor: anchor)
    }

    /// The field being edited in a window, when its first responder is a field editor.
    private func editedField(in window: NSWindow) -> NSView? {
        ((window.firstResponder as? NSText)?.delegate as? NSView) ?? window.firstResponder as? NSView
    }

    @Test func anInteractivePanelTakesTypingAndGivesFocusBack() throws {
        let host = host()
        #expect(host.address.focus())
        #expect(editedField(in: host.window) === host.address.editor)
        #expect(host.address.isFocused)

        let filter = TextField(placeholder: "Search tabs", label: "Search tabs")
        filter.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        let popover = PopoverPanel(content: filter, mode: .interactive)
        popover.initialFirstResponder = filter.editor
        var dismissals = 0
        popover.onDismiss = { dismissals += 1 }
        popover.show(relativeTo: host.anchor)
        #expect(popover.isShown)
        #expect(popover.window.canBecomeKey)
        #expect(!popover.window.canBecomeMain)
        #expect(popover.window.parent === host.window)
        #expect(editedField(in: popover.window) === filter.editor)

        // Showing the panel makes the parent resign key. That alone does not close it.
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: host.window)
        #expect(popover.isShown)
        #expect(dismissals == 0)

        // Typing reaches the panel's field and not the parent's.
        var edits: [String] = []
        filter.onChange = { edits.append($0) }
        for character in ["g", "r"] {
            popover.window.sendEvent(try key(character, code: character == "g" ? 5 : 15, in: popover.window))
        }
        #expect(filter.text == "gr")
        #expect(edits == ["g", "gr"])
        #expect(host.address.text == "example.org")

        // ⌘← and ⌘→ stay inside the popover's text field for line-start / line-end movement.
        let editor = try #require(popover.window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        let arrowMods: NSEvent.ModifierFlags = [.command, .numericPad, .function]
        let cmdLeft = try key(
            String(UnicodeScalar(NSLeftArrowFunctionKey)!),
            code: 123,
            modifiers: arrowMods,
            in: popover.window
        )
        let cmdRight = try key(
            String(UnicodeScalar(NSRightArrowFunctionKey)!),
            code: 124,
            modifiers: arrowMods,
            in: popover.window
        )
        #expect(popover.window.performKeyEquivalent(with: cmdLeft))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 0))
        #expect(popover.window.performKeyEquivalent(with: cmdRight))
        #expect(editor.selectedRange() == NSRange(location: 2, length: 0))

        // Escape closes the panel and the parent's field is being edited again.
        popover.window.sendEvent(try key("\u{1B}", code: 53, in: popover.window))
        #expect(!popover.isShown)
        #expect(dismissals == 1)
        #expect(popover.window.parent == nil)
        #expect(editedField(in: host.window) === host.address.editor)

        // It closes when it stops being key, and closing twice reports once.
        popover.show(relativeTo: host.anchor)
        #expect(popover.isShown)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: popover.window)
        #expect(!popover.isShown)
        popover.dismiss()
        #expect(dismissals == 2)
        #expect(editedField(in: host.window) === host.address.editor)
    }

    @Test func aPassivePanelNeverTakesKeyAndClosesWithItsParent() throws {
        let host = host()
        #expect(host.address.focus())
        let list = ListPanel(
            [.row(ListRow(id: 0, title: "Grid layout")), .row(ListRow(id: 1, title: "Fetch standard"))],
            label: "Suggestions"
        )
        let popover = PopoverPanel(content: list, mode: .passive)
        popover.automationIdentifier = "suggestions"
        popover.show(relativeTo: host.address, width: 300)
        #expect(popover.isShown)
        #expect(!popover.window.canBecomeKey)
        #expect(popover.window.styleMask.contains(.nonactivatingPanel))
        // The parent's field keeps the keyboard, and its owner moves the highlight for it.
        #expect(editedField(in: host.window) === host.address.editor)
        list.moveHighlight(by: 1)
        #expect(list.highlightedID == AnyHashable(0))
        #expect(popover.surface.accessibilityIdentifier() == "suggestions")
        #expect(popover.surface.accessibilityLabel() == "Suggestions")
        // The child window is announced before any of its contents.
        #expect(popover.window.accessibilityRole() == .popover)
        #expect(popover.window.accessibilitySubrole() == nil)
        #expect(popover.window.accessibilityTitle() == "Suggestions")
        popover.label = "Address suggestions"
        #expect(popover.surface.accessibilityLabel() == "Address suggestions")
        #expect(popover.window.accessibilityTitle() == "Address suggestions")

        // The surface is as wide as asked, under the field, with room for the shadow around it.
        let surface = popover.window.convertToScreen(popover.surface.frame)
        let field = host.window.convertToScreen(host.address.convert(host.address.bounds, to: nil))
        #expect(surface.width == 300)
        #expect(surface.minX == field.minX)
        if popover.edge == .below { #expect(surface.maxY == field.minY - 4) }
        #expect(popover.window.frame.width == 364)
        #expect(!popover.window.isOpaque && !popover.window.hasShadow)

        // Showing it again moves it and keeps it open.
        popover.show(relativeTo: host.address, width: 260)
        #expect(popover.isShown)
        #expect(popover.surface.frame.width == 260)

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
        #expect(!popover.isShown)
        popover.show(relativeTo: host.address)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: host.window)
        #expect(!popover.isShown)
        popover.toggle(relativeTo: host.address)
        #expect(popover.isShown)
        popover.toggle(relativeTo: host.address)
        #expect(!popover.isShown)

        // A view outside any window has nowhere to open a panel from.
        popover.show(relativeTo: Button("Loose"))
        #expect(!popover.isShown)
    }

    @Test func aPanelShortensALongListToTheRoomItHas() throws {
        let host = host()
        let list = ListPanel(
            (0..<60).map { (index: Int) -> ListItem in .row(ListRow(id: index, title: "Row \(index + 1)")) },
            label: "Long list",
            highlight: .hover,
            semantics: .menu
        )
        list.highlightedID = 50
        let popover = PopoverPanel(content: list, mode: .passive)
        popover.maximumHeight = 300
        popover.show(relativeTo: host.anchor, width: 240)
        #expect(popover.isShown)
        // The panel is as tall as allowed; the list fills it and scrolls to the highlighted row.
        #expect(popover.surface.frame.size == NSSize(width: 240, height: 300))
        #expect(list.frame.size == NSSize(width: 240, height: 300))
        #expect(list.isScrollable)
        let row = try #require(list.frame(ofRow: 50))
        #expect(list.bounds.contains(row))
        // The row's frame is where it shows, so a panel opened beside it lines up with it.
        let onScreen = popover.window.convertToScreen(list.convert(row, to: nil as NSView?))
        let surface = popover.window.convertToScreen(popover.surface.frame)
        #expect(onScreen.maxY <= surface.maxY && onScreen.minY >= surface.minY)
        popover.dismiss()

        // Without a maximum it is held to the screen's visible area less the margins.
        popover.maximumHeight = nil
        popover.show(relativeTo: host.anchor, width: 240)
        let screen = try #require((host.window.screen ?? NSScreen.main)?.visibleFrame)
        let shown = popover.window.convertToScreen(popover.surface.frame)
        #expect(shown.height <= min(list.fittingSize.height, screen.height - 2 * PopoverPanel.screenMargin))
        #expect(shown.minY >= screen.minY + PopoverPanel.screenMargin)
        #expect(shown.maxY <= screen.maxY - PopoverPanel.screenMargin)
        popover.dismiss()

        // Content that does not scroll keeps its height.
        let form = Button("Tall")
        form.setFrameSize(NSSize(width: 100, height: 32))
        let fixed = PopoverPanel(content: form, mode: .passive)
        fixed.maximumHeight = 10
        fixed.show(relativeTo: host.anchor)
        #expect(fixed.surface.frame.height == 32)
        fixed.dismiss()
    }

    @Test(arguments: Scheme.allCases, [Hue.blue, .green])
    func aPanelResolvesTheThemeOfItsAnchor(scheme: Scheme, accent: Hue) throws {
        let host = host(scheme, accent: accent)
        let expected = Theme.resolve(scheme: scheme, accent: accent)
        #expect(host.anchor.interfaceTheme == expected)
        // The window itself has the other scheme.
        #expect(Scheme(host.window.effectiveAppearance) != scheme)

        let action = Button("Open", kind: .primary)
        let popover = PopoverPanel(content: action, mode: .passive)
        popover.show(relativeTo: host.anchor)
        #expect(popover.root.theme == expected)
        #expect(action.interfaceTheme == expected)
        #expect(Scheme(popover.window.effectiveAppearance) == scheme)
        action.refresh()
        popover.surface.refresh()
        #expect(action.layer?.backgroundColor == expected.palette.accent.cgColor)
        #expect(popover.surface.layer?.backgroundColor == expected.palette.raised.cgColor)
        #expect(popover.surface.layer?.borderColor == expected.palette.outline.cgColor)

        // An open panel follows a change of accent in the window it was opened from.
        host.root.accent = .pink
        #expect(popover.root.theme == Theme.resolve(scheme: scheme, accent: .pink))
        action.refresh()
        #expect(action.layer?.backgroundColor == Hue.pink.colors(in: scheme).solid.cgColor)

        // A closed panel no longer follows it.
        popover.dismiss()
        host.root.accent = .teal
        #expect(popover.root.accent == .pink)
    }

    @Test func aDropdownOpensItsListAndTakesTheChoice() throws {
        let host = host(.dark, accent: .orange)
        let dropdown = Dropdown(
            ["Top", "Side panel", "Bottom"],
            label: "Bookmarks position",
            selectedIndex: 1
        )
        dropdown.automationIdentifier = "settings.position"
        dropdown.frame = NSRect(x: 20, y: 100, width: 200, height: 30)
        host.root.addSubview(dropdown)
        var seen: [Int] = []
        dropdown.onChange = { seen.append($0) }
        #expect(host.address.focus())

        #expect(dropdown.accessibilityPerformShowMenu())
        #expect(dropdown.isOpen)
        #expect(dropdown.state.isOpen)
        let popover = try #require(dropdown.popover)
        #expect(popover.mode == .interactive)
        #expect(popover.surface.frame.width == 200)
        #expect(popover.root.theme == Theme.resolve(scheme: .dark, accent: .orange))
        let list = try #require(popover.surface.content as? ListPanel)
        #expect(popover.window.firstResponder === list)
        #expect(list.highlightedID == AnyHashable(1))
        #expect(list.rows.map(\.check) == [.off, .on, .off])
        #expect(popover.surface.accessibilityIdentifier() == "settings.position.panel")
        #expect(list.accessibilityIdentifier() == "settings.position.list")
        #expect(list.rows.map(\.identifier) == (0..<3).map { "settings.position.option.\($0)" })

        // Down and Return in the list choose the next option and close it.
        popover.window.sendEvent(try key("\u{F701}", code: 125, in: popover.window))
        #expect(list.highlightedID == AnyHashable(2))
        popover.window.sendEvent(try key("\r", code: 36, in: popover.window))
        #expect(!dropdown.isOpen)
        #expect(seen == [2])
        #expect(dropdown.selectedOption == "Bottom")
        #expect(editedField(in: host.window) === host.address.editor)

        // A press opens it and a second press closes it without a choice.
        dropdown.performPress()
        #expect(dropdown.isOpen)
        dropdown.performPress()
        #expect(!dropdown.isOpen)
        #expect(seen == [2])
        dropdown.isEnabled = false
        dropdown.performPress()
        #expect(!dropdown.isOpen)
        #expect(!dropdown.accessibilityPerformShowMenu())
    }

    @Test func aDropdownInsideAnInteractivePanelKeepsThePanelOpen() throws {
        let host = host()
        // A prompt with one selector, and room around it that is not the selector's.
        var model = PermissionPromptModel(icon: .camera, tone: .quiet, title: "Camera is blocked")
        model.permissions = [
            PermissionPromptModel.Permission(
                icon: .camera,
                label: "Camera",
                options: ["Ask", "Allow", "Block"],
                selected: 0,
                identifier: "camera"
            )
        ]
        let prompt = PermissionPrompt(model)
        let dropdown = try #require(prompt.firstKeyView as? Dropdown)
        let outer = PopoverPanel(content: prompt, mode: .interactive, kind: .popover)
        outer.initialFirstResponder = dropdown
        var reasons: [PopoverDismissal] = []
        outer.onDismissal = { reasons.append($0) }
        outer.show(relativeTo: host.anchor)
        #expect(outer.window.firstResponder === dropdown)

        /// Opens the list as a press does. It takes key status, so the outer panel resigns it.
        func openList() throws -> PopoverPanel {
            dropdown.performPress()
            let inner = try #require(dropdown.popover)
            #expect(inner.isShown)
            #expect(inner.window.parent === outer.window)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: outer.window)
            return inner
        }

        // Choosing an option closes the list alone and gives the outer panel its focus back.
        var inner = try openList()
        #expect(outer.isShown)
        inner.window.sendEvent(try key("\u{F701}", code: 125, in: inner.window))
        inner.window.sendEvent(try key("\r", code: 36, in: inner.window))
        #expect(!dropdown.isOpen)
        #expect(dropdown.selectedIndex == 1)
        #expect(outer.isShown)
        #expect(outer.window.firstResponder === dropdown)

        // Escape in the list closes the list alone, and so does a press on the outer panel.
        inner = try openList()
        inner.window.sendEvent(try key("\u{1B}", code: 53, in: inner.window))
        #expect(!dropdown.isOpen && outer.isShown)
        inner = try openList()
        // A press in the list belongs to the outer panel too.
        let inList = NSPoint(x: inner.surface.frame.midX, y: inner.surface.frame.midY)
        outer.pointerWentDown(in: inner.window, at: inList)
        #expect(outer.isShown)
        let onSurface = NSPoint(x: outer.surface.frame.minX + 4, y: outer.surface.frame.minY + 4)
        inner.pointerWentDown(in: outer.window, at: onSurface)
        outer.pointerWentDown(in: outer.window, at: onSurface)
        #expect(!dropdown.isOpen && outer.isShown)
        #expect(reasons.isEmpty)

        // When another window takes focus from the list, both close.
        inner = try openList()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: inner.window)
        #expect(!dropdown.isOpen)
        #expect(!outer.isShown)
        #expect(reasons == [.lostKey])

        // The outer panel closing takes an open list with it.
        outer.show(relativeTo: host.anchor)
        inner = try openList()
        var innerReasons: [PopoverDismissal] = []
        inner.onDismissal = { innerReasons.append($0) }
        outer.dismiss()
        #expect(!inner.isShown)
        #expect(innerReasons == [.parentChanged])
        #expect(reasons == [.lostKey, .programmatic])

        // A panel that tells what happens in a system window stays when that window takes focus.
        outer.show(relativeTo: host.anchor)
        outer.staysOpenWithoutKey = true
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: outer.window)
        #expect(outer.isShown)
        outer.staysOpenWithoutKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: outer.window)
        #expect(!outer.isShown)
        #expect(reasons == [.lostKey, .programmatic, .lostKey])
    }

    @Test func aPanelTellsWhyItClosed() throws {
        let host = host()
        let popover = PopoverPanel(content: Button("Allow", kind: .primary), mode: .interactive)
        var reasons: [PopoverDismissal] = []
        var order: [String] = []
        popover.onDismissal = {
            reasons.append($0)
            order.append("reason")
        }
        popover.onDismiss = { order.append("dismiss") }
        let closings: [(PopoverDismissal, () throws -> Void)] = [
            (.escape, { popover.window.sendEvent(try key("\u{1B}", code: 53, in: popover.window)) }),
            (.outsidePress, { popover.pointerWentDown(in: host.window, at: NSPoint(x: 390, y: 10)) }),
            (
                .lostKey,
                {
                    NotificationCenter.default.post(
                        name: NSWindow.didResignKeyNotification,
                        object: popover.window
                    )
                }
            ),
            (
                .parentChanged,
                { NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: host.window) }
            ),
            (.programmatic, { popover.dismiss() }),
        ]
        for (_, close) in closings {
            popover.show(relativeTo: host.anchor)
            #expect(popover.isShown)
            try close()
            #expect(!popover.isShown)
        }
        #expect(reasons == closings.map(\.0))
        // The reason comes first, and each closing reports once to both.
        #expect(order == Array(repeating: ["reason", "dismiss"], count: 5).flatMap { $0 })
        #expect(Set(PopoverDismissal.allCases) == Set(reasons))

        // A passive panel closes with its parent's focus and when the parent moves.
        let passive = PopoverPanel(content: Button("Open"), mode: .passive)
        var passiveReasons: [PopoverDismissal] = []
        passive.onDismissal = { passiveReasons.append($0) }
        passive.show(relativeTo: host.anchor)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: host.window)
        passive.show(relativeTo: host.anchor)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: host.window)
        #expect(passiveReasons == [.lostKey, .parentChanged])
    }

    @Test func theTooltipShowsOneTextUnderItsAnchor() throws {
        let host = host(.dark)
        let tooltip = Tooltip()
        tooltip.show("Reload", shortcut: "⌘R", relativeTo: host.anchor)
        #expect(tooltip.isShown)
        #expect(tooltip.window.ignoresMouseEvents)
        #expect(!tooltip.window.canBecomeKey)
        let surface = try #require(
            tooltip.window.contentView?.subviews.compactMap { $0 as? PanelSurface }.first
        )
        #expect(surface.kind == .tooltip)
        #expect(surface.accessibilityLabel() == "Reload  ⌘R")
        let anchor = host.window.convertToScreen(host.anchor.convert(host.anchor.bounds, to: nil))
        let frame = tooltip.window.convertToScreen(surface.frame)
        #expect(abs(frame.midX - anchor.midX) <= 0.5)
        tooltip.show("Back", relativeTo: host.anchor)
        #expect(surface.accessibilityLabel() == "Back")
        tooltip.hide()
        #expect(!tooltip.isShown)
    }
}
