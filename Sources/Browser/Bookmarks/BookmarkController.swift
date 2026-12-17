import AppKit
import Interface
import Profile
import UniformTypeIdentifiers
import Web
import Workspace

/// One window's bookmark commands: the bar, the side panel, the star, the menus, the edit panel
/// and import. Every change goes to the stored tree, and the bar, the side panel, the star and
/// the menus follow the store.
@MainActor
final class BookmarkController: NSObject, NSMenuItemValidation {
    /// Why an import added nothing.
    enum ImportFailure: Error, Equatable {
        case tooLarge
        case unreadable
        case empty
    }

    typealias Answer = @MainActor (Bool) -> Void

    let store: Store<BookmarkTree>
    let bar: BookmarksBar
    /// The panel beside the page, which shows the same tree while the position is the side.
    let panel: BookmarksPanel
    private(set) weak var window: BrowserWindow?
    private var observation: Profile.Observation?
    /// The panel that edits a bookmark or names a new folder, while it is open.
    private(set) var editor: BookmarkEditor?
    /// The import that is reading its file.
    private(set) var importing: Task<Void, Never>?

    /// Asks the user for a bookmarks file. Tests supply their own.
    var chooseImportFile: (NSWindow, @escaping @MainActor (URL?) -> Void) -> Void = { window, done in
        let panel = NSOpenPanel()
        panel.title = "Import Bookmarks"
        panel.prompt = "Import"
        panel.message = "Choose a bookmarks file exported as HTML."
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { response in
            done(response == .OK ? panel.url : nil)
        }
    }

    /// Tells the user something that needs no decision.
    var showAlert: (_ title: String, _ detail: String, NSWindow) -> Void = { title, detail, window in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    /// Asks before a folder is deleted with what it holds.
    var confirmRemoval: (_ folder: String, _ count: Int, NSWindow, @escaping Answer) -> Void = {
        folder,
        count,
        window,
        done in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(folder)”?"
        alert.informativeText =
            count == 1
            ? "The folder holds one bookmark, which is deleted with it."
            : "The folder holds \(count) bookmarks, which are deleted with it."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            done(response == .alertFirstButtonReturn)
        }
    }

    /// The time written on new bookmarks and in the name of an import's folder.
    var now: () -> Date = { Date() }

    init(window: BrowserWindow, bookmarks store: Store<BookmarkTree>) {
        self.window = window
        self.store = store
        bar = BookmarksBar(bookmarks: store, icons: window.icons)
        panel = BookmarksPanel(bookmarks: store, icons: window.icons)
        super.init()
        bar.onOpen = { [weak self] url, inNewTab in self?.open(url, inNewTab: inNewTab) }
        bar.onImport = { [weak self] in self?.importBookmarks() }
        bar.onContextMenu = { [weak self] id, event in
            guard let self else { return }
            KitMenu.popUpContextMenu(menu(for: id), named: .bookmark, with: event, for: bar)
        }
        // Assistive technology waits for its answer, so the menu opens after the request has
        // returned, as a tab's does.
        bar.onShowMenu = { [weak self] id, point in
            Task { [weak self] in
                guard let self else { return }
                KitMenu.popUp(menu(for: id), named: .bookmark, at: point, in: bar)
            }
        }
        bar.menuForRow = { [weak self] id in self?.menu(for: id) }
        bar.onOpenAll = { [weak self] folder in self?.openAll(in: folder) }
        panel.onOpen = { [weak self] url, inNewTab in self?.open(url, inNewTab: inNewTab) }
        panel.onImport = { [weak self] in self?.importBookmarks() }
        panel.onNewFolder = { [weak self] target in self?.newFolder(in: target) }
        panel.onDelete = { [weak self] id in self?.delete(id) }
        panel.onContextMenu = { [weak self] id, event in
            guard let self else { return }
            KitMenu.popUpContextMenu(menu(for: id), named: .bookmark, with: event, for: panel)
        }
        panel.onShowMenu = { [weak self] id, point in
            Task { [weak self] in
                guard let self else { return }
                KitMenu.popUp(menu(for: id), named: .bookmark, at: point, in: panel)
            }
        }
        let star = window.address.star
        star.target = window
        star.action = #selector(BrowserWindow.bookmarkThisPage(_:))
        observation = store.observe { [weak self] _, _ in self?.refreshStar() }
        refreshStar()
        configureDrops(in: window)
    }

