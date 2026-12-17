import AppKit
import Interface
import Profile
import Workspace

// MARK: - Corner grids

/// The start page's corner motif: two fading dot grids. Each is 13 by 13 dots in a 320 point box and
/// fades with the distance from the corner it fans out from; dots too faint to see are left out. The
/// top-right grid is the bottom-left one turned half a turn about the centre of its box.
enum DotGrid {
    enum Corner: CaseIterable, Sendable {
        case topRight, bottomLeft
    }

    struct Dot: Equatable, Sendable {
        /// The centre in the grid's box, with y growing downwards.
        let center: CGPoint
        let opacity: Double
    }

    static let side: CGFloat = 320
    static let count = 13
    static let spacing: CGFloat = 22
    /// Distance from the box's edges to the outermost dots.
    static let inset: CGFloat = 20
    static let radius: CGFloat = 1.4
    /// The distance from the corner at which a dot has faded out completely.
    static let reach: CGFloat = 300
    /// Dots at or below this opacity are not drawn.
    static let cutoff = 0.06

    static let topRight = dots(fanningFrom: .topRight)
    static let bottomLeft = dots(fanningFrom: .bottomLeft)

    static func dots(of corner: Corner) -> [Dot] {
        corner == .topRight ? topRight : bottomLeft
    }

    /// The dots of the grid that fans out from `corner`, in its box. Opacity keeps two decimals.
    static func dots(fanningFrom corner: Corner) -> [Dot] {
        var dots: [Dot] = []
        for row in 0..<count {
            for column in 0..<count {
                // The bottom-left grid, measured from the top-left of its box.
                let x = inset + CGFloat(column) * spacing
                let y = side - inset - CGFloat(row) * spacing
                let opacity = 1 - Double(hypot(x, side - y) / reach)
                guard opacity > cutoff else { continue }
                let center = corner == .bottomLeft ? CGPoint(x: x, y: y) : CGPoint(x: side - x, y: side - y)
                dots.append(Dot(center: center, opacity: (opacity * 100).rounded() / 100))
            }
        }
        return dots
    }
}

// MARK: - Layout

/// Where the start page puts its parts, as a pure function of the page size and what it holds. The
/// measures are the design's; y grows downwards from the top of the page.
enum StartPageLayout {
    /// The widest the column gets, its side padding included.
    static let maximumColumnWidth: CGFloat = 608
    static let sidePadding = Space.x24
    static let top: CGFloat = 150
    /// Space between the column's parts.
    static let gap: CGFloat = 32
    static let searchHeight: CGFloat = 48
    static let favoriteColumns = 8
    static let favoriteGap = Space.x8
    static let chipGap = Space.x8
    /// The page never lays out shorter than this; a shorter window scrolls.
    static let minimumHeight: CGFloat = 560
    static let customizeRight = Space.x20
    static let customizeBottom = Space.x16
    /// The narrowest page that shows the corner grids: below it the top-right grid comes within
    /// `motifClearance` of the search field.
    static let minimumMotifWidth: CGFloat = 1080
    /// How far every dot of a shown grid stays from the column and the Customize button.
    static let motifClearance = Space.x24

    /// What the page holds, with the sizes that depend on text measured by the views.
    struct Content {
        var favorites = 0
        var chipWidths: [CGFloat] = []
        /// The height of the empty state at a width. It is shown while there are no favorites.
        var emptyHeight: (CGFloat) -> CGFloat = { _ in 0 }
        var customizeWidth: CGFloat = 0
    }

    /// Where the two grid boxes go.
    struct Motif: Equatable {
        var topRight: CGRect
        var bottomLeft: CGRect

        func box(_ corner: DotGrid.Corner) -> CGRect {
            corner == .topRight ? topRight : bottomLeft
        }

        /// Every dot of both grids in page coordinates.
        var dots: [CGPoint] {
            DotGrid.Corner.allCases.flatMap { corner in
                let box = box(corner)
                return DotGrid.dots(of: corner).map {
                    CGPoint(x: box.minX + $0.center.x, y: box.minY + $0.center.y)
                }
            }
        }

        /// Whether every dot, with its radius, stays at least `clearance` away from each rectangle.
        func keepsClear(of rectangles: [CGRect], by clearance: CGFloat) -> Bool {
            dots.allSatisfy { dot in
                rectangles.allSatisfy {
                    StartPageLayout.distance(from: dot, to: $0) >= clearance + DotGrid.radius
                }
            }
        }
    }

