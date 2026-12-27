import Darwin
import Foundation

/// Errors reported when reading a local directory or file.
package enum LocalFileError: LocalizedError, Equatable, Sendable {
    case notFound(path: String)
    case permissionDenied(path: String)
    case macOSProtected(path: String)
    case notADirectory(path: String)
    case system(code: Int32, path: String)

    package var errorDescription: String? {
        switch self {
        case .notFound:
            "This folder could not be found."
        case .permissionDenied:
            "Your account does not have permission to open this folder."
        case .macOSProtected:
            "macOS privacy settings blocked access to this folder. Allow access in System Settings › Privacy & Security."
        case .notADirectory:
            "This item is not a folder."
        case .system(let code, _):
            String(cString: strerror(code))
        }
    }

    package static func fromErrno(_ code: Int32, path: String) -> Self {
        switch code {
        case ENOENT: .notFound(path: path)
        case ENOTDIR: .notADirectory(path: path)
        case EACCES: .permissionDenied(path: path)
        case EPERM: .macOSProtected(path: path)
        default: .system(code: code, path: path)
        }
    }
}

/// Reads directories and files on this Mac into the shared `FileListing` and `Response` types.
package enum LocalFileListing {
    /// Returns a directory `file:` URL whose path ends with `/`.
    package static func canonicalDirectoryURL(for url: URL) -> URL {
        let path = url.path(percentEncoded: false)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Builds the `file:` URL for `entry` inside `directoryURL`, preserving spaces, `#`, `?`, `%`,
    /// and non-ASCII characters.
    package static func entryURL(for entry: FileListing.Entry, in directoryURL: URL) -> URL {
        let dirPath = directoryURL.path(percentEncoded: false)
        let base = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        let name = String(decoding: entry.name, as: UTF8.self)
        return URL(fileURLWithPath: base + name, isDirectory: entry.kind == .directory)
    }

    /// Opens a local `file:` URL as a `Response`.
    /// Directories return `FileListing.mediaType` with a canonical trailing-slash URL.
    /// Regular files are typed with `FileType.fields(for:startingWith:)`.
    package static func loadResponse(at url: URL, now: Date = Date()) throws -> Response {
        let path = url.path(percentEncoded: false)
        var info = stat()
        errno = 0
        guard stat(path, &info) == 0 else {
            throw LocalFileError.fromErrno(errno, path: path)
        }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            let canonical = canonicalDirectoryURL(for: url)
            let listing = try readDirectory(at: canonical, now: now)
            return Response(
                data: listing.body,
                url: canonical,
                status: 200,
                mimeType: FileListing.mediaType
            )
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            let fields = [
                "Content-Type": "application/octet-stream",
                "Content-Disposition": LineReply.attachment(named: LineReply.filename(in: Data(path.utf8))),
            ]
            return Response(
                data: Data(),
                url: url,
                status: 200,
                mimeType: fields["Content-Type"],
                headers: fields.mapValues { [$0] }
            )
        }
        let data = try readFile(at: path)
        // MIME Sniffing §7.2 inspects the leading 512 bytes for type detection.
        let fields = FileType.fields(for: Data(path.utf8), startingWith: data.prefix(512))
        return Response(
            data: data,
            url: url,
            status: 200,
            mimeType: fields["Content-Type"],
            headers: fields.mapValues { [$0] }
        )
    }

    /// Reads the entries, access, volume metadata and free space of a local directory.
    package static func readDirectory(at url: URL, now: Date = Date()) throws -> FileListing {
        try readDirectory(at: url, now: now, listNames: Self.posixDirectoryEntries)
    }

    /// Internal seam allowing tests to inject POSIX directory errors such as `EPERM`.
    package static func readDirectory(
        at url: URL,
        now: Date = Date(),
        listNames: (String) throws(LocalFileError) -> [Data]
    ) throws -> FileListing {
        let canonical = canonicalDirectoryURL(for: url)
        let dirPath = canonical.path(percentEncoded: false)

        let rawNames = try listNames(dirPath)

        var dirInfo = stat()
        errno = 0
        guard stat(dirPath, &dirInfo) == 0 else {
            throw LocalFileError.fromErrno(errno, path: dirPath)
        }
        guard (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw LocalFileError.notADirectory(path: dirPath)
        }

        let volumeValues = try? canonical.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeIsReadOnlyKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        let volumeName = volumeValues?.volumeName ?? "This Mac"
        let isReadOnly = volumeValues?.volumeIsReadOnly ?? false
        let freeSpace: Int64? =
            volumeValues?.volumeAvailableCapacityForImportantUsage
            ?? volumeValues?.volumeAvailableCapacity.map { Int64($0) }
        let hasTrash =
            (try? FileManager.default.url(
                for: .trashDirectory,
                in: .userDomainMask,
                appropriateFor: canonical,
                create: false
            )) != nil

        let place = FilePlace.local(volume: volumeName, isReadOnly: isReadOnly, hasTrash: hasTrash)
        let dirImmutable = (dirInfo.st_flags & UInt32(UF_IMMUTABLE)) != 0
        let dirWriteRefusal: FileAccess.Refusal? =
            isReadOnly
            ? .disk
            : dirImmutable
                ? .disk
                : checkAccess(dirPath, mode: W_OK | X_OK)

        let parentPath = parentDirectoryPath(of: dirPath)
        let parentWriteRefusal: FileAccess.Refusal?
        if isReadOnly || dirImmutable {
            parentWriteRefusal = .disk
        } else if let parentPath {
            var parentInfo = stat()
            errno = 0
            if stat(parentPath, &parentInfo) == 0,
                (parentInfo.st_flags & UInt32(UF_IMMUTABLE)) != 0
            {
                parentWriteRefusal = .disk
            } else {
                parentWriteRefusal = checkAccess(parentPath, mode: W_OK | X_OK)
            }
        } else {
            // The filesystem root cannot be renamed or deleted.
            parentWriteRefusal = .disk
        }

        var folderAccess = FileAccess()
        applyAccess(&folderAccess, for: .open, refusal: checkAccess(dirPath, mode: X_OK))
        folderAccess.allow(.list)
        applyAccess(&folderAccess, for: [.addFiles, .addFolders, .removeItems], refusal: dirWriteRefusal)
        applyAccess(&folderAccess, for: [.rename, .delete], refusal: parentWriteRefusal)

        var userCache: [uid_t: String] = [:]
        var groupCache: [gid_t: String] = [:]
        let baseBytes = dirPath.hasSuffix("/") ? Data(dirPath.utf8) : Data((dirPath + "/").utf8)

        var entries: [FileListing.Entry] = []
        entries.reserveCapacity(rawNames.count)
        for name in rawNames {
            if name.elementsEqual(".".utf8) || name.elementsEqual("..".utf8) { continue }
            var fullPath = baseBytes
            fullPath.append(name)
            fullPath.append(0)
            guard
                let entry = makeEntry(
                    name: name,
                    fullPathCString: fullPath,
                    isReadOnly: isReadOnly,
                    dirWriteRefusal: dirWriteRefusal,
                    dirImmutable: dirImmutable,
                    userCache: &userCache,
                    groupCache: &groupCache
                )
            else { continue }
            entries.append(entry)
        }

        return FileListing(
            entries,
            access: folderAccess,
            place: place,
            path: Data(dirPath.utf8),
            freeSpace: freeSpace,
            readAt: now
        )
    }

    /// Reads metadata for a single local path (without following symlinks), or nil if absent.
    package static func entry(at url: URL) -> FileListing.Entry? {
        let rawPath = url.path(percentEncoded: false)
        let trimmed = rawPath.count > 1 && rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
        let name = Data((trimmed as NSString).lastPathComponent.utf8)
        var fullPathCString = Data(trimmed.utf8)
        fullPathCString.append(0)
        let parentPath = parentDirectoryPath(of: trimmed)
        let isReadOnly =
            (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        let dirImmutable: Bool = {
            guard let parentPath else { return false }
            var info = stat()
            errno = 0
            guard stat(parentPath, &info) == 0 else { return false }
            return (info.st_flags & UInt32(UF_IMMUTABLE)) != 0
        }()
        let dirWriteRefusal: FileAccess.Refusal? =
            isReadOnly
            ? .disk
            : dirImmutable
                ? .disk
                : parentPath.flatMap { checkAccess($0, mode: W_OK | X_OK) }
        var userCache: [uid_t: String] = [:]
        var groupCache: [gid_t: String] = [:]
        return makeEntry(
            name: name,
            fullPathCString: fullPathCString,
            isReadOnly: isReadOnly,
            dirWriteRefusal: dirWriteRefusal,
            dirImmutable: dirImmutable,
            userCache: &userCache,
            groupCache: &groupCache
        )
    }

    private static func makeEntry(
        name: Data,
        fullPathCString: Data,
        isReadOnly: Bool,
        dirWriteRefusal: FileAccess.Refusal?,
        dirImmutable: Bool,
        userCache: inout [uid_t: String],
        groupCache: inout [gid_t: String]
    ) -> FileListing.Entry? {
        var info = stat()
        let statResult = fullPathCString.withUnsafeBytes { buffer -> Int32 in
            guard let ptr = buffer.bindMemory(to: CChar.self).baseAddress else { return -1 }
            errno = 0
            return lstat(ptr, &info)
        }
        guard statResult == 0 else { return nil }

        let kind: FileListing.Entry.Kind =
            switch info.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .link
            default: .other
            }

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

        let itemImmutable = (info.st_flags & UInt32(UF_IMMUTABLE)) != 0
        let access = entryAccess(
            fullPathCString: fullPathCString,
            kind: kind,
            isReadOnly: isReadOnly,
            itemImmutable: itemImmutable,
            dirImmutable: dirImmutable,
            dirWriteRefusal: dirWriteRefusal
        )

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
            access: access
        )
    }

    private static func entryAccess(
        fullPathCString: Data,
        kind: FileListing.Entry.Kind,
        isReadOnly: Bool,
        itemImmutable: Bool,
        dirImmutable: Bool,
        dirWriteRefusal: FileAccess.Refusal?
    ) -> FileAccess {
        var access = FileAccess()
        // Renaming and deleting depend on the containing folder and the item's own lock flag.
        let removeRefusal: FileAccess.Refusal? =
            isReadOnly || itemImmutable || dirImmutable ? .disk : dirWriteRefusal
        applyAccess(&access, for: [.rename, .delete], refusal: removeRefusal)

        switch kind {
        case .directory:
            applyAccess(&access, for: .open, refusal: checkAccess(fullPathCString, mode: X_OK))
            applyAccess(&access, for: .list, refusal: checkAccess(fullPathCString, mode: R_OK))
            let writeRefusal: FileAccess.Refusal? =
                isReadOnly || itemImmutable ? .disk : checkAccess(fullPathCString, mode: W_OK | X_OK)
            applyAccess(&access, for: [.addFiles, .addFolders, .removeItems], refusal: writeRefusal)
        case .file, .other:
            applyAccess(&access, for: .open, refusal: checkAccess(fullPathCString, mode: R_OK))
            let replaceRefusal: FileAccess.Refusal? =
                isReadOnly || itemImmutable ? .disk : checkAccess(fullPathCString, mode: W_OK)
            applyAccess(&access, for: .replace, refusal: replaceRefusal)
        case .link:
            // Check whether the target resolves; rename/delete above already govern the link itself.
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
                if !isDir {
                    let targetImmutable = (targetInfo.st_flags & UInt32(UF_IMMUTABLE)) != 0
                    let replaceRefusal: FileAccess.Refusal? =
                        isReadOnly || targetImmutable ? .disk : checkAccess(fullPathCString, mode: W_OK)
                    applyAccess(&access, for: .replace, refusal: replaceRefusal)
                }
            } else {
                let refusal: FileAccess.Refusal =
                    switch errno {
                    case EACCES: .account
                    case EPERM: .macOS
                    default: .disk
                    }
                applyAccess(&access, for: [.open, .replace], refusal: refusal)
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

    private static func checkAccess(_ path: String, mode: Int32) -> FileAccess.Refusal? {
        errno = 0
        if Darwin.access(path, mode) == 0 { return nil }
        return refusal(forErrno: errno)
    }

    private static func checkAccess(_ cString: Data, mode: Int32) -> FileAccess.Refusal? {
        let result = cString.withUnsafeBytes { buffer -> Int32 in
            guard let ptr = buffer.bindMemory(to: CChar.self).baseAddress else { return -1 }
            errno = 0
            return Darwin.access(ptr, mode)
        }
        if result == 0 { return nil }
        return refusal(forErrno: errno)
    }

    private static func refusal(forErrno code: Int32) -> FileAccess.Refusal {
        switch code {
        case EROFS: .disk
        case EPERM: .macOS
        default: .account
        }
    }

    private static func posixDirectoryEntries(_ path: String) throws(LocalFileError) -> [Data] {
        errno = 0
        guard let dir = opendir(path) else {
            throw LocalFileError.fromErrno(errno, path: path)
        }
        defer { closedir(dir) }

        var names: [Data] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 {
                    throw LocalFileError.fromErrno(errno, path: path)
                }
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

    private static func readFile(at path: String) throws(LocalFileError) -> Data {
        errno = 0
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            throw LocalFileError.fromErrno(errno, path: path)
        }
        defer { close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let ptr = raw.baseAddress else { return -1 }
                errno = 0
                return read(fd, ptr, raw.count)
            }
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw LocalFileError.fromErrno(errno, path: path)
            }
        }
        return data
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

    private static func parentDirectoryPath(of path: String) -> String? {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard trimmed != "/" else { return nil }
        guard let slash = trimmed.lastIndex(of: "/") else { return nil }
        return slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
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
}
