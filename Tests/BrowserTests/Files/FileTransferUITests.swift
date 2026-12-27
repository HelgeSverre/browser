import AppKit
import Foundation
import Interface
import Networking
import Testing
import Workspace

@testable import Browser

@MainActor
struct FileTransferUITests {
    @Test func downloadListTracksUploadsAndCopiesWithProgressStopAndRetry() async throws {
        _ = NSApplication.shared
        let downloads = DownloadList()
        let button = IconButton(.download, label: "Downloads", size: .toolbar)
        let panel = DownloadsPanel(downloads: downloads, button: button)
        _ = panel

        var attempt = 0
        var stopped = false
        var activeContinuation: AsyncStream<FileTransferState>.Continuation?

        func makeUploadTransfer() -> ManagedFileTransfer {
            attempt += 1
            let currentAttempt = attempt
            let (stream, continuation) = AsyncStream<FileTransferState>.makeStream()
            activeContinuation = continuation
            return ManagedFileTransfer(
                kind: .upload,
                title: "release-2.4.1.zip",
                destinationLabel: "files.example.org",
                tab: TabID(),
                totalBytes: 43_000_000,
                updates: stream,
                cancel: {
                    stopped = true
                    continuation.yield(.cancelled(summary: "Cancelled"))
                    continuation.finish()
                },
                retry: {
                    makeUploadTransfer()
                }
            )
        }

        let uploadID = downloads.add(makeUploadTransfer())
        activeContinuation?.yield(
            .active(
                bytes: 18_000_000,
                total: 43_000_000,
                itemsDone: 0,
                itemsTotal: 1,
                detail: "files.example.org"
            )
        )
        try? await Task.sleep(for: .milliseconds(30))
        #expect(downloads.hasActiveDownloads)
        #expect(button.isOn)

        // Cancel stops active upload cleanly.
        downloads.cancel(uploadID)
        await downloads.waitForCompletion(of: uploadID)
        #expect(stopped)
        #expect(!downloads.hasActiveDownloads)
        if case .cancelled = downloads.entries.first(where: { $0.id == uploadID })?.transferState {
            // OK
        } else {
            Issue.record("Expected cancelled state")
        }

        // Retry starts a fresh attempt in place.
        #expect(downloads.retry(uploadID))
        #expect(attempt == 2)
        #expect(downloads.hasActiveDownloads)
        activeContinuation?.yield(
            .completed(destination: nil, bytes: 43_000_000, summary: "Uploaded, 43 MB")
        )
        activeContinuation?.finish()
        await downloads.waitForCompletion(of: uploadID)
        #expect(!downloads.hasActiveDownloads)

        // Cross-disk copy also appears in DownloadList alongside uploads and downloads.
        let (copyStream, copyCont) = AsyncStream<FileTransferState>.makeStream()
        let copyID = downloads.add(
            ManagedFileTransfer(
                kind: .copy,
                title: "backup.tar",
                destinationLabel: "archive.example.org",
                tab: TabID(),
                totalBytes: 10_000,
                updates: copyStream,
                cancel: {
                    copyCont.yield(.cancelled(summary: "Cancelled"))
                    copyCont.finish()
                }
            )
        )
        copyCont.yield(.completed(destination: nil, bytes: 10_000, summary: "Uploaded, 10 KB"))
        copyCont.finish()
        await downloads.waitForCompletion(of: copyID)
        #expect(downloads.entries.count == 2)
        #expect(downloads.entries.contains { $0.kind == .upload })
        #expect(downloads.entries.contains { $0.kind == .copy })
    }

