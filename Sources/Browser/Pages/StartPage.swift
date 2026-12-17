import AppKit
import Interface
import Profile
import Workspace

/// The page a new tab shows: a field that hands the keyboard to the address field, the pinned
/// favorites, the window's tab groups and a way to the settings, over two fading dot grids in the
/// corners. It reads the profile and the strip through the window that shows it.
@MainActor
final class StartPage: NSView {
    private static let maximumFavorites = StartPageLayout.favoriteColumns

    private weak var host: BrowserWindow?
    private var favoritesObservation: Profile.Observation?
    private let scroll = NSScrollView()
    private let document = Document()
    private let grids = [DotGridView(.topRight), DotGridView(.bottomLeft)]
    let search = StartSearchField()
    private let favoritesRow = StartRow(label: "Favorites")
    let empty = StartEmptyState()
    private let groupsRow = StartRow(label: "Tab Groups")
    let customize = StartCustomizeButton()
    private(set) var favorites: [Favorite] = []
    private(set) var groups: [StartPageGroup] = []
    private(set) var tiles: [FavoriteTile] = []
    private(set) var chips: [GroupChip] = []
    /// Where the last layout put everything.
    private(set) var frames: StartPageLayout.Frames?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("start-page")
        search.setAccessibilityIdentifier("start-search")
        favoritesRow.setAccessibilityIdentifier("favorites")
        empty.setAccessibilityIdentifier("start-empty")
        empty.importButton.setAccessibilityIdentifier("start-import")
        groupsRow.setAccessibilityIdentifier("start-groups")
        customize.setAccessibilityIdentifier("start-customize")

        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        // The page lists its parts itself; the scroll area is only a way to reach them.
        scroll.setAccessibilityElement(false)
        scroll.documentView = document
        addSubview(scroll)
        for grid in grids { document.addSubview(grid) }
        for part in [search, favoritesRow, empty, groupsRow, customize] as [NSView] {
            document.addSubview(part)
        }

        search.onPress = { [weak self] in self?.host?.openLocation(nil) }
        empty.importButton.onPress = { [weak self] in self?.host?.bookmarks.importBookmarks() }
        customize.onPress = { [weak self] in self?.host?.showSettings() }
        linkKeyLoop()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = StartPageStyle.page(interfaceTheme).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    // MARK: Window

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        connect(to: window?.windowController as? BrowserWindow)
    }

    /// Follow the favorites of the window's profile and the window's groups.
    private func connect(to host: BrowserWindow?) {
        guard host !== self.host || favoritesObservation == nil else { return }
        favoritesObservation?.cancel()
        favoritesObservation = nil
        self.host = host
        guard let host else { return }
        favoritesObservation = host.profile.favorites.observe { [weak self] _, favorites in
            self?.show(favorites.tiles(limit: Self.maximumFavorites))
        }
        show(host.profile.favorites.value.tiles(limit: Self.maximumFavorites))
        stripDidChange()
    }

    /// The tab whose page this is.
    private var tab: BrowserTab? {
        guard let host else { return nil }
        return host.tabs.values.first { host.content(of: $0) === self }
    }

    /// Show the window's tab groups as they are now. The window calls this after every change to
    /// its strip.
    func stripDidChange() {
        guard let host else { return }
        let groups = StartPageGroup.all(in: host.strip)
        guard groups != self.groups else { return }
        self.groups = groups
        for chip in chips { chip.removeFromSuperview() }
        chips = groups.enumerated().map { place, group in
            let chip = GroupChip(group)
            chip.setAccessibilityIdentifier("start-group-\(place + 1)")
            chip.onPress = { [weak self] in self?.showGroup(group.id) }
            return chip
        }
        groupsRow.items = chips
        linkKeyLoop()
        needsLayout = true
    }

    func refreshIcons() {
        for tile in tiles { tile.icon = host?.icons[tile.favorite.url] }
    }

    private func show(_ favorites: [Favorite]) {
        guard favorites != self.favorites else { return }
        self.favorites = favorites
        tiles = favorites.enumerated().map { place, favorite in
            let tile = FavoriteTile(favorite)
            tile.setAccessibilityIdentifier("favorite-\(place + 1)")
            tile.onPress = { [weak self] in self?.tab?.open(favorite.url) }
            tile.onRemove = { [weak self] in self?.host?.unpinFavorite(favorite.id) }
            return tile
        }
        favoritesRow.items = tiles
        refreshIcons()
        linkKeyLoop()
        needsLayout = true
    }

    // MARK: Keyboard

    /// Tab goes through the controls in reading order and round again, skipping the ones not shown.
    /// The page names the first as the view after it, so a window gives the page the keyboard by
    /// selecting the view that follows it. The controls take the keyboard as system buttons do,
    /// with full keyboard access.
    private func linkKeyLoop() {
        let loop: [NSView] = [search] + tiles + [empty.importButton] + chips + [customize]
        nextKeyView = search
        for (view, next) in zip(loop, loop.dropFirst() + [search]) {
            view.nextKeyView = next
        }
    }

    /// Expand a group and select its first tab.
    private func showGroup(_ id: GroupID) {
        guard let host,
            let first = StartPageGroup.all(in: host.strip).first(where: { $0.id == id })?.firstTab,
            let tab = host.tabs[first]
        else { return }
        host.select(tab)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let content = StartPageLayout.Content(
            favorites: tiles.count,
            chipWidths: chips.map { $0.intrinsicContentSize.width },
            emptyHeight: { [empty] in empty.height(forWidth: $0) },
            customizeWidth: customize.intrinsicContentSize.width
        )
        let frames = StartPageLayout.frames(size: bounds.size, content: content)
        self.frames = frames
        document.frame = NSRect(origin: .zero, size: frames.document)
        scroll.verticalScrollElasticity = frames.document.height > bounds.height ? .automatic : .none
        for grid in grids {
            grid.isHidden = frames.motif == nil
            grid.frame = frames.motif?.box(grid.corner) ?? .zero
        }
        search.frame = frames.search
        favoritesRow.isHidden = tiles.isEmpty
        place(tiles, at: frames.favorites, in: favoritesRow, column: frames.column)
        empty.isHidden = !tiles.isEmpty
        empty.frame = frames.empty ?? .zero
        groupsRow.isHidden = chips.isEmpty
        place(chips, at: frames.chips, in: groupsRow, column: frames.column)
        customize.frame = frames.customize
    }

    /// Give a row the column's width and the height of its items, and its items their frames.
    private func place(_ items: [NSView], at frames: [CGRect], in row: StartRow, column: CGRect) {
        guard let first = frames.first, let last = frames.last else {
            row.frame = .zero
            return
        }
        row.frame = CGRect(x: column.minX, y: first.minY, width: column.width, height: last.maxY - first.minY)
        for (item, frame) in zip(items, frames) {
            item.frame = frame.offsetBy(dx: -row.frame.minX, dy: -row.frame.minY)
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { InternalPage.start.title }
    override func isAccessibilityEnabled() -> Bool { true }

    /// The parts in reading order. The corner grids are decoration and are not listed.
    override func accessibilityChildren() -> [Any]? {
        let parts: [NSView?] = [
            search,
            tiles.isEmpty ? empty : favoritesRow,
            chips.isEmpty ? nil : groupsRow,
            customize,
        ]
        return parts.compactMap { $0 }
    }

    /// The scrolled content, with y growing downwards like the layout.
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }
}
