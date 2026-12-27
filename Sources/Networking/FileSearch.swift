import Darwin
import Foundation

/// A single match found while recursively searching a folder and its subfolders.
package struct FileSearchResult: Equatable, Sendable {
    /// Canonical directory URL (ending with `/`) containing `entry`.
    package let directoryURL: URL
    /// The matched entry within `directoryURL`.
    package let entry: FileListing.Entry
    /// Relative subfolder path segments from the search root (empty when directly inside root).
    package let relativeFolder: [String]
    /// Full resolved URL identifying this match uniquely across all subfolders.
    package let url: URL

    package init(
        directoryURL: URL,
        entry: FileListing.Entry,
        relativeFolder: [String],
        url: URL
    ) {
        self.directoryURL = directoryURL
        self.entry = entry
        self.relativeFolder = relativeFolder
        self.url = url
    }
}

/// Incremental updates streamed during a recursive folder search.
package enum FileSearchEvent: Equatable, Sendable {
    /// One folder was read and produced matching entries.
    case batch(matches: [FileSearchResult], foldersRead: Int, foldersSkipped: Int)
    /// Progress update after reading or skipping a folder with no new matches.
    case progress(foldersRead: Int, foldersSkipped: Int)
    /// Search ended (naturally, by cancellation/Stop, or because the server stopped answering).
    case finished(
        foldersRead: Int,
        foldersSkipped: Int,
        wasCancelled: Bool,
        stoppedError: String? = nil
    )
}

