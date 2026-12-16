import AppKit
import Interface
import Profile
import Workspace

/// The list of suggestions under the address field.
///
/// The list is shown in a passive panel, so the field keeps the keyboard and passes on the arrows,
/// Return and Escape. One row at most is highlighted, by the keyboard or the pointer, and the field
/// shows that row's address until the highlight leaves it.
@MainActor
final class AddressSuggestions {
    /// What the suggestions are ranked from, read each time the typed text changes.
    struct Sources {
        var openTabs: [Suggestions.TabCandidate] = []
        var bookmarks: [Suggestions.BookmarkCandidate] = []
        var history: [BrowsingHistory.Visit] = []
        var searchTemplate: String?
    }

    var sources: () -> Sources = { Sources() }
    var icons: PageIcons?
    /// A row was chosen with Return or the pointer. The panel has closed by then.
    var onActivate: (Suggestion) -> Void = { _ in }
    /// The panel opened or closed, or the highlight moved.
    var onChange: () -> Void = {}

    let list = ListPanel(label: "Suggestions", highlight: .accent, density: .suggestion)
    let panel: PopoverPanel
    /// The rows shown, from top to bottom. Empty while the panel is closed.
    private(set) var rows: [Suggestion] = []
    private var tabAddresses: [TabID: URL] = [:]

    init() {
        panel = PopoverPanel(content: list, mode: .passive)
        panel.automationIdentifier = "address-suggestions-panel"
        list.setAccessibilityIdentifier("address-suggestions")
        list.onHighlight = { [weak self] _ in
            guard let self else { return }
            NSAccessibility.post(element: list, notification: .selectedChildrenChanged)
            onChange()
        }
        list.onActivate = { [weak self] id in
            guard let self, let index = id.base as? Int, rows.indices.contains(index) else { return }
            let chosen = rows[index]
            close()
            onActivate(chosen)
        }
        // The panel also closes itself: a press elsewhere, or its window moving or losing the keyboard.
        panel.onDismiss = { [weak self] in self?.clear() }
    }

    var isOpen: Bool { panel.isShown }

    var highlighted: Suggestion? {
        guard let index = list.highlightedID?.base as? Int, rows.indices.contains(index) else { return nil }
        return rows[index]
    }

    /// The address of the highlighted row, which the field shows in place of the typed text. A search
    /// row has none: the typed text is what it searches for.
    var preview: String? {
        guard let highlighted, highlighted.kind != .search else { return nil }
        switch highlighted.target {
        case .url(let url): return url.absoluteString
        case .tab(let id): return tabAddresses[id]?.absoluteString
        }
    }

    /// Rank suggestions for what the user typed and show them under `anchor`, at its width. Text that
    /// is empty or matches nothing closes the panel.
    func update(for typed: String, under anchor: NSView) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, anchor.window != nil else { return close() }
        let sources = sources()
        let ranked = Suggestions.rank(
            text,
            destination: AddressInput.resolve(text, searchTemplate: sources.searchTemplate),
            openTabs: sources.openTabs,
            bookmarks: sources.bookmarks,
            history: sources.history
        )
        guard !ranked.isEmpty else { return close() }
        list.highlightedID = nil
        rows = ranked
        tabAddresses = Dictionary(sources.openTabs.map { ($0.id, $0.url) }) { first, _ in first }
        list.items = ranked.enumerated().map { index, suggestion in
            .row(
                ListRow(
                    id: index,
                    title: suggestion.title,
                    leading: leading(for: suggestion),
                    detail: suggestion.detail,
                    trailing: suggestion.kind.label,
                    identifier: "suggestion-\(index + 1)"
                )
            )
        }
        // The kit names a row by its texts together; the kind is also given as its help.
        for (element, suggestion) in zip(list.accessibilityChildren() ?? [], ranked) {
            (element as? NSView)?.setAccessibilityHelp(suggestion.kind.name)
        }
        let wasOpen = isOpen
        panel.show(relativeTo: anchor, gap: Space.x8, width: anchor.bounds.width)
        if isOpen != wasOpen { onChange() }
    }

    private func leading(for suggestion: Suggestion) -> Leading {
        if suggestion.kind == .search { return .icon(.search) }
        let url: URL? =
            switch suggestion.target {
            case .url(let url): url
            case .tab(let id): tabAddresses[id]
            }
        if let url, let image = icons?[url] { return .image(image) }
        return .letter(suggestion.title, url.map(BookmarkLook.hue) ?? TabStripView.hue(for: suggestion.title))
    }

    func close() {
        // Dismissing calls `clear()`.
        panel.dismiss()
    }

    private func clear() {
        rows = []
        tabAddresses = [:]
        list.highlightedID = nil
        list.items = []
        onChange()
    }

    /// Handle a key command the field received. Returns false to leave the command to the field.
    func handle(_ command: Selector) -> Bool {
        guard isOpen else { return false }
        switch command {
        case #selector(NSResponder.moveDown(_:)): moveHighlight(by: 1)
        case #selector(NSResponder.moveUp(_:)): moveHighlight(by: -1)
        case #selector(NSResponder.insertNewline(_:)): return list.activateHighlighted()
        case #selector(NSResponder.cancelOperation(_:)): close()
        default: return false
        }
        return true
    }

    /// Step the highlight through the rows and, past either end, through no row at all, where the
    /// field shows the typed text again.
    private func moveHighlight(by step: Int) {
        let current = list.highlightedID?.base as? Int
        let next = current.map { $0 + step } ?? (step > 0 ? 0 : rows.count - 1)
        list.highlightedID = rows.indices.contains(next) ? AnyHashable(next) : nil
    }
}

