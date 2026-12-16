import AppKit
import Interface
import Workspace

/// The panel that lists a window's tabs under a filter field. Typing narrows the list, the arrows
/// move through it, Return shows the highlighted tab and Escape closes the panel. Keyboard focus
/// then goes back to where it was.
@MainActor
final class TabSearch: NSObject {
    /// What the panel knows of one tab.
    struct Entry: Equatable {
        var id: TabID
        var title: String
        /// The page's address, empty for a page of the browser's own.
        var address = ""
        var host: String?
        /// The name of the tab's group.
        var group: String?
        var icon: NSImage?
    }

    static let width: CGFloat = 360
    /// The list scrolls once it holds more rows than this.
    static let visibleRows = 10

    let field = TextField(placeholder: "Search tabs", label: "Search tabs")
    let list = ListPanel(label: "Tabs")
    let panel: PopoverPanel
    /// Called with the chosen tab after the panel has closed.
    var onChoose: (TabID) -> Void = { _ in }

    private(set) var entries: [Entry] = []
    /// The entries the list shows, in its order.
    private(set) var shown: [Entry] = []
    private var query = ""
    private var selected: TabID?
    private let content: Content
    private weak var anchor: NSView?

    override init() {
        content = Content(field: field, list: list)
        panel = PopoverPanel(content: content, mode: .interactive)
        super.init()
        panel.label = "Search Tabs"
        panel.automationIdentifier = "tab-search-panel"
        panel.initialFirstResponder = field.editor
        field.setAccessibilityIdentifier("tab-search-field")
        list.setAccessibilityIdentifier("tab-search-list")
        field.onChange = { [weak self] text in self?.filter(by: text) }
        field.onCommand = { [weak self] command in
            guard let self else { return false }
            switch command {
            case .moveDown: list.moveHighlight(by: 1)
            case .moveUp: list.moveHighlight(by: -1)
            case .commit: confirm(nil)
            case .cancel: panel.dismiss()
            }
            return true
        }
        // Automation confirms a field through its action, with no Return key.
        field.editor.target = self
        field.editor.action = #selector(confirm(_:))
        list.onActivate = { [weak self] id in
            if let id = id.base as? TabID { self?.choose(id) }
        }
        list.onHighlight = { [weak self] id in
            if let id { self?.content.reveal(row: id) }
        }
    }

