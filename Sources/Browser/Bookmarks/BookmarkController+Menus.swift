import AppKit
import Interface
import Profile
import UniformTypeIdentifiers
import Web
import Workspace

/// The menus of a bookmark, a folder and the bar, and what their items do.
extension BookmarkController {
    private func item(_ title: String, _ action: Selector, _ id: BookmarkID?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = id
        return item
    }

    /// The commands for one bookmark: what a right click on it offers.
    private func commandItems(for id: BookmarkID) -> [NSMenuItem] {
        let tree = store.value
        guard let bookmark = tree.node(id) else { return [] }
        var items: [NSMenuItem] = []
        if id == tree.bar || id == tree.other {
            return [item("New Folder…", #selector(newFolderFromMenu(_:)), id)]
        }
        if bookmark.isFolder {
            items += [
                item("Open All in a Tab Group", #selector(openAllFromMenu(_:)), id),
                .separator(),
                item("Rename…", #selector(editFromMenu(_:)), id),
            ]
        } else {
            items += [
                item("Open", #selector(openFromMenu(_:)), id),
                item("Open in New Tab", #selector(openInNewTabFromMenu(_:)), id),
                .separator(),
                item("Edit…", #selector(editFromMenu(_:)), id),
            ]
        }
        items += [
            item("Delete", #selector(deleteFromMenu(_:)), id),
            .separator(),
            item("Move Up", #selector(moveUpFromMenu(_:)), id),
            item("Move Down", #selector(moveDownFromMenu(_:)), id),
            moveItem(for: id, in: tree),
            .separator(),
            item("New Folder…", #selector(newFolderFromMenu(_:)), id),
        ]
        return items
    }

    /// "Move to" with the folders a bookmark can go to: the bar, the other root and every folder, as
    /// an indented tree. A folder's own subtree is left out. The folder the bookmark is in is checked
    /// and cannot be chosen.
    private func moveItem(for id: BookmarkID, in tree: BookmarkTree) -> NSMenuItem {
        let entry = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
        let targets = NSMenu(title: entry.title)
        let current = tree.parent(of: id)
        func add(_ folder: BookmarkID, title: String, depth: Int) {
            guard folder != id else { return }
            let target = item(title, #selector(moveToFromMenu(_:)), nil)
            target.representedObject = MoveTarget(bookmark: id, folder: folder)
            target.indentationLevel = min(depth, 15)
            target.state = folder == current ? .on : .off
            targets.addItem(target)
            for child in tree.children(of: folder) where child.isFolder {
                add(child.id, title: BookmarkLook.title(of: child), depth: depth + 1)
            }
        }
        add(tree.bar, title: "Bookmarks bar", depth: 0)
        add(tree.other, title: "Other bookmarks", depth: 0)
        entry.submenu = targets
        return entry
    }

    /// The menu for a right click on a bookmark, or on empty bar without one.
    func menu(for id: BookmarkID?) -> NSMenu {
        let menu = NSMenu()
        if let id {
            for item in commandItems(for: id) { menu.addItem(item) }
        } else {
            menu.addItem(item("New Folder…", #selector(newFolderFromMenu(_:)), nil))
            menu.addItem(item("Import Bookmarks…", #selector(importFromMenu(_:)), nil))
        }
        return menu
    }

    /// What follows the commands in the menu bar's menu: the bar's bookmarks to open, the other
    /// root as a submenu, and "Manage Bookmarks" with every bookmark's commands, so each command is
    /// in reach of the keyboard.
    func treeItems() -> [NSMenuItem] {
        let tree = store.value
        var built: [NSMenuItem] = [.separator()]
        built += tree.children(of: tree.bar).map { openItem(for: $0, in: tree) }
        let others = tree.children(of: tree.other)
        if !others.isEmpty {
            built.append(.separator())
            let other = NSMenuItem(title: "Other Bookmarks", action: nil, keyEquivalent: "")
            other.submenu = NSMenu(title: other.title)
            for child in others { other.submenu?.addItem(openItem(for: child, in: tree)) }
            built.append(other)
        }
        if built.count > 1 { built.append(.separator()) }
        let manage = NSMenuItem(title: "Manage Bookmarks", action: nil, keyEquivalent: "")
        manage.submenu = NSMenu(title: manage.title)
        for (root, title) in [(tree.bar, "Bookmarks Bar"), (tree.other, "Other Bookmarks")] {
            manage.submenu?.addItem(manageItem(for: root, title: title, in: tree))
        }
        built.append(manage)
        return built
    }

    /// A link that opens when chosen, or a folder as a submenu of such items.
    private func openItem(for bookmark: Bookmark, in tree: BookmarkTree) -> NSMenuItem {
        let title = BookmarkLook.title(of: bookmark)
        guard bookmark.isFolder else {
            let link = item(title, #selector(openFromMenu(_:)), bookmark.id)
            link.toolTip = bookmark.url?.absoluteString
            if let url = bookmark.url, let image = window?.icons[url]?.copy() as? NSImage {
                image.size = NSSize(width: 16, height: 16)
                link.image = image
            }
            return link
        }
        let folder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        folder.submenu = NSMenu(title: title)
        for child in tree.children(of: bookmark.id) {
            folder.submenu?.addItem(openItem(for: child, in: tree))
        }
        return folder
    }

    /// A bookmark as a submenu of its commands. A folder's submenu continues with what it holds.
    private func manageItem(for id: BookmarkID, title: String, in tree: BookmarkTree) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        for item in commandItems(for: id) { submenu.addItem(item) }
        let children = tree.children(of: id)
        if !children.isEmpty { submenu.addItem(.separator()) }
        for child in children {
            submenu.addItem(manageItem(for: child.id, title: BookmarkLook.title(of: child), in: tree))
        }
        entry.submenu = submenu
        return entry
    }

    private func canOpenAll(in folder: BookmarkID) -> Bool {
        store.value.children(of: folder).contains { $0.url != nil }
    }

    private func canMove(_ id: BookmarkID, by offset: Int) -> Bool {
        var tree = store.value
        return tree.moveWithinParent(id, by: offset)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let move = item.representedObject as? MoveTarget { return canMove(move) }
        guard let id = item.representedObject as? BookmarkID else { return true }
        switch item.action {
        case #selector(moveUpFromMenu(_:)): return canMove(id, by: -1)
        case #selector(moveDownFromMenu(_:)): return canMove(id, by: 1)
        case #selector(openAllFromMenu(_:)): return canOpenAll(in: id)
        default: return store.value.node(id) != nil
        }
    }

    private func url(of item: NSMenuItem) -> URL? {
        (item.representedObject as? BookmarkID).flatMap { store.value.node($0)?.url }
    }

    @objc private func openFromMenu(_ item: NSMenuItem) {
        guard let url = url(of: item) else { return }
        open(url, inNewTab: BookmarkLook.opensNewTab(NSApp.currentEvent))
    }

    @objc private func openInNewTabFromMenu(_ item: NSMenuItem) {
        if let url = url(of: item) { open(url, inNewTab: true) }
    }

    @objc private func openAllFromMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? BookmarkID { openAll(in: id) }
    }

    @objc private func editFromMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? BookmarkID { edit(id) }
    }

    @objc private func deleteFromMenu(_ item: NSMenuItem) {
        bar.folders.close()
        if let id = item.representedObject as? BookmarkID { delete(id) }
    }

    @objc private func moveUpFromMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? BookmarkID { move(id, by: -1) }
    }

    @objc private func moveDownFromMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? BookmarkID { move(id, by: 1) }
    }

    @objc private func moveToFromMenu(_ item: NSMenuItem) {
        if let move = item.representedObject as? MoveTarget { self.move(move.bookmark, to: move.folder) }
    }

    @objc private func newFolderFromMenu(_ item: NSMenuItem) {
        newFolder(in: item.representedObject as? BookmarkID)
    }

    @objc private func importFromMenu(_ item: NSMenuItem) { importBookmarks() }
}
