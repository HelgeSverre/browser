import AppKit
import Foundation
import Networking
import Workspace

extension BrowserTab {
    /// Opens a file/folder picker for uploading local items to `destinationURL`.
    @MainActor
    func presentUploadPicker(for destinationURL: URL, view: FileBrowserView?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        panel.title = "Upload to \(destinationURL.host(percentEncoded: false) ?? "server")"
        let begin = { [weak self, weak view] (response: NSApplication.ModalResponse) in
            guard response == .OK, !panel.urls.isEmpty else { return }
            self?.uploadFolderEntries(localURLs: panel.urls, to: destinationURL, view: view)
        }
        if let window = view?.window {
            panel.beginSheetModal(for: window, completionHandler: begin)
        } else {
            begin(panel.runModal())
        }
    }

    /// Starts an upload of local files and folders (recursively) into `destinationURL` and tracks it
    /// in the shared `DownloadList` with live progress, Stop, and Try Again.
    @MainActor
    @discardableResult
    func uploadFolderEntries(
        localURLs: [URL],
        to destinationURL: URL,
        view: FileBrowserView?
    ) -> UUID? {
        guard !localURLs.isEmpty else { return nil }
        let host = destinationURL.host(percentEncoded: false) ?? "server"
        let title =
            localURLs.count == 1
            ? localURLs[0].lastPathComponent
            : "\(localURLs.count) items"

        // Derive rename/replace capabilities from the folder's reported access without inspecting protocol.
        let folderAccess = view?.model.state.listing?.access ?? .unknown
        let mayRename = folderAccess.verdict(on: .rename) != .refused
        let canReplace =
            folderAccess.verdict(on: .removeItems) != .refused
            && folderAccess.verdict(on: .rename) != .refused
        let options = FileServerTransfers.UploadOptions(
            mayRename: mayRename,
            canReplace: canReplace
        )

        let transfer = makeUploadTransfer(
            title: title,
            host: host,
            localURLs: localURLs,
            destinationURL: destinationURL,
            options: options,
            view: view
        )
        return queueTransfer(transfer)
    }

    /// Downloads a selection of remote files and folders (recursively) to the user's Downloads folder,
    /// tracking progress, Stop, and Try Again in the shared `DownloadList`.
    @MainActor
    @discardableResult
    func downloadFolderSelection(
        _ urls: [URL],
        view: FileBrowserView?
    ) -> UUID? {
        guard let first = urls.first else { return nil }
        let targetFolder = downloadFolder
        let host = first.host(percentEncoded: false) ?? "server"
        let title =
            urls.count == 1
            ? first.lastPathComponent
            : "\(urls.count) items"

        let transfer = makeDownloadTransfer(
            title: title,
            host: host,
            remoteURLs: urls,
            localFolder: targetFolder,
            view: view
        )
        return queueTransfer(transfer)
    }

    /// Duplicates a remote file via download + re-upload when the server does not offer `copy-data`,
    /// showing progress, Stop, and Try Again in the shared `DownloadList`.
    @MainActor
    @discardableResult
    func duplicateFolderEntryViaTransfer(
        _ itemURL: URL,
        toFolder destinationURL: URL,
        name: Data,
        view: FileBrowserView?
    ) -> UUID {
        let host = destinationURL.host(percentEncoded: false) ?? "server"
        let title = String(decoding: name, as: UTF8.self)
        let folderAccess = view?.model.state.listing?.access ?? .unknown
        let mayRename = folderAccess.verdict(on: .rename) != .refused
        let transfer = makeDuplicateTransfer(
            title: title,
            host: host,
            itemURL: itemURL,
            destinationURL: destinationURL,
            name: name,
            mayRename: mayRename,
            view: view
        )
        return queueTransfer(transfer)
    }

    // MARK: - Transfer Factories

    @MainActor
    private func makeUploadTransfer(
        title: String,
        host: String,
        localURLs: [URL],
        destinationURL: URL,
        options: FileServerTransfers.UploadOptions,
        view: FileBrowserView?
    ) -> ManagedFileTransfer {
        let session = self.session
        let stopToken = FileTransferStopToken()
        let (stream, continuation) = AsyncStream<FileTransferState>.makeStream()
        let task = Task { [weak self, weak view] in
            let result = await session.uploadToFileServer(
                localURLs: localURLs,
                to: destinationURL,
                options: options,
                onConflict: { @MainActor [weak view] conflict in
                    guard let view else {
                        return FileTransferConflictDecision(resolution: .ask)
                    }
                    let prompt = FileConflictPrompt(
                        verb: conflict.verb,
                        itemName: conflict.itemName,
                        destinationName: conflict.destinationName,
                        incoming: conflict.incoming,
                        existing: conflict.existing,
                        remainingCount: conflict.remainingCount,
                        allowsReplace: conflict.allowsReplace
                    )
                    let decision = await view.presentConflictSheet(prompt)
                    return FileTransferConflictDecision(
                        resolution: decision.resolution,
                        applyToAll: decision.applyToAll
                    )
                },
                onState: { state in
                    continuation.yield(state)
                },
                stopToken: stopToken
            )
            continuation.finish()
            if case .completed = result {
                await self?.refreshFolderAfterTransfer(destinationURL, in: view)
            }
        }
        stopToken.setCancelHandler { task.cancel() }
        return ManagedFileTransfer(
            kind: .upload,
            title: title,
            destinationLabel: host,
            url: destinationURL,
            tab: id,
            itemsTotal: localURLs.count,
            updates: stream,
            cancel: { stopToken.stop() },
            retry: { [weak self, weak view] in
                guard let self else {
                    let (s, c) = AsyncStream<FileTransferState>.makeStream()
                    c.yield(.cancelled(summary: "Cancelled"))
                    c.finish()
                    return ManagedFileTransfer(
                        kind: .upload,
                        title: title,
                        destinationLabel: host,
                        url: destinationURL,
                        tab: TabID(),
                        updates: s,
                        cancel: {}
                    )
                }
                return self.makeUploadTransfer(
                    title: title,
                    host: host,
                    localURLs: localURLs,
                    destinationURL: destinationURL,
                    options: options,
                    view: view
                )
            }
        )
    }