    /// The entries whose title or address holds `query`, whatever the case of either.
    /// An empty query keeps them all.
    nonisolated static func matches(_ entries: [Entry], query: String) -> [Entry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            [entry.title, entry.address].contains {
                $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    /// Opens the panel under `anchor` with the given tabs, or closes it when it is open.
    func toggle(_ entries: [Entry], selected: TabID?, relativeTo anchor: NSView) {
        if panel.isShown {
            panel.dismiss()
        } else if !panel.wasClosed(by: NSApp.currentEvent) {
            show(entries, selected: selected, relativeTo: anchor)
        }
    }

    func show(_ entries: [Entry], selected: TabID?, relativeTo anchor: NSView) {
        self.entries = entries
        self.selected = selected
        self.anchor = anchor
        field.text = ""
        filter(by: "")
    }

    /// Narrows the list and highlights its first row. With nothing typed the selected tab is
    /// highlighted, so the arrows start from it.
    private func filter(by text: String) {
        query = text
        shown = Self.matches(entries, query: text)
        if shown.isEmpty {
            list.items = [
                .row(
                    ListRow(
                        id: "none",
                        title: "No tabs match",
                        isEnabled: false,
                        identifier: "tab-search-empty"
                    )
                )
            ]
        } else {
            list.items = shown.enumerated().map { place, entry in
                .row(
                    ListRow(
                        id: entry.id,
                        title: entry.title,
                        leading: entry.icon.map(Leading.image)
                            ?? .letter(entry.title, TabStripView.hue(for: entry.title)),
                        detail: entry.host,
                        trailing: entry.group,
                        identifier: "tab-search-row-\(place + 1)"
                    )
                )
            }
        }
        let preferred = text.isEmpty ? shown.first { $0.id == selected } : nil
        list.highlightedID = (preferred ?? shown.first).map { AnyHashable($0.id) }
        // The panel is as tall as its rows, up to the most it shows at once.
        guard let anchor else { return }
        panel.show(relativeTo: anchor, alignment: .end, width: Self.width)
        if let id = list.highlightedID { content.reveal(row: id) }
    }

    /// Shows the highlighted tab. A value set in the field without typing is taken first.
    @objc private func confirm(_ sender: Any?) {
        guard panel.isShown else { return }
        if field.text != query { filter(by: field.text) }
        list.activateHighlighted()
    }

    private func choose(_ id: TabID) {
        guard panel.isShown else { return }
        // Focus goes back to the window before the tab changes, so the tab that is left keeps the
        // focus it had.
        panel.dismiss()
        onChoose(id)
    }

    /// The field over the list, which scrolls when it is taller than the room it gets.
    private final class Content: NSView {
        private static let padding = Space.x12
        private let field: TextField
        private let list: ListPanel
        private let scroller = NSScrollView()

        init(field: TextField, list: ListPanel) {
            self.field = field
            self.list = list
            super.init(frame: .zero)
            scroller.drawsBackground = false
            scroller.hasVerticalScroller = true
            scroller.autohidesScrollers = true
            scroller.scrollerStyle = .overlay
            scroller.documentView = list
            // The list is the element; the view that scrolls it is not one.
            scroller.setAccessibilityElement(false)
            addSubview(field)
            addSubview(scroller)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        private var listHeight: CGFloat {
            let most = CGFloat(TabSearch.visibleRows) * list.density.rowHeight + 2 * ListPanelStyle.inset
            return min(list.intrinsicContentSize.height, most)
        }

        override var fittingSize: NSSize {
            NSSize(
                width: TabSearch.width,
                height: Self.padding + TextFieldStyle.height + ListPanelStyle.inset + listHeight
            )
        }

        override func layout() {
            super.layout()
            field.frame = NSRect(
                x: Self.padding,
                y: Self.padding,
                width: bounds.width - 2 * Self.padding,
                height: TextFieldStyle.height
            )
            let top = field.frame.maxY + ListPanelStyle.inset
            scroller.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
            list.frame = NSRect(x: 0, y: 0, width: bounds.width, height: list.intrinsicContentSize.height)
        }

        /// Scrolls the list so the row and the list's margin beside it can be seen.
        func reveal(row id: AnyHashable) {
            layoutSubtreeIfNeeded()
            guard let frame = list.frame(ofRow: id) else { return }
            list.scrollToVisible(frame.insetBy(dx: 0, dy: -ListPanelStyle.inset))
        }
    }
}

/// Searching the window's tabs: the command, the button at the end of the strip and what the panel
/// lists.
extension BrowserWindow {
    static let tabSearchCommands = [
        MenuCommand(
            menu: .tab,
            title: "Search Tabs",
            action: #selector(searchTabs(_:)),
            key: "a",
            modifiers: [.command, .shift]
        )
    ]

    func configureTabSearch() {
        tabStrip.search.target = self
        tabSearch.onChoose = { [weak self] id in self?.update { $0.select(id) } }
    }

    /// Every tab of this window in strip order, including those of collapsed groups.
    var tabSearchEntries: [TabSearch.Entry] {
        strip.tabs.compactMap { entry in
            guard let tab = tabs[entry.id] else { return nil }
            let url = tab.page == nil ? tab.current : nil
            let group = strip.groups.first { $0.id == entry.group }?.name
            return TabSearch.Entry(
                id: entry.id,
                title: tab.title,
                address: url?.absoluteString ?? "",
                host: url?.host,
                group: group.flatMap { $0.isEmpty ? nil : $0 },
                icon: tab.icon
            )
        }
    }

    /// Opens the list of this window's tabs under the button at the end of the strip, or closes it.
    @objc func searchTabs(_ sender: Any?) {
        tabSearch.toggle(tabSearchEntries, selected: strip.selected, relativeTo: tabStrip.search)
    }
}