    /// Let go of the store and close every panel, when the window closes.
    func close() {
        observation?.cancel()
        observation = nil
        importing?.cancel()
        editor?.panel.dismiss()
        bar.close()
        panel.close()
    }

    // MARK: The page's bookmark

    /// The address of the selected tab when it shows a web page. The pages the shell draws itself
    /// have other addresses, so they have no bookmark.
    private var pageURL: URL? {
        guard let url = window?.selectedTab?.current, url.isWebAddress else { return nil }
        return url
    }

    var canBookmarkPage: Bool { pageURL != nil }

    /// Bring the star in line with the selected tab's page and the tree.
    func refreshStar() {
        guard let star = window?.address.star else { return }
        let url = pageURL
        let isBookmarked = url.map { !store.value.ids(for: $0).isEmpty } ?? false
        star.isEnabled = url != nil
        star.isOn = isBookmarked
        star.label = isBookmarked ? "Edit Bookmark" : "Bookmark This Page"
        // The tooltip names what a press does now.
        star.help = star.label
    }

    func bookmarkPage() {
        guard let window, let tab = window.selectedTab, let url = pageURL else { return }
        // A press on the star has just closed the panel by taking key status from it.
        if let editor, editor.panel.wasClosed(by: NSApp.currentEvent) { return }
        if let existing = store.value.ids(for: url).first {
            edit(existing, from: window.address.star)
        } else {
            let link = Bookmark(title: tab.title, url: url, added: now())
            try? store.update { try $0.add(link, to: $0.bar, at: nil) }
        }
    }

    // MARK: Commands

    func open(_ url: URL, inNewTab: Bool) {
        bar.folders.close()
        guard let window else { return }
        if !inNewTab, let tab = window.selectedTab {
            tab.open(url)
        } else {
            window.openTab(beside: window.selectedTab, showing: nil).open(url)
        }
    }

    /// Open every link a folder holds itself as tabs of this window, in one group named after the
    /// folder, and select the first. Links of folders inside it stay closed. Returns nil, and opens
    /// nothing, for a folder without links.
    @discardableResult
    func openAll(in folder: BookmarkID) -> GroupID? {
        let tree = store.value
        guard let window, let bookmark = tree.node(folder), bookmark.isFolder else { return nil }
        let links = tree.children(of: folder).compactMap(\.url)
        guard !links.isEmpty else { return nil }
        bar.folders.close()
        var opened: [BrowserTab] = []
        for link in links {
            let tab = window.openTab(beside: opened.last, selected: false, showing: nil)
            tab.open(link)
            opened.append(tab)
        }
        let group = window.groupTabs(opened.map(\.id), name: BookmarkLook.title(of: bookmark))
        if let first = opened.first { window.select(first) }
        return group
    }

    func canOpenAll(in folder: BookmarkID) -> Bool {
        store.value.children(of: folder).contains { $0.url != nil }
    }

    /// Where a panel about a bookmark opens from.
    private typealias Anchor = (view: NSView, rect: NSRect?)

    /// Where this window shows a bookmark: its item in the bar, or its row in the side panel.
    private func anchor(for id: BookmarkID) -> Anchor? {
        if let item = bar.item(for: id), item.window != nil { return (item, nil) }
        if panel.window != nil, let row = panel.rowFrame(for: id) { return (panel.tree, row) }
        return nil
    }

    /// Open the panel that edits a link's title and address, or renames a folder.
    func edit(_ id: BookmarkID, from anchor: NSView? = nil) {
        guard let bookmark = store.value.node(id), id != store.value.bar, id != store.value.other
        else { return }
        show(BookmarkEditor(.bookmark(bookmark)), from: anchor.map { ($0, nil) } ?? self.anchor(for: id))
    }

