import AppKit
import Interface
import Workspace

/// The tab strip in the title bar. It draws the strip model with kit items and reports presses;
/// the window owns the model.
@MainActor
final class TabStripView: NSView {
    struct Content: Equatable {
        var title: String
        var isLoading = false
    }

    var onSelect: (TabID) -> Void = { _ in }
    var onClose: (TabID) -> Void = { _ in }
    /// A right click or a control-click, on a tab or on empty space.
    var onContextMenu: (TabID?, NSEvent) -> Void = { _, _ in }
    /// A press on a group's chip, or the press action of the group's accessibility element.
    var onToggleGroup: (GroupID) -> Void = { _ in }
    /// A right click or a control-click on a group's chip. The event is nil when assistive
    /// technology asks for the menu.
    var onGroupMenu: (GroupID, NSEvent?) -> Void = { _, _ in }

    /// Whether a group that shows its tabs also shows its name. Without labels such a group is only
    /// underlined. A collapsed group keeps a chip holding its tab count, so it can be opened again.
    var showsGroupLabels = true {
        didSet { if showsGroupLabels != oldValue { rebuild() } }
    }

    /// False while the window is not the main window. The selected tab then has the quieter ink.
    private(set) var isWindowActive = true {
        didSet { for item in items.values { item.isWindowActive = isWindowActive } }
    }

