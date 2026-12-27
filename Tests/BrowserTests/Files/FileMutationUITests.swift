import AppKit
import Foundation
import Interface
import Networking
import Testing
import Web

@testable import Browser

@MainActor
struct FileMutationUITests {
    private func makeTempDir(_ label: String = "ui-mut") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "browser-\(label)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedBackend(root: URL, hasTrash: Bool = true) -> LocalFileMutations {
        let trashDir = root.appending(path: ".test-trash", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        return LocalFileMutations(
            hooks: LocalFileMutations.Hooks(
                hasTrash: { _ in hasTrash },
                trashItem: { url in
                    let base = trashDir.appendingPathComponent(url.lastPathComponent)
                    let isDir =
                        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    let dest = LocalFileMutations.uniqueAvailableURL(for: base, isDirectory: isDir)
                    try FileManager.default.moveItem(at: url, to: dest)
                    return dest
                }
            )
        )
    }

    @Test func applyToAllResolvesRemainingConflictsInBatch() async throws {
        let root = try makeTempDir("apply-all")
        defer { try? FileManager.default.removeItem(at: root) }
        let dest = root.appending(path: "dest", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let names = ["a.txt", "b.txt", "c.txt"]
        var entries: [FileListing.Entry] = []
        for name in names {
            try Data("new-\(name)".utf8).write(to: root.appending(path: name))
            try Data("old-\(name)".utf8).write(to: dest.appending(path: name))
            if let entry = LocalFileListing.entry(at: root.appending(path: name)) {
                entries.append(entry)
            }
        }

        let controller = FileMutationController(backend: makeIsolatedBackend(root: root))
        var promptCount = 0
        controller.onConflict = { prompt in
            promptCount += 1
            #expect(prompt.remainingCount == 2)
            return .keepBoth(applyToAll: true)
        }

        let ok = await controller.move(entries: entries, from: root, to: dest)
        #expect(ok)
        #expect(promptCount == 1)
        for name in names {
            let stem = name.replacingOccurrences(of: ".txt", with: "")
            #expect(try Data(contentsOf: dest.appending(path: name)) == Data("old-\(name)".utf8))
            #expect(try Data(contentsOf: dest.appending(path: "\(stem) 2.txt")) == Data("new-\(name)".utf8))
        }
    }

    @Test func diskWithoutTrashAsksBeforePermanentDelete() async throws {
        let root = try makeTempDir("no-trash-ui")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "usb.dat")
        try Data("bytes".utf8).write(to: file)
        let entry = try #require(LocalFileListing.entry(at: file))

        let controller = FileMutationController(backend: makeIsolatedBackend(root: root, hasTrash: false))
        var asked = false
        controller.onConfirmPermanentDelete = { items in
            asked = true
            #expect(items.count == 1)
            return false  // User cancels
        }
        #expect(await controller.trashOrDelete(entries: [entry], in: root) == false)
        #expect(asked)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Confirm deletes permanently and leaves undo stack empty.
        controller.onConfirmPermanentDelete = { _ in true }
        #expect(await controller.trashOrDelete(entries: [entry], in: root) == true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!controller.canUndo)
    }

    @Test func duplicateHasNoCmdDAndRefusedActionsRespectVerdictTable() throws {
        let url = URL(fileURLWithPath: "/tmp/demo/", isDirectory: true)
        let place = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        let refusedEntry = FileListing.Entry(
            name: Data("locked.txt".utf8),
            kind: .file,
            size: 128,
            access: FileAccess(allowed: .open, refused: [.rename, .delete], refusedBy: .disk)
        )
        let view = FileBrowserView(
            state: .loaded(url: url, listing: FileListing([refusedEntry], place: place))
        )
        view.attachMutationController(FileMutationController(backend: LocalFileMutations()))

        let items = view.itemMenuElements(for: [view.model.record(at: 0)]).compactMap { el -> MenuItem? in
            if case .item(let item) = el { return item }
            return nil
        }

        // Duplicate has NO shortcut (Cmd-D belongs to Bookmarks).
        let duplicateItem = try #require(items.first { $0.title == "Duplicate" })
        #expect(duplicateItem.shortcut == nil)

        // Refused actions are greyed out in menus with "Not allowed"...
        #expect(items.contains { $0.title == "Rename" && !$0.isEnabled && $0.trailing == "Not allowed" })
        #expect(
            items.contains { $0.title == "Move to Trash" && !$0.isEnabled && $0.trailing == "Not allowed" }
        )

