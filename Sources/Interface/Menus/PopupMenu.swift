import AppKit

/// A menu shown in a panel beside a view or at a point of one, with the menus of its items opening
/// beside them.
///
/// No panel takes keyboard focus, so the window keeps its key status and its first responder. While
/// the menu is open it takes every key press of the application instead: the arrows move through the
/// menus, Return and Space choose, Escape closes one menu, and typing selects by title. A press
/// outside the menus closes them, as does the window moving or losing key status.
///
/// Choosing an item closes the menus first and then runs the item's action.
@MainActor
public final class PopupMenu: NSObject {
    /// One open menu.
    @MainActor
    public final class Level {
        public let view: MenuView
        public let panel: PopoverPanel
        /// The item of the menu before this one that it was opened from; nil for the first.
        public let parentID: AnyHashable?

        fileprivate init(view: MenuView, parentID: AnyHashable?) {
            self.view = view
            self.parentID = parentID
            panel = PopoverPanel(content: view, mode: .passive)
        }
    }

    public private(set) var elements: [MenuElement]
    public let label: String

    /// A stable name by which automation finds the menu: its panel has it, its list is
    /// `<name>.list`, and the menu opened from an item is `<item identifier>.menu`.
    public var automationIdentifier: String?

    /// Called once each time the menu closes, however it was closed.
    public var onDismiss: (() -> Void)?

    /// The open menus, the first one first.
    public private(set) var levels: [Level] = []
    /// Which of `levels` the keys go to: the one the pointer is in or the keyboard last entered.
    public private(set) var activeDepth = 0

    public var isShown: Bool { !levels.isEmpty }

    private let scheduler: any DelayScheduler
    private var pending: DelayedWork?
    private var keyMonitor: Any?

    public init(
        _ elements: [MenuElement],
        label: String,
        scheduler: any DelayScheduler = RunLoopScheduler()
    ) {
        self.elements = elements
        self.label = label
        self.scheduler = scheduler
        super.init()
    }

    // MARK: Opening and closing

    /// Opens the menu beside `anchor`, as a button's menu. A press on the anchor is left to its
    /// owner, which closes the menu.
    public func show(
        relativeTo anchor: NSView,
        rect: NSRect? = nil,
        edge: PopoverEdge = .below,
        alignment: PopoverAlignment = .start,
        gap: CGFloat = Space.x4
    ) {
        open(relativeTo: anchor, rect: rect, edge: edge, alignment: alignment, gap: gap, atPoint: false)
    }

    /// Opens the menu with its top leading corner at a point of `view`, as a context menu. A press
    /// anywhere outside the menu closes it.
    public func show(at point: NSPoint, in view: NSView) {
        open(
            relativeTo: view,
            rect: NSRect(origin: point, size: .zero),
            edge: .below,
            alignment: .start,
            gap: 0,
            atPoint: true
        )
    }

    private func open(
        relativeTo anchor: NSView,
        rect: NSRect?,
        edge: PopoverEdge,
        alignment: PopoverAlignment,
        gap: CGFloat,
        atPoint: Bool
    ) {
        dismiss()
        let level = makeLevel(elements, label: label, identifier: automationIdentifier, parentID: nil)
        level.panel.closesOnAnchorPress = atPoint
        levels = [level]
        activeDepth = 0
        level.panel.show(relativeTo: anchor, rect: rect, edge: edge, alignment: alignment, gap: gap)
        guard level.panel.isShown else {
            levels = []
            return
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return keyDown(with: event) ? nil : event
        }
    }

    public func dismiss() { levels.first?.panel.dismiss() }

    /// Refreshes titles and command availability in place while a menu control is in use.
    public func refresh(_ elements: [MenuElement]) {
        self.elements = elements
        levels.first?.view.elements = elements
        for (parent, child) in zip(levels, levels.dropFirst()) {
            guard let id = child.parentID, let item = parent.view.item(id), let submenu = item.submenu else {
                child.panel.dismiss()
                return
            }
            child.view.label = item.title
            child.view.elements = submenu
        }
    }

    /// Closes the menus opened from the one at `depth` and from those after it.
    public func closeSubmenus(below depth: Int) {
        if levels.indices.contains(depth + 1) { levels[depth + 1].panel.dismiss() }
    }

    private func makeLevel(
        _ elements: [MenuElement],
        label: String,
        identifier: String?,
        parentID: AnyHashable?
    ) -> Level {
        let view = MenuView(elements, label: label)
        let level = Level(view: view, parentID: parentID)
        level.panel.automationIdentifier = identifier
        view.automationIdentifier = identifier.map { "\($0).list" }
        view.onHighlight = { [weak self, weak level] item, byKeyboard in
            guard let self, let level else { return }
            highlightMoved(to: item, in: level, byKeyboard: byKeyboard)
        }
        view.onPointerEntered = { [weak self, weak level] in
            guard let self, let level else { return }
            pointerIsIn(level)
        }
        view.onOpenSubmenu = { [weak self, weak level] item, byKeyboard in
            guard let self, let level else { return }
            openSubmenu(of: item, from: level, byKeyboard: byKeyboard)
        }
        view.onChoose = { [weak self] item in
            self?.dismiss()
            item.action?()
        }
        view.onLeave = { [weak self, weak level] in
            guard let self, let level, let depth = depth(of: level), depth > 0 else { return }
            closeSubmenus(below: depth - 1)
        }
        view.onCancel = { [weak self] in
            guard let self else { return }
            if levels.count > 1 { closeSubmenus(below: levels.count - 2) } else { dismiss() }
        }
        level.panel.onDismiss = { [weak self, weak level] in
            guard let self, let level else { return }
            closed(level)
        }
        return level
    }

