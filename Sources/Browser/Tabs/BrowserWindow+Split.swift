import AppKit
import Interface
import Workspace

/// A command on a tab's split: making one, or changing the one the tab is in. A tab's menu and a
/// pane's menu run it on their tab; the Tab menu runs it on the selected tab.
enum SplitCommand: CaseIterable {
    case splitRight, splitBelow
    case focusOther, swap, toggleAxis
    /// Moves the divider one step towards the first pane, or towards the second.
    case dividerBack, dividerForward
    case equalize, separate, closeBoth

    /// The title for a tab whose split, if any, has the given axis.
    func title(axis: TabSplit.Axis?) -> String {
        switch self {
        case .splitRight: "Split Right"
        case .splitBelow: "Split Below"
        case .focusOther: "Focus Other Pane"
        case .swap: "Swap Panes"
        case .toggleAxis: axis == .stacked ? "Place Side by Side" : "Stack Panes"
        case .dividerBack: axis == .stacked ? "Move Divider Up" : "Move Divider Left"
        case .dividerForward: axis == .stacked ? "Move Divider Down" : "Move Divider Right"
        case .equalize: "Equalize Panes"
        case .separate: "Separate into Tabs"
        case .closeBoth: "Close Both"
        }
    }

    /// Whether the command makes a split. Every other one needs a tab that is in one.
    var makesSplit: Bool { self == .splitRight || self == .splitBelow }

    var action: Selector {
        switch self {
        case .splitRight: #selector(BrowserWindow.splitRight(_:))
        case .splitBelow: #selector(BrowserWindow.splitBelow(_:))
        case .focusOther: #selector(BrowserWindow.focusOtherPane(_:))
        case .swap: #selector(BrowserWindow.swapPanes(_:))
        case .toggleAxis: #selector(BrowserWindow.togglePaneAxis(_:))
        case .dividerBack: #selector(BrowserWindow.moveDividerBack(_:))
        case .dividerForward: #selector(BrowserWindow.moveDividerForward(_:))
        case .equalize: #selector(BrowserWindow.equalizePanes(_:))
        case .separate: #selector(BrowserWindow.separatePanes(_:))
        case .closeBoth: #selector(BrowserWindow.closeBothPanes(_:))
        }
    }

    /// The key that runs the command with Control and Command, and whether Shift or Option joins.
    var key: (String, NSEvent.ModifierFlags) {
        let base: NSEvent.ModifierFlags = [.control, .command]
        return switch self {
        case .splitRight: ("s", base)
        case .splitBelow: ("s", base.union(.shift))
        case .focusOther: ("o", base)
        case .swap: ("x", base)
        case .toggleAxis: ("r", base)
        case .dividerBack: (String(UnicodeScalar(NSLeftArrowFunctionKey)!), base)
        case .dividerForward: (String(UnicodeScalar(NSRightArrowFunctionKey)!), base)
        case .equalize: ("e", base)
        case .separate: ("u", base)
        case .closeBoth: ("w", [.option, .command])
        }
    }

    init?(action: Selector?) {
        guard let command = Self.allCases.first(where: { $0.action == action }) else { return nil }
        self = command
    }
}

/// Splits: two tabs that share one place in the strip and show their pages next to each other.
extension BrowserWindow {
    static let splitCommands: [MenuCommand] =
        SplitCommand.allCases.flatMap { command -> [MenuCommand] in
            let item = MenuCommand(
                menu: .tab,
                title: command.title(axis: nil),
                action: command.action,
                key: command.key.0,
                modifiers: command.key.1,
                isEnabled: { window in window.selectedTab.map { window.canRun(command, on: $0) } ?? false }
            )
            // A stacked split moves its divider with the up and down arrows.
            let vertical: [SplitCommand: Int] = [
                .dividerBack: NSUpArrowFunctionKey, .dividerForward: NSDownArrowFunctionKey,
            ]
            guard let arrow = vertical[command] else {
                return command == .splitBelow || command == .equalize ? [item, .separator(in: .tab)] : [item]
            }
            var alternate = item
            alternate.key = String(UnicodeScalar(arrow)!)
            alternate.isHiddenAlternate = true
            return [item, alternate]
        } + [.separator(in: .tab)]

    func configureSplits() {
        pages.onActivate = { [weak self] id in self?.update { $0.select(id) } }
        pages.onFraction = { [weak self] fraction in
            guard let self, let id = shown?.id else { return }
            update { $0.setSplitFraction(fraction, containing: id) }
        }
        pages.onEqualize = { [weak self] in
            if let self, let shown { run(.equalize, on: shown) }
        }
        pages.onStep = { [weak self] direction in
            if let self, let shown { run(direction < 0 ? .dividerBack : .dividerForward, on: shown) }
        }
        pages.onMenu = { [weak self] id, anchor in
            guard let self else { return }
            KitMenu.toggle(self.paneMenu(for: id), named: .pane, under: anchor)
        }
        tabStrip.onSplitCommand = { [weak self] id, command in
            guard let self, let tab = tabs[id] else { return false }
            return run(command, on: tab)
        }
        pages.onGripDrag = { [weak self] id, point, released in
            self?.dragPane(id, to: point, released: released)
        }
    }