    /// Where a followed press reads its drags and its release. Tests supply their own.
    lazy var nextPointerEvent: () -> NSEvent? = { [weak self] in
        self?.window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged])
    }

    private(set) var runs: [TabStrip.Run] = []
    private(set) var selected: TabID?
    private(set) var content: [TabID: Content] = [:]
    private(set) var arrangement = TabStripLayout()
    let newTab = IconButton(.plus, label: "New Tab", size: .strip)
    let search = IconButton(.chevronDown, label: "Search Tabs", size: .strip)
    private let tabArea = TabArea()
    private var items: [TabID: TabItem] = [:]
    private var chips: [GroupID: Pill] = [:]
    private var lines: [GroupID: GroupLine] = [:]
    private var groupElements: [GroupID: TabGroupElement] = [:]

    init() {
        super.init(frame: .zero)
        newTab.action = #selector(BrowserWindow.newTab(_:))
        // Searching tabs arrives with overflow handling.
        search.isEnabled = false
        for view in [tabArea, newTab, search] { addSubview(view) }
        setAccessibilityIdentifier("tab-strip")
        newTab.setAccessibilityIdentifier("new-tab")
        search.setAccessibilityIdentifier("tab-search")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The shown tabs in strip order.
    var tabIDs: [TabID] { arrangement.order }
    var titles: [String] { arrangement.order.compactMap { content[$0]?.title } }

    func frame(of id: TabID) -> CGRect? {
        layoutSubtreeIfNeeded()
        return arrangement.tabs[id]
    }

    func item(for tab: TabID) -> TabItem? { items[tab] }

    /// The chip drawn for a group. It is hidden while the group shows its tabs without a label.
    func chip(for group: GroupID) -> Pill? { chips[group] }
    func line(for group: GroupID) -> GroupLine? { lines[group] }

    /// Where a panel about a group opens from: its chip, or its tabs when it has no chip.
    func anchor(for group: GroupID) -> (view: NSView, rect: NSRect)? {
        layoutSubtreeIfNeeded()
        if let chip = chips[group], !chip.isHidden { return (chip, chip.bounds) }
        return span(of: group).map { (self, $0) }
    }

    /// The part of the strip a group takes up, from its chip to its last shown tab.
    fileprivate func span(of group: GroupID) -> CGRect? {
        guard let line = arrangement.groups.first(where: { $0.id == group })?.line else { return nil }
        return CGRect(x: line.minX, y: 0, width: line.width, height: bounds.height)
            .intersection(arrangement.tabArea)
    }

    func show(runs: [TabStrip.Run], selected: TabID?, content: [TabID: Content]) {
        guard runs != self.runs || selected != self.selected || content != self.content else { return }
        self.runs = runs
        self.selected = selected
        self.content = content
        rebuild()
    }

    private func rebuild() {
        var groups: [(group: TabGroup, members: [TabID])] = []
        var ids: [TabID] = []
        for run in runs {
            switch run {
            case .loose(let members): ids += members
            case .group(let group, let members):
                groups.append((group, members))
                ids += members
            }
        }
        for (id, item) in items where !ids.contains(id) {
            item.removeFromSuperview()
            items[id] = nil
        }
        for id in ids {
            let title = content[id]?.title ?? ""
            let item = items[id] ?? TabItem(title)
            if items[id] == nil {
                items[id] = item
                tabArea.addSubview(item)
                // The pointer goes through the strip; these serve assistive technology and automation.
                item.onSelect = { [weak self] in self?.onSelect(id) }
                item.onClose = { [weak self] in self?.onClose(id) }
                // The tab speaks for its tile and title; they are not elements of their own.
                item.setAccessibilityChildren([])
            }
            item.title = title
            item.leading = .letter(title, Self.hue(for: title))
            item.isLoading = content[id]?.isLoading ?? false
            item.isSelected = id == selected
            item.isWindowActive = isWindowActive
            item.setAccessibilityParent(self)
        }
        for (id, chip) in chips where !groups.contains(where: { $0.group.id == id }) {
            chip.removeFromSuperview()
            lines[id]?.removeFromSuperview()
            chips[id] = nil
            lines[id] = nil
            groupElements[id]?.removeFromSuperview()
            groupElements[id] = nil
        }
        // Automation addresses a group by its place among the groups, counted from one.
        for (place, (group, members)) in groups.enumerated() {
            let hue = ThemeBridge.hue(group.color)
            let chip = chips[group.id] ?? Pill(group.name, hue: hue)
            let line = lines[group.id] ?? GroupLine(hue: hue)
            let element = groupElements[group.id] ?? TabGroupElement(group.id, in: self)
            if chips[group.id] == nil {
                chips[group.id] = chip
                lines[group.id] = line
                groupElements[group.id] = element
                tabArea.addSubview(element, positioned: .below, relativeTo: nil)
                tabArea.addSubview(line)
                tabArea.addSubview(chip)
            }
            // Without labels the chip of a collapsed group holds only the count of its tabs.
            chip.title = showsGroupLabels ? group.name : "\(members.count)"
            chip.count = showsGroupLabels && group.isCollapsed ? members.count : nil
            chip.isHidden = !showsGroupLabels && !group.isCollapsed
            chip.hue = hue
            line.hue = hue
            element.name = group.name
            element.isCollapsed = group.isCollapsed
            element.count = members.count
            element.tabs = group.isCollapsed ? [] : members.compactMap { items[$0] }
            element.setAccessibilityIdentifier("tab-group-\(place + 1)")
            for item in element.tabs { item.setAccessibilityParent(element) }
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        // Automation addresses a tab by its place among the shown tabs, counted from one.
        for (place, id) in arrangement.order.enumerated() {
            items[id]?.setAccessibilityIdentifier("tab-\(place + 1)")
        }
    }

    /// Loose tabs and groups as they read from the leading edge, then the two buttons. A group
    /// holds its shown tabs, so those are not listed here.
    private var orderedElements: [Any] {
        var elements: [Any] = []
        for run in runs {
            switch run {
            case .loose(let members): elements += members.compactMap { items[$0] }
            case .group(let group, _): if let element = groupElements[group.id] { elements.append(element) }
            }
        }
        return elements + [newTab, search]
    }

    // MARK: - Window

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        let names = [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification]
        for name in names { center.removeObserver(self, name: name, object: nil) }
        guard let window else { return }
        for name in names {
            center.addObserver(self, selector: #selector(mainStatusChanged(_:)), name: name, object: window)
        }
        isWindowActive = window.isMainWindow
    }

    /// The strip follows main status and not key status, so it keeps its active look while a panel
    /// opened from the window has the keyboard.
    @objc private func mainStatusChanged(_ notification: Notification) {
        isWindowActive = notification.name == NSWindow.didBecomeMainNotification
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .tabGroup }
    override func accessibilityLabel() -> String? { "Tabs" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityValue() -> Any? { selected.flatMap { content[$0]?.title } }
    override func accessibilityChildren() -> [Any]? { orderedElements }

    /// A tab without a page icon shows its first letter on a hue that stays the same for the title.
    private static func hue(for title: String) -> Hue {
        let hues = Hue.allCases
        let seed = title.unicodeScalars.first.map { Int($0.value) } ?? 0
        return hues[seed % hues.count]
    }

    override func layout() {
        super.layout()
        arrangement = TabStripLayout.frames(
            width: bounds.width,
            height: bounds.height,
            runs: runs,
            selected: selected,
            chipWidths: chips.mapValues { $0.intrinsicContentSize.width },
            showsGroupLabels: showsGroupLabels
        )
        tabArea.frame = arrangement.tabArea
        newTab.frame = arrangement.newTab
        search.frame = arrangement.search
        for (id, item) in items {
            item.isHidden = arrangement.tabs[id] == nil
            if let frame = arrangement.tabs[id] { item.frame = frame }
        }
        for group in arrangement.groups {
            if let chip = group.chip { chips[group.id]?.frame = chip }
            lines[group.id]?.frame = group.line
            if let span = span(of: group.id) { groupElements[group.id]?.frame = span }
        }
    }

    // MARK: - Pointer

    /// Presses on a tab or a chip come to the strip, which selects a tab on the press and follows
    /// a press on a close mark or a chip to its release. The items and chips still track the
    /// pointer for their hover look.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is TabItem || current is Pill { return self }
            view = current.superview
        }
        return hit
    }

    private func group(at point: NSPoint) -> GroupID? {
        guard arrangement.tabArea.contains(point) else { return nil }
        return arrangement.groups.first {
            $0.chip?.contains(point) == true && chips[$0.id]?.isHidden == false
        }?.id
    }

    private func chipRect(of id: GroupID) -> CGRect? {
        arrangement.groups.first { $0.id == id }?.chip
    }

    /// Follows a press to its release and returns whether that came inside `rect`. Under the title
    /// bar a release outside the strip never reaches `mouseUp`, so the events are read here.
    private func isReleased(inside rect: () -> CGRect?) -> Bool {
        while let next = nextPointerEvent() {
            guard next.type == .leftMouseUp else { continue }
            return rect()?.contains(convert(next.locationInWindow, from: nil)) == true
        }
        return false
    }

    private func tab(at point: NSPoint) -> TabID? {
        guard arrangement.tabArea.contains(point) else { return nil }
        return arrangement.order.first { arrangement.tabs[$0]?.contains(point) == true }
    }

    private func closeRect(of id: TabID) -> CGRect? {
        guard let item = items[id], let frame = arrangement.tabs[id],
            TabItemStyle.resolve(item.state, interfaceTheme).showsClose
        else { return nil }
        return CGRect(
            x: frame.maxX - TabItemStyle.trailingPadding - TabItemStyle.close,
            y: frame.midY - TabItemStyle.close / 2,
            width: TabItemStyle.close,
            height: TabItemStyle.close
        )
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let group = group(at: point) {
            if event.modifierFlags.contains(.control) {
                onGroupMenu(group, event)
            } else if isReleased(inside: { self.chipRect(of: group) }) {
                onToggleGroup(group)
            }
            return
        }
        guard let id = tab(at: point) else {
            // Empty strip: the chrome view decides between a window drag and a double-click.
            super.mouseDown(with: event)
            return
        }
        if event.modifierFlags.contains(.control) {
            onContextMenu(id, event)
            return
        }
        guard closeRect(of: id)?.contains(point) == true else {
            onSelect(id)
            return
        }
        if isReleased(inside: { self.closeRect(of: id) }) { onClose(id) }
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let group = group(at: point) {
            onGroupMenu(group, event)
        } else {
            onContextMenu(tab(at: point), event)
        }
    }
}

