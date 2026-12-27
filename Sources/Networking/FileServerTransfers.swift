import CryptoKit
import Foundation
import Synchronization

/// Direction/kind of a transfer displayed in the Downloads panel.
package enum TransferKind: String, Equatable, Sendable {
    case download
    case upload
    case copy
}

/// Live state reported by an upload, remote folder download, or cross-disk/down-and-up copy.
package enum FileTransferState: Equatable, Sendable {
    case waiting(detail: String?)
    case active(bytes: Int64, total: Int64?, itemsDone: Int, itemsTotal: Int, detail: String?)
    case completed(destination: URL?, bytes: Int64?, summary: String)
    case cancelled(summary: String)
    case failed(String)

    package var isFinished: Bool {
        switch self {
        case .completed, .cancelled, .failed: true
        case .waiting, .active: false
        }
    }
}

/// Request passed to the caller when an upload or download encounters an existing destination name.
package struct FileTransferConflict: Sendable {
    package let verb: String
    package let itemName: String
    package let destinationName: String
    package let incoming: FileListing.Entry?
    package let existing: FileListing.Entry
    package let remainingCount: Int
    package let allowsReplace: Bool

    package init(
        verb: String,
        itemName: String,
        destinationName: String,
        incoming: FileListing.Entry?,
        existing: FileListing.Entry,
        remainingCount: Int,
        allowsReplace: Bool
    ) {
        self.verb = verb
        self.itemName = itemName
        self.destinationName = destinationName
        self.incoming = incoming
        self.existing = existing
        self.remainingCount = remainingCount
        self.allowsReplace = allowsReplace
    }
}

/// User decision for a transfer name conflict.
package struct FileTransferConflictDecision: Equatable, Sendable {
    package let resolution: ConflictResolution?
    package let applyToAll: Bool

    package init(resolution: ConflictResolution?, applyToAll: Bool = false) {
        self.resolution = resolution
        self.applyToAll = applyToAll
    }
}

/// Cooperative cancellation signal for active file transfers.
package final class FileTransferStopToken: Sendable {
    private let stopped = Mutex(false)
    private let cancelHandler = Mutex<(@Sendable () -> Void)?>(nil)

    package init() {}

    package var isStopped: Bool { stopped.withLock { $0 } }

    package func setCancelHandler(_ handler: (@Sendable () -> Void)?) {
        let shouldFire = cancelHandler.withLock { slot -> Bool in
            slot = handler
            return stopped.withLock { $0 }
        }
        if shouldFire { handler?() }
    }

    package func stop() {
        let handler = cancelHandler.withLock { slot -> (@Sendable () -> Void)? in
            stopped.withLock { $0 = true }
            return slot
        }
        handler?()
    }
}

/// Metadata sidecar persisted beside a partial download so Retry can safely resume with
/// `REST STREAM` or an SFTP byte offset only when size and modification time still match.
package struct PartialDownloadMetadata: Codable, Equatable, Sendable {
    package let remoteURL: String
    package let totalSize: Int64
    package let modifiedEpoch: Int64?

    package init(remoteURL: String, totalSize: Int64, modifiedEpoch: Int64?) {
        self.remoteURL = remoteURL
        self.totalSize = totalSize
        self.modifiedEpoch = modifiedEpoch
    }
}

