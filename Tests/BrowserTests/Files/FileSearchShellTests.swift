import AppKit
import Foundation
import Interface
import Networking
import Synchronization
import Testing

@testable import Browser

extension ViewportTests {
    @Test func recursiveSearchStreamsStopKeepsResultsAndSameNamedEntriesActApart() async throws {
        let root = URL(fileURLWithPath: "/tmp/releases/", isDirectory: true)
        let dir23 = URL(fileURLWithPath: "/tmp/releases/2.3/", isDirectory: true)
        let dir24 = URL(fileURLWithPath: "/tmp/releases/2.4/", isDirectory: true)
        let dir25 = URL(fileURLWithPath: "/tmp/releases/2.5/", isDirectory: true)
        let place = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)

        let rootListing = FileListing(
            [FileListing.Entry(name: Data("manifest.txt".utf8), kind: .file, size: 100)],
            place: place
        )
        let view = FileBrowserView(state: .loaded(url: root, listing: rootListing))

        // Typing filters the open folder instantaneously and reveals scope toggle.
        #expect(view.searchScopeControl.isHidden)
        view.applyFilter("manifest")
        #expect(!view.searchScopeControl.isHidden)
        #expect(view.searchScopeControl.selectedScope == .thisFolder)
        #expect(!view.model.isRecursiveSearchActive)
        #expect(view.model.columns == [.name, .size, .kind, .changed])

        // Wire a controllable stream so we can verify streaming, selection stability, and Stop.
        let (stream, continuation) = AsyncStream<FileSearchEvent>.makeStream()
        let terminated = Mutex(false)
        continuation.onTermination = { _ in
            terminated.withLock { $0 = true }
        }
        view.hooks.onStartRecursiveSearch = { _, _ in stream }

        var openedURLs: [URL] = []
        var renamed: [(URL, String)] = []
        view.hooks.onOpen = { url, _ in openedURLs.append(url) }
        view.hooks.onRename = { dir, entry in
            renamed.append((dir, String(decoding: entry.name, as: UTF8.self)))
        }

        // Start recursive search -> switches to Name / Size / Folder / Changed + Stop button.
        view.startRecursiveSearch(query: "manifest")
        #expect(view.model.isRecursiveSearchActive)
        #expect(view.model.columns == [.name, .size, .folder, .changed])
        #expect(view.searchScopeControl.selectedScope == .subfoldersToo)
        let runningBar = view.model.bottomBarActions(for: [], detailsOpen: false, hooks: view.hooks)
        #expect(runningBar.map(\.id) == [.stopSearch])

        // Stream first batch with two identically named files in different subfolders.
        let rRoot = FileSearchResult(
            directoryURL: root,
            entry: FileListing.Entry(name: Data("manifest.txt".utf8), kind: .file, size: 100),
            relativeFolder: [],
            url: root.appending(path: "manifest.txt")
        )
        let r23 = FileSearchResult(
            directoryURL: dir23,
            entry: FileListing.Entry(name: Data("manifest.txt".utf8), kind: .file, size: 200),
            relativeFolder: ["2.3"],
            url: dir23.appending(path: "manifest.txt")
        )
        continuation.yield(.batch(matches: [rRoot, r23], foldersRead: 2, foldersSkipped: 0))
        await eventually { view.model.visibleCount == 2 }
        #expect(view.model.record(at: 0).relativeFolderLabel == "releases")
        #expect(view.model.record(at: 1).relativeFolderLabel == "releases / 2.3")

        // Select ONLY the second identically named item (`releases / 2.3 / manifest.txt`).
        view.table.selectRow(1)
        #expect(view.table.selectedRecords.map(\.url) == [r23.url])

        // Stream another batch containing yet another `manifest.txt` -> selection stays on r23 ONLY.
        let r24 = FileSearchResult(
            directoryURL: dir24,
            entry: FileListing.Entry(name: Data("manifest.txt".utf8), kind: .file, size: 300),
            relativeFolder: ["2.4"],
            url: dir24.appending(path: "manifest.txt")
        )
        continuation.yield(.batch(matches: [r24], foldersRead: 3, foldersSkipped: 1))
        await eventually { view.model.visibleCount == 3 }
        #expect(view.table.selectedRecords.map(\.url) == [r23.url])

        // Context menu Rename acts on `dir23` specifically, not root or dir24.
        let menuItems = view.itemMenuElements(for: view.table.selectedRecords).compactMap {
            element -> MenuItem? in
            if case .item(let item) = element { return item }
            return nil
        }
        let renameItem = try #require(menuItems.first { $0.title == "Rename" })
        renameItem.action?()
        #expect(renamed.count == 1)
        #expect(renamed[0].0 == dir23)
        #expect(renamed[0].1 == "manifest.txt")