    @Test func dropOverlayShowsOnRemoteUploadAndAddOnlyOmitsReplaceRenameDelete() throws {
        let addr = try #require(FileServerAddress(URL(string: "sftp://files.example.org/srv/www/releases/")!))
        let folderURL = try #require(addr.url)
        let place = FilePlace.server(
            addr,
            account: "deploy",
            offers: FileServerCapabilities(sftpVersion: 3, extensions: [:]).fileActions,
            isEncrypted: true
        )
        let fileEntry = FileListing.Entry(
            name: Data("release.zip".utf8),
            kind: .file,
            size: 41_000_000
        )
        let dirEntry = FileListing.Entry(
            name: Data("2.4".utf8),
            kind: .directory
        )
        let view = FileBrowserView(
            state: .loaded(url: folderURL, listing: FileListing([dirEntry, fileEntry], place: place))
        )

        // Drop overlay displays "Upload 3 items to releases" matching FilesDrop.png.
        view.setDropOverlayVisible(true, itemCount: 3)
        #expect(view.isDropOverlayVisible)
        #expect(view.dropOverlayMessage == "Upload 3 items to releases")
        view.setDropOverlayVisible(false)
        #expect(!view.isDropOverlayVisible)

        // Folder selection enables Download in the item context menu.
        let dirMenu = view.itemMenuElements(for: [view.model.record(at: 0)]).compactMap { el -> MenuItem? in
            if case .item(let item) = el { return item }
            return nil
        }
        #expect(dirMenu.contains { $0.title == "Download" && $0.isEnabled })

        // Add-only folder (perm=elc) accepts uploads and offers NO replace, rename, or delete.
        let ftpAddr = try #require(FileServerAddress(URL(string: "ftp://files.example.org/inbox/")!))
        let ftpURL = try #require(ftpAddr.url)
        let ftpPlace = FilePlace.server(
            ftpAddr,
            account: "guest",
            offers: FileServerCapabilities(ftpFeaturesReply: "211-Features\n MLST type*;perm*;\n211 End")
                .fileActions,
            isEncrypted: false
        )
        let addOnlyDirAccess = FileAccess(
            allowed: [.open, .list, .addFiles],
            refused: [.addFolders, .removeItems, .rename, .delete],
            refusedBy: .account
        )
        let addOnlyFileAccess = FileAccess(
            allowed: [.open],
            refused: [.replace, .rename, .delete],
            refusedBy: .account
        )
        let addOnlyEntry = FileListing.Entry(
            name: Data("dropped.txt".utf8),
            kind: .file,
            size: 120,
            access: addOnlyFileAccess
        )
        let addOnlyView = FileBrowserView(
            state: .loaded(
                url: ftpURL,
                listing: FileListing([addOnlyEntry], access: addOnlyDirAccess, place: ftpPlace)
            )
        )
        addOnlyView.hooks.onUploadFiles = { _ in }
        addOnlyView.hooks.onRename = { _, _ in }
        addOnlyView.hooks.onDelete = { _, _ in }
        addOnlyView.hooks.onReplace = { _, _ in }

        #expect(addOnlyView.model.verdict(for: .upload, on: nil).isUsable)
        let folderMenu = addOnlyView.folderMenuElements().compactMap { el -> MenuItem? in
            if case .item(let item) = el { return item }
            return nil
        }
        #expect(folderMenu.contains { $0.title == "Upload files…" && $0.isEnabled })

        let itemMenu = addOnlyView.itemMenuElements(for: [addOnlyView.model.record(at: 0)]).compactMap {
            el -> MenuItem? in
            if case .item(let item) = el { return item }
            return nil
        }
        #expect(itemMenu.contains { $0.title == "Replace…" && !$0.isEnabled })
        #expect(itemMenu.contains { $0.title == "Rename" && !$0.isEnabled })
        #expect(itemMenu.contains { $0.title == "Delete…" && !$0.isEnabled })
        #expect(
            addOnlyView.model.bottomBarActions(
                for: [addOnlyView.model.record(at: 0)],
                detailsOpen: false,
                hooks: addOnlyView.hooks
            )
            .allSatisfy { $0.id != .rename && $0.id != .delete }
        )