/// Coordinates recursive FTP/FTPS/SFTP uploads, downloads, and down-and-up copies over
/// `FileServerPool.withTransfer` so browsing on the primary connection stays responsive.
package enum FileServerTransfers {
    private static let chunkSize = 64 * 1024

    // MARK: - Upload

    package struct UploadOptions: Sendable {
        /// Whether the account may rename items in the destination folder.
        /// When `false` (e.g., an "Add only" folder), uploads write directly without temp/rename.
        package var mayRename: Bool
        /// Whether the account may replace existing items in the destination folder.
        package var canReplace: Bool
        /// When `true`, deletes any temporary `.part` file on failure (always deleted on Stop).
        package var cleanupTempOnFailure: Bool
        /// When `true` and the server supports resume, attempts to resume a matching `.part` file.
        package var allowResume: Bool
        /// Optional explicit temp filename override (primarily for testing).
        package var tempNameOverride: String?
        /// Initial conflict policy when not prompting interactively.
        package var defaultConflict: ConflictResolution

        package init(
            mayRename: Bool = true,
            canReplace: Bool = true,
            cleanupTempOnFailure: Bool = true,
            allowResume: Bool = true,
            tempNameOverride: String? = nil,
            defaultConflict: ConflictResolution = .ask
        ) {
            self.mayRename = mayRename
            self.canReplace = canReplace
            self.cleanupTempOnFailure = cleanupTempOnFailure
            self.allowResume = allowResume
            self.tempNameOverride = tempNameOverride
            self.defaultConflict = defaultConflict
        }
    }

    private struct LocalUploadItem: Sendable {
        let localURL: URL
        let relativeComponents: [String]
        let isDirectory: Bool
        let size: Int64
        let modified: Date?
    }

    /// Uploads local files and folders (recursively) to `destination` via `pool.withTransfer`.
    package static func upload(
        localURLs: [URL],
        to destination: FileServerAddress,
        login: ServerLogin,
        using pool: FileServerPool,
        options: UploadOptions = UploadOptions(),
        onConflict: (@Sendable (FileTransferConflict) async -> FileTransferConflictDecision)? = nil,
        onState: @escaping @Sendable (FileTransferState) -> Void,
        stopToken: FileTransferStopToken = FileTransferStopToken()
    ) async -> FileTransferState {
        guard !localURLs.isEmpty else {
            let done = FileTransferState.completed(
                destination: destination.url,
                bytes: 0,
                summary: "Nothing to upload"
            )
            onState(done)
            return done
        }

        // Validate destination path before touching the network.
        do {
            try validateRemotePath(destination.path, service: destination.service)
        } catch {
            let failed = FileTransferState.failed(error.localizedDescription)
            onState(failed)
            return failed
        }

        // Enumerate local files and folders recursively without following symlinks.
        let plan: (items: [LocalUploadItem], totalBytes: Int64, fileCount: Int)
        do {
            plan = try enumerateLocalItems(localURLs, service: destination.service)
        } catch {
            let failed = FileTransferState.failed(error.localizedDescription)
            onState(failed)
            return failed
        }

        guard !plan.items.isEmpty else {
            let done = FileTransferState.completed(
                destination: destination.url,
                bytes: 0,
                summary: "Nothing to upload"
            )
            onState(done)
            return done
        }

        onState(.waiting(detail: "Waiting for \(destination.host)"))

        let activeTempPaths = Mutex<[Data]>([])
        let initialSticky: ConflictResolution? =
            options.defaultConflict == .ask ? nil : options.defaultConflict
        let progress = TransferByteCounter(
            totalBytes: plan.totalBytes,
            itemsTotal: max(1, plan.fileCount)
        )

        let outcome: FileTransferState
        do {
            outcome = try await pool.withTransfer(
                for: destination,
                login: login,
                kind: .write
            ) { client in
                var stickyResolution = initialSticky
                var rootBasePath = FileServerMutations.trimTrailingSlash(destination.path)
                if rootBasePath.isEmpty, destination.service == .sftp {
                    let (resolved, _) = try await client.listDirectory(at: Data())
                    rootBasePath = FileServerMutations.trimTrailingSlash(resolved)
                }

                var dirMapping: [[String]: Data] = [:]
                var renamedTopLevels: [String: String] = [:]

                for (index, item) in plan.items.enumerated() {
                    if stopToken.isStopped || Task.isCancelled {
                        return .cancelled(summary: "Cancelled")
                    }

                    let mappedComponents = item.relativeComponents.enumerated().map { idx, comp in
                        if idx == 0, let renamed = renamedTopLevels[comp] { return renamed }
                        return comp
                    }
                    let nameData = Data(mappedComponents.last!.utf8)
                    try validateRemoteName(nameData, service: destination.service)

                    let parentComponents = Array(mappedComponents.dropLast())
                    let parentPath =
                        dirMapping[parentComponents]
                        ?? joinComponents(base: rootBasePath, components: parentComponents)
                    var targetPath = FileServerMutations.joining(parentPath, child: nameData)
                    let remainingCount = plan.items.count - index - 1

                    if item.isDirectory {
                        if mappedComponents.count == 1 {
                            let (resolvedPath, shouldSkip) = try await resolveUploadDirectoryTarget(
                                parentPath: parentPath,
                                requestedName: nameData,
                                targetPath: targetPath,
                                options: options,
                                client: client,
                                remainingCount: remainingCount,
                                destinationLabel: folderLabel(for: destination),
                                stickyResolution: &stickyResolution,
                                onConflict: onConflict
                            )
                            if let shouldSkip {
                                if shouldSkip {
                                    // Skip this entire directory subtree.
                                    dirMapping[mappedComponents] = nil
                                    renamedTopLevels[item.relativeComponents[0]] = "\u{0000}SKIP"
                                    continue
                                }
                                return .cancelled(summary: "Cancelled")
                            }
                            if let finalName = resolvedPath.split(separator: UInt8(ascii: "/")).last {
                                renamedTopLevels[item.relativeComponents[0]] = String(
                                    decoding: finalName,
                                    as: UTF8.self
                                )
                            }
                            targetPath = resolvedPath
                            dirMapping[
                                mappedComponents.enumerated().map { idx, c in
                                    idx == 0 ? (renamedTopLevels[item.relativeComponents[0]] ?? c) : c
                                }
                            ] = targetPath
                        } else if mappedComponents[0] == "\u{0000}SKIP" {
                            continue
                        } else {
                            do {
                                try await client.makeDirectory(at: targetPath)
                            } catch {
                                // Ignore "already exists" when merging nested folders.
                                let exists =
                                    (try? await client.entryInfo(at: targetPath, followLinks: false)) != nil
                                if !exists { throw error }
                            }
                            dirMapping[mappedComponents] = targetPath
                        }
                        continue
                    }

                    if mappedComponents[0] == "\u{0000}SKIP" {
                        continue
                    }

                    // File upload
                    let finalNameString = mappedComponents.last!
                    var replacing = false
                    if options.mayRename || options.canReplace {
                        let existing: FileListing.Entry?
                        do {
                            existing = try await client.entryInfo(at: targetPath, followLinks: false)
                        } catch {
                            // Add-only or blind folders may refuse MLST/STAT; proceed without assuming conflict.
                            if !options.canReplace {
                                existing = nil
                            } else {
                                throw error
                            }
                        }

                        if let existing {
                            let resolution: ConflictResolution?
                            if let sticky = stickyResolution {
                                resolution = sticky
                            } else if let onConflict {
                                let incoming = FileListing.Entry(
                                    name: nameData,
                                    kind: .file,
                                    size: item.size,
                                    modified: item.modified.map(FileTime.instant)
                                )
                                let decision = await onConflict(
                                    FileTransferConflict(
                                        verb: "Upload",
                                        itemName: finalNameString,
                                        destinationName: folderLabel(for: destination),
                                        incoming: incoming,
                                        existing: existing,
                                        remainingCount: remainingCount,
                                        allowsReplace: options.canReplace
                                    )
                                )
                                if decision.applyToAll, let chosen = decision.resolution {
                                    stickyResolution = chosen
                                }
                                resolution = decision.resolution
                            } else {
                                return .failed("“\(finalNameString)” already exists.")
                            }

                            guard let resolution else {
                                return .cancelled(summary: "Cancelled")
                            }
                            switch resolution {
                            case .skip:
                                progress.finishItem(bytesAdded: item.size)
                                continue
                            case .keepBoth:
                                let uniqueName = try await uniqueRemoteSiblingName(
                                    for: nameData,
                                    isDirectory: false,
                                    in: parentPath,
                                    using: client
                                )
                                targetPath = FileServerMutations.joining(parentPath, child: uniqueName)
                            case .replace:
                                guard options.canReplace else {
                                    progress.finishItem(bytesAdded: item.size)
                                    continue
                                }
                                if existing.kind == .directory {
                                    return .failed("Cannot replace an existing folder.")
                                }
                                replacing = true
                            case .ask:
                                return .failed("“\(finalNameString)” already exists.")
                            }
                        }
                    }

                    let useTempName = options.mayRename
                    let writePath: Data
                    if useTempName {
                        let tempName =
                            options.tempNameOverride
                            ?? tempUploadName(
                                for: finalNameString,
                                size: item.size,
                                modified: item.modified
                            )
                        try validateRemoteName(Data(tempName.utf8), service: destination.service)
                        writePath = FileServerMutations.joining(parentPath, child: Data(tempName.utf8))
                        activeTempPaths.withLock { $0.append(writePath) }
                    } else {
                        writePath = targetPath
                    }

                    // Determine safe resume offset for atomic temp file when server supports resume.
                    var resumeOffset: UInt64 = 0
                    if useTempName, options.allowResume, client.capabilities.supportsResume, item.size > 0 {
                        if let remoteTemp = try? await client.entryInfo(at: writePath, followLinks: false),
                            let tempSize = remoteTemp.size,
                            tempSize > 0,
                            tempSize < item.size
                        {
                            resumeOffset = UInt64(tempSize)
                        }
                    }

                    let fileHandle = try FileHandle(forReadingFrom: item.localURL)
                    defer { try? fileHandle.close() }
                    if resumeOffset > 0 {
                        try fileHandle.seek(toOffset: resumeOffset)
                    }
                    progress.beginItem(name: finalNameString, resumedBytes: Int64(resumeOffset))
                    onState(progress.activeState(detail: destination.host))

                    let lastEmit = Mutex(ContinuousClock.now)
                    let reader = FileChunkReader(handle: fileHandle, chunkSize: Self.chunkSize)

                    do {
                        try await client.writeFile(at: writePath, offset: resumeOffset) {
                            if stopToken.isStopped || Task.isCancelled {
                                throw CancellationError()
                            }
                            let data = try reader.next()
                            if let data, !data.isEmpty {
                                progress.addBytes(Int64(data.count))
                                let shouldEmit = lastEmit.withLock { next -> Bool in
                                    let now = ContinuousClock.now
                                    guard now >= next else { return false }
                                    next = now + .milliseconds(80)
                                    return true
                                }
                                if shouldEmit {
                                    onState(progress.activeState(detail: destination.host))
                                }
                            }
                            return data
                        }
                    } catch {
                        if stopToken.isStopped || Task.isCancelled || error is CancellationError {
                            if useTempName, client.isUsable, !client.hasOpenTransfer,
                                (try? await client.removeFile(at: writePath)) != nil
                            {
                                activeTempPaths.withLock { $0.removeAll { $0 == writePath } }
                            }
                            return .cancelled(summary: "Cancelled")
                        }
                        if useTempName, options.cleanupTempOnFailure, client.isUsable,
                            !client.hasOpenTransfer, (try? await client.removeFile(at: writePath)) != nil
                        {
                            activeTempPaths.withLock { $0.removeAll { $0 == writePath } }
                        }
                        throw error
                    }

                    if stopToken.isStopped || Task.isCancelled {
                        if useTempName, client.isUsable, !client.hasOpenTransfer,
                            (try? await client.removeFile(at: writePath)) != nil
                        {
                            activeTempPaths.withLock { $0.removeAll { $0 == writePath } }
                        }
                        return .cancelled(summary: "Cancelled")
                    }

                    if useTempName {
                        if replacing, client.capabilities.sftpVersion != nil,
                            !client.capabilities.supportsPosixRename
                        {
                            try await client.removeFile(at: targetPath)
                        }
                        do {
                            try await client.rename(
                                from: writePath,
                                to: targetPath,
                                replaceExisting: replacing
                            )
                            activeTempPaths.withLock { $0.removeAll { $0 == writePath } }
                        } catch {
                            if client.isUsable, !client.hasOpenTransfer,
                                (try? await client.removeFile(at: writePath)) != nil
                            {
                                activeTempPaths.withLock { $0.removeAll { $0 == writePath } }
                            }
                            throw error
                        }
                    }

                    // Best-effort mtime preservation when the server offers MFMT / SETSTAT.
                    if let modified = item.modified, client.capabilities.supportsSetModifiedTime {
                        try? await client.setModifiedTime(modified, at: targetPath)
                    }

                    progress.finishItem(bytesAdded: 0)
                    onState(progress.activeState(detail: destination.host))
                }

                let summary =
                    plan.fileCount == 1
                    ? "Uploaded, \(formattedBytes(progress.completedBytes))"
                    : "Uploaded \(plan.fileCount) files, \(formattedBytes(progress.completedBytes))"
                return .completed(
                    destination: destination.url,
                    bytes: progress.completedBytes,
                    summary: summary
                )
            }
        } catch {
            if stopToken.isStopped || Task.isCancelled || error is CancellationError {
                outcome = .cancelled(summary: "Cancelled")
            } else {
                outcome = .failed(error.localizedDescription)
            }
        }

        // Clean up any temp files that could not be removed inside the transfer closure (e.g. after drop).
        let remainingTemps = activeTempPaths.withLock { $0 }
        let shouldCleanAfter: Bool =
            if case .cancelled = outcome { true } else if case .failed = outcome {
                options.cleanupTempOnFailure
            } else {
                false
            }
        if shouldCleanAfter && !remainingTemps.isEmpty {
            for tempPath in remainingTemps {
                try? await pool.withWrite(for: destination, login: login) { cleanClient in
                    try? await cleanClient.removeFile(at: tempPath)
                }
            }
        }

        onState(outcome)
        return outcome
    }

    // MARK: - Download

    package struct DownloadOptions: Sendable {
        package var defaultConflict: ConflictResolution
        package var allowResume: Bool
        /// Deletes local `.part` + sidecar when explicitly stopped. Preserved on network drop for Retry.
        package var cleanupPartialOnCancel: Bool

        package init(
            defaultConflict: ConflictResolution = .ask,
            allowResume: Bool = true,
            cleanupPartialOnCancel: Bool = true
        ) {
            self.defaultConflict = defaultConflict
            self.allowResume = allowResume
            self.cleanupPartialOnCancel = cleanupPartialOnCancel
        }
    }

    private struct RemoteDownloadItem: Sendable {
        let remotePath: Data
        let remoteURL: URL
        let relativeComponents: [String]
        let isDirectory: Bool
        let size: Int64?
        let modified: Date?
    }

    /// Downloads one or more remote files or folders (recursively) into `localFolder` using
    /// `pool.withTransfer`, preserving folder structure, modification dates, and resumable state.
    package static func download(
        remoteURLs: [URL],
        to localFolder: URL,
        login: ServerLogin,
        using pool: FileServerPool,
        options: DownloadOptions = DownloadOptions(),
        onConflict: (@Sendable (FileTransferConflict) async -> FileTransferConflictDecision)? = nil,
        onState: @escaping @Sendable (FileTransferState) -> Void,
        stopToken: FileTransferStopToken = FileTransferStopToken()
    ) async -> FileTransferState {
        guard let firstURL = remoteURLs.first, let firstAddress = FileServerAddress(firstURL) else {
            let failed = FileTransferState.failed("Invalid server address.")
            onState(failed)
            return failed
        }

        do {
            try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true)
        } catch {
            let failed = FileTransferState.failed(error.localizedDescription)
            onState(failed)
            return failed
        }

        onState(.waiting(detail: "Waiting for \(firstAddress.host)"))

        let initialSticky: ConflictResolution? =
            options.defaultConflict == .ask ? nil : options.defaultConflict

        let outcome: FileTransferState
        do {
            outcome = try await pool.withTransfer(
                for: firstAddress,
                login: login,
                kind: .read
            ) { client in
                var stickyResolution = initialSticky
                var firstSavedURL: URL?
                var totalDownloadedBytes: Int64 = 0
                // Step 1: Discover all files and nested folders without following symlinks.
                var discovered: [RemoteDownloadItem] = []
                var totalKnownBytes: Int64 = 0
                var allSizesKnown = true
                var fileCount = 0

                for url in remoteURLs {
                    if stopToken.isStopped || Task.isCancelled {
                        return .cancelled(summary: "Cancelled")
                    }
                    guard let address = FileServerAddress(url), address.server == firstAddress.server else {
                        continue
                    }
                    let trimmedPath = FileServerMutations.trimTrailingSlash(address.path)
                    try validateRemotePath(trimmedPath, service: firstAddress.service)
                    let (_, baseNameBytes) = FileServerMutations.splitParentAndName(trimmedPath)
                    let baseName = String(decoding: baseNameBytes, as: UTF8.self)
                    let info = try await client.entryInfo(at: trimmedPath, followLinks: false)
                    guard let info else {
                        throw URLError(.fileDoesNotExist, saying: "“\(baseName)” was not found.")
                    }
                    if info.kind == .directory {
                        discovered.append(
                            RemoteDownloadItem(
                                remotePath: trimmedPath,
                                remoteURL: url,
                                relativeComponents: [baseName],
                                isDirectory: true,
                                size: nil,
                                modified: instantDate(info.modified)
                            )
                        )
                        var queue: [(path: Data, components: [String])] = [(trimmedPath, [baseName])]
                        while !queue.isEmpty {
                            if stopToken.isStopped || Task.isCancelled {
                                return .cancelled(summary: "Cancelled")
                            }
                            let current = queue.removeFirst()
                            let (_, listing) = try await client.listDirectory(at: current.path)
                            for entry in listing.entries {
                                let childName = String(decoding: entry.name, as: UTF8.self)
                                guard !childName.isEmpty, childName != ".", childName != ".." else {
                                    continue
                                }
                                let childPath = FileServerMutations.joining(current.path, child: entry.name)
                                let childComponents = current.components + [childName]
                                let childURL =
                                    firstAddress.url(
                                        of: entry.kind == .directory ? childPath.asDirectory : childPath
                                    ) ?? url
                                if entry.kind == .directory {
                                    discovered.append(
                                        RemoteDownloadItem(
                                            remotePath: childPath,
                                            remoteURL: childURL,
                                            relativeComponents: childComponents,
                                            isDirectory: true,
                                            size: nil,
                                            modified: instantDate(entry.modified)
                                        )
                                    )
                                    queue.append((childPath, childComponents))
                                } else if entry.kind == .file {
                                    fileCount += 1
                                    if let sz = entry.size {
                                        totalKnownBytes += sz
                                    } else {
                                        allSizesKnown = false
                                    }
                                    discovered.append(
                                        RemoteDownloadItem(
                                            remotePath: childPath,
                                            remoteURL: childURL,
                                            relativeComponents: childComponents,
                                            isDirectory: false,
                                            size: entry.size,
                                            modified: instantDate(entry.modified)
                                        )
                                    )
                                }
                            }
                        }
                    } else if info.kind == .file {
                        fileCount += 1
                        if let sz = info.size {
                            totalKnownBytes += sz
                        } else {
                            allSizesKnown = false
                        }
                        discovered.append(
                            RemoteDownloadItem(
                                remotePath: trimmedPath,
                                remoteURL: url,
                                relativeComponents: [baseName],
                                isDirectory: false,
                                size: info.size,
                                modified: instantDate(info.modified)
                            )
                        )
                    }
                }

                let progress = TransferByteCounter(
                    totalBytes: allSizesKnown ? totalKnownBytes : nil,
                    itemsTotal: max(1, fileCount)
                )
                var renamedTopLevels: [String: String] = [:]
                var skippedTopLevels: Set<String> = []

                // Step 2: Materialize directories and download files byte-for-byte.
                for (index, item) in discovered.enumerated() {
                    if stopToken.isStopped || Task.isCancelled {
                        return .cancelled(summary: "Cancelled")
                    }
                    if skippedTopLevels.contains(item.relativeComponents[0]) { continue }

                    var mapped = item.relativeComponents
                    if let renamed = renamedTopLevels[mapped[0]] {
                        mapped[0] = renamed
                    }
                    var localURL = localFolder
                    for comp in mapped {
                        localURL = localURL.appendingPathComponent(comp, isDirectory: false)
                    }
                    let remainingCount = discovered.count - index - 1

                    if item.isDirectory {
                        if mapped.count == 1, FileManager.default.fileExists(atPath: localURL.path) {
                            let decision = await resolveLocalConflict(
                                verb: "Download",
                                itemName: mapped[0],
                                destinationFolder: localFolder,
                                existingURL: localURL,
                                incoming: FileListing.Entry(name: Data(mapped[0].utf8), kind: .directory),
                                remainingCount: remainingCount,
                                stickyResolution: &stickyResolution,
                                onConflict: onConflict
                            )
                            switch decision {
                            case .skip:
                                skippedTopLevels.insert(item.relativeComponents[0])
                                continue
                            case .keepBoth:
                                let unique = LocalFileMutations.uniqueAvailableURL(
                                    for: localURL,
                                    isDirectory: true
                                )
                                renamedTopLevels[item.relativeComponents[0]] = unique.lastPathComponent
                                localURL = unique
                            case .replace:
                                break  // Merge into existing folder cleanly.
                            case .ask:
                                return .failed("“\(mapped[0])” already exists.")
                            case nil:
                                return .cancelled(summary: "Cancelled")
                            }
                        }
                        try FileManager.default.createDirectory(
                            at: localURL,
                            withIntermediateDirectories: true
                        )
                        if firstSavedURL == nil { firstSavedURL = localURL }
                        continue
                    }

                    // File download
                    let parentLocal = localURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(
                        at: parentLocal,
                        withIntermediateDirectories: true
                    )

                    var replaceExisting = false
                    if FileManager.default.fileExists(atPath: localURL.path) {
                        let incoming = FileListing.Entry(
                            name: Data(localURL.lastPathComponent.utf8),
                            kind: .file,
                            size: item.size,
                            modified: item.modified.map(FileTime.instant)
                        )
                        let decision = await resolveLocalConflict(
                            verb: "Download",
                            itemName: localURL.lastPathComponent,
                            destinationFolder: parentLocal,
                            existingURL: localURL,
                            incoming: incoming,
                            remainingCount: remainingCount,
                            stickyResolution: &stickyResolution,
                            onConflict: onConflict
                        )
                        switch decision {
                        case .skip:
                            progress.finishItem(bytesAdded: item.size ?? 0)
                            continue
                        case .keepBoth:
                            localURL = LocalFileMutations.uniqueAvailableURL(
                                for: localURL,
                                isDirectory: false
                            )
                        case .replace:
                            replaceExisting = true
                        case .ask:
                            return .failed("“\(localURL.lastPathComponent)” already exists.")
                        case nil:
                            return .cancelled(summary: "Cancelled")
                        }
                    }

                    let partialURL = parentLocal.appendingPathComponent(
                        ".\(localURL.lastPathComponent).part",
                        isDirectory: false
                    )
                    let metaURL = parentLocal.appendingPathComponent(
                        ".\(localURL.lastPathComponent).part.meta",
                        isDirectory: false
                    )
                    let expectedMeta = item.size.map { size in
                        PartialDownloadMetadata(
                            remoteURL: item.remoteURL.absoluteString,
                            totalSize: size,
                            modifiedEpoch: item.modified.map { Int64($0.timeIntervalSince1970) }
                        )
                    }

                    var resumeOffset: UInt64 = 0
                    if options.allowResume, client.capabilities.supportsResume,
                        let expectedMeta,
                        expectedMeta.modifiedEpoch != nil,
                        let metaData = try? Data(contentsOf: metaURL),
                        let existingMeta = try? JSONDecoder().decode(
                            PartialDownloadMetadata.self,
                            from: metaData
                        ),
                        existingMeta == expectedMeta,
                        let attrs = try? FileManager.default.attributesOfItem(atPath: partialURL.path),
                        let partialSize = (attrs[.size] as? NSNumber)?.int64Value,
                        partialSize > 0,
                        partialSize < expectedMeta.totalSize
                    {
                        resumeOffset = UInt64(partialSize)
                    } else {
                        try? FileManager.default.removeItem(at: partialURL)
                        try? FileManager.default.removeItem(at: metaURL)
                        if let expectedMeta, let encoded = try? JSONEncoder().encode(expectedMeta) {
                            try? encoded.write(to: metaURL, options: .atomic)
                        }
                    }

                    if !FileManager.default.fileExists(atPath: partialURL.path) {
                        FileManager.default.createFile(atPath: partialURL.path, contents: nil)
                    }
                    let handle = try FileHandle(forWritingTo: partialURL)
                    defer { try? handle.close() }
                    if resumeOffset > 0 {
                        try handle.seekToEnd()
                    } else {
                        try handle.truncate(atOffset: 0)
                    }

                    progress.beginItem(name: localURL.lastPathComponent, resumedBytes: Int64(resumeOffset))
                    onState(progress.activeState(detail: firstAddress.host))

                    let reportedTotal = try await client.openForRead(
                        at: item.remotePath,
                        offset: resumeOffset
                    )
                    let fileBytes = Mutex<Int64>(Int64(resumeOffset))
                    let lastEmit = Mutex(ContinuousClock.now)

                    do {
                        try await client.read { chunk in
                            if stopToken.isStopped || Task.isCancelled {
                                throw CancellationError()
                            }
                            try handle.write(contentsOf: chunk)
                            let added = Int64(chunk.count)
                            fileBytes.withLock { $0 += added }
                            progress.addBytes(added)
                            let shouldEmit = lastEmit.withLock { next -> Bool in
                                let now = ContinuousClock.now
                                guard now >= next else { return false }
                                next = now + .milliseconds(80)
                                return true
                            }
                            if shouldEmit {
                                onState(progress.activeState(detail: firstAddress.host))
                            }
                        }
                    } catch {
                        try? handle.close()
                        if stopToken.isStopped || Task.isCancelled || error is CancellationError {
                            if options.cleanupPartialOnCancel {
                                try? FileManager.default.removeItem(at: partialURL)
                                try? FileManager.default.removeItem(at: metaURL)
                            }
                            return .cancelled(summary: "Cancelled")
                        }
                        throw error
                    }

                    try handle.close()
                    let finalBytes = fileBytes.withLock { $0 }
                    if let expected = reportedTotal ?? item.size, finalBytes != expected {
                        throw URLError(.networkConnectionLost)
                    }

                    if replaceExisting && FileManager.default.fileExists(atPath: localURL.path) {
                        _ = try FileManager.default.replaceItemAt(localURL, withItemAt: partialURL)
                    } else {
                        if FileManager.default.fileExists(atPath: localURL.path) {
                            try FileManager.default.removeItem(at: localURL)
                        }
                        try FileManager.default.moveItem(at: partialURL, to: localURL)
                    }
                    try? FileManager.default.removeItem(at: metaURL)
                    if let modified = item.modified {
                        try? FileManager.default.setAttributes(
                            [.modificationDate: modified],
                            ofItemAtPath: localURL.path
                        )
                    }
                    if firstSavedURL == nil { firstSavedURL = localURL }
                    totalDownloadedBytes += finalBytes
                    progress.finishItem(bytesAdded: 0)
                    onState(progress.activeState(detail: firstAddress.host))
                }

                let summary =
                    fileCount == 1
                    ? "Downloaded, \(formattedBytes(totalDownloadedBytes))"
                    : "Downloaded \(fileCount) files, \(formattedBytes(totalDownloadedBytes))"
                return .completed(
                    destination: firstSavedURL ?? localFolder,
                    bytes: totalDownloadedBytes,
                    summary: summary
                )
            }
        } catch {
            if stopToken.isStopped || Task.isCancelled || error is CancellationError {
                outcome = .cancelled(summary: "Cancelled")
            } else {
                outcome = .failed(error.localizedDescription)
            }
        }

        onState(outcome)
        return outcome
    }

    // MARK: - Duplicate fallback (down and up when server lacks copy-data)

    /// Duplicates a remote file by downloading to a temporary local file and uploading it back
    /// through `pool.withTransfer`.
    package static func duplicateViaTransfer(
        source: FileServerAddress,
        toFolder destination: FileServerAddress,
        name: Data,
        login: ServerLogin,
        using pool: FileServerPool,
        mayRename: Bool = true,
        onState: @escaping @Sendable (FileTransferState) -> Void,
        stopToken: FileTransferStopToken = FileTransferStopToken()
    ) async -> FileTransferState {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-dup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        guard let sourceURL = source.url else {
            let failed = FileTransferState.failed("Invalid source address.")
            onState(failed)
            return failed
        }

        let dlState = await download(
            remoteURLs: [sourceURL],
            to: stagingDir,
            login: login,
            using: pool,
            options: DownloadOptions(defaultConflict: .replace, allowResume: false),
            onState: onState,
            stopToken: stopToken
        )
        guard case .completed(let localURL?, _, _) = dlState else {
            return dlState
        }

        let targetName = String(decoding: name, as: UTF8.self)
        let renamedLocal = stagingDir.appendingPathComponent(targetName, isDirectory: false)
        var uploadLocal = localURL
        if localURL.lastPathComponent != targetName {
            do {
                try FileManager.default.moveItem(at: localURL, to: renamedLocal)
                uploadLocal = renamedLocal
            } catch {
                let failed = FileTransferState.failed(error.localizedDescription)
                onState(failed)
                return failed
            }
        }

        return await upload(
            localURLs: [uploadLocal],
            to: destination,
            login: login,
            using: pool,
            options: UploadOptions(
                mayRename: mayRename,
                canReplace: false,
                defaultConflict: .keepBoth
            ),
            onState: onState,
            stopToken: stopToken
        )
    }

    // MARK: - Helpers

    /// Generates a deterministic temp filename for atomic uploads tied to `(name, size, modified)`.
    package static func tempUploadName(for finalName: String, size: Int64, modified: Date?) -> String {
        let epoch = modified.map { Int64($0.timeIntervalSince1970) } ?? 0
        let digest = SHA256.hash(data: Data("\(finalName)\0\(size)\0\(epoch)".utf8))
        let hex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return ".\(finalName).\(hex).part"
    }

    private static func validateRemotePath(_ path: Data, service: FileServerAddress.Service) throws {
        guard service != .sftp else {
            if path.contains(0x00) {
                throw URLError(.badURL, saying: "That name cannot be used.")
            }
            return
        }
        try FTPClient.validateCommandPath(path)
    }

    private static func validateRemoteName(_ name: Data, service: FileServerAddress.Service) throws {
        guard FileServerMutations.validateName(name, service: service) != nil else {
            throw URLError(
                .badURL,
                saying: service != .sftp && (name.contains(0x0D) || name.contains(0x0A))
                    ? "FTP names cannot contain line breaks."
                    : "That name cannot be used."
            )
        }
    }

    private static func enumerateLocalItems(
        _ roots: [URL],
        service: FileServerAddress.Service
    ) throws -> (items: [LocalUploadItem], totalBytes: Int64, fileCount: Int) {
        var items: [LocalUploadItem] = []
        var totalBytes: Int64 = 0
        var fileCount = 0
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            .contentModificationDateKey,
        ]

        func walk(_ url: URL, components: [String]) throws {
            let nameData = Data(url.lastPathComponent.utf8)
            try validateRemoteName(nameData, service: service)
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { return }
            if values.isDirectory == true {
                items.append(
                    LocalUploadItem(
                        localURL: url,
                        relativeComponents: components,
                        isDirectory: true,
                        size: 0,
                        modified: values.contentModificationDate
                    )
                )
                let children = try fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: Array(keys),
                    options: []
                )
                .sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                for child in children {
                    try walk(child, components: components + [child.lastPathComponent])
                }
            } else if values.isRegularFile == true {
                let sz = Int64(values.fileSize ?? 0)
                totalBytes += sz
                fileCount += 1
                items.append(
                    LocalUploadItem(
                        localURL: url,
                        relativeComponents: components,
                        isDirectory: false,
                        size: sz,
                        modified: values.contentModificationDate
                    )
                )
            }
        }

        for root in roots {
            try walk(root, components: [root.lastPathComponent])
        }
        return (items, totalBytes, fileCount)
    }

    private static func resolveUploadDirectoryTarget(
        parentPath: Data,
        requestedName: Data,
        targetPath: Data,
        options: UploadOptions,
        client: any FileServerClient,
        remainingCount: Int,
        destinationLabel: String,
        stickyResolution: inout ConflictResolution?,
        onConflict: (@Sendable (FileTransferConflict) async -> FileTransferConflictDecision)?
    ) async throws -> (resolvedPath: Data, skipOrCancel: Bool?) {
        let existing: FileListing.Entry?
        do {
            existing = try await client.entryInfo(at: targetPath, followLinks: false)
        } catch {
            if !options.canReplace {
                existing = nil
            } else {
                throw error
            }
        }
        guard let existing else {
            try await client.makeDirectory(at: targetPath)
            return (targetPath, nil)
        }
        if existing.kind == .directory, !options.canReplace, !options.mayRename {
            return (targetPath, nil)
        }
        let nameString = String(decoding: requestedName, as: UTF8.self)
        let resolution: ConflictResolution?
        if let sticky = stickyResolution {
            resolution = sticky
        } else if let onConflict {
            let decision = await onConflict(
                FileTransferConflict(
                    verb: "Upload",
                    itemName: nameString,
                    destinationName: destinationLabel,
                    incoming: FileListing.Entry(name: requestedName, kind: .directory),
                    existing: existing,
                    remainingCount: remainingCount,
                    allowsReplace: existing.kind == .directory
                )
            )
            if decision.applyToAll, let chosen = decision.resolution {
                stickyResolution = chosen
            }
            resolution = decision.resolution
        } else {
            throw URLError(.cannotCreateFile, saying: "“\(nameString)” already exists.")
        }
        guard let resolution else { return (targetPath, false) }
        switch resolution {
        case .skip:
            return (targetPath, true)
        case .keepBoth:
            let unique = try await uniqueRemoteSiblingName(
                for: requestedName,
                isDirectory: true,
                in: parentPath,
                using: client
            )
            let created = FileServerMutations.joining(parentPath, child: unique)
            try await client.makeDirectory(at: created)
            return (created, nil)
        case .replace:
            if existing.kind == .directory {
                return (targetPath, nil)  // Merge into existing folder.
            }
            throw URLError(.cannotCreateFile, saying: "Cannot replace a file with a folder.")
        case .ask:
            throw URLError(.cannotCreateFile, saying: "“\(nameString)” already exists.")
        }
    }

    private static func resolveLocalConflict(
        verb: String,
        itemName: String,
        destinationFolder: URL,
        existingURL: URL,
        incoming: FileListing.Entry?,
        remainingCount: Int,
        stickyResolution: inout ConflictResolution?,
        onConflict: (@Sendable (FileTransferConflict) async -> FileTransferConflictDecision)?
    ) async -> ConflictResolution? {
        if let sticky = stickyResolution { return sticky }
        guard let onConflict else { return .ask }
        let existing =
            LocalFileListing.entry(at: existingURL)
            ?? FileListing.Entry(name: Data(itemName.utf8), kind: .file)
        let decision = await onConflict(
            FileTransferConflict(
                verb: verb,
                itemName: itemName,
                destinationName: destinationFolder.lastPathComponent,
                incoming: incoming,
                existing: existing,
                remainingCount: remainingCount,
                allowsReplace: true
            )
        )
        if decision.applyToAll, let chosen = decision.resolution {
            stickyResolution = chosen
        }
        return decision.resolution
    }

    private static func uniqueRemoteSiblingName(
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

    private static func joinComponents(base: Data, components: [String]) -> Data {
        var result = base
        for comp in components {
            result = FileServerMutations.joining(result, child: Data(comp.utf8))
        }
        return result
    }

    private static func folderLabel(for address: FileServerAddress) -> String {
        let trimmed = FileServerMutations.trimTrailingSlash(address.path)
        let (_, name) = FileServerMutations.splitParentAndName(trimmed)
        let text = String(decoding: name, as: UTF8.self)
        return text.isEmpty ? address.host : text
    }

    private static func instantDate(_ time: FileTime?) -> Date? {
        if case .instant(let date) = time { date } else { nil }
    }

    private static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private final class FileChunkReader: @unchecked Sendable {
    private let handle: FileHandle
    private let chunkSize: Int
    private var finished = false

    init(handle: FileHandle, chunkSize: Int) {
        self.handle = handle
        self.chunkSize = chunkSize
    }

    func next() throws -> Data? {
        guard !finished else { return nil }
        let data = try handle.read(upToCount: chunkSize)
        guard let data, !data.isEmpty else {
            finished = true
            return nil
        }
        return data
    }
}

private final class TransferByteCounter: Sendable {
    private struct Inner {
        var totalBytes: Int64?
        var completedBytes: Int64 = 0
        var itemsDone = 0
        var itemsTotal: Int
        var currentName = ""
    }

    private let inner: Mutex<Inner>

    init(totalBytes: Int64?, itemsTotal: Int) {
        inner = Mutex(Inner(totalBytes: totalBytes, itemsTotal: itemsTotal))
    }

    var completedBytes: Int64 { inner.withLock { $0.completedBytes } }

    func beginItem(name: String, resumedBytes: Int64) {
        inner.withLock {
            $0.currentName = name
            $0.completedBytes += resumedBytes
        }
    }

    func addBytes(_ count: Int64) {
        inner.withLock { $0.completedBytes += count }
    }

    func finishItem(bytesAdded: Int64) {
        inner.withLock {
            $0.completedBytes += bytesAdded
            $0.itemsDone = min($0.itemsTotal, $0.itemsDone + 1)
        }
    }

    func activeState(detail: String?) -> FileTransferState {
        inner.withLock { s in
            .active(
                bytes: s.completedBytes,
                total: s.totalBytes,
                itemsDone: s.itemsDone,
                itemsTotal: s.itemsTotal,
                detail: detail
            )
        }
    }
}
