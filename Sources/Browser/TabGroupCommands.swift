import AppKit
import Interface
import Profile
import Workspace

/// How the tab strip behaves, as the user set it.
struct TabStripPreferences: Equatable {
    /// Whether a group shows its name beside its tabs. Without it the group is only underlined.
    var showsGroupLabels = true
    /// Whether a tab opened from a grouped tab joins that group. Otherwise it goes to the end of
    /// the strip, outside every group.
    var newTabOpensInSameGroup = true
    /// Whether tabs that do not fit at their narrowest drop to their leading marks.
    var compactTabs = false

    var placement: NewTabPlacement { newTabOpensInSameGroup ? .sameGroup : .endOfStrip }
}

extension TabStripPreferences {
    /// The strip's share of the user's settings.
    init(_ settings: Profile.Settings) {
        self.init(
            showsGroupLabels: settings.showsGroupLabels,
            newTabOpensInSameGroup: settings.newTabOpensInSameGroup,
            compactTabs: settings.compactTabs
        )
    }
}

/// Tab groups: the commands, the menus on a chip and on a tab, and the panel for a group's name
/// and colour.
extension BrowserWindow {
    static let tabGroupCommands = [
        MenuCommand(
            menu: .tab,
            title: "New Tab Group",
            action: #selector(newTabGroup(_:)),
            key: "g",
            modifiers: [.command, .option],
            isEnabled: { window in window.strip.selected.map { !window.strip.isPinned($0) } ?? false }
        )
    ]

    static let newGroupName = "New Group"

    func configureTabGroups() {
        tabStrip.onToggleGroup = { [weak self] id in self?.toggleGroup(id) }
        tabStrip.onGroupMenu = { [weak self] id, event in
            guard let self else { return }
            if let event {
                KitMenu.popUpContextMenu(groupMenu(for: id), named: .tabGroup, with: event, for: tabStrip)
            } else {
                // Assistive technology waits for its answer, and a menu holds the caller until
                // it closes, so the menu opens after the request has returned.
                Task { [weak self] in self?.popUpGroupMenu(for: id) }
            }
        }
    }

    private func popUpGroupMenu(for id: GroupID) {
        guard strip.groups.contains(where: { $0.id == id }), let anchor = tabStrip.anchor(for: id) else {
            return
        }
        let rect = tabStrip.convert(anchor.rect, from: anchor.view)
        KitMenu.popUp(
            groupMenu(for: id),
            named: .tabGroup,
            at: NSPoint(x: rect.minX, y: rect.maxY),
            in: tabStrip
        )
    }

    // MARK: - Changes

    /// The first colour no group uses yet; with every colour taken they come round again.
    private var nextGroupColor: GroupColor {
        let colors = GroupColor.allCases
        return colors.first { color in !strip.groups.contains { $0.color == color } }
            ?? colors[strip.groups.count % colors.count]
    }

    /// Puts tabs in a new group where the first of them is. Pinned tabs stay out of it. Returns nil
    /// when none is an unpinned tab of this window.
    @discardableResult
    func groupTabs(_ ids: [TabID], name: String = newGroupName, color: GroupColor? = nil) -> GroupID? {
        guard ids.contains(where: { tabs[$0] != nil && !strip.isPinned($0) }) else { return nil }
        let color = color ?? nextGroupColor
        var group: GroupID?
        update { group = $0.group(ids, name: name, color: color) }
        return group
    }

    /// Moves a tab to the end of a group. A pinned tab joins no group.
    func addTab(_ id: TabID, to group: GroupID) {
        guard strip.groups.contains(where: { $0.id == group }), !strip.isPinned(id) else { return }
        update { $0.move(id, to: $0.tabs.count, joining: group) }
    }

    /// Takes a tab out of its group and puts it right after the group.
    func removeTabFromGroup(_ id: TabID) {
        guard let group = strip.tabs.first(where: { $0.id == id })?.group,
            let last = strip.tabs.lastIndex(where: { $0.group == group })
        else { return }
        update { $0.move(id, to: last, joining: nil) }
    }

    /// Renames or recolours a group; a nil argument leaves that field as it is.
    func updateGroup(_ id: GroupID, name: String? = nil, color: GroupColor? = nil) {
        update { $0.update(id, name: name, color: color) }
    }

    /// Collapses an open group or opens a collapsed one. Returns false, and changes nothing, when
    /// collapsing would hide the only tab that can be selected.
    @discardableResult
    func toggleGroup(_ id: GroupID) -> Bool {
        guard let group = strip.groups.first(where: { $0.id == id }) else { return false }
        var changed = false
        update { changed = $0.setCollapsed(id, !group.isCollapsed) }
        return changed
    }