        // ...and hidden in the bottom bar!
        let bar = view.model.bottomBarActions(
            for: [view.model.record(at: 0)],
            detailsOpen: false,
            hooks: view.hooks
        )
        #expect(!bar.contains { $0.id == .rename })
        #expect(!bar.contains { $0.id == .trash })
    }

    @Test func renameSplitNameMatchesFinderSelectionRules() {
        #expect(FileBrowserModel.splitName("notes.md", isDirectory: false) == ("notes", "md"))
        #expect(FileBrowserModel.splitName("archive.tar.gz", isDirectory: false) == ("archive.tar", "gz"))
        #expect(FileBrowserModel.splitName("folder.v2", isDirectory: true) == ("folder.v2", ""))
        #expect(FileBrowserModel.splitName(".gitignore", isDirectory: false) == (".gitignore", ""))
        #expect(FileBrowserModel.splitName("Makefile", isDirectory: false) == ("Makefile", ""))
    }

    @Test func webPagesAndAutomationCannotInvokeAnswerOrReadFileChanges() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let forbidden = ["FileChange", "FileMutationBackend", "LocalFileMutations", "FileMutationController"]
        for relative in ["Sources/Web", "Sources/Browser/Automation"] {
            let dir = repoRoot.appending(path: relative)
            let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
            while let fileURL = enumerator?.nextObject() as? URL {
                guard fileURL.pathExtension == "swift" else { continue }
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                for token in forbidden {
                    #expect(
                        !text.contains(token),
                        "\(fileURL.lastPathComponent) must not expose \(token) to web pages or automation"
                    )
                }
            }
        }
    }

    @Test func captureFileMutationScreenshotsIfRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["BROWSER_CAPTURE_FILES_2078"],
            !outputDir.isEmpty
        else { return }

        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let root = try makeTempDir("capture")
        defer { try? FileManager.default.removeItem(at: root) }
        let reports = root.appending(path: "reports", directoryHint: .isDirectory)
        let captures = root.appending(path: "captures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        try Data("hello world".utf8).write(to: root.appending(path: "notes.md"))
        try Data("report data".utf8).write(to: root.appending(path: "baseline.json"))
        try Data("build output".utf8).write(to: root.appending(path: "build.log"))
        try Data(repeating: 1, count: 14_000).write(to: reports.appending(path: "notes.md"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3600)],
            ofItemAtPath: reports.appending(path: "notes.md").path
        )
        try Data(repeating: 2, count: 9_000).write(to: root.appending(path: "notes.md"))

        let listing = try LocalFileListing.readDirectory(at: root)
        let controller = FileMutationController(backend: makeIsolatedBackend(root: root))

        func render(_ view: FileBrowserView, scheme: Scheme, name: String) throws {
            let size = NSSize(width: 1120, height: 680)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let theme = Theme.resolve(scheme: scheme, accent: .blue)
            window.appearance = scheme.appearance
            let rootView = ThemeRoot(accent: .blue, frame: NSRect(origin: .zero, size: size))
            view.frame = rootView.bounds
            rootView.addSubview(view)
            window.contentView = rootView
            rootView.adopt(theme)
            rootView.layoutSubtreeIfNeeded()
            rootView.displayIfNeeded()
            let rep = try #require(rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds))
            rootView.cacheDisplay(in: rootView.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: outURL.appending(path: name))
            window.orderOut(nil)
        }

        // 1. Inline rename (dark & light)
        let renameView = FileBrowserView(state: .loaded(url: root, listing: listing))
        renameView.attachMutationController(controller)
        renameView.frame = NSRect(x: 0, y: 0, width: 1120, height: 680)
        renameView.layoutSubtreeIfNeeded()
        renameView.beginInlineRename(forName: Data("notes.md".utf8))
        try render(renameView, scheme: .dark, name: "files-rename-dark.png")
        try render(renameView, scheme: .light, name: "files-rename-light.png")

        // 2. Conflict sheet (dark)
        let conflictView = FileBrowserView(state: .loaded(url: root, listing: listing))
        conflictView.attachMutationController(controller)
        let incoming = try #require(LocalFileListing.entry(at: root.appending(path: "notes.md")))
        let existing = try #require(LocalFileListing.entry(at: reports.appending(path: "notes.md")))
        let conflictSheet = FileConflictOverlayView(
            prompt: FileConflictPrompt(
                verb: "Move",
                itemName: "notes.md",
                destinationName: "reports",
                incoming: incoming,
                existing: existing,
                remainingCount: 2
            )
        )
        conflictView.mountOverlay(conflictSheet)
        try render(conflictView, scheme: .dark, name: "files-conflict-dark.png")

        // 3. Move popover (light)
        let moveView = FileBrowserView(state: .loaded(url: root, listing: listing))
        moveView.attachMutationController(controller)
        let moveRows = [
            FileDestinationRow(
                url: root.deletingLastPathComponent(),
                name: "Projects",
                depth: 0,
                badge: nil,
                isDisabled: false
            ),
            FileDestinationRow(
                url: root,
                name: root.lastPathComponent,
                depth: 1,
                badge: "Here now",
                isDisabled: true
            ),
            FileDestinationRow(url: captures, name: "captures", depth: 2, badge: nil, isDisabled: false),
            FileDestinationRow(
                url: reports,
                name: "reports",
                depth: 2,
                badge: "Used last",
                isDisabled: false
            ),
        ]
        let moveSheet = FileMovePopoverView(
            verb: "Move",
            itemCount: 2,
            itemName: nil,
            currentFolder: root,
            disablingSources: [],
            loadRows: { _ in moveRows }
        )
        moveSheet.setRowsForDisplay(moveRows)
        moveView.mountOverlay(moveSheet)
        try render(moveView, scheme: .light, name: "files-move-light.png")
    }

    @Test func inlineRenameCentersFieldVerticallyAndAlignsHorizontallyWithRowLabel() throws {
        let root = try makeTempDir("rename-align")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("hello".utf8).write(to: root.appending(path: "notes.md"))
        try Data("world".utf8).write(to: root.appending(path: "alpha.txt"))
        let listing = try LocalFileListing.readDirectory(at: root)

        let size = NSSize(width: 960, height: 480)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }

        let rootView = ThemeRoot(accent: .blue, frame: NSRect(origin: .zero, size: size))
        let view = FileBrowserView(state: .loaded(url: root, listing: listing))
        view.frame = rootView.bounds
        rootView.addSubview(view)
        window.contentView = rootView
        rootView.adopt(Theme.resolve(scheme: .dark, accent: .blue))
        rootView.layoutSubtreeIfNeeded()

        // Capture the label X origin of a sibling row before editing.
        let siblingRow = try #require(
            (0..<view.model.visibleCount).first { view.model.record(at: $0).displayName == "alpha.txt" }
        )
        let siblingCell = try #require(
            view.table.tableView.view(atColumn: 0, row: siblingRow, makeIfNecessary: true)
        )
        let siblingLabel = try #require(
            siblingCell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "alpha.txt" }
        )
        let expectedTextX = siblingLabel.frame.minX

        #expect(view.beginInlineRename(forName: Data("notes.md".utf8)))
        let field = try #require(view.table.activeRenameField)
        let box = try #require(field.superview)
        let cell = try #require(box.superview)
        rootView.layoutSubtreeIfNeeded()

        #expect(field.accessibilityIdentifier() == "file-rename-field")
        #expect(box.frame.height == 24)
        #expect(abs(field.frame.midY - box.bounds.midY) <= 0.5)
        let fieldOriginInCell = field.convert(NSPoint.zero, to: cell)
        #expect(fieldOriginInCell.x == expectedTextX)
        #expect(field.currentEditor()?.selectedRange == NSRange(location: 0, length: 5))

        // Theme switch updates rename chrome and text color.
        let lightTheme = Theme.resolve(scheme: .light, accent: .blue)
        window.appearance = lightTheme.scheme.appearance
        rootView.adopt(lightTheme)
        view.refresh()
        let lightStyle = FileBrowserStyle(lightTheme)
        #expect(field.textColor == lightStyle.text.nsColor)
        #expect(box.layer?.backgroundColor == lightStyle.field.cgColor)
        #expect(box.layer?.borderColor == lightStyle.accent.cgColor)
    }

    @Test func breadcrumbLayoutCollapsesMiddleSegmentsWhenOverflowing() {
        // Short path fits completely with no overflow button.
        let short = BreadcrumbLayout.compute(
            naturalWidths: [55, 60, 70],
            overflowButtonWidth: 28,
            maxWidth: 400
        )
        #expect(short.collapsedRange.isEmpty)
        #expect(short.overflowX == nil)
        #expect(short.visibleCrumbs.map(\.index) == [0, 1, 2])
        let expectedShortTotal: CGFloat = 55 + 14 + 60 + 14 + 70
        #expect(short.totalWidth == expectedShortTotal)

        // Deep 7-segment path collapses middle segments while keeping root + full-width tail segments.
        // Prefix `58 + 14 + 28 + 14 = 114`; segments `[6]=190`, `[5]=+42 (346)`, `[4]=+52 (398)`.
        let deepWidths: [CGFloat] = [58, 60, 42, 70, 38, 28, 190]
        let deep = BreadcrumbLayout.compute(
            naturalWidths: deepWidths,
            overflowButtonWidth: 28,
            maxWidth: 390
        )
        #expect(deep.totalWidth <= 390)
        #expect(deep.visibleCrumbs.first?.index == 0)
        #expect(deep.visibleCrumbs.last?.index == 6)
        #expect(deep.collapsedRange == 1..<5)
        #expect(deep.visibleCrumbs.map(\.index) == [0, 5, 6])
        #expect(deep.overflowX != nil)
        #expect(deep.separatorXs.count == deep.visibleCrumbs.count)

        let deepExpanded = BreadcrumbLayout.compute(
            naturalWidths: deepWidths,
            overflowButtonWidth: 28,
            maxWidth: 400
        )
        #expect(deepExpanded.collapsedRange == 1..<4)
        #expect(deepExpanded.visibleCrumbs.map(\.index) == [0, 4, 5, 6])

        // Narrow budget still keeps root + overflow + truncated last within maxWidth.
        let tight = BreadcrumbLayout.compute(
            naturalWidths: deepWidths,
            overflowButtonWidth: 28,
            maxWidth: 220
        )
        #expect(tight.totalWidth <= 220)
        #expect(tight.visibleCrumbs.map(\.index) == [0, 6])
        #expect(tight.collapsedRange == 1..<6)
        let lastPlacement = tight.visibleCrumbs.last!
        #expect(lastPlacement.width < deepWidths[6])
        #expect(lastPlacement.x + lastPlacement.width <= 220)
    }

    @Test func deepBreadcrumbsExposeCollapsedFoldersInOrderAndNavigateOnSelection() throws {
        func findView(id: String, in root: NSView) -> NSView? {
            if root.accessibilityIdentifier() == id { return root }
            for child in root.subviews {
                if let match = findView(id: id, in: child) { return match }
            }
            return nil
        }

        // Short path has no overflow button.
        let shortURL = URL(fileURLWithPath: "/Users/demo/", isDirectory: true)
        let shortView = FileBrowserView(state: .loaded(url: shortURL, listing: FileListing([])))
        shortView.frame = NSRect(x: 0, y: 0, width: 900, height: 480)
        shortView.layoutSubtreeIfNeeded()
        let shortOverflow = try #require(findView(id: "file-crumb-overflow", in: shortView))
        #expect(shortOverflow.isHidden)
        #expect(shortView.collapsedBreadcrumbs.isEmpty)
        #expect(shortView.breadcrumbOverflowMenuElements().isEmpty)

        // Deep 7-segment path collapses middle segments into the `…` button without touching searchField.
        let deepURL = URL(
            fileURLWithPath: "/alpha/beta/gamma/delta/epsilon/output-folder/",
            isDirectory: true
        )
        let deepView = FileBrowserView(state: .loaded(url: deepURL, listing: FileListing([])))
        let crumbs = deepView.model.state.breadcrumbs()
        #expect(crumbs.count == 7)
        deepView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        deepView.layoutSubtreeIfNeeded()

        let overflow = try #require(findView(id: "file-crumb-overflow", in: deepView))
        #expect(!overflow.isHidden)
        #expect(overflow.accessibilityLabel() == "More parent folders")

        let breadcrumbBar = try #require(findView(id: "file-breadcrumbs", in: deepView))
        #expect(breadcrumbBar.frame.maxX <= deepView.searchField.frame.minX)

        // Root and current folder stay visible.
        let rootCrumb = try #require(findView(id: "file-crumb-0", in: deepView))
        let lastCrumb = try #require(findView(id: "file-crumb-\(crumbs.count - 1)", in: deepView))
        #expect(!rootCrumb.isHidden)
        #expect(!lastCrumb.isHidden)

        // Overflow menu lists every collapsed parent folder in order with folder icon and navigates on pick.
        let expectedCollapsed = Array(crumbs[deepView.currentBreadcrumbLayout.collapsedRange])
        #expect(!expectedCollapsed.isEmpty)
        let menuItems = deepView.breadcrumbOverflowMenuElements().compactMap { el -> MenuItem? in
            if case .item(let item) = el { return item }
            return nil
        }
        #expect(menuItems.map(\.title) == expectedCollapsed.map(\.label))
        #expect(menuItems.allSatisfy { $0.leading == .icon(.folder) })

        var navigated: URL?
        deepView.hooks.onNavigate = { navigated = $0 }
        let pickIndex = menuItems.count - 1
        menuItems[pickIndex].action?()
        #expect(navigated == expectedCollapsed[pickIndex].url)
    }

    @Test func remoteURLsResolveWithoutFileURLAssumptionsAndRefusalsShowServerWords() async throws {
        let folderURL = try #require(URL(string: "ftpes://files.example.test/clients/"))
        let addr = try #require(FileServerAddress(folderURL))
        let place = FilePlace.server(
            addr,
            account: "studio",
            offers: [.list, .open, .download, .upload, .newFolder, .rename, .move, .delete, .reportAccess],
            isEncrypted: true
        )
        let entry = FileListing.Entry(
            name: Data("brief.pdf".utf8),
            kind: .file,
            size: 820_000,
            access: FileAccess(allowed: [.open, .rename], refused: [.replace, .delete], refusedBy: .account)
        )
        let subfolder = FileListing.Entry(name: Data("archive".utf8), kind: .directory)

        // itemURL & childURL keep remote scheme/host instead of converting to file://.
        let resolved = FileMutationController.itemURL(for: entry, in: folderURL, place: place)
        #expect(resolved.scheme == "ftpes")
        #expect(resolved.host == "files.example.test")
        #expect(resolved.path == "/clients/brief.pdf")

        let stubBackend = StubRemoteBackend(subfolders: [
            try #require(place.entryURL(for: subfolder, in: folderURL))
        ])
        let controller = FileMutationController(backend: stubBackend, place: place)
        let rows = await controller.destinationRows(
            around: folderURL,
            searchQuery: "",
            disablingSources: []
        )
        #expect(rows.contains { $0.name == "clients" && $0.badge == "Here now" && $0.isDisabled })
        #expect(rows.contains { $0.name == "archive" && $0.url.scheme == "ftpes" })
        #expect(rows.allSatisfy { $0.url.scheme == "ftpes" })

        // Live server refusal overrides perm and shows the server's exact words in menu & Details.
        let view = FileBrowserView(
            state: .loaded(
                url: folderURL,
                listing: FileListing(
                    [entry],
                    access: FileAccess(allowed: [.open, .list, .addFiles], refused: [.addFolders]),
                    place: place
                )
            )
        )
        view.attachMutationController(controller)
        view.applySessionRefusals([.rename: "550 Rename disabled here"])

        let menuItems = view.itemMenuElements(for: [view.model.record(at: 0)]).compactMap { el -> MenuItem? in
            if case .item(let item) = el { return item }
            return nil
        }
        #expect(
            menuItems.contains {
                $0.title == "Rename" && !$0.isEnabled && $0.trailing == "550 Rename disabled here"
            }
        )
        #expect(
            menuItems.contains { $0.title == "Delete…" && !$0.isEnabled && $0.trailing == "Not allowed" }
        )
        let caps = view.model.capabilityRows(for: entry)
        #expect(
            caps.contains {
                $0.label == "Rename" && $0.verdict == .refused("550 Rename disabled here")
                    && $0.detail == "550 Rename disabled here"
            }
        )
        let bar = view.model.bottomBarActions(
            for: [view.model.record(at: 0)],
            detailsOpen: false,
            hooks: view.hooks
        )
        #expect(!bar.contains { $0.id == .rename })
        #expect(!bar.contains { $0.id == .delete })

        // Server delete confirmation sheet reports no Trash.
        let sheet = FileDeleteConfirmOverlayView(
            items: [subfolder, entry],
            host: place.serverHost
        )
        #expect(sheet.accessibilityIdentifier() == "file-delete-confirm")
    }

    @Test func captureRemoteFileOpsScreenshotsIfRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["BROWSER_CAPTURE_FILES_2079"],
            !outputDir.isEmpty
        else { return }
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        func render(_ view: FileBrowserView, scheme: Scheme, name: String) throws {
            let size = NSSize(width: 1120, height: 680)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let theme = Theme.resolve(scheme: scheme, accent: .blue)
            window.appearance = scheme.appearance
            let rootView = ThemeRoot(accent: .blue, frame: NSRect(origin: .zero, size: size))
            view.frame = rootView.bounds
            rootView.addSubview(view)
            window.contentView = rootView
            rootView.adopt(theme)
            rootView.layoutSubtreeIfNeeded()
            rootView.displayIfNeeded()
            let rep = try #require(rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds))
            rootView.cacheDisplay(in: rootView.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: outURL.appending(path: name))
            window.orderOut(nil)
        }

        let sftpURL = try #require(URL(string: "sftp://files.example.org/srv/www/releases/"))
        let sftpAddr = try #require(FileServerAddress(sftpURL))
        let sftpPlace = FilePlace.server(
            sftpAddr,
            account: "deploy",
            offers: [
                .list, .open, .download, .upload, .newFolder, .rename, .move, .delete, .changePermissions,
            ],
            isEncrypted: true
        )
        let dirEntry = FileListing.Entry(
            name: Data("2.3".utf8),
            kind: .directory,
            mode: 0o755,
            owner: "deploy"
        )
        let zipEntry = FileListing.Entry(
            name: Data("release-2.4.0.zip".utf8),
            kind: .file,
            size: 41_000_000,
            mode: 0o644,
            owner: "deploy"
        )
        let deleteView = FileBrowserView(
            state: .loaded(
                url: sftpURL,
                listing: FileListing(
                    [
                        dirEntry,
                        FileListing.Entry(
                            name: Data("2.4".utf8),
                            kind: .directory,
                            mode: 0o755,
                            owner: "deploy"
                        ),
                        zipEntry,
                    ],
                    place: sftpPlace,
                    freeSpace: 212_000_000_000
                )
            )
        )
        deleteView.mountOverlay(
            FileDeleteConfirmOverlayView(items: [dirEntry, zipEntry], host: sftpPlace.serverHost)
        )
        try render(deleteView, scheme: .light, name: "files-delete-light.png")

        let ftpURL = try #require(URL(string: "ftpes://ftp.example.com/clients/"))
        let ftpAddr = try #require(FileServerAddress(ftpURL))
        let ftpPlace = FilePlace.server(
            ftpAddr,
            account: "studio",
            offers: [.list, .open, .download, .upload, .newFolder, .rename, .move, .delete, .reportAccess],
            isEncrypted: true
        )
        let refusedFile = FileListing.Entry(
            name: Data("brief.pdf".utf8),
            kind: .file,
            size: 820_000,
            mode: 0o644,
            owner: "studio",
            access: FileAccess(allowed: [.open, .rename], refused: [.replace, .delete], refusedBy: .account)
        )
        let detailsView = FileBrowserView(
            state: .loaded(
                url: ftpURL,
                listing: FileListing(
                    [refusedFile],
                    access: FileAccess(allowed: [.open, .list, .addFiles], refused: [.addFolders]),
                    place: ftpPlace
                )
            )
        )
        detailsView.attachMutationController(
            FileMutationController(backend: StubRemoteBackend(), place: ftpPlace)
        )
        detailsView.applySessionRefusals([.rename: "Rename refused"])
        detailsView.table.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        detailsView.toggleDetails()
        try render(detailsView, scheme: .light, name: "files-details-refusal-light.png")
    }
}

private struct StubRemoteBackend: FileMutationBackend {
    var subfolders: [URL] = []

    func perform(_ change: FileChange) async -> FileChangeResult {
        .done(undo: nil)
    }

    func listSubfolders(in url: URL) async -> [URL] {
        subfolders
    }
}
