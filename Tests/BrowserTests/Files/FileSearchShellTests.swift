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

    @Test func recursiveSearchRenameAndTrashTargetSubfolderRowOnlyAndRefresh() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appending(path: "search-mut-same-\(UUID().uuidString)", directoryHint: .isDirectory)
        let root = sandbox.appending(path: "root", directoryHint: .isDirectory)
        let docs = root.appending(path: "docs", directoryHint: .isDirectory)
        let trash = sandbox.appending(path: "trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let rootNotes = root.appending(path: "notes.txt")
        let docsNotes = docs.appending(path: "notes.txt")
        try Data("root-content".utf8).write(to: rootNotes)
        try Data("docs-content".utf8).write(to: docsNotes)

        let backend = LocalFileMutations(
            hooks: LocalFileMutations.Hooks(
                hasTrash: { _ in true },
                trashItem: { url in
                    let dest = LocalFileMutations.uniqueAvailableURL(
                        for: trash.appendingPathComponent(url.lastPathComponent),
                        isDirectory: false
                    )
                    try FileManager.default.moveItem(at: url, to: dest)
                    return dest
                }
            )
        )
        let controller = FileMutationController(backend: backend)
        let listing = try LocalFileListing.readDirectory(at: root)
        let view = FileBrowserView(state: .loaded(url: root, listing: listing))
        view.hooks.onStartRecursiveSearch = { url, query in LocalFileSearch.search(in: url, query: query) }
        view.hooks.onLiveRefresh = { url in try? LocalFileListing.readDirectory(at: url) }
        view.attachMutationController(controller)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let rootView = ThemeRoot(accent: .blue, frame: NSRect(x: 0, y: 0, width: 960, height: 520))
        view.frame = rootView.bounds
        rootView.addSubview(view)
        window.contentView = rootView
        rootView.adopt(Theme.resolve(scheme: .dark, accent: .blue))
        rootView.layoutSubtreeIfNeeded()

        // Run real recursive search for "notes".
        view.startRecursiveSearch(query: "notes")
        await eventually { !view.model.searchState.isRunning && view.model.visibleCount == 2 }

        let docsRow = try #require(
            (0..<view.model.visibleCount).first {
                FileMutationController.normalizedURLPath(view.model.record(at: $0).directoryURL)
                    == FileMutationController.normalizedURLPath(docs)
            }
        )
        let rootRow = try #require(
            (0..<view.model.visibleCount).first {
                FileMutationController.normalizedURLPath(view.model.record(at: $0).directoryURL)
                    == FileMutationController.normalizedURLPath(root)
            }
        )
        #expect(docsRow != rootRow)

        // Select ONLY /root/docs/notes.txt and trigger Rename via hooks.onRename.
        view.table.selectRow(docsRow)
        let selectedBefore = try #require(view.table.selectedRecords.first)
        view.hooks.onRename?(selectedBefore.directoryURL, selectedBefore.entry)

        // Inline editor MUST open on the subfolder row, not the root row.
        #expect(view.table.editingRow == docsRow)
        #expect(view.table.activeRenameField?.stringValue == "notes.txt")

        // Commit inline rename through table.onRenameCommit -> renames /root/docs/notes.txt ONLY.
        let docsRenamed = docs.appending(path: "notes-renamed.txt")
        view.table.endInlineRename()
        view.table.onRenameCommit?(selectedBefore, "notes-renamed.txt")

        await eventually {
            FileManager.default.fileExists(atPath: docsRenamed.path)
                && !FileManager.default.fileExists(atPath: docsNotes.path)
        }
        #expect(try Data(contentsOf: rootNotes) == Data("root-content".utf8))
        #expect(try Data(contentsOf: docsRenamed) == Data("docs-content".utf8))

        // Search results MUST refresh automatically to show the renamed file.
        await eventually {
            !view.model.searchState.isRunning
                && (0..<view.model.visibleCount).contains {
                    view.model.record(at: $0).displayName == "notes-renamed.txt"
                }
        }
        #expect(view.model.visibleCount == 2)
        #expect(
            !(0..<view.model.visibleCount).contains {
                FileMutationController.normalizedURLPath(view.model.record(at: $0).url)
                    == FileMutationController.normalizedURLPath(docsNotes)
            }
        )

        // Rename back to notes.txt so both files collide again, then test Cmd+Delete shortcut.
        let renamedRecord = try #require(
            (0..<view.model.visibleCount).first {
                view.model.record(at: $0).displayName == "notes-renamed.txt"
            }.map { view.model.record(at: $0) }
        )
        view.table.onRenameCommit?(renamedRecord, "notes.txt")
        await eventually {
            FileManager.default.fileExists(atPath: docsNotes.path)
                && !view.model.searchState.isRunning
                && view.model.visibleCount == 2
        }

        let docsRowAgain = try #require(
            (0..<view.model.visibleCount).first {
                FileMutationController.normalizedURLPath(view.model.record(at: $0).directoryURL)
                    == FileMutationController.normalizedURLPath(docs)
            }
        )
        view.table.selectRow(docsRowAgain)
        let cmdDelete = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{08}",
                charactersIgnoringModifiers: "\u{08}",
                isARepeat: false,
                keyCode: 51
            )
        )
        view.table.tableView.keyDown(with: cmdDelete)

        // Only /root/docs/notes.txt is trashed; /root/notes.txt stays intact; search refreshes.
        await eventually { !FileManager.default.fileExists(atPath: docsNotes.path) }
        #expect(try Data(contentsOf: rootNotes) == Data("root-content".utf8))
        await eventually { !view.model.searchState.isRunning && view.model.visibleCount == 1 }
        #expect(
            FileMutationController.normalizedURLPath(view.model.record(at: 0).url)
                == FileMutationController.normalizedURLPath(rootNotes)
        )
    }

    @Test func recursiveSearchMultiSelectAcrossSubfoldersMovesCopiesAndTrashesAll() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appending(path: "search-mut-multi-\(UUID().uuidString)", directoryHint: .isDirectory)
        let root = sandbox.appending(path: "root", directoryHint: .isDirectory)
        let dirA = root.appending(path: "a", directoryHint: .isDirectory)
        let dirB = root.appending(path: "b", directoryHint: .isDirectory)
        let copyDest = root.appending(path: "copied", directoryHint: .isDirectory)
        let moveDest = sandbox.appending(path: "moved", directoryHint: .isDirectory)
        let trash = sandbox.appending(path: "trash", directoryHint: .isDirectory)
        for dir in [dirA, dirB, copyDest, moveDest, trash] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fileA = dirA.appending(path: "item-one.txt")
        let fileB = dirB.appending(path: "item-two.txt")
        try Data("from-a".utf8).write(to: fileA)
        try Data("from-b".utf8).write(to: fileB)

        // Pre-populate conflicting files in moveDest (outside root so initial search finds only a/ and b/).
        try Data("old-a".utf8).write(to: moveDest.appending(path: "item-one.txt"))
        try Data("old-b".utf8).write(to: moveDest.appending(path: "item-two.txt"))

        let backend = LocalFileMutations(
            hooks: LocalFileMutations.Hooks(
                hasTrash: { _ in true },
                trashItem: { url in
                    let dest = LocalFileMutations.uniqueAvailableURL(
                        for: trash.appendingPathComponent(url.lastPathComponent),
                        isDirectory: false
                    )
                    try FileManager.default.moveItem(at: url, to: dest)
                    return dest
                }
            )
        )
        let controller = FileMutationController(backend: backend)
        let listing = try LocalFileListing.readDirectory(at: root)
        let view = FileBrowserView(state: .loaded(url: root, listing: listing))
        view.hooks.onStartRecursiveSearch = { url, query in LocalFileSearch.search(in: url, query: query) }
        view.hooks.onLiveRefresh = { url in try? LocalFileListing.readDirectory(at: url) }
        view.attachMutationController(controller)

        var conflictPrompts = 0
        controller.onConflict = { prompt in
            conflictPrompts += 1
            #expect(prompt.remainingCount == 1)
            return .keepBoth(applyToAll: true)
        }

        func selectRecords(matching names: Set<String>) {
            var indexes = IndexSet()
            for row in 0..<view.model.visibleCount
            where names.contains(view.model.record(at: row).displayName) {
                indexes.insert(row)
            }
            view.table.tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        }

        func menuItem(titled title: String) -> MenuItem? {
            view.itemMenuElements(for: view.table.selectedRecords).compactMap { element -> MenuItem? in
                if case .item(let item) = element, item.title == title { return item }
                return nil
            }.first
        }

        // Start real recursive search for "item-".
        view.startRecursiveSearch(query: "item-")
        await eventually { !view.model.searchState.isRunning && view.model.visibleCount == 2 }
        #expect(view.model.visibleCount == 2)

        // 1. Copy to… across two subfolders.
        selectRecords(matching: ["item-one.txt", "item-two.txt"])
        #expect(view.table.selectedRecords.count == 2)
        try #require(menuItem(titled: "Copy to…")).action?()
        let copySheet = try #require(view.activeOverlay as? FileMovePopoverView)
        copySheet.onConfirm?(copyDest)
        await eventually {
            FileManager.default.fileExists(atPath: copyDest.appending(path: "item-one.txt").path)
                && FileManager.default.fileExists(atPath: copyDest.appending(path: "item-two.txt").path)
        }
        #expect(FileManager.default.fileExists(atPath: fileA.path))
        #expect(FileManager.default.fileExists(atPath: fileB.path))
        #expect(try Data(contentsOf: copyDest.appending(path: "item-one.txt")) == Data("from-a".utf8))
        #expect(try Data(contentsOf: copyDest.appending(path: "item-two.txt")) == Data("from-b".utf8))

        // Wait for refresh, then select ONLY the originals in /a and /b.
        await eventually { !view.model.searchState.isRunning && view.model.visibleCount == 4 }
        #expect(view.model.visibleCount == 4)
        var origIndexes = IndexSet()
        for row in 0..<view.model.visibleCount {
            let dir = FileMutationController.normalizedURLPath(view.model.record(at: row).directoryURL)
            if dir == FileMutationController.normalizedURLPath(dirA)
                || dir == FileMutationController.normalizedURLPath(dirB)
            {
                origIndexes.insert(row)
            }
        }
        #expect(origIndexes.count == 2)
        view.table.tableView.selectRowIndexes(origIndexes, byExtendingSelection: false)

        // 2. Move to… across two subfolders with apply-to-all conflict resolution.
        try #require(menuItem(titled: "Move to…")).action?()
        let moveSheet = try #require(view.activeOverlay as? FileMovePopoverView)
        moveSheet.onConfirm?(moveDest)
        await eventually {
            !FileManager.default.fileExists(atPath: fileA.path)
                && !FileManager.default.fileExists(atPath: fileB.path)
        }
        #expect(conflictPrompts == 1)
        #expect(try Data(contentsOf: moveDest.appending(path: "item-one.txt")) == Data("old-a".utf8))
        #expect(try Data(contentsOf: moveDest.appending(path: "item-one 2.txt")) == Data("from-a".utf8))
        #expect(try Data(contentsOf: moveDest.appending(path: "item-two.txt")) == Data("old-b".utf8))
        #expect(try Data(contentsOf: moveDest.appending(path: "item-two 2.txt")) == Data("from-b".utf8))
        await eventually { !view.model.searchState.isRunning && view.model.visibleCount == 2 }
        #expect(view.model.visibleCount == 2)

        // 3. Undo restores both files to /a and /b and refreshes search results.
        let undone = await controller.undo()
        #expect(undone)
        #expect(try Data(contentsOf: fileA) == Data("from-a".utf8))
        #expect(try Data(contentsOf: fileB) == Data("from-b".utf8))
        await eventually { !view.model.searchState.isRunning && view.model.visibleCount == 4 }
        #expect(view.model.visibleCount == 4)

        // 4. Trash across two subfolders removes BOTH files and refreshes search results.
        var trashIndexes = IndexSet()
        for row in 0..<view.model.visibleCount {
            let dir = FileMutationController.normalizedURLPath(view.model.record(at: row).directoryURL)
            if dir == FileMutationController.normalizedURLPath(dirA)
                || dir == FileMutationController.normalizedURLPath(dirB)
            {
                trashIndexes.insert(row)
            }
        }
        #expect(trashIndexes.count == 2)
        view.table.tableView.selectRowIndexes(trashIndexes, byExtendingSelection: false)
        try #require(menuItem(titled: "Move to Trash")).action?()
        await eventually {
            !FileManager.default.fileExists(atPath: fileA.path)
                && !FileManager.default.fileExists(atPath: fileB.path)
        }
        await eventually {
            !view.model.searchState.isRunning && view.model.visibleCount == 2
        }
        #expect(view.model.visibleCount == 2)
    }
}