        // Conflict sheet hides Replace when allowsReplace == false (add-only folder).
        let conflict = FileConflictOverlayView(
            prompt: FileConflictPrompt(
                verb: "Upload",
                itemName: "dropped.txt",
                destinationName: "inbox",
                incoming: addOnlyEntry,
                existing: addOnlyEntry,
                remainingCount: 0,
                allowsReplace: false
            )
        )
        func findButton(_ view: NSView, id: String) -> NSView? {
            if view.accessibilityIdentifier() == id { return view }
            for sub in view.subviews {
                if let hit = findButton(sub, id: id) { return hit }
            }
            return nil
        }
        #expect(findButton(conflict, id: "file-conflict-replace")?.isHidden == true)
    }

    @Test func renderTransferScreenshotsIfRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["CAPTURE_FILE_TRANSFER_SCREENSHOTS"] else {
            return
        }
        _ = NSApplication.shared
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let addr = try #require(FileServerAddress(URL(string: "sftp://files.example.org/srv/www/releases/")!))
        let folderURL = try #require(addr.url)
        let place = FilePlace.server(
            addr,
            account: "deploy",
            offers: FileServerCapabilities(sftpVersion: 3, extensions: ["statvfs@openssh.com": "2"])
                .fileActions,
            isEncrypted: true
        )
        let entries: [FileListing.Entry] = [
            FileListing.Entry(
                name: Data("2.3".utf8),
                kind: .directory,
                modified: .instant(Date(timeIntervalSince1970: 1_794_472_200)),
                mode: 0o755,
                owner: "deploy"
            ),
            FileListing.Entry(
                name: Data("2.4".utf8),
                kind: .directory,
                modified: .instant(Date(timeIntervalSince1970: 1_797_606_720)),
                mode: 0o755,
                owner: "deploy"
            ),
            FileListing.Entry(
                name: Data("nightly".utf8),
                kind: .directory,
                modified: .instant(Date(timeIntervalSince1970: 1_797_649_200)),
                mode: 0o775,
                owner: "ci"
            ),
            FileListing.Entry(
                name: Data("CHANGELOG.md".utf8),
                kind: .file,
                size: 48_000,
                modified: .instant(Date(timeIntervalSince1970: 1_797_606_720)),
                mode: 0o644,
                owner: "deploy"
            ),
            FileListing.Entry(
                name: Data("index.html".utf8),
                kind: .file,
                size: 11_000,
                modified: .instant(Date(timeIntervalSince1970: 1_797_606_900)),
                mode: 0o644,
                owner: "deploy"
            ),
            FileListing.Entry(
                name: Data("release-2.4.0.zip".utf8),
                kind: .file,
                size: 41_000_000,
                modified: .instant(Date(timeIntervalSince1970: 1_797_606_600)),
                mode: 0o644,
                owner: "deploy"
            ),
            FileListing.Entry(
                name: Data("SHA256SUMS".utf8),
                kind: .file,
                size: 2_000,
                modified: .instant(Date(timeIntervalSince1970: 1_797_606_840)),
                mode: 0o644,
                owner: "deploy"
            ),
        ]

        // 1. Light mode Drop overlay (FilesDrop.png)
        let dropWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        dropWindow.appearance = NSAppearance(named: .aqua)
        let dropView = FileBrowserView(
            state: .loaded(
                url: folderURL,
                listing: FileListing(entries, place: place, freeSpace: 212_000_000_000)
            )
        )
        dropView.frame = NSRect(x: 0, y: 0, width: 1080, height: 640)
        dropView.setDropOverlayVisible(true, itemCount: 3)
        dropWindow.contentView = dropView
        dropView.layoutSubtreeIfNeeded()
        try savePNG(of: dropView, to: outURL.appending(path: "files-drop-light.png"))

        // 2. Dark mode Downloads panel with active upload, waiting upload, failed upload, and completed download (FilesUpload.png)
        let panelWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panelWindow.appearance = NSAppearance(named: .darkAqua)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1080, height: 640))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1).cgColor
        let bgView = FileBrowserView(
            state: .loaded(
                url: folderURL,
                listing: FileListing(entries, place: place, freeSpace: 212_000_000_000)
            )
        )
        bgView.frame = NSRect(x: 0, y: 0, width: 1080, height: 640)
        host.addSubview(bgView)

        let dlList = DownloadList()
        let anchorButton = IconButton(.download, label: "Downloads", size: .toolbar)
        anchorButton.frame = NSRect(x: 1012, y: 12, width: 28, height: 28)
        host.addSubview(anchorButton)
        let dlPanel = DownloadsPanel(downloads: dlList, button: anchorButton)

        // Add bottom-to-top so newest appears first like FilesUpload.png
        let (doneStream, doneCont) = AsyncStream<FileTransferState>.makeStream()
        dlList.add(
            ManagedFileTransfer(
                kind: .download,
                title: "frames.zip",
                destinationLabel: "files.example.org",
                tab: TabID(),
                totalBytes: 148_000_000,
                updates: doneStream,
                cancel: {}
            )
        )
        doneCont.yield(
            .completed(
                destination: URL(fileURLWithPath: "/tmp/frames.zip"),
                bytes: 148_000_000,
                summary: "Downloaded, 148 MB"
            )
        )
        doneCont.finish()

        let (failStream, failCont) = AsyncStream<FileTransferState>.makeStream()
        dlList.add(
            ManagedFileTransfer(
                kind: .upload,
                title: "CHANGELOG.md",
                destinationLabel: "files.example.org",
                tab: TabID(),
                updates: failStream,
                cancel: {},
                retry: {
                    let (s, c) = AsyncStream<FileTransferState>.makeStream()
                    c.finish()
                    return ManagedFileTransfer(
                        kind: .upload,
                        title: "CHANGELOG.md",
                        destinationLabel: "files.example.org",
                        tab: TabID(),
                        updates: s,
                        cancel: {}
                    )
                }
            )
        )
        failCont.yield(.failed("The server refused: Permission denied"))
        failCont.finish()

        let (waitStream, waitCont) = AsyncStream<FileTransferState>.makeStream()
        dlList.add(
            ManagedFileTransfer(
                kind: .upload,
                title: "release-2.4.1.zip.sig",
                destinationLabel: "files.example.org",
                tab: TabID(),
                updates: waitStream,
                cancel: {}
            )
        )
        waitCont.yield(.waiting(detail: "Waiting for files.example.org"))

        let (actStream, actCont) = AsyncStream<FileTransferState>.makeStream()
        dlList.add(
            ManagedFileTransfer(
                kind: .upload,
                title: "release-2.4.1.zip",
                destinationLabel: "files.example.org",
                tab: TabID(),
                totalBytes: 43_000_000,
                updates: actStream,
                cancel: {}
            )
        )
        actCont.yield(
            .active(
                bytes: 18_000_000,
                total: 43_000_000,
                itemsDone: 0,
                itemsTotal: 1,
                detail: "files.example.org"
            )
        )
        try? await Task.sleep(for: .milliseconds(60))

        panelWindow.contentView = host
        dlPanel.toggle()
        host.layoutSubtreeIfNeeded()

        let surface = dlPanel.panel.surface
        surface.layoutSubtreeIfNeeded()
        try savePNG(of: surface, to: outURL.appending(path: "files-upload-panel-dark.png"))
        actCont.finish()
        waitCont.finish()
        dlPanel.panel.dismiss()
    }

    private func savePNG(of view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        view.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }
}
