import AppKit
import Interface
import Profile

/// The lists that open from the bar: a folder's content, or the items that did not fit. A folder
/// inside a list opens beside its row, in a list of its own.
///
/// Automation finds them as it finds the kit's menus. A list opened from the bar button or the row
/// named `X` is the panel `X.menu` holding the list `X.menu.list`, so every open list has names of
/// its own. A bookmark's row is named by its place, as in the panel's tree, and the list's own rows
/// are `X.open-all` and, for an empty folder, `X.empty`.
@MainActor
final class BookmarkFolderMenu {
    /// What the first list holds.
    enum Source: Equatable {
        case folder(BookmarkID)
        /// The bar's items that did not fit.
        case items([BookmarkID])
    }

    /// One open list. It answers the right click on its rows.
    @MainActor
    final class Level {
        /// The folder listed; nil for the bar's overflow.
        let folder: BookmarkID?
        let list: ListPanel
        let panel: PopoverPanel
        fileprivate var menuForRow: (BookmarkID) -> NSMenu? = { _ in nil }

        fileprivate init(folder: BookmarkID?, list: ListPanel) {
            self.folder = folder
            self.list = list
            panel = PopoverPanel(content: list, mode: .passive)
            list.onContextMenu = { [weak self] id, event in
                guard let self, let id = id?.base as? BookmarkID, let menu = menuForRow(id) else { return }
                KitMenu.popUpContextMenu(menu, named: .bookmark, with: event, for: self.list)
            }
        }

        /// The bookmark of the row under a point in the list's coordinates.
        func bookmark(at point: NSPoint) -> BookmarkID? {
            list.rows.lazy.compactMap { $0.id.base as? BookmarkID }.first {
                self.list.frame(ofRow: $0)?.contains(point) == true
            }
        }
    }

    static let width: CGFloat = 248
    private static let openAllRow = "open-all"
    private static let emptyRow = "empty"
    /// Space between the bar and a list under it, and between a list and the one opened from it.
    static let gap = Space.x2
    /// A list over a bar at the bottom keeps the kit's larger distance.
    private static let gapAbove = Space.x6

    var onOpen: (URL, _ inNewTab: Bool) -> Void = { _, _ in }
    /// Called after the first list opens, changes or closes.
    var onChange: () -> Void = {}
    var menuForRow: (BookmarkID) -> NSMenu? = { _ in nil }
    /// Called with the folder whose "Open all in a tab group" row was chosen.
    var onOpenAll: (BookmarkID) -> Void = { _ in }

    private let store: Store<BookmarkTree>
    private(set) var source: Source?
    private(set) var levels: [Level] = []
    private var alignsToBottom = false
    private var keyMonitor: Any?
    private var movingByKey = false

    private let icons: PageIcons

    init(bookmarks store: Store<BookmarkTree>, icons: PageIcons = PageIcons()) {
        self.store = store
        self.icons = icons
    }

    var isOpen: Bool { !levels.isEmpty }