    struct Frames: Equatable {
        /// The scrolled document: the page's size, or taller when the content needs more room.
        var document: CGSize
        /// The column's parts, from the top of the search field to the bottom of the last part.
        var column: CGRect
        var search: CGRect
        var favorites: [CGRect]
        var empty: CGRect?
        var chips: [CGRect]
        var customize: CGRect
        /// The grid boxes, or nil when the page is too narrow or a grid would come too close.
        var motif: Motif?
    }

    static func frames(size: CGSize, content: Content) -> Frames {
        let outer = min(maximumColumnWidth, size.width)
        let x = ((size.width - outer) / 2).rounded() + sidePadding
        let width = max(0, outer - 2 * sidePadding)
        let search = CGRect(x: x, y: top, width: width, height: searchHeight)
        var bottom = search.maxY + gap
        var favorites: [CGRect] = []
        var empty: CGRect?
        if content.favorites > 0 {
            let gaps = CGFloat(favoriteColumns - 1) * favoriteGap
            let cell = ((width - gaps) / CGFloat(favoriteColumns)).rounded(.down)
            let shown = min(content.favorites, favoriteColumns)
            let used = CGFloat(shown) * cell + CGFloat(shown - 1) * favoriteGap
            // Fewer than a full row sit in the middle, like everything else in the column.
            var left = x + ((width - used) / 2).rounded()
            for _ in 0..<shown {
                favorites.append(CGRect(x: left, y: bottom, width: cell, height: StartPageStyle.tileHeight))
                left += cell + favoriteGap
            }
            bottom += StartPageStyle.tileHeight
        } else {
            let block = CGRect(x: x, y: bottom, width: width, height: content.emptyHeight(width))
            empty = block
            bottom = block.maxY
        }
        let chips = chipFrames(widths: content.chipWidths, x: x, width: width, top: bottom + gap)
        if let last = chips.last { bottom = last.maxY }
        let column = CGRect(x: x, y: top, width: width, height: bottom - top)
        let height = max(
            size.height,
            minimumHeight,
            bottom + gap + StartPageStyle.customizeHeight + customizeBottom
        )
        let customize = CGRect(
            x: size.width - customizeRight - content.customizeWidth,
            y: height - customizeBottom - StartPageStyle.customizeHeight,
            width: content.customizeWidth,
            height: StartPageStyle.customizeHeight
        )
        let motif = Motif(
            topRight: CGRect(x: size.width - DotGrid.side, y: 0, width: DotGrid.side, height: DotGrid.side),
            bottomLeft: CGRect(x: 0, y: height - DotGrid.side, width: DotGrid.side, height: DotGrid.side)
        )
        let showsMotif =
            size.width >= minimumMotifWidth && motif.keepsClear(of: [column, customize], by: motifClearance)
        return Frames(
            document: CGSize(width: size.width, height: height),
            column: column,
            search: search,
            favorites: favorites,
            empty: empty,
            chips: chips,
            customize: customize,
            motif: showsMotif ? motif : nil
        )
    }

    /// Chips in as many lines as the width needs, each line centred, starting at `top`.
    static func chipFrames(widths: [CGFloat], x: CGFloat, width: CGFloat, top: CGFloat) -> [CGRect] {
        var lines: [[CGFloat]] = []
        var used: CGFloat = 0
        for chip in widths {
            if let line = lines.last, !line.isEmpty, used + chipGap + chip <= width {
                lines[lines.count - 1].append(chip)
                used += chipGap + chip
            } else {
                lines.append([chip])
                used = chip
            }
        }
        var frames: [CGRect] = []
        var y = top
        for line in lines {
            let total = line.reduce(0, +) + CGFloat(line.count - 1) * chipGap
            var left = x + ((width - total) / 2).rounded()
            for chip in line {
                frames.append(CGRect(x: left, y: y, width: chip, height: StartPageStyle.chipHeight))
                left += chip + chipGap
            }
            y += StartPageStyle.chipHeight + chipGap
        }
        return frames
    }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

// MARK: - Style

/// The start page's measures and colours, from the design. Each control resolves its look here from
/// its state and the theme, so a test reads the values the views apply.
enum StartPageStyle {
    static let searchRadius: CGFloat = 14
    static let searchPadding = Space.x16
    static let searchGap = Space.x12
    static let searchIconSide: CGFloat = 18
    static let searchTextSize: CGFloat = 15
    static let placeholder = "Search or enter address"
    static let keycap = "⌘L"
    static let keycapRadius = Radius.mini
    static let keycapPaddingX = Space.x6
    static let keycapPaddingY = Space.x2

