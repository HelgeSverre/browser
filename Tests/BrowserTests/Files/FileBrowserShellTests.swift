import AppKit
import ConformanceSupport
import Interface
import Networking
import Profile
import Testing
import Workspace

@testable import Browser

extension ViewportTests {
    @Test func localFolderOpensInNativeViewWithHistoryBookmarksAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "native-folder-shell-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sub = root.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("hello world".utf8).write(to: root.appending(path: "notes.txt"))
        try Data("inner".utf8).write(to: sub.appending(path: "child.txt"))

        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)

        // Navigate to local folder (without trailing slash) -> native FileBrowserView replaces viewport.
        let folderURL = URL(fileURLWithPath: root.path(percentEncoded: false), isDirectory: false)
        tab.open(folderURL)
        await settle(tab)

        let fileView = try #require(window.fileView(for: tab))
        #expect(tab.folder != nil)
        #expect(tab.page == nil)
        #expect(tab.viewport.isHidden)
        #expect(!fileView.isHidden)
        #expect(window.content(of: tab) === fileView)
        #expect(tab.title == root.lastPathComponent)
        #expect(tab.current?.absoluteString.hasSuffix("/") == true)
        #expect(window.address.leadingIcon == .folder)
        #expect(fileView.model.visibleCount == 2)
        #expect(fileView.model.record(at: 0).displayName == "sub")
        #expect(fileView.model.record(at: 1).displayName == "notes.txt")

        // Bookmarks work on folders just like any page.
        let bookmarked = try #require(tab.committedWebPage)
        #expect(bookmarked.url == tab.current)
        #expect(bookmarked.title == root.lastPathComponent)

        // Open subfolder -> navigate forward, then Back/Forward.
        let subURL = LocalFileListing.canonicalDirectoryURL(for: sub)
        tab.open(subURL)
        await settle(tab)
        #expect(tab.title == "sub")
        #expect(tab.canGoBack)
        #expect(fileView.model.visibleCount == 1)

        // Cmd-Up / navigateToParent returns to parent folder.
        tab.previous()
        await settle(tab)
        #expect(tab.title == root.lastPathComponent)
        #expect(tab.canGoForward)

        // Open a text file -> leaves native folder view and renders in web viewport.
        let notesURL = root.appending(path: "notes.txt")
        tab.open(notesURL)
        await settle(tab)
        #expect(tab.folder == nil)
        #expect(!tab.viewport.isHidden)
        #expect(window.fileView(for: tab) == nil)

        // Going Back returns cleanly to the native folder view!
        tab.previous()
        await settle(tab)
        #expect(tab.folder != nil)
        #expect(tab.viewport.isHidden)
        #expect(window.fileView(for: tab) != nil)

        // Restored tab loads the native folder view on selection.
        let restoreSnapshot = window.snapshot(after: nil)
        let restoredWindow = BrowserWindow(
            browser: browser,
            session: window.session,
            profile: window.profile
        )
        restoredWindow.restore(restoreSnapshot)
        let restoredTab = try #require(restoredWindow.selectedTab)
        await settle(restoredTab)
        #expect(restoredTab.folder != nil)
        #expect(restoredTab.title == root.lastPathComponent)
        restoredTab.close()
    }

    @Test func ftpFolderUsesSameNativeViewWithServerIconAndStatusChips() async throws {
        try await withFTPServer(
            files: ["docs/readme.txt": Data("Hello".utf8)],
            controller: FTPServerController(
                extraFeatures: ["AVBL"],
                availableSpace: 212_000_000_000
            )
        ) { server in
            let browser = makeBrowser(serving: [])
            defer { for tab in browser.tabs { tab.close() } }
            let (window, tab) = try openWindow(browser)

            tab.open(server)
            await settle(tab)

            let fileView = try #require(window.fileView(for: tab))
            #expect(tab.folder != nil)
            #expect(window.address.leadingIcon == .server)
            #expect(fileView.model.statusChips().contains(.notEncrypted))
            #expect(fileView.model.listing?.freeSpace == 212_000_000_000)

            // Select an entry and toggle Details panel (Cmd-I).
            fileView.table.selectRow(0)
            fileView.toggleDetails()
            #expect(fileView.isDetailsOpen)
            #expect(!fileView.detailsPanel.isHidden)

            // Disconnect transitions to connectionLost with previous listing preserved.
            tab.disconnectFileServer(for: server)
            await eventually {
                if case .connectionLost(_, let prev, _, _) = tab.folder { return prev != nil }
                return false
            }
            #expect(fileView.model.isTableDimmed)
        }
    }

    @Test func nativeViewExposesAccessibilityIdentifiersAndHandlesStates() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let url = URL(fileURLWithPath: "/Users/example/Documents/", isDirectory: true)

        // macOS Private state
        tab.commitFolder(.macOSPrivate(url: url, folderName: "Documents"))
        let fileView = try #require(window.fileView(for: tab))
        #expect(fileView.accessibilityIdentifier() == "file-browser")
        #expect(fileView.accessibilityLabel() == "Documents")
        #expect(fileView.searchField.accessibilityIdentifier() == "file-search")
        #expect(fileView.folderMenuButton.accessibilityIdentifier() == "file-folder-menu")
        #expect(!fileView.model.isShowingTable)

        // Server Refused state
        let remoteURL = try #require(URL(string: "ftpes://ftp.example.test/clients/private/"))
        let remoteAddr = try #require(FileServerAddress(remoteURL))
        let remotePlace = FilePlace.server(
            remoteAddr,
            account: "studio",
            offers: [.list, .open, .download, .reportAccess],
            isEncrypted: true
        )
        tab.commitFolder(
            .refused(
                url: remoteURL,
                place: remotePlace,
                folderName: "private",
                parentURL: remotePlace.parentURL(of: remoteURL),
                parentName: "clients",
                message: "550 private: Permission denied"
            )
        )
        #expect(tab.title == "private")
        #expect(!fileView.model.isShowingTable)

        // Cmd-F routes to the folder filter field instead of the web FindBar.
        window.findInPage(nil)
        #expect(window.chrome?.findBar == nil)

        // Context menu hides notPossible actions and greys out refused actions with "Not allowed".
        let fileEntry = FileListing.Entry(
            name: Data("brief.pdf".utf8),
            kind: .file,
            size: 820_000,
            access: FileAccess(allowed: .open, refused: [.replace, .rename, .delete])
        )
        let loadedPlace = FilePlace.server(
            remoteAddr,
            account: "studio",
            offers: [.list, .open, .download, .upload, .rename, .move, .delete, .reportAccess],
            isEncrypted: true
        )
        tab.commitFolder(
            .loaded(url: remoteURL, listing: FileListing([fileEntry], place: loadedPlace))
        )
        let menuItems = fileView.itemMenuElements(for: [fileView.model.record(at: 0)]).compactMap {
            element -> MenuItem? in
            if case .item(let item) = element { return item }
            return nil
        }
        #expect(menuItems.contains { $0.title == "Download" && $0.isEnabled })
        #expect(menuItems.contains { $0.title == "Rename" && !$0.isEnabled && $0.trailing == "Not allowed" })
        #expect(!menuItems.contains { $0.title == "Show in Finder" })
        #expect(!menuItems.contains { $0.title == "Quick Look" })
    }

    @Test func localFolderWatcherRefreshesOnExternalChangesPreservingSelection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "watcher-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("one".utf8).write(to: root.appending(path: "alpha.txt"))

        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)

        tab.open(root)
        await settle(tab)
        let fileView = try #require(window.fileView(for: tab))
        fileView.table.selectRow(0)
        #expect(fileView.table.selectedRecords.map(\.displayName) == ["alpha.txt"])

        // Create a second file externally and wait for LocalDirectoryWatcher to refresh in-place.
        try Data("two".utf8).write(to: root.appending(path: "beta.txt"))
        await eventually {
            fileView.model.visibleCount == 2
        }
        #expect(fileView.table.selectedRecords.map(\.displayName) == ["alpha.txt"])
    }
}