    private func depth(of level: Level) -> Int? { levels.firstIndex { $0 === level } }

    /// A panel closed: the menus opened from it close with it, and the first one ends the menu.
    private func closed(_ level: Level) {
        guard let depth = depth(of: level) else { return }
        pending?.cancel()
        pending = nil
        let closing = levels[depth...].dropFirst()
        levels.removeSubrange(depth...)
        for level in closing.reversed() { level.panel.dismiss() }
        activeDepth = max(0, min(activeDepth, levels.count - 1))
        guard depth == 0 else { return }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        onDismiss?()
    }

    // MARK: Submenus

    /// Opens the menu of an item beside it, closing any other menu opened from the same one. Opened
    /// by the keyboard, the new menu takes the keys with its first item highlighted.
    public func openSubmenu(of item: MenuItem, from level: Level, byKeyboard: Bool) {
        guard let depth = depth(of: level), item.isEnabled, let submenu = item.submenu else { return }
        pending?.cancel()
        pending = nil
        if levels.indices.contains(depth + 1), levels[depth + 1].parentID == item.id {
            if byKeyboard { enter(levels[depth + 1], at: depth + 1) }
            return
        }
        closeSubmenus(below: depth)
        guard let row = level.view.frame(ofItem: item.id) else { return }
        let child = makeLevel(
            submenu,
            label: item.title,
            identifier: item.identifier.map { "\($0).menu" },
            parentID: item.id
        )
        levels.append(child)
        // The new menu's first item lines up with the item it was opened from.
        let inset = ListPanelStyle.inset
        let beside = NSRect(
            x: 0,
            y: row.minY - inset,
            width: level.view.bounds.width,
            height: row.height + 2 * inset
        )
        child.panel.show(
            relativeTo: level.view,
            rect: beside.intersection(level.view.bounds.insetBy(dx: 0, dy: -inset)),
            edge: .trailing,
            gap: MenuStyle.submenuGap
        )
        guard child.panel.isShown else {
            levels.removeLast()
            return
        }
        if byKeyboard { enter(child, at: depth + 1) }
    }

    private func enter(_ level: Level, at depth: Int) {
        activeDepth = depth
        if level.view.highlightedID == nil { level.view.moveHighlight(by: 1) }
    }

    /// The pointer is over a menu: it takes the keys, and the item it was opened from stays
    /// highlighted in the menu before it.
    private func pointerIsIn(_ level: Level) {
        guard let depth = depth(of: level) else { return }
        pending?.cancel()
        pending = nil
        activeDepth = depth
        if depth > 0 { levels[depth - 1].view.highlight(quietly: level.parentID) }
    }

    private func highlightMoved(to item: MenuItem?, in level: Level, byKeyboard: Bool) {
        guard let depth = depth(of: level) else { return }
        pending?.cancel()
        pending = nil
        // The keyboard opens a menu with the Right arrow only, and moving on closes the open one.
        guard !byKeyboard else {
            activeDepth = depth
            closeSubmenus(below: depth)
            return
        }
        pointerIsIn(level)
        let open = levels.indices.contains(depth + 1) ? levels[depth + 1].parentID : nil
        if let item, item.isEnabled, item.submenu != nil {
            guard open != item.id else { return }
            pending = scheduler.schedule(after: MenuStyle.submenuDelay) { [weak self, weak level] in
                guard let self, let level else { return }
                openSubmenu(of: item, from: level, byKeyboard: false)
            }
        } else if open != nil {
            pending = scheduler.schedule(after: MenuStyle.submenuDelay) { [weak self, weak level] in
                guard let self, let level, let depth = self.depth(of: level) else { return }
                closeSubmenus(below: depth)
            }
        }
    }

    // MARK: Keys

    /// Gives a key press to the menu that has the keys. It returns whether the menu took the press:
    /// every press while it is open, but one with Command, which closes the menu and is passed on.
    @discardableResult public func keyDown(with event: NSEvent) -> Bool {
        guard isShown else { return false }
        if event.modifierFlags.contains(.command) {
            dismiss()
            return false
        }
        let depth = min(activeDepth, levels.count - 1)
        let level = levels[depth]
        let before = levels.count
        level.view.handleKey(event)
        // Leaving a menu gives the keys back to the one it was opened from.
        if levels.count < before { activeDepth = max(0, min(activeDepth, levels.count - 1)) }
        return true
    }
}