    /// Whether a command can run on a tab of this window now.
    func canRun(_ command: SplitCommand, on tab: BrowserTab) -> Bool {
        guard tabs[tab.id] === tab else { return false }
        let split = strip.split(containing: tab.id)
        return command.makesSplit ? split == nil && !strip.isPinned(tab.id) : split != nil
    }

    /// Runs a command on a tab of this window. Returns false, and changes nothing, when it cannot
    /// run now.
    @discardableResult
    func run(_ command: SplitCommand, on tab: BrowserTab) -> Bool {
        guard canRun(command, on: tab) else { return false }
        let id = tab.id
        let split = strip.split(containing: id)
        switch command {
        case .splitRight: openSplit(of: tab, axis: .sideBySide)
        case .splitBelow: openSplit(of: tab, axis: .stacked)
        case .focusOther:
            if let other = split?.partner(of: id) { update { $0.select(other) } }
        case .swap: update { $0.swapSplit(containing: id) }
        case .toggleAxis:
            update { $0.setSplitAxis(split?.axis == .stacked ? .sideBySide : .stacked, containing: id) }
        case .dividerBack, .dividerForward:
            // A step starts from where the divider is drawn, which the pane minimums may have moved.
            let shownSplit = shown.flatMap { strip.split(containing: $0.id) }
            let current = (shownSplit == split ? pages.arrangement?.fraction : nil) ?? split?.fraction ?? 0.5
            let step = command == .dividerBack ? -SplitLayout.step : SplitLayout.step
            update { $0.setSplitFraction(current + step, containing: id) }
        case .equalize: update { $0.setSplitFraction(0.5, containing: id) }
        case .separate: update { $0.separate(id) }
        case .closeBoth:
            for member in split?.members ?? [] {
                if let tab = tabs[member] { close(tab) }
            }
        }
        return true
    }

    /// Keeps a tab's page and opens a start page beside it, in the same place of the strip, with
    /// the keyboard in the address field for the new page.
    private func openSplit(of tab: BrowserTab, axis: TabSplit.Axis) {
        let companion = openTab(beside: tab, selected: false, showing: .start, placement: .sameGroup)
        update { strip in
            strip.split(tab.id, with: companion.id, axis: axis)
            strip.select(companion.id)
        }
        address.selectAll()
    }

    /// Makes a split of two tabs of this window, or puts the incoming one in a pane of a split,
    /// and selects the incoming tab. Returns false, and changes nothing, when the strip refuses.
    @discardableResult
    func drop(_ incoming: TabID, as drop: PaneDrop) -> Bool {
        var changed = false
        update { strip in
            switch drop {
            case .split(let target, let axis, let leading):
                changed = strip.split(target, with: incoming, axis: axis, leading: leading)
            case .replace(let member): changed = strip.replace(member, with: incoming)
            }
            if changed { strip.select(incoming) }
        }
        return changed
    }

    // MARK: - Menus

    /// The menu of a pane's caption.
    func paneMenu(for id: TabID) -> NSMenu {
        let menu = NSMenu()
        guard let tab = tabs[id] else { return menu }
        let axis = strip.split(containing: id)?.axis
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = tab
        }
        for command in [SplitCommand.focusOther, .swap, .toggleAxis] {
            add(command.title(axis: axis), command.action)
        }
        menu.addItem(.separator())
        add(SplitCommand.separate.title(axis: axis), SplitCommand.separate.action)
        menu.addItem(.separator())
        add("Close Pane", #selector(closePane(_:)))
        add(SplitCommand.closeBoth.title(axis: axis), SplitCommand.closeBoth.action)
        return menu
    }

    /// Keep both tabs from the time the menu opened so a change of selection cannot pair
    /// the clicked tab with a different page.
    private struct SplitChoice {
        let current: TabID
        let other: TabID
    }

    private func splitChoice(for item: NSMenuItem) -> SplitChoice? {
        guard let choice = item.representedObject as? SplitChoice,
            strip.selected == choice.current, strip.canSplit(choice.current, with: choice.other)
        else { return nil }
        return choice
    }

    /// A single tab can join the current tab or open a new companion. A paired tab offers
    /// commands for its existing split.
    func addSplitItems(to menu: NSMenu, for id: TabID) {
        guard let tab = tabs[id] else { return }
        let split = strip.split(containing: id)
        let commands: [SplitCommand] =
            split == nil ? [.splitRight, .splitBelow] : [.swap, .toggleAxis, .separate, .closeBoth]
        guard commands.contains(where: { canRun($0, on: tab) }) else { return }
        menu.addItem(.separator())
        func add(_ title: String, _ action: Selector, for choice: Any) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = choice
        }
        if let current = strip.selected, strip.canSplit(current, with: id) {
            let choice = SplitChoice(current: current, other: id)
            add("Split with Current Tab", #selector(splitWithCurrentTab(_:)), for: choice)
        }
        for command in commands {
            add(command.title(axis: split?.axis), command.action, for: tab)
        }
    }

