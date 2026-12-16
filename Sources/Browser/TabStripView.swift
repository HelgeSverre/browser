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

    func show(runs: [TabStrip.Run], selected: TabID?, content: [TabID: Content]) {
        guard runs != self.runs || selected != self.selected || content != self.content else { return }
        self.runs = runs
        self.selected = selected
        self.content = content
        var groups: [TabGroup] = []
        var ids: [TabID] = []
        for run in runs {
            switch run {
            case .loose(let members): ids += members
            case .group(let group, let members):
                groups.append(group)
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
        }
        for (id, chip) in chips where !groups.contains(where: { $0.id == id }) {
            chip.removeFromSuperview()
            lines[id]?.removeFromSuperview()
            chips[id] = nil
            lines[id] = nil
        }
        for group in groups {
            let hue = ThemeBridge.hue(group.color)
            let members = ids.count { id in runs.contains { $0.holds(id, in: group.id) } }
            let chip = chips[group.id] ?? Pill(group.name, hue: hue)
            let line = lines[group.id] ?? GroupLine(hue: hue)
            if chips[group.id] == nil {
                chip.setAccessibilityChildren([])
                chips[group.id] = chip
                lines[group.id] = line
                tabArea.addSubview(line)
                tabArea.addSubview(chip)
            }
            chip.title = group.name
            chip.hue = hue
            chip.count = group.isCollapsed ? members : nil
            line.hue = hue
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        // Automation addresses a tab by its place in the strip, counted from one.
        var place = 0
        var groupPlace = 0
        for element in orderedElements {
            if element is TabItem {
                place += 1
                element.setAccessibilityIdentifier("tab-\(place)")
            } else if element is Pill {
                groupPlace += 1
                element.setAccessibilityIdentifier("tab-group-\(groupPlace)")
            }
        }
    }

    /// Chips and shown tabs as they read from the leading edge, then the two buttons.
    private var orderedElements: [NSView] {
        var elements: [NSView] = []
        for run in runs {
            switch run {
            case .loose(let members): elements += members.compactMap { items[$0] }
            case .group(let group, let members):
                if let chip = chips[group.id] { elements.append(chip) }
                if !group.isCollapsed { elements += members.compactMap { items[$0] } }
            }
        }
        return elements + [newTab, search]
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
            chipWidths: chips.mapValues { $0.intrinsicContentSize.width }
        )
        tabArea.frame = arrangement.tabArea
        newTab.frame = arrangement.newTab
        search.frame = arrangement.search
        for (id, item) in items {
            item.isHidden = arrangement.tabs[id] == nil
            if let frame = arrangement.tabs[id] { item.frame = frame }
        }
        for group in arrangement.groups {
            chips[group.id]?.frame = group.chip
            lines[group.id]?.frame = group.line
        }
    }

    // MARK: - Pointer

    /// Presses on a tab come to the strip, which selects on the press and follows a press on the
    /// close mark to its release. The items still track the pointer for their hover look.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is TabItem { return self }
            view = current.superview
        }
        return hit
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
        // Under the title bar a release outside the strip never reaches `mouseUp`, so the press
        // is followed here.
        while let next = nextPointerEvent() {
            guard next.type == .leftMouseUp else { continue }
            if closeRect(of: id)?.contains(convert(next.locationInWindow, from: nil)) == true { onClose(id) }
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu(tab(at: convert(event.locationInWindow, from: nil)), event)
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

extension TabStrip.Run {
    fileprivate func holds(_ id: TabID, in group: GroupID) -> Bool {
        if case .group(let candidate, let members) = self {
            return candidate.id == group && members.contains(id)
        }
        return false
    }
}