    /// Opens the first list beside `rect` of `anchor`, replacing any open one.
    func open(
        _ source: Source,
        relativeTo anchor: NSView,
        rect: NSRect? = nil,
        edge: PopoverEdge,
        alignment: PopoverAlignment = .start
    ) {
        close()
        let tree = store.value
        let name = anchor.automationIdentifier ?? "bookmarks"
        let level: Level
        switch source {
        case .folder(let id):
            guard let folder = tree.node(id), folder.isFolder else { return }
            level = makeLevel(folder: folder, tree: tree, name: name)
        case .items(let ids):
            let rows = rows(for: ids.compactMap(tree.node), in: tree)
            let list = ListPanel(rows, label: "More bookmarks", highlight: .hover, semantics: .menu)
            level = makeLevel(folder: nil, list: list, name: name)
        }
        self.source = source
        alignsToBottom = edge == .above
        levels = [level]
        level.panel.show(
            relativeTo: anchor,
            rect: rect,
            edge: edge,
            alignment: alignment,
            gap: edge == .above ? Self.gapAbove : Self.gap + SeparatorStyle.thickness,
            width: Self.width
        )
        guard level.panel.isShown else {
            levels = []
            self.source = nil
            return
        }
        // The passive lists leave keyboard focus in the window they opened from.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let host = levels.first?.panel.window.parent, event.window === host,
                KitMenu.shown == nil, event.modifierFlags.isDisjoint(with: [.command, .control]),
                let list = levels.last?.list, let key = MenuKey(event)
            else { return event }
            movingByKey = true
            defer { movingByKey = false }
            switch key {
            case .up, .down:
                list.moveHighlight(by: key == .down ? 1 : -1)
            case .right:
                if let id = list.highlightedID?.base as? BookmarkID, store.value.node(id)?.isFolder == true {
                    list.activateHighlighted()
                }
            case .choose: list.activateHighlighted()
            case .left, .escape:
                if levels.count > 1 { closeLevels(from: levels.count - 1) } else if key == .escape { close() }
            case .text: return event
            }
            return nil
        }
        onChange()
    }

    func close() { closeLevels(from: 0) }

    // MARK: Lists

    private func rows(for bookmarks: [Bookmark], in tree: BookmarkTree) -> [ListItem] {
        bookmarks.map { bookmark in
            .row(
                ListRow(
                    id: bookmark.id,
                    title: BookmarkLook.title(of: bookmark),
                    leading: BookmarkLook.leading(of: bookmark, image: bookmark.url.flatMap { icons[$0] }),
                    showsDisclosure: bookmark.isFolder,
                    help: bookmark.url?.absoluteString,
                    identifier: BookmarkLook.place(of: bookmark.id, in: tree)
                )
            )
        }
    }

    /// The list of a folder, opened from the button or row named `name`.
    private func makeLevel(folder: Bookmark, tree: BookmarkTree, name: String) -> Level {
        let children = tree.children(of: folder.id)
        var rows = rows(for: children, in: tree)
        if rows.isEmpty {
            rows.append(
                .row(
                    ListRow(
                        id: Self.emptyRow,
                        title: "Empty",
                        isEnabled: false,
                        identifier: "\(name).\(Self.emptyRow)"
                    )
                )
            )
        }
        rows.append(.separator)
        // The group takes the folder's own links, so a folder without one has nothing to open.
        rows.append(
            .row(
                ListRow(
                    id: Self.openAllRow,
                    title: "Open all in a tab group",
                    isEnabled: children.contains { $0.url != nil },
                    identifier: "\(name).\(Self.openAllRow)"
                )
            )
        )
        let list = ListPanel(
            rows,
            label: BookmarkLook.title(of: folder),
            highlight: .hover,
            semantics: .menu
        )
        return makeLevel(folder: folder.id, list: list, name: name)
    }

    private func makeLevel(folder: BookmarkID?, list: ListPanel, name: String) -> Level {
        let level = Level(folder: folder, list: list)
        level.panel.automationIdentifier = "\(name).menu"
        list.automationIdentifier = "\(name).menu.list"
        level.menuForRow = { [weak self] id in self?.menuForRow(id) }
        list.onHighlight = { [weak self, weak level] id in
            guard let self, !movingByKey, let level, let id = id?.base as? BookmarkID else { return }
            // The pointer on a folder opens it; on a link it closes the folder that was open.
            if store.value.node(id)?.isFolder == true {
                openFolder(id, from: level)
            } else if let index = levels.firstIndex(where: { $0 === level }) {
                closeLevels(from: index + 1)
            }
        }
        list.onActivate = { [weak self, weak level] id in
            guard let self, let level else { return }
            if id.base as? String == Self.openAllRow, let folder = level.folder {
                close()
                onOpenAll(folder)
                return
            }
            guard let id = id.base as? BookmarkID, let bookmark = store.value.node(id) else { return }
            if let url = bookmark.url {
                let inNewTab = BookmarkLook.opensNewTab(NSApp.currentEvent)
                close()
                onOpen(url, inNewTab)
            } else {
                openFolder(id, from: level)
            }
        }
        level.panel.onDismiss = { [weak self, weak level] in
            guard let self, let index = levels.firstIndex(where: { $0 === level }) else { return }
            closeLevels(from: index)
        }
        return level
    }

    /// Show a folder's list beside its row, closing any other list opened from the same one.
    private func openFolder(_ id: BookmarkID, from parent: Level) {
        guard let index = levels.firstIndex(where: { $0 === parent }) else { return }
        if levels.indices.contains(index + 1), levels[index + 1].folder == id { return }
        closeLevels(from: index + 1)
        let tree = store.value
        guard let folder = tree.node(id), folder.isFolder, let row = parent.list.frame(ofRow: id) else {
            return
        }
        // The list is named after the row it opens from, which is named by the folder's place.
        let name = BookmarkLook.place(of: id, in: tree) ?? "bookmarks"
        let level = makeLevel(folder: folder, tree: tree, name: name)
        levels.append(level)
        // The new list starts at the edge of the parent's surface, level with the row.
        let inset = ListPanelStyle.inset
        let rect = NSRect(
            x: 0,
            y: row.minY - inset,
            width: parent.list.bounds.width,
            height: row.height + 2 * inset
        )
        level.panel.show(
            relativeTo: parent.list,
            rect: rect,
            edge: .trailing,
            alignment: alignsToBottom ? .end : .start,
            gap: Self.gap,
            width: Self.width
        )
        if !level.panel.isShown {
            levels.removeLast()
        } else if movingByKey {
            level.list.moveHighlight(by: 1)
        }
    }

    private func closeLevels(from index: Int) {
        guard index < levels.count else { return }
        let closing = levels[index...]
        levels.removeSubrange(index...)
        for level in closing.reversed() {
            level.panel.onDismiss = nil
            level.panel.dismiss()
        }
        if index == 0 {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            source = nil
            onChange()
        }
    }
}