    /// Whether an item for one of these commands can run on the tab it was opened for. Nil for any
    /// other item, and for a Tab menu item, which acts on the selected tab. Either way the item
    /// takes the title for the split it acts on.
    func validateSplitCommand(_ item: NSMenuItem) -> Bool? {
        if item.action == #selector(splitWithCurrentTab(_:)) { return splitChoice(for: item) != nil }
        guard let command = SplitCommand(action: item.action) else { return nil }
        let tab = item.representedObject as? BrowserTab
        item.title = command.title(
            axis: (tab ?? selectedTab).flatMap { strip.split(containing: $0.id) }?.axis
        )
        return tab.map { canRun(command, on: $0) }
    }

    // MARK: - Dragging a pane

    /// Follows a pane dragged by its grip: over the other pane it offers to swap the two, and over
    /// the strip the tabs make room where the pane would land as a tab of its own. No point gives
    /// the drag up.
    private func dragPane(_ id: TabID, to point: NSPoint?, released: Bool) {
        var preview: PageContainer.DropPreview?
        var landing: TabStrip?
        defer {
            pages.dropPreview = released ? nil : preview
            tabStrip.guest = released ? nil : landing
        }
        guard let point, let tab = tabs[id], let split = strip.split(containing: id) else { return }
        let local = pages.convert(point, from: nil)
        if let other = pages.pane(at: local), other != id, let arrangement = pages.arrangement,
            let frame = arrangement.pane(other == split.first ? .first : .second)
        {
            preview = PageContainer.DropPreview(frame: frame, title: "Swap Panes")
            if released { run(.swap, on: tab) }
        } else if let landed = stripLanding(ofPane: id, at: point) {
            landing = landed
            if released { update { $0 = landed } }
        }
    }

    /// The strip as a pane released at a point of the window leaves it, when the point is over the
    /// tab strip: the pane is a tab of its own in the slot under the pointer, by the rules of any
    /// tab drag, and it is the selected one. The other page stays where the split was.
    func stripLanding(ofPane id: TabID, at point: NSPoint) -> TabStrip? {
        let held = tabStrip.convert(point, from: nil)
        guard tabStrip.bounds.contains(held), strip.split(containing: id) != nil else { return nil }
        var landed = strip
        landed.separate(id)
        if let target = TabDrop.target(for: id, center: held.x, in: landed, arranged: tabStrip.layout) {
            landed.move(id, to: target.index, joining: target.group)
        }
        landed.select(id)
        return landed
    }

    // MARK: - Actions

    @objc private func splitWithCurrentTab(_ item: NSMenuItem) {
        guard let choice = splitChoice(for: item) else { return }
        update { $0.split(choice.current, with: choice.other, axis: .sideBySide) }
    }

    @objc func splitRight(_ sender: Any?) { run(.splitRight, from: sender) }
    @objc func splitBelow(_ sender: Any?) { run(.splitBelow, from: sender) }
    @objc func focusOtherPane(_ sender: Any?) { run(.focusOther, from: sender) }
    @objc func swapPanes(_ sender: Any?) { run(.swap, from: sender) }
    @objc func togglePaneAxis(_ sender: Any?) { run(.toggleAxis, from: sender) }
    @objc func moveDividerBack(_ sender: Any?) { run(.dividerBack, from: sender) }
    @objc func moveDividerForward(_ sender: Any?) { run(.dividerForward, from: sender) }
    @objc func equalizePanes(_ sender: Any?) { run(.equalize, from: sender) }
    @objc func separatePanes(_ sender: Any?) { run(.separate, from: sender) }
    @objc func closeBothPanes(_ sender: Any?) { run(.closeBoth, from: sender) }
    @objc func closePane(_ sender: Any?) {
        if let tab = (sender as? NSMenuItem)?.representedObject as? BrowserTab { close(tab) }
    }

    /// An item of a tab's or a pane's menu carries the tab it was opened for; anything else acts
    /// on the selected tab.
    private func run(_ command: SplitCommand, from sender: Any?) {
        let chosen = (sender as? NSMenuItem)?.representedObject as? BrowserTab
        if let tab = chosen ?? selectedTab { run(command, on: tab) }
    }
}

/// What a tab dropped on the page area does there.
enum PaneDrop: Equatable {
    /// It becomes one page of a new split with the tab the page area shows.
    case split(with: TabID, axis: TabSplit.Axis, leading: Bool)
    /// It takes the place of a member of the shown split, which stays open where the tab was.
    case replace(TabID)
}
