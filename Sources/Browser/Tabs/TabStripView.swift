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
        var progress: Double?
        var icon: NSImage?
        var leadingIcon: Icon?
        var audio: TabAudio = .silent
        var indicator: TabIndicator = .none
    }

    var onSelect: (TabID) -> Void = { _ in }
    var onToggleMute: (TabID) -> Void = { _ in }
    var onClose: (TabID) -> Void = { _ in }
    /// A right click or a control-click, on a tab or on empty space. The event is nil when
    /// assistive technology asks for a tab's menu.
    var onContextMenu: (TabID?, NSEvent?) -> Void = { _, _ in }
    /// A press on a group's chip, or the press action of the group's accessibility element.
    var onToggleGroup: (GroupID) -> Void = { _ in }
    /// A right click or a control-click on a group's chip. The event is nil when assistive
    /// technology asks for the menu.
    var onGroupMenu: (GroupID, NSEvent?) -> Void = { _, _ in }

    /// A tab or a group dropped at a new place.
    var onMove: (TabDrop.Move) -> Void = { _ in }
    /// Assistive technology asks to step a tab one place towards the start (-1) or the end (1).
    /// The answer is whether the tab moved.
    var onStep: (TabID, Int) -> Bool = { _, _ in false }
    /// Assistive technology asks to run a command on a tab. The answer is whether it ran.
    var onTabCommand: (TabID, TabCommand) -> Bool = { _, _ in false }
    /// Assistive technology asks to run a split command on a tab. The answer is whether it ran.
    var onSplitCommand: (TabID, SplitCommand) -> Bool = { _, _ in false }
    /// Returns whether a tab accepts dropped file URLs (e.g. a local or writable folder tab).
    var canDropFiles: (TabID) -> Bool = { _ in false }
    /// Called when file URLs are dropped onto a tab that accepted them.
    var onFileDrop: (TabID, [URL], _ isCopy: Bool) -> Void = { _, _, _ in }
    private var fileDropTarget: TabID?

    /// Whether a group that shows its tabs also shows its name. Without labels such a group is only
    /// underlined. A collapsed group keeps a chip holding its tab count, so it can be opened again.
    var showsGroupLabels = true {
        didSet { if showsGroupLabels != oldValue { rebuild() } }
    }

    /// Whether tabs that do not fit at their narrowest drop to their leading marks.
    var compactTabs = false {
        didSet {
            guard compactTabs != oldValue else { return }
            followsSelection = true
            arrange()
        }
    }

    /// False while the window is not the main window. The selected tab then has the quieter ink.
    private(set) var isWindowActive = true {
        didSet { for item in items.values { item.isWindowActive = isWindowActive } }
    }

    /// Which button an event is for. Tests replace it, because an event made from scratch carries
    /// no button number and the system form of one depends on the host's screens.
    var buttonNumber: (NSEvent) -> Int = { $0.buttonNumber }

    /// Where a followed press reads what comes next: its drags, its release and, for a drag that
    /// Escape gives up, the keys. Tests supply their own.
    lazy var nextPointerEvent: () -> NSEvent? = { [weak self] in
        self?.window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged, .otherMouseUp, .keyDown])
    }

    /// A place outside the strip that takes a dragged tab, such as the bookmarks bar.
    struct OutsideDrop {
        /// Shows where a tab held at a point of the window would go and returns whether it is taken
        /// there. No point ends the showing.
        var hover: (TabID, NSPoint?) -> Bool = { _, _ in false }
        /// The tab was released at a point that `hover` took. The tab stays where it was.
        var drop: (TabID, NSPoint) -> Void = { _, _ in }
    }

    var outsideDrop = OutsideDrop()

    /// Where a dragged tab is held, as the places beyond the strip are asked about it.
    struct Hold: Equatable {
        /// The pointer, in the window's coordinates.
        var point: NSPoint
        /// From the tab's leading edge to the pointer.
        var grab: CGFloat
        /// The width of the tab as it is drawn in the strip.
        var width: CGFloat
        /// Whether `outsideDrop` takes the tab there.
        var isTakenOutside: Bool
        /// The tab that was selected before the press that started the drag.
        var origin: TabID?
    }

    /// Other windows and empty space, which take a tab dragged out of the strip.
    struct Transfer {
        /// Shows where a tab held somewhere would go and returns it. No hold ends the showing.
        var hover: (TabID, Hold?) -> TabDrop.Destination = { _, hold in
            hold?.isTakenOutside == true ? .outside : .strip
        }
        /// The tab was released where `hover` last answered another window or a new one.
        var drop: (TabID, TabDrop.Destination) -> Void = { _, _ in }
    }

    var transfer = Transfer()

    /// How far the pointer travels before a press becomes a drag.
    static let dragThreshold: CGFloat = 4
    private static let slideDuration = 0.15
    private static let escapeKey: UInt16 = 53
    /// What one notch of a wheel without fine deltas slides the row by.
    private static let wheelStep: CGFloat = 24

    private(set) var strip = TabStrip()
    private(set) var runs: [TabStrip.Run] = []
    var selected: TabID? { strip.selected }
    private(set) var content: [TabID: Content] = [:]
    /// Where everything is drawn. While a piece is dragged this is the strip as a drop would leave
    /// it; the piece itself follows the pointer.
    private(set) var arrangement = TabStripLayout()
    /// How far the row is slid, and whether it slides further to keep the selected tab whole. It
    /// stops following once the user scrolls, until the tabs or the selection change.
    private var scrollOffset: CGFloat = 0
    private var followsSelection = true
    private var drag: Drag?
    /// The tab that was selected before the last press on a tab, which selects the pressed one.
    private var selectedBeforePress: TabID?
    /// The strip as a tab held over it from another window, or a pane held over it by its grip,
    /// would leave it. While set, the strip is drawn that way, so the other pieces make room where
    /// the tab would land.
    var guest: TabStrip? {
        didSet {
            guard guest != oldValue else { return }
            isSettling = true
            arrange()
            isSettling = false
        }
    }
    /// True while the pieces settle after a drop, so they slide to their places.
    private var isSettling = false
    let newTab = IconButton(.plus, label: "New Tab", size: .strip, help: "New Tab", shortcut: "⌘T")
    let search = IconButton(
        .chevronDown,
        label: "Search Tabs",
        size: .strip,
        help: "Search Tabs",
        shortcut: "⇧⌘A"
    )
    private let tabArea = TabArea()
    private var items: [TabID: TabItem] = [:]
    private var chips: [GroupID: Pill] = [:]
    private var lines: [GroupID: GroupLine] = [:]
    private var groupElements: [GroupID: TabGroupElement] = [:]
    /// The item of each split, under its first member.
    private var capsules: [TabID: SplitCapsule] = [:]

    init() {
        super.init(frame: .zero)
        newTab.action = #selector(BrowserWindow.newTab(_:))
        search.action = #selector(BrowserWindow.searchTabs(_:))
        for view in [tabArea, newTab, search] { addSubview(view) }
        setAccessibilityIdentifier("tab-strip")
        newTab.setAccessibilityIdentifier("new-tab")
        search.setAccessibilityIdentifier("tab-search")
        registerForDraggedTypes([.fileURL])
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

    /// The item that holds both tabs of the split a tab is in.
    func capsule(for tab: TabID) -> SplitCapsule? {
        strip.split(containing: tab).flatMap { capsules[$0.first] }
    }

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

    /// Whether a tab or a group is being dragged.
    var isDragging: Bool { drag != nil }

    /// The layout of a strip in this view, as a drag works out its slots.
    func layout(of strip: TabStrip) -> TabStripLayout {
        arranged(strip, chipWidths: chipWidths, revealsSelected: false)
    }

    func show(_ strip: TabStrip, content: [TabID: Content]) {
        guard strip != self.strip || content != self.content else { return }
        if strip != self.strip {
            // A strip that changes under a drag ends it; nothing is committed, and what showed
            // where the piece would go beyond the strip is cleared.
            if let piece = drag?.piece {
                endDrag(commit: false)
                _ = destination(of: piece, heldAt: nil)
            }
            // A tab held over the strip from another window is placed afresh at its next move.
            guest = nil
            followsSelection = true
            runs = strip.runs
        }
        let previousSelection = selected
        self.strip = strip
        self.content = content
        rebuild()
        if previousSelection != selected {
            NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
        }
    }

    private func rebuild() {
        var groups: [(group: TabGroup, members: [TabID])] = []
        var ids: [TabID] = []
        for run in runs {
            switch run {
            case .pinned(let members), .loose(let members): ids += members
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
                // Selection and close gestures go through the strip. The audio button
                // handles its own presses so a background tab can be muted in place.
                item.onSelect = { [weak self] in self?.onSelect(id) }
                item.onToggleMute = { [weak self] in self?.onToggleMute(id) }
                item.onClose = { [weak self] in self?.onClose(id) }
                item.onShowMenu = { [weak self] in self?.onContextMenu(id, nil) }
                // The tab speaks for its tile and title; they are not elements of their own.
                item.setAccessibilityChildren([])
            }
            // Keep the title and pinned status available to assistive technology.
            item.setAccessibilityHelp(strip.isPinned(id) ? "Pinned" : nil)
            item.moreActions = moreActions(for: id, closes: item.isPinned)
            item.title = title
            item.leading =
                content[id]?.icon.map(Leading.image)
                ?? content[id]?.leadingIcon.map(Leading.icon)
                ?? .letter(title, Self.hue(for: title))
            item.isLoading = content[id]?.isLoading ?? false
            item.progress = content[id]?.progress
            item.isAudible = content[id]?.audio == .playing
            item.isMuted = content[id]?.audio == .muted
            item.indicator = content[id]?.indicator ?? .none
            item.isSelected = id == selected
            item.isWindowActive = isWindowActive
            item.setAccessibilityParent(self)
            if let split = strip.split(containing: id), let other = split.partner(of: id) {
                item.setAccessibilityParent(capsules[split.first] ?? self)
                let side =
                    split.axis == .sideBySide
                    ? (id == split.first ? "Left" : "Right") : (id == split.first ? "Top" : "Bottom")
                let focus = id == split.active ? ", focused" : ""
                item.setAccessibilityHelp(
                    "\(side) page of a split with \(content[other]?.title ?? "")\(focus)"
                )
            }
        }
        for (id, capsule) in capsules where !strip.splits.contains(where: { $0.first == id }) {
            capsule.removeFromSuperview()
            capsules[id] = nil
        }
        for split in strip.splits {
            let capsule = capsules[split.first] ?? SplitCapsule()
            if capsules[split.first] == nil {
                capsules[split.first] = capsule
                tabArea.addSubview(capsule, positioned: .below, relativeTo: nil)
            }
            let first = split.first
            capsule.close.onPress = { [weak self] in
                guard let self, let active = strip.split(containing: first)?.active else { return }
                onClose(active)
            }
            capsule.axis = split.axis
            capsule.isSelected = selected.map(split.contains) ?? false
            let title = content[split.active]?.title ?? ""
            capsule.close.label = title.isEmpty ? "Close" : "Close \(title)"
            capsule.close.setAccessibilityParent(capsule)
            capsule.setAccessibilityParent(self)
            capsule.titles = split.members.map { content[$0]?.title ?? "" }
            capsule.activeIndex = split.active == split.second ? 1 : 0
            capsule.onPress = { [weak self] in
                guard let self, let active = strip.split(containing: first)?.active else { return }
                onSelect(active)
            }
            capsule.onShowMenu = { [weak self] in
                guard let self, let active = strip.split(containing: first)?.active else { return }
                onContextMenu(active, nil)
            }
            capsule.moreActions = pairActions(for: split)
            for id in split.members { items[id]?.setAccessibilityParent(capsule) }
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
            chip.hue = hue
            line.hue = hue
            let groupChanged =
                element.count > 0
                && (element.isCollapsed != group.isCollapsed || element.count != members.count)
            element.name = group.name
            element.isCollapsed = group.isCollapsed
            element.count = members.count
            element.tabs = group.isCollapsed ? [] : elements(for: members)
            element.setAccessibilityIdentifier("tab-group-\(place + 1)")
            for item in element.tabs { item.setAccessibilityParent(element) }
            if groupChanged { NSAccessibility.post(element: element, notification: .valueChanged) }
        }
        arrange()
        // Automation addresses a tab by its place among the shown tabs, counted from one. A tab
        // slid out of sight keeps its place and its element.
        // A split is one place: its element takes the number and its parts are named after it.
        var place = 0
        var counted = Set<TabID>()
        for id in arrangement.order {
            guard let split = strip.split(containing: id) else {
                place += 1
                items[id]?.setAccessibilityIdentifier("tab-\(place)")
                continue
            }
            guard counted.insert(split.first).inserted else { continue }
            place += 1
            capsules[split.first]?.setAccessibilityIdentifier("tab-\(place)")
            capsules[split.first]?.close.setAccessibilityIdentifier("tab-\(place)-split-close")
            items[split.first]?.setAccessibilityIdentifier("tab-\(place)-first")
            items[split.second]?.setAccessibilityIdentifier("tab-\(place)-second")
        }
    }

    private func arrange() {
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// What a tab offers assistive technology beside its press and the item's own Close: a step
    /// either way, so reordering needs no pointer, then the commands of the tab's menu, named for
    /// whether the tab is pinned. An item that shows only its mark, as a pinned one does, offers no
    /// Close of its own, so the strip adds it.
    private func moreActions(for id: TabID, closes: Bool) -> [NSAccessibilityCustomAction] {
        var actions: [NSAccessibilityCustomAction] = []
        if closes {
            actions.append(
                NSAccessibilityCustomAction(name: "Close") { [weak self] in
                    self?.onClose(id)
                    return true
                }
            )
        }
        for (name, offset) in [("Move Left", -1), ("Move Right", 1)] {
            actions.append(
                NSAccessibilityCustomAction(name: name) { [weak self] in self?.onStep(id, offset) ?? false }
            )
        }
        for command in TabCommand.allCases {
            let name = command.actionName(pinned: strip.isPinned(id))
            actions.append(
                NSAccessibilityCustomAction(name: name) { [weak self] in
                    self?.onTabCommand(id, command) ?? false
                }
            )
        }
        // A single tab can be split; a tab of a split offers what changes the split.
        let split = strip.split(containing: id)
        let commands: [SplitCommand] =
            split != nil
            ? [
                .focusOther, .swap, .toggleAxis, .dividerBack, .dividerForward, .equalize, .separate,
                .closeBoth,
            ]
            : strip.isPinned(id) ? [] : [.splitRight, .splitBelow]
        for command in commands {
            actions.append(
                NSAccessibilityCustomAction(name: command.title(axis: split?.axis)) { [weak self] in
                    self?.onSplitCommand(id, command) ?? false
                }
            )
        }
        return actions
    }

    /// What a split offers assistive technology as one tab: the focus or the end of either page by
    /// its title, a step either way for the pair, and the commands that change the split.
    private func pairActions(for split: TabSplit) -> [NSAccessibilityCustomAction] {
        var actions: [NSAccessibilityCustomAction] = []
        for (verb, run) in [("Focus", onSelect), ("Close", onClose)] {
            for id in split.members {
                let title = content[id]?.title ?? ""
                actions.append(
                    NSAccessibilityCustomAction(name: "\(verb) \(title)") {
                        run(id)
                        return true
                    }
                )
            }
        }
        let first = split.first
        for (name, offset) in [("Move Left", -1), ("Move Right", 1)] {
            actions.append(
                NSAccessibilityCustomAction(name: name) { [weak self] in self?.onStep(first, offset) ?? false
                }
            )
        }
        let commands: [SplitCommand] = [
            .swap, .toggleAxis, .dividerBack, .dividerForward, .equalize, .separate, .closeBoth,
        ]
        for command in commands {
            actions.append(
                NSAccessibilityCustomAction(name: command.title(axis: split.axis)) { [weak self] in
                    self?.onSplitCommand(first, command) ?? false
                }
            )
        }
        return actions
    }

    /// The elements assistive technology meets for a run's tabs: a tab's item, or one element for
    /// both tabs of a split.
    private func elements(for members: [TabID]) -> [NSView] {
        members.compactMap { id in
            guard let split = strip.split(containing: id) else { return items[id] }
            return split.first == id ? capsules[id] : nil
        }
    }

    /// Loose tabs and groups as they read from the leading edge, then the two buttons. A group
    /// holds its shown tabs, so those are not listed here.
    private var orderedElements: [Any] {
        var elements: [Any] = []
        for run in runs {
            switch run {
            case .pinned(let members), .loose(let members): elements += self.elements(for: members)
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
    override func accessibilitySelectedChildren() -> [Any]? {
        guard let selected, let tab = capsule(for: selected) ?? items[selected] else { return [] }
        return [tab]
    }

    /// A tab without a page icon shows its first letter on a hue that stays the same for the title.
    static func hue(for title: String) -> Hue {
        let hues = Hue.allCases
        let seed = title.unicodeScalars.first.map { Int($0.value) } ?? 0
        return hues[seed % hues.count]
    }

    private var chipWidths: [GroupID: CGFloat] { chips.mapValues { $0.intrinsicContentSize.width } }

    private func arranged(
        _ strip: TabStrip,
        chipWidths: [GroupID: CGFloat],
        revealsSelected: Bool
    ) -> TabStripLayout {
        TabStripLayout.frames(
            width: bounds.width,
            height: bounds.height,
            runs: strip.runs,
            selected: strip.selected,
            compact: compactTabs,
            splits: strip.splits,
            chipWidths: chipWidths,
            showsGroupLabels: showsGroupLabels,
            scroll: scrollOffset,
            revealsSelected: revealsSelected
        )
    }

    override func layout() {
        super.layout()
        if let drag {
            arrangement = drag.layout
        } else if let guest {
            arrangement = arranged(guest, chipWidths: chipWidths, revealsSelected: false)
        } else {
            arrangement = arranged(strip, chipWidths: chipWidths, revealsSelected: followsSelection)
            scrollOffset = arrangement.scroll
        }
        place(sliding: isSettling)
    }

    /// Puts every view where `arrangement` has it. A dragged piece is held where the pointer has
    /// it instead. With `sliding` the other pieces move to their places over a moment.
    private func place(sliding: Bool = false) {
        // A held piece may reach a little past the row, where its last slot is.
        tabArea.frame = arrangement.tabArea.union(
            CGRect(x: 0, y: 0, width: drag?.reach.upperBound ?? 0, height: arrangement.tabArea.height)
        )
        newTab.frame = arrangement.newTab
        search.frame = arrangement.search
        let held = drag.map { (views: Set(views(of: $0.piece).map(ObjectIdentifier.init)), shift: $0.shift) }
        NSAnimationContext.beginGrouping()
        defer { NSAnimationContext.endGrouping() }
        NSAnimationContext.current.duration = sliding ? Self.slideDuration : 0
        NSAnimationContext.current.allowsImplicitAnimation = sliding
        func put(_ view: NSView, at frame: CGRect) {
            if let held, held.views.contains(ObjectIdentifier(view)) {
                view.frame = frame.offsetBy(dx: held.shift, dy: 0)
            } else if sliding, view.frame.size == frame.size, !view.isHidden {
                view.animator().setFrameOrigin(frame.origin)
            } else {
                view.frame = frame
            }
        }
        for (first, capsule) in capsules {
            let pair = arrangement.pairs.first { $0.split.first == first }
            capsule.isHidden = pair == nil
            guard let pair else { continue }
            capsule.markFrame = pair.mark?.offsetBy(dx: -pair.frame.minX, dy: -pair.frame.minY) ?? .zero
            capsule.closeFrame = pair.close?.offsetBy(dx: -pair.frame.minX, dy: -pair.frame.minY) ?? .zero
            capsule.composite =
                pair.isComposite
                ? pair.split.members.map { id in
                    SplitCapsule.Tile(image: content[id]?.icon, hue: Self.hue(for: content[id]?.title ?? ""))
                }
                : nil
            // One mark stands for both pages, so the pointer is told what they are.
            capsule.toolTip =
                pair.isComposite
                ? pair.split.members.map { id in
                    (content[id]?.title ?? "") + (id == pair.split.active ? " (focused)" : "")
                }
                .joined(separator: pair.split.axis == .sideBySide ? "  |  " : "  /  ")
                : nil
            capsule.halves = pair.isComposite ? [] : pair.split.members.compactMap { items[$0] }
            put(capsule, at: pair.frame)
        }
        for (id, item) in items {
            let pair = arrangement.pairs.first { $0.split.contains(id) }
            item.isHidden = arrangement.tabs[id] == nil
            item.isSegment = pair != nil
            // The composite mark is drawn by the capsule. The item stays for assistive technology.
            item.alphaValue = pair?.isComposite == true ? 0 : 1
            guard let frame = arrangement.tabs[id] else { continue }
            let showsOnlyMark =
                frame.width
                < (pair == nil ? TabStripLayout.minimumTabWidth : TabStripLayout.minimumTabWidth - 16)
            if item.isPinned != showsOnlyMark {
                item.isPinned = showsOnlyMark
                item.moreActions = moreActions(for: id, closes: showsOnlyMark)
            }
            put(item, at: frame)
        }
        // A group that a drop would dissolve is not in the arrangement.
        for (id, chip) in chips {
            let group = arrangement.groups.first { $0.id == id }
            chip.isHidden = group?.chip == nil
            lines[id]?.isHidden = group?.isUnderlined != true
            guard let group else { continue }
            if let frame = group.chip { put(chip, at: frame) }
            if let line = lines[id] { put(line, at: group.line) }
            if let span = span(of: id) { groupElements[id]?.frame = span }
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
            if current is IconButton { return hit }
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

    /// The tab at a point. Around the halves of a split, its item counts as the active half.
    private func tab(at point: NSPoint) -> TabID? {
        guard arrangement.tabArea.contains(point) else { return nil }
        return arrangement.order.first { arrangement.tabs[$0]?.contains(point) == true }
            ?? arrangement.pairs.first { $0.frame.contains(point) }?.split.active
    }

    private func closeRect(of id: TabID) -> CGRect? {
        guard let item = items[id], let frame = arrangement.tabs[id], !item.isPinned, !item.isSegment,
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
        // A control-click never comes here: the window hands it to `rightMouseDown` as a right click.
        if let group = group(at: point) {
            if let release = follow(.group(group), from: point),
                chipRect(of: group)?.contains(release) == true
            {
                onToggleGroup(group)
            }
            return
        }
        guard let id = tab(at: point) else {
            // Empty strip: the chrome view decides between a window drag and a double-click.
            super.mouseDown(with: event)
            return
        }
        if closeRect(of: id)?.contains(point) == true {
            if isReleased(inside: { self.closeRect(of: id) }) { onClose(id) }
            return
        }
        // The press selects; only then may it become a drag.
        selectedBeforePress = selected
        onSelect(id)
        _ = follow(.tab(id), from: point)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let group = group(at: point) {
            onGroupMenu(group, event)
        } else {
            onContextMenu(tab(at: point), event)
        }
    }

    /// A press of the middle button closes the tab it is released on, when that is the tab it
    /// went down on. On a chip or on empty strip it does nothing.
    override func otherMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard buttonNumber(event) == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        guard group(at: point) == nil, let id = tab(at: point) else { return }
        while let next = nextPointerEvent() {
            guard next.type == .otherMouseUp else { continue }
            if tab(at: convert(next.locationInWindow, from: nil)) == id { onClose(id) }
            return
        }
    }

    // MARK: - Scrolling

    /// Slides the row of tabs when it is wider than its room. The row then stays where the user
    /// left it until the tabs or the selection change.
    func slide(by distance: CGFloat) {
        guard drag == nil, arrangement.maximumScroll > 0 else { return }
        followsSelection = false
        scrollOffset = arrangement.scroll + distance
        arrange()
    }

    /// A wheel or two fingers moving either way slide the row.
    override func scrollWheel(with event: NSEvent) {
        guard arrangement.maximumScroll > 0 else {
            super.scrollWheel(with: event)
            return
        }
        let across = event.scrollingDeltaX
        let along = event.scrollingDeltaY
        let delta = abs(across) >= abs(along) ? across : along
        slide(by: -delta * (event.hasPreciseScrollingDeltas ? 1 : Self.wheelStep))
    }

    // MARK: - File Drops onto Folder Tabs

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateFileDropTarget(from: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateFileDropTarget(from: sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        clearFileDropTarget()
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { clearFileDropTarget() }
        let point = convert(sender.draggingLocation, from: nil)
        guard let id = tab(at: point), canDropFiles(id) else { return false }
        let urls = FileMutationController.readFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        let isCopy =
            NSEvent.modifierFlags.contains(.option)
            || (!NSEvent.modifierFlags.contains(.command)
                && !sender.draggingSourceOperationMask.contains(.move))
        onFileDrop(id, urls, isCopy)
        return true
    }

    private func updateFileDropTarget(from sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = FileMutationController.readFileURLs(from: sender.draggingPasteboard)
        let point = convert(sender.draggingLocation, from: nil)
        guard !urls.isEmpty, let id = tab(at: point), canDropFiles(id) else {
            clearFileDropTarget()
            return []
        }
        if fileDropTarget != id {
            clearFileDropTarget()
            fileDropTarget = id
            items[id]?.layer?.borderWidth = 1.5
            items[id]?.layer?.borderColor = interfaceTheme.palette.accent.cgColor
        }
        if NSEvent.modifierFlags.contains(.option) { return .copy }
        if NSEvent.modifierFlags.contains(.command) { return .move }
        return sender.draggingSourceOperationMask.contains(.move) ? .move : .copy
    }

    private func clearFileDropTarget() {
        guard let previous = fileDropTarget else { return }
        fileDropTarget = nil
        items[previous]?.layer?.borderWidth = 0
        items[previous]?.layer?.borderColor = nil
    }

    // MARK: - Dragging

    /// A tab or a group being dragged along the strip.
    private struct Drag {
        typealias Piece = TabDrop.Piece

        let piece: Piece
        /// Every place the piece can be dropped, in strip order.
        let slots: [TabDrop.Slot]
        let chipWidths: [GroupID: CGFloat]
        /// From the piece's leading edge to the pointer.
        let grab: CGFloat
        /// How far along the strip the piece can be held: from the first slot to the last, as far
        /// as they can be seen.
        let reach: ClosedRange<CGFloat>
        /// Where a release now would drop the piece, and the strip as that would leave it.
        var slot: TabDrop.Slot
        var layout: TabStripLayout
        /// The leading edge of the piece where the pointer holds it.
        var minX: CGFloat
        /// Whether the piece is held over another window or over empty space. The strip is then
        /// drawn without it.
        var isAway = false

        /// How far the piece is held from its slot.
        var shift: CGFloat { minX - slot.frame.minX }
    }

    /// The views that make up a dragged piece.
    private func views(of piece: Drag.Piece) -> [NSView] {
        switch piece {
        case .tab(let id):
            return strip.unit(of: id).compactMap { items[$0] } + [capsule(for: id)].compactMap { $0 }
        case .group(let id):
            let members = strip.tabs.filter { $0.group == id }.map(\.id)
            let held: [NSView] = members.compactMap { items[$0] } + members.compactMap { capsules[$0] }
            return held + [chips[id], lines[id]].compactMap { $0 }
        }
    }

    /// Follows a press on a tab or a chip. Once the pointer has travelled past the threshold the
    /// piece is dragged: it follows the pointer along the strip, the rest make room, and the
    /// release drops it. A tab held beyond the strip goes where `outsideDrop` and `transfer` say.
    /// Escape puts everything back.
    ///
    /// The window never moves: it is not movable by its background, and only empty space asks
    /// for a window drag.
    ///
    /// - Returns: Where the press was released when it never became a drag, and nil otherwise.
    private func follow(_ piece: Drag.Piece, from start: CGPoint) -> CGPoint? {
        layoutSubtreeIfNeeded()
        let origin: CGFloat? =
            switch piece {
            case .tab(let id): arrangement.unitFrame(of: id)?.minX
            case .group(let id): arrangement.groups.first { $0.id == id }?.line.minX
            }
        guard let origin else { return nil }
        let grab = start.x - origin
        var isGivenUp = false
        var wasDragged = false
        defer { _ = destination(of: piece, heldAt: nil) }
        while let event = nextPointerEvent() {
            let point = convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseUp:
                guard drag != nil else { return isGivenUp || wasDragged ? nil : point }
                let target = destination(of: piece, heldAt: event.locationInWindow)
                if target == .strip { moveDrag(to: point.x) }
                endDrag(commit: target == .strip)
                guard case .tab(let id) = piece else { return nil }
                switch target {
                case .strip: break
                case .outside: outsideDrop.drop(id, event.locationInWindow)
                case .window, .newWindow, .pane: transfer.drop(id, target)
                }
                return nil
            case .leftMouseDragged where !isGivenUp:
                if drag == nil {
                    guard hypot(point.x - start.x, point.y - start.y) > Self.dragThreshold else { continue }
                    // The piece may have gone while the press was held.
                    guard beginDrag(piece, grab: grab) else {
                        isGivenUp = true
                        continue
                    }
                    wasDragged = true
                }
                switch destination(of: piece, heldAt: event.locationInWindow) {
                case .strip: moveDrag(to: point.x)
                // A tab held over a place that takes it waits in the strip where it was held last.
                case .outside: if drag?.isAway == true { moveDrag(to: point.x) }
                case .window, .newWindow, .pane: holdAway()
                }
            case .keyDown where event.keyCode == Self.escapeKey:
                endDrag(commit: false)
                isGivenUp = true
                _ = destination(of: piece, heldAt: nil)
            default: continue
            }
        }
        // The events ran out before a release: nothing is dropped.
        endDrag(commit: false)
        return nil
    }

    /// What takes the dragged piece at a point of the window, shown wherever that is. No point
    /// ends the showing. Groups stay in the strip. The two tabs of a split go together.
    private func destination(of piece: Drag.Piece, heldAt point: NSPoint?) -> TabDrop.Destination {
        guard case .tab(let id) = piece else { return .strip }
        let outside = point.flatMap { bounds.contains(convert($0, from: nil)) ? nil : $0 }
        let isTakenOutside = outsideDrop.hover(id, outside)
        guard let point, let drag else { return transfer.hover(id, nil) }
        return transfer.hover(
            id,
            Hold(
                point: point,
                grab: drag.grab,
                width: drag.slot.frame.width,
                isTakenOutside: isTakenOutside,
                origin: selectedBeforePress
            )
        )
    }

    private func beginDrag(_ piece: Drag.Piece, grab: CGFloat) -> Bool {
        let widths = chipWidths
        let arranged: (TabStrip) -> TabStripLayout = { [self] in
            self.arranged($0, chipWidths: widths, revealsSelected: false)
        }
        let slots =
            switch piece {
            case .tab(let id): TabDrop.slots(forTab: id, in: strip, arranged: arranged)
            case .group(let id): TabDrop.slots(forGroup: id, in: strip, arranged: arranged)
            }
        // The drag starts from the slot that leaves the strip as it is.
        let resting = slots.first { slot in
            var moved = strip
            slot.move.apply(to: &moved)
            return moved == strip
        }
        guard let resting else { return false }
        let layout = arranged(strip)
        let start = max(0, slots.map(\.frame.minX).min() ?? 0)
        let end = min(layout.room, slots.map(\.frame.maxX).max() ?? 0)
        drag = Drag(
            piece: piece,
            slots: slots,
            chipWidths: widths,
            grab: grab,
            reach: start...max(start, end),
            slot: resting,
            layout: layout,
            minX: resting.frame.minX
        )
        for view in views(of: piece) { view.layer?.zPosition = 1 }
        return true
    }

    private func moveDrag(to pointer: CGFloat) {
        guard var drag else { return }
        let width = drag.slot.frame.width
        drag.minX = max(drag.reach.lowerBound, min(pointer - drag.grab, drag.reach.upperBound - width))
        let slot = TabDrop.slot(at: drag.minX + width / 2, among: drag.slots) ?? drag.slot
        // A piece that comes back from beyond the strip takes its place in it again.
        let lands = slot != drag.slot || drag.isAway
        if lands {
            var moved = strip
            slot.move.apply(to: &moved)
            drag.slot = slot
            drag.isAway = false
            drag.layout = arranged(moved, chipWidths: drag.chipWidths, revealsSelected: false)
            arrangement = drag.layout
        }
        self.drag = drag
        place(sliding: lands)
    }

    /// Draws the strip as it is once the dragged tab has left it: the tab is out of sight and the
    /// rest close up.
    private func holdAway() {
        guard var drag, !drag.isAway, case .tab(let id) = drag.piece else { return }
        var left = strip
        for member in strip.unit(of: id) { _ = left.remove(member) }
        drag.isAway = true
        drag.layout = arranged(left, chipWidths: drag.chipWidths, revealsSelected: false)
        arrangement = drag.layout
        self.drag = drag
        place(sliding: true)
    }

    /// Ends a drag. A commit hands the drop to the owner, which changes the strip; otherwise, or
    /// when the drop changes nothing, the pieces go back to where they were.
    private func endDrag(commit: Bool) {
        guard let drag else { return }
        for view in views(of: drag.piece) { view.layer?.zPosition = 0 }
        self.drag = nil
        var moved = strip
        drag.slot.move.apply(to: &moved)
        isSettling = true
        if commit, moved != strip { onMove(drag.slot.move) }
        arrange()
        isSettling = false
    }
}