/// A tab group as assistive technology and automation meet it: one element that holds the group's
/// shown tabs. Its press collapses or expands the group, as a press on the chip does, and its
/// show-menu action opens the chip's menu. The chip and the line are not elements of their own.
///
/// It covers the group's part of the strip and draws nothing; the pointer passes through it.
private final class TabGroupElement: NSView {
    let id: GroupID
    private weak var strip: TabStripView?
    var name = ""
    var isCollapsed = false
    var count = 0
    var tabs: [TabItem] = []

    init(_ id: GroupID, in strip: TabStripView) {
        self.id = id
        self.strip = strip
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityRoleDescription() -> String? { "tab group" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityLabel() -> String? { name }
    override func accessibilityParent() -> Any? { strip }
    override func accessibilityChildren() -> [Any]? { tabs }

    override func accessibilityValue() -> Any? {
        "\(isCollapsed ? "collapsed" : "expanded"), \(count) \(count == 1 ? "tab" : "tabs")"
    }

    override func accessibilityPerformPress() -> Bool {
        guard let strip else { return false }
        strip.onToggleGroup(id)
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let strip else { return false }
        strip.onGroupMenu(id, nil)
        return true
    }
}

/// Clips tabs and chips that slide out of the strip.
private final class TabArea: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
}