    static let tilePadding = Space.x8
    static let tileGap = Space.x8
    static let tileRadius = Radius.card
    static let tileText = TextStyle.caption
    static let letterSide: CGFloat = 44
    static let letterRadius: CGFloat = 13
    static let letterSize: CGFloat = 18
    /// Padding, the letter, the gap and one line of title.
    static var tileHeight: CGFloat { 2 * tilePadding + letterSide + tileGap + ceil(tileText.lineHeight) }

    static let chipHeight = Height.segment
    static let chipPadding = Space.x10
    /// Space between a group's name and its count.
    static let chipGap = Space.x8
    static let chipRadius = Radius.control

    static let messageWidth: CGFloat = 340
    static let messageGap = Space.x12

    static let customizeHeight = Height.row
    static let customizePadding = Space.x10
    static let customizeGap = Space.x6
    static let customizeIconSide: CGFloat = 14
    static let customizeRadius = Radius.tab

    /// The look of a control with a fill, an ink and the focus glow.
    struct Appearance: Equatable {
        let fill: RGBA
        let ink: RGBA
        let glow: RGBA?
    }

    struct SearchAppearance: Equatable {
        let fill: RGBA
        let ring: RGBA
        let ink: RGBA
        let glow: RGBA?
    }

    static func page(_ theme: Theme) -> RGBA { theme.palette.page }
    static func dots(_ theme: Theme) -> RGBA { theme.palette.text3 }
    static func message(_ theme: Theme) -> RGBA { theme.palette.text2 }

    private static func glow(_ interaction: InteractionOverride, _ theme: Theme) -> RGBA? {
        interaction.contains(.focused) ? theme.palette.glow : nil
    }

    /// A fill that appears under the pointer, over `rest` otherwise.
    private static func fill(_ interaction: InteractionOverride, rest: RGBA, _ theme: Theme) -> RGBA {
        let palette = theme.palette
        if interaction.contains(.pressed) {
            return palette.hover.mixed(with: palette.text, amount: ButtonStyle.hoverShift)
        }
        return interaction.contains(.hovered) ? palette.hover : rest
    }

    private static func isActive(_ interaction: InteractionOverride) -> Bool {
        !interaction.isDisjoint(with: [.hovered, .pressed])
    }

    /// The field that hands the keyboard to the address field: the tile fill inside a border ring.
    static func search(_ interaction: InteractionOverride, _ theme: Theme) -> SearchAppearance {
        let palette = theme.palette
        return SearchAppearance(
            fill: fill(interaction, rest: palette.tile, theme),
            ring: palette.border,
            ink: palette.text3,
            glow: glow(interaction, theme)
        )
    }

    /// A favorite: bare at rest, its title in the secondary text colour.
    static func favorite(_ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let palette = theme.palette
        return Appearance(
            fill: fill(interaction, rest: .clear, theme),
            ink: isActive(interaction) ? palette.text : palette.text2,
            glow: glow(interaction, theme)
        )
    }

    /// A favorite's letter: the host's hue with a white letter, as letter tiles are everywhere.
    static func letter(_ hue: Hue, _ theme: Theme) -> LetterTileAppearance {
        LetterTileStyle.resolve(hue, theme)
    }

    /// A tab group: the hue's tint behind its ink, as the strip draws the group's chip.
    static func chip(_ hue: Hue, _ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let pill = PillStyle.resolve(PillState(hue: hue, interaction: interaction), theme)
        return Appearance(fill: pill.fill, ink: pill.ink, glow: glow(interaction, theme))
    }

    /// The quiet Customize button in the corner.
    static func customize(_ interaction: InteractionOverride, _ theme: Theme) -> Appearance {
        let palette = theme.palette
        return Appearance(
            fill: fill(interaction, rest: .clear, theme),
            ink: isActive(interaction) ? palette.text2 : palette.text3,
            glow: glow(interaction, theme)
        )
    }
}

/// One tab group of the window, as the start page offers it.
struct StartPageGroup: Equatable {
    let id: GroupID
    let name: String
    let color: GroupColor
    let count: Int
    let firstTab: TabID?

    /// A group without a name is called after its colour, as the strip's menus call it.
    var title: String { name.isEmpty ? "\(color.rawValue.capitalized) Group" : name }