/// Direct POSIX recursive search for folders on this Mac.
///
/// Reads directories with `opendir`/`readdir` and `lstat` directly so brand-new and hidden files
/// are found immediately without Spotlight or any background index. Symbolic links to directories
/// are never followed, and unreadable folders (`EACCES`, `EPERM`, etc.) are skipped and counted.
package enum LocalFileSearch {
    /// Starts a cancellable streaming search rooted at `rootURL`.
    package static func search(
        in rootURL: URL,
        query: String,
        includeHidden: Bool = true
    ) -> AsyncStream<FileSearchEvent> {
        search(in: rootURL, query: query, includeHidden: includeHidden, listNames: Self.posixEntries)
    }

    /// Testing seam allowing injection of directory-read errors (such as `EPERM`).
    package static func search(
        in rootURL: URL,
        query: String,
        includeHidden: Bool = true,
        listNames: @escaping @Sendable (String) throws(LocalFileError) -> [Data]
    ) -> AsyncStream<FileSearchEvent> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = trimmed.lowercased()
        let canonicalRoot = LocalFileListing.canonicalDirectoryURL(for: rootURL)

        return AsyncStream { continuation in
            guard !needle.isEmpty else {
                continuation.yield(.finished(foldersRead: 0, foldersSkipped: 0, wasCancelled: false))
                continuation.finish()
                return
            }

            let worker = Task.detached(priority: .userInitiated) {
                var visited = Set<DirectoryID>()
                var queue: [(url: URL, path: String, relativeFolder: [String])] = []
                var head = 0
                var foldersRead = 0
                var foldersSkipped = 0
                var userCache: [uid_t: String] = [:]
                var groupCache: [gid_t: String] = [:]

                let rootPath = canonicalRoot.path(percentEncoded: false)
                var rootStat = stat()
                errno = 0
                if lstat(rootPath, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR {
                    visited.insert(DirectoryID(dev: rootStat.st_dev, ino: rootStat.st_ino))
                } else if stat(rootPath, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR {
                    // Allow searching inside a root that is itself a symlink to a directory,
                    // while still never following symlinks discovered beneath it.
                    visited.insert(DirectoryID(dev: rootStat.st_dev, ino: rootStat.st_ino))
                }
                queue.append((canonicalRoot, rootPath, []))

                while head < queue.count {
                    if Task.isCancelled {
                        continuation.yield(
                            .finished(
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped,
                                wasCancelled: true
                            )
                        )
                        continuation.finish()
                        return
                    }

                    let current = queue[head]
                    head += 1

                    let rawNames: [Data]
                    do {
                        rawNames = try listNames(current.path)
                    } catch {
                        foldersSkipped += 1
                        continuation.yield(
                            .progress(foldersRead: foldersRead, foldersSkipped: foldersSkipped)
                        )
                        continue
                    }

                    foldersRead += 1
                    let baseBytes =
                        current.path.hasSuffix("/")
                        ? Data(current.path.utf8)
                        : Data((current.path + "/").utf8)
                    var matches: [FileSearchResult] = []
                    var wasCancelled = false

                    for name in rawNames {
                        if Task.isCancelled {
                            wasCancelled = true
                            break
                        }
                        if name.elementsEqual(".".utf8) || name.elementsEqual("..".utf8) { continue }
                        let displayName = decodeName(name)
                        if !includeHidden && displayName.hasPrefix(".") { continue }

                        var fullPathCString = baseBytes
                        fullPathCString.append(name)
                        fullPathCString.append(0)

                        var info = stat()
                        let statResult = fullPathCString.withUnsafeBytes { buffer -> Int32 in
                            guard let ptr = buffer.bindMemory(to: CChar.self).baseAddress else { return -1 }
                            errno = 0
                            return lstat(ptr, &info)
                        }
                        guard statResult == 0 else { continue }

                        let kind = entryKind(info.st_mode)
                        let isMatch = displayName.lowercased().contains(needle)

                        if isMatch {
                            let entry = makeEntry(
                                name: name,
                                fullPathCString: fullPathCString,
                                info: info,
                                kind: kind,
                                userCache: &userCache,
                                groupCache: &groupCache
                            )
                            let entryURL = LocalFileListing.entryURL(for: entry, in: current.url)
                            matches.append(
                                FileSearchResult(
                                    directoryURL: current.url,
                                    entry: entry,
                                    relativeFolder: current.relativeFolder,
                                    url: entryURL
                                )
                            )
                        }

                        // Never follow symlinks to directories (kind == .link is excluded).
                        if kind == .directory {
                            let dirID = DirectoryID(dev: info.st_dev, ino: info.st_ino)
                            if visited.insert(dirID).inserted {
                                let childDirURL = LocalFileListing.canonicalDirectoryURL(
                                    for: URL(
                                        fileURLWithPath: (current.path.hasSuffix("/")
                                            ? current.path : current.path + "/") + displayName,
                                        isDirectory: true
                                    )
                                )
                                let childPath = childDirURL.path(percentEncoded: false)
                                queue.append((childDirURL, childPath, current.relativeFolder + [displayName]))
                            }
                        }
                    }

                    if !matches.isEmpty {
                        continuation.yield(
                            .batch(
                                matches: matches,
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped
                            )
                        )
                    } else {
                        continuation.yield(
                            .progress(foldersRead: foldersRead, foldersSkipped: foldersSkipped)
                        )
                    }

                    if wasCancelled {
                        continuation.yield(
                            .finished(
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped,
                                wasCancelled: true
                            )
                        )
                        continuation.finish()
                        return
                    }
                }

                continuation.yield(
                    .finished(
                        foldersRead: foldersRead,
                        foldersSkipped: foldersSkipped,
                        wasCancelled: Task.isCancelled
                    )
                )
                continuation.finish()
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    private struct DirectoryID: Hashable, Sendable {
        let dev: dev_t
        let ino: ino_t
    }

    private static func entryKind(_ mode: mode_t) -> FileListing.Entry.Kind {
        switch mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .directory
        case S_IFLNK: .link
        default: .other
        }
    }

    private static func makeEntry(
        name: Data,
        fullPathCString: Data,
        info: stat,
        kind: FileListing.Entry.Kind,
        userCache: inout [uid_t: String],
        groupCache: inout [gid_t: String]
    ) -> FileListing.Entry {
        let target: Data? = kind == .link ? readSymlinkTarget(fullPathCString) : nil
        let size: Int64? = kind == .file ? Int64(info.st_size) : nil
        let modified = fileTime(info.st_mtimespec)
        let created =
            (info.st_birthtimespec.tv_sec > 0 || info.st_birthtimespec.tv_nsec > 0)
            ? fileTime(info.st_birthtimespec)
            : nil
        let mode = UInt16(info.st_mode & 0o7777)

        let owner: String
        if let cached = userCache[info.st_uid] {
            owner = cached
        } else {
            let resolved = userName(for: info.st_uid) ?? String(info.st_uid)
            userCache[info.st_uid] = resolved
            owner = resolved
        }

        let group: String
        if let cached = groupCache[info.st_gid] {
            group = cached
        } else {
            let resolved = groupName(for: info.st_gid) ?? String(info.st_gid)
            groupCache[info.st_gid] = resolved
            group = resolved
        }

        var identity = Data()
        var dev = info.st_dev.bigEndian
        var ino = info.st_ino.bigEndian
        withUnsafeBytes(of: &dev) { identity.append(contentsOf: $0) }
        withUnsafeBytes(of: &ino) { identity.append(contentsOf: $0) }

        return FileListing.Entry(
            name: name,
            kind: kind,
            target: target,
            size: size,
            modified: modified,
            created: created,
            mode: mode,
            owner: owner,
            group: group,
            identity: identity,
            access: entryAccess(fullPathCString: fullPathCString, info: info, kind: kind)
        )
    }

    private static func entryAccess(
        fullPathCString: Data,
        info: stat,
        kind: FileListing.Entry.Kind
    ) -> FileAccess {
        var access = FileAccess()
        let itemImmutable = (info.st_flags & UInt32(UF_IMMUTABLE)) != 0
        switch kind {
        case .directory:
            applyAccess(&access, for: .open, refusal: checkAccess(fullPathCString, mode: X_OK))
            applyAccess(&access, for: .list, refusal: checkAccess(fullPathCString, mode: R_OK))
            let writeRefusal: FileAccess.Refusal? =
                itemImmutable ? .disk : checkAccess(fullPathCString, mode: W_OK | X_OK)
            applyAccess(&access, for: [.addFiles, .addFolders, .removeItems], refusal: writeRefusal)
        case .file, .other:
            applyAccess(&access, for: .open, refusal: checkAccess(fullPathCString, mode: R_OK))
            let replaceRefusal: FileAccess.Refusal? =
                itemImmutable ? .disk : checkAccess(fullPathCString, mode: W_OK)
            applyAccess(&access, for: .replace, refusal: replaceRefusal)
        case .link:
            var targetInfo = stat()
            let statResult = fullPathCString.withUnsafeBytes { buffer -> Int32 in
                guard let ptr = buffer.bindMemory(to: CChar.self).baseAddress else { return -1 }
                errno = 0
                return stat(ptr, &targetInfo)
            }
            if statResult == 0 {
                let isDir = (targetInfo.st_mode & S_IFMT) == S_IFDIR
                applyAccess(
                    &access,
                    for: .open,
                    refusal: checkAccess(fullPathCString, mode: isDir ? X_OK : R_OK)
                )
            } else {
                let refusal: FileAccess.Refusal =
                    switch errno {
                    case EACCES: .account
                    case EPERM: .macOS
                    default: .disk
                    }
                access.refuse(.open, by: refusal)
            }
        }
        return access
    }

    private static func applyAccess(
        _ access: inout FileAccess,
        for action: FileActions,
        refusal: FileAccess.Refusal?
    ) {
        if let refusal {
            access.refuse(action, by: refusal)
        } else {
            access.allow(action)
        }
    }

    private static func checkAccess(_ cString: Data, mode: Int32) -> FileAccess.Refusal? {
        let result = cString.withUnsafeBytes { buffer -> Int32 in
            guard let ptr = buffer.bindMemory(to: CChar.self).baseAddress else { return -1 }
            errno = 0
            return Darwin.access(ptr, mode)
        }
        if result == 0 { return nil }
        switch errno {
        case EROFS: return .disk
        case EPERM: return .macOS
        default: return .account
        }
    }

    private static func posixEntries(_ path: String) throws(LocalFileError) -> [Data] {
        errno = 0
        guard let dir = opendir(path) else {
            throw LocalFileError.fromErrno(errno, path: path)
        }
        defer { closedir(dir) }

        var names: [Data] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw LocalFileError.fromErrno(errno, path: path) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                Data(raw.prefix(length))
            }
            if name.elementsEqual(".".utf8) || name.elementsEqual("..".utf8) { continue }
            names.append(name)
        }
        return names
    }

    private static func readSymlinkTarget(_ fullPathCString: Data) -> Data? {
        var capacity = 1024
        while true {
            var buffer = [UInt8](repeating: 0, count: capacity)
            let count = fullPathCString.withUnsafeBytes { pathRaw in
                buffer.withUnsafeMutableBytes { outRaw -> Int in
                    guard let pathPtr = pathRaw.bindMemory(to: CChar.self).baseAddress,
                        let outPtr = outRaw.bindMemory(to: CChar.self).baseAddress
                    else { return -1 }
                    return readlink(pathPtr, outPtr, outRaw.count)
                }
            }
            if count < 0 { return nil }
            if count < capacity { return Data(buffer.prefix(count)) }
            capacity *= 2
        }
    }

    private static func fileTime(_ spec: timespec) -> FileTime {
        let seconds = Double(spec.tv_sec) + Double(spec.tv_nsec) / 1_000_000_000
        return .instant(Date(timeIntervalSince1970: seconds))
    }

    private static func userName(for uid: uid_t) -> String? {
        let initial = sysconf(_SC_GETPW_R_SIZE_MAX)
        var size = initial > 0 ? initial : 16_384
        while true {
            var buffer = [CChar](repeating: 0, count: size)
            var pwd = passwd()
            var result: UnsafeMutablePointer<passwd>?
            let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let ptr = raw.bindMemory(to: CChar.self).baseAddress else { return -1 }
                return getpwuid_r(uid, &pwd, ptr, raw.count, &result)
            }
            if status == ERANGE {
                size *= 2
                continue
            }
            guard status == 0, let name = result?.pointee.pw_name else { return nil }
            return String(cString: name)
        }
    }

    private static func groupName(for gid: gid_t) -> String? {
        let initial = sysconf(_SC_GETGR_R_SIZE_MAX)
        var size = initial > 0 ? initial : 16_384
        while true {
            var buffer = [CChar](repeating: 0, count: size)
            var grp = group()
            var result: UnsafeMutablePointer<group>?
            let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let ptr = raw.bindMemory(to: CChar.self).baseAddress else { return -1 }
                return getgrgid_r(gid, &grp, ptr, raw.count, &result)
            }
            if status == ERANGE {
                size *= 2
                continue
            }
            guard status == 0, let name = result?.pointee.gr_name else { return nil }
            return String(cString: name)
        }
    }

    private static func decodeName(_ data: Data) -> String {
        if let utf8 = String(validating: data, as: UTF8.self) { return utf8 }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Sequential BFS recursive search for remote file servers (FTP, FTPS, SFTP).
///
/// Reads one folder at a time over the caller's listing closure (backed by `FileServerPool`),
/// streams matches live as each folder returns, never follows symbolic links (`kind == .link`),
/// and skips unreadable folders while counting them.
package enum FileServerSearch {
    /// Starts a cancellable streaming search rooted at `rootURL`.
    package static func search(
        in rootURL: URL,
        query: String,
        includeHidden: Bool = true,
        listDirectory: @escaping @Sendable (URL) async throws -> FileListing
    ) -> AsyncStream<FileSearchEvent> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = trimmed.lowercased()
        let canonicalRoot: URL = {
            if let address = FileServerAddress(rootURL) {
                let dirPath = address.path.isEmpty ? Data() : address.path.asDirectory
                return address.url(of: dirPath) ?? rootURL
            }
            return rootURL
        }()

        return AsyncStream { continuation in
            guard !needle.isEmpty else {
                continuation.yield(.finished(foldersRead: 0, foldersSkipped: 0, wasCancelled: false))
                continuation.finish()
                return
            }

            let worker = Task {
                var queue: [(url: URL, relativeFolder: [String])] = [(canonicalRoot, [])]
                var visited = Set<URL>([canonicalRoot])
                var head = 0
                var foldersRead = 0
                var foldersSkipped = 0

                while head < queue.count {
                    if Task.isCancelled {
                        continuation.yield(
                            .finished(
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped,
                                wasCancelled: true
                            )
                        )
                        continuation.finish()
                        return
                    }

                    let current = queue[head]
                    head += 1

                    let listing: FileListing
                    do {
                        listing = try await listDirectory(current.url)
                    } catch is CancellationError {
                        continuation.yield(
                            .finished(
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped,
                                wasCancelled: true
                            )
                        )
                        continuation.finish()
                        return
                    } catch {
                        if Task.isCancelled {
                            continuation.yield(
                                .finished(
                                    foldersRead: foldersRead,
                                    foldersSkipped: foldersSkipped,
                                    wasCancelled: true
                                )
                            )
                            continuation.finish()
                            return
                        }
                        if isFolderSkippedError(error) {
                            foldersSkipped += 1
                            continuation.yield(
                                .progress(foldersRead: foldersRead, foldersSkipped: foldersSkipped)
                            )
                            continue
                        }
                        continuation.yield(
                            .finished(
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped,
                                wasCancelled: false,
                                stoppedError: error.localizedDescription
                            )
                        )
                        continuation.finish()
                        return
                    }

                    if Task.isCancelled {
                        continuation.yield(
                            .finished(
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped,
                                wasCancelled: true
                            )
                        )
                        continuation.finish()
                        return
                    }

                    foldersRead += 1
                    let baseAddress = FileServerAddress(current.url)
                    var matches: [FileSearchResult] = []

                    for entry in listing.entries {
                        if entry.isSelfOrParent { continue }
                        let displayName = decodeName(entry.name)
                        if !includeHidden && displayName.hasPrefix(".") { continue }

                        guard let entryURL = baseAddress?.url(of: entry) else { continue }

                        if displayName.lowercased().contains(needle) {
                            matches.append(
                                FileSearchResult(
                                    directoryURL: current.url,
                                    entry: entry,
                                    relativeFolder: current.relativeFolder,
                                    url: entryURL
                                )
                            )
                        }

                        // Never follow symlinks to directories (kind == .link is excluded).
                        if entry.kind == .directory, visited.insert(entryURL).inserted {
                            queue.append((entryURL, current.relativeFolder + [displayName]))
                        }
                    }

                    if !matches.isEmpty {
                        continuation.yield(
                            .batch(
                                matches: matches,
                                foldersRead: foldersRead,
                                foldersSkipped: foldersSkipped
                            )
                        )
                    } else {
                        continuation.yield(
                            .progress(foldersRead: foldersRead, foldersSkipped: foldersSkipped)
                        )
                    }
                }

                continuation.yield(
                    .finished(
                        foldersRead: foldersRead,
                        foldersSkipped: foldersSkipped,
                        wasCancelled: Task.isCancelled
                    )
                )
                continuation.finish()
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    private static func isFolderSkippedError(_ error: any Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .noPermissionsToReadFile, .fileDoesNotExist, .cannotOpenFile:
                return true
            default:
                return false
            }
        }
        if let localError = error as? LocalFileError {
            switch localError {
            case .permissionDenied, .macOSProtected, .notFound, .notADirectory:
                return true
            case .system:
                return false
            }
        }
        return false
    }

    private static func decodeName(_ data: Data) -> String {
        if let utf8 = String(validating: data, as: UTF8.self) { return utf8 }
        return String(decoding: data, as: UTF8.self)
    }
}