    /// Open the panel that names a new folder. It goes inside `target` when that is a folder, after
    /// `target` when it is a link, and at the end of the bar without one.
    func newFolder(in target: BookmarkID?) {
        let tree = store.value
        var parent = tree.bar
        var index: Int?
        if let target, let node = tree.node(target) {
            if node.isFolder {
                parent = target
            } else if let holder = tree.parent(of: target) {
                parent = holder
                index = tree.children(of: holder).firstIndex { $0.id == target }.map { $0 + 1 }
            }
        }
        // In the side panel a folder that has no row of its own is named from the panel's button.
        let fallback: Anchor? = panel.window == nil ? nil : (panel.addFolder, nil)
        show(
            BookmarkEditor(.newFolder(parent: parent, index: index)),
            from: anchor(for: parent) ?? fallback
        )
    }

    private func show(_ editor: BookmarkEditor, from anchor: Anchor?) {
        guard let window else { return }
        bar.folders.close()
        self.editor?.panel.dismiss()
        editor.onCommit = { [weak self, weak editor] in
            guard let self, let editor else { return false }
            return commit(editor)
        }
        editor.onRemove = { [weak self] id in self?.delete(id) }
        self.editor = editor
        // Without an item or a row to open from, the panel opens under the address field.
        let anchor = anchor.flatMap { $0.view.window == nil ? nil : $0 } ?? (window.address.star, nil)
        let isStar = anchor.view === window.address.star
        editor.show(
            relativeTo: anchor.view,
            rect: anchor.rect,
            edge: anchor.view.isDescendant(of: bar) ? bar.popoverEdge : .below,
            alignment: isStar ? .end : .start
        )
    }

    /// Write what the panel holds to the tree. A link needs a web address and a folder a name; the
    /// field that lacks one is marked and the panel stays open.
    private func commit(_ editor: BookmarkEditor) -> Bool {
        let title = editor.title.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch editor.subject {
        case .bookmark(let bookmark) where !bookmark.isFolder:
            guard case .web(let url) = AddressInput.resolve(editor.url.text, searchTemplate: nil) else {
                editor.url.invalidMessage = "Enter a web address."
                return false
            }
            try? store.update { tree in
                tree.rename(bookmark.id, title)
                try tree.setURL(bookmark.id, url)
            }
        case .bookmark(let bookmark):
            guard !title.isEmpty else {
                editor.title.invalidMessage = "Enter a name."
                return false
            }
            store.update { $0.rename(bookmark.id, title) }
        case .newFolder(let parent, let index):
            guard !title.isEmpty else {
                editor.title.invalidMessage = "Enter a name."
                return false
            }
            let folder = Bookmark(folder: title, added: now())
            try? store.update { try $0.add(folder, to: parent, at: index) }
            panel.expand(parent)
        }
        return true
    }

    /// Delete a bookmark, or a folder with everything in it after asking.
    func delete(_ id: BookmarkID) {
        let tree = store.value
        guard let bookmark = tree.node(id), let parent = tree.parent(of: id) else { return }
        let removal = Self.subtree(of: bookmark, in: tree)
        guard removal.count > 1 else {
            store.update { $0.remove(id) }
            return
        }
        guard let host = window?.window else { return }
        confirmRemoval(BookmarkLook.title(of: bookmark), removal.count - 1, host) { [weak self] confirmed in
            guard confirmed else { return }
            self?.store.update { current in
                // Another window can edit the folder while the sheet is open. Each folder's
                // value includes its child IDs, so additions and replacements invalidate consent.
                guard current.parent(of: id) == parent,
                    removal.allSatisfy({ current.node($0.id) == $0 })
                else { return }
                current.remove(id)
            }
        }
    }

    /// The item and everything that would be deleted with it.
    private static func subtree(of root: Bookmark, in tree: BookmarkTree) -> [Bookmark] {
        var nodes = [root]
        var index = 0
        while index < nodes.count {
            nodes.append(contentsOf: tree.children(of: nodes[index].id))
            index += 1
        }
        return nodes
    }

