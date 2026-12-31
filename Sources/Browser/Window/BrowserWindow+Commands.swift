import AppKit
import Workspace

/// The window's commands: the table the menu bar is built from, their enabling, their actions and
/// the menu of a tab.
extension BrowserWindow: NSMenuItemValidation {
    static let commands =
        [
            MenuCommand(menu: .file, title: "New Tab", action: #selector(newTab(_:)), key: "t"),
            .separator(in: .file),
            MenuCommand(menu: .file, title: "Close Tab", action: #selector(closeTab(_:)), key: "w"),
            MenuCommand(
                menu: .file,
                title: "Reopen Closed Tab",
                action: #selector(reopenClosedTab(_:)),
                key: "t",
                modifiers: [.command, .shift],
                isEnabled: { $0.browser?.closedTabs.isEmpty == false }
            ),
            MenuCommand(
                menu: .file,
                title: "Close Window",
                action: #selector(closeWindow(_:)),
                key: "w",
                modifiers: [.command, .shift]
            ),
            MenuCommand(menu: .go, title: "Open Location", action: #selector(openLocation(_:)), key: "l"),
            MenuCommand(
                menu: .go,
                title: "Reload",
                action: #selector(reload(_:)),
                key: "r",
                isEnabled: { $0.selectedTab?.canReload == true }
            ),
            MenuCommand(
                menu: .go,
                title: "Back",
                action: #selector(goBack(_:)),
                key: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
                isEnabled: { $0.selectedTab?.canGoBack == true }
            ),
            MenuCommand(
                menu: .go,
                title: "Forward",
                action: #selector(goForward(_:)),
                key: String(UnicodeScalar(NSRightArrowFunctionKey)!),
                isEnabled: { $0.selectedTab?.canGoForward == true }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: "\t",
                modifiers: [.control, .shift],
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: "{",
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Previous Tab",
                action: #selector(showPreviousTab(_:)),
                key: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
                modifiers: [.command, .option],
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: "\t",
                modifiers: .control,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: "}",
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            MenuCommand(
                menu: .window,
                title: "Show Next Tab",
                action: #selector(showNextTab(_:)),
                key: String(UnicodeScalar(NSRightArrowFunctionKey)!),
                modifiers: [.command, .option],
                isHiddenAlternate: true,
                isEnabled: { $0.tabs.count > 1 }
            ),
            .separator(in: .window),
            MenuCommand(
                menu: .window,
                title: "Move Tab Left",
                action: #selector(moveTabLeft(_:)),
                isEnabled: { $0.canMoveSelectedTab(by: -1) }
            ),
            MenuCommand(
                menu: .window,
                title: "Move Tab Right",
                action: #selector(moveTabRight(_:)),
                isEnabled: { $0.canMoveSelectedTab(by: 1) }
            ),
            MenuCommand(
                menu: .window,
                title: "Move Tab to New Window",
                action: #selector(moveTabToNewBrowserWindow(_:)),
                isEnabled: { $0.tabs.count > 1 }
            ),
            .separator(in: .window),
        ]
        + (1...9).map { number in
            MenuCommand(
                menu: .window,
                title: "Select Tab \(number)",
                action: #selector(selectTab(_:)),
                key: String(number),
                tag: number,
                isHiddenAlternate: true
            )
        }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(moveTabFromMenu(_:)) { return tabs.count > 1 }
        if item.action == #selector(undoFileChange(_:)) {
            if let textView = window?.firstResponder as? NSTextView,
                let manager = textView.undoManager
            {
                return manager.canUndo
            }
            guard let shown, let fileView = fileView(for: shown) else { return false }
            item.title = fileView.mutationController?.undoMenuTitle ?? "Undo"
            return fileView.canUndoFileChange
        }
        if let enabled = validateTabCommand(item) { return enabled }
        if let enabled = validateSplitCommand(item) { return enabled }
        if let enabled = developer.validate(item) { return enabled }
        if item.action == #selector(toggleAdBlocking(_:)) { return validateAdBlocking(item) }
        if item.action == #selector(toggleBookmarksPanel(_:)) {
            item.state = bookmarksPosition == .side ? .on : .off
        }
        if item.action == #selector(toggleBookmarksBar(_:)) {
            item.state = bookmarksPosition == .hidden ? .off : .on
        }
        return MenuCommands.isEnabled(item.action, in: self)
    }

    func canMoveSelectedTab(by offset: Int) -> Bool {
        strip.selected.map { canMoveTab($0, by: offset) } ?? false
    }

    private func moveSelectedTab(by offset: Int) {
        if let id = strip.selected { moveTab(id, by: offset) }
    }

