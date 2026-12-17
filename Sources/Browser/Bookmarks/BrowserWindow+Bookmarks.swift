import AppKit
import Interface
import Profile
import UniformTypeIdentifiers
import Web
import Workspace

extension BrowserWindow {
    static let bookmarkCommands = [
        MenuCommand(
            menu: .bookmarks,
            title: "Bookmark This Page",
            action: #selector(bookmarkThisPage(_:)),
            key: "d",
            isEnabled: { $0.bookmarks.canBookmarkPage }
        ),
        MenuCommand(menu: .bookmarks, title: "New Folder…", action: #selector(newBookmarkFolder(_:))),
        MenuCommand(menu: .bookmarks, title: "Import Bookmarks…", action: #selector(importBookmarks(_:))),
        .separator(in: .bookmarks),
        MenuCommand(
            menu: .bookmarks,
            title: "Show Bookmarks Bar",
            action: #selector(toggleBookmarksBar(_:)),
            key: "b",
            modifiers: [.command, .shift]
        ),
        MenuCommand(
            menu: .bookmarks,
            title: "Bookmarks Panel",
            action: #selector(toggleBookmarksPanel(_:)),
            key: "b",
            modifiers: [.command, .option]
        ),
    ]

    /// Save the selected tab's page to the bar, or edit its bookmark when it has one.
    @objc func bookmarkThisPage(_ sender: Any?) { bookmarks.bookmarkPage() }
    @objc private func newBookmarkFolder(_ sender: Any?) { bookmarks.newFolder(in: nil) }
    @objc func importBookmarks(_ sender: Any?) { bookmarks.importBookmarks() }
}