    func move(_ id: BookmarkID, by offset: Int) {
        store.update { _ = $0.moveWithinParent(id, by: offset) }
    }

    func canMove(_ id: BookmarkID, by offset: Int) -> Bool {
        var tree = store.value
        return tree.moveWithinParent(id, by: offset)
    }

    /// A bookmark and a folder it can be moved to, as a "Move to" item carries them.
    struct MoveTarget: Hashable {
        let bookmark: BookmarkID
        let folder: BookmarkID
    }

    /// Move a bookmark, with everything a folder holds, to the end of another folder. The panel opens
    /// the folder first, so the row stays in view and stays selected.
    func move(_ id: BookmarkID, to folder: BookmarkID) {
        guard canMove(MoveTarget(bookmark: id, folder: folder)) else { return }
        panel.expand(folder)
        try? store.update { tree in try tree.move(id, to: folder, at: tree.children(of: folder).count) }
    }

    /// Whether the move changes the bookmark's folder. The roots, a folder's own subtree and the folder
    /// it is in already are refused.
    func canMove(_ move: MoveTarget) -> Bool {
        var tree = store.value
        guard tree.parent(of: move.bookmark) != move.folder else { return false }
        return (try? tree.move(move.bookmark, to: move.folder, at: 0)) != nil
    }

    // MARK: Import

    static func importFolderTitle(on date: Date) -> String {
        "Imported " + date.formatted(date: .abbreviated, time: .omitted)
    }

    /// Ask for an exported bookmarks file and add what it holds. The file is read and parsed off
    /// the main actor, and the tree changes once.
    func importBookmarks() {
        guard let host = window?.window else { return }
        bar.folders.close()
        chooseImportFile(host) { [weak self] url in
            guard let self, let url else { return }
            importing?.cancel()
            importing = Task { [weak self] in
                let result = await Task.detached { Self.read(url) }.value
                guard let self, !Task.isCancelled else { return }
                finishImport(result)
            }
        }
    }

    /// The bookmarks of an exported file. The size is checked before the file is read.
    private nonisolated static func read(_ url: URL) -> Result<[ImportedBookmark], ImportFailure> {
        let limit = BookmarkImport.maximumSize
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
            return .failure(.tooLarge)
        }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable) }
        guard let items = try? BookmarkImport.parse(data, limit: limit) else { return .failure(.tooLarge) }
        return items.isEmpty ? .failure(.empty) : .success(items)
    }

    static func importFailureText(_ failure: ImportFailure) -> (title: String, detail: String) {
        switch failure {
        case .tooLarge:
            let limit = ByteCountFormatter.string(
                fromByteCount: Int64(BookmarkImport.maximumSize),
                countStyle: .file
            )
            return ("The bookmarks file is too large", "Files over \(limit) are not imported.")
        case .unreadable:
            return ("The bookmarks file could not be read", "Check that the file still exists and try again.")
        case .empty:
            return (
                "No bookmarks were found",
                "Choose a bookmarks file that a browser exported as HTML."
            )
        }
    }

    private func finishImport(_ result: Result<[ImportedBookmark], ImportFailure>) {
        switch result {
        case .success(let items): merge(items)
        case .failure(let failure):
            guard let host = window?.window else { return }
            let text = Self.importFailureText(failure)
            showAlert(text.title, text.detail, host)
        }
    }

    /// Add imported bookmarks in one change. The exporting browser's bar fills this bar when it is
    /// empty; everything else goes to a folder named after today under the other root. A second
    /// import on the same day uses the same folder, so repeating an import adds nothing.
    func merge(_ items: [ImportedBookmark]) {
        let date = now()
        let title = Self.importFolderTitle(on: date)
        store.update { tree in
            let existing = tree.children(of: tree.other).first { $0.isFolder && $0.title == title }
            let folder = existing ?? Bookmark(folder: title, added: date)
            if existing == nil { try? tree.add(folder, to: tree.other, at: nil) }
            tree.merge(items, into: folder.id, now: date)
            if tree.children(of: folder.id).isEmpty { tree.remove(folder.id) }
        }
    }
}