    @objc func newTab(_ sender: Any?) {
        let source = (sender as? NSMenuItem)?.representedObject as? BrowserTab ?? shown
        if let source, tabs[source.id] !== source { return }
        openTab(beside: source)
    }

    /// Select this window's settings tab, opening one when it has none.
    func showSettings(section: InternalPage.SettingsSection? = nil) {
        if let open = strip.tabs.lazy.compactMap({ self.tabs[$0.id] }).first(where: \.showsSettings) {
            select(open)
            if let section, open.page != .settings(section) { open.show(.settings(section)) }
        } else {
            openTab(beside: shown, showing: .settings(section ?? .appearance))
        }
        window?.makeKeyAndOrderFront(nil)
    }
    @objc func closeTab(_ sender: Any?) {
        if let shown { close(shown) }
    }
    /// Brings back the tab closed last, in the window it was closed in, or in this one when that
    /// window is gone.
    @objc func reopenClosedTab(_ sender: Any?) {
        guard let closed = browser?.closedTabs.takeLast() else { return }
        let open = browser?.windows ?? []
        let target =
            closed.window.flatMap { window in open.contains { $0 === window } ? window : nil } ?? self
        target.reopen(closed)
        target.window?.makeKeyAndOrderFront(nil)
    }
    @objc func closeWindow(_ sender: Any?) { window?.performClose(sender) }
    @objc func showNextTab(_ sender: Any?) { update { $0.selectAdjacent(1) } }
    @objc func showPreviousTab(_ sender: Any?) { update { $0.selectAdjacent(-1) } }
    @objc func selectTab(_ item: NSMenuItem) { update { $0.select(ordinal: item.tag) } }
    @objc func moveTabLeft(_ sender: Any?) { moveSelectedTab(by: -1) }
    @objc func moveTabRight(_ sender: Any?) { moveSelectedTab(by: 1) }
    @objc func moveTabToNewBrowserWindow(_ sender: Any?) {
        if tabs.count > 1, let shown { browser?.moveToNewWindow(shown) }
    }
    @objc func openLocation(_ sender: Any?) {
        shown?.recordAddressInteraction()
        address.selectAll()
    }
    @objc private func closeTabFromMenu(_ item: NSMenuItem) {
        if let tab = item.representedObject as? BrowserTab { close(tab) }
    }
    @objc private func moveTabFromMenu(_ item: NSMenuItem) {
        if tabs.count > 1, let tab = item.representedObject as? BrowserTab { browser?.moveToNewWindow(tab) }
    }
    @objc func reload(_ sender: Any?) { shown?.reload() }
    @objc func undoFileChange(_ sender: Any?) {
        if let textView = window?.firstResponder as? NSTextView,
            let manager = textView.undoManager, manager.canUndo
        {
            manager.undo()
            return
        }
        guard let shown, let fileView = fileView(for: shown) else { return }
        fileView.undoLastChange()
    }
    @objc func goBack(_ sender: Any?) { shown?.previous() }
    @objc func goForward(_ sender: Any?) { shown?.next() }

    /// A side button that no view took: one released over a native page or the window's own controls.
    override func otherMouseUp(with event: NSEvent) {
        switch event.buttonNumber {
        case 3: goBack(nil)
        case 4: goForward(nil)
        default: super.otherMouseUp(with: event)
        }
    }

    /// Opens a tab's menu under the tab, for assistive technology, which has no pointer.
    func popUpTabMenu(for id: TabID) {
        guard tabs[id] != nil, let frame = tabStrip.frame(of: id) else { return }
        KitMenu.popUp(tabMenu(for: id), named: .tab, at: NSPoint(x: frame.minX, y: frame.maxY), in: tabStrip)
    }

    /// The menu for a right click on a tab, or on empty strip when `id` is nil.
    func tabMenu(for id: TabID?) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id.flatMap { tabs[$0] }
        }
        add("New Tab", #selector(newTab(_:)))
        guard id.flatMap({ tabs[$0] }) != nil else { return menu }
        menu.addItem(.separator())
        for command in [TabCommand.reload, .duplicate, .pin] {
            add(title(of: command, on: id), command.action)
        }
        if let id { addGroupItems(to: menu, for: id) }
        add("Move Tab to New Window", #selector(moveTabFromMenu(_:)))
        if let id { addSplitItems(to: menu, for: id) }
        menu.addItem(.separator())
        add("Close Tab", #selector(closeTabFromMenu(_:)))
        add(TabCommand.closeOthers.title, TabCommand.closeOthers.action)
        return menu
    }
}