    func ungroup(_ id: GroupID) {
        update { $0.ungroup(id) }
    }

    /// Closes every tab of a group. The selected tab goes last, so no other tab of the group is
    /// shown on the way.
    func closeGroup(_ id: GroupID) {
        let members = strip.tabs.filter { $0.group == id }.map(\.id)
        for member in members.filter({ $0 != strip.selected }) + members.filter({ $0 == strip.selected }) {
            if let tab = tabs[member] { close(tab) }
        }
    }

    // MARK: - Menus

    /// What a group menu item acts on.
    private struct Choice {
        var group: GroupID?
        var tab: TabID?
        var color: GroupColor?
    }

    private func item(_ title: String, _ action: Selector, _ choice: Choice) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = choice
        return item
    }

    /// The items that change a group itself: its name, its colour, and its end.
    private func groupItems(for group: TabGroup) -> [NSMenuItem] {
        let colors = NSMenuItem(title: "Colour", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Colour")
        for color in GroupColor.allCases {
            let choice = item(
                color.rawValue.capitalized,
                #selector(recolorGroupFromMenu(_:)),
                Choice(group: group.id, color: color)
            )
            choice.state = color == group.color ? .on : .off
            submenu.addItem(choice)
        }
        colors.submenu = submenu
        let target = Choice(group: group.id)
        return [
            item("Rename…", #selector(renameGroupFromMenu(_:)), target),
            colors,
            .separator(),
            item("Ungroup", #selector(ungroupFromMenu(_:)), target),
            item("Close Group", #selector(closeGroupFromMenu(_:)), target),
        ]
    }

    /// The menu for a right click on a group's chip.
    func groupMenu(for id: GroupID) -> NSMenu {
        let menu = NSMenu()
        guard let group = strip.groups.first(where: { $0.id == id }) else { return menu }
        for item in groupItems(for: group) { menu.addItem(item) }
        return menu
    }

    /// Adds what a tab's menu offers about groups: a new group, the other groups to join, and
    /// leaving its own. While labels are hidden an open group has no chip to click, so its tabs'
    /// menus carry the group's own menu as well.
    ///
    /// A pinned tab can join no group, so its menu shows the items to join one without an action,
    /// which leaves them disabled.
    func addGroupItems(to menu: NSMenu, for tab: TabID) {
        guard let entry = strip.tabs.first(where: { $0.id == tab }) else { return }
        menu.addItem(.separator())
        let new = item("Add to New Group", #selector(addToNewGroupFromMenu(_:)), Choice(tab: tab))
        menu.addItem(new)
        let others = strip.groups.filter { $0.id != entry.group }
        guard !entry.isPinned else {
            new.action = nil
            if !others.isEmpty { menu.addItem(withTitle: "Add to Group", action: nil, keyEquivalent: "") }
            return
        }
        if !others.isEmpty {
            let join = menu.addItem(withTitle: "Add to Group", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: "Add to Group")
            for group in others {
                let title = group.name.isEmpty ? "\(group.color.rawValue.capitalized) Group" : group.name
                submenu.addItem(
                    item(title, #selector(addToGroupFromMenu(_:)), Choice(group: group.id, tab: tab))
                )
            }
            join.submenu = submenu
        }
        guard let own = strip.groups.first(where: { $0.id == entry.group }) else { return }
        menu.addItem(item("Remove from Group", #selector(removeFromGroupFromMenu(_:)), Choice(tab: tab)))
        guard !tabStripPreferences.showsGroupLabels else { return }
        let whole = menu.addItem(withTitle: "Tab Group", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Tab Group")
        submenu.addItem(item("Collapse Group", #selector(toggleGroupFromMenu(_:)), Choice(group: own.id)))
        submenu.addItem(.separator())
        for item in groupItems(for: own) { submenu.addItem(item) }
        whole.submenu = submenu
    }

    private func choice(of item: NSMenuItem) -> Choice? { item.representedObject as? Choice }

    // MARK: - Name and colour panel

    /// Opens the panel for a group's name and colour at its chip. Return takes the name; Escape,
    /// or a press elsewhere, leaves the name as it was. A colour is taken as soon as it is chosen.
    /// Either way keyboard focus goes back to where it was.
    func editGroup(_ id: GroupID) {
        guard let group = strip.groups.first(where: { $0.id == id }), let anchor = tabStrip.anchor(for: id)
        else { return }
        groupEditor?.panel.dismiss()
        let editor = TabGroupEditor(name: group.name, color: group.color)
        editor.onCommit = { [weak self] name in self?.updateGroup(id, name: name) }
        editor.onColor = { [weak self] color in self?.updateGroup(id, color: color) }
        editor.panel.onDismiss = { [weak self, weak editor] in
            if let self, groupEditor === editor { groupEditor = nil }
        }
        groupEditor = editor
        editor.panel.show(relativeTo: anchor.view, rect: anchor.rect)
    }

    // MARK: - Actions

    /// Puts the selected tab in a group of its own and asks for the group's name.
    @objc func newTabGroup(_ sender: Any?) {
        if let id = strip.selected, let group = groupTabs([id]) { editGroup(group) }
    }

    @objc private func addToNewGroupFromMenu(_ item: NSMenuItem) {
        if let tab = choice(of: item)?.tab, let group = groupTabs([tab]) { editGroup(group) }
    }

    @objc private func addToGroupFromMenu(_ item: NSMenuItem) {
        if let choice = choice(of: item), let tab = choice.tab, let group = choice.group {
            addTab(tab, to: group)
        }
    }

    @objc private func removeFromGroupFromMenu(_ item: NSMenuItem) {
        if let tab = choice(of: item)?.tab { removeTabFromGroup(tab) }
    }

    @objc private func renameGroupFromMenu(_ item: NSMenuItem) {
        if let group = choice(of: item)?.group { editGroup(group) }
    }

    @objc private func recolorGroupFromMenu(_ item: NSMenuItem) {
        if let choice = choice(of: item), let group = choice.group { updateGroup(group, color: choice.color) }
    }

    @objc private func toggleGroupFromMenu(_ item: NSMenuItem) {
        if let group = choice(of: item)?.group { toggleGroup(group) }
    }

    @objc private func ungroupFromMenu(_ item: NSMenuItem) {
        if let group = choice(of: item)?.group { ungroup(group) }
    }

    @objc private func closeGroupFromMenu(_ item: NSMenuItem) {
        if let group = choice(of: item)?.group { closeGroup(group) }
    }
}

/// The panel for a group's name and colour: a field over a row of the six colours.
@MainActor
final class TabGroupEditor: NSObject {
    let field: TextField
    let swatches: SwatchPicker
    let panel: PopoverPanel
    /// Called with the trimmed name when the user confirms it.
    var onCommit: (String) -> Void = { _ in }
    /// Called when the user chooses another colour.
    var onColor: (GroupColor) -> Void = { _ in }

    init(name: String, color: GroupColor) {
        field = TextField(name, placeholder: "Group name", label: "Group name")
        swatches = SwatchPicker(label: "Group colour", selected: ThemeBridge.hue(color), colors: .hue)
        panel = PopoverPanel(content: Content(field: field, swatches: swatches), mode: .interactive)
        super.init()
        panel.label = "Tab Group"
        panel.automationIdentifier = "group-editor"
        panel.initialFirstResponder = field.editor
        field.setAccessibilityIdentifier("group-name-field")
        swatches.setAccessibilityIdentifier("group-color")
        field.onCommand = { [weak self] command in
            guard command == .commit else { return false }
            self?.commit()
            return true
        }
        // Automation confirms a field through its action, with no Return key.
        field.editor.target = self
        field.editor.action = #selector(confirm(_:))
        swatches.onChange = { [weak self] hue in
            if let color = GroupColor.allCases.first(where: { ThemeBridge.hue($0) == hue }) {
                self?.onColor(color)
            }
        }
    }

    /// Takes the name in the field and closes the panel.
    func commit() {
        guard panel.isShown else { return }
        onCommit(field.text.trimmingCharacters(in: .whitespacesAndNewlines))
        panel.dismiss()
    }

    @objc private func confirm(_ sender: Any?) { commit() }

    private final class Content: NSView {
        private static let padding = Space.x12
        private let field: TextField
        private let swatches: SwatchPicker

        init(field: TextField, swatches: SwatchPicker) {
            self.field = field
            self.swatches = swatches
            super.init(frame: .zero)
            addSubview(field)
            addSubview(swatches)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        override var fittingSize: NSSize {
            NSSize(
                width: TextFieldStyle.width + 2 * Self.padding,
                height: TextFieldStyle.height + SwatchPickerStyle.side + 3 * Self.padding
            )
        }

        override func layout() {
            super.layout()
            let padding = Self.padding
            field.frame = NSRect(
                x: padding,
                y: padding,
                width: bounds.width - 2 * padding,
                height: TextFieldStyle.height
            )
            let size = swatches.intrinsicContentSize
            swatches.frame = NSRect(
                x: padding,
                y: field.frame.maxY + padding,
                width: size.width,
                height: size.height
            )
        }
    }
}