    /// The strip's groups in strip order.
    static func all(in strip: TabStrip) -> [StartPageGroup] {
        strip.runs.compactMap { run in
            guard case .group(let group, let members) = run else { return nil }
            return StartPageGroup(
                id: group.id,
                name: group.name,
                color: group.color,
                count: members.count,
                firstTab: members.first
            )
        }
    }
}

// MARK: - Page

/// The page a new tab shows: a field that hands the keyboard to the address field, the pinned
/// favorites, the window's tab groups and a way to the settings, over two fading dot grids in the
/// corners. It reads the profile and the strip through the window that shows it.
@MainActor
final class StartPage: NSView {
    static let maximumFavorites = StartPageLayout.favoriteColumns

    private weak var host: BrowserWindow?
    private var favoritesObservation: Profile.Observation?
    private let scroll = NSScrollView()
    private let document = Document()
    private let grids = [DotGridView(.topRight), DotGridView(.bottomLeft)]
    let search = StartSearchField()
    let favoritesRow = StartRow(label: "Favorites")
    let empty = StartEmptyState()
    let groupsRow = StartRow(label: "Tab Groups")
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
    func showGroup(_ id: GroupID) {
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

// MARK: - Parts

/// A row of the page's buttons that assistive technology meets as one named group.
@MainActor
final class StartRow: NSView {
    let label: String
    var items: [NSView] = [] {
        didSet {
            for item in oldValue where !items.contains(item) { item.removeFromSuperview() }
            for item in items where item.superview !== self { addSubview(item) }
        }
    }

    init(label: String) {
        self.label = label
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { label }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { items }
}

/// One corner's dot grid. It is decoration only: it takes no pointer events and is hidden from
/// assistive technology.
@MainActor
final class DotGridView: NSView {
    let corner: DotGrid.Corner

    init(_ corner: DotGrid.Corner) {
        self.corner = corner
        super.init(frame: NSRect(x: 0, y: 0, width: DotGrid.side, height: DotGrid.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let ink = StartPageStyle.dots(interfaceTheme)
        let radius = DotGrid.radius
        for dot in DotGrid.dots(of: corner) {
            let rect = CGRect(
                x: dot.center.x - radius,
                y: dot.center.y - radius,
                width: 2 * radius,
                height: 2 * radius
            )
            guard rect.intersects(dirtyRect) else { continue }
            context.setFillColor(ink.withAlpha(ink.alpha * dot.opacity).cgColor)
            context.fillEllipse(in: rect)
        }
    }
}

/// A control of the start page. Its labels and marks take no pointer events, so a press anywhere
/// on it reaches it.
@MainActor
class StartControl: KitControl {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    /// Place a label so its text starts at `x` and is centred on `height`, at most `width` wide.
    func place(_ label: Label, x: CGFloat, width: CGFloat, height: CGFloat) {
        let size = label.fittingSize
        let used = min(label.textWidth, max(0, width))
        label.frame = NSRect(
            x: x - Label.inset,
            y: ((height - size.height) / 2).rounded(),
            width: used + 2 * Label.inset,
            height: size.height
        )
    }
}

/// Looks like a search field, and hands the keyboard to the window's address field when pressed.
@MainActor
final class StartSearchField: StartControl {
    private let icon = IconView(.search, side: StartPageStyle.searchIconSide)
    private let placeholder = Label(StartPageStyle.placeholder)
    private let keycap = Keycap(StartPageStyle.keycap)

    init() {
        super.init(frame: .zero)
        placeholder.fontOverride = .systemFont(ofSize: StartPageStyle.searchTextSize)
        placeholder.setAccessibilityElement(false)
        for part in [icon, placeholder, keycap] as [NSView] { addSubview(part) }
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        let side = style.searchIconSide
        icon.frame = NSRect(
            x: style.searchPadding,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        let cap = keycap.intrinsicContentSize
        keycap.frame = NSRect(
            x: bounds.width - style.searchPadding - cap.width,
            y: ((bounds.height - cap.height) / 2).rounded(),
            width: cap.width,
            height: cap.height
        )
        let start = icon.frame.maxX + style.searchGap
        place(
            placeholder,
            x: start,
            width: keycap.frame.minX - style.searchGap - start,
            height: bounds.height
        )
    }

    override func refresh() { apply(StartPageStyle.search(interaction, interfaceTheme)) }

    func apply(_ appearance: StartPageStyle.SearchAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.searchRadius
        layer?.borderWidth = 1
        layer?.borderColor = appearance.ring.cgColor
        icon.ink = appearance.ink
        placeholder.ink = appearance.ink
        keycap.apply(ink: appearance.ink, ring: appearance.ring)
        setGlow(appearance.glow, cornerRadius: StartPageStyle.searchRadius)
    }

    override func accessibilityLabel() -> String? { StartPageStyle.placeholder }
    override func accessibilityHelp() -> String? { "Moves the keyboard to the address field (⌘L)" }

    /// The shortcut shown at the trailing end, in a thin ring.
    private final class Keycap: NSView {
        private let label: Label

        init(_ text: String) {
            label = Label(text, style: .caption)
            super.init(frame: .zero)
            wantsLayer = true
            label.setAccessibilityElement(false)
            addSubview(label)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            NSSize(
                width: label.textWidth + 2 * StartPageStyle.keycapPaddingX,
                height: label.fittingSize.height + 2 * StartPageStyle.keycapPaddingY
            )
        }

        override func layout() {
            super.layout()
            let size = label.fittingSize
            label.frame = NSRect(
                x: StartPageStyle.keycapPaddingX - Label.inset,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
        }

        func apply(ink: RGBA, ring: RGBA) {
            label.ink = ink
            layer?.cornerRadius = StartPageStyle.keycapRadius
            layer?.borderWidth = 1
            layer?.borderColor = ring.cgColor
        }
    }
}

/// A pinned page: its letter on the host's hue over its title. A press opens the page in the start
/// page's own tab; its menu takes it off the start page.
@MainActor
final class FavoriteTile: StartControl {
    let favorite: Favorite
    let title: String
    let hue: Hue
    var onRemove: () -> Void = {}
    private let square = NSView()
    private let picture = NSImageView()
    var icon: NSImage? {
        didSet {
            picture.image = icon
            picture.isHidden = icon == nil
            square.isHidden = icon != nil
        }
    }
    private let letter = Label()
    private let label = Label(style: StartPageStyle.tileText)

    init(_ favorite: Favorite) {
        self.favorite = favorite
        let host = favorite.url.host() ?? favorite.url.absoluteString
        title = favorite.title.isEmpty ? host : favorite.title
        hue = BookmarkLook.hue(for: favorite.url)
        super.init(frame: .zero)
        square.wantsLayer = true
        letter.fontOverride = .systemFont(ofSize: StartPageStyle.letterSize, weight: .bold)
        letter.text = title.first.map { String($0).uppercased() } ?? ""
        label.text = title
        for text in [letter, label] { text.setAccessibilityElement(false) }
        square.addSubview(letter)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityElement(false)
        addSubview(picture)
        addSubview(square)
        addSubview(label)
        help = "\(title)\n\(favorite.url.absoluteString)"
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        let side = style.letterSide
        square.frame = NSRect(
            x: ((bounds.width - side) / 2).rounded(),
            y: style.tilePadding,
            width: side,
            height: side
        )
        picture.frame = square.frame
        let size = letter.fittingSize
        letter.frame = NSRect(
            x: ((side - size.width) / 2).rounded(),
            y: ((side - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        let width = min(label.textWidth, bounds.width)
        label.frame = NSRect(
            x: ((bounds.width - width) / 2).rounded() - Label.inset,
            y: square.frame.maxY + style.tileGap,
            width: width + 2 * Label.inset,
            height: label.fittingSize.height
        )
    }

    override func refresh() {
        let theme = interfaceTheme
        apply(StartPageStyle.favorite(interaction, theme), letter: StartPageStyle.letter(hue, theme))
    }

    func apply(_ appearance: StartPageStyle.Appearance, letter mark: LetterTileAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.tileRadius
        label.ink = appearance.ink
        square.layer?.backgroundColor = mark.fill.cgColor
        square.layer?.cornerRadius = StartPageStyle.letterRadius
        letter.ink = mark.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.tileRadius)
    }

    /// What a right click on the tile offers.
    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let remove = menu.addItem(
            withTitle: "Remove from Favorites",
            action: #selector(removeFromMenu(_:)),
            keyEquivalent: ""
        )
        remove.target = self
        return menu
    }

    @objc private func removeFromMenu(_ sender: Any?) { onRemove() }

    /// A right click or a control-click, which the window hands here.
    override func rightMouseDown(with event: NSEvent) {
        KitMenu.popUpContextMenu(contextMenu(), named: .favorite, with: event, for: self)
    }

    override func accessibilityLabel() -> String? { title }
    override func accessibilityValue() -> Any? { favorite.url.absoluteString }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(name: "Remove from Favorites") { [weak self] in
                self?.onRemove()
                return true
            }
        ]
    }

    override func accessibilityPerformShowMenu() -> Bool {
        KitMenu.popUp(contextMenu(), named: .favorite, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }
}

/// A tab group of the window: its name in its colour, then how many tabs it holds.
@MainActor
final class GroupChip: StartControl {
    let group: StartPageGroup
    private let name = Label(style: .labelStrong)
    private let count = Label(style: .label)

    init(_ group: StartPageGroup) {
        self.group = group
        super.init(frame: .zero)
        name.text = group.title
        count.text = "\(group.count)"
        for text in [name, count] {
            text.setAccessibilityElement(false)
            addSubview(text)
        }
    }

    override var intrinsicContentSize: NSSize {
        let style = StartPageStyle.self
        return NSSize(
            width: ceil(2 * style.chipPadding + name.textWidth + style.chipGap + count.textWidth),
            height: style.chipHeight
        )
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        place(name, x: style.chipPadding, width: name.textWidth, height: bounds.height)
        let start = style.chipPadding + name.textWidth + style.chipGap
        place(count, x: start, width: bounds.width - start - style.chipPadding, height: bounds.height)
    }

    override func refresh() {
        apply(StartPageStyle.chip(ThemeBridge.hue(group.color), interaction, interfaceTheme))
    }

    func apply(_ appearance: StartPageStyle.Appearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.chipRadius
        name.ink = appearance.ink
        count.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.chipRadius)
    }

    override func accessibilityLabel() -> String? { group.title }
    override func accessibilityValue() -> Any? { group.count }
}

/// What the page shows instead of favorites on a fresh profile: how to pin one, and the import.
@MainActor
final class StartEmptyState: NSView {
    static let text = "Pages you pin will collect here. Pin the page you are on from the Bookmarks menu."

    let message = WrappedLabel(style: .body, alignment: .center)
    let importButton = Button("Import bookmarks", kind: .secondary)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        message.text = Self.text
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(importButton)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        message.ink = StartPageStyle.message(interfaceTheme)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func messageSize(width: CGFloat) -> NSSize {
        message.size(forWidth: min(StartPageStyle.messageWidth, width) + 2 * Label.inset)
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        messageSize(width: width).height + StartPageStyle.messageGap
            + importButton.intrinsicContentSize.height
    }

    override func layout() {
        super.layout()
        let size = messageSize(width: bounds.width)
        message.frame = NSRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: 0,
            width: size.width,
            height: size.height
        )
        let button = importButton.intrinsicContentSize
        importButton.frame = NSRect(
            x: ((bounds.width - button.width) / 2).rounded(),
            y: message.frame.maxY + StartPageStyle.messageGap,
            width: button.width,
            height: button.height
        )
    }

    // A group named by its sentence, holding the import button.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { Self.text }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [importButton] }
}

/// The quiet button in the bottom-right corner that opens the settings.
@MainActor
final class StartCustomizeButton: StartControl {
    static let title = "Customize"

    private let icon = IconView(.sliders, side: StartPageStyle.customizeIconSide)
    private let label = Label(StartCustomizeButton.title, style: .label)

    init() {
        super.init(frame: .zero)
        label.setAccessibilityElement(false)
        addSubview(icon)
        addSubview(label)
    }

    override var intrinsicContentSize: NSSize {
        let style = StartPageStyle.self
        return NSSize(
            width: ceil(
                2 * style.customizePadding + style.customizeIconSide + style.customizeGap + label.textWidth
            ),
            height: style.customizeHeight
        )
    }

    override func layout() {
        super.layout()
        let style = StartPageStyle.self
        let side = style.customizeIconSide
        icon.frame = NSRect(
            x: style.customizePadding,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        let start = icon.frame.maxX + style.customizeGap
        place(label, x: start, width: bounds.width - start - style.customizePadding, height: bounds.height)
    }

    override func refresh() { apply(StartPageStyle.customize(interaction, interfaceTheme)) }

    func apply(_ appearance: StartPageStyle.Appearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StartPageStyle.customizeRadius
        icon.ink = appearance.ink
        label.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: StartPageStyle.customizeRadius)
    }

    override func accessibilityLabel() -> String? { Self.title }
}

extension FavoriteTile: ContextMenuHost {}
