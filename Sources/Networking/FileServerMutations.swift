import Foundation
import Synchronization

/// Details of a single item that could not be removed during a recursive remote delete.
package struct RemoteDeleteFailure: Equatable, Sendable {
    package let path: String
    package let reason: String

    package init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// Summary returned by a remote recursive delete, including what remains if stopped or refused.
package struct RemoteDeleteReport: Equatable, Sendable {
    package let deletedCount: Int
    package let remaining: [String]
    package let failures: [RemoteDeleteFailure]
    package let wasStopped: Bool

    package init(
        deletedCount: Int,
        remaining: [String],
        failures: [RemoteDeleteFailure],
        wasStopped: Bool
    ) {
        self.deletedCount = deletedCount
        self.remaining = remaining
        self.failures = failures
        self.wasStopped = wasStopped
    }

    package var succeeded: Bool {
        !wasStopped && remaining.isEmpty && failures.isEmpty
    }

    /// Concise user-readable summary describing what failed or remains after stopping.
    package var summaryMessage: String {
        let previewLimit = 3
        if wasStopped {
            let count = remaining.count
            guard count > 0 else { return "Stopped." }
            let sample = remaining.prefix(previewLimit).joined(separator: ", ")
            let more = count > previewLimit ? ", and \(count - previewLimit) more" : ""
            return "Stopped. \(count) \(count == 1 ? "item" : "items") left: \(sample)\(more)"
        }
        if let first = failures.first {
            if failures.count == 1 {
                return first.reason
            }
            return "\(first.reason) (\(failures.count) items could not be deleted)"
        }
        return "Deleted."
    }
}

/// Progress snapshot emitted while deleting items on a remote server.
package struct RemoteDeleteProgress: Equatable, Sendable {
    package let deletedCount: Int
    package let currentName: String

    package init(deletedCount: Int, currentName: String) {
        self.deletedCount = deletedCount
        self.currentName = currentName
    }
}

/// Cooperative stop signal used to halt a recursive remote delete cleanly between commands
/// without tearing down the pooled connection.
package final class RemoteOperationStopToken: Sendable {
    private let stopped = Mutex(false)

    package init() {}

    package var isStopped: Bool { stopped.withLock { $0 } }

    package func stop() {
        stopped.withLock { $0 = true }
    }
}

/// Remote FTP/FTPS/SFTP implementation of `FileMutationBackend`.
///
/// Runs all writes through `FileServerPool.withWrite` (never auto-retried), checks destination
/// existence before every rename/move (preventing silent RFC 959 overwrites), uses
/// `posix-rename@openssh.com` only when explicitly replacing on SFTP servers that advertise it,
/// rejects CR/LF/NUL names before sending over FTP, walks folder deletes inside-out without
/// ever following symlinks, and caches server refusals per `(login, folderPath, action)`.
package struct FileServerMutations: FileMutationBackend, Sendable {
    private let pool: FileServerPool
    private let resolveLogin: @Sendable (FileServerAddress) async -> ServerLogin?

    package init(
        pool: FileServerPool,
        resolveLogin: @escaping @Sendable (FileServerAddress) async -> ServerLogin?
    ) {
        self.pool = pool
        self.resolveLogin = resolveLogin
    }

    package func perform(_ change: FileChange) async -> FileChangeResult {
        switch change {
        case .makeFolder(let parent, let name, let onConflict):
            return await performMakeFolder(parent: parent, name: name, onConflict: onConflict)
        case .rename(let item, let to, let onConflict, _):
            return await performRename(item: item, to: to, onConflict: onConflict)
        case .move(let item, let toFolder, let name, let onConflict, _):
            return await performMove(item: item, toFolder: toFolder, name: name, onConflict: onConflict)
        case .copy(let item, let toFolder, let name, let onConflict):
            return await performCopy(item: item, toFolder: toFolder, name: name, onConflict: onConflict)
        case .delete(let item, _):
            let report = await deleteRecursively(items: [item])
            return report.succeeded ? .done(undo: nil) : .refused(reason: report.summaryMessage)
        case .deleteEmptyFolder(let item, _):
            return await performDeleteEmptyFolder(item: item)
        case .changePermissions(let item, let mode, let previousMode):
            return await performChangePermissions(item: item, mode: mode, previousMode: previousMode)
        case .trash, .restoreFromTrash:
            return .refused(reason: "Servers do not have a Trash.")
        case .upload:
            return .refused(reason: "Uploading is not available here yet.")
        case .sequence(let steps):
            return await performSequence(steps)
        }
    }

    package func hasTrash(at url: URL) async -> Bool { false }

    package func isSameVolume(_ first: URL, _ second: URL) async -> Bool {
        guard let a = FileServerAddress(first), let b = FileServerAddress(second) else { return false }
        return a.server == b.server
    }

    package func listSubfolders(in url: URL) async -> [URL] {
        guard let (address, login) = await resolve(url) else { return [] }
        guard let (_, listing) = try? await pool.listDirectory(address, login: login) else { return [] }
        return listing.entries.compactMap { entry in
            guard entry.kind == .directory else { return nil }
            let name = String(decoding: entry.name, as: UTF8.self)
            guard !name.hasPrefix(".") else { return nil }
            return address.url(of: entry)
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    package func entry(at url: URL) async -> FileListing.Entry? {
        guard let (address, login) = await resolve(url) else { return nil }
        return try? await pool.withRead(for: address, login: login) { client in
            try await client.entryInfo(at: address.path, followLinks: false)
        }
    }

    package func stamp(at url: URL) async -> FileStamp? {
        guard let info = await entry(at: url) else { return nil }
        let modified: Date?
        if case .instant(let date) = info.modified { modified = date } else { modified = nil }
        return FileStamp(identity: info.identity, modified: modified, size: info.size, kind: info.kind)
    }

    package func deleteItems(
        _ items: [URL],
        stopToken: RemoteOperationStopToken?,
        onProgress: (@Sendable (RemoteDeleteProgress) -> Void)?
    ) async -> RemoteDeleteReport? {
        await deleteRecursively(items: items, stopToken: stopToken, onProgress: onProgress)
    }

    // MARK: - Make Folder

    private func performMakeFolder(
        parent: URL,
        name rawName: Data,
        onConflict: ConflictResolution
    ) async -> FileChangeResult {
        guard let (parentAddress, login) = await resolve(parent) else {
            return .refused(reason: "Not signed in to this server.")
        }
        guard let validated = Self.validateName(rawName, service: parentAddress.service) else {
            return .refused(reason: Self.invalidNameMessage(rawName, service: parentAddress.service))
        }
        let parentPath = parentAddress.path
        let initialTargetPath = Self.joining(parentPath, child: validated)

        do {
            return try await pool.withWrite(for: parentAddress, login: login) { client in
                var targetPath = initialTargetPath
                if let existing = try await client.entryInfo(at: targetPath, followLinks: false) {
                    switch onConflict {
                    case .ask:
                        return .exists(existing: existing)
                    case .skip:
                        return .done(undo: nil)
                    case .keepBoth:
                        let targetName = try await Self.uniqueSiblingName(
                            for: validated,
                            isDirectory: true,
                            in: parentPath,
                            using: client
                        )
                        targetPath = Self.joining(parentPath, child: targetName)
                    case .replace:
                        return .refused(reason: "An item with that name already exists.")
                    }
                }
                try await client.makeDirectory(at: targetPath)
                let createdURL = parentAddress.url(of: targetPath.asDirectory)
                return .done(undo: createdURL.map { .deleteEmptyFolder(item: $0) })
            }
        } catch {
            return await recordAndReturnRefusal(
                error,
                action: .newFolder,
                folderPath: parentPath,
                address: parentAddress,
                login: login
            )
        }
    }

    // MARK: - Rename

    private func performRename(
        item: URL,
        to rawName: Data,
        onConflict: ConflictResolution
    ) async -> FileChangeResult {
        guard let (sourceAddress, login) = await resolve(item) else {
            return .refused(reason: "Not signed in to this server.")
        }
        guard let validated = Self.validateName(rawName, service: sourceAddress.service) else {
            return .refused(reason: Self.invalidNameMessage(rawName, service: sourceAddress.service))
        }
        let sourcePath = Self.trimTrailingSlash(sourceAddress.path)
        let (parentPath, oldName) = Self.splitParentAndName(sourcePath)
        guard validated != oldName else { return .done(undo: nil) }
        return await performRenameOrMove(
            sourceAddress: sourceAddress,
            sourcePath: sourcePath,
            sourceParentPath: parentPath,
            oldName: oldName,
            destinationFolderPath: parentPath,
            requestedName: validated,
            onConflict: onConflict,
            action: .rename,
            login: login
        )
    }

    // MARK: - Move

    private func performMove(
        item: URL,
        toFolder: URL,
        name rawName: Data?,
        onConflict: ConflictResolution
    ) async -> FileChangeResult {
        guard let (sourceAddress, login) = await resolve(item),
            let destAddress = FileServerAddress(toFolder)
        else {
            return .refused(reason: "Not signed in to this server.")
        }
        guard sourceAddress.server == destAddress.server else {
            return .refused(reason: "Moving between different servers is not available here.")
        }
        let sourcePath = Self.trimTrailingSlash(sourceAddress.path)
        let (sourceParentPath, oldName) = Self.splitParentAndName(sourcePath)
        let candidateName = rawName ?? oldName
        guard let validated = Self.validateName(candidateName, service: sourceAddress.service) else {
            return .refused(reason: Self.invalidNameMessage(candidateName, service: sourceAddress.service))
        }
        let destFolderPath = Self.trimTrailingSlash(destAddress.path)
        if Self.isSameOrDescendant(destFolderPath, of: sourcePath) {
            return .refused(reason: "Cannot move a folder into itself.")
        }
        if sourceParentPath == destFolderPath && validated == oldName {
            return .done(undo: nil)
        }
        return await performRenameOrMove(
            sourceAddress: sourceAddress,
            sourcePath: sourcePath,
            sourceParentPath: sourceParentPath,
            oldName: oldName,
            destinationFolderPath: destFolderPath,
            requestedName: validated,
            onConflict: onConflict,
            action: .move,
            login: login
        )
    }

    private func performRenameOrMove(
        sourceAddress: FileServerAddress,
        sourcePath: Data,
        sourceParentPath: Data,
        oldName: Data,
        destinationFolderPath: Data,
        requestedName: Data,
        onConflict: ConflictResolution,
        action: FileAction,
        login: ServerLogin
    ) async -> FileChangeResult {
        let initialDestPath = Self.joining(destinationFolderPath, child: requestedName)

        do {
            return try await pool.withWrite(for: sourceAddress, login: login) { client in
                var destPath = initialDestPath
                var replacing = false
                // Always inspect the destination before renaming: RFC 959 allows silent overwrites.
                if let existing = try await client.entryInfo(at: destPath, followLinks: false) {
                    switch onConflict {
                    case .ask:
                        return .exists(existing: existing)
                    case .skip:
                        return .done(undo: nil)
                    case .keepBoth:
                        let finalName = try await Self.uniqueSiblingName(
                            for: requestedName,
                            isDirectory: existing.kind == .directory,
                            in: destinationFolderPath,
                            using: client
                        )
                        destPath = Self.joining(destinationFolderPath, child: finalName)
                    case .replace:
                        replacing = true
                        if existing.kind == .directory {
                            return .refused(reason: "Cannot replace an existing folder.")
                        }
                        if client.capabilities.sftpVersion != nil
                            && !client.capabilities.supportsPosixRename
                        {
                            try await client.removeFile(at: destPath)
                        }
                    }
                }
                try await client.rename(from: sourcePath, to: destPath, replaceExisting: replacing)
                if replacing { return .done(undo: nil) }
                guard let destURL = sourceAddress.url(of: destPath) else {
                    return .done(undo: nil)
                }
                let undo: FileChange
                if action == .rename {
                    undo = .rename(item: destURL, to: oldName, onConflict: .ask)
                } else if let originalParentURL = sourceAddress.url(
                    of: sourceParentPath.isEmpty ? sourceParentPath : sourceParentPath.asDirectory
                ) {
                    undo = .move(
                        item: destURL,
                        toFolder: originalParentURL,
                        name: oldName,
                        onConflict: .ask
                    )
                } else {
                    return .done(undo: nil)
                }
                return .done(undo: undo)
            }
        } catch {
            return await recordAndReturnRefusal(
                error,
                action: action,
                folderPath: sourceParentPath,
                address: sourceAddress,
                login: login
            )
        }
    }

    // MARK: - Copy (SFTP copy-data only)

    private func performCopy(
        item: URL,
        toFolder: URL,
        name rawName: Data?,
        onConflict: ConflictResolution
    ) async -> FileChangeResult {
        guard let (sourceAddress, login) = await resolve(item),
            let destAddress = FileServerAddress(toFolder)
        else {
            return .refused(reason: "Not signed in to this server.")
        }
        guard sourceAddress.server == destAddress.server else {
            return .refused(reason: "Copying between different servers is not available here.")
        }
        let sourcePath = Self.trimTrailingSlash(sourceAddress.path)
        let (sourceParentPath, oldName) = Self.splitParentAndName(sourcePath)
        let candidateName = rawName ?? oldName
        guard let validated = Self.validateName(candidateName, service: sourceAddress.service) else {
            return .refused(reason: Self.invalidNameMessage(candidateName, service: sourceAddress.service))
        }
        let destFolderPath = Self.trimTrailingSlash(destAddress.path)
        let initialDestPath = Self.joining(destFolderPath, child: validated)

        do {
            return try await pool.withWrite(for: sourceAddress, login: login) { client in
                var destPath = initialDestPath
                var replacing = false
                guard client.capabilities.supportsCopyData else {
                    return .refused(reason: "This server does not support copying files directly.")
                }
                if let existing = try await client.entryInfo(at: destPath, followLinks: false) {
                    switch onConflict {
                    case .ask:
                        return .exists(existing: existing)
                    case .skip:
                        return .done(undo: nil)
                    case .keepBoth:
                        let finalName = try await Self.uniqueSiblingName(
                            for: validated,
                            isDirectory: existing.kind == .directory,
                            in: destFolderPath,
                            using: client
                        )
                        destPath = Self.joining(destFolderPath, child: finalName)
                    case .replace:
                        replacing = true
                        if existing.kind == .directory {
                            return .refused(reason: "Cannot replace an existing folder.")
                        }
                    }
                }
                try await client.copyData(from: sourcePath, to: destPath, replaceExisting: replacing)
                return .done(undo: nil)
            }
        } catch {
            return await recordAndReturnRefusal(
                error,
                action: .duplicate,
                folderPath: sourceParentPath,
                address: sourceAddress,
                login: login
            )
        }
    }

    // MARK: - Recursive Delete (inside-out, never follows symlinks)

    /// Deletes `items` permanently from the server, walking folders inside-out without ever
    /// following symbolic links. Supports cooperative stopping via `stopToken` or task cancellation.
    package func deleteRecursively(
        items: [URL],
        stopToken: RemoteOperationStopToken? = nil,
        onProgress: (@Sendable (RemoteDeleteProgress) -> Void)? = nil
    ) async -> RemoteDeleteReport {
        guard let first = items.first, let (firstAddress, login) = await resolve(first) else {
            return RemoteDeleteReport(
                deletedCount: 0,
                remaining: items.map { $0.lastPathComponent },
                failures: [RemoteDeleteFailure(path: "", reason: "Not signed in to this server.")],
                wasStopped: false
            )
        }

        enum Frame: Sendable {
            case inspect(path: Data)
            case explore(dirPath: Data)
            case removeDir(dirPath: Data)
        }

        let initialStack: [Frame] = items.reversed().compactMap { url in
            guard let addr = FileServerAddress(url), addr.server == firstAddress.server else { return nil }
            return .inspect(path: Self.trimTrailingSlash(addr.path))
        }

        @Sendable func shouldStop() -> Bool {
            Task.isCancelled || (stopToken?.isStopped == true)
        }

        @Sendable func frameName(_ frame: Frame) -> String {
            let path: Data =
                switch frame {
                case .inspect(let p), .explore(let p), .removeDir(let p): p
                }
            return Self.displayPath(path)
        }

        final class DeleteWalkState: Sendable {
            private struct Inner {
                var stack: [Frame]
                var deletedCount = 0
                var failures: [RemoteDeleteFailure] = []
                var remaining: [String] = []
                var failedDirectories: Set<Data> = []
                var wasStopped = false
                var refusedFoldersToRecord: [(folderPath: Data, message: String)] = []
            }
            private let inner: Mutex<Inner>

            init(stack: [Frame]) {
                self.inner = Mutex(Inner(stack: stack))
            }

            func pop() -> Frame? { inner.withLock { $0.stack.popLast() } }
            func push(_ frame: Frame) { inner.withLock { $0.stack.append(frame) } }
            func drainStackNames() -> [String] {
                inner.withLock { state in
                    let names = state.stack.reversed().map(frameName)
                    state.stack.removeAll()
                    return names
                }
            }
            func markStopped(with extraRemaining: [String]) {
                inner.withLock { state in
                    state.wasStopped = true
                    state.remaining.append(contentsOf: extraRemaining)
                    state.remaining.append(contentsOf: state.stack.reversed().map(frameName))
                    state.stack.removeAll()
                }
            }
            func recordDeleted() {
                inner.withLock { $0.deletedCount += 1 }
            }
            var deletedCount: Int { inner.withLock { $0.deletedCount } }
            func recordFailure(
                _ failure: RemoteDeleteFailure,
                failedDir: Data? = nil,
                refusalFolder: Data? = nil,
                refusalMessage: String? = nil
            ) {
                inner.withLock { state in
                    state.failures.append(failure)
                    if let failedDir { state.failedDirectories.insert(failedDir) }
                    if let refusalFolder, let refusalMessage {
                        state.refusedFoldersToRecord.append((refusalFolder, refusalMessage))
                    }
                }
            }
            func recordRefusal(folderPath: Data, message: String) {
                inner.withLock { $0.refusedFoldersToRecord.append((folderPath, message)) }
            }
            func appendRemaining(_ name: String) {
                inner.withLock { $0.remaining.append(name) }
            }
            func hasFailedDescendant(of dirPath: Data) -> Bool {
                inner.withLock { state in
                    state.failedDirectories.contains {
                        FileServerMutations.isSameOrDescendant($0, of: dirPath)
                    }
                }
            }
            func markFailedDirectory(_ dirPath: Data) {
                inner.withLock { $0.failedDirectories.insert(dirPath) }
            }
            func snapshot() -> (report: RemoteDeleteReport, refusals: [(folderPath: Data, message: String)]) {
                inner.withLock { state in
                    (
                        report: RemoteDeleteReport(
                            deletedCount: state.deletedCount,
                            remaining: state.remaining,
                            failures: state.failures,
                            wasStopped: state.wasStopped
                        ),
                        refusals: state.refusedFoldersToRecord
                    )
                }
            }
        }

        let walk = DeleteWalkState(stack: initialStack)

        do {
            try await pool.withWrite(for: firstAddress, login: login) { client in
                while let frame = walk.pop() {
                    if shouldStop() {
                        walk.markStopped(with: [frameName(frame)])
                        break
                    }

                    switch frame {
                    case .inspect(let path):
                        let info: FileListing.Entry?
                        do {
                            info = try await client.entryInfo(at: path, followLinks: false)
                        } catch {
                            let message = Self.message(for: error)
                            let isRefusal = Self.isServerRefusal(error)
                            walk.recordFailure(
                                RemoteDeleteFailure(path: Self.displayPath(path), reason: message),
                                refusalFolder: isRefusal ? Self.splitParentAndName(path).0 : nil,
                                refusalMessage: isRefusal ? message : nil
                            )
                            continue
                        }
                        guard let info else {
                            // Already gone.
                            continue
                        }
                        // Never follow symlinks: remove the link itself with DELE/REMOVE.
                        if info.kind == .directory {
                            walk.push(.explore(dirPath: path))
                        } else {
                            let name = Self.displayPath(path)
                            onProgress?(
                                RemoteDeleteProgress(deletedCount: walk.deletedCount, currentName: name)
                            )
                            do {
                                try await client.removeFile(at: path)
                                walk.recordDeleted()
                            } catch {
                                let message = Self.message(for: error)
                                let isRefusal = Self.isServerRefusal(error)
                                walk.recordFailure(
                                    RemoteDeleteFailure(path: name, reason: message),
                                    refusalFolder: isRefusal ? Self.splitParentAndName(path).0 : nil,
                                    refusalMessage: isRefusal ? message : nil
                                )
                            }
                        }

                    case .explore(let dirPath):
                        let listing: FileListing
                        do {
                            (_, listing) = try await client.listDirectory(at: dirPath)
                        } catch {
                            let message = Self.message(for: error)
                            if Self.isServerRefusal(error) {
                                walk.recordRefusal(folderPath: dirPath, message: message)
                                walk.recordRefusal(
                                    folderPath: Self.splitParentAndName(dirPath).0,
                                    message: message
                                )
                            }
                            walk.recordFailure(
                                RemoteDeleteFailure(path: Self.displayPath(dirPath), reason: message),
                                failedDir: dirPath
                            )
                            continue
                        }
                        // Delete directory after its contents are processed (inside-out).
                        walk.push(.removeDir(dirPath: dirPath))
                        var subdirs: [Data] = []
                        var directFiles: [Data] = []
                        for entry in listing.entries {
                            let childPath = Self.joining(dirPath, child: entry.name)
                            // Never follow symlinks into their targets.
                            if entry.kind == .directory {
                                subdirs.append(childPath)
                            } else {
                                directFiles.append(childPath)
                            }
                        }
                        for subdir in subdirs.reversed() {
                            walk.push(.explore(dirPath: subdir))
                        }
                        var stoppedInFiles = false
                        for filePath in directFiles {
                            if shouldStop() {
                                stoppedInFiles = true
                                walk.appendRemaining(Self.displayPath(filePath))
                                continue
                            }
                            let name = Self.displayPath(filePath)
                            onProgress?(
                                RemoteDeleteProgress(deletedCount: walk.deletedCount, currentName: name)
                            )
                            do {
                                try await client.removeFile(at: filePath)
                                walk.recordDeleted()
                            } catch {
                                let message = Self.message(for: error)
                                let isRefusal = Self.isServerRefusal(error)
                                walk.recordFailure(
                                    RemoteDeleteFailure(path: name, reason: message),
                                    failedDir: dirPath,
                                    refusalFolder: isRefusal ? dirPath : nil,
                                    refusalMessage: isRefusal ? message : nil
                                )
                            }
                        }
                        if stoppedInFiles {
                            walk.markStopped(with: [])
                            break
                        }

                    case .removeDir(let dirPath):
                        if walk.hasFailedDescendant(of: dirPath) {
                            walk.markFailedDirectory(Self.splitParentAndName(dirPath).0)
                            walk.appendRemaining(Self.displayPath(dirPath))
                            continue
                        }
                        let name = Self.displayPath(dirPath)
                        onProgress?(RemoteDeleteProgress(deletedCount: walk.deletedCount, currentName: name))
                        do {
                            try await client.removeDirectory(at: dirPath)
                            walk.recordDeleted()
                        } catch {
                            let message = Self.message(for: error)
                            let isRefusal = Self.isServerRefusal(error)
                            walk.recordFailure(
                                RemoteDeleteFailure(path: name, reason: message),
                                failedDir: dirPath,
                                refusalFolder: isRefusal ? Self.splitParentAndName(dirPath).0 : nil,
                                refusalMessage: isRefusal ? message : nil
                            )
                        }
                    }
                }
            }
        } catch {
            if shouldStop() {
                walk.markStopped(with: [])
            } else {
                let message = Self.message(for: error)
                walk.recordFailure(
                    RemoteDeleteFailure(path: Self.displayPath(firstAddress.path), reason: message)
                )
                for left in walk.drainStackNames() {
                    walk.appendRemaining(left)
                }
            }
        }

        let (report, refusals) = walk.snapshot()
        for item in refusals {
            await pool.recordRefusal(
                item.message,
                for: .delete,
                at: item.folderPath,
                address: firstAddress,
                login: login
            )
        }

        return report
    }

    private func performDeleteEmptyFolder(item: URL) async -> FileChangeResult {
        guard let (address, login) = await resolve(item) else {
            return .refused(reason: "Not signed in to this server.")
        }
        let targetPath = Self.trimTrailingSlash(address.path)
        let (parentPath, _) = Self.splitParentAndName(targetPath)
        do {
            try await pool.withWrite(for: address, login: login) { client in
                try await client.removeDirectory(at: targetPath)
            }
            return .done(undo: nil)
        } catch {
            return await recordAndReturnRefusal(
                error,
                action: .delete,
                folderPath: parentPath,
                address: address,
                login: login
            )
        }
    }

    // MARK: - Permissions

    private func performChangePermissions(
        item: URL,
        mode: UInt16,
        previousMode: UInt16?
    ) async -> FileChangeResult {
        guard let (address, login) = await resolve(item) else {
            return .refused(reason: "Not signed in to this server.")
        }
        let targetPath = Self.trimTrailingSlash(address.path)
        let (parentPath, _) = Self.splitParentAndName(targetPath)
        do {
            try await pool.withWrite(for: address, login: login) { client in
                try await client.setMode(mode, at: targetPath)
            }
            let undo = previousMode.map {
                FileChange.changePermissions(item: item, mode: $0, previousMode: mode)
            }
            return .done(undo: undo)
        } catch {
            return await recordAndReturnRefusal(
                error,
                action: .changePermissions,
                folderPath: parentPath,
                address: address,
                login: login
            )
        }
    }

    private func performSequence(_ steps: [FileChange]) async -> FileChangeResult {
        var undos: [FileChange] = []
        for step in steps {
            switch await perform(step) {
            case .done(let undo):
                if let undo { undos.append(undo) }
            case .exists(let existing):
                return .exists(existing: existing)
            case .refused(let reason):
                return .refused(reason: reason)
            }
        }
        return .done(undo: undos.isEmpty ? nil : .sequence(undos.reversed()))
    }

    // MARK: - Helpers

    private func resolve(_ url: URL) async -> (FileServerAddress, ServerLogin)? {
        guard let address = FileServerAddress(url), let login = await resolveLogin(address) else {
            return nil
        }
        return (address, login)
    }

    private func recordAndReturnRefusal(
        _ error: any Error,
        action: FileAction,
        folderPath: Data,
        address: FileServerAddress,
        login: ServerLogin
    ) async -> FileChangeResult {
        let message = Self.message(for: error)
        if Self.isServerRefusal(error) {
            await pool.recordRefusal(
                message,
                for: action,
                at: folderPath,
                address: address,
                login: login
            )
        }
        return .refused(reason: message)
    }

    static func isServerRefusal(_ error: any Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        if urlError.code == .noPermissionsToReadFile || urlError.code == .unsupportedURL {
            return true
        }
        if let code = urlError.userInfo[FTPReply.codeUserInfoKey] as? Int {
            return FTPReply(code: code, text: urlError.localizedDescription).isActionRefusal
        }
        return false
    }

    private static func message(for error: any Error) -> String {
        if let urlError = error as? URLError {
            let desc = urlError.localizedDescription
            if !desc.isEmpty { return desc }
        }
        return error.localizedDescription
    }

    static func validateName(_ data: Data, service: FileServerAddress.Service) -> Data? {
        guard !data.isEmpty,
            !data.elementsEqual(".".utf8),
            !data.elementsEqual("..".utf8),
            !data.contains(UInt8(ascii: "/")),
            !data.contains(0x00)
        else { return nil }
        if service != .sftp {
            if data.contains(0x0D) || data.contains(0x0A) { return nil }
        }
        return data
    }

    private static func invalidNameMessage(_ data: Data, service: FileServerAddress.Service) -> String {
        if service != .sftp, data.contains(0x0D) || data.contains(0x0A) {
            return "FTP names cannot contain line breaks."
        }
        return "That name cannot be used."
    }

    static func trimTrailingSlash(_ path: Data) -> Data {
        let slash = UInt8(ascii: "/")
        var result = path
        while result.count > 1 && result.last == slash { result.removeLast() }
        return result
    }

    static func splitParentAndName(_ path: Data) -> (parent: Data, name: Data) {
        let slash = UInt8(ascii: "/")
        let trimmed = trimTrailingSlash(path)
        guard let idx = trimmed.lastIndex(of: slash) else {
            return (Data(), trimmed)
        }
        let parent = idx == trimmed.startIndex ? Data([slash]) : Data(trimmed[..<idx])
        let name = Data(trimmed[trimmed.index(after: idx)...])
        return (parent, name)
    }

    static func joining(_ parent: Data, child: Data) -> Data {
        if parent.isEmpty { return child }
        return parent.asDirectory + child
    }

    static func isSameOrDescendant(_ candidate: Data, of ancestor: Data) -> Bool {
        let a = trimTrailingSlash(ancestor)
        let c = trimTrailingSlash(candidate)
        if a.isEmpty { return true }
        if c == a { return true }
        let prefix = a.asDirectory
        return c.count > prefix.count && c.starts(with: prefix)
    }

    private static func displayPath(_ path: Data) -> String {
        let slash = UInt8(ascii: "/")
        let trimmed = trimTrailingSlash(path)
        let base =
            trimmed.lastIndex(of: slash).map { Data(trimmed[trimmed.index(after: $0)...]) } ?? trimmed
        return String(decoding: base, as: UTF8.self)
    }

    private static func uniqueSiblingName(
        for base: Data,
        isDirectory: Bool,
        in folderPath: Data,
        using client: any FileServerClient
    ) async throws -> Data {
        let (_, listing) = try await client.listDirectory(at: folderPath)
        let existingNames = Set(listing.entries.map(\.name))
        let decoded = String(decoding: base, as: UTF8.self)
        let stem: String
        let ext: String
        if !isDirectory, let dot = decoded.lastIndex(of: "."), dot != decoded.startIndex,
            decoded.index(after: dot) < decoded.endIndex
        {
            stem = String(decoded[..<dot])
            ext = String(decoded[dot...])
        } else {
            stem = decoded
            ext = ""
        }
        var counter = 2
        while true {
            let candidate = Data("\(stem) \(counter)\(ext)".utf8)
            if !existingNames.contains(candidate) { return candidate }
            counter += 1
        }
    }
}