    @MainActor
    private func makeDownloadTransfer(
        title: String,
        host: String,
        remoteURLs: [URL],
        localFolder: URL,
        view: FileBrowserView?
    ) -> ManagedFileTransfer {
        let session = self.session
        let stopToken = FileTransferStopToken()
        let (stream, continuation) = AsyncStream<FileTransferState>.makeStream()
        let task = Task { [weak view] in
            _ = await session.downloadFromFileServer(
                remoteURLs: remoteURLs,
                to: localFolder,
                onConflict: { @MainActor [weak view] conflict in
                    guard let view else {
                        return FileTransferConflictDecision(resolution: .keepBoth)
                    }
                    let prompt = FileConflictPrompt(
                        verb: conflict.verb,
                        itemName: conflict.itemName,
                        destinationName: conflict.destinationName,
                        incoming: conflict.incoming,
                        existing: conflict.existing,
                        remainingCount: conflict.remainingCount,
                        allowsReplace: conflict.allowsReplace
                    )
                    let decision = await view.presentConflictSheet(prompt)
                    return FileTransferConflictDecision(
                        resolution: decision.resolution,
                        applyToAll: decision.applyToAll
                    )
                },
                onState: { state in
                    continuation.yield(state)
                },
                stopToken: stopToken
            )
            continuation.finish()
        }
        stopToken.setCancelHandler { task.cancel() }
        return ManagedFileTransfer(
            kind: .download,
            title: title,
            destinationLabel: host,
            url: remoteURLs.first,
            tab: id,
            itemsTotal: remoteURLs.count,
            updates: stream,
            cancel: { stopToken.stop() },
            retry: { [weak self, weak view] in
                guard let self else {
                    let (s, c) = AsyncStream<FileTransferState>.makeStream()
                    c.yield(.cancelled(summary: "Cancelled"))
                    c.finish()
                    return ManagedFileTransfer(
                        kind: .download,
                        title: title,
                        destinationLabel: host,
                        url: remoteURLs.first,
                        tab: TabID(),
                        updates: s,
                        cancel: {}
                    )
                }
                return self.makeDownloadTransfer(
                    title: title,
                    host: host,
                    remoteURLs: remoteURLs,
                    localFolder: localFolder,
                    view: view
                )
            }
        )
    }

    @MainActor
    private func makeDuplicateTransfer(
        title: String,
        host: String,
        itemURL: URL,
        destinationURL: URL,
        name: Data,
        mayRename: Bool,
        view: FileBrowserView?
    ) -> ManagedFileTransfer {
        let session = self.session
        let stopToken = FileTransferStopToken()
        let (stream, continuation) = AsyncStream<FileTransferState>.makeStream()
        let task = Task { [weak self, weak view] in
            let result = await session.duplicateOnFileServerViaTransfer(
                itemURL: itemURL,
                toFolder: destinationURL,
                name: name,
                mayRename: mayRename,
                onState: { state in
                    continuation.yield(state)
                },
                stopToken: stopToken
            )
            continuation.finish()
            if case .completed = result {
                await self?.refreshFolderAfterTransfer(destinationURL, in: view)
            }
        }
        stopToken.setCancelHandler { task.cancel() }
        return ManagedFileTransfer(
            kind: .copy,
            title: title,
            destinationLabel: host,
            url: destinationURL,
            tab: id,
            updates: stream,
            cancel: { stopToken.stop() },
            retry: { [weak self, weak view] in
                guard let self else {
                    let (s, c) = AsyncStream<FileTransferState>.makeStream()
                    c.yield(.cancelled(summary: "Cancelled"))
                    c.finish()
                    return ManagedFileTransfer(
                        kind: .copy,
                        title: title,
                        destinationLabel: host,
                        url: destinationURL,
                        tab: TabID(),
                        updates: s,
                        cancel: {}
                    )
                }
                return self.makeDuplicateTransfer(
                    title: title,
                    host: host,
                    itemURL: itemURL,
                    destinationURL: destinationURL,
                    name: name,
                    mayRename: mayRename,
                    view: view
                )
            }
        )
    }

    @MainActor
    private func refreshFolderAfterTransfer(_ destinationURL: URL, in view: FileBrowserView?) async {
        guard let view, view.model.state.url == destinationURL else { return }
        if let listing = await refreshLocalFolderInPlace(destinationURL),
            view.model.state.url == destinationURL
        {
            view.update(state: .loaded(url: destinationURL, listing: listing))
        }
    }
}