        // Stop cancels the underlying stream AND keeps all 3 already-found results.
        view.stopRecursiveSearch()
        await eventually { terminated.withLock { $0 } }
        #expect(!view.model.searchState.isRunning)
        #expect(view.model.searchState.wasStopped)
        #expect(view.model.visibleCount == 3)
        #expect(
            view.model.footerStatusText(selectedRows: []) == "3 found, stopped after 3 folders, 1 skipped"
        )

        // Late results emitted after Stop are ignored.
        let r25 = FileSearchResult(
            directoryURL: dir25,
            entry: FileListing.Entry(name: Data("manifest.txt".utf8), kind: .file, size: 400),
            relativeFolder: ["2.5"],
            url: dir25.appending(path: "manifest.txt")
        )
        continuation.yield(.batch(matches: [r25], foldersRead: 4, foldersSkipped: 1))
        continuation.finish()
        try await Task.sleep(for: .milliseconds(25))
        #expect(view.model.visibleCount == 3)

        // Clearing the search field returns cleanly to normal folder view.
        view.applyFilter("")
        #expect(!view.model.isRecursiveSearchActive)
        #expect(view.model.columns == [.name, .size, .kind, .changed])
        #expect(view.searchScopeControl.isHidden)
        #expect(view.model.visibleCount == 1)
        _ = openedURLs
    }

    @Test func navigatingAwayReloadingAndClosingTabCancelActiveSearch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "search-cancel-\(UUID().uuidString)", directoryHint: .isDirectory)
        let other = FileManager.default.temporaryDirectory
            .appending(path: "search-other-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        try Data("a".utf8).write(to: root.appending(path: "alpha.txt"))
        try Data("b".utf8).write(to: other.appending(path: "beta.txt"))

        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)

        // 1. Navigating away cancels the active search.
        tab.open(root)
        await settle(tab)
        let fileView = try #require(window.fileView(for: tab))

        let navTerminated = Mutex(false)
        fileView.hooks.onStartRecursiveSearch = { _, _ in
            AsyncStream { continuation in
                continuation.onTermination = { _ in
                    navTerminated.withLock { $0 = true }
                }
            }
        }
        fileView.startRecursiveSearch(query: "alpha")
        #expect(tab.folderSearch.isRunning)

        tab.open(other)
        await settle(tab)
        await eventually { navTerminated.withLock { $0 } }
        #expect(!tab.folderSearch.isRunning)
        #expect(!fileView.model.isRecursiveSearchActive)

        // 2. Reloading the same folder cancels the active search.
        let reloadTerminated = Mutex(false)
        fileView.hooks.onStartRecursiveSearch = { _, _ in
            AsyncStream { continuation in
                continuation.onTermination = { _ in
                    reloadTerminated.withLock { $0 = true }
                }
            }
        }
        fileView.startRecursiveSearch(query: "beta")
        #expect(tab.folderSearch.isRunning)

        tab.reload()
        await settle(tab)
        await eventually { reloadTerminated.withLock { $0 } }
        #expect(!tab.folderSearch.isRunning)
        #expect(!fileView.model.isRecursiveSearchActive)

        // 3. Closing the tab cancels the active search.
        let closeTerminated = Mutex(false)
        fileView.hooks.onStartRecursiveSearch = { _, _ in
            AsyncStream { continuation in
                continuation.onTermination = { _ in
                    closeTerminated.withLock { $0 = true }
                }
            }
        }
        fileView.startRecursiveSearch(query: "beta")
        #expect(tab.folderSearch.isRunning)

        tab.close()
        await eventually { closeTerminated.withLock { $0 } }
        #expect(!tab.folderSearch.isRunning)
    }

    @Test func searchFooterFormatsResultsAndSkippedCounts() {
        let root = URL(fileURLWithPath: "/tmp/output/", isDirectory: true)
        let place = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        var model = FileBrowserModel(state: .loaded(url: root, listing: FileListing([], place: place)))

        model.beginRecursiveSearch(query: "trace")
        #expect(model.footerStatusText(selectedRows: []) == "0 found, 0 folders read")

        model.applySearchEvent(.progress(foldersRead: 12, foldersSkipped: 0))
        #expect(model.footerStatusText(selectedRows: []) == "0 found, 12 folders read")

        let match = FileSearchResult(
            directoryURL: root,
            entry: FileListing.Entry(name: Data("trace.log".utf8), kind: .file, size: 1024),
            relativeFolder: [],
            url: root.appending(path: "trace.log")
        )
        model.applySearchEvent(.batch(matches: [match], foldersRead: 37, foldersSkipped: 2))
        #expect(model.footerStatusText(selectedRows: []) == "1 found, 37 folders read, 2 skipped")

        model.applySearchEvent(.finished(foldersRead: 40, foldersSkipped: 2, wasCancelled: false))
        #expect(model.footerStatusText(selectedRows: []) == "1 result, 2 folders skipped")
    }
}