extension Suggestion.Kind {
    /// The kind as read by assistive technology.
    fileprivate var name: String {
        switch self {
        case .openTab: "Open tab"
        case .bookmark: "Bookmark"
        case .history: "History"
        case .typedAddress: "Address"
        case .search: "Search"
        }
    }

    /// The kind as shown at the end of a row. The typed address needs none: the row repeats it.
    fileprivate var label: String? { self == .typedAddress ? nil : name }
}

extension BrowserWindow {
    /// Feed the address field from the tabs of `windows`, bookmarks and history,
    /// and open the one the user chooses.
    func connectSuggestions(among windows: @escaping @MainActor () -> [BrowserWindow], profile: UserProfile) {
        address.suggestions.icons = icons
        address.suggestions.sources = { [weak self] in
            guard let self else { return AddressSuggestions.Sources() }
            // This window's tabs come first, each window's in strip order.
            let tabs = ([self] + windows().filter { $0 !== self }).flatMap { window in
                window.strip.tabs.compactMap { window.tabs[$0.id] }
            }
            return AddressSuggestions.Sources(
                openTabs: tabs.compactMap { tab in
                    guard tab !== self.selectedTab, let url = tab.current, tab.page != .start else {
                        return nil
                    }
                    return Suggestions.TabCandidate(id: tab.id, title: tab.title, url: url)
                },
                bookmarks: Self.links(in: profile.bookmarks.value),
                history: profile.history.value.visits.filter { $0.url != self.selectedTab?.current },
                searchTemplate: profile.settings.value.searchTemplate
            )
        }
        address.suggestions.onActivate = { [weak self] suggestion in
            self?.open(suggestion, among: windows())
        }
        address.onRevert = { [weak self] in self?.selectedTab?.revertAddress() }
    }

    /// An open tab is selected where it is and this window's tab keeps its page; anything else opens
    /// in this window's tab.
    private func open(_ suggestion: Suggestion, among windows: [BrowserWindow]) {
        guard let current = selectedTab else { return }
        switch suggestion.target {
        case .url(let url): current.open(url)
        case .tab(let id):
            guard let owner = ([self] + windows).first(where: { $0.tabs[id] != nil }),
                let tab = owner.tabs[id]
            else { return }
            current.revertAddress()
            owner.select(tab)
            if owner !== self { owner.window?.makeKeyAndOrderFront(nil) }
        }
    }

    /// Every bookmarked link: the bar's before the other folder's, each folder in display order.
    private static func links(in tree: BookmarkTree) -> [Suggestions.BookmarkCandidate] {
        func links(below folder: BookmarkID) -> [Suggestions.BookmarkCandidate] {
            tree.children(of: folder).flatMap { node in
                node.url.map { [Suggestions.BookmarkCandidate(title: node.title, url: $0)] }
                    ?? links(below: node.id)
            }
        }
        return links(below: tree.bar) + links(below: tree.other)
    }
}
